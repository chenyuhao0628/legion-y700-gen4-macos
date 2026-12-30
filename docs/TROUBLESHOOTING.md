# 常见报错与排错指南（TB322FC / `elden`）

面向首次上手（完整从零安装请先读 **[首次从零安装完整指南 `docs/FIRST_INSTALL.md`](FIRST_INSTALL.md)**，多系统请读 **[中文多系统安装教程 `docs/MULTI_OS_GUIDE.zh.md`](MULTI_OS_GUIDE.zh.md)**）、不同 ZUXOS 版本（`1.5.10.096` / `1.5.10.063` / `1.1.11.073` / `1.5.10.259` / `1.5.10.358`）或不同容量（12+256 vs 16+512）用户的速查手册。

---

## 0. 杀手级排错武器：黑匣子日志一键读取（崩溃 / 莫名重启 / 睡死必取） {#blackbox-logs}

Y700 四代（`TB322FC`）的默认内核启动参数已经全程开启**三套跨重启保留的硬件黑匣子**：
1. **复位原因黑匣子（`erhai-reset-cause-sdam=0x6e` → `machdep.sm8750_last_reset`）**：保存在 PMK8550 PMIC 的 `SDAM2` 非易失寄存器里，明确记录上一次是如何结束的（正常重启 / 内核 panic / 看门狗超时 / 启动守卫复位）。
2. **内核崩溃现场黑匣子（`erhai-panic-record=0xc2200000` → `machdep.sm8750_last_panic`）**：保存在独立物理保留内存中，记录上一次内核 panic 的堆栈与故障现场。
3. **重启前内核日志环形黑匣子（`pstore-console=0xc2000000`，2 MiB → `machdep.sm8750_last_console`）**：重启不丢失，完整留存**上一次重启/睡死/崩溃前最后吐出的内核日志**。

### 场景 A：平板自己重启、睡死或卡顿后，重新开机能进桌面（最常用）

重启进桌面后**尽快**在平板 macOS 终端运行一键采集与自动脱敏脚本（会把三大黑匣子、`dmesg`、版本信息、关键硬件遥测与最近系统日志打包到桌面，自动打码序列号 / 私网 IP / MAC / 用户名路径）：

```bash
sudo bash scripts/collect_blackbox_logs.sh
# 若只想 2 秒极速拉取黑匣子（跳过较慢的 log show）：
sudo bash scripts/collect_blackbox_logs.sh --skip-system-log
```

如果平板上没有仓库脚本，直接手动运行这两条原生命令也能立刻导出三大黑匣子：

```bash
sudo sysctl -n machdep.sm8750_last_reset machdep.sm8750_last_panic > ~/Desktop/last-reset.txt
sudo sysctl -n machdep.sm8750_last_console > ~/Desktop/last-console.txt
```

### 场景 B：桌面突然闪退回登录界面（不是整机重启）
- 这通常是图形窗口服务器 `WindowServer` 退出，而非内核重启。
- 请附上 `/Library/Logs/DiagnosticReports/` 中时间对得上的 `WindowServer*.ips` 崩溃报告，以及紧邻时间段的系统日志：`log show --last 10m --style compact > ~/Desktop/system-log.txt`。

### 场景 C：卡在开机黑屏 / 根本进不去桌面（实时硬件串口黑匣子）
- 只要 XNU 内核已启动并跑起 USB 调试通道，用数据线把平板**长边 USB-C 口**连到电脑，即可看到两路 USB CDC 串口：
  - **`ERHAIDBG1`（只读实时日志口）**：内核直接把 `0xc2000000` pstore 环形缓冲里的开机日志实时流式吐出（Mac 上常见设备名 `/dev/cu.usbmodemERHAIDBG1`，可用 `screen` 或 `python3` 只读抓取）；
  - **`ERHAIDBG3`（诊断 Shell 口）**：可免 SSH 执行紧急诊断（详见 [USB 调试手册](USB_HOST_DEBUG_SPEC.md)）。
- 如果连 `ERHAIDBG1` 都没有、屏幕在亮屏前毫秒级无限重启，多半是 UEFI 早期失败（Pitfall #70 / #71 / #77），请直接看下方 **§1** 与 **§6.1 抢进 9008 脱困步骤**。

### 场景 D：多系统下切进 Linux 追查睡死/异常复位原因
- 在 `elden-linux` 中可运行上游 `tools/read-sleep-forensics.py --board boards/elden/board.toml`，直接读取 PMK8550 `SDAM2` 睡眠轮询记录、PMIC `PON` 故障寄存器与 AOSS 复位原因。

> 提 Issue 附日志前，请快速确认未残留个人 Wi-Fi 名称、序列号或账户密码。

---

## 1. AVB 签名与 `rollback_index` / OEM 公钥报错 {#avb-rollback-index}

### 常见报错
- `FAIL [rollback_index_mismatch]: REFUSING rollback_index=1738713600 (expected 0 ...)`
- `GREEN LOCK REDLINE VIOLATION: rollback_index=1738713600 (MUST be 0)`
- `FAIL [pubkey_mismatch]: Public key SHA-1 8fcb864f... != expected AOSP testkey 2597c218...`
- `FAIL [boot_header_v2_unsupported]` / Stage 2A 只刷 `boot_a` 后选 `START` 立刻反复退回 Fastboot（Issue #8 / Pitfall #70）：TB322FC 锁 BL 原厂 ABL 要求 **GKI v4**（`header_version=4, header_size=1584`，无内置 DTB）；旧版脚本直接透传了上游 `boot-build-kc.py` 的 v2 输出。拉取最新代码后直接重跑 `python3 scripts/elden-sign-boot.py sign ...`（或 `repack-v4`）即可自动剥离 v2 头与异板 DTB 并封装为 GKI v4。
- `FAIL [erhai_shim_ramoops_contamination]` / GKI v4 `boot_a` 写入回读一致，但**无 UEFI 文本、直接无限循环重启**（Issue #8 / Pitfall #71）：早期 `elden-prebuilt-boot.tar.zst` 中的 `esp-shim.bin`（及 `UniXNU.efi`、`erhai-hw.dtb`）误带了一加 `erhai` 的 `ramoops` 控制台基址 `0xAFFFA0000` 而非 TB322FC 的 `0xC2000000`，导致 `erhai-esp.fd` 在 `SEC` 阶段的 `MapDiagnosticMailbox()`（DXE/GOP 亮屏之前）校验失败并立即触发 `system_reset()` 循环。重新下载已修复的 `elden-prebuilt-boot.tar.zst`（或以 `ERHAI_BOARD=elden` 重编 `compile_esp_parts`），并用最新 `elden-sign-boot.py` 重签即可（脚本已内置硬拦截）。

