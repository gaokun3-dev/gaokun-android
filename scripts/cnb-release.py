#!/usr/bin/env python3
"""CNB Release与公开分发仓库辅助工具（纯Python 3标准库，无第三方依赖）。

环境变量：
  CNB_TOKEN / CNB_API_TOKEN   CNB访问令牌（仅从环境变量读取，不在日志中输出）
  CNB_API_BASE                默认 https://api.cnb.cool
  CNB_WEB_BASE                默认 https://cnb.cool

子命令：
  ensure-release   按tag查询或创建Release，输出Release JSON
  upload           按CNB 3步预签名协议上传一个或多个Release附件
  check            核对远端同名附件是否内容一致（REL-13）
  download         下载Release附件并校验SHA-256
  publish-git      向分发仓库分支写入并推送文本文件（如ota/gaokun3.json、relnotes/）
  prune            按tag前缀保留最新N个Release，其余预览或删除
  prune-assets     按资产前缀清理未被给定sha256清单引用的旧分卷资产
"""

import argparse
import concurrent.futures
import hashlib
import http.client
import json
import os
import re
import shutil
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Dict, List, Optional, Tuple

CHUNK_SIZE = 4 * 1024 * 1024
USER_AGENT = "gaokun-android-cnb-release/1.0"


def eprint(*args: Any) -> None:
    print(*args, file=sys.stderr, flush=True)


def get_env_config() -> Tuple[str, str, str]:
    api_base = os.environ.get("CNB_API_BASE", "https://api.cnb.cool").rstrip("/")
    web_base = os.environ.get("CNB_WEB_BASE", "https://cnb.cool").rstrip("/")
    token = os.environ.get("CNB_TOKEN") or os.environ.get("CNB_API_TOKEN") or ""
    if not token:
        raise SystemExit("错误：未设置环境变量CNB_TOKEN（或CNB_API_TOKEN）")
    return api_base, web_base, token


def redact(text: str, token: str) -> str:
    if token:
        text = text.replace(token, "***")
    # 防止URL中的basic auth凭据泄露
    text = re.sub(r"(https?://)[^/@:\s]+:[^/@\s]+@", r"\1***:***@", text)
    return text


def redact_url(url: str, token: str) -> str:
    parsed = urllib.parse.urlparse(url)
    if parsed.query:
        url = urllib.parse.urlunparse(parsed._replace(query="..."))
    return redact(url, token)


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            buf = f.read(CHUNK_SIZE)
            if not buf:
                break
            h.update(buf)
    return h.hexdigest()


class _NoAuthRedirectHandler(urllib.request.HTTPRedirectHandler):
    """302跳转至外部对象存储域名（如asset.cnb.cool）时不透传Authorization头。"""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        new_req = super().redirect_request(req, fp, code, msg, headers, newurl)
        if new_req is None:
            return None
        old_host = urllib.parse.urlparse(req.full_url).netloc
        new_host = urllib.parse.urlparse(newurl).netloc
        if old_host != new_host:
            for key in list(new_req.headers.keys()):
                if key.lower() == "authorization":
                    del new_req.headers[key]
            for key in list(new_req.unredirected_hdrs.keys()):
                if key.lower() == "authorization":
                    del new_req.unredirected_hdrs[key]
        return new_req


