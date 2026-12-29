#!/usr/bin/env bash
# CNB云构建主入口脚本。
#
# 支持模式（环境变量 GK3_BUILD_MODE）：
#   kernel-only   仅编译Linux 7.4内核与DTB，上传至私有仓Release，并做跨仓只读探测
#   warmup-repo   低核数预热/刷新 /cache/crdroid CoW缓存卷（仅执行 repo init/sync）
#   test          并行编译内核 + 同步crDroid 17.0 + 编译ROM，上传测试产物至私有仓Release
#   canary        并行编译内核 + 同步crDroid 17.0 + 编译非开发ROM，上传OTA/boot.img至公开分发仓Pre-release（滚动保留10个）
#   candidate     并行编译内核 + 同步crDroid 17.0 + 编译发布构建，经release.sh断言后上传候选Release
#
# 常用环境变量：
#   GK3_BUILD_MODE   kernel-only | warmup-repo | test | canary | candidate（默认 test）
#   GK3_SRC_BRANCH   来源分支名（仅用于展示与Release说明）
#   GK3_SRC_SHA      来源提交SHA（默认当前HEAD）
#   GK3_VERSION      项目版本号（candidate模式必填）
#   GK3_DEV_BUILD    1=开发构建（仅test模式允许）
#   GK3_RELEASE_TAG  可选统一Release标签（供GitHub Actions对齐CNB与GitHub两侧tag）
#   GK3_CANARY_KEEP  Canary公开Release滚动保留数量（默认 10）
#   GK3_NO_CCACHE    1=禁用ccache
#   GK3_CCACHE_MAX_SIZE           ccache容量上限（默认 80G）
#   GK3_CCACHE_UPLOAD_MIN_MISSES  命中已有ccache基线时触发L2重传的最低新增未命中数（默认 200）
#   GK3_FORCE_CCACHE_UPLOAD       1=强制刷新L2跨节点ccache快照
#   GK3_CLEAN_OUT          1=强制清空out/执行全量干净编译（candidate模式始终强制清空）
#   GK3_BUILD_JOBS         编译并发度（默认64核封顶48，其余取nproc）
#   GK3_REPO_CACHE_TAG     L2跨节点.repo快照Release标签（默认 cache-crdroid-17.0）
#   GK3_PACK_ONLY          1=仅在warmup-repo模式下打包上传本地已存在的.repo（跳过repo sync）
#   GK3_NO_REPO_CACHE      1=跳过从L2跨节点缓存恢复.repo
#   GK3_REQUIRE_REPO_CACHE 1=未命中L1且L2不可用时直接失败退出（避免高核数冷同步）
#   GK3_CCACHE_CACHE_TAG   L2跨节点ccache快照Release标签（默认 cache-ccache-17.0）
#   GK3_BLOBS_REPO   可选私有覆盖仓（默认 gzx7301/gaokun3-blobs）
#   GK3_DIST_REPO    公开分发仓（默认 gzx7301/gaokun-android-dist，仅用于跨仓探测）
#   CNB_REPO_SLUG    CNB自动注入的目标仓库（例如 gzx7301/gaokun-android）
#   CNB_TOKEN        CNB自动注入或密钥导入的访问令牌

set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
MODE=${GK3_BUILD_MODE:-test}
SRC_BRANCH=${GK3_SRC_BRANCH:-${CNB_BRANCH:-HEAD}}
SRC_SHA=${GK3_SRC_SHA:-$(git -C "$REPO" rev-parse HEAD)}
SHORT_SHA=${SRC_SHA:0:8}
GK3_VER=${GK3_VERSION:-}
DEV_BUILD=${GK3_DEV_BUILD:-0}
RELEASE_TAG=${GK3_RELEASE_TAG:-}
CANARY_KEEP=${GK3_CANARY_KEEP:-10}
NO_CCACHE=${GK3_NO_CCACHE:-0}
CLEAN_OUT=${GK3_CLEAN_OUT:-0}
REPO_CACHE_TAG=${GK3_REPO_CACHE_TAG:-cache-crdroid-17.0}
PACK_ONLY=${GK3_PACK_ONLY:-0}
NO_REPO_CACHE=${GK3_NO_REPO_CACHE:-0}
REQUIRE_REPO_CACHE=${GK3_REQUIRE_REPO_CACHE:-0}
CCACHE_CACHE_TAG=${GK3_CCACHE_CACHE_TAG:-cache-ccache-17.0}
CCACHE_MAX_SIZE=${GK3_CCACHE_MAX_SIZE:-80G}
CCACHE_UPLOAD_MIN_MISSES=${GK3_CCACHE_UPLOAD_MIN_MISSES:-200}
FORCE_CCACHE_UPLOAD=${GK3_FORCE_CCACHE_UPLOAD:-0}
BLOBS_REPO=${GK3_BLOBS_REPO:-gzx7301/gaokun3-blobs}
DIST_REPO=${GK3_DIST_REPO:-gzx7301/gaokun-android-dist}
TARGET_REPO=${CNB_REPO_SLUG:-gzx7301/gaokun-android}
CNB_WEB=${CNB_WEB_BASE:-https://cnb.cool}
STAMP=$(date -u +%Y%m%d-%H%M)

# 选择可用空间最大的构建根目录
pick_workdir() {
    local best="" best_avail=0 cand avail
    for cand in "${GK3_WORKDIR:-}" /workspace/gk3-work /build/gk3-work /tmp/gk3-work; do
        [ -n "$cand" ] || continue
        local parent="$cand"
        while [ ! -d "$parent" ] && [ "$parent" != "/" ]; do
            parent=$(dirname "$parent")
        done
        avail=$(df -Pk "$parent" 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)
        if [ "${avail:-0}" -gt "$best_avail" ]; then
            best=$cand
            best_avail=$avail
        fi
    done
    echo "$best"
}

W=$(pick_workdir)
mkdir -p "$W"
LOG=$W/build.log
exec > >(tee -a "$LOG") 2>&1

die() { echo "错误：$*" >&2; exit 1; }

echo "=== CNB build environment diagnostics ==="
echo "mode=$MODE target_repo=$TARGET_REPO branch=$SRC_BRANCH sha=$SRC_SHA version=${GK3_VER:-<unset>} dev_build=$DEV_BUILD no_ccache=$NO_CCACHE ccache_max_size=$CCACHE_MAX_SIZE clean_out=$CLEAN_OUT repo_cache_tag=$REPO_CACHE_TAG pack_only=$PACK_ONLY require_repo_cache=$REQUIRE_REPO_CACHE"
uname -a
echo "nproc=$(nproc)"
free -h || true
df -h
echo "workdir=$W"
for d in /cache /cache/crdroid /cache/ccache; do
    if [ -d "$d" ]; then
        echo "cache_dir $d: exists ($(du -sh "$d" 2>/dev/null | cut -f1 || echo '?'))"
    else
        echo "cache_dir $d: absent"
    fi
done
echo "========================================="

case "$MODE" in
    kernel-only|warmup-repo|test|canary|candidate) ;;
    *) die "未知的 GK3_BUILD_MODE：$MODE（可选 kernel-only / warmup-repo / test / canary / candidate）" ;;