### 实测版本与密钥真相
1. **ZUXOS `1.5.10.096`（Android 15，仓库默认基线）**：`boot_a` 与 `vbmeta_a` 均采用标准 **AOSP `testkey`**（`2597c218aae470a130f61162feaae70afd97f011`），且 `rollback_index = 0`。
2. **ZUXOS `1.5.10.063`（Android 16，`BQ2A.250610` / `ST_260111`，Issue #9）**：`boot_a` 与 `vbmeta_a` 仍为标准 **AOSP `testkey`（`2597c218...`）**，`vbmeta rb = 0`，`boot_a rb = 1738713600`（`vbmeta_system rb = 1762300800`）；直接走绿锁 `--match-reference-rollback`，且最新预构建包已内置 `.063` 的 GPU ZAP / VPU35 白名单免重编。
3. **ZUXOS `1.1.11.073`（Android 15，lolinet 公开官方 9008 全量包 `TB322FC_S200001_2506121310_250612_PRC.7z`）**：`boot_a` 与 `vbmeta_a` 同样采用标准 **AOSP `testkey`（`2597c218...`）**，`vbmeta rb = 0`，`boot_a rb = 1738713600`，且其 `abl.elf` 支持正常解锁 BL。
4. **零售高版本 Android 16 ZUXOS `1.5.10.259` / `1.5.10.358`**：实测 `vbmeta_a`、`vbmeta_system_a`、`boot_a`、`recovery_a` 均已切换为**联想私有 OEM 密钥（`8fcb864f...`）**，且 4 个 AVB 链槽位实测回滚值为 `vbmeta@0 = 0`、`recovery@1 = 1`、`vbmeta_system@2 = 1777939200`（2026-05-05）、`boot@3 = 1738713600`（2025-02-05）。因此在未解锁 BL 的 `.259`/`.358` 上，无法直接用公开 AOSP `testkey` 签过 OEM `vbmeta` 链。

### 安全处理路径
1. 先跑只读全量体检，确认本机 `boot_a` 的真实 `pubkey_sha1` 与 `rollback_index`，以及两版官方包的 AVB / ABL / MBN 完整差异：
   ```bash
   python3 scripts/elden-sign-boot.py inspect <你的原厂boot_a.img>
   # 若需评估 .259/.358 -> .073 跨版本降级或排查锁 BL A 槽不可启动（纯离线只读，无第三方依赖）：
   python3 scripts/elden_avb_downgrade_diag.py compare --old <073解包目录> --new <259解包目录> --markdown
   ```
2. 若 `pubkey_matches_aosp_testkey: false`（如 `.259` / `.358` 的 `8fcb864f...`；社区实证 `1.5.10.138` 及更早版本仍为 AOSP `testkey`）：
   - **优先推荐（免降级整机 · LUN4 三分区 testkey 重签）**：依据 `LTBox`（PR #96 / Issues #86–#87）在 TB322FC `.259` 上的真机验证，`.259` 底层 XBL/TZ 可直接加载旧版 testkey `abl.elf`（来自 `.073`/`.096`/`.138`）。使用 `scripts/elden_resign_testkey_chain.py`（详见 [`docs/FIRST_INSTALL.md`](FIRST_INSTALL.md) 第 1.3 节）可**不降级 `.259` 整机、不碰 LUN0 `sda1..sda15`**，仅在 LUN4 重签并写入 `boot_a` + `vbmeta_a`（保留 `vbmeta_system` 与 `recovery` 的原厂 OEM 链及全部回滚值）+ testkey `abl_a`（最后写入），先做原厂安卓绿锁冒烟再切 macOS UEFI。
   - **若计划全量降级 `.073`**：⚠️ 已有锁 BL `.259` 实机反馈刷 `.073` 后 A 槽不可启动（Issue #4，刷回 `.259` 可恢复）。动手前请务必先留存完整备份，并用 `scripts/elden_avb_downgrade_diag.py compare` 核对：① 两包 `abl.elf` 是否均为 `RollbackProtection=NO`；② `xbl`/`tz`/`hyp`/`abl` 等高通 MBN 底层 `anti_rollback_version` 是否在 `.259` 升高；③ 目标 `.073` 包的 `rawprogram*.xml`/`patch*.xml` 是否完整覆盖 `abl_a`/`xbl_a`/`super` 且同步清理 `userdata`+`metadata`。

---

## 2. 固件指纹（`check_firmware_pins.py`）报错 {#firmware-pins}

### 常见报错
- `[MISSING] elden_wifi_fw/amss20.bin` 等 6 个 Wi-Fi 文件缺失
- `[FAIL] elden_gpu_fw/gen80000_zap.mbn` 或 `[FAIL] elden_video_fw/vpu35_4v.mbn`
- `[BANNED] ... matches BANNED OnePlus Pad 2 Pro (erhai) ...`

