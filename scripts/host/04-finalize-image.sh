#!/usr/bin/env bash
# 04-finalize-image.sh —— 卸载镜像 → 校验 → 收缩 → 报告
#
# 文件系统为 btrfs（见 00-prepare-image.sh）。btrfs 没有 resize2fs -M 那样的
# 「离线缩到最小」操作，这里改为：挂载镜像 → 用 btrfs filesystem usage 读取
# 已用空间 → btrfs filesystem resize 在线缩小到「已用 + 余量」→ 截断镜像文件。
# 首启再由 fstab 的 x-systemd.growfs 扩到分区实际大小。
#
# 环境变量：
#   SHRINK_IMAGE  true/false，默认 true
#   SHRINK_SLACK  收缩时保留的余量（默认 512M，支持 k/m/g 后缀）
#
# 用法: sudo scripts/host/04-finalize-image.sh [镜像] [挂载点]
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../common/distro-env.sh
source "$HERE/../common/distro-env.sh"
require_root

IMAGE="${1:-rootfs.img}"
MOUNT="${2:-/mnt/rootfs}"
SHRINK_IMAGE="${SHRINK_IMAGE:-true}"
SHRINK_SLACK="${SHRINK_SLACK:-512M}"
SHRINK_BYTES=""
# 与 00-prepare-image.sh 一致：losetup 记录的是绝对路径
IMAGE_ABS="$(realpath -m "$IMAGE")"

# 卸载（可能残留 bind mount，递归卸载兜底）
umount -R "$MOUNT" 2>/dev/null || umount "$MOUNT" 2>/dev/null || warn "挂载点未挂载或已卸载: $MOUNT"
sync
log "镜像已卸载"

# 00-prepare-image.sh 用 losetup 手动挂了 loop，卸载后要显式断开
while IFS=: read -r ld _rest; do
  [[ -n "$ld" ]] || continue
  losetup -d "$ld" 2>/dev/null || warn "断开 loop 失败: $ld"
done < <(losetup -j "$IMAGE_ABS")

# ---------------------------------------------------------------------------
# 收缩：把 btrfs 缩到「已用空间 + SHRINK_SLACK」，失败则保持原大小
#   resize 可能因块组/元数据布局一次缩不到位，失败时逐步放大目标重试。
# ---------------------------------------------------------------------------
shrink_btrfs() {
  local mnt loopdev used slack align target ok=0 i
  mnt="$(mktemp -d)"
  loopdev="$(losetup --find --show "$IMAGE_ABS")"

  if ! mount -o subvol=@ "$loopdev" "$mnt"; then
    losetup -d "$loopdev" 2>/dev/null || true
    rmdir "$mnt" 2>/dev/null || true
    warn "无法挂载镜像，跳过收缩"
    return 1
  fi

  used="$(btrfs filesystem usage -b "$mnt" 2>/dev/null | awk '$1=="Used:"{print $2; exit}' || true)"
  if ! [[ "$used" =~ ^[0-9]+$ ]]; then
    umount "$mnt" 2>/dev/null || true
    losetup -d "$loopdev" 2>/dev/null || true
    rmdir "$mnt" 2>/dev/null || true
    warn "无法读取 btrfs 已用空间，跳过收缩"
    return 1
  fi

  slack="$(numfmt --from=iec "$SHRINK_SLACK" 2>/dev/null || echo 536870912)"
  align=$((64 * 1024 * 1024))
  target=$((used + slack))
  target=$(( (target + align - 1) / align * align ))

  for i in $(seq 1 16); do
    if btrfs filesystem resize "$target" "$mnt" >/dev/null 2>&1; then
      ok=1
      break
    fi
    target=$((target + 256 * 1024 * 1024))
  done

  umount "$mnt" 2>/dev/null || true
  losetup -d "$loopdev" 2>/dev/null || true
  rmdir "$mnt" 2>/dev/null || true

  [[ "$ok" -eq 1 ]] || return 1

  # 把文件本身截断到文件系统实际大小（resize 只改文件系统记录的大小）
  truncate -s "$target" "$IMAGE"
  SHRINK_BYTES="$target"
  return 0
}

if [[ "$SHRINK_IMAGE" == "true" ]]; then
  before="$(du -h --apparent-size "$IMAGE" | cut -f1)"
  if shrink_btrfs; then
    SHRINK_RESULT="成功（$before → $(numfmt --to=iec "$SHRINK_BYTES" 2>/dev/null || echo "$SHRINK_BYTES")）"
    log "镜像已收缩: $SHRINK_RESULT"
    btrfs check --readonly "$IMAGE" >/dev/null 2>&1 \
      || warn "btrfs check 报告了问题（只读检查，未修复）"
  else
    SHRINK_RESULT="失败（保持 $before；镜像仍可刷写，首启前会占满分区）"
    warn "btrfs filesystem resize 未能缩小，$SHRINK_RESULT"
  fi
else
  SHRINK_RESULT="已跳过（shrink_image=false）"
fi

log "最终产物:"
ls -lh "$IMAGE" | sed 's/^/    /'
du -h --apparent-size "$IMAGE" | sed 's/^/    实际大小(逻辑): /'

FSID="$(btrfs inspect-internal dump-super "$IMAGE" 2>/dev/null | awk '$1=="fsid"{print $2; exit}' || true)"
FS_BYTES="$(btrfs inspect-internal dump-super "$IMAGE" 2>/dev/null | awk '$1=="total_bytes"{print $2; exit}' || true)"

# 把「是否真的收缩成功」写进 step summary：这一步全部是 best-effort，
# 不显式报告的话，产物保持 10 GiB 也不会有人注意到。
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "### rootfs.img"
    echo ""
    echo "| 项 | 值 |"
    echo "|---|---|"
    echo "| 文件系统 | btrfs（子卷 @ / @home / @log / @pkg / @snapshots） |"
    echo "| 最终大小（逻辑） | $(du -h --apparent-size "$IMAGE" | cut -f1) |"
    echo "| 文件系统大小 | ${FS_BYTES:-未知} 字节 |"
    echo "| 文件系统 UUID | ${FSID:-未知} |"
    echo "| shrink_image | $SHRINK_IMAGE |"
    echo "| 收缩结果 | $SHRINK_RESULT |"
  } >> "$GITHUB_STEP_SUMMARY"
fi
