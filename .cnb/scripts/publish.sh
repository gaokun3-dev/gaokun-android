#!/usr/bin/env bash
# 零重建晋升发布：将私有构建仓的候选Release验证后发布至CNB公开分发仓。
#
# 严格遵循顺序：
#   1. 从私有候选Release下载产物（含 accept-report.txt）
#   2. 校验 install-artifacts.sha256、super.img.zst、A档验收闸门与发版说明
#   3. REL-13 检查公开分发仓目标tag无内容冲突的同名附件
#   4. 上传全部产物至公开分发仓 Release v<GK3_VERSION>（--ttl 0）
#   5. 推送 relnotes/ 至公开分发仓 main 分支
#   6. 改写 gaokun3.json 下载地址为公开Release直链，最后推送 ota/gaokun3.json 至 main 分支
#   7. 校验公开 raw 清单返回 HTTP 200（无3xx重定向）
#
# 必填环境变量：
#   GK3_STAGING_TAG   候选Release标签（如 candidate-v1.1.0-1797878839）
#   GK3_VERSION       发布版本号（如 1.1.0）
#   CNB_TOKEN         CNB访问令牌（需对 staging 仓有读权限，对 dist 仓有 code+release 写权限）
# 可选环境变量：
#   GK3_STAGING_REPO  默认 ${CNB_REPO_SLUG:-gzx7301/gaokun-android}
#   GK3_DIST_REPO     默认 gzx7301/gaokun-android-dist
#   GK3_OS_SDK_LEVEL  可选覆盖 gaokun3.json 中的 os_sdk_level
#   GK3_CNB_OVERWRITE 1=允许覆盖公开分发仓中内容不同的同名附件（REL-13）

set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
STAGING_REPO=${GK3_STAGING_REPO:-${CNB_REPO_SLUG:-gzx7301/gaokun-android}}
DIST_REPO=${GK3_DIST_REPO:-gzx7301/gaokun-android-dist}
CNB_WEB=${CNB_WEB_BASE:-https://cnb.cool}
STAGING_TAG=${GK3_STAGING_TAG:-}
VER_NUM=${GK3_VERSION:-}
OVERWRITE=${GK3_CNB_OVERWRITE:-0}

die() { echo "错误：$*" >&2; exit 1; }
ok()  { echo "通过：$*"; }

[ -n "$STAGING_TAG" ] || die "必须设置 GK3_STAGING_TAG"
[ -n "$VER_NUM" ] || die "必须设置 GK3_VERSION"
[ -n "${CNB_TOKEN:-}" ] || die "必须设置 CNB_TOKEN"

RELEASE_TAG="v${VER_NUM}"
RN_EN="$REPO/docs/relnotes/v${VER_NUM}.md"
RN_ZH="$REPO/docs/relnotes/v${VER_NUM}.zh-CN.md"
INSTALL_DOC="$REPO/docs/INSTALL.md"
[ -f "$REPO/docs/INSTALL.zh-CN.md" ] && INSTALL_DOC="$REPO/docs/INSTALL.zh-CN.md"

[ -f "$RN_EN" ] || die "缺少发版说明：$RN_EN"
[ -f "$INSTALL_DOC" ] || die "缺少安装文档：$INSTALL_DOC"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
DL="$WORK/staging"

echo "=== 1. 下载候选Release：$STAGING_REPO@$STAGING_TAG ==="
python3 -I "$REPO/scripts/cnb-release.py" download \
    --repo "$STAGING_REPO" \
    --tag "$STAGING_TAG" \
    --out "$DL"

echo "=== 2. 校验完整性、A档验收报告与发版说明 ==="
[ -f "$DL/install-artifacts.sha256" ] || die "候选Release缺少 install-artifacts.sha256"
[ -f "$DL/gaokun3.json" ] || die "候选Release缺少 gaokun3.json"
[ -f "$DL/boot.img" ] || die "候选Release缺少 boot.img"
[ -f "$DL/super.img.zst" ] || die "候选Release缺少 super.img.zst"

(
    cd "$DL"
    sha256sum -c install-artifacts.sha256
    zstd -t super.img.zst
)
ok "安装产物校验和与 zstd 完整性通过"

read -r ZIP_NAME UTC JTS < <(python3 -I - "$DL/gaokun3.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
r = d["response"][0]
print(r["filename"], r["timestamp"], r["timestamp"])
PY
)
[ -n "$ZIP_NAME" ] && [ -f "$DL/$ZIP_NAME" ] || die "候选Release缺少OTA包：${ZIP_NAME:-<未知>}"

if [ -f "$DL/system-build.prop" ]; then
    SYS_UTC=$(sed -n 's/^ro\.build\.date\.utc=//p' "$DL/system-build.prop" | head -n 1 || true)
    [ "$SYS_UTC" = "$JTS" ] || die "gaokun3.json timestamp=$JTS 与 system-build.prop ro.build.date.utc=${SYS_UTC:-<无>} 不一致"
    UTC=$SYS_UTC
fi
ok "构建时间戳一致：$UTC（$ZIP_NAME）"

ACC="$DL/accept-report.txt"
[ -f "$ACC" ] || die "候选Release缺少 accept-report.txt —— 请先上传通过的 scripts/accept.sh --stamp $UTC 报告"
L1=$(head -n 1 "$ACC")
case "$L1" in *profile=release*) ;; *) die "验收报告第一行不含 profile=release：$L1" ;; esac
case "$L1" in *只读*) die "验收报告为 --readonly 模式，不能用于正式发布：$L1" ;; esac
grep -Fqx "  [PASS] A1 ro.build.date.utc = $UTC" "$ACC" \
    || die "验收报告缺少 \"  [PASS] A1 ro.build.date.utc = $UTC\""