### 原因与处理
1. **Wi-Fi 6 个文件 `[MISSING]`**：`amss20.bin`、`phy_ucode20.elf`、`aux_ucode20.elf`、`bdwlan.elf`、`regdb.bin`、`qdss_trace_config_v2.cfg` 位于平板 **`modem_a` 分区**（`/image/peach/`），不在 `vendor_a`。注意 `modem_a` 是 **4096 B 扇区的 FAT16 镜像**（带 VFAT 长文件名，8.3 短名为随机哈希），请用 Linux `mount -t vfat -o ro`、`mtools`（`mdir -i modem_a.img ::/image/peach/`）或新版 `7zz` 提取；GPU / 触控 / VPU / 功放 ACF 在 `vendor_a:/firmware/`。
2. **仅 `vpu35_4v.mbn` / `novatek_ts_csot_3k_fw.bin` 失配（`zap`/`gmu`/`acf` 却命中）**：TB322FC 的 `vendor_a` 为带 `lz4_0padding` 的 **EROFS**，`vpu35_4v.mbn`（2,392,776 B）与 `novatek_ts_csot_3k_fw.bin`（253,952 B）包含 > 16 KiB 大压缩簇。**切勿使用 `7z` 或非标准 EROFS 解包器解包 `vendor_a`**（易静默损坏大文件）；请使用 Linux `mount -t erofs -o ro` 或 `erofs-utils`（`fsck.erofs --extract=...` / `dump.erofs --cat`）提取并核对字节数。
3. **不同 ZUXOS 版本 `.mbn` 哈希提示**：不同底包（如 `.063` / `.073` / `.096` / `.096_ST_260201` / `.259` / 未来新 OTA）的高通 PIL 签名段不同，且运行时 `.mbn` 必须与平板当前槽位的 XBL/TZ 匹配。`v0.17.0` 起驱动与脚本已默认启用**三层联想 PIL ELF 证书链校验**：先拦截所有一加固件，再匹配已登记白名单，对未登记的联想新批次只要是合法 32-bit LE ELF 且带有 `Elden Attestation CA1` + `Elden Root CA1` 联想签名链即可直接放行并交由硬件 QTEE 验签（无需等登记哈希）；若需严格仅放行已登记批次可手动传 `--strict-pins` / `--strict-firmware-pins`。
4. **`[BANNED]` 命中一加固件**：严禁混用一加 Pad 2 Pro（`erhai`）固件，请从本机 TB322FC 分区重新提取。

---

## 3. 分区 LBA 与 QDL XML（首次安装 / 256GB / 512GB）报错 {#qdl-xml-lba}

### 常见报错
- `REDLINE VIOLATION: XML <program ...> writes LUN0 [...], overlapping protected sda1..sda15 [6..5972391]!`
- `XML <program ...> mismatch: got LUN0 ..., expected LUN0 ...`
- `missing required attribute file_sector_offset (qdl v2.9.1 rejects it)`

### 原因与处理
1. **绝对红线**：LUN0 的 `sda1..sda15`（`LBA 6..5,972,391`，4096B 扇区）在 12+256 与 16+512 机型上完全一致，**严禁写入**；也**严禁在未切分 `sda17..sda19` 的原厂分区表上直接跑 `scripts/flash_esp.sh`**。
2. **一键安全生成 512GB / 256GB GPT 与 QDL XML**：直接运行 `scripts/elden_gpt_carve.py`：
   ```bash
   python3 scripts/elden_gpt_carve.py \
     --gpt-main <原厂gpt_main0.bin> \
     --userdata-gib 1 \
     --out-dir /tmp/elden-stage2b \
     --update-config <你的elden_config.toml副本>
   ```
   - 512GB（`lastUsable = 123,871,226`）自动生成 `sda19 macos = 6498728+117372499`（**447.74 GiB**）；
   - 256GB（`lastUsable = 61,390,842`）自动生成 `sda19 macos = 6498728+54892115`（**209.40 GiB**）；
   - 1TB 机型动态切分至盘尾 `lastUsable` 并识别为 `1TB`（切分前建议先跑 `--inspect-only` 确认 `sda1..sda15` 保护边界一致）；
   - 输出的主 GPT 严格只有 24,576 B（`LBA 0..5`），配套 XML 自动带齐 `file_sector_offset="0"`。

---

## 4. 休眠硬重启、电源键不息屏与蓝牙外设排查（Issue #3） {#sleep-powerkey-bt}

1. **执行 `sudo pmset -a disablesleep 1`（或接扩展坞）后按电源键无法息屏**：
   - Apple Silicon 上 `IODisplayWrangler` 的 `IORequestIdle` 在禁用系统睡眠时是空操作（Pitfall #19），必须运行配套守护进程 **`elden-powerkey-sleep`** 监听 `Sm8750Policy` 事件触发息屏与瞬时锁屏：
     ```bash
     sudo bash tools/EldenPowerKeySleep/install_powerkey_sleep.sh
     ```
