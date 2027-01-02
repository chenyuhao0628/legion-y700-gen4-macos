<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->
# 免格式化保数据实现 Android / macOS 共存（TB322FC / Y700 四代）

> 本文是社区实机验证记录，不是官方保证。操作前请先备份；风险见第 5 节。
> 适用设备：联想拯救者 Y700 四代 `TB322FC` / `elden`，ColorOS 17 移植底包（Android 17，slot `_a`），原厂绿锁 + AOSP testkey + `rollback_index=1738713600` 路线，已 root（KernelSU）。

## 1. 限制条件（先确认全部满足）

- 仅适用于 `TB322FC` / `elden`（12+256GB 已实测）；其它机型、其它固件或 Android 版本未验证，不要照搬。
- `/data` 必须为 **f2fs**（4K block，`/dev/block/dm-15`），物理 `userdata` 为 `/dev/block/sda16`。
- **超级块参数限定**：当前只在实机验证了 `log_blocksize=12`（4 KiB block）、`log_blocks_per_seg=9`（512 块/段）、`segs_per_sec=1`。Linux 6.6.139 的 `f2fs_resize_fs` 按 section 的块数（`BLKS_PER_SEC = blocks_per_seg × segs_per_sec`）对齐和计算；其它布局不要套用本公式，`f2fs_resize_calc.py` 遇到这组以外的值（或 dump 缺少字段）会直接拒绝计算。
- 内核必须支持 `F2FS_IOC_RESIZE_FS` 的**缩小**路径；本机内核 `6.6.139-android15-8-g5d4cdf2ffe45-ab16023396-4k` 已验证。用工具的 `probe` 模式自检：`EINVAL` 表示内核有该 ioctl，`ENOTTY` 表示没有。
- 需要 **root**（KernelSU `su`）执行缩容 ioctl；没有 root 无法使用。
- **已用空间必须小于新容量并留余量**：缩容前 f2fs 已用块数必须明显低于新 `block_count`（建议至少留 10% 余量）；缩容不可逆。
- 缩容过程中不要断电、重启或大量写入；先清理缓存/大文件。
- **分区表边界**：只允许动 `sda16`（userdata）以及其后新建的 macOS 分区（本机 `sda17` macos_esp 1 GiB、`sda18` macos_nvram 8 MiB、`sda19` macos 98.39 GiB）和 `boot_a`；`sda1..sda15`（含 super、persist、keystore 等）**严禁写入**。
- 需要 9008/QDL 刷写 GPT、boot_a 与 macOS 分区；刷前确认电量 ≥50%、直连 USB。
- 该方法替代官方多系统流程中“缩容后格式化 userdata 一次”的步骤（仓库 `MULTI_OS_GUIDE.zh.md` 的默认流程会格式化）；属于社区补充，官方未必接受或跟进。
- 本机是“先改 GPT、后补做 f2fs 缩容”的补救场景；推荐顺序是 **先生成最终 GPT 布局（不刷写）→ 用该布局的 userdata 大小在线缩 f2fs → 重读校验 → 一整套镜像验证通过后再用同一 QDL 会话统一刷写**（见第 3 节）。

## 2. 原理与精确计算

- 缩小 GPT 的 `sda16` **不会**自动缩小 f2fs；f2fs 仍按旧 `block_count` 报告容量（本机缩容前 55,418,451 块，约 211 GiB，而分区已只有 112.01 GiB），继续写入会有越界风险。
- `F2FS_IOC_RESIZE_FS`（ioctl 号 `0x4008f510`）参数是**新的 4K 块数**；内核 `f2fs_resize_fs` 缩小 main area，保留原 slack，`main_blkaddr` 与元数据段不变。
- 计算（全部用精确整数）：
  - `P` = **最终要刷写的 GPT 布局**中 `sda16` 的 4K 块数（分区字节数 ÷ 4096）= 该布局 `layout_summary.json` 里 userdata 的 `num_sectors`。不同规划工具/参数给出的 `P` 可能不同，**不要照抄示例值**。
  - `B` = 当前 `block_count`；`M` = `main_blkaddr`；`S` = 当前 `segment_count_main`；每段 `K` = 512 块（2 MiB）
  - 原 slack = `B − (M + S × K)`
  - 新 main 段数 `S'` = `⌊(P − slack − M) / K⌋`（先预留 slack 再取整，保证缩容后 `block_count ≤ P`）
  - 传给 ioctl 的目标 = `T = M + S' × K`（段对齐，是 512 的倍数）
  - 缩容后 `block_count` = `T + slack`，要求 ≤ `P`