def api_request(
    method: str,
    url: str,
    token: str,
    body: Optional[Dict[str, Any]] = None,
    allow_404: bool = False,
    retries: int = 3,
    timeout: int = 120,
) -> Tuple[int, Any]:
    data = None
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.cnb.api+json",
        "User-Agent": USER_AGENT,
    }
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        headers["Content-Type"] = "application/json"

    last_err: Optional[Exception] = None
    safe_url = redact_url(url, token)
    for attempt in range(1, retries + 1):
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
                if not raw.strip():
                    return resp.status, None
                try:
                    return resp.status, json.loads(raw)
                except json.JSONDecodeError:
                    return resp.status, raw
        except urllib.error.HTTPError as e:
            raw = e.read().decode("utf-8", errors="replace")
            if allow_404 and e.code == 404:
                return 404, None
            if e.code in (408, 429, 500, 502, 503, 504) and attempt < retries:
                wait = attempt * 3
                eprint(f"提示：{method} {safe_url} 返回HTTP {e.code}，{wait}s后重试（{attempt}/{retries}）")
                time.sleep(wait)
                continue
            raise RuntimeError(f"CNB API请求失败：{method} {safe_url} -> HTTP {e.code}: {redact(raw[:500], token)}")
        except (urllib.error.URLError, TimeoutError, OSError) as e:
            last_err = e
            if attempt < retries:
                wait = attempt * 3
                eprint(f"提示：{method} {safe_url} 网络错误（{redact(str(e), token)}），{wait}s后重试（{attempt}/{retries}）")
                time.sleep(wait)
                continue
    raise RuntimeError(f"CNB API请求失败：{method} {safe_url} -> {redact(str(last_err), token)}")


def encode_repo(repo: str) -> str:
    return "/".join(urllib.parse.quote(part, safe="") for part in repo.strip("/").split("/"))


def get_release_by_tag(api_base: str, token: str, repo: str, tag: str) -> Optional[Dict[str, Any]]:
    rpath = encode_repo(repo)
    qtag = urllib.parse.quote(tag, safe="")
    status, data = api_request("GET", f"{api_base}/{rpath}/-/releases/tags/{qtag}", token, allow_404=True)
    if status == 404:
        return None
    if not isinstance(data, dict):
        raise RuntimeError(f"意外的Release响应格式：{type(data).__name__}")
    return data


def asset_map(rel: Dict[str, Any]) -> Dict[str, Dict[str, Any]]:
    assets = rel.get("assets") or []
    return {a["name"]: a for a in assets if isinstance(a, dict) and a.get("name")}


def put_file_presigned(upload_url: str, local_path: str, file_size: int, retries: int = 3) -> None:
    """分块流式PUT文件至预签名对象存储URL，严禁发送Authorization头。"""
    parsed = urllib.parse.urlparse(upload_url)
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        raise RuntimeError(f"非法的upload_url协议或域名：{parsed.scheme}://{parsed.netloc}")
    target = parsed.path or "/"
    if parsed.query:
        target = f"{target}?{parsed.query}"

    last_err: Optional[Exception] = None
    for attempt in range(1, retries + 1):
        conn: Optional[http.client.HTTPConnection] = None
        try:
            if parsed.scheme == "https":
                conn = http.client.HTTPSConnection(parsed.netloc, timeout=600, context=ssl.create_default_context())
            else:
                conn = http.client.HTTPConnection(parsed.netloc, timeout=600)
            conn.putrequest("PUT", target)
            conn.putheader("Content-Type", "application/octet-stream")
            conn.putheader("Content-Length", str(file_size))
            conn.putheader("User-Agent", USER_AGENT)
            conn.endheaders()
            with open(local_path, "rb") as f:
                while True:
                    chunk = f.read(CHUNK_SIZE)
                    if not chunk:
                        break
                    conn.send(chunk)
            resp = conn.getresponse()
            body = resp.read().decode("utf-8", errors="replace")
            if 200 <= resp.status < 300:
                return
            if resp.status in (408, 429, 500, 502, 503, 504) and attempt < retries:
                wait = attempt * 5
                eprint(f"提示：预签名PUT返回HTTP {resp.status}，{wait}s后重试（{attempt}/{retries}）")
                time.sleep(wait)
                continue
            raise RuntimeError(f"预签名PUT失败：HTTP {resp.status}: {body[:400]}")
        except (http.client.HTTPException, TimeoutError, OSError) as e:
            last_err = e
            if attempt < retries:
                wait = attempt * 5
                eprint(f"提示：预签名PUT异常（{e}），{wait}s后重试（{attempt}/{retries}）")
                time.sleep(wait)
                continue
        finally:
            if conn is not None:
                try:
                    conn.close()
                except OSError:
                    pass
    raise RuntimeError(f"预签名PUT失败（已重试{retries}次）：{last_err}")


