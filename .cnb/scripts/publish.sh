#!/usr/bin/env bash
# 零重建晋升发布：将私有构建仓的候选Release验证后发布至CNB公开分发仓。
#
# 严格遵循顺序：
#   1. 从私有候选Release下载产物（含 accept-report.txt）
#   2. 校验 install-artifacts.sha256、super.img.zst、A档验收闸门与发版说明
#   3. REL-13 检查公开分发仓目标tag无内容冲突的同名附件
#   4. 上传全部产物至公开分发仓 Release v<GK3_VERSION>（--ttl 0）
#   5. 校验当前公开 ota/gaokun3.json 防回退后，将 relnotes/ 与 ota/gaokun3.json 单提交原子推送至 main 分支
#   6. 匿名不跟随重定向 GET 校验公开 raw 清单返回 HTTP 200 且内容匹配本次发布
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
TAG_PREFIX="candidate-v${VER_NUM}-"
case "$STAGING_TAG" in
    "${TAG_PREFIX}"*) TAG_UTC="${STAGING_TAG#"$TAG_PREFIX"}" ;;
    *) die "GK3_STAGING_TAG（$STAGING_TAG）必须以 ${TAG_PREFIX} 开头（拒绝非候选或版本不匹配的标签）" ;;
esac
[[ "$TAG_UTC" =~ ^[0-9]+$ ]] || die "GK3_STAGING_TAG 时间戳后缀不合法：$STAGING_TAG"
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

echo "=== 2. 校验完整性、版本绑定、A档验收报告与发版说明 ==="
for req in SHA256SUMS install-artifacts.sha256 gaokun3.json boot.img super.img.zst \
    system-build.prop vendor-build.prop kernel-source.txt kernel-config.txt \
    kernel-patches.tar.gz crdroid-manifest.xml; do
    [ -f "$DL/$req" ] || die "候选Release缺少必需文件：$req"
done

(
    cd "$DL"
    sha256sum -c SHA256SUMS
    sha256sum -c install-artifacts.sha256
    zstd -t super.img.zst
)
ok "候选包 SHA256SUMS、安装产物校验和与 zstd 完整性通过"

read -r ZIP_NAME JTS ZIP_SHA < <(python3 -I - "$DL/gaokun3.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
r = d["response"][0]
print(r["filename"], r["timestamp"], r.get("id", ""))
PY
)
[ -n "$ZIP_NAME" ] && [ -f "$DL/$ZIP_NAME" ] || die "候选Release缺少OTA包：${ZIP_NAME:-<未知>}"

SYS_UTC=$(sed -n 's/^ro\.build\.date\.utc=//p' "$DL/system-build.prop" | head -n 1 || true)
[ "$SYS_UTC" = "$JTS" ] || die "gaokun3.json timestamp=$JTS 与 system-build.prop ro.build.date.utc=${SYS_UTC:-<无>} 不一致"
[ "$SYS_UTC" = "$TAG_UTC" ] || die "候选标签时间戳=$TAG_UTC 与 system-build.prop ro.build.date.utc=$SYS_UTC 不一致"
UTC=$SYS_UTC

VENDOR_VER=$(sed -n 's/^ro\.vendor\.gaokun3\.version=//p' "$DL/vendor-build.prop" | tail -n 1 || true)
grep -Fqx "ro.vendor.gaokun3.version=${VER_NUM}" "$DL/vendor-build.prop" \
    || die "vendor-build.prop 中 ro.vendor.gaokun3.version=${VENDOR_VER:-<无>} 与 GK3_VERSION=${VER_NUM} 不一致"
ok "版本与构建时间戳三方一致：v${VER_NUM} / $UTC（$ZIP_NAME）"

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

# 收集公开Release要上传的载荷与GPL源码附件（kernel-source.txt/kernel-config.txt/kernel-patches.tar.gz/crdroid-manifest.xml 已强校验存在）
ASSETS=(
    "$DL/$ZIP_NAME"
    "$DL/boot.img"
    "$DL/super.img.zst"
    "$DL/install-artifacts.sha256"
    "$DL/kernel-source.txt"
    "$DL/kernel-config.txt"
    "$DL/kernel-patches.tar.gz"
    "$DL/crdroid-manifest.xml"
)
[ -f "$DL/kernel-base-patches.tar.gz" ] && ASSETS+=("$DL/kernel-base-patches.tar.gz")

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

echo "=== 5. 防回退校验并单提交原子更新 relnotes/ 与 ota/gaokun3.json 至 $DIST_REPO@main ==="
RAW_URL="${CNB_WEB}/${DIST_REPO}/-/git/raw/main/ota/gaokun3.json"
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

