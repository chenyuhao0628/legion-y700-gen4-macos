<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->
# DataKeep — 免格式化 f2fs 在线缩容工具（TB322FC / Y700 四代）

本目录是 [`docs/PRESERVE_DATA_COEXIST.zh.md`](../../docs/PRESERVE_DATA_COEXIST.zh.md) 的配套工具：
在**不格式化 `/data`** 的前提下，用 `F2FS_IOC_RESIZE_FS` 把 Android 的 f2fs 缩到缩小后的 `sda16` 分区大小，
以便后续用 9008 改 GPT、新建 macOS 分区，保住原有 Android 数据。

## 文件

| 文件 | 说明 |
| --- | --- |
| `f2fs-resize.c` | 调用 `F2FS_IOC_RESIZE_FS`（`0x4008f510`）的 aarch64 静态小程序（裸 syscall、无 libc）。用法：`f2fs-resize <挂载点下的目录> <目标4K块数>` 或 `f2fs-resize <目录> probe`。源自 `hackios-xnu-kernel/tools/android/f2fs-resize.c`，本包修改 `_start` 为全局汇编并调整编译选项以适配 `gcc-aarch64-linux-gnu` |
| `build.sh` | 编译脚本：`aarch64-linux-gnu-gcc -nostdlib -static -O2 -fno-builtin -fno-stack-protector -o f2fs-resize f2fs-resize.c` |
| `f2fs_resize_calc.py` | 计算目标块数并校验对齐：输入 `block_count`/`main_blkaddr`/`segment_count_main`/分区块数（或 `dump.f2fs` 输出文件），输出 slack、新 main 段数、`ioctl` 目标、缩容后 `block_count` |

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

# 4) 读取超级块（/data 在 dm-15；dump.f2fs 是 fsck.f2fs 的符号链接）
adb shell 'su -c "exec -a dump.f2fs /system/bin/fsck.f2fs -d 1 /dev/block/dm-15"' > dump.txt

# 5) 计算目标（本机实测值示例）
python3 f2fs_resize_calc.py --dump-file dump.txt --part-blocks 29361752
# 或：python3 f2fs_resize_calc.py --block-count 55418451 --main-blkaddr 171520 --main-segments 107904 --part-blocks 29361752
#    -> ioctl_target = 29361664，new_block_count = 29361747，RESULT: PASS

# 6) 执行缩容
adb shell 'su -c "/data/local/tmp/f2fs-resize /data/local/tmp 29361664"'
#    -> F2FS_IOC_RESIZE_FS to 29361664 blocks: done
```

注意：直接以 `/data` 作为挂载点入口会被 SELinux 拒绝（errno 13）；改用同一 f2fs 挂载下可访问的 `/data/local/tmp` 目录即可。

## 限制与风险

- 仅适用于 `TB322FC` / `elden` + ColorOS 17 移植底包 + 内核 6.6.139-android15（已验证）；其它固件/内核请先 `probe`。
- 需要 root；缩容不可逆；已用块必须明显小于新容量并留余量；操作前务必备份。
- 目标块数必须按段（512 块）对齐，并满足 `new_block_count ≤ 分区块数`；不要手算后直接执行，先用 `f2fs_resize_calc.py` 校验。
- 详见 [`docs/PRESERVE_DATA_COEXIST.zh.md`](../../docs/PRESERVE_DATA_COEXIST.zh.md) 的限制条件、完整操作步骤与可能后果。
