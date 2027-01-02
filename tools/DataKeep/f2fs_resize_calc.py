#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""f2fs_resize_calc.py — 计算 F2FS_IOC_RESIZE_FS 的目标块数（4K 块），并校验对齐。

用法（示例为本机 TB322FC 实测值；优先用 --dump-file 自动读取超级块参数）：
  python3 f2fs_resize_calc.py --dump-file dump.txt --part-blocks 29361752
或手动给出超级块字段（必须显式传入从 dump.txt 读出的三项超级块参数；
仅支持已验证的 4K block / 512 块每段 / 1 段每 section）：
  python3 f2fs_resize_calc.py --block-count 55418451 --main-blkaddr 171520 \
      --main-segments 107904 --log-blocksize 12 --log-blocks-per-seg 9 \
      --segs-per-sec 1 --part-blocks 29361752

公式：
  slack        = block_count - (main_blkaddr + main_segments * blocks_per_seg)
  new_segments = (part_blocks - slack - main_blkaddr) // blocks_per_seg   # reserve slack so new_block_count <= part_blocks
  ioctl_target = main_blkaddr + new_segments * blocks_per_seg   # 传给 F2FS_IOC_RESIZE_FS 的 4K 块数
  new_block_count = ioctl_target + slack                          # 内核缩容后的 block_count
要求：ioctl_target 是 blocks_per_seg 的整数倍；new_block_count <= part_blocks；new_segments < main_segments。

超级块参数限制（评审要求）：
  Linux 6.6.139 的 f2fs_resize_fs 按 section 的块数（BLKS_PER_SEC = blocks_per_seg * segs_per_sec）对齐与计算。
  目前只在 TB322FC 实机验证了 4K block、512 块/段、1 段/section 的布局：
      log_blocksize == 12, log_blocks_per_seg == 9, segs_per_sec == 1
  超级块不符合上述取值（或 dump 缺少这些字段）时直接拒绝计算，不输出 ioctl 目标，不要套用本公式。
  --part-blocks 应取最终要刷写的布局（layout_summary.json / GPT）中 userdata 分区的实际 num_sectors，
  不要照抄示例里的 29361752。
