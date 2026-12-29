#!/usr/bin/env bash
# 在CNB构建容器内编译gaokun3 Linux 7.4内核（vmlinuz.efi）与DTB。
# 调用本仓库 scripts/kernel-prepare.sh，工具链（aarch64-linux-gcc、rustc、bindgen）由 .cnb/Dockerfile 预装。
#
# 用法：
#   .cnb/scripts/build-kernel.sh <gaokun-android检出目录> <工作目录>
#
# 产物输出至 <工作目录>/{vmlinuz.efi,gaokun3.dtb,kernel-config.txt}，
# 并在最后打印 KERNEL_*=value 结果供上层脚本解析。

set -euo pipefail

G=${1:?用法: $0 <gaokun-android检出目录> <工作目录>}
K=${2:?用法: $0 <gaokun-android检出目录> <工作目录>}
mkdir -p "$K"
G=$(cd "$G" && pwd)
K=$(cd "$K" && pwd)
export TMPDIR=$K/tmp
mkdir -p "$TMPDIR"

[ -f "$G/scripts/kernel-prepare.sh" ] || { echo "错误：缺少 scripts/kernel-prepare.sh" >&2; exit 1; }

CROSS=${CROSS_COMPILE:-aarch64-linux-}
T=$K/linux
O=$K/out
mkdir -p "$O"

retry() {
    local i
    for i in 1 2 3; do
        "$@" && return 0
        echo "第${i}次尝试失败：$*"
        sleep 20
    done
    return 1
}

echo "== toolchain"
command -v "${CROSS}gcc" >/dev/null || { echo "错误：未找到 ${CROSS}gcc" >&2; exit 1; }
command -v rustc >/dev/null || { echo "错误：未找到 rustc" >&2; exit 1; }
command -v bindgen >/dev/null || { echo "错误：未找到 bindgen" >&2; exit 1; }
"${CROSS}gcc" --version | head -n 1
rustc --version
bindgen --version

KSRC=$(sed -n 's/^LINUX_TREE_TAG=//p' "$G/scripts/kernel-source.conf" | tr -d '"')
echo "== $KSRC"

prepare_tree() {
    rm -rf "$T"
    CROSS_COMPILE="$CROSS" bash "$G/scripts/kernel-prepare.sh" "$T" >> "$K/prepare.log" 2>&1
}
retry prepare_tree || { tail -n 40 "$K/prepare.log"; exit 1; }
echo "tree $(git -C "$T" rev-parse HEAD), linux-patches $(git -C "$T/.linux-patches" rev-parse HEAD)"
KSRC="$KSRC ($(git -C "$T" rev-parse --short=12 HEAD))"
git -C "$T/KernelSU" log -1 --format='BakaSU %H'

make -s -C "$T" O="$O" ARCH=arm64 CROSS_COMPILE="$CROSS" rustavailable > "$K/rustavailable.log" 2>&1 \
    || { cat "$K/rustavailable.log"; exit 1; }

echo "== config"
CROSS_COMPILE="$CROSS" bash "$G/scripts/kernel-prepare.sh" "$T" "$O" > "$K/config-android.log" 2>&1 \
    || { tail -n 40 "$K/config-android.log"; exit 1; }
echo "config generated from gaokun3_defconfig, assertions passed"

echo "== build"
KBUILD_BUILD_USER=gk3cnb KBUILD_BUILD_HOST=cnb \
    make -C "$T" O="$O" ARCH=arm64 CROSS_COMPILE="$CROSS" LOCALVERSION=+ \
        -j"$(nproc)" vmlinuz.efi qcom/sc8280xp-huawei-gaokun3.dtb > "$K/make.log" 2>&1 \
    || { grep -n ' error\|Error [0-9]' "$K/make.log" | head -n 30 || true; echo "--- make.log tail ---"; tail -n 30 "$K/make.log"; exit 1; }
echo "compiler warnings: $(grep -c 'warning:' "$K/make.log" || true)"

cp "$O/arch/arm64/boot/vmlinuz.efi" "$K/vmlinuz.efi"
cp "$O/arch/arm64/boot/dts/qcom/sc8280xp-huawei-gaokun3.dtb" "$K/gaokun3.dtb"
cp "$O/.config" "$K/kernel-config.txt"

echo "KERNEL_RELEASE=$(cat "$O/include/config/kernel.release")"
echo "KERNEL_VMLINUZ_SHA256=$(sha256sum "$K/vmlinuz.efi" | cut -d' ' -f1)"
echo "KERNEL_DTB_SHA256=$(sha256sum "$K/gaokun3.dtb" | cut -d' ' -f1)"
echo "KERNEL_SOURCE=$KSRC"