2. **锁屏/空闲进入系统睡眠约 5 秒后闪烁硬重启（无 panic 记录）**：
   - **检查 1（全新 `./tools/build` 板级透传，Pitfall #63）**：旧版上游 `tools/build` 在 `docker run` 时未透传 `ERHAI_BOARD=elden`，会误把 `Sm8750Dpu` 编译为一加 `Tianma NT36532`（GPIO 111/14），亮屏靠 UEFI GOP 能进桌面，但一进 `s2idle`（`sm8750-dpu-cold=3`）就会重置面板硬重启。更新最新补丁并跑 `python3 scripts/verify_release.py --boot-bin BOOT.BIN --profile gpu_touch_wifi_usb_v017_dpuflip`（会自动拦截 `Tianma NT36532` / `ktz8866` 泄露）；机内也可临时执行 `sudo sysctl -w machdep.sm8750_dpu_cold=0` 做 10 秒 A/B 验证。
   - **检查 2（接有 USB 键鼠/U 盘/DP 扩展坞时的自动睡眠，Pitfall #64）**：`AppleUSBXHCI` 不支持 SM8750 DWC3 `s2idle` 挂起。最新 `Sm8750Policy` 已在检测到 USB Host 或 DP AltMode 时自动持有 `IOPMrootDomain` CPU 睡眠断言（`ioreg -r -c Sm8750Policy | grep usb-sleep-hold` 为 `Yes`），自动阻止 `powerd` 锁屏睡死触发 32 秒看门狗复位。
   - **检查 3（连接蓝牙键盘等 BLE 外设时的睡眠隔离，Pitfall #64）**：最新 `Sm8750Bluetooth` 已修复 WCN7861 IBS 跨睡眠唤醒帧同步，并提供免重刷运行时开关——若需测试或规避特定蓝牙键盘在 `kParkUart` 下的休眠兼容性，直接在终端执行：
     ```bash
     sudo sysctl -w machdep.sm8750_bt_park=0
     ```
     即可切换为睡眠期间彻底断电 `BT_EN`（唤醒后自动重传固件重连），无需禁用整机 `s2idle` 深睡（如需持久化可在 `boot-args` 加 `sm8750-bt-park=0`）。
   - **检查 4（`project.img` 未挂载 `Sm8750Video-elden` 导致 `V9c quarantine (power-held 1)` 锁屏硬重启，Pitfall #66）**：若 `dmesg` 出现 `Sm8750Video: V3 version error -12 stage 30` 与 `V9c quarantine (power-held 1, dma-held 1)`，说明 `scratch-project.img` 漏挂 `/Library/Firmware/Sm8750Video-elden`（壁纸 HEVC 硬解打开 VPU 电源域/GDSC/SMMU 后因 `ENOENT` 进入隔离但未下电，与 `s2idle` 撤回 `BCM MM1` 冲突触发 32 秒看门狗硬重启）。最新 `desktop.py`、`VideoBringup.h`（阶段 30..33 预加载失败先完整下电再回退软解）及 `verify_release.py`（直接解包校验 `BOOT.BIN` 内嵌 `DBRDISK1` 流与 `--project-img`）已双重闭环；确保放置联想 `vpu35_4v.mbn`（`.096`/`.073` 或 `.259` 底包均可，需与 `pins/vendor-firmware.lock.toml` 对应）并带 `--rebuild-project` 重打 `BOOT.BIN`。

---

## 5. 禁装模块与 `boot-args` 拼写门禁 {#banned-modules} {#boot-args}

- **永久硬禁模块**：`ErhaiPump`、`ErhaiPenCharger`、`ErhaiKeyboard` 与一加 `AW88261` 功放严禁链接。
- **`boot-args` 白名单**：`verify_release.py` 会自动拦截拼写错误的内核参数（如 `sm8750-sleep-max-s`），并强制 `native-gop-display-rotate` 与 `erhai-touch-fixed-rotate` 成对一致（同为 `0` 或 `90`）。

---

## 6. 进 9008、快速重启脱困与无损还原原厂安卓 {#recovery}

### 6.1 刷机中途出现「快速无限重启、无法长按关机、进不去 9008」怎么脱困？（Pitfall #78）

- **常见触发原因**：
  1. **两条独立 `qdl` 命令未加 `-R`（`--skip-reset`）**：`qdl` 默认每条命令跑完立刻发 `<power value="reset"/>` 自动重启退出 9008；先单独跑 `flash_gpt0_macos.xml` 放任重启会把设备留在“GPT 已改、`macos_esp`/系统盘未写”的半成品态（正确写法为单条合并 `qdl -s ufs <prog> flash_gpt0_macos.xml flash_stage2b_full.xml`，或第一步加 `-R`）。
  2. **使用了旧版有缺陷的预编译 `boot_a`**：旧 `toolkit4.5` 的 `esp-shim.bin` 带一加 `0xAFFFA0000`（Pitfall #71），或 `toolkit5.0`～`5.2` 的 `esp-shim.bin` 截断为 `FD_BYTES=4096`（Pitfall #77），均会在亮屏前毫秒级复位形成 1～3 秒极速循环重启。
  3. **长耗时写盘中途断连或电量欠压**：`disk.sparse`（约 22 GB）刷写约 20 分钟；USB Hub 掉线（Pitfall #7）或 9008 下无 PD 快充导致低电量欠压，也会造成上电即重启。
- **为什么长按电源键“关不了机”？**
  - **插着 USB 线时**，高通 PMIC 检测到 VBUS 有电，长按「电源 + 音量减」触发的是 **S2 硬复位（冷重启）而非彻底关机**，熄灭后立刻又被 VBUS 拉起开机；而极速循环重启也会打断正常软关机。
