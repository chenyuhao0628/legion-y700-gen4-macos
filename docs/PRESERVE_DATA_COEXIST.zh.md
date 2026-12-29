<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->
# 免格式化保数据实现 Android / macOS 共存（TB322FC / Y700 四代）

> 本文是社区实机验证记录，不是官方保证。操作前请先备份；风险见第 5 节。
> 适用设备：联想拯救者 Y700 四代 `TB322FC` / `elden`，ColorOS 17 移植底包（Android 17，slot `_a`），原厂绿锁 + AOSP testkey + `rollback_index=1738713600` 路线，已 root（KernelSU）。

## 1. 限制条件（先确认全部满足）

- 仅适用于 `TB322FC` / `elden`（12+256GB 已实测）；其它机型、其它固件或 Android 版本未验证，不要照搬。
- `/data` 必须为 **f2fs**（4K block，`/dev/block/dm-15`），物理 `userdata` 为 `/dev/block/sda16`。
- 内核必须支持 `F2FS_IOC_RESIZE_FS` 的**缩小**路径；本机内核 `6.6.139-android15-8-g5d4cdf2ffe45-ab16023396-4k` 已验证。用工具的 `probe` 模式自检：`EINVAL` 表示内核有该 ioctl，`ENOTTY` 表示没有。
- 需要 **root**（KernelSU `su`）执行缩容 ioctl；没有 root 无法使用。
- **已用空间必须小于新容量并留余量**：缩容前 f2fs 已用块数必须明显低于新 `block_count`（建议至少留 10% 余量）；缩容不可逆。
- 缩容过程中不要断电、重启或大量写入；先清理缓存/大文件。
- **分区表边界**：只允许动 `sda16`（userdata）以及其后新建的 macOS 分区（本机 `sda17` macos_esp 1 GiB、`sda18` macos_nvram 8 MiB、`sda19` macos 98.39 GiB）和 `boot_a`；`sda1..sda15`（含 super、persist、keystore 等）**严禁写入**。
- 需要 9008/QDL 刷写 GPT、boot_a 与 macOS 分区；刷前确认电量 ≥50%、直连 USB。
- 该方法替代官方多系统流程中“缩容后格式化 userdata 一次”的步骤（仓库 `MULTI_OS_GUIDE.zh.md` 的默认流程会格式化）；属于社区补充，官方未必接受或跟进。
- 本机是“先改 GPT、后补做 f2fs 缩容”的补救场景；推荐顺序是 **先在线缩 f2fs，再改 GPT 建 macOS 分区**（见第 3 节）。

## 2. 原理与精确计算

- 缩小 GPT 的 `sda16` **不会**自动缩小 f2fs；f2fs 仍按旧 `block_count` 报告容量（本机缩容前 55,418,451 块，约 211 GiB，而分区已只有 112.01 GiB），继续写入会有越界风险。
- `F2FS_IOC_RESIZE_FS`（ioctl 号 `0x4008f510`）参数是**新的 4K 块数**；内核 `f2fs_resize_fs` 缩小 main area，保留原 slack，`main_blkaddr` 与元数据段不变。
- 计算（全部用精确整数）：
  - `P` = `sda16` 的 4K 块数（分区字节数 ÷ 4096）
  - `B` = 当前 `block_count`；`M` = `main_blkaddr`；`S` = 当前 `segment_count_main`；每段 `K` = 512 块（2 MiB）
  - 原 slack = `B − (M + S × K)`
  - 新 main 段数 `S'` = `⌊(P − M) / K⌋`
  - 传给 ioctl 的目标 = `T = M + S' × K`（段对齐，是 512 的倍数）
  - 缩容后 `block_count` = `T + slack`，要求 ≤ `P`
- **本机实测数值**：`P=29,361,752`；`B=55,418,451`；`M=171,520`；`S=107,904`；`K=512`；`slack=83`；`S'=57,012`；`T=29,361,664`；缩容后 `block_count=29,361,747`（≤ `P`，余 5 块=20 KiB）；`section_count=57,012`；`segment_count=57,346`；元数据段 ckpt/sit/nat/ssa = 2/8/112/212 不变；缩容前已用块 18,764,227（约 71.6 GiB）。
- 工具 `tools/DataKeep/f2fs_resize_calc.py` 可完成上述计算与校验。

## 3. 操作方法

### 3.1 备份（必做）

1. 备份 `/sdcard` 等重要数据到电脑或外置盘（本机备份目录 `F:\平板备份` 的 data 级备份已删除，操作前请自行重新备份）。
2. 备份 GPT（`gpt_main0.bin`/`gpt_backup0.bin`）、`boot_a`、`vbmeta_a`、`dtbo_a` 等；记录 `df -k /data`、`stat -f /data` 与超级块（见 3.2）。
3. 确认电量 ≥50%，直连电脑 USB。