- 对齐校验：内核按 `BLKS_PER_SEC = blocks_per_seg × segs_per_sec` 对齐。本机实测参数 `log_blocksize=12`、`log_blocks_per_seg=9`、`segs_per_sec=1` 时 `BLKS_PER_SEC = 512`（section 与 segment 等价），公式成立；`f2fs_resize_calc.py` 会校验这三个值并拒绝其它组合。
- **本机实测数值**：`P=29,361,752`（来自最终布局 `layout_summary.json` 的 `by_name.userdata.num_sectors`）；`B=55,418,451`；`M=171,520`；`S=107,904`；`K=512`；`log_blocksize=12`；`log_blocks_per_seg=9`；`segs_per_sec=1`；`slack=83`；`S'=57,012`；`T=29,361,664`；缩容后 `block_count=29,361,747`（≤ `P`，余 5 块=20 KiB）；`section_count=57,012`；`segment_count=57,346`；元数据段 ckpt/sit/nat/ssa = 2/8/112/212 不变；缩容前已用块 18,764,227（约 71.6 GiB）。
- 工具 `tools/DataKeep/f2fs_resize_calc.py` 可完成上述计算与校验。

## 3. 操作方法

### 3.1 备份（必做）

1. 备份 `/sdcard` 等重要数据到电脑或外置盘（操作前请自行完整备份）。
2. 备份 GPT（`gpt_main0.bin`/`gpt_backup0.bin`）、`boot_a`、`vbmeta_a`、`dtbo_a` 等；记录 `df -k /data`、`stat -f /data` 与超级块（见 3.2）。
3. 确认电量 ≥50%，直连电脑 USB。

### 3.2 读取 f2fs 超级块（只读）

```bash
# 先确认 /data 的实际设备（本机为 /dev/block/dm-15，编号可能因机型/底包变化）：
#   adb shell 'mount | grep " /data "'
# dump.f2fs 是指向 fsck.f2fs 的符号链接，用 exec -a 指定程序名
adb shell 'su -c "exec -a dump.f2fs /system/bin/fsck.f2fs -d 1 /dev/block/dm-15"' > dump.txt
```

记录 `block_count`、`main_blkaddr`、`segment_count_main`、`log_blocksize`、`log_blocks_per_seg`、`segs_per_sec`；分区大小以最终 GPT 布局为准（见 3.3）。`f2fs_resize_calc.py --dump-file` 会从 dump 文件自动读取并校验这些参数（仅接受 12 / 9 / 1）。

### 3.3 先生成最终 GPT 布局（只生成文件，此时不要刷写）

- 用仓库工具规划最终要刷写的 GPT 与 rawprogram XML。`plan` 必须带 `--gpt-main` 与 `--out-dir`（本机实测命令）：
  ```bash
  python3 scripts/elden_multiboot.py plan --preset android-macos --gpt-main <原厂gpt_main0.bin> --android-gib 112 --slot a --out-dir <plan_dir>
  ```
  本机生成的布局在 `final_multiboot55/layout_summary.json`；参数与用法以脚本 `--help` 为准。
- 从最终布局的 `layout_summary.json` 读取 userdata 的 `num_sectors`，作为下一步 `--part-blocks` 的值。`elden_multiboot.py plan` 的输出结构是 `by_name.userdata.num_sectors`（本机 `29361752`）；`elden_gpt_carve.py` 生成的 `layout_summary.json` 是顶层 `userdata.num_sectors`。两者参数名不同：`plan` 用 `--android-gib`，`elden_gpt_carve.py` 用 `--userdata-gib`；即使目标同为 112 GiB 结果也不同（本机模拟：29,361,752 对 29,360,128），**不能互换**，必须用你最终要刷写的那份布局文件中的实际值；如果使用其它工具或版本，直接在最终 GPT/rawprogram XML 里核对 userdata 分区大小并记录下来。
- 如果最终布局里 userdata 的实际 `num_sectors` 小于本机示例 `29361752`，缩容计算会按实际值缩小（工具已预留 slack 并保证 `new_block_count ≤ P`）；不要照抄本文示例数字。
- **`stage` 会重新生成 GPT**：`scripts/elden_multiboot.py stage` 每次都会重新调用 `carve_multiboot_gpt()` 生成新的 GPT 与 `layout_summary.json`，不会复用 `elden_gpt_carve.py` 或前一步生成的布局。使用 `stage` 时，`--gpt-main`、`--preset`（或 `--os`）、`--android-gib`、`--shared-gib`、`--esp-mib`、`--slot` 必须与本节 `plan` 的参数**完全一致**（本机 256 GB 模拟：漏传 `--android-gib 112` 会按默认 64 GiB 重新切分，`userdata` 只有 16,778,840 个扇区，比缩容后的 `29,361,747` 块小约 48 GiB）。
- **刷写前硬核对**：重读的 f2fs `block_count` 必须 ≤ `<staged_bundle>/layout_summary.json` 的 `by_name.userdata.num_sectors`（并核对 `segment_count_main` 与计算结果一致），否则不得刷写 GPT。若只想给 `boot_a` 打钩并保留本节 `plan` 的布局，改用 `hook-boot -o <output>`，不要再运行 `stage`。