SUM=$(grep '^═══ 汇总：' "$ACC" | tail -n 1 || true)
[ -n "$SUM" ] || die "验收报告缺少汇总行"
case "$SUM" in *"FAIL 0 "*) ;; *) die "验收报告汇总不是 FAIL 0：$SUM" ;; esac
case "$SUM" in *"中断（adb 掉线）"*) die "验收报告中断（adb掉线）：$SUM" ;; esac
ok "A档验收报告通过：$SUM"

# 收集公开Release要上传的载荷与GPL源码附件
ASSETS=("$DL/$ZIP_NAME" "$DL/boot.img" "$DL/super.img.zst" "$DL/install-artifacts.sha256")
for f in kernel-source.txt kernel-config.txt kernel-patches.tar.gz kernel-base-patches.tar.gz crdroid-manifest.xml; do
    [ -f "$DL/$f" ] && ASSETS+=("$DL/$f")
done

echo "=== 3. REL-13 核对公开分发仓同名附件 ==="
if [ "$OVERWRITE" = "1" ]; then
    echo "注意：GK3_CNB_OVERWRITE=1，跳过冲突拦截"
else
    python3 -I "$REPO/scripts/cnb-release.py" check \
        --repo "$DIST_REPO" \
        --tag "$RELEASE_TAG" \
        "${ASSETS[@]}" || die "公开分发仓 $DIST_REPO@$RELEASE_TAG 存在内容不同的同名附件（REL-13）"
fi
ok "REL-13 核对通过"

echo "=== 4. 上传产物至公开分发仓 $DIST_REPO@$RELEASE_TAG ==="
RN_LATEST="$RN_EN"
[ -f "$RN_ZH" ] && RN_LATEST="$RN_ZH"

UPLOAD_FLAGS=(--ttl 0)
if [ "$OVERWRITE" = "1" ]; then
    UPLOAD_FLAGS+=(--overwrite)
else
    UPLOAD_FLAGS+=(--no-overwrite-diff)
fi

python3 -I "$REPO/scripts/cnb-release.py" ensure-release \
    --repo "$DIST_REPO" \
    --tag "$RELEASE_TAG" \
    --name "$RELEASE_TAG" \
    --body-file "$RN_EN" \
    --make-latest true >/dev/null

python3 -I "$REPO/scripts/cnb-release.py" upload \
    --repo "$DIST_REPO" \
    --tag "$RELEASE_TAG" \
    "${UPLOAD_FLAGS[@]}" \
    "${ASSETS[@]}"
ok "公开Release附件已全部上传"

echo "=== 5. 发布 relnotes/ 至 $DIST_REPO@main ==="
GIT_MAPS=(
    "$RN_EN:relnotes/v${VER_NUM}.md"
    "$RN_LATEST:relnotes/latest.md"
    "$INSTALL_DOC:relnotes/INSTALL.md"
)
if [ -f "$RN_ZH" ]; then
    GIT_MAPS+=("$RN_ZH:relnotes/v${VER_NUM}.zh-CN.md")
fi
python3 -I "$REPO/scripts/cnb-release.py" publish-git \
    --repo "$DIST_REPO" \
    --branch main \
    --message "relnotes: publish ${RELEASE_TAG}" \
    "${GIT_MAPS[@]}"
ok "relnotes/ 已更新"

echo "=== 6. 更新并发布 ota/gaokun3.json 至 $DIST_REPO@main ==="
DL_URL="${CNB_WEB}/${DIST_REPO}/-/releases/download/${RELEASE_TAG}/${ZIP_NAME}"
python3 -I - "$DL/gaokun3.json" "$DL_URL" "${GK3_OS_SDK_LEVEL:-}" <<'PY'
import json, sys
path, dl_url, sdk = sys.argv[1], sys.argv[2], sys.argv[3]
d = json.load(open(path, encoding="utf-8"))
r = d["response"][0]
r["download"] = dl_url
if sdk:
    print(f"  os_sdk_level {r.get('os_sdk_level')} -> {sdk}")
    r["os_sdk_level"] = int(sdk)
with open(path, "w", encoding="utf-8") as f:
    json.dump(d, f, indent=2, ensure_ascii=False)
    f.write("\n")
print(f"  download -> {dl_url}")
PY

python3 -I "$REPO/scripts/cnb-release.py" publish-git \
    --repo "$DIST_REPO" \
    --branch main \
    --message "ota: publish ${RELEASE_TAG} (${UTC})" \
    "$DL/gaokun3.json:ota/gaokun3.json"
ok "ota/gaokun3.json 已发布"

echo "=== 7. 校验公开清单无3xx重定向 ==="
RAW_URL="${CNB_WEB}/${DIST_REPO}/-/git/raw/main/ota/gaokun3.json"
STATUS_LINE=$(curl -sI --connect-timeout 15 --max-time 30 "$RAW_URL" | head -n 1 | tr -d '\r')
echo "HEAD $RAW_URL -> $STATUS_LINE"
echo "$STATUS_LINE" | grep -qE '^HTTP/[0-9.]+ 200\b' || die "公开OTA清单未返回HTTP 200（可能出现3xx重定向或仓库非公开）：$STATUS_LINE"
ok "公开OTA清单直链返回200，无重定向"