if [ "${GK3_ALLOW_OTA_DOWNGRADE:-0}" != "1" ]; then
    CUR_RESP=$(curl -sS --connect-timeout 15 --max-time 30 -w "\n%{http_code}" "$RAW_URL" || true)
    CUR_CODE=$(printf '%s\n' "$CUR_RESP" | tail -n 1)
    CUR_BODY=$(printf '%s\n' "$CUR_RESP" | sed '$d')
    if [ "$CUR_CODE" = "200" ]; then
        printf '%s' "$CUR_BODY" | python3 -I - "$UTC" "$ZIP_NAME" "$DL/gaokun3.json" <<'PY'
import json, sys
new_utc = int(sys.argv[1])
new_file = sys.argv[2]
new_doc = json.load(open(sys.argv[3], encoding="utf-8"))
new_id = str(new_doc["response"][0].get("id") or "")
cur_doc = json.load(sys.stdin)
cur_r = cur_doc["response"][0]
cur_utc = int(cur_r["timestamp"])
cur_file = str(cur_r.get("filename") or "")
cur_id = str(cur_r.get("id") or "")
if new_utc < cur_utc:
    sys.exit(f"拒绝回退公开OTA清单：新timestamp={new_utc} < 当前线上timestamp={cur_utc}（确需回退请设GK3_ALLOW_OTA_DOWNGRADE=1）")
if new_utc == cur_utc and (new_file != cur_file or new_id != cur_id):
    sys.exit(f"拒绝覆盖同时间戳但不同产物的公开OTA清单：{cur_file}({cur_id}) -> {new_file}({new_id})")
print(f"  防回退校验通过：线上timestamp={cur_utc} -> 新timestamp={new_utc}")
PY
    elif [ "$CUR_CODE" = "404" ]; then
        echo "  当前公开OTA清单尚不存在（404），允许首次发布"
    else
        die "无法读取当前公开OTA清单做防回退校验（HTTP ${CUR_CODE:-curl_err}）"
    fi
else
    echo "注意：GK3_ALLOW_OTA_DOWNGRADE=1，跳过OTA时间戳防回退拦截"
fi

GIT_MAPS=(
    "$RN_EN:relnotes/v${VER_NUM}.md"
    "$RN_LATEST:relnotes/latest.md"
    "$INSTALL_DOC:relnotes/INSTALL.md"
    "$DL/gaokun3.json:ota/gaokun3.json"
)
if [ -f "$RN_ZH" ]; then
    GIT_MAPS+=("$RN_ZH:relnotes/v${VER_NUM}.zh-CN.md")
fi
python3 -I "$REPO/scripts/cnb-release.py" publish-git \
    --repo "$DIST_REPO" \
    --branch main \
    --message "release: publish ${RELEASE_TAG} (${UTC})" \
    "${GIT_MAPS[@]}"
ok "relnotes/ 与 ota/gaokun3.json 已单提交原子更新"

echo "=== 6. 匿名GET校验公开清单无3xx重定向且内容一致 ==="
GET_RESP=$(curl -sS --connect-timeout 15 --max-time 30 -w "\n%{http_code}" "$RAW_URL")
GET_CODE=$(printf '%s\n' "$GET_RESP" | tail -n 1)
GET_BODY=$(printf '%s\n' "$GET_RESP" | sed '$d')
echo "GET $RAW_URL -> HTTP $GET_CODE"
[ "$GET_CODE" = "200" ] || die "公开OTA清单未返回HTTP 200（可能出现3xx重定向或仓库非公开）：HTTP $GET_CODE"
printf '%s' "$GET_BODY" | python3 -I - "$UTC" "$DL_URL" "$ZIP_NAME" <<'PY'
import json, sys
want_utc, want_url, want_file = int(sys.argv[1]), sys.argv[2], sys.argv[3]
d = json.load(sys.stdin)
r = d["response"][0]
got_utc = int(r["timestamp"])
got_url = str(r.get("download") or "")
got_file = str(r.get("filename") or "")
assert got_utc == want_utc, f"timestamp不符：{got_utc} != {want_utc}"
assert got_url == want_url, f"download不符：{got_url} != {want_url}"
assert got_file == want_file, f"filename不符：{got_file} != {want_file}"
print(f"  线上清单内容核对通过：timestamp={got_utc}, filename={got_file}")
PY
ok "公开OTA清单直链返回200且内容匹配，无重定向"