def append_ttl_if_missing(url: str, ttl: Optional[int]) -> str:
    if ttl is None:
        return url
    parsed = urllib.parse.urlparse(url)
    qs = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
    if "ttl" in qs:
        return url
    new_query = f"{parsed.query}&ttl={ttl}" if parsed.query else f"ttl={ttl}"
    return urllib.parse.urlunparse(parsed._replace(query=new_query))


def cmd_ensure_release(args: argparse.Namespace) -> int:
    api_base, _, token = get_env_config()
    existing = get_release_by_tag(api_base, token, args.repo, args.tag)
    if existing is not None:
        existing_pre = bool(existing.get("prerelease"))
        want_pre = bool(args.prerelease)
        if existing_pre != want_pre:
            raise SystemExit(
                f"错误：Release {args.repo}@{args.tag} 已存在且 prerelease={existing_pre} "
                f"与请求 prerelease={want_pre} 冲突，拒绝复用"
            )
        eprint(f"已存在Release：{args.repo}@{args.tag}（id={existing.get('id')}）")
        print(json.dumps(existing, ensure_ascii=False, indent=2))
        return 0

    body_text = args.body or ""
    if args.body_file:
        with open(args.body_file, "r", encoding="utf-8") as f:
            body_text = f.read()

    payload: Dict[str, Any] = {
        "tag_name": args.tag,
        "name": args.name or args.tag,
        "body": body_text,
        "draft": bool(args.draft),
        "prerelease": bool(args.prerelease),
    }
    if args.target:
        payload["target_commitish"] = args.target
    if args.make_latest:
        payload["make_latest"] = args.make_latest

    rpath = encode_repo(args.repo)
    _, created = api_request("POST", f"{api_base}/{rpath}/-/releases", token, body=payload)
    eprint(f"已创建Release：{args.repo}@{args.tag}（id={created.get('id')}）")
    print(json.dumps(created, ensure_ascii=False, indent=2))
    return 0


def cmd_check(args: argparse.Namespace) -> int:
    api_base, _, token = get_env_config()
    rel = get_release_by_tag(api_base, token, args.repo, args.tag)
    if rel is None:
        eprint(f"Release {args.repo}@{args.tag} 不存在，无冲突")
        return 0

    existing = asset_map(rel)
    conflict = False
    for path in args.files:
        if not os.path.isfile(path):
            raise SystemExit(f"错误：文件不存在：{path}")
        name = os.path.basename(path)
        asset = existing.get(name)
        if not asset:
            eprint(f"  [新增] {name}")
            continue
        local_sha = sha256_file(path)
        remote_algo = (asset.get("hash_algo") or "").lower()
        remote_sha = (asset.get("hash_value") or "").lower()
        if remote_algo == "sha256" and remote_sha == local_sha:
            eprint(f"  [相同] {name}（sha256={local_sha[:16]}）")
        elif remote_algo != "sha256" or not remote_sha:
            eprint(f"  [冲突] {name}（远端已存在但缺少sha256元数据）")
            conflict = True
        else:
            eprint(f"  [冲突] {name}（本地{local_sha[:16]} != 远端{remote_sha[:16]}）")
            conflict = True
    return 1 if conflict else 0