- **现场抢进 9008 脱困步骤（亲测有效）**：
  1. **先彻底拔掉双口全部 USB 线**（长边 + 短边全拔，不要连电脑也不要插充电器）。
  2. **方法 A（硬复位黑屏瞬间直接抢进 9008，优先推荐）**：
     - 数据线提前直连电脑**主板原生 USB 口（严禁经过 USB Hub / 扩展坞）**，电脑端先打开设备管理器或命令行准备就绪；
     - 平板拔线状态下，长按 **「电源 + 音量减」约 10～12 秒** 触发硬复位——在屏幕彻底黑灭 / 重启切换的那一瞬间，**立刻松开「电源」和「音量减」，只按住「音量加」不放**，同时把线插进平板**长边 USB-C 口**保持 3～5 秒；
     - 卡中 PBL 上电窗口后，设备会直接锁进 9008（屏幕保持全黑、不再循环重启）。
  3. **方法 B（先卡进 Fastboot 停住重启，再关机进 9008）**：
     - 拔线状态下，在快速重启黑屏的间隙**只按住「音量减」不放**，尝试停在 Fastboot 界面；进入后用音量键选 **`Power off`** 电源键确认彻底关机，随后**只按住「音量加」**插**长边口**进 9008。
  4. **方法 C（排查低电量欠压秒重启）**：
     - 若刷 20 分钟前电量不足或持续重启发热，先拔线停机/降温或用原厂充电器静置补电 20～30 分钟确认不再循环闪启，再按方法 A 进 9008。
  5. **务必核对 3 条物理前提**：① 必须插**长边 USB-C 口**（短边口不支持 9008）；② 必须**直连原生 USB 口**（去 Hub）；③ 进 9008 瞬间**只能按「音量加」单键**。

### 6.2 进 9008 后一键无损还原原厂安卓

```bash
# ZUXOS 1.5.10.096 / 1.1.11.073 / 1.5.10.063 原厂 AOSP testkey 备份（默认自动兼容 rb=0 与 rb=1738713600）：
scripts/restore_android_boot.sh --boot-img <原厂boot_a.img> [--restore-gpt <原厂gpt_main0.bin>]

# 若平板当前激活的是 B 槽（需提供原厂 gpt_main4.bin 或 --boot-start-sector）：
scripts/restore_android_boot.sh --slot b --gpt4 <原厂gpt_main4.bin> --boot-img <原厂boot_b.img> [--restore-gpt <原厂gpt_main0.bin>]

# ZUXOS 1.5.10.259 / .358 原厂 OEM 签名备份（需平板当前 vbmeta_a/super 匹配或已解锁 BL）：
scripts/restore_android_boot.sh --boot-img <259原厂boot_a.img> --allow-stock-oem [--restore-gpt <原厂gpt_main0.bin>]
```


---

## 7. 首次装机黑屏拒挂系统盘与条纹花屏滚代码排查 {#stage2b-store-and-uefi-fb}

### 7.1 内核串口报 `NativeRamBlock: persistent store refused: the macos partition is smaller than the store` / `rootvnode is not set`（Pitfall #74）
- **症状**：`boot_a`、`BOOT.BIN` 与 XNU 内核均正常启动（电脑可识别到 `COM` / `ERHAIDBG` 串口），但屏幕一直黑屏进不了桌面，内核日志报上述错误。
- **根因**：
  1. 旧版 `elden_gpt_carve.py` 与文档把 `--disk-size-mib` 写成了分区整 MiB（512GB 为 `458486`、256GB 为 `214422`），未扣除 UniXNU 持久化 store 必需的 **`1` 个 header 块 + `ceil(pages / 32768)` 个 bitmap 块**（256GB 少 1,594 扇区 / ~6.2 MiB，512GB 少 3,500 扇区 / ~13.7 MiB）；
  2. 旧版 `prepare_stage2b.py` 直接裸写原始 APFS `disk.img`，未按 `PersistOverlay.h` 封装成 `SHNGDATA` + `SHNGEXT1` store（header + bitmap + pages）。
- **解决**：更新到最新版仓库脚本后：
  - 使用 `elden_gpt_carve.py` 计算出的正确 `--disk-size-mib`（512GB 纯 macOS 为 **`458472`**，256GB 纯 macOS 为 **`214415`**）重建 `disk.img`（或按原 `disk.img` 大小微调 `userdata` 扩出对应扇区）；
  - 用新版 `scripts/prepare_stage2b.py` 重新打包 `disk.sparse` + `disk-header.sparse`（会自动封装为 `SHNGDATA` store 并在打包前通过 `verify_release.py --disk-sparse ... --disk-header-sparse ...` 硬门禁，不通过直接拦停）。
- **补充场景（`NativeRamBlock` 显示 `resumed`，但随后 APFS checkpoint / OMAP 校验失败并报 `rootvnode is not set`，Pitfall #118）**：
  - 若你在 Windows 上使用 QFIL / `fh_loader` 刷写了旧版未拆段的大容量 `disk.sparse`，部分 `fh_loader` 在计算超过 `4 GiB` 的单个 `DONT_CARE` 空洞字节数时会发生 32 位整数溢出，导致镜像尾部的 APFS Object Map 与备份 GPT 被写到提前数十/上百 GiB 的错误偏移。
  - 对照刷写日志中的 `needed at location` 和镜像分段表。先减去本机 macOS 分区起点，再比较每段的相对位置。若某个大空洞之后的几段都提前了相同的整倍数 4 GiB，可据此定位错位。
  - 用本机原来的 `disk.img` 重新运行新版 `scripts/prepare_stage2b.py`，同时替换两个 sparse 文件。多系统包执行 `python3 scripts/elden_multiboot.py doctor --bundle <刷机包目录> --require-user-payloads`，单系统包按[首次安装指南](FIRST_INSTALL.md)校验。检查通过后用 `qdl` 刷写；**若此前已连续失败启动 ≥ 2 次，还需顺带刷回全零 `macos_nvram.img` 或使用向导一键「重置 macOS 启动保护」**（见下方 §7.7，避免卡在 `'macOS' returned: Not Found`）。