esac

if [ "$MODE" = "candidate" ]; then
    [ -n "$GK3_VER" ] || die "candidate模式必须设置 GK3_VERSION"
    [ "$DEV_BUILD" != "1" ] || die "candidate模式不允许 GK3_DEV_BUILD=1"
fi

if [ "$MODE" = "canary" ]; then
    [ "$DEV_BUILD" != "1" ] || die "canary模式不允许 GK3_DEV_BUILD=1"
fi

[ -n "${CNB_TOKEN:-}" ] || die "未检测到环境变量 CNB_TOKEN"

# 只读跨仓探测（不输出token）
probe_cross_repo() {
    local slug=$1
    local out
    echo "--- probe cross-repo read: $slug ---"
    if out=$(GIT_TERMINAL_PROMPT=0 git ls-remote "https://cnb:${CNB_TOKEN}@${CNB_WEB#https://}/${slug}.git" 2>&1); then
        if [ -z "$out" ]; then
            echo "probe $slug: OK (accessible, empty repository)"
        else
            echo "probe $slug: OK ($(echo "$out" | wc -l | tr -d ' ') refs)"
        fi
    else
        echo "probe $slug: FAILED ($(echo "$out" | sed "s/${CNB_TOKEN}/***/g" | tr '\n' ' ' | cut -c1-240))"
    fi
}

# ------------------------------ kernel-only ------------------------------
if [ "$MODE" = "kernel-only" ]; then
    echo "=== stage: kernel-only ==="
    K=$W/kernel
    mkdir -p "$K"
    bash "$REPO/.cnb/scripts/build-kernel.sh" "$REPO" "$K" 2>&1 | tee "$K/kernel.log"

    ART=$W/artifacts
    mkdir -p "$ART"
    cp "$K/vmlinuz.efi" "$K/gaokun3.dtb" "$K/kernel-config.txt" "$K/kernel.log" "$ART/"
    ( cd "$ART" && sha256sum vmlinuz.efi gaokun3.dtb kernel-config.txt > SHA256SUMS )

    TAG="kernel-${STAMP}-${SHORT_SHA}"
    K_REL=$(grep '^KERNEL_RELEASE=' "$K/kernel.log" | tail -n 1 | cut -d= -f2- || true)
    K_SRC=$(grep '^KERNEL_SOURCE=' "$K/kernel.log" | tail -n 1 | cut -d= -f2- || true)
    cat > "$W/release-body.md" <<EOF
