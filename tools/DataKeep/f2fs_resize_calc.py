#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""f2fs_resize_calc.py — 计算 F2FS_IOC_RESIZE_FS 的目标块数（4K 块），并校验对齐。

用法（示例为本机 TB322FC 实测值）：
  python3 f2fs_resize_calc.py --block-count 55418451 --main-blkaddr 171520 \
      --main-segments 107904 --part-blocks 29361752
或从 dump.f2fs 输出读取：
  python3 f2fs_resize_calc.py --dump-file dump.txt --part-blocks 29361752

公式（参考 hackios-xnu-kernel/tools/userdata-carve.py）：
  slack        = block_count - (main_blkaddr + main_segments * blocks_per_seg)
  new_segments = (part_blocks - slack - main_blkaddr) // blocks_per_seg   # reserve slack so new_block_count <= part_blocks
  ioctl_target = main_blkaddr + new_segments * blocks_per_seg   # 传给 F2FS_IOC_RESIZE_FS 的 4K 块数
  new_block_count = ioctl_target + slack                          # 内核缩容后的 block_count
要求：ioctl_target 是 blocks_per_seg 的整数倍；new_block_count <= part_blocks；new_segments < main_segments。
"""
import argparse
import re
import sys


def parse_dump(path):
    with open(path, encoding="utf-8", errors="ignore") as fh:
        text = fh.read()

    def pick(name):
        m = re.search(rf"{name}\s+\[[^\]]*:\s*(\d+)\]", text)
        if not m:
            raise SystemExit(f"dump 文件里找不到字段 {name}：{path}")
        return int(m.group(1))

    return pick("block_count"), pick("main_blkaddr"), pick("segment_count_main")


def main():
    ap = argparse.ArgumentParser(description="计算并校验 f2fs 在线缩容（F2FS_IOC_RESIZE_FS）目标块数")
    ap.add_argument("--dump-file", help="dump.f2fs -d 1 的输出文本（自动读取 block_count/main_blkaddr/segment_count_main）")
    ap.add_argument("--block-count", type=int, help="当前 f2fs block_count（4K 块）")
    ap.add_argument("--main-blkaddr", type=int, help="当前 main_blkaddr")
    ap.add_argument("--main-segments", type=int, help="当前 segment_count_main")
    ap.add_argument("--part-blocks", type=int, required=True, help="sda16 分区大小（4K 块数）")
    ap.add_argument("--blocks-per-seg", type=int, default=512, help="每段块数（log_blocks_per_seg=9 → 512）")
    args = ap.parse_args()

    if args.dump_file:
        bc, mb, ms = parse_dump(args.dump_file)
    else:
        if None in (args.block_count, args.main_blkaddr, args.main_segments):
            ap.error("需要 --dump-file，或同时给 --block-count/--main-blkaddr/--main-segments")
        bc, mb, ms = args.block_count, args.main_blkaddr, args.main_segments

    k = args.blocks_per_seg
    slack = bc - (mb + ms * k)
    if slack < 0:
        raise SystemExit(f"数据异常：slack={slack} < 0（block_count/main_blkaddr/main_segments 不一致）")
    new_segs = (args.part_blocks - slack - mb) // k
    if new_segs <= 0:
        print("FAIL: new main segment count <= 0 (part_blocks too small or slack too large)")
        return 1
    ioctl_target = mb + new_segs * k
    new_bc = ioctl_target + slack

    print(f"block_count        = {bc}")
    print(f"main_blkaddr       = {mb}")
    print(f"main_segments      = {ms}")
    print(f"blocks_per_seg     = {k}")
    print(f"slack              = {slack}")
    print(f"part_blocks        = {args.part_blocks}")
    print(f"new_main_segments  = {new_segs}")
    print(f"ioctl_target       = {ioctl_target}   (4K blocks, 传给 F2FS_IOC_RESIZE_FS)")
    print(f"new_block_count    = {new_bc}   (缩容后 block_count = ioctl_target + slack)")
    print(f"剩余块数           = {args.part_blocks - new_bc}   (={((args.part_blocks - new_bc) * 4)} KiB)")

    ok = True
    if ioctl_target % k != 0:
        print(f"FAIL: ioctl_target 未按 {k} 块段对齐")
        ok = False
    if new_bc > args.part_blocks:
        print("FAIL: 缩容后 block_count 超过分区块数")
        ok = False
    if new_segs >= ms:
        print("FAIL: 没有缩小（new_segments >= main_segments）")
        ok = False
    print("RESULT:", "PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