### 3.2 读取 f2fs 超级块（只读）

```bash
# /data 实际在 dm-15；dump.f2fs 是指向 fsck.f2fs 的符号链接，用 exec -a 指定程序名
adb shell 'su -c "exec -a dump.f2fs /system/bin/fsck.f2fs -d 1 /dev/block/dm-15"'
```

记录 `block_count`、`main_blkaddr`、`segment_count_main`、`log_blocksize`、`log_blocks_per_seg`；分区大小可用 `adb shell "df -k /data"` 与本地 GPT 布局（`layout_summary.json`）核对。

### 3.3 在线缩容 f2fs（Android 内，root）

```bash
# 1) 交叉编译（WSL 安装 gcc-aarch64-linux-gnu）
aarch64-linux-gnu-gcc -nostdlib -static -O2 -fno-builtin -fno-stack-protector -o f2fs-resize f2fs-resize.c

# 2) 推送并赋权
adb push f2fs-resize /data/local/tmp/
adb shell 'su -c "chmod 755 /data/local/tmp/f2fs-resize"'

# 3) 探测内核是否支持（只读，无副作用）
adb shell 'su -c "/data/local/tmp/f2fs-resize /data/local/tmp probe"'
#    -> errno 22 (EINVAL) 表示支持；errno 25 (ENOTTY) 表示无此 ioctl

# 4) 计算目标（示例：本机数值）
python3 f2fs_resize_calc.py --block-count 55418451 --main-blkaddr 171520 \
  --main-segments 107904 --part-blocks 29361752
#    -> ioctl 目标 29361664

# 5) 执行缩容
adb shell 'su -c "/data/local/tmp/f2fs-resize /data/local/tmp 29361664"'
#    -> f2fs-resize: F2FS_IOC_RESIZE_FS to 29361664 blocks: done
```

注意：直接以 `/data` 作为挂载点入口打开目录会被 SELinux 拒绝（errno 13）；工具用同一 f2fs 挂载下可访问的 `/data/local/tmp` 目录 fd 执行 ioctl，效果相同。

### 3.4 验证缩容结果

```bash
adb shell 'su -c "exec -a dump.f2fs /system/bin/fsck.f2fs -d 1 /dev/block/dm-15"'   # block_count 应为 29,361,747
adb shell 'su -c "df -k /data; stat -f /data"'
adb reboot   # 重启后再次验证；并确认 /sdcard 数据、应用可正常打开
```

本机结果：`df -k /data` total **117,444,940 KB（112.00 GiB）**，可用约 42.3 GB；`stat` Blocks Total 29,361,235；重启后保持；dmesg 无 f2fs 报错；`/sdcard` 数据正常、491 个应用包。

> ColorOS 设置/文件管理显示 128G 是**标称容量**（112 GiB userdata 归到 128GB 标称档位），不是错误；以 `df` 为准。

### 3.5 修改 GPT 并新建 macOS 分区（9008）

- 使用仓库工具生成新 GPT 与 rawprogram XML：`scripts/elden_multiboot.py plan`（或 `elden_gpt_carve.py`）按 `android-macos` 预设、`--android-gib 112` 等参数规划；也可用 `stage` 生成完整多系统包。
- 本机布局（4K 扇区）：`sda16` userdata 起 5,972,392 / 29,361,752 块（112.01 GiB）；`sda17` macos_esp 起 35,334,144 / 262,144 块（1 GiB）；`sda18` macos_nvram 起 35,596,288 / 2,048 块（8 MiB）；`sda19` macos 起 35,598,336 / 25,792,507 块（98.39 GiB）。
- 9008/QDL 同一会话刷写 GPT + ESP/boot（`qdl.exe -s ufs loader.melf flash_gpt0_multiboot.xml flash_stage2b_multiboot.xml`）；禁止只刷 GPT 后中途复位再刷其它（参考仓库 Pitfall #78）。

### 3.6 boot_a：Stage0 混合引导 + AVB 签名

- 用 `scripts/elden_multiboot.py hook-boot` 或 `stage`（`--esp-shim` + `--esp-fd` + `--stage0` + 原厂 `--android-boot` + `--avb-key`；`hook-boot` 子命令对应参数名是 `--android` 而不是 `--android-boot`）生成 `boot-elden-multiboot-signed.img`：Stage0 + BootShim/UEFI + 原厂 Android 内核，AOSP testkey 签名，`rollback_index=1738713600`。
- 验证：`python3 scripts/elden-sign-boot.py verify <img>` → `signature_valid`、`payload_hash_valid` 为 true；`elden_multiboot.py inspect-boot <img>` → `passed: true`。
- 9008 QDL 只刷 `boot_a`（LUN4，start_sector 113318，24576 sectors）。
- 可选：自定义启动横幅（本机做法）——把 `erhai-esp.fd` 的 SEC 字符串 `Project Silicium for %a %a` 改为 `Project Silicium for Y700`（独立副本，原预编译包不改），再走上面 stage 流程；本机 boot_a sha256 `1ccb471d…1282aad`。