def cmd_upload(args: argparse.Namespace) -> int:
    api_base, web_base, token = get_env_config()
    rel = get_release_by_tag(api_base, token, args.repo, args.tag)
    if rel is None:
        raise SystemExit(f"错误：Release不存在：{args.repo}@{args.tag}，请先执行ensure-release")
    release_id = str(rel["id"])
    existing = asset_map(rel)
    rpath = encode_repo(args.repo)
    ttl = args.ttl

    if args.no_overwrite_diff:
        for path in args.files:
            if not os.path.isfile(path):
                raise SystemExit(f"错误：文件不存在：{path}")
            name = os.path.basename(path)
            asset = existing.get(name)
            if asset:
                local_sha = sha256_file(path)
                remote_algo = (asset.get("hash_algo") or "").lower()
                remote_sha = (asset.get("hash_value") or "").lower()
                if remote_algo != "sha256" or remote_sha != local_sha:
                    raise SystemExit(
                        f"错误：同名附件内容不同，拒绝覆盖（REL-13）：{name} "
                        f"（本地{local_sha[:16]} != 远端{remote_sha[:16] or '未知'}）"
                    )

    def _upload_one(path: str) -> str:
        name = os.path.basename(path)
        size = os.path.getsize(path)
        local_sha = sha256_file(path)
        asset = existing.get(name)
        if asset and args.no_overwrite_diff:
            remote_algo = (asset.get("hash_algo") or "").lower()
            remote_sha = (asset.get("hash_value") or "").lower()
            if remote_algo == "sha256" and remote_sha == local_sha:
                url = asset.get("browser_download_url") or f"{web_base}/{args.repo}/-/releases/download/{args.tag}/{name}"
                return f"SKIP {name} size={size} sha256={local_sha} url={url}"

        req_body: Dict[str, Any] = {
            "asset_name": name,
            "size": size,
            "overwrite": bool(args.overwrite),
            "ttl": ttl,
        }
        _, url_info = api_request(
            "POST",
            f"{api_base}/{rpath}/-/releases/{urllib.parse.quote(release_id, safe='')}/asset-upload-url",
            token,
            body=req_body,
        )
        if not isinstance(url_info, dict) or not url_info.get("upload_url") or not url_info.get("verify_url"):
            raise RuntimeError(f"获取上传地址响应缺少upload_url或verify_url：{url_info}")

        upload_url = url_info["upload_url"]
        verify_url = url_info["verify_url"]
        if verify_url.startswith("/"):
            verify_url = f"{api_base}{verify_url}"
        verify_url = append_ttl_if_missing(verify_url, ttl)

        eprint(f"上传：{name}（{size}字节，sha256={local_sha[:16]}）...")
        put_file_presigned(upload_url, path, size)
        _, verified = api_request("POST", verify_url, token, timeout=300)

        dl_url = f"{web_base}/{args.repo}/-/releases/download/{args.tag}/{urllib.parse.quote(name, safe='')}"
        if isinstance(verified, dict) and verified.get("browser_download_url"):
            dl_url = verified["browser_download_url"]
        return f"OK {name} size={size} sha256={local_sha} url={dl_url}"

    for path in args.files:
        if not os.path.isfile(path):
            raise SystemExit(f"错误：文件不存在：{path}")

    if args.jobs <= 1 or len(args.files) <= 1:
        for path in args.files:
            print(_upload_one(path), flush=True)
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
            for line in pool.map(_upload_one, args.files):
                print(line, flush=True)

    return 0


def cmd_download(args: argparse.Namespace) -> int:
    api_base, web_base, token = get_env_config()
    rel = get_release_by_tag(api_base, token, args.repo, args.tag)
    if rel is None:
        raise SystemExit(f"错误：Release不存在：{args.repo}@{args.tag}")
    existing = asset_map(rel)
    want_names = args.assets if args.assets else list(existing.keys())
    if not want_names:
        raise SystemExit(f"错误：Release {args.repo}@{args.tag} 没有任何附件")

    for name in want_names:
        if name not in existing:
            raise SystemExit(f"错误：Release {args.repo}@{args.tag} 中未找到附件：{name}")

    os.makedirs(args.out, exist_ok=True)

    def _download_one(name: str) -> None:
        asset = existing[name]
        opener = urllib.request.build_opener(_NoAuthRedirectHandler())
        url = asset.get("url") or asset.get("browser_download_url") or (
            f"{web_base}/{args.repo}/-/releases/download/{args.tag}/{urllib.parse.quote(name, safe='')}"
        )
        dst = os.path.join(args.out, name)
        tmp = f"{dst}.part"
        eprint(f"下载：{name}...")

        last_err: Optional[Exception] = None
        for attempt in range(1, 4):
            try:
                req = urllib.request.Request(
                    url,
                    headers={"Authorization": f"Bearer {token}", "User-Agent": USER_AGENT},
                    method="GET",
                )
                with opener.open(req, timeout=600) as resp, open(tmp, "wb") as out:
                    while True:
                        chunk = resp.read(CHUNK_SIZE)
                        if not chunk:
                            break
                        out.write(chunk)
                break
            except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError, OSError) as e:
                last_err = e
                if attempt < 3:
                    wait = attempt * 5
                    eprint(f"提示：下载{name}失败（{redact(str(e), token)}），{wait}s后重试")
                    time.sleep(wait)
                    continue
                raise RuntimeError(f"下载{name}失败：{redact(str(last_err), token)}")

        os.replace(tmp, dst)
        remote_algo = (asset.get("hash_algo") or "").lower()
        remote_sha = (asset.get("hash_value") or "").lower()
        if remote_algo == "sha256" and remote_sha:
            local_sha = sha256_file(dst)
            if local_sha != remote_sha:
                raise SystemExit(f"错误：{name} SHA-256校验不符（本地{local_sha} != 远端{remote_sha}）")
            eprint(f"  校验通过：{name}（{remote_sha[:16]}）")
        else:
            eprint(f"  已下载：{name}（{os.path.getsize(dst)}字节，远端无sha256）")

    if args.jobs <= 1 or len(want_names) <= 1:
        for name in want_names:
            _download_one(name)
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
            list(pool.map(_download_one, want_names))
    return 0


