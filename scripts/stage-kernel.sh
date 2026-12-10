#!/usr/bin/env bash
# stage-kernel.sh —— 用 sm8550-mainline 源码编译内核，并把产物铺成
# linux-xiaomi-sheng 的 custom PKGBUILD 所需的 stage/ 树
#
# 与上游 ianchb/debian-sheng 的 build-kernel 作业保持一致的编译设定
# （clang + LLVM=1 + ccache），因此产物与 Debian 版内核等价
#
# 用法: scripts/stage-kernel.sh <kernel_src_dir> <sm8550.config> <stage_dir>
#
# 产出:
#   <stage>/usr/lib/modules/<kver>/...         模块（makepkg 由此推导 pkgver）
#   <stage>/boot/Image.gz-dtb_sheng            内核+DTB（供 mkbootimg 生成 boot.img）
#   <stage>/boot/vmlinuz-linux-xiaomi-sheng    Arch 惯例命名（供 mkinitcpio / 参考）
#   <stage>/boot/config-<kver>  System.map-<kver>
set -euo pipefail

SRC="${1:?需要内核源码目录}"
CFG="${2:?需要内核 config 文件}"
STAGE="${3:?需要 stage 目录}"
JOBS="${JOBS:-$(nproc)}"

[[ -d "$SRC" ]] || { echo "[stage-kernel] 找不到源码目录: $SRC" >&2; exit 1; }
[[ -f "$CFG" ]] || { echo "[stage-kernel] 找不到 config: $CFG" >&2; exit 1; }

# make -C 会让 recipe 在源码目录里执行，相对路径（如 INSTALL_MOD_PATH）会按
# $SRC 解析。这里统一转成绝对路径，否则模块会装到 <src>/<stage>/usr 而不是
# 工作区的 <stage>/usr，makepkg 的 pkgver()/package() 就会报 "stage/ 为空"。
SRC="$(cd "$SRC" && pwd)"
mkdir -p "$STAGE"
STAGE="$(cd "$STAGE" && pwd)"

# ccache（存在则启用）
if command -v ccache >/dev/null 2>&1; then
  export CCACHE_DIR="${CCACHE_DIR:-$HOME/.ccache}"
  export PATH="/usr/lib/ccache:$PATH"
  export CC="ccache clang"
  export CXX="ccache clang++"
  ccache --set-config=max_size=10G >/dev/null 2>&1 || true
  echo "[stage-kernel] ccache 已启用: $CCACHE_DIR"
else
  export CC=clang
  export CXX=clang++
fi

install -Dm644 "$CFG" "$SRC/.config"

echo "[stage-kernel] 编译内核 (JOBS=$JOBS)"
make -C "$SRC" -j"$JOBS" ARCH=arm64 LLVM=1

KVER="$(make -C "$SRC" -s ARCH=arm64 LLVM=1 kernelrelease)"
[[ -n "$KVER" ]] || { echo "[stage-kernel] 无法获取 kernelrelease" >&2; exit 1; }
echo "[stage-kernel] 内核版本: $KVER"

echo "[stage-kernel] 安装模块 -> $STAGE/usr/lib/modules/$KVER"
make -C "$SRC" -j"$JOBS" ARCH=arm64 LLVM=1 INSTALL_MOD_PATH="$STAGE/usr" modules_install
[[ -d "$STAGE/usr/lib/modules/$KVER" ]] || {
  echo "[stage-kernel] 模块未安装到 $STAGE/usr/lib/modules/$KVER（INSTALL_MOD_PATH 必须是绝对路径）" >&2
  exit 1
}
rm -rf "$STAGE/usr/lib/modules/$KVER/build" "$STAGE/usr/lib/modules/$KVER/source"

install -d "$STAGE/boot"
cat "$SRC/arch/arm64/boot/Image.gz" \
    "$SRC/arch/arm64/boot/dts/qcom/sm8550-xiaomi-sheng.dtb" \
    > "$STAGE/boot/Image.gz-dtb_sheng"
install -Dm644 "$SRC/arch/arm64/boot/Image.gz" "$STAGE/boot/vmlinuz-linux-xiaomi-sheng"
install -Dm644 "$SRC/.config"                  "$STAGE/boot/config-$KVER"
install -Dm644 "$SRC/System.map"               "$STAGE/boot/System.map-$KVER"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "kernel_version=$KVER"
    echo "kernel_image=$STAGE/boot/Image.gz-dtb_sheng"
  } >> "$GITHUB_OUTPUT"
fi

echo "[stage-kernel] 完成"
du -h "$STAGE/boot/Image.gz-dtb_sheng" | sed 's/^/    /'