### 3.7 刷 macOS 分区

- 9008 QDL：`esp.fat` → `macos_esp`；`macos_nvram.img` → `macos_nvram`；`disk.sparse` + `disk-header.sparse` → `macos`（LUN0，sparse）。
- 完成后重启；`unixnu.toml` 可设 `default = "android"`、`timeout = 10`（本机当前值）。

### 3.8 提交到 GitHub（本压缩包用法）

```bash
unzip 保数据共存_可提交包_v1.zip -d <legion-y700-gen4-macos>
cd <legion-y700-gen4-macos>
git status
git add docs/PRESERVE_DATA_COEXIST.zh.md tools/DataKeep
git commit -m "docs: add data-preserving Android/macOS coexistence guide and f2fs online resize tool"
git push
```

## 4. 所用工具

| 工具 | 位置 | 说明 |
| --- | --- | --- |
| `f2fs-resize`（源码） | `tools/DataKeep/f2fs-resize.c` | 调用 `F2FS_IOC_RESIZE_FS`（0x4008f510）；裸 syscall、无 libc；源自 `hackios-xnu-kernel/tools/android/f2fs-resize.c`，本包修改 `_start` 为全局汇编并调整编译选项以适配 `gcc-aarch64-linux-gnu` |
| 编译脚本 | `tools/DataKeep/build.sh` | `aarch64-linux-gnu-gcc -nostdlib -static -O2 -fno-builtin -fno-stack-protector` |
| 计算/校验脚本 | `tools/DataKeep/f2fs_resize_calc.py` | 输入超级块字段与分区块数，输出 slack、新段数、ioctl 目标、缩容后 block_count，并校验对齐与 ≤ 分区 |
| 设备自带 `dump.f2fs` | `/system/bin/dump.f2fs` → `fsck.f2fs` | 用 `exec -a dump.f2fs /system/bin/fsck.f2fs -d 1 /dev/block/dm-15` 读取超级块 |
| 仓库工具 | `scripts/elden_multiboot.py`、`scripts/elden_gpt_carve.py`、`scripts/elden-sign-boot.py`、`scripts/prepare_stage2b.py` | GPT 规划/雕刻、Stage0 hook、AVB 签名与验证、Stage2B 打包 |
| 9008 工具 | QDL v2.9.1（`qdl.exe`）、loader（`四代引导.melf`）、rawprogram XML | 刷 GPT/boot_a/macOS 分区 |

## 5. 可能后果与风险

- **数据丢失（最高风险）**：块数/对齐算错、缩容中断电/重启、内核 bug、已用空间超过新容量，都会损坏 f2fs；缩容不可逆。**操作前必须完整备份**。
- **不可逆**：f2fs 缩小后不能直接恢复原大小；要扩回需另行 resize 扩展，可能还要改 GPT。
- **旧 raw 备份不能直接写回**：改 GPT 后旧布局的 `userdata` raw 镜像与旧 GPT 会破坏新分区（ESP/macOS）；只能用新 GPT + 新分区布局。
- **boot_a 签名不匹配**（rollback_index、AOSP testkey）会导致无法启动；可用 9008 回刷原厂 boot_a。
- **误写 sda1..sda15**（super、persist、keystore 等）会导致变砖、丢基带/传感器校准/DRM 等；严格只写 sda16–sda19 与 boot_a。
- **显示 128G 标称**：ColorOS 按标称容量显示，并非分区错误；若以“可用空间”为准，df 才准确。
- **无质保**：工具为社区自编/参考实现，不同固件与内核行为可能不同；不保证官方仓库接受该方案；不提供任何担保。
- **保修/安全**：保持原厂绿锁 + AOSP testkey 路线；不要为了本方法解锁 BL。

## 6. 本机实测摘要（2026-12-28/29）

- 设备：TB322FC 12+256，ColorOS 17（Android 17），内核 `6.6.139-android15-8-g5d4cdf2ffe45-ab16023396-4k`，KernelSU root。
- 缩容：`block_count` 55,418,451 → 29,361,747；`segment_count_main` 107,904 → 57,012；`main_blkaddr` 171,520 不变；`section_count` 57,012；`segment_count` 57,346；元数据段 2/8/112/212 不变；ioctl 29,361,664；分区 29,361,752 块；余 5 块（20 KiB）。
- 结果：`df` 112.00 GiB，可用约 42.3 GB；重启保持；`/sdcard` 正常、491 个应用包、dmesg 无 f2fs 报错。
- 备注：本机先改 GPT 后补做缩容（补救场景）；推荐顺序是先缩 f2fs 再改 GPT。
