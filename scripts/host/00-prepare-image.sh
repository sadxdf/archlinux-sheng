#!/usr/bin/env bash
# 00-prepare-image.sh —— 创建并挂载 rootfs.img（btrfs，纯文件系统镜像，无分区表）
#
# 直接刷到设备已有分区（userdata / linux / 自定义），因此镜像内部不需要分区表。
#
# 文件系统为 btrfs，并预建一组子卷（便于快照 / 回滚 / 分区缓存）：
#   @            → /                        （根，设为默认子卷）
#   @home        → /home
#   @log         → /var/log
#   @pkg         → /var/cache/pacman/pkg
#   @snapshots   → /.snapshots
#
# 把 @ 设为默认子卷的原因：本镜像不生成 initramfs，内核直接挂载 root= 分区。
# 默认子卷为 @ 时，即使 cmdline 没带 rootflags=subvol=@ 也能挂到根子卷上；
# boot.img 里仍会显式带上该参数（双保险，见 11-make-bootimg.sh / workflow）。
#
# 用法: sudo scripts/host/00-prepare-image.sh [镜像路径] [大小] [挂载点]
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../common/distro-env.sh
source "$HERE/../common/distro-env.sh"
require_root

IMAGE="${1:-rootfs.img}"
SIZE="${2:-10G}"
MOUNT="${3:-/mnt/rootfs}"
FS_UUID="${ROOTFS_FS_UUID:?需要 ROOTFS_FS_UUID}"

# 子卷：无冒号的是根子卷；其余为「子卷名:挂载点（相对 $MOUNT）」
SUBVOLS=(
  "@"
  "@home:/home"
  "@log:/var/log"
  "@pkg:/var/cache/pacman/pkg"
  "@snapshots:/.snapshots"
)

rm -f "$IMAGE"
truncate -s "$SIZE" "$IMAGE"
mkfs.btrfs -f -q -L rootfs -U "$FS_UUID" "$IMAGE"

mkdir -p "$MOUNT"

# 单个 loop 设备反复挂载同一镜像的多个子卷（每次 mount -o loop 都会另开一个 loop）
#
# 用绝对路径 attach：04-finalize-image.sh 靠 `losetup -j` 按同一路径找 loop 并断开，
# 相对/绝对路径不一致会匹配不上，留下悬空的 loop 设备。
IMAGE_ABS="$(realpath -m "$IMAGE")"
LOOPDEV="$(losetup --find --show "$IMAGE_ABS")"

# ---------------------------------------------------------------------------
# 1) 先挂顶层子卷（subvolid=5）创建子卷，并把 @ 设为默认子卷
# ---------------------------------------------------------------------------
mount -o compress=zstd:1 "$LOOPDEV" "$MOUNT"
for entry in "${SUBVOLS[@]}"; do
  btrfs subvolume create "$MOUNT/${entry%%:*}" >/dev/null
done

# btrfs subvolume set-default 支持单参数（<subvolume> 路径）形式，直接指到 @
btrfs subvolume set-default "$MOUNT/@"
log "默认子卷: @"
umount "$MOUNT"

# ---------------------------------------------------------------------------
# 2) 以 @ 为根挂载，其余子卷挂到各自挂载点
# ---------------------------------------------------------------------------
mount -o compress=zstd:1,subvol=@ "$LOOPDEV" "$MOUNT"
for entry in "${SUBVOLS[@]}"; do
  [[ "$entry" == *:* ]] || continue
  target="${entry#*:}"
  install -d "$MOUNT$target"
  mount -o compress=zstd:1,subvol="${entry%%:*}" "$LOOPDEV" "$MOUNT$target"
done

log "已创建并挂载 btrfs 镜像: $IMAGE ($SIZE) → $MOUNT"
btrfs subvolume list "$MOUNT" | sed 's/^/    /'
df -h "$MOUNT" | sed 's/^/    /'