### 7.2 刷机后黑屏出现几条白灰噪点横带，或全屏条纹花屏“看得出在滚代码但看不清字”（Pitfall #75）
- **症状**：开机过绿锁后没有正常清晰文字或菜单，而是竖屏出现数条水平白灰噪点带，或全屏密布横向条纹在滚动（类似花屏滚代码）。
- **根因**：`erhai-esp.fd`（`SimpleFbDxe`）或 `UniXNU.efi`（`DarwinLoader`）仍编译成了一加 Pad 2 Pro（`erhai`）的 **`3392×2400`（stride `13568 B`）**，而 Y700 四代物理面板为 **`1904×3040`（stride `7616 B`）**，行宽错位 `1.78×` 导致 UEFI 提示文字与 XNU `-v` 滚屏日志全部被横向切碎折叠成条纹。常见于旧版 Linux 源码构建 `./tools/build firmware --esp`（缺少 `boards/elden/uefi.patch`）或混用了上游一加预编译 `erhai-esp.fd` / `UniXNU.efi`。
- **解决**：
  - 路线 A（推荐）：直接下载本仓库 Releases 的 `elden-prebuilt-boot.tar.zst`（内置已通过 `1904×3040` 门禁校验的 `erhai-esp.fd` 与 `UniXNU.efi`）；
  - 路线 B（源码构建）：确保已将最新版 `boards/elden/`（包含 **`boards/elden/uefi.patch`**）完整复制到上游 `onepluspad-2pro-macos/boards/elden/`，再重新执行 `ERHAI_BOARD=elden ./tools/build firmware --inputs "$INPUTS" --output "$OUT" --esp`，并用最新版 `elden-sign-boot.py` / `verify_release.py` 验包（已自动拦截 `3392×2400`）。

### 7.3 进入 macOS 桌面后屏幕触控完全失灵，内核日志报 `ErhaiTouch: boot state failed, raw RX 00`（Pitfall #76）
- **症状**：ZUXOS `1.1.11.073`（或其它与 `.096` 触控固件不同的 ZUXOS 版本）已正常进入 macOS 桌面，串口中 `ErhaiTouch: trim 15 0e 00 23 65 03` 成功，但随后 SE-DMA 与 bit-bang 回退均报 `ErhaiTouch: boot state failed, raw RX 00` → `controller startup failed`，手指触摸完全无响应。
- **根因**：旧版 `ErhaiTouch`（`Nt36536.cpp::download` 与 `Nt36536Protocol.h`）写死了 `.096` 固件的 ILM/DLM 长度与硬件 CRC32（`0x1fc2c`/`0xc9bbe411`、`0x158c0`/`0x47059e2f`），且 `loadImage()` 仅放行 `.096` 单一 SHA-256；而 `.073` 固件（`1f8c12e8...`）的 ILM 长度与 CRC32 为 `0x1f0a8`/`0xb4fdadf3`、DLM CRC32 为 `0x2d408d74`，导致 NT36536 硬件 CRC 校验失败拒绝启动。
- **解决**：更新到 `v0.17.0-elden-toolkit5.2` 或更新版本的预编译内核包（`elden-prebuilt-kernel.tar.zst`）或补丁集（`Nt36536FwHeader.h`）：驱动已改为直接从 Novatek 二进制头部动态解析 ILM/DLM/INFO 分区表与 CRC，并支持三层联想触控固件鉴权（原生兼容 `.096`、`.073` 及未来任意 ZUXOS 版本，同时永久拦截一加 `nt36536-xn242.bin`）。重新组装 `BOOT.BIN` 并更新 `macos_esp` 即可恢复触控（无需重刷系统盘 `sda19` 或 `boot_a`）。

### 7.4 登录后修改密码失败，日志报 `Access token exists and is already bound` / `Failed to add/update SEP credential`（Issue #13 / Pitfall #79）
- **症状**：预置本地管理员账号已进入桌面、旧密码可正常解锁，但系统设置与 `passwd`/`dscl`/`sysadminctl` 改密全部失败；`sysadminctl -secureTokenStatus` 为 `DISABLED`，`diskutil apfs listUsers` 显示 `No cryptographic users`，`opendirectoryd` 报错 `Ownership not supported on this device.` → `Failed to create or bind access token: Access token exists and is already bound` → `Failed to add/update SEP credential` → `ODErrorCredentialsOperationFailed`。
- **根因**：旧版 `boards/elden/board.toml` 的 `[adt.defaults.u32]` 漏写了 `no-effaceable-storage = 1`（导致 `ioreg -p IODeviceTree -n defaults` 缺失该属性）。在无硬件 SEP / Effaceable Storage 的设备上，首次尝试创建解锁记录时 `opendirectoryd` 会先通过软件 `KeyStoreStandIn` 生成并向 `/System/Volumes/Preboot/<VolumeGroupUUID>/var/db/secureaccesstoken.plist` 写入一个已绑定（bound）的访问令牌，随后调用 `APFSVolumeSetUnlockRecord` 时因 `apfs.kext` 未启用内置占位包装密钥而失败（`ENXIO`），但 `PlistFile` 失败路径不会删掉已落盘的 `secureaccesstoken.plist`；此后每次改密都会读到这份孤儿 bound token 并直接报错拦停。
- **无损恢复（保留现有用户、登录钥匙串与系统盘数据）**：
  1. **根本修复（推荐）**：用包含 `no-effaceable-storage = 1` 的最新 `boards/elden/board.toml` 重编或更新 `BOOT.BIN` 并仅更新 `macos_esp`（不动 `sda19`）。开机验证 `ioreg -p IODeviceTree -n defaults | grep no-effaceable-storage` 存在后，先确认 `diskutil apfs listUsers /System/Volumes/Data` 仍为 `No cryptographic users`，再备份并移走残留的 `/System/Volumes/Preboot/<VolumeGroupUUID>/var/db/secureaccesstoken.plist`，执行 `sudo killall opendirectoryd`，即可在「系统设置 → 用户与群组 → 更改密码」直接无损改密（同时同步 `login.keychain-db`、自动登录 `/etc/kcpassword` 并签发软件 SecureToken）。
  2. **暂不重编 `BOOT.BIN` 的临时无损改密**：若希望立刻改密且暂不启用软件 SecureToken，可先给账号补回禁用标记（不修改密码哈希和数据）：`sudo dscl . -append /Users/<用户名> AuthenticationAuthority ";DisabledTags;SecureToken" && sudo killall opendirectoryd`，再到「系统设置 → 用户与群组 → 更改密码」改密；日后换上含 `no-effaceable-storage = 1` 的 `BOOT.BIN` 后，再删掉该标记并移走残留 `secureaccesstoken.plist` 即可恢复软件 SecureToken。