CNB kernel-only smoke build for \`gaokun3\`.

- Source branch: \`${SRC_BRANCH}\`
- Source commit: \`${SRC_SHA}\`
- Kernel release: \`${K_REL:-unknown}\`
- Kernel source: \`${K_SRC:-unknown}\`
- Build URL: ${CNB_BUILD_WEB_URL:-N/A}
EOF

    probe_cross_repo "$BLOBS_REPO"
    probe_cross_repo "$DIST_REPO"

    echo "=== stage: upload kernel release ($TARGET_REPO@$TAG) ==="
    python3 -I "$REPO/scripts/cnb-release.py" ensure-release \
        --repo "$TARGET_REPO" \
        --tag "$TAG" \
        --target "$SRC_SHA" \
        --name "kernel-${SHORT_SHA}@${SRC_BRANCH}" \
        --body-file "$W/release-body.md" \
        --prerelease \
        --make-latest false >/dev/null

    python3 -I "$REPO/scripts/cnb-release.py" upload \
        --repo "$TARGET_REPO" \
        --tag "$TAG" \
        --ttl 30 \
        --overwrite \
        "$ART/vmlinuz.efi" "$ART/gaokun3.dtb" "$ART/kernel-config.txt" "$ART/SHA256SUMS" "$ART/kernel.log"

    echo "=== done: kernel-only $TAG ==="
    exit 0
fi

# ------------------------------ warmup-repo / test / candidate ------------------------------
# 使用CNB 512 GiB CoW缓存卷直接承载源码树与out/（避免软链.repo或out导致repo/Siso/sbox相对路径错位）。
# canary/test模式下保留$SRC/out供CoW持久化增量编译（实测源码139G+out约116G-150G+ccache上限80G<=369G < 512G），
# 结束时仅清理体积庞大的打包zip与target_files中间包；candidate模式或GK3_CLEAN_OUT=1时强制清空$SRC/out。
if [ -d /cache/crdroid ] && [ -w /cache/crdroid ]; then
    SRC=/cache/crdroid
    echo "source cache: using CoW volume $SRC"
else
    SRC=$W/crdroid
    echo "source cache: /cache/crdroid unavailable, using $SRC"
fi
export OUT_DIR=out
K=$W/kernel
ART=$W/artifacts
OUT=$SRC/out/target/product/gaokun3
mkdir -p "$SRC" "$K" "$ART"

# 1. 后台并行编译内核（warmup-repo模式跳过）
KERNEL_PID=""
if [ "$MODE" != "warmup-repo" ]; then
    echo "=== stage: start kernel build in background ==="
    setsid nice -n 5 bash "$REPO/.cnb/scripts/build-kernel.sh" "$REPO" "$K" > "$K/kernel.log" 2>&1 &
    KERNEL_PID=$!
    cleanup_kernel() {
        if [ -n "${KERNEL_PID:-}" ] && kill -0 "$KERNEL_PID" 2>/dev/null; then
            kill -- -"$KERNEL_PID" 2>/dev/null || true
        fi
    }
    trap cleanup_kernel EXIT
fi

# 2. 清理缓存源码树中每次构建必须重新铺入/易残留的路径（保留.gitignore下已校验的预置文件与$SRC/out增量缓存）
rm -rf "$SRC/device/huawei/gaokun3/prebuilt-boot" "$SRC/device/huawei/gaokun3/adb_keys"
for pinned_dir in vendor/gaokun3-patches device/huawei/gaokun3 vendor/huawei/gaokun3 bootable/gk3boot external/libcamera external/mesa3d; do
    if [ -d "$SRC/$pinned_dir/.git" ] || [ -f "$SRC/$pinned_dir/.git" ]; then
        git -C "$SRC/$pinned_dir" reset -q --hard HEAD 2>/dev/null || true
    fi
done

# 打包并上传L2跨节点.repo缓存（先并发上传分卷，最后上传sha256清单作为原子完成标记）
pack_and_upload_repo_cache() {
    [ -d "$SRC/.repo/projects" ] || die "打包失败：$SRC/.repo/projects 不存在"
    local pack_dir=$W/repo-cache-pack
    local t0 repo_sz part_count
    rm -rf "$pack_dir"
    mkdir -p "$pack_dir"
    echo "=== stage: pack and upload .repo cache ($TARGET_REPO@$REPO_CACHE_TAG) ==="
    t0=$(date +%s)
    repo_sz=$(du -sh "$SRC/.repo" 2>/dev/null | cut -f1 || echo '?')
    echo "packing $SRC/.repo ($repo_sz) -> zstd -T0 -1 -> split 2000m..."
    tar -cf - --exclude='.repo/tmp' -C "$SRC" .repo \
        | zstd -T0 -1 \
        | split -b 2000m -d -a 3 - "$pack_dir/crdroid-17.0-repo.tar.zst."
    ( cd "$pack_dir" && sha256sum crdroid-17.0-repo.tar.zst.* > crdroid-17.0-repo.sha256 )
    part_count=$(wc -l < "$pack_dir/crdroid-17.0-repo.sha256" | tr -d ' ')
    echo "packed $part_count part(s) in $(( $(date +%s) - t0 ))s:"
    ls -lh "$pack_dir"

    cat > "$W/cache-release-body.md" <<EOF
Cross-node \`.repo\` archive cache for \`crdroid 17.0\` (\`gaokun3\`).

- Source branch: \`${SRC_BRANCH}\`
- Source commit: \`${SRC_SHA}\`
- Raw \`.repo\` size: \`${repo_sz}\`
- Archive parts: \`${part_count}\` (\`2000m\` each, \`zstd -T0 -1\`)
- Build URL: ${CNB_BUILD_WEB_URL:-N/A}
EOF

    python3 -I "$REPO/scripts/cnb-release.py" ensure-release \
        --repo "$TARGET_REPO" \
        --tag "$REPO_CACHE_TAG" \
        --target "$SRC_SHA" \
        --name "crDroid 17.0 .repo cache" \
        --body-file "$W/cache-release-body.md" \
        --prerelease \
        --make-latest false >/dev/null

    t0=$(date +%s)
    python3 -I "$REPO/scripts/cnb-release.py" upload \
        --repo "$TARGET_REPO" \
        --tag "$REPO_CACHE_TAG" \
        --ttl 0 \
        --overwrite \
        --jobs 4 \
        "$pack_dir"/crdroid-17.0-repo.tar.zst.*

    # 最后上传原子清单，确保消费者仅在所有分卷均校验入库后才会命中该快照
    python3 -I "$REPO/scripts/cnb-release.py" upload \
        --repo "$TARGET_REPO" \
        --tag "$REPO_CACHE_TAG" \
        --ttl 0 \
        --overwrite \
        "$pack_dir/crdroid-17.0-repo.sha256"

    echo "uploaded $part_count part(s) + manifest in $(( $(date +%s) - t0 ))s"
    rm -rf "$pack_dir"
}

# L1未命中时尝试从L2跨节点Release恢复.repo缓存
restore_repo_cache() {
    if [ -d "$SRC/.repo/projects" ]; then
        echo "L1 cache hit: $SRC/.repo/projects exists"
        return 0
    fi
    if [ "$NO_REPO_CACHE" = "1" ]; then
        echo "L2 repo cache skipped (GK3_NO_REPO_CACHE=1)"
        return 1
    fi

    local dl_dir=$W/repo-cache-dl
    local t0
    local -a parts=()
    rm -rf "$dl_dir"
    mkdir -p "$dl_dir"
    echo "=== stage: restore L2 .repo cache ($TARGET_REPO@$REPO_CACHE_TAG) ==="
    if ! python3 -I "$REPO/scripts/cnb-release.py" download \
        --repo "$TARGET_REPO" \
        --tag "$REPO_CACHE_TAG" \
        --out "$dl_dir" \
        crdroid-17.0-repo.sha256; then
        rm -rf "$dl_dir"
        if [ "$REQUIRE_REPO_CACHE" = "1" ]; then
            die "未找到跨节点源码缓存 $TARGET_REPO@$REPO_CACHE_TAG（已设置 GK3_REQUIRE_REPO_CACHE=1，拒绝 64 核全量冷同步）"
        fi
        echo "L2 repo cache unavailable; falling back to fresh repo sync"
        return 1
    fi

    mapfile -t parts < <(awk '{print $2}' "$dl_dir/crdroid-17.0-repo.sha256")
    [ "${#parts[@]}" -gt 0 ] || die "L2源码缓存清单为空：crdroid-17.0-repo.sha256"

    t0=$(date +%s)
    python3 -I "$REPO/scripts/cnb-release.py" download \
        --repo "$TARGET_REPO" \
        --tag "$REPO_CACHE_TAG" \
        --out "$dl_dir" \
        --jobs 6 \
        "${parts[@]}"
    echo "downloaded ${#parts[@]} part(s) in $(( $(date +%s) - t0 ))s; verifying sha256..."
    ( cd "$dl_dir" && sha256sum -c crdroid-17.0-repo.sha256 )

    t0=$(date +%s)
    rm -rf "$SRC/.repo"
    ( cd "$dl_dir" && cat "${parts[@]}" | zstd -d -T0 | tar -xf - -C "$SRC" )
    rm -rf "$dl_dir"
    RESTORED_FROM_ARCHIVE=1
    echo "restored .repo ($(du -sh "$SRC/.repo" 2>/dev/null | cut -f1 || echo '?')) in $(( $(date +%s) - t0 ))s"
    return 0
}

# 3. 仅打包模式（用于抢救已预热节点上的 /cache/crdroid/.repo）
if [ "$MODE" = "warmup-repo" ] && [ "$PACK_ONLY" = "1" ]; then
    [ -d "$SRC/.repo/projects" ] || die "GK3_PACK_ONLY=1 但本地 /cache/crdroid/.repo 不存在（未命中预热节点）"
    pack_and_upload_repo_cache
    echo "=== done: warmup-repo pack-only ($TARGET_REPO@$REPO_CACHE_TAG) ==="
    exit 0
fi

# 4. 优先尝试L1/L2源码缓存，随后执行（增量）repo sync
RESTORED_FROM_ARCHIVE=0
restore_repo_cache || true

# 探测实测最快的AOSP源（CNB实测：直连 22.32 MB/s，北外BFSU 21.22 MB/s；USTC/TUNA排队或慢）
#    git-repo统一走GitHub官方镜像避免gerrit.googlesource.com挂起。
echo "=== stage: repo sync ==="
cd "$SRC"
PICKED_AOSP_MIRROR="${GK3_AOSP_MIRROR:-}"
PICKED_REPO_URL="${GK3_REPO_URL:-https://github.com/GerritCodeReview/git-repo.git}"
if [ -z "$PICKED_AOSP_MIRROR" ]; then
    for cand_aosp in \
        "https://android.googlesource.com" \
        "https://mirrors.bfsu.edu.cn/git/AOSP" \
        "https://mirrors.ustc.edu.cn/aosp"; do
        probe_dir="$W/aosp-probe"
        rm -rf "$probe_dir"
        if timeout 20 env GIT_TERMINAL_PROMPT=0 git -c http.lowSpeedLimit=1024 -c http.lowSpeedTime=12 \
            clone -q --depth 1 --branch android-17.0.0_r1 "${cand_aosp}/platform/build/blueprint" "$probe_dir" 2>/dev/null; then
            rm -rf "$probe_dir"
            PICKED_AOSP_MIRROR=$cand_aosp
            break
        fi
        rm -rf "$probe_dir"
        echo "mirror probe failed or slow: $cand_aosp"
    done
fi
[ -n "$PICKED_AOSP_MIRROR" ] || die "无法连接任何可用的AOSP源（direct/BFSU/USTC）"
export REPO_URL="$PICKED_REPO_URL"
if [ "$PICKED_AOSP_MIRROR" != "https://android.googlesource.com" ]; then
    git config --global url."${PICKED_AOSP_MIRROR%/}/".insteadOf "https://android.googlesource.com/"
fi
git config --global http.lowSpeedLimit 10240
git config --global http.lowSpeedTime 120
echo "AOSP source: $PICKED_AOSP_MIRROR"
echo "git-repo URL: $REPO_URL"

repo init --depth=1 --repo-url="$REPO_URL" --no-repo-verify -u https://github.com/crdroidandroid/android.git -b 17.0 --git-lfs
mkdir -p .repo/local_manifests
cp "$REPO/manifests/local_manifest_gaokun3.xml" .repo/local_manifests/

# 在浅克隆缓存上预拉取local_manifest中新钉住的GitHub 40位SHA，避免--depth=1/旧缓存遗漏目标提交
python3 -I - "$REPO/manifests/local_manifest_gaokun3.xml" "$SRC" <<'PY'
import os, re, subprocess, sys, xml.etree.ElementTree as ET
manifest, src = sys.argv[1], sys.argv[2]
root = ET.parse(manifest).getroot()
for proj in root.findall("project"):
    rev = proj.attrib.get("revision", "")
    remote = proj.attrib.get("remote", "")
    path = proj.attrib.get("path", "")
    name = proj.attrib.get("name", "")
    if remote != "github" or not path or not name or not re.fullmatch(r"[0-9a-f]{40}", rev):
        continue
    git_dir = os.path.join(src, ".repo", "projects", f"{path}.git")
    if not os.path.isdir(git_dir):
        continue
    has_obj = subprocess.run(
        ["git", "--git-dir", git_dir, "cat-file", "-e", f"{rev}^{{commit}}"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    ).returncode == 0
    if has_obj:
        continue
    url = f"https://github.com/{name}.git"
    print(f"pre-fetching updated pinned SHA for {path} ({rev[:12]})...", flush=True)
    rc = subprocess.run(
        ["git", "--git-dir", git_dir, "fetch", "--depth=1", url, rev],
        env={**os.environ, "GIT_TERMINAL_PROMPT": "0"},
    ).returncode
    if rc != 0:
        subprocess.check_call(
            ["git", "--git-dir", git_dir, "fetch", url, rev],
            env={**os.environ, "GIT_TERMINAL_PROMPT": "0"},
        )
PY

REPO_JOBS=${GK3_REPO_JOBS:-12}
echo "starting repo sync -n -j${REPO_JOBS} + local checkout -l -d -j$(nproc) (heartbeat every 60s)"
sync_ok=0
for i in 1 2 3; do
    (
        while sleep 60; do
            rsz=$(du -sh .repo 2>/dev/null | cut -f1 || echo '?')
            last_sync=$(tail -c 2000 "$W/repo-sync.log" 2>/dev/null | tr '\r' '\n' | grep -v '^[[:space:]]*$' | tail -n 1 || true)
            last_kern=""
            [ -f "$K/kernel.log" ] && last_kern=$(tail -c 1000 "$K/kernel.log" 2>/dev/null | tr '\r' '\n' | grep -v '^[[:space:]]*$' | tail -n 1 || true)
            echo "--- $(date -u +%T) [sync] .repo=${rsz} | sync=${last_sync:-...}${last_kern:+ | kern=${last_kern}}"
        done
    ) &
    HB_PID=$!
    if repo sync -n -c -j"${REPO_JOBS}" --force-sync --no-tags --no-clone-bundle >> "$W/repo-sync.log" 2>&1; then
        # 仅对上游目标提交确有变动的仓库重置工作区，保留未变动已打补丁仓库的mtime以维持Siso增量命中
        if [ "$i" -eq 1 ]; then
            repo forall -j"$(nproc)" -c '
                cur=$(git rev-parse HEAD 2>/dev/null || true)
                if [ "$cur" != "$REPO_LREV" ]; then
                    git reset -q --hard HEAD 2>/dev/null || true
                    git clean -q -fd 2>/dev/null || true
                fi
            ' >> "$W/repo-sync.log" 2>&1 || true
        else
            repo forall -j"$(nproc)" -c 'git reset -q --hard HEAD && git clean -q -fd' >> "$W/repo-sync.log" 2>&1 || true
        fi
        if repo sync -l -d -j"$(nproc)" --force-sync >> "$W/repo-sync.log" 2>&1; then
            kill "$HB_PID" 2>/dev/null || true
            wait "$HB_PID" 2>/dev/null || true
            sync_ok=1
            break
        fi
    fi
    kill "$HB_PID" 2>/dev/null || true
    wait "$HB_PID" 2>/dev/null || true
    echo "repo sync attempt $i failed:"
    tail -n 40 "$W/repo-sync.log"
    sleep 30
done
[ "$sync_ok" = 1 ] || die "repo sync 连续失败3次"
if [ ! -f "$SRC/vendor/gaokun3-patches/scripts/prepare-tree.sh" ]; then
    echo "=== repo-sync.log (tail 80) ==="
    tail -n 80 "$W/repo-sync.log" || true
    echo "=== ls $SRC/vendor ==="
    ls -la "$SRC/vendor" || true
    die "repo sync完成后仍缺失 vendor/gaokun3-patches/scripts/prepare-tree.sh"
fi
repo manifest -r -o "$W/crdroid-manifest.xml"
echo "repo sync done; .repo size: $(du -sh .repo 2>/dev/null | cut -f1 || echo '?'); src size: $(du -sh . 2>/dev/null | cut -f1 || echo '?')"

if [ "$MODE" = "warmup-repo" ]; then
    pack_and_upload_repo_cache
    echo "=== done: warmup-repo (/cache/crdroid persisted via CoW + $TARGET_REPO@$REPO_CACHE_TAG) ==="
    exit 0
fi

# 4. 等待内核编译完成并铺入 prebuilt-boot/
echo "=== stage: wait kernel build ==="
T0=$(date +%s)
if ! wait "$KERNEL_PID"; then
    tail -n 50 "$K/kernel.log"
    die "内核编译失败"
fi
KERNEL_PID=""
grep -E '^(== |tree |BakaSU |config generated|compiler warnings|KERNEL_)' "$K/kernel.log" || true
echo "kernel waited $(( $(date +%s) - T0 ))s"

PB=$SRC/device/huawei/gaokun3/prebuilt-boot
rm -rf "$PB/dtb"
mkdir -p "$PB/dtb"
cp "$K/vmlinuz.efi" "$PB/vmlinuz.efi"
cp "$K/gaokun3.dtb" "$PB/dtb/gaokun3.dtb"

# 5. 可选拉取私有覆盖仓（例如开发构建的 adb_keys）
echo "=== stage: optional blobs repo ($BLOBS_REPO) ==="
BLOBS_DIR=$W/blobs
rm -rf "$BLOBS_DIR"
if GIT_TERMINAL_PROMPT=0 git clone -q --depth 1 "https://cnb:${CNB_TOKEN}@${CNB_WEB#https://}/${BLOBS_REPO}.git" "$BLOBS_DIR" 2>/dev/null; then
    blob_count=$(find "$BLOBS_DIR" -mindepth 1 -not -path "$BLOBS_DIR/.git*" -type f | wc -l | tr -d ' ')
    if [ "$blob_count" -gt 0 ]; then
        echo "applying $blob_count file(s) from $BLOBS_REPO to device/huawei/gaokun3/"
        rsync -a --exclude '.git' --exclude 'README.md' "$BLOBS_DIR/" "$SRC/device/huawei/gaokun3/"
    else
        echo "$BLOBS_REPO is empty; skipping"
    fi
else
    echo "$BLOBS_REPO unavailable or inaccessible; skipping"
fi

# 6. 运行 prepare-tree.sh
echo "=== stage: prepare-tree ==="
cd "$SRC"
if [ "$MODE" = "test" ] && [ "$DEV_BUILD" = "1" ]; then
    export GAOKUN3_DEV_BUILD=1
else
    unset GAOKUN3_DEV_BUILD || true
fi
prep_ok=0
for i in 1 2 3; do
    if bash vendor/gaokun3-patches/scripts/prepare-tree.sh "$SRC" \
        --manifest "$REPO/manifests/local_manifest_gaokun3.xml"; then
        prep_ok=1
        break
    fi
    echo "prepare-tree.sh 第${i}次失败，15s后重试..."
    sleep 15
done
[ "$prep_ok" = 1 ] || die "prepare-tree.sh 连续失败3次"

# 打包并上传L2跨节点ccache缓存（非致命尽力而为；先传分卷，最后传sha256原子清单）
pack_and_upload_ccache_cache() {
    local ccd=$1
    [ -d "$ccd" ] || return 0
    local mb
    mb=$(du -sm "$ccd" 2>/dev/null | cut -f1 || echo 0)
    if [ "${mb:-0}" -lt 100 ]; then
        echo "ccache L2 upload skipped (size=${mb}MB < 100MB)"
        return 0
    fi
    local pack_dir=$W/ccache-pack
    local t0 part_count
    rm -rf "$pack_dir"
    mkdir -p "$pack_dir"
    echo "=== stage: pack and upload L2 ccache cache ($TARGET_REPO@$CCACHE_CACHE_TAG, ${mb}MB) ==="
    t0=$(date +%s)
    tar -cf - -C "$ccd" . \
        | zstd -T0 -1 \
        | split -b 2000m -d -a 3 - "$pack_dir/ccache-17.0.tar.zst."
    ( cd "$pack_dir" && sha256sum ccache-17.0.tar.zst.* > ccache-17.0.sha256 )
    part_count=$(wc -l < "$pack_dir/ccache-17.0.sha256" | tr -d ' ')
    echo "ccache packed $part_count part(s) in $(( $(date +%s) - t0 ))s"

    cat > "$W/ccache-release-body.md" <<EOF
Cross-node \`ccache\` archive cache for \`crdroid 17.0\` (\`gaokun3\`).

- Source branch: \`${SRC_BRANCH}\`
- Source commit: \`${SRC_SHA}\`
- Raw \`ccache\` size: \`${mb} MB\`
- Archive parts: \`${part_count}\` (\`2000m\` each, \`zstd -T0 -1\`)
- Build URL: ${CNB_BUILD_WEB_URL:-N/A}
EOF

    python3 -I "$REPO/scripts/cnb-release.py" ensure-release \
        --repo "$TARGET_REPO" \
        --tag "$CCACHE_CACHE_TAG" \
        --target "$SRC_SHA" \
        --name "crDroid 17.0 ccache cache" \
        --body-file "$W/ccache-release-body.md" \
        --prerelease \
        --make-latest false >/dev/null

    t0=$(date +%s)
    python3 -I "$REPO/scripts/cnb-release.py" upload \
        --repo "$TARGET_REPO" \
        --tag "$CCACHE_CACHE_TAG" \
        --ttl 0 \
        --overwrite \
        --jobs 4 \
        "$pack_dir"/ccache-17.0.tar.zst.*

    python3 -I "$REPO/scripts/cnb-release.py" upload \
        --repo "$TARGET_REPO" \
        --tag "$CCACHE_CACHE_TAG" \
        --ttl 0 \
        --overwrite \
        "$pack_dir/ccache-17.0.sha256"

    echo "ccache uploaded $part_count part(s) + manifest in $(( $(date +%s) - t0 ))s"
    rm -rf "$pack_dir"
}

# L1 ccache未命中时尝试从L2跨节点Release恢复（非致命）
restore_ccache_cache() {
    local ccd=$1
    local mb
    mb=$(du -sm "$ccd" 2>/dev/null | cut -f1 || echo 0)
    if [ "${mb:-0}" -ge 100 ]; then
        echo "ccache L1 cache hit: $ccd (${mb}MB)"
        CCACHE_SEEDED=1
        return 0
    fi
    local dl_dir=$W/ccache-dl
    local t0
    local -a parts=()
    rm -rf "$dl_dir"
    mkdir -p "$dl_dir"
    echo "=== stage: restore L2 ccache cache ($TARGET_REPO@$CCACHE_CACHE_TAG) ==="
    if ! python3 -I "$REPO/scripts/cnb-release.py" download \
        --repo "$TARGET_REPO" \
        --tag "$CCACHE_CACHE_TAG" \
        --out "$dl_dir" \
        ccache-17.0.sha256; then
        rm -rf "$dl_dir"
        echo "ccache L2 cache unavailable; starting cold"
        return 0
    fi
    mapfile -t parts < <(awk '{print $2}' "$dl_dir/ccache-17.0.sha256")
    if [ "${#parts[@]}" -eq 0 ]; then
        rm -rf "$dl_dir"
        echo "ccache L2 manifest empty; starting cold"
        return 0
    fi
    t0=$(date +%s)
    if python3 -I "$REPO/scripts/cnb-release.py" download \
        --repo "$TARGET_REPO" \
        --tag "$CCACHE_CACHE_TAG" \
        --out "$dl_dir" \
        --jobs 6 \
        "${parts[@]}" \
        && ( cd "$dl_dir" && sha256sum -c ccache-17.0.sha256 ) \
        && ( cd "$dl_dir" && cat "${parts[@]}" | zstd -d -T0 | tar -xf - -C "$ccd" ); then
        echo "ccache restored ($(du -sh "$ccd" 2>/dev/null | cut -f1 || echo '?')) in $(( $(date +%s) - t0 ))s"
        CCACHE_SEEDED=1
    else
        echo "ccache L2 restore failed; continuing cold"
    fi
    rm -rf "$dl_dir"
}

# 7. 配置 ccache 并管理真实 $SRC/out 目录（禁止软链，避免 sbox 相对路径 ../../../../../ 跳出源码树）
echo "=== stage: build ROM ($MODE) ==="
[ -L "$SRC/out" ] && rm -f "$SRC/out"
NEED_CLEAN_OUT=0
if [ "$MODE" = "candidate" ] || [ "$CLEAN_OUT" = "1" ]; then
    NEED_CLEAN_OUT=1
elif [ -d "$SRC/out" ]; then
    avail_kb=$(df -Pk "$SRC" 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)
    if [ "${avail_kb:-0}" -lt 83886080 ]; then
        echo "low disk space on $SRC (${avail_kb} KiB < 80 GiB); wiping $SRC/out"
        NEED_CLEAN_OUT=1
    fi
fi
if [ "$NEED_CLEAN_OUT" = "1" ]; then
    echo "cleaning $SRC/out (mode=$MODE clean_out=$CLEAN_OUT)"
    rm -rf "$SRC/out"
elif [ -d "$SRC/out" ]; then
    echo "reusing incremental $SRC/out ($(du -sh "$SRC/out" 2>/dev/null | cut -f1 || echo '?'))"
    # 清理旧版build.prop与多GB打包缓存，确保bacon与superimage时间戳重新对齐且不撑爆卷空间
    rm -f "$OUT"/crDroidAndroid-*.zip "$OUT"/crDroidAndroid-*.zip.sha256sum "$OUT/gaokun3.json" "$OUT/boot.img" \
          "$OUT/system/build.prop" "$OUT/vendor/build.prop" \
          "$OUT/product/etc/build.prop" "$OUT/system_ext/etc/build.prop" "$OUT/odm/etc/build.prop" \
          "$OUT/build_fingerprint.txt" "$OUT/build_thumbprint.txt"
    rm -rf "$OUT/obj/PACKAGING/target_files_intermediates"/lineage_gaokun3-target_files-*
fi
mkdir -p "$SRC/out"
CCD=""
CCACHE_SEEDED=0
if [ "$NO_CCACHE" != "1" ]; then
    CCD=/cache/ccache
    if [ ! -d "$CCD" ] || [ ! -w "$CCD" ]; then
        CCD=$W/ccache
    fi
    mkdir -p "$CCD"
    restore_ccache_cache "$CCD" || true
    export USE_CCACHE=1
    export CCACHE_EXEC=$(command -v ccache)
    export CCACHE_DIR=$CCD
    ccache -o compression=true -o direct_mode=false -M "$CCACHE_MAX_SIZE" >/dev/null
    ccache -z >/dev/null
    echo "ccache dir=$CCD max=$CCACHE_MAX_SIZE direct_mode=false seeded=$CCACHE_SEEDED"
fi

export BUILD_NUMBER=$(date -u +%Y%m%d%H%M%S)
if [ -n "$GK3_VER" ]; then
    export GK3_VERSION=$GK3_VER
fi
echo "BUILD_NUMBER=$BUILD_NUMBER GK3_VERSION=${GK3_VERSION:-<unset>} GAOKUN3_DEV_BUILD=${GAOKUN3_DEV_BUILD:-0}"

set +eu
# shellcheck disable=SC1091
source build/envsetup.sh >/dev/null
lunch lineage_gaokun3-cp2a-userdebug || { echo "错误：lunch 失败" >&2; exit 1; }
rm -f "$OUT/vendor/build.prop"

# 每5分钟输出一行进度，避免触发CNB 30分钟无输出超时
(
    while sleep 300; do
        line=$(tail -c 4000 "$W/m.log" 2>/dev/null | tr '\r' '\n' | grep -a '^\[' | tail -n 1 || true)
        echo "--- $(date -u +%T) ${line:-building...}"
    done
) &
PROG_PID=$!

NPROC=$(nproc)
if [ -n "${GK3_BUILD_JOBS:-}" ]; then
    BUILD_JOBS=$GK3_BUILD_JOBS
elif [ "$NPROC" -gt 48 ]; then
    # 64核/128GiB且无Swap，默认封顶-j48避免Java/metalava/r8并发峰值触发OOM
    BUILD_JOBS=48
else
    BUILD_JOBS=$NPROC
fi
echo "build_jobs=$BUILD_JOBS (nproc=$NPROC)"

m -j"$BUILD_JOBS" bacon superimage > "$W/m.log" 2>&1
mrc=$?
kill "$PROG_PID" 2>/dev/null || true
wait "$PROG_PID" 2>/dev/null || true
tail -n 30 "$W/m.log"
if [ "$mrc" -ne 0 ]; then
    echo "=== m.log FAILED blocks ==="
    grep -a -n -C 15 '^FAILED:' "$W/m.log" | tail -n 150 || true
    if [ -f "$SRC/out/siso_output" ]; then
        echo "=== out/siso_output (tail 150) ==="
        tail -n 150 "$SRC/out/siso_output" || true
    fi
    if [ -f "$SRC/out/siso_failed_commands.sh" ]; then
        echo "=== out/siso_failed_commands.sh (head 60) ==="
        head -n 60 "$SRC/out/siso_failed_commands.sh" || true
    fi
    free -h || true
fi
CCACHE_MISSES=""
if [ "$NO_CCACHE" != "1" ]; then
    ccache_stats=$(ccache -s 2>/dev/null || true)
    printf '%s\n' "$ccache_stats"
    CCACHE_MISSES=$(printf '%s\n' "$ccache_stats" | awk '/^[[:space:]]*Misses:/ {print $2; exit}')
fi
df -h
set -eu
# 无论m成功或失败，当尚无ccache基线、强制指定或本轮新增未命中达到阈值时，尽力刷新L2跨节点缓存；
# 小幅增量构建跳过L2整包重传（L1 CoW卷已原生保留本轮新增缓存），避免大容量ccache拖慢发布。
if [ "$NO_CCACHE" != "1" ] && [ -n "$CCD" ]; then
    need_ccache_upload=0
    if [ "$FORCE_CCACHE_UPLOAD" = "1" ] || [ "$CCACHE_SEEDED" != "1" ]; then
        need_ccache_upload=1
    elif [[ "$CCACHE_MISSES" =~ ^[0-9]+$ ]] && [ "$CCACHE_MISSES" -ge "$CCACHE_UPLOAD_MIN_MISSES" ]; then
        need_ccache_upload=1
    fi
    if [ "$need_ccache_upload" = "1" ]; then
        pack_and_upload_ccache_cache "$CCD" || echo "警告：L2 ccache上传失败，不影响构建主流程"
    else
        echo "ccache L2 upload skipped (seeded=$CCACHE_SEEDED misses=${CCACHE_MISSES:-unknown} < threshold=$CCACHE_UPLOAD_MIN_MISSES; L1 CoW retained)"
    fi
fi
[ "$mrc" -eq 0 ] || die "m bacon superimage 失败（rc=$mrc）"

# 8. 收集与上传产物
echo "=== stage: collect artifacts ==="
ZIP=$(ls -t "$OUT"/crDroidAndroid-*.zip 2>/dev/null | head -n 1 || true)
[ -n "$ZIP" ] || die "未找到 OTA zip"
BUILD_UTC=$(sed -n 's/^ro\.build\.date\.utc=//p' "$OUT/system/build.prop" | head -n 1 || true)
[ -n "$BUILD_UTC" ] || die "未读到 ro.build.date.utc"
SPL=$(sed -n 's/^ro\.build\.version\.security_patch=//p' "$OUT/system/build.prop" | head -n 1 || true)

if [ "$MODE" = "candidate" ]; then
    STAGE_DIR=$W/candidate
    mkdir -p "$STAGE_DIR"
    GK3_STAGE_DIR="$STAGE_DIR" \
    GK3_REPO="$REPO" \
    GK3_KTREE="$K/linux" \
    ANDROID_BUILD_TOP="$SRC" \
    OUT="$OUT" \
    GK3_VERSION="$GK3_VER" \
    bash "$REPO/scripts/release.sh" --no-build --dry-run

    (
        cd "$STAGE_DIR"
        sha256sum -c install-artifacts.sha256
        zstd -t super.img.zst
    )
    cp "$OUT/system/build.prop" "$STAGE_DIR/system-build.prop"
    cp "$OUT/vendor/build.prop" "$STAGE_DIR/vendor-build.prop"
    cp "$LOG" "$STAGE_DIR/build.log"
    ( cd "$STAGE_DIR" && sha256sum -- * > SHA256SUMS )

    TAG="candidate-v${GK3_VER}-${BUILD_UTC}"
    TTL=0
    cat > "$W/release-body.md" <<EOF
CNB candidate release for \`gaokun3\` (awaiting hardware acceptance).

- Version: \`${GK3_VER}\`
- Build stamp (\`ro.build.date.utc\`): \`${BUILD_UTC}\`
- Security patch: \`${SPL:-unknown}\`
- Source branch: \`${SRC_BRANCH}\`
- Source commit: \`${SRC_SHA}\`
- Build URL: ${CNB_BUILD_WEB_URL:-N/A}

Before publishing via \`cnb-publish.yml\`, upload the passing A-tier report from \`scripts/accept.sh --stamp ${BUILD_UTC}\` to this release as \`accept-report.txt\`.
EOF
    UPLOAD_DIR=$STAGE_DIR
    UPLOAD_REPO=$TARGET_REPO
    UPLOAD_TARGET=$SRC_SHA
    RELEASE_TITLE="candidate v${GK3_VER} (${BUILD_UTC})"
elif [ "$MODE" = "canary" ]; then
    cp "$ZIP" "$OUT/boot.img" "$OUT/gaokun3.json" "$ART/"
    cp "$OUT/system/build.prop" "$ART/system-build.prop"
    cp "$OUT/vendor/build.prop" "$ART/vendor-build.prop"
    cp "$W/crdroid-manifest.xml" "$ART/crdroid-manifest.xml"
    cp "$LOG" "$ART/build.log"
    ( cd "$ART" && sha256sum -- * > SHA256SUMS )

    TAG=${RELEASE_TAG:-canary-${STAMP}-${SHORT_SHA}}
    TTL=30
    UPLOAD_REPO=$DIST_REPO
    UPLOAD_TARGET=main
    cat > "$W/release-body.md" <<EOF
Canary build for \`gaokun3\` — built automatically by CI on every push to \`${SRC_BRANCH}\`, giving you the latest drivers, features, and fixes right away (along with whatever fresh bugs came along for the ride).

- Build stamp (\`ro.build.date.utc\`): \`${BUILD_UTC}\`
- Security patch: \`${SPL:-unknown}\`
- Source branch: \`${SRC_BRANCH}\`
- Source commit: \`${SRC_SHA}\`
- Contents: OTA package (\`.zip\`), \`boot.img\`, build metadata and \`SHA256SUMS\` (no installer or \`super.img.zst\`)
- Retention: rolling latest \`${CANARY_KEEP}\` releases (30 days on CNB)

This build has **not** gone through the full pre-release hardware checklist and is **not** pushed via the system updater. For existing installations, download the \`.zip\`, verify it against \`SHA256SUMS\`, and flash via *Settings → System → System update → Install local update*. Back up important data first — rolling back requires reinstalling with the Live installer.
EOF
    UPLOAD_DIR=$ART
    RELEASE_TITLE="Canary ${TAG}"
else
    cp "$ZIP" "$OUT/boot.img" "$OUT/gaokun3.json" "$ART/"
    cp "$OUT/system/build.prop" "$ART/system-build.prop"
    cp "$OUT/vendor/build.prop" "$ART/vendor-build.prop"
    cp "$W/crdroid-manifest.xml" "$ART/crdroid-manifest.xml"
    cp "$LOG" "$ART/build.log"
    ( cd "$ART" && sha256sum -- * > SHA256SUMS )

    TAG=${RELEASE_TAG:-test-${STAMP}-${SHORT_SHA}}
    TTL=30
    UPLOAD_REPO=$TARGET_REPO
    UPLOAD_TARGET=$SRC_SHA
    cat > "$W/release-body.md" <<EOF
CNB test build for \`gaokun3\`.

- Build stamp (\`ro.build.date.utc\`): \`${BUILD_UTC}\`
- Security patch: \`${SPL:-unknown}\`
- Source branch: \`${SRC_BRANCH}\`
- Source commit: \`${SRC_SHA}\`
- Dev build: \`${DEV_BUILD}\`
- Build URL: ${CNB_BUILD_WEB_URL:-N/A}
EOF
    UPLOAD_DIR=$ART
    RELEASE_TITLE="${SHORT_SHA}@${SRC_BRANCH}"
fi

echo "=== stage: upload release ($UPLOAD_REPO@$TAG) ==="
python3 -I "$REPO/scripts/cnb-release.py" ensure-release \
    --repo "$UPLOAD_REPO" \
    --tag "$TAG" \
    --target "$UPLOAD_TARGET" \
    --name "$RELEASE_TITLE" \
    --body-file "$W/release-body.md" \
    --prerelease \
    --make-latest false >/dev/null

python3 -I "$REPO/scripts/cnb-release.py" upload \
    --repo "$UPLOAD_REPO" \
    --tag "$TAG" \
    --ttl "$TTL" \
    --overwrite \
    "$UPLOAD_DIR"/*

if [ "$MODE" = "canary" ]; then
    python3 -I "$REPO/scripts/cnb-release.py" prune \
        --repo "$DIST_REPO" \
        --prefix "canary-" \
        --keep "$CANARY_KEEP" \
        --go || echo "警告：清理旧Canary Release失败，不影响本次发布"
fi

echo "=== done: $MODE $TAG (build_utc=$BUILD_UTC) ==="
# 保留$SRC/out供CoW增量编译复用，仅清理体积庞大的打包zip与target_files中间包以控制卷占用
rm -f "$OUT"/crDroidAndroid-*.zip "$OUT"/crDroidAndroid-*.zip.sha256sum
rm -rf "$OUT/obj/PACKAGING/target_files_intermediates"/lineage_gaokun3-target_files-*
