<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->
# DataKeep — 免格式化 f2fs 在线缩容工具（TB322FC / Y700 四代）

本目录是 [`docs/PRESERVE_DATA_COEXIST.zh.md`](../../docs/PRESERVE_DATA_COEXIST.zh.md) 的配套工具：
在**不格式化 `/data`** 的前提下，用 `F2FS_IOC_RESIZE_FS` 把 Android 的 f2fs 缩到缩小后的 `sda16` 分区大小，
以便后续用 9008 改 GPT、新建 macOS 分区，保住原有 Android 数据。

## 文件

| 文件 | 说明 |
| --- | --- |
| `f2fs-resize.c` | 调用 `F2FS_IOC_RESIZE_FS`（`0x4008f510`）的 aarch64 静态小程序（裸 syscall、无 libc）。用法：`f2fs-resize <挂载点下的目录> <目标4K块数>` 或 `f2fs-resize <目录> probe`。面向 TB322FC/elden 的纯 `BSD-2-Clause-Patent` 独立实现；在线缩容思路参考 `hxnu-mainline-kernel`（`legacy-hackios`） |
| `build.sh` | 编译脚本：`aarch64-linux-gnu-gcc -nostdlib -static -O2 -fno-builtin -fno-stack-protector -o f2fs-resize f2fs-resize.c` |
| `f2fs_resize_calc.py` | 计算目标块数并校验：输入超级块字段（或 dump 文件）与最终布局的 userdata 分区块数；校验 `log_blocksize=12`、`log_blocks_per_seg=9`、`segs_per_sec=1`、section 对齐与 `new_block_count ≤ part_blocks`；输出 slack、新 main 段数、`ioctl` 目标、缩容后 `block_count` |

## 快速使用（设备需 root）

```bash
# 1) 构建（Ubuntu/WSL：sudo apt-get install -y gcc-aarch64-linux-gnu）
bash build.sh

# 2) 推送
adb push f2fs-resize /data/local/tmp/
adb shell 'su -c "chmod 755 /data/local/tmp/f2fs-resize"'

# 3) 探测内核是否支持（只读）
adb shell 'su -c "/data/local/tmp/f2fs-resize /data/local/tmp probe"'
#    errno 22 (EINVAL) → 支持；errno 25 (ENOTTY) → 不支持

# 4) 读取超级块（先用 adb shell 'mount | grep " /data "' 确认 /data 的实际设备：本机为 /dev/block/dm-15，
#    编号可能因机型/底包变化；dump.f2fs 是 fsck.f2fs 的符号链接）
adb shell 'su -c "exec -a dump.f2fs /system/bin/fsck.f2fs -d 1 /dev/block/dm-15"' > dump.txt

# 5) 先确定最终要刷写的 GPT 布局，从它的 layout_summary.json 读取 userdata 的实际 num_sectors，
#    作为 --part-blocks（不要照抄示例数值；不同规划工具的结果可能不同，不能互换）。
#    示例（本机 plan 布局的 29361752）：
python3 f2fs_resize_calc.py --dump-file dump.txt --part-blocks 29361752
# 或手动给字段（优先用上面的 --dump-file；手动模式必须显式传入从 dump.txt 读出的三项超级块参数，
#    且仅支持已验证的 12/9/1）：
python3 f2fs_resize_calc.py --block-count 55418451 --main-blkaddr 171520 --main-segments 107904 \
    --log-blocksize 12 --log-blocks-per-seg 9 --segs-per-sec 1 --part-blocks 29361752
#    -> 校验 log_blocksize=12 / log_blocks_per_seg=9 / segs_per_sec=1；ioctl_target = 29361664，
#       new_block_count = 29361747，RESULT: PASS

# 6) 执行缩容（仅当上一步 RESULT: PASS；把 <ioctl_target> 换成第 5 步输出的 ioctl_target，不要照抄示例）
adb shell 'su -c "/data/local/tmp/f2fs-resize /data/local/tmp <ioctl_target>"'
#    本机示例：<ioctl_target> = 29361664
#    -> F2FS_IOC_RESIZE_FS to <ioctl_target> blocks: done

# 7) 重新读取超级块，确认 block_count ≤ 最终布局的 userdata num_sectors 后再刷写 GPT
adb shell 'su -c "exec -a dump.f2fs /system/bin/fsck.f2fs -d 1 /dev/block/dm-15"'
```

注意：直接以 `/data` 作为挂载点入口会被 SELinux 拒绝（errno 13）；改用同一 f2fs 挂载下可访问的 `/data/local/tmp` 目录即可。

## 限制与风险

- 仅适用于 `TB322FC` / `elden` + ColorOS 17 移植底包 + 内核 6.6.139-android15（已验证）；其它固件/内核请先 `probe`。
- **超级块参数限定**：仅验证 `log_blocksize=12`、`log_blocks_per_seg=9`、`segs_per_sec=1`；其它值（或 dump 缺少这几个字段）会被 `f2fs_resize_calc.py` 拒绝。内核 `f2fs_resize_fs` 按 `BLKS_PER_SEC = blocks_per_seg × segs_per_sec` 对齐。
- 需要 root；缩容不可逆；已用块必须明显小于新容量并留余量；操作前务必备份。
- 目标块数必须按段/section（512 块）对齐，并满足 `new_block_count ≤ 分区块数`；不要手算后直接执行，先用 `f2fs_resize_calc.py` 校验。
- `--part-blocks` 必须取自**最终要刷写的 GPT 布局文件**（`layout_summary.json` 的 userdata `num_sectors`，或在最终 GPT/rawprogram XML 里核对）；`plan` 与 `carve` 工具同名参数的结果可能不同，不要混用。
- 详见 [`docs/PRESERVE_DATA_COEXIST.zh.md`](../../docs/PRESERVE_DATA_COEXIST.zh.md) 的限制条件、完整操作步骤与可能后果。