def _run_git(cmd: List[str], token: str, cwd: Optional[str] = None, check: bool = True) -> subprocess.CompletedProcess:
    env = os.environ.copy()
    env["GIT_TERMINAL_PROMPT"] = "0"
    proc = subprocess.run(cmd, cwd=cwd, env=env, text=True, capture_output=True)
    if check and proc.returncode != 0:
        out = redact((proc.stdout or "") + "\n" + (proc.stderr or ""), token).strip()
        raise RuntimeError(f"git命令失败（rc={proc.returncode}）：{out[:800]}")
    return proc


def cmd_publish_git(args: argparse.Namespace) -> int:
    _, web_base, token = get_env_config()
    parsed = urllib.parse.urlparse(web_base)
    auth_url = urllib.parse.urlunparse(parsed._replace(
        netloc=f"cnb:{urllib.parse.quote(token, safe='')}@{parsed.netloc}",
        path=f"/{args.repo.strip('/')}.git",
    ))

    mappings: List[Tuple[str, str]] = []
    for spec in args.mappings:
        if ":" not in spec:
            raise SystemExit(f"错误：映射参数须为 <本地文件>:<仓库相对路径>，实际为：{spec}")
        src, rel = spec.split(":", 1)
        rel = rel.lstrip("/")
        if not src or not rel or ".." in rel.split("/"):
            raise SystemExit(f"错误：非法的映射参数：{spec}")
        if not os.path.isfile(src):
            raise SystemExit(f"错误：源文件不存在：{src}")
        mappings.append((src, rel))

    tmp = tempfile.mkdtemp(prefix="cnb-dist-git-")
    try:
        work = os.path.join(tmp, "repo")
        os.makedirs(work, exist_ok=True)
        _run_git(["git", "init", "-q"], token, cwd=work)
        _run_git(["git", "remote", "add", "origin", auth_url], token, cwd=work)

        # 探测目标分支是否已存在
        ls = _run_git(["git", "ls-remote", "--heads", "origin", f"refs/heads/{args.branch}"], token, cwd=work)
        if ls.stdout.strip():
            _run_git(["git", "fetch", "-q", "--depth", "1", "origin", f"refs/heads/{args.branch}"], token, cwd=work)
            _run_git(["git", "checkout", "-q", "-B", args.branch, "FETCH_HEAD"], token, cwd=work)
        else:
            _run_git(["git", "checkout", "-q", "--orphan", args.branch], token, cwd=work)

        for src, rel in mappings:
            dst = os.path.join(work, rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copyfile(src, dst)
            _run_git(["git", "add", "--", rel], token, cwd=work)

        diff = _run_git(["git", "diff", "--cached", "--quiet"], token, cwd=work, check=False)
        if diff.returncode == 0:
            eprint(f"无内容变更，跳过推送：{args.repo}@{args.branch}")
            return 0

        _run_git(["git", "config", "user.name", args.author_name], token, cwd=work)
        _run_git(["git", "config", "user.email", args.author_email], token, cwd=work)
        _run_git(["git", "commit", "-q", "-m", args.message], token, cwd=work)
        _run_git(["git", "push", "-q", "origin", f"HEAD:refs/heads/{args.branch}"], token, cwd=work)
        eprint(f"已推送{len(mappings)}个文件至{args.repo}@{args.branch}：{args.message}")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def cmd_prune(args: argparse.Namespace) -> int:
    if args.keep < 1:
        raise SystemExit("错误：--keep 必须 >= 1")
    api_base, _, token = get_env_config()
    rpath = encode_repo(args.repo)
    excludes = set(args.exclude_tag or [])
    matched: List[Dict[str, Any]] = []
    page = 1
    page_size = 50
    while True:
        _, data = api_request(
            "GET",
            f"{api_base}/{rpath}/-/releases?page={page}&page_size={page_size}",
            token,
        )
        items = data if isinstance(data, list) else []
        if not items:
            break
        for rel in items:
            tag = str(rel.get("tag_name") or "")
            if not tag.startswith(args.prefix):
                continue
            if args.prerelease_only and not bool(rel.get("prerelease")):
                continue
            matched.append(rel)
        if len(items) < page_size:
            break
        page += 1

    matched.sort(key=lambda r: str(r.get("published_at") or r.get("created_at") or ""), reverse=True)
    keep = matched[: args.keep]
    drop = [r for r in matched[args.keep :] if str(r.get("tag_name") or "") not in excludes]
    excluded_from_drop = [r for r in matched[args.keep :] if str(r.get("tag_name") or "") in excludes]
    keep.extend(excluded_from_drop)

    eprint(f"匹配前缀 {args.prefix!r} 共{len(matched)}个，保留{len(keep)}个，待删除{len(drop)}个")
    for rel in keep:
        eprint(f"  [保留] {rel.get('tag_name')} ({rel.get('published_at') or rel.get('created_at', '')})")
    for rel in drop:
        rid = str(rel.get("id"))
        tag = rel.get("tag_name")
        if args.go:
            api_request("DELETE", f"{api_base}/{rpath}/-/releases/{urllib.parse.quote(rid, safe='')}", token)
            eprint(f"  [已删] {tag} (id={rid})")
        else:
            eprint(f"  [计划删除] {tag} (id={rid})（加--go执行删除）")
    return 0


def cmd_prune_assets(args: argparse.Namespace) -> int:
    if not args.keep_manifest:
        raise SystemExit("错误：prune-assets 必须至少指定一个 --keep-manifest")
    keep_names = set()
    for mf in args.keep_manifest:
        if not os.path.isfile(mf):
            raise SystemExit(f"错误：清单文件不存在：{mf}")
        with open(mf, "r", encoding="utf-8") as f:
            for line in f:
                parts = line.strip().split()
                if len(parts) >= 2:
                    keep_names.add(parts[1].lstrip("*"))
    if not keep_names:
        raise SystemExit("错误：--keep-manifest 中未解析到任何保留文件名，拒绝清空全部资产")

    api_base, _, token = get_env_config()
    rel = get_release_by_tag(api_base, token, args.repo, args.tag)
    if rel is None:
        eprint(f"Release {args.repo}@{args.tag} 不存在，无需清理")
        return 0
    rid = str(rel["id"])
    rpath = encode_repo(args.repo)
    assets = rel.get("assets") or []
    to_drop = []
    for asset in assets:
        if not isinstance(asset, dict):
            continue
        name = str(asset.get("name") or "")
        if not name.startswith(args.prefix):
            continue
        if name in keep_names:
            continue
        to_drop.append(asset)

    eprint(f"{args.repo}@{args.tag} 匹配前缀 {args.prefix!r} 待清理旧资产 {len(to_drop)} 个（保留引用 {len(keep_names)} 个）")
    for asset in to_drop:
        aid = str(asset.get("id") or "")
        name = str(asset.get("name") or "")
        if not aid:
            eprint(f"  [跳过] {name}（缺少asset id）")
            continue
        if args.go:
            api_request(
                "DELETE",
                f"{api_base}/{rpath}/-/releases/{urllib.parse.quote(rid, safe='')}/assets/{urllib.parse.quote(aid, safe='')}",
                token,
            )
            eprint(f"  [已删] {name} (id={aid})")
        else:
            eprint(f"  [计划删除] {name} (id={aid})（加--go执行删除）")
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="CNB Release与分发仓库辅助工具")
    sub = p.add_subparsers(dest="cmd", required=True)

    sp = sub.add_parser("ensure-release", help="按tag查询或创建Release")
    sp.add_argument("--repo", required=True)
    sp.add_argument("--tag", required=True)
    sp.add_argument("--target", default="")
    sp.add_argument("--name", default="")
    sp.add_argument("--body", default="")
    sp.add_argument("--body-file", default="")
    sp.add_argument("--draft", action="store_true")
    sp.add_argument("--prerelease", action="store_true")
    sp.add_argument("--make-latest", choices=["true", "false", "legacy"], default="")
    sp.set_defaults(func=cmd_ensure_release)

    sp = sub.add_parser("upload", help="上传一个或多个Release附件")
    sp.add_argument("--repo", required=True)
    sp.add_argument("--tag", required=True)
    sp.add_argument("--ttl", type=int, default=0, help="保留天数（0为永久，最大180）")
    sp.add_argument("--overwrite", action="store_true")
    sp.add_argument("--no-overwrite-diff", action="store_true", help="同名附件SHA-256相同则跳过，不同则报错（REL-13）")
    sp.add_argument("--jobs", type=int, default=1, help="并发上传线程数（默认1）")
    sp.add_argument("files", nargs="+")
    sp.set_defaults(func=cmd_upload)

    sp = sub.add_parser("check", help="核对远端同名附件是否与本地字节一致（REL-13）")
    sp.add_argument("--repo", required=True)
    sp.add_argument("--tag", required=True)
    sp.add_argument("files", nargs="+")
    sp.set_defaults(func=cmd_check)

    sp = sub.add_parser("download", help="下载Release附件并校验SHA-256")
    sp.add_argument("--repo", required=True)
    sp.add_argument("--tag", required=True)
    sp.add_argument("--out", required=True)
    sp.add_argument("--jobs", type=int, default=1, help="并发下载线程数（默认1）")
    sp.add_argument("assets", nargs="*")
    sp.set_defaults(func=cmd_download)

    sp = sub.add_parser("publish-git", help="将文件提交并推送到分发仓库分支")
    sp.add_argument("--repo", required=True)
    sp.add_argument("--branch", default="main")
    sp.add_argument("--message", required=True)
    sp.add_argument("--author-name", default="gaokun-android-ci")
    sp.add_argument("--author-email", default="ci@noreply.cnb.cool")
    sp.add_argument("mappings", nargs="+", help="<本地文件>:<仓库相对路径>")
    sp.set_defaults(func=cmd_publish_git)

    sp = sub.add_parser("prune", help="按tag前缀保留最新N个Release")
    sp.add_argument("--repo", required=True)
    sp.add_argument("--prefix", required=True)
    sp.add_argument("--keep", type=int, required=True)
    sp.add_argument("--prerelease-only", action="store_true", help="仅匹配prerelease=true的Release")
    sp.add_argument("--exclude-tag", action="append", default=[], help="永久排除指定tag（可重复）")
    sp.add_argument("--go", action="store_true")
    sp.set_defaults(func=cmd_prune)

    sp = sub.add_parser("prune-assets", help="按前缀清理未被sha256清单引用的旧资产")
    sp.add_argument("--repo", required=True)
    sp.add_argument("--tag", required=True)
    sp.add_argument("--prefix", required=True)
    sp.add_argument("--keep-manifest", action="append", default=[], help="保留清单文件路径（可重复）")
    sp.add_argument("--go", action="store_true")
    sp.set_defaults(func=cmd_prune_assets)

    return p


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    try:
        return args.func(args)
    except RuntimeError as e:
        eprint(f"错误：{e}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
