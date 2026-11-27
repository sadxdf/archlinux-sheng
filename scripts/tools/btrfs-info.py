#!/usr/bin/env python3
"""打印 btrfs 镜像的超级块信息，并检查「文件是否比文件系统短」（截断 bug）。

用法: python3 scripts/tools/btrfs-info.py <rootfs.img>

为什么需要它：我们把镜像用 `btrfs filesystem resize` 缩小后再 truncate 到
「文件系统记录的大小」。如果这一步算错，产出的镜像会比文件系统本身短 —— 内核
挂载时读尾部会失败（设备侧表现为刷入后黑屏）。这里在 CI 里直接判死。

不依赖 btrfs-progs：直接解析 64 KiB 处的超级块（struct btrfs_super_block）。
"""
import os
import struct
import sys

SB_OFFSET = 0x10000          # 第一个超级块副本（64 KiB）
MAGIC = b'_BHRfS_M'
MAGIC_OFF = 0x40             # magic 在超级块内的偏移
# 超级块字段偏移（btrfs_tree.h / struct btrfs_super_block）
OFF_FSID = 0x20
OFF_GENERATION = 0x48
OFF_TOTAL_BYTES = 0x70
OFF_BYTES_USED = 0x78
OFF_NUM_DEVICES = 0x88
OFF_SECTORSIZE = 0x90
OFF_NODESIZE = 0x94

MIB = 1048576


def format_fsid(raw: bytes) -> str:
    h = raw.hex()
    return '-'.join([h[0:8], h[8:12], h[12:16], h[16:20], h[20:32]])


def main(path: str) -> int:
    file_size = os.path.getsize(path)
    with open(path, 'rb') as f:
        f.seek(SB_OFFSET)
        sb = f.read(4096)

    if len(sb) < 4096 or sb[MAGIC_OFF:MAGIC_OFF + len(MAGIC)] != MAGIC:
        print('!! 不是 btrfs 超级块（magic 不匹配）—— 镜像可能损坏或不是 btrfs')
        return 1

    generation, = struct.unpack_from('<Q', sb, OFF_GENERATION)
    total_bytes, = struct.unpack_from('<Q', sb, OFF_TOTAL_BYTES)
    bytes_used, = struct.unpack_from('<Q', sb, OFF_BYTES_USED)
    num_devices, = struct.unpack_from('<Q', sb, OFF_NUM_DEVICES)
    sectorsize, = struct.unpack_from('<I', sb, OFF_SECTORSIZE)
    nodesize, = struct.unpack_from('<I', sb, OFF_NODESIZE)

    print(f'btrfs FSID        : {format_fsid(sb[OFF_FSID:OFF_FSID + 16])}')
    print(f'btrfs 扇区大小    : {sectorsize}')
    print(f'btrfs 节点大小    : {nodesize}')
    print(f'btrfs 文件系统大小: {total_bytes} ({total_bytes / MIB:.1f} MiB)')
    print(f'btrfs 已用空间    : {bytes_used} ({bytes_used / MIB:.1f} MiB)')
    print(f'btrfs 设备数      : {num_devices}')
    print(f'镜像文件大小      : {file_size} ({file_size / MIB:.1f} MiB)')
    print(f'超级块 generation : {generation}')

    rc = 0
    if file_size < total_bytes:
        print(f'!! FAIL: 镜像文件比文件系统短 {total_bytes - file_size} 字节 '
              f'（{100 * file_size / total_bytes:.2f}%）—— 内核读尾部会失败，设备侧表现为黑屏')
        rc = 1
    else:
        print('OK: 文件不小于文件系统（没有被截断）')
    if bytes_used > total_bytes:
        print('!! FAIL: bytes_used 大于 total_bytes，超级块自相矛盾')
        rc = 1
    if num_devices != 1:
        print(f'!! WARN: 设备数为 {num_devices}（镜像应当只有 1 个设备）')
    return rc


if __name__ == '__main__':
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    sys.exit(main(sys.argv[1]))