### 7.5 新装机后自动旋转与自动亮度不工作（`sm8750-sensors-pack = no pack`，Pitfall #82） {#fresh-install-sensors-pack}
- **症状**：新装机可正常进桌面，系统设置里手动切换旋转正常，但物理旋转平板不会自动横竖屏，环境光自动亮度也无效。
- **一条命令诊断**（在平板 macOS 终端执行）：
  ```bash
  ioreg -rc Sm8750Sensors -d 1 | grep -E 'sm8750-sensors-(pack|edge|seq|rpc)'
  /opt/erhai/libexec/sm8750-rotated --probe
  ```
  若看到 `"sm8750-sensors-pack" = "no pack (EFI/DARWIN/erhai-sensors.pack on the ESP)"` 且 `sm8750-sensors-edge = "none"` / `seq = 0`，即确认是 `macos_esp` 缺少传感器配置包。
- **根因**：`Sm8750Sensors` 驱动启动时硬依赖 `EFI/DARWIN/erhai-sensors.pack`（包含本机 `vendor_a/etc/sensors/sns_reg_config`、`config/json.lst`、`soc0` 属性及可选的 `persist` 出厂校准）；未提供该文件时驱动不会启动 FastRPC 文件服务，ADSP 加速度计（`icm4x6xa`）与光感（ALS）均不上线。合规预编译包不能分发厂商传感器文件，旧版首次装机流程漏掉了生成这一步。
- **已装机用户的免重装补救（两种方式任选，均不动系统盘 `sda19`）**：
  1. 先用本机备份的 `vendor_a`（及可选 `persist`）在电脑或平板上生成 `erhai-sensors.pack`：
     ```bash
     python3 scripts/elden_sensor_pack.py build \
       --vendor-dir <vendor_a目录> [--persist-dir <persist目录>] \
       --out /tmp/erhai-sensors.pack
     ```
  2. **方式 A（推荐：在平板 macOS 机内直接补写，无需进 9008）**：把 `erhai-sensors.pack` 拷到平板 `/tmp/erhai-sensors.pack`，在平板终端执行（利用内核硬件隔离的 `EldenEspDisk` 只写 `macos_esp`，绝不触碰 `sda1..sda15` 与 `sda19`）：
     ```bash
     ESP_DEV="/dev/$(ioreg -rc EldenEspDisk -d 4 | awk -F'\"' '/\"BSD Name\"/{print $4; exit}')"
     echo "ESP_DEV=$ESP_DEV"   # 确认输出类似 /dev/disk2（非空再继续）
     sudo sysctl -w machdep.elden_esp_rw_lease=60
     sudo mkdir -p /tmp/elden-esp-mnt && sudo mount_msdos "$ESP_DEV" /tmp/elden-esp-mnt
     sudo cp /tmp/erhai-sensors.pack /tmp/elden-esp-mnt/EFI/DARWIN/erhai-sensors.pack
     sync && sudo umount /tmp/elden-esp-mnt
     sudo sysctl -w machdep.elden_esp_rw_lease=0
     ```
     重启后再次执行 `ioreg -rc Sm8750Sensors -d 1 | grep sm8750-sensors-pack`，看到 `ok: ... sns_reg_config json.lst` 即生效（同时请确认未在 `EldenStatus` 菜单栏打开「方向锁定」）。
  3. **方式 B（9008 仅更新 6 秒 `esp.fat`）**：用 `prepare_stage2b.py --sensors-pack /tmp/erhai-sensors.pack ...` 重新生成带传感器包的 `esp.fat`，仅刷 `macos_esp` 即可。

### 7.6 多系统切回原厂安卓触发 `188101c.remoteproc-spss` CrashDump（Issue #31 / Pitfall #115） {#multiboot-spss-0700}
- **症状**：macOS 27.3 正常开机，但切回原厂安卓（ZUXOS `.259` 或其它版本）时直接卡重启或进入高通 CrashDump 红字报错 `Kernel panic - not syncing: Panicking, auth and reset failed for remoteproc 188101c.remoteproc-spss`；即使写回原厂 LUN4 分区并 Wipe data 仍复现，但仅换回原厂 44 KiB LUN0 GPT 即立刻正常开机。
- **二进制实锤根因**：
  1. TB322FC 原厂整机 6 个 LUN 中，**唯一**携带 GPT Type GUID `0700` Microsoft Basic Data（`EBD0A0A2-B9E5-4433-87C0-68B6B72699C7`）的分区是 LUN4 活动槽 **`modem_a`**（FAT16，存放 `\image\spss*`）。
  2. 原厂 `uefi_a` 中的 `SPSSDxe.efi`（`SPSSLib_BuildLoadCfg`）构造 PIL 请求加载 `\image\spss` 时，**只填了 `PartiGuid = 0700`**，未填 `PartiLabel` 与 `PartiRootGuid`（跨全盘 LUN 扫描）；随后 `PILDxe.efi::MountFatPartition` 设 `MaxHandles = 2` 并硬性校验匹配句柄数 **`== 1`**（`cmp w8, #1`），否则直接返回 `EFI_NOT_FOUND`。
  3. 旧版多系统工具为 `--shared-gib` 切出的 LUN0 `shared_data`（以及研发占位 `all-5os-lab` 的 `windows`）分配了 `0700`，导致全盘同时存在 2 个 `0700` 分区，UEFI 阶段 `SPSSDxe` 加载失败，进入安卓内核后 `188101c.remoteproc-spss` 触发 CrashDump。