### 3.4 计算并在 Android 内在线缩容（root）

```bash
# 1) 交叉编译（WSL 安装 gcc-aarch64-linux-gnu）
aarch64-linux-gnu-gcc -nostdlib -static -O2 -fno-builtin -fno-stack-protector -o tools/DataKeep/f2fs-resize tools/DataKeep/f2fs-resize.c

# 2) 推送并赋权
adb push tools/DataKeep/f2fs-resize /data/local/tmp/
adb shell 'su -c "chmod 755 /data/local/tmp/f2fs-resize"'

# 3) 探测内核是否支持（只读，无副作用）
adb shell 'su -c "/data/local/tmp/f2fs-resize /data/local/tmp probe"'
#    -> errno 22 (EINVAL) 表示支持；errno 25 (ENOTTY) 表示无此 ioctl

# 4) 用 3.3 最终布局里 userdata 的实际 num_sectors 作为 --part-blocks（本机示例值 29361752）
python3 tools/DataKeep/f2fs_resize_calc.py --dump-file dump.txt --part-blocks 29361752
#    -> 输出 log_blocksize / log_blocks_per_seg / segs_per_sec 校验结果与 ioctl 目标
#    -> 本机：ioctl 目标 29361664、new_block_count 29361747、RESULT: PASS
#    只有 RESULT: PASS 才能继续；FAIL 时不要执行下一步。

# 5) 执行缩容（把上一步输出的 ioctl_target 填进来）
adb shell 'su -c "/data/local/tmp/f2fs-resize /data/local/tmp 29361664"'
#    -> f2fs-resize: F2FS_IOC_RESIZE_FS to 29361664 blocks: done
```

注意：直接以 `/data` 作为挂载点入口打开目录会被 SELinux 拒绝（errno 13）；工具用同一 f2fs 挂载下可访问的 `/data/local/tmp` 目录 fd 执行 ioctl，效果相同。

### 3.5 验证缩容结果（确认 ≤ 布局分区块数后，才允许刷写 GPT）

```bash
adb shell 'su -c "exec -a dump.f2fs /system/bin/fsck.f2fs -d 1 /dev/block/dm-15"'   # 重新读取超级块
adb shell 'su -c "df -k /data; stat -f /data"'
adb reboot   # 重启后再次验证；并确认 /sdcard 数据、应用可正常打开
```

- **刷写 GPT 的硬性门槛**：重新读取的 `block_count` 必须 ≤ 最终布局 userdata 的 `num_sectors`（3.3 的 `P`），且 `segment_count_main` 与计算一致；不满足时不得刷写 GPT。本机实测：`block_count=29,361,747 ≤ P=29,361,752`（余 5 块 = 20 KiB）。
- 本机结果：`df -k /data` total **117,444,940 KB（112.00 GiB）**，可用约 42.3 GB；`stat` Blocks Total 29,361,235；重启后保持；dmesg 无 f2fs 报错；`/sdcard` 数据正常、491 个应用包。

> ColorOS 设置/文件管理显示 128G 是**标称容量**（112 GiB userdata 归到 128GB 标称档位），不是错误；以 `df` 为准。

### 3.6 准备并验证全部镜像（先全部完成，再刷写）