"""
import argparse
import re
import sys

EXPECTED_LOG_BLOCKSIZE = 12
EXPECTED_LOG_BLOCKS_PER_SEG = 9
EXPECTED_SEGS_PER_SEC = 1


def parse_dump(path):
    with open(path, encoding="utf-8", errors="ignore") as fh:
        text = fh.read()

    def pick(name):
        m = re.search(rf"(?m)^\s*{re.escape(name)}\s+\[[^\]]*:\s*(\d+)\]", text)
        if not m:
            raise SystemExit(f"dump 文件里找不到字段 {name}：{path}")
        return int(m.group(1))

    return {
        "block_count": pick("block_count"),
        "main_blkaddr": pick("main_blkaddr"),
        "segment_count_main": pick("segment_count_main"),
        "log_blocksize": pick("log_blocksize"),
        "log_blocks_per_seg": pick("log_blocks_per_seg"),
        "segs_per_sec": pick("segs_per_sec"),
    }


def check_superblock_params(log_blocksize, log_blocks_per_seg, segs_per_sec):
    problems = []
    if log_blocksize != EXPECTED_LOG_BLOCKSIZE:
        problems.append(
            f"log_blocksize={log_blocksize}（仅支持 {EXPECTED_LOG_BLOCKSIZE}，4 KiB block）"
        )
    if log_blocks_per_seg != EXPECTED_LOG_BLOCKS_PER_SEG:
        problems.append(
            f"log_blocks_per_seg={log_blocks_per_seg}（仅支持 {EXPECTED_LOG_BLOCKS_PER_SEG}，512 块/段）"
        )
    if segs_per_sec != EXPECTED_SEGS_PER_SEC:
        problems.append(
            f"segs_per_sec={segs_per_sec}（仅支持 {EXPECTED_SEGS_PER_SEC}，section 与 segment 对齐等价）"
        )
    return problems


def main():
    ap = argparse.ArgumentParser(description="计算并校验 f2fs 在线缩容（F2FS_IOC_RESIZE_FS）目标块数")
    ap.add_argument(
        "--dump-file",
        help="dump.f2fs -d 1 的输出文本（自动读取 block_count/main_blkaddr/segment_count_main/log_blocksize/log_blocks_per_seg/segs_per_sec）",
    )
    ap.add_argument("--block-count", type=int, help="当前 f2fs block_count（4K 块）")
    ap.add_argument("--main-blkaddr", type=int, help="当前 main_blkaddr")
    ap.add_argument("--main-segments", type=int, help="当前 segment_count_main")
    ap.add_argument(
        "--part-blocks",
        type=int,
        required=True,
        help="最终 GPT 布局中 sda16 userdata 分区大小（4K 块数，取自 layout_summary.json 的实际 num_sectors）",
    )
    ap.add_argument(
        "--blocks-per-seg",
        type=int,
        default=None,
        help="每段块数；默认由 log_blocks_per_seg 计算（9 → 512），显式给出时必须与之一致",
    )
    ap.add_argument(
        "--log-blocksize",
        type=int,
        default=None,
        help=f"手动模式的超级块 log_blocksize；仅支持 {EXPECTED_LOG_BLOCKSIZE}",
    )
    ap.add_argument(
        "--log-blocks-per-seg",
        type=int,
        default=None,
        help=f"手动模式的超级块 log_blocks_per_seg；仅支持 {EXPECTED_LOG_BLOCKS_PER_SEG}",
    )
    ap.add_argument(
        "--segs-per-sec",
        type=int,
        default=None,
        help=f"手动模式的超级块 segs_per_sec；仅支持 {EXPECTED_SEGS_PER_SEC}",
    )
    args = ap.parse_args()

    if args.dump_file:
        mixed = [flag for flag, val in (
            ("--block-count", args.block_count),
            ("--main-blkaddr", args.main_blkaddr),
            ("--main-segments", args.main_segments),
            ("--blocks-per-seg", args.blocks_per_seg),
        ) if val is not None]
        if mixed:
            print("FAIL: --dump-file 不能与 " + " / ".join(mixed) + " 混用（手动参数会被忽略，可能造成误判）")
            return 1
        sb = parse_dump(args.dump_file)
        bc = sb["block_count"]
        mb = sb["main_blkaddr"]
        ms = sb["segment_count_main"]
        lbs = sb["log_blocksize"]
        lbps = sb["log_blocks_per_seg"]
        sps = sb["segs_per_sec"]
        for flag, key, val in (
            ("--log-blocksize", "log_blocksize", lbs),
            ("--log-blocks-per-seg", "log_blocks_per_seg", lbps),
            ("--segs-per-sec", "segs_per_sec", sps),
        ):
            given = getattr(args, key)
            if given is not None and given != val:
                print(f"FAIL: {flag}={given} 与 dump 文件里的值 {val} 不一致")
                return 1
    else:
        if None in (args.block_count, args.main_blkaddr, args.main_segments):
            ap.error("需要 --dump-file，或同时给 --block-count/--main-blkaddr/--main-segments")
        missing = [flag for flag, val in (
            ("--log-blocksize", args.log_blocksize),
            ("--log-blocks-per-seg", args.log_blocks_per_seg),
            ("--segs-per-sec", args.segs_per_sec),
        ) if val is None]
        if missing:
            ap.error("手动模式必须显式传入从 dump.txt 读出的超级块参数: " + ", ".join(missing) + "（推荐改用 --dump-file）")
        bc, mb, ms = args.block_count, args.main_blkaddr, args.main_segments
        lbs = args.log_blocksize
        lbps = args.log_blocks_per_seg
        sps = args.segs_per_sec

    bad_nonpos = [f"{name}={val}" for name, val in (
        ("block_count", bc), ("main_blkaddr", mb), ("segment_count_main", ms), ("part_blocks", args.part_blocks),
    ) if val <= 0]
    if bad_nonpos:
        print("FAIL: 块数/偏移必须 > 0: " + ", ".join(bad_nonpos))
        return 1

    problems = check_superblock_params(lbs, lbps, sps)
    if problems:
        print(
            "FAIL: 不支持的 f2fs 超级块参数（f2fs_resize_fs 按 BLKS_PER_SEC 对齐；仅验证了 "
            f"log_blocksize={EXPECTED_LOG_BLOCKSIZE} / log_blocks_per_seg={EXPECTED_LOG_BLOCKS_PER_SEG} / "
            f"segs_per_sec={EXPECTED_SEGS_PER_SEC}）: " + "; ".join(problems)
        )
        return 1

    k = 1 << lbps
    if args.blocks_per_seg is not None and args.blocks_per_seg != k:
        print(f"FAIL: --blocks-per-seg={args.blocks_per_seg} 与 log_blocks_per_seg={lbps} 不一致（应为 {k}）")
        return 1
    blocks_per_sec = k * sps

    slack = bc - (mb + ms * k)
    if slack < 0:
        raise SystemExit(f"数据异常：slack={slack} < 0（block_count/main_blkaddr/main_segments 不一致）")
    if slack >= blocks_per_sec:
        print(f"FAIL: slack={slack} 必须小于 blocks_per_sec={blocks_per_sec}（超级块数据异常或与已验证布局不符）")
        return 1
    new_segs = (args.part_blocks - slack - mb) // k
    if new_segs <= 0:
        print("FAIL: new main segment count <= 0 (part_blocks too small or slack too large)")
        return 1
    ioctl_target = mb + new_segs * k
    new_bc = ioctl_target + slack

    print(f"block_count        = {bc}")
    print(f"main_blkaddr       = {mb}")
    print(f"main_segments      = {ms}")
    print(f"log_blocksize      = {lbs}")
    print(f"log_blocks_per_seg = {lbps}")
    print(f"segs_per_sec       = {sps}")
    print(f"blocks_per_seg     = {k}")
    print(f"blocks_per_sec     = {blocks_per_sec}")
    print(f"slack              = {slack}")
    print(f"part_blocks        = {args.part_blocks}")
    print(f"new_main_segments  = {new_segs}")
    print(f"ioctl_target       = {ioctl_target}   (4K blocks, 传给 F2FS_IOC_RESIZE_FS)")
    print(f"new_block_count    = {new_bc}   (缩容后 block_count = ioctl_target + slack)")
    print(f"剩余块数           = {args.part_blocks - new_bc}   (={((args.part_blocks - new_bc) * 4)} KiB)")

    ok = True
    if ioctl_target % blocks_per_sec != 0:
        print(f"FAIL: ioctl_target 未按 section（{blocks_per_sec} 块）对齐")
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