- **免重刷系统盘的快速修复**：
  - 更新到最新版仓库（`gpt_planner.py` 已将 `shared_data` 改为 `0FC63DAF-8483-4772-8E79-3D69D8477DE4`，`doctor` 硬拦截非研究 LUN0 `0700` 分区），用原有相同的 `--android-gib` / `--shared-gib` 参数重新运行 `scripts/elden_multiboot.py plan`（或去掉 `--shared-gib` / 避免 `all-5os-lab`），**仅通过 9008 刷写新的 44 KiB `flash_gpt0_multiboot.xml`**（不动 `macos` 系统盘与 `userdata`）即可恢复原厂安卓正常启动。

### 7.7 开机菜单点 macOS 立即提示 `'macOS' returned: Not Found`（Boot Guard 触发 `BOOT.PREV.BIN` 缺失，Pitfall #151） {#boot-guard-not-found}
- **症状**：开机菜单能正常显示 macOS / Android 卡片，安卓也能正常进入，但点 macOS 后**没有白色进度条**，顶部立即弹出 `'macOS' returned: Not Found`（即使底层故障已经修好也反复如此）。
- **根因**：`macos_nvram` 分区前 8 KiB 保存着 Boot Guard 失败次数计数器。若新装机在首次成功进入 macOS 登录界面打卡之前连续启动失败或被强行断电 2 次（`boot_bin >= 2`），`DarwinLoader` 会触发防砖回退，改为加载 `\EFI\DARWIN\BOOT.PREV.BIN`。旧版首次装机 ESP 里只有 `BOOT.BIN` 没有 `BOOT.PREV.BIN`，因此直接返回 `EFI_NOT_FOUND` 并锁死在该提示。
- **小白一键无损修复（推荐，约 5 秒，绝不丢失任何系统与个人数据）**：
  1. 打开电脑端 **Elden 一键向导**（Windows 双击 `EldenWizard.exe` / macOS 双击 `EldenWizard.app`），在首页直接点 **「进不去 macOS / 提示 Not Found？一键修复」** 卡片；
  2. 跟着页面上的 2 步大白话提示操作：确认已选好 `prog_firehose_ddr.elf`（装过会自动填好）→ 平板彻底关机后只按住「音量加」插长边口连电脑 → 亮绿灯后点一次 **「一键自动检测并修复」**；向导会自动读取本机分区表定位 `macos_nvram`（适配 256G / 512G / 1TB 及任意多系统布局）、无损清零 8 MiB 启动保护分区、逐字节回读校验并**自动重启进入系统**。
  3. 命令行等价入口：`python3 elden.py reset-boot-guard`（或 `python3 scripts/elden_restore.py --reset-boot-guard --firehose <prog_firehose_ddr.elf>`）。
- **源头防护**：最新版打包脚本（`prepare_stage2b.py`、`multiboot/esp_packager.py`）与平板机内安装器（`elden_on_device_engine.py`）已在首次装机时自动预置 `EFI/DARWIN/BOOT.PREV.BIN`（首次 OTA 时自动替换为旧版），并在机内「更新 macOS」后自动清零 `macos_nvram`，新装机用户不再触发此锁死。

---

## 8. 双 USB-C 口（长边 / 短边）同时连电脑与充电行为说明 {#dual-usbc-charging}

Y700 四代双 USB-C 口共享同一颗 `usb@a600000` 控制器（通过 TLMM GPIO 29 切换 USB 2.0 `D+/D-`），充电选口由高通 ADSP `battery_charger` 固件自主管理。双口组合实测支持矩阵如下：

| 接线方式 | 实际表现 | 原因与建议 |
| --- | --- | --- |
| **长边 68W PD 充电** 或 **短边 68W PD 充电**（单口） | ✅ **满血快充（实测约 50W 入电池）** | 双口独立均支持原厂 68W PD/PPS 直充，且支持插普通 PD 充电头深度休眠 |
| **长边 PD 充电 + 短边接 USB 2.0 外设**（键鼠/U 盘/2.4G 接收器） | ✅ **支持并存** | `EldenUsbMux` 自动识别纯 PD 充电器，将 USB 2.0 Host 切至短边（GPIO 29 HIGH） |
| **长边接无源外设/扩展坞 + 短边充电**，或 **长边接带 PD 供电的扩展坞** | ✅ **支持并存** | 长边作为 Host 不抢充电输入（或扩展坞直通 PD 供电），实测可边用外设/外屏边充 |
| **长边连电脑（PC/Mac USB 数据）+ 短边插 PD 充电器** | ❌ **仅通数据，短边不供电（甚至掉电）** | **ADSP `battery_charger` 固件「长边优先」选口策略**（已在 `elden-linux` 与 macOS 实机验证）：当双口同时有外部 VBUS 输入时，ADSP 虽能在短边握手 PD 契约，但**强制只从长边（电脑 5V SDP 口）取电**；电脑 USB 口仅 100–500 mA，低于平板亮屏功耗，导致短边空插不充甚至净放电。**建议**：需要边连电脑调试/传文件边快充时，改用 **Wi-Fi SSH / SMB + 单口 68W PD 快充** |
| **长边插 PD 充电器 + 短边连电脑** | ℹ️ **充电正常，短边暂不枚举为电脑调试口** | 当前 macOS `EldenUsbMux` 仅支持将 USB Host（接外设）切换至短边，Device 模式（`DBG1`/`DBG3`/`en1` 连电脑）目前固定绑定长边（GPIO 29 LOW） |