- **boot_a**：用 `scripts/elden_multiboot.py hook-boot` 或 `stage`（`--esp-shim` + `--esp-fd` + `--stage0` + 原厂 `--android-boot` + `--avb-key`；`hook-boot` 子命令对应参数名是 `--android` 而不是 `--android-boot`）生成 `boot-elden-multiboot-signed.img`：Stage0 + BootShim/UEFI + 原厂 Android 内核，AOSP testkey 签名，`rollback_index=1738713600`。
- **boot_a 验证**：`python3 scripts/elden-sign-boot.py verify <img>` → `signature_valid`、`payload_hash_valid` 为 true；`python3 scripts/elden_multiboot.py inspect-boot <img>` → `passed: true`。
- **其余镜像**：准备多系统 bundle 中的 GPT、`esp.fat`、`macos_nvram.img`、`disk.sparse` + `disk-header.sparse` 与签名后的 boot 镜像。`stage` 没有 `--require-user-payloads` 参数（内部审计默认 `require_user_payloads=False`，不会检查缺失的 `disk.sparse`/`disk-header.sparse`）；把 sparse 镜像放入 `<bundle>` 后单独运行：
  ```bash
  python3 scripts/elden_multiboot.py doctor --bundle <bundle> --require-user-payloads
  ```
  确认所有必需的用户载荷与镜像齐全、通过。
- **XML 校验**：用 `scripts/verify_release.py --xml <XML>` 校验时，`layout_summary.json` 需与 XML 同目录。`flash_gpt0_multiboot.xml` 必须加 `--custom-gpt`；`flash_stage2b_multiboot.xml` 与 `flash_multiboot_esp_boot.xml` 必须加 `--custom-gpt --allow-boot-a`（校验 slot B 时另加 `--gpt4 <gpt_main4.bin>`）。
- 可选：自定义启动横幅（本机做法）——把 `erhai-esp.fd` 的 SEC 字符串 `Project Silicium for %a %a` 改为 `Project Silicium for Y700`（独立副本，原预编译包不改），再走上面 stage 流程；改完必须重新签名并验证；本机 boot_a sha256 `1ccb471d…1282aad`。

### 3.7 一次性统一 QDL 刷写（同一会话）

- 前提：3.5 的 f2fs 校验已通过，且 3.6 的全部镜像、boot_a 签名验证与 `doctor --require-user-payloads` 都已通过。**不要在镜像还没准备/验证完时先刷 GPT。**
- 用**同一个 QDL 会话**刷写 GPT 与 stage2b 载荷（`flash_stage2b_multiboot.xml` 已包含 ESP、NVRAM、macOS sparse 镜像与 `boot_a`；以仓库实际生成的 XML 为准）：

  ```powershell
  qdl.exe -n -s ufs loader.melf flash_gpt0_multiboot.xml flash_stage2b_multiboot.xml   # 先 dry-run 预演（不写入）
  qdl.exe -s ufs loader.melf flash_gpt0_multiboot.xml flash_stage2b_multiboot.xml
  ```

- 禁止只刷 GPT 后中途复位再刷其它分区（参考仓库 Pitfall #78）。不要重复刷写已经写入且在本次会话中未变更的分区。
- 完成后重启；`unixnu.toml` 可设 `default = "android"`、`timeout = 10`（本机当前值）。
- 本机实测做法也是：先完成 bundle/doctor/签名验证，再在同一 QDL 会话刷 GPT + ESP/NVRAM/macOS sparse + boot_a；之后（12-29）改启动横幅时，先重新生成、签名、`inspect-boot`/`verify` 验证新 boot_a，再单独 QDL 刷 `boot_a`（只变更该分区）。

## 4. 所用工具

| 工具 | 位置 | 说明 |
| --- | --- | --- |
| `f2fs-resize`（源码） | `tools/DataKeep/f2fs-resize.c` | 调用 `F2FS_IOC_RESIZE_FS`（0x4008f510）；裸 syscall、无 libc；面向 TB322FC/elden 的纯 `BSD-2-Clause-Patent` 独立实现（在线缩容思路参考 `hxnu-mainline-kernel` 的 `legacy-hackios`） |
| 编译脚本 | `tools/DataKeep/build.sh` | `aarch64-linux-gnu-gcc -nostdlib -static -O2 -fno-builtin -fno-stack-protector` |
| 计算/校验脚本 | `tools/DataKeep/f2fs_resize_calc.py` | 输入超级块字段（或 dump 文件）与最终布局的 userdata 分区块数，校验 `log_blocksize=12`/`log_blocks_per_seg=9`/`segs_per_sec=1` 与 section 对齐，输出 slack、新段数、ioctl 目标、缩容后 block_count，并校验 ≤ 分区 |
| 设备自带 `dump.f2fs` | `/system/bin/dump.f2fs` → `fsck.f2fs` | 用 `exec -a dump.f2fs /system/bin/fsck.f2fs -d 1 /dev/block/dm-15` 读取超级块 |
| 仓库工具 | `scripts/elden_multiboot.py`、`scripts/elden_gpt_carve.py`、`scripts/elden-sign-boot.py`、`scripts/prepare_stage2b.py` | GPT 规划/雕刻、Stage0 hook、AVB 签名与验证、Stage2B 打包；规划工具生成的 `layout_summary.json` 字段结构不同，以最终要刷写的布局为准 |
| 9008 工具 | QDL v2.9.1（`qdl.exe`）、loader（`loader.melf` / `prog_firehose_ddr.elf`）、rawprogram XML | 刷 GPT/boot_a/macOS 分区 |

## 5. 可能后果与风险

- **数据丢失（最高风险）**：块数/对齐算错、缩容中断电/重启、内核 bug、已用空间超过新容量，都会损坏 f2fs；缩容不可逆。**操作前必须完整备份**。
- **不可逆**：f2fs 缩小后不能直接恢复原大小；要扩回需另行 resize 扩展，可能还要改 GPT。
- **布局不一致风险**：不同规划工具/参数生成的 userdata 大小可能不同（如本机 112 GiB 下 plan 为 29,361,752 块、carve 为 29,360,128 块）。必须用**最终要刷写的那份布局文件**里的实际 `num_sectors` 作为 `--part-blocks`，并在缩容后确认 `block_count ≤ num_sectors` 再刷写 GPT；混用两套布局会把文件系统撑出分区。
- **未验证的超级块布局**：`f2fs_resize_calc.py` 只接受 `log_blocksize=12`、`log_blocks_per_seg=9`、`segs_per_sec=1`；其它参数直接拒绝，不要绕过校验手算。
- **旧 raw 备份不能直接写回**：改 GPT 后旧布局的 `userdata` raw 镜像与旧 GPT 会破坏新分区（ESP/macOS）；只能用新 GPT + 新分区布局。
- **boot_a 签名不匹配**（rollback_index、AOSP testkey）会导致无法启动；可用 9008 回刷原厂 boot_a。
- **误写 sda1..sda15**（super、persist、keystore 等）会导致变砖、丢基带/传感器校准/DRM 等；严格只写 sda16–sda19 与 boot_a。
- **显示 128G 标称**：ColorOS 按标称容量显示，并非分区错误；若以“可用空间”为准，df 才准确。
- **无质保**：工具为社区自编/参考实现，不同固件与内核行为可能不同；不保证官方仓库接受该方案；不提供任何担保。
- **保修/安全**：保持原厂绿锁 + AOSP testkey 路线；不要为了本方法解锁 BL。

## 6. 本机实测摘要（2026-12-28/29）

- 设备：TB322FC 12+256，ColorOS 17（Android 17），内核 `6.6.139-android15-8-g5d4cdf2ffe45-ab16023396-4k`，KernelSU root。
- 缩容前超级块：`block_count` 55,418,451；`main_blkaddr` 171,520；`segment_count_main` 107,904；`log_blocksize=12`；`log_blocks_per_seg=9`；`segs_per_sec=1`。
- 布局来源：`elden_multiboot.py plan --preset android-macos --android-gib 112 --slot a` 的最终 `layout_summary.json`；`by_name.userdata.num_sectors=29,361,752`（没有用 `elden_gpt_carve.py`）。
- 缩容：`block_count` 55,418,451 → 29,361,747；`segment_count_main` 107,904 → 57,012；`main_blkaddr` 171,520 不变；`section_count` 57,012；`segment_count` 57,346；元数据段 2/8/112/212 不变；ioctl 29,361,664；分区 29,361,752 块；余 5 块（20 KiB），`29,361,747 ≤ 29,361,752`。
- 结果：`df` 112.00 GiB，可用约 42.3 GB；重启保持；`/sdcard` 正常、491 个应用包、dmesg 无 f2fs 报错。
- 当时的刷写顺序：先生成最终布局、boot_a 与全部镜像并完成 `doctor`/`inspect-boot`/XML 验证，再用同一 QDL 会话刷 GPT + ESP/NVRAM/macOS sparse + boot_a；12-29 修改启动横幅时也是先重新签名并验证新 boot_a，再单独 QDL 刷 `boot_a`。
- 备注：本机先改 GPT 后补做缩容（补救场景）；推荐顺序是先缩 f2fs 并重新校验，再刷写 GPT。
