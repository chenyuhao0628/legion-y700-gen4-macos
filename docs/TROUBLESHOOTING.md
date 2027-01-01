# 常见报错与排错指南（TB322FC / `elden`）

面向首次上手（完整从零安装请先读 **[首次从零安装完整指南 `docs/FIRST_INSTALL.md`](FIRST_INSTALL.md)**，多系统请读 **[中文多系统安装教程 `docs/MULTI_OS_GUIDE.zh.md`](MULTI_OS_GUIDE.zh.md)**）、不同 ZUXOS 版本（`1.5.10.096` / `1.5.10.063` / `1.1.11.073` / `1.5.10.138` / `1.5.10.259` / `1.5.10.358` / Android 17 `2.5.10.038` 等）或不同容量（12+256 vs 16+512 vs 1TB）用户的速查手册。

<!-- AUTO-INDEX:START -->
## 快速排障索引（症状 / 报错签名速查）

> **命令行检索**覆盖本文、全部 181 条 Pitfall 与 `AI_AGENT_PLAYBOOK.md`，无需安装额外依赖。<br>
> `python3 scripts/elden_kb.py search "<报错码或症状>" --json` · `python3 scripts/elden_kb.py diagnose <黑匣子日志.txt>`

| 章节 | 症状 / 排障主题 | 关联 Pitfall | 跳转 |
| --- | --- | --- | --- |
| §0 | 杀手级排错武器：黑匣子日志一键读取（崩溃 / 莫名重启 / 睡死必取） | — | [直达](#blackbox-logs) |
| §1 | AVB 签名与 `rollback_index` / OEM 公钥报错 | `#70`, `#71` | [直达](#avb-rollback-index) |
| §2 | 固件指纹（`check_firmware_pins.py`）报错 | — | [直达](#firmware-pins) |
| §3 | 分区 LBA 与 QDL XML（首次安装 / 256GB / 512GB）报错 | — | [直达](#qdl-xml-lba) |
| §4 | 休眠硬重启、电源键不息屏与蓝牙外设排查（Issue #3） | `#19`, `#63`, `#64`, `#66`, `#113`, `#114` … | [直达](#sleep-powerkey-bt) |
| §5 | 禁装模块与 `boot-args` 拼写门禁 | — | [直达](#banned-modules) |
| §6 | 进 9008、快速重启脱困与无损还原原厂安卓 | — | [直达](#recovery) |
| §6.1 | 刷机中途出现「快速无限重启、无法长按关机、进不去 9008」怎么脱困？（Pitfall #78） | `#7`, `#71`, `#77`, `#78` | L209 |
| §6.2 | 进 9008 后一键无损还原原厂安卓 | — | L229 |
| §6.3 | 电脑端向导与 9008 握手常见报错（Pitfall #124 / #131 / #139 / #148） | `#124`, `#131`, `#139`, `#148` | [直达](#wizard-and-9008-errors) |
| §7 | 首次装机黑屏拒挂系统盘与条纹花屏滚代码排查 | — | [直达](#stage2b-store-and-uefi-fb) |
| §7.1 | 内核串口报 `NativeRamBlock: persistent store refused: the macos partition is sma`… | `#74`, `#118` | L257 |
| §7.2 | 刷机后黑屏出现几条白灰噪点横带，或全屏条纹花屏“看得出在滚代码但看不清字”（Pitfall #75） | `#75` | L270 |
| §7.3 | 进入 macOS 桌面后屏幕触控完全失灵，内核日志报 `ErhaiTouch: boot state failed, raw RX 00`（Pitfa… | `#76`, `#130` | L277 |
| §7.4 | 登录后修改密码失败，或「隐私与安全 → 仍要打开」输正确密码仍报错（Issue #13 / Pitfall #79 / #170） | `#79`, `#170` | L285 |
| §7.5 | 新装机后自动旋转与自动亮度不工作（`sm8750-sensors-pack = no pack`，Pitfall #82） | `#82` | [直达](#fresh-install-sensors-pack) |
| §7.6 | 多系统切回原厂安卓触发 `188101c.remoteproc-spss` CrashDump（Issue #31 / Pitfall #115） | `#115` | [直达](#multiboot-spss-0700) |
| §7.6.1 | 双系统缩容后卡拯救者安卓动画、或进 Recovery 被弹回双系统菜单怎么办？（Pitfall #156） | `#156` | [直达](#android-recovery-via-fastboot) |
| §7.7 | 开机停在菜单报 `macOS failed twice in a row; automatic boot paused` 或点 macOS 提示 `'`… | `#74`, `#116`, `#118`, `#151` | [直达](#boot-guard-not-found) |
| §7.8 | 机内 3K 触控安装器下载卡死、HTTPS 证书报错与单槽安卓内核缺失（Pitfall #129 / #149 / #150 / #153） | `#129`, `#149`, `#150`, `#153` | [直达](#installer-network-and-seed) |
| §7.9 | 锁屏/息屏重亮后黑屏无输入界面（第三方 `LoginWindow` `VirtualDisplay` 死锁，Pitfall #157）与远程桌面延迟抖动 | `#157` | [直达](#loginwindow-virtualdisplay-and-wifi-latency) |
| §7.10 | 机内安装器装机后 Apple ID 登录报「验证失败 发生未知错误」（缺 `EFI/DARWIN/IDENTITY.BIN`，Pitfall #158） | `#158` | [直达](#apple-id-missing-identity) |
| §7.11 | Apple Music 在线播放失败或自动跳歌（HLS / `-42765`，Pitfall #160） | `#160` | [直达](#apple-music-nohls) |
| §7.12 | MacBook 把平板当 AirPlay 扩展屏时连接成功但全黑（Pitfall #161） | `#161` | [直达](#airplay-extend-display) |
| §7.13 | 开关「屏幕共享 / 远程管理」或辅助功能权限后黑屏（残留 `loginwindow` 实例风暴，Pitfall #162） | `#162` | [直达](#loginwindow-tccd-zombie-storm) |
| §8 | 双 USB-C 口（长边 / 短边）同时连电脑与充电行为说明 | — | [直达](#dual-usbc-charging) |
| §8.1 | Windows / 跨平台通过 USB 串口（`ERHAIDBG3`）与 USB NCM / SSH 排障 | `#16` | [直达](#windows-usb-serial-ssh) |
| §9 | macOS 原生屏幕共享卡在“正在连接”（Issue #27） | — | [直达](#screen-sharing) |
| §10 | Wi-Fi 连不上特定路由器或连上后假死断流（Pitfall #140 / #154 / #155） | `#140`, `#154`, `#155` | [直达](#wifi-compat) |
| §11 | 外接显示器（DP / HDMI）分辨率、高刷与音频排障（Pitfall #112 / #125 / #126） | `#112`, `#125`, `#126` | [直达](#external-display) |
| §12 | 机内 OTA 授权与回滚、触控锁屏（`EldenUnlock`）与更新后权限失效（Pitfall #116 / #120 / #123 / #168） | `#116`, `#120`, `#123`, `#168`, `#172` | [直达](#ota-unlock-tcc) |
| §12.1 | 正式版旧键盘文件被拒绝，或系统和配套工具版本不一致（Pitfall #159） | `#159` | [直达](#ota-release-pairing) |
| §12.2 | 息屏/锁屏后按电源键永久黑屏，但调试口/SSH 在线且报 `Cannot sustain full wake due to emergency sle`… | `#164` | [直达](#thermal-emergency-sleep-black-screen) |
| §13 | 近期社区上报、尚在排查中的已知现象与临时规避 | — | [直达](#known-investigating) |
<!-- AUTO-INDEX:END -->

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

**待机后手势界面被盖住，或画完图案一直进不了桌面（Pitfall #174）**

新版解锁组件会在唤醒时检查窗口。出现“系统未能完成解锁”时可重新画图案或改用系统密码。若一直显示“正在解锁”，等 5 秒点“重新登录”。恢复后在 EldenCenter 点“采集日志”，`powerkey-lock-sleep.txt` 默认覆盖最近一小时。按同一个 `ui` 编号查看唤醒、提交结果和退出顺序。

**强制关机后直接进安卓（Pitfall #175）**

先记下是否插电、接了外屏、看到过倒计时。若已允许 USB 调试，在电脑工具包目录执行第一条命令，保存这次启动信息。等下次从菜单手动选安卓时执行第二条，发回两份报告。两次都要在离开安卓前采集。

```bash
python3 scripts/multiboot/android_boot.py direct > direct.json
python3 scripts/multiboot/android_boot.py menu --compare direct.json > menu.json
```

**按电源键锁屏后只剩鼠标指针，或刚解锁又黑屏（Pitfall #171）**

锁屏切换期间过早休眠会让桌面一直盖着黑屏。先在 EldenCenter「组件与自启」对齐电源键、解锁服务和状态中心，再完成「系统更新」并重启。旧内核仍走原生休眠，设置页会提示更新系统。两边更新后，电源键会等本次锁屏界面显示稳定再息屏。解锁或切换超时会取消本次请求。复现后可在黑匣子日志的 `powerkey-lock-sleep.txt` 中按同一次按键序号核对锁屏与休眠顺序。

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
3. **仅息屏 / 自动熄屏后点亮只有背光、画面全黑无响应（Pitfall #152 / #113 / #114，Issue #53）**：
   - **仅息屏模式触发内核 `DW forceIdle`（Pitfall #152，已修复）**：旧版 `Sm8750Policy` 在仅息屏模式（或插扩展坞降级为仅息屏）时，由 `kernel_task` 直接向 `IODisplayWrangler` 写入 `IORequestIdle=true`，绕过 SkyLight/`WindowServer` 并与 `elden-powerkey-sleep` 的 `pmset displaysleepnow` 竞争，导致再次唤醒时背光点亮但画面冻黑、直到重启。更新至包含 `v1.0.6-elden` 及以后修复的内核（`Sm8750Policy` 仅通过 `sm8750-policy-display-sleep-seq` 交由用户态桥接息屏）即可解决。
   - **自动熄屏唤醒并发切登录会话 / 前摄超时（Pitfall #113 / #114）**：旧版 `EldenStatus` 与 `EldenUnlock` 在慢速会话交接时可能发起两次重叠切屏请求导致黑屏，或锁屏唤醒前摄超时遗留硬件锁；请通过独立 `EldenToolbox`「一键对齐」升级工具箱与配套内核。若仍偶发，重启后第一时间运行 `sudo bash scripts/collect_blackbox_logs.sh` 留存日志（重点看 `DW forceIdle` 与 `synchronize timed out`）。
4. **BLE 蓝牙鼠标断连后无法自动回连、必须忽略设备重新配对（Pitfall #127，Issue #50）**：
   - 旧版 `Sm8750Bluetooth` 提前更新扫描态标志且未正确区分扫描超时与增强连接事件，导致部分 BLE 鼠标（如雷蛇、英菲克等）休眠或断连后无法自动回连。升级至包含 Pitfall #127 修复的内核（`v1.0.3-elden` 及更新版本）即可；排查复现时执行 `sudo bash scripts/collect_blackbox_logs.sh` 即可自动采集 `le-reconnect` 相关状态。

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

### 6.3 电脑端向导与 9008 握手常见报错（Pitfall #124 / #131 / #139 / #148） {#wizard-and-9008-errors}

- **`Sahara 0x1` vs `Sahara 0x25`（Pitfall #139）**：
  - **`Sahara 0x1`（超时 / 未应答）**：常见于进入 9008 后等待过久、经过 USB Hub 或插错短边口；请彻底拔线、长按「电源 + 音量减」关机后重新进入 9008，待向导提示已连接后**立即**重试。
  - **`Sahara 0x25`（引导文件校验被拒）**：常见于误把改名的 `abl.elf` / `LinuxLoader` 当成 Firehose 引导文件传入（仅看文件大小无法辨别）；新版向导已自动校验 ELF 段、入口点与 Firehose 协议特征，请更换为对应 `SM8750` / `TB322FC` 的真实 Firehose 文件。
- **Windows 设备管理器显示无驱动的 `QUSB_BULK_CID:...`，或装驱动时报 `pnputil /force` 退出码 1（Pitfall #131）**：
  - 部分 Windows 10/11 环境拒绝高通官方安装包里的 `/force` 参数，且未装驱动的 `QUSB_BULK` 无法直接被 `qdl` 识别。**不要手动叠装多套第三方 9008 驱动**；请直接使用新版 `EldenWizard.exe` 内置的一键驱动安装（直接解包 WHQL 签名 `qcserlib.inf` 且免 `/force`）与一键 WinUSB 切换（退出时可一键还回 COM 口）。
- **旧版向导报 `ModuleNotFoundError: No module named 'tomllib'` 或找不到同级脚本模块（Pitfall #124 / #148）**：
  - macOS 系统自带 `/usr/bin/python3`（3.9.6）缺少 Python 3.11+ 的 `tomllib`，而 Windows 嵌入式 Python 默认处于隔离 `sys.path` 模式。请升级到新版 `EldenWizard.app` / `EldenWizard.exe`（已内置独立 Python 3.14 运行时与 `sys.path` 修正）。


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
- **补充场景（机内 3K 触控安装器亮屏且固件 `14/14` 全绿，但触控完全无响应，Pitfall #130 / Issue #55）**：
  - 旧版安装器（如早期 `v1.0.2-elden`）里的 Linux 触控驱动 `novatek-nvt36xxx-spi.ko` 硬编码了单一 `PID 0x6097`，在较新批次的 ZUXOS（如 `.251` 固件 `PID 0x609f`）上会返回 `-19`（`-ENODEV`）拒载。
  - **解决**：从 Releases 下载包含多批次 PID 修复的最新 `elden-installer-gki-v4.img`（按 SHA-256 核对，勿仅看旧版本号）重刷 6 秒安装器即可；临时也可通过长边口外接 USB 鼠标完成安装，或通过安装器 USB CDC ACM 诊断串口只读拉取 `dmesg` 与 `/run/erhai/setup.log` 确认报错。

### 7.4 登录后修改密码失败，或「隐私与安全 → 仍要打开」输正确密码仍报错（Issue #13 / Pitfall #79 / #170）
- **症状**：
  1. **改密失败（Pitfall #79）**：预置本地管理员账号已进入桌面、旧密码可正常解锁，但系统设置与 `passwd`/`dscl`/`sysadminctl` 改密全部失败；`sysadminctl -secureTokenStatus` 为 `DISABLED`，`diskutil apfs listUsers` 显示 `No cryptographic users`，`opendirectoryd` 报错 `Access token exists and is already bound` → `ODErrorCredentialsOperationFailed`。
  2. **「隐私与安全 → 仍要打开」输正确密码仍提示错误，但其他地方密码正常（Pitfall #170）**：重刷/更换过 `EFI/DARWIN/IDENTITY.BIN`（或旧版缺少该文件后升级补齐）导致设备 ECID（`/chosen/unique-chip-id`）变化后，Preboot 中的 `secureaccesstoken.plist`（`EFT1`）与 APFS 解锁记录（`EFV1`）仍绑定旧设备身份，`opendirectoryd` 校验报 `Failed getting verifier state ...: 0xe00002bc`、`Failed to create or bind access token: failed to get bind state: 0xe00002bc`，`diskutil apfs listUsers /System/Volumes/Data` 缺失 `Volume Owner: Yes`，导致 `LocalAuthentication` 弹窗持续拒收正确密码（且残留旧记录会阻止系统自动重签，单靠退出重登无法自愈）。
- **根因**：旧版 `boards/elden/board.toml` 曾漏写 `no-effaceable-storage = 1`（Pitfall #79），或设备身份 `unique-chip-id` 变更后内核 `KeyStoreStandIn` 的软件 SecureToken 验证器外层 `FV-DMAC` 校验失败（Pitfall #170）。
- **恢复与复核**
  1. 在 EldenCenter 对齐机内 OTA 更新工具和后台电源服务。旧内核缺少 `no-effaceable-storage = 1` 时先更新系统。看到「设备身份已补齐」提示后需要重启一次，让新身份生效。
  2. 开机巡检会确认 FileVault 已关闭、数据卷未加密、账户和解锁记录可读。自动清理只处理已确认与当前设备身份失配的记录，保留主动禁用 SecureToken 的账户。读取失败时先排查报错，单凭用户列表为空无法判断旧令牌失效。
  3. 在平板终端用 `sudo /usr/local/bin/elden-ota heal-secure-token --dry-run` 只读检查。若显示 `WOULD_HEAL`，去掉 `--dry-run` 执行修复。若显示 `PENDING`，退出登录，输入原密码重新进入桌面，再做只读检查。出现 `PASS` 表示令牌、解锁记录和对应账户的 `Volume Owner: Yes` 已通过复核，最后重试原先失败的操作。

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
- **免重刷系统盘的一键无损修复（推荐，约 5 秒，保留双系统与全部数据）**：
  1. **电脑端一键向导**：打开 `Elden一键向导`，在首页底部点击 **「修复旧版共享盘（解决切安卓 CrashDump）」**（或在体检提示检测到旧版 0700 共享盘时直接点黄框内的一键修复按钮），进 9008 后只读备份原表、仅修改 `shared_data` 的 16 字节 Type GUID（改为 `0FC63DAF-8483-4772-8E79-3D69D8477DE4`）、写回 44 KiB 主尾表（`BackupGPT` + `PrimaryGPT`）并逐字节回读校验后自动重启，全程绝不触碰 `sda1..sda15`、引导与双系统数据；
  2. **命令行等价入口**：`python3 elden.py repair-shared-data`（或 `python3 scripts/elden_restore.py --repair-shared-data --firehose <prog_firehose_ddr.elf>`）；
  3. **平板触控安装器顺带自愈**：老用户使用新版 3K 触控安装器执行 **「更新 macOS」** 或 **「重装 macOS」** 时，检测到旧版 `0700` `shared_data`（且无重叠/未知分区冲突）会自动原地修正这 16 字节 GUID。

### 7.6.1 双系统缩容后卡拯救者安卓动画、或进 Recovery 被弹回双系统菜单怎么办？（Pitfall #156） {#android-recovery-via-fastboot}
- **根因（反汇编原厂 `abl` 与 Stage 0 实锤）**：
  1. 缩小 Android `userdata` 后，原厂 FBE 加密结构失效，安卓首启时会向 `misc`（`sda7`）写入 `boot-recovery` / `--wipe_data` 并重启，请求进入原厂 Recovery 做 `Wipe data/factory reset`。
  2. TB322FC 原厂 `recovery_a` 无独立内核（GKI v4 `IsRecoveryHasNoKernel=1`），进 Recovery 时 ABL 会通过 `boot_a` 内核启动（`Booting into Recovery Mode via Boot`），从而经过双系统 Stage 0。
  3. 原厂 ABL 在 GKI v4（`HeaderVersion == 4`）下会把所有 `androidboot.*` 移入 initrd 尾部 `bootconfig`（`#BOOTCONFIG\n`），**不存在 `androidboot.mode=recovery`**，而是仅在正常启动时往 `bootconfig` 写入 `androidboot.force_normal_boot=0`、Recovery 启动时省略该项。**旧版 `stage0.bin`** 只检查 `/chosen/bootargs` 里的 `androidboot.mode=recovery`，因此会把自动 Recovery 和 Fastboot 选 `Recovery mode` 都误判为正常启动并**弹回 UniXNU 双系统菜单**（同时插线时 VBUS 也会导致手按组合键失败）。
- **处理方式（按当前 `boot_a` 是否含新版 `stage0.bin` 区分，零保护区写入、保留 macOS）**：
  1. **已更新至含 Pitfall #156 修复的新版 `stage0.bin`**：安卓写 `misc` 自动重启，或开机进 macOS 执行 `sudo /usr/local/bin/boot-switch next fastboot && sudo reboot` 后在 Fastboot 按音量键选 **`Recovery mode`** 电源键确认，均可直接穿透 Stage 0 进入联想原厂 Recovery，执行 **`Wipe data/factory reset`** 后重启即可正常进入安卓（动手前请确保安卓个人数据已备份）。
  2. **若当前仍为旧版 `stage0.bin`（出现「点 `Recovery mode` 或安卓请求 Recovery 后弹回 UniXNU 双系统菜单」，例如老版本双系统用户仅做过 macOS 机内 OTA 而未更新活动槽 `boot`）**：
     - **推荐 · 10 秒一键无损升级双系统引导（不丢数据、免找原厂 `boot.img` 备份）**：
       - **电脑端一键向导**：打开 `Elden一键向导`，在首页底部点 **「修复进不去安卓 Recovery（无损升级双系统引导）」**（或体检备份识别出旧版双系统引导时点黄框内一键跳转），连上 9008 后自动备份当前活动槽引导、无损剥离保留原安卓内核并整套换入最新正式版双系统引导，仅写单个 96 MiB 活动槽 `boot`、逐字节回读校验并自动重启（绝不触碰 LUN0 分区表与双系统数据）；
       - **命令行等价入口**：`python3 elden.py upgrade-stage0`（或 `python3 scripts/elden_restore.py --upgrade-stage0 --firehose <prog_firehose_ddr.elf>`；默认严格只用最新正式版，如需显式指定版本或本地引导包可加 `--release-tag <版本号>` / `--prebuilt-boot <elden-prebuilt-boot.tar.zst>`）。
     - **零刷机绕过（临时试探）**：若确认安卓已向 `misc` 写入 `boot-recovery` / `--wipe_data`，可在被弹回的 **UniXNU 双系统菜单里点选一次 Android**（写入 PMK8550 SDAM2 一次性直通标记并冷重启，使 Stage 0 直接放行给 `boot_a` 内核；若 `misc` 仍有效将直接进入原厂 Recovery）；
     - **手工 9008 兜底路径（完全保留 macOS 分区）**：先备份当前双系统 `boot`，再通过 9008 **仅将同版本原厂未 hook 的 `boot` 刷回活动槽**（**绝不要**还原 LUN0 分区表，`sda17..sda19` 的 macOS 原封不动）→ 重启即可直接进原厂 Recovery（或 Fastboot 选 `Recovery mode`）执行 `Wipe data/factory reset` 并确认安卓进入桌面 → 最后把双系统 `boot` 刷回活动槽即可。
- **原厂 Recovery 清除范围提醒（Issue #87）**：不同 ZUXOS/Android 版本的原厂 Recovery 执行恢复出厂设置时，除格式化 `/data`（`sda16`）外，**还可能同时格式化 `/metadata`（实测 Android 17 `ZUXOS 2.5.10.038` 上对应 `sda13`）并重置 `memtag`**。请明确区分「本项目刷写脚本红线禁写 `sda1..sda15`」与「原厂 Recovery 自身执行的清数据操作」；该操作不会修改 LUN0 分区表，也不会触碰 `sda17..sda19` 上的 macOS 分区。

### 7.7 开机停在菜单报 `macOS failed twice in a row; automatic boot paused` 或点 macOS 提示 `'macOS' returned: Not Found`（Boot Guard 触发，Pitfall #151） {#boot-guard-not-found}
- **症状**：
  - **新版 3K 卡片菜单**：能看到 macOS / Android 卡片，顶部提示 `macOS failed twice in a row; automatic boot paused`（中文为「macOS 连续启动失败两次，已暂停自动启动」），点选 macOS 后没有白色进度条、立刻弹出 `'macOS' returned: Not Found`；
  - **老版竖屏蓝条文字菜单（`version 0.1.0` / `Select an entry` / 不支持触控）**：说明 ESP 中的 `UniXNU.efi` 早于 `v1.0.1-elden`（不含 Y700 四代竖屏 `1904×3040` 软件 90° 旋转的 3K 触控选单）。平时单系统 `timeout = 0` 会直接跳过而看不见该界面，一旦触发 Boot Guard 就会停在该菜单并显示红字 `macOS failed twice in a row; automatic boot paused`。
- **根因**：`macos_nvram` 分区前 8 KiB 保存着 Boot Guard 失败次数计数器。若新装机在首次成功进入 macOS 登录界面打卡（`boot-healthy`）之前连续启动失败或被强行断电 2 次（`boot_bin >= 2`），`DarwinLoader` 会触发防砖回退，改为加载 `\EFI\DARWIN\BOOT.PREV.BIN`。旧版首次装机 ESP 里只有 `BOOT.BIN` 没有 `BOOT.PREV.BIN`（或 `BOOT.PREV.BIN` 同样启动失败），就会暂停自动启动并报上述提示。
- **先分清两类情况（用音量键/电源键或触控手动点一次 `macOS`）**：
  1. **立刻闪出 `'macOS' returned: Not Found`** → 属于旧版缺 `BOOT.PREV.BIN` 导致的纯 Boot Guard 锁死，直接执行下方「一键无损修复」清零 `macos_nvram` 即可；
  2. **能往下走但继续黑屏 / 卡进度条 / 反复重启** → 存在真实底层启动失败（若同时还是老版竖屏 `version 0.1.0` 菜单，说明整套镜像偏旧，重点对照上方 **§7.1 旧版 `disk.sparse`（Pitfall #74 / #118）** 或 **§12 OTA `disk.json` 种子失配（Pitfall #116）**，也可连长边口抓 `ERHAIDBG1` 串口日志），建议直接用最新版向导或 3K 触控安装器更新 `macos_esp`（会一并升级到新版 3K 触控菜单并补齐 `BOOT.PREV.BIN`）。
- **小白一键无损修复（推荐，约 5 秒，绝不丢失任何系统与个人数据）**：
  1. 打开电脑端 **Elden 一键向导**（Windows 双击 `EldenWizard.exe` / macOS 双击 `EldenWizard.app`），在首页直接点 **「进不去 macOS / 提示 Not Found？一键修复」** 卡片；
  2. 跟着页面上的 2 步大白话提示操作：确认已选好 `prog_firehose_ddr.elf`（装过会自动填好）→ 平板彻底关机后只按住「音量加」插长边口连电脑 → 亮绿灯后点一次 **「一键自动检测并修复」**；向导会自动读取本机分区表定位 `macos_nvram`（适配 256G / 512G / 1TB 及任意多系统布局）、无损清零 8 MiB 启动保护分区、逐字节回读校验并**自动重启进入系统**。
  3. 命令行等价入口：`python3 elden.py reset-boot-guard`（或 `python3 scripts/elden_restore.py --reset-boot-guard --firehose <prog_firehose_ddr.elf>`）。
- **源头防护**：最新版打包脚本（`prepare_stage2b.py`、`multiboot/esp_packager.py`）与平板机内安装器（`elden_on_device_engine.py`）已在首次装机时自动预置 `EFI/DARWIN/BOOT.PREV.BIN`（首次 OTA 时自动替换为旧版），并在机内「更新 macOS」后自动清零 `macos_nvram`，新装机用户不再触发此锁死。

### 7.8 机内 3K 触控安装器下载卡死、HTTPS 证书报错与单槽安卓内核缺失（Pitfall #129 / #149 / #150 / #153） {#installer-network-and-seed}

- **HTTPS 下载报 `SSL: CERTIFICATE_VERIFY_FAILED (certificate is not yet valid)`（Pitfall #129）**：
  - 安装器启动时高通 PMIC RTC 时钟可能落后真实 UTC 时间，导致 TLS 证书被判尚未生效。新版安装器已内置多源 SNTP + 纯 HTTP `Date` 头自动校时，并在证书时间报错时自动重试；请先确认已连上可访问外网的 Wi-Fi 并使用最新版安装器镜像。
- **下载 `elden-prebuilt-userland.tar.zst` 或 Linux 镜像卡死在 `0.0 MB/s` 不超时、不切源（Pitfall #153）**：
  - 旧版安装器与向导使用阻塞式大块读取且缺少低速熔断，代理节点限速到 `1–2 KiB/s` 时会无限假死。新版已改用非累积 `read1` 滑动窗口低速检测（`< 32 KiB/s` 自动故障切换）、跨源 HTTP `Range` 断点续传，并为本仓库 Release 资源新增 `elden.0v0.live` 兜底；电脑端可在向导「网络下载加速与镜像设置 → 一键测速」切换线路，或在终端运行 `python3 elden.py --probe-mirrors` 测试可达性。
- **未 OTA 过的单槽机或清槽后报「当前槽位缺少可核验的安卓内核」（Pitfall #150）**：
  - 刷入安装器覆盖活动槽 `boot` 后，若备用槽为不可启动状态（`0x80`）且 ESP 尚无原厂内核备份，旧版会中止预检。新版向导与 `scripts/elden-installer-prep.py` 已在签名时自动把活动槽原厂安卓内核封装进 96 MiB 安装器尾部的 `ELDENSD1` 容器（不动备用槽与 LUN4 分区表），使用新版向导重刷安装器即可。
- **锁 BL 预检提示缺少 AOSP `testkey`（Pitfall #149）**：
  - 早期 `v1.0.4-elden` 安装器镜像曾漏打内置公开 `aosp_testkey_rsa4096.pem`，请从 Releases 下载最新版 `elden-installer-gki-v4.img` 并核对 SHA-256。

### 7.9 锁屏/息屏重亮后黑屏无输入界面（第三方 `LoginWindow` `VirtualDisplay` 死锁，Pitfall #157）与远程桌面延迟抖动 {#loginwindow-virtualdisplay-and-wifi-latency}
- **锁屏重亮无输入界面**：
  - **症状**：正常进入桌面后，锁屏或息屏再点亮屏幕时停在空白壁纸/黑屏，没有密码框也没有 `EldenUnlock` 触控 PIN 界面；串口或系统日志出现 `WindowServer` `Display reconfiguration sync timeout` 与 `timed out fence`，`sm8750-dpu-flips` 冻结。
  - **根因**：部分第三方远程桌面软件（如 `UURemote`）在 `/Library/LaunchAgents/` 安装的代理将 `LimitLoadToSessionType` 同时设为 `Aqua` 与 `LoginWindow`。锁屏切换到 `LoginWindow` 会话时，该代理在登录会话中反复创建和销毁 `VirtualDisplay`，引发 `WindowServer` 显示重配超时与合成管线死锁。
  - **定位与修复**：运行 `scripts/collect_blackbox_logs.sh` 检查 `diagnostic-reports.txt` 中的第三方 `LoginWindow` 代理审计项；将对应 `/Library/LaunchAgents/<agent>.plist` 中的 `LimitLoadToSessionType` 收窄为仅 `Aqua`（先备份原 plist，改完后重启验证）。
- **局域网与远程桌面出现 100–150 ms 周期性延迟抖动**：
  - **根因**：WCN7851 默认开启 802.11 节电休眠（DTIM doze，`machdep.sm8750_wifi_ps=1`），在远程桌面串流或低延迟局域网场景下会引入周期性 RTT 尖峰。
  - **解决**：在菜单栏 `EldenStatus` 中打开「**Wi-Fi 低延迟**」开关（由 `elden-refreshd` 持久化向内核下发 `machdep.sm8750_wifi_ps=0`，驱动异步切换固件节电并保留 `awdl0` 隔空投送）；也可在终端临时测试 `sudo sysctl -w machdep.sm8750_wifi_ps=0`。

### 7.10 机内安装器装机后 Apple ID 登录报「验证失败 发生未知错误」（缺 `EFI/DARWIN/IDENTITY.BIN`，Pitfall #158） {#apple-id-missing-identity}
- **症状**：通过旧版机内 3K 触控安装器（`v1.0.4`～`v1.0.6`）安装 macOS 后，在系统设置登录 Apple ID 报错「验证失败 发生未知错误」。
- **一条命令诊断**（在平板 macOS 终端执行）：
  ```bash
  system_profiler SPHardwareDataType | grep -E 'Serial Number|Hardware UUID'
  ioreg -rd1 -c IOPlatformExpertDevice | grep -E 'IOPlatformSerialNumber|mlb-serial-number'
  sudo /usr/local/bin/elden-ota status
  ```
  若看到 `Serial Number (system): Unavailable`、`ioreg` 缺少 `mlb-serial-number`，或 `elden-ota status` 提示 `IDENTITY.BIN : MISSING`，即可确认 `macos_esp` 缺少设备身份文件。
- **根因**：`DarwinLoader` 启动时从 `macos_esp` 读取 64 字节 DRID v2 身份文件 `EFI/DARWIN/IDENTITY.BIN` 并注入 `unique-chip-id`（ECID）、`serial-number`、`mlb-serial-number` 与 NVRAM `MLB`/`ROM`。旧版机内安装器（`elden_on_device_engine.py`）未生成或写入该文件，导致 `akd` 无法完成 Anisette/IDMS 设备身份签发。（注：无 SEP 硬件产生的 BAA 证书日志错误属于预期且**非阻断**，补齐 `IDENTITY.BIN` 后 Apple ID 登录、App Store、Find My、APNs 推送与 iCloud Drive 均可正常工作。）
- **已装机用户的免重装无损修复（三种方式任选，均不动系统盘 `sda19`）**：
  1. **方式 A（推荐：最新版 `elden-ota` 一键安全补齐）**：升级到包含 Pitfall #158 的 `elden-ota` 后直接执行（内部自动申请 `EldenEspDisk` 读写租约、防轮换校验、原子写入、`fsck_msdos -n` 并在退出时恢复只读）：
     ```bash
     sudo /usr/local/bin/elden-ota ensure-identity
     sudo reboot
     ```
     （执行新版 `elden-self-update` 在线更新时也会自动检测并补齐缺失的 `IDENTITY.BIN`，已有合法文件时严格保留绝不覆写。）
  2. **方式 B（尚未升级 `elden-ota` 时的机内手动补写）**：macOS 下 `macos_esp`（`EldenEspDisk`）默认只读挂载，写入前必须先通过 `machdep.elden_esp_rw_lease` 申请临时读写租约（到期自动回只读）：
     ```bash
     python3 scripts/elden_identity.py ensure --file "$HOME/.elden-identity-backup/IDENTITY.BIN"
     ESP_DEV="/dev/$(ioreg -rc EldenEspDisk -d 4 | awk -F'\"' '/\"BSD Name\"/{print $4; exit}')"
     echo "ESP_DEV=$ESP_DEV"   # 确认输出类似 /dev/disk2（非空再继续）
     diskutil unmount "$ESP_DEV" || true
     sudo sysctl -w machdep.elden_esp_rw_lease=120
     sudo mkdir -p /tmp/elden-esp-mnt && sudo mount_msdos "$ESP_DEV" /tmp/elden-esp-mnt
     sudo cp "$HOME/.elden-identity-backup/IDENTITY.BIN" /tmp/elden-esp-mnt/EFI/DARWIN/IDENTITY.BIN
     sync && sudo umount /tmp/elden-esp-mnt && sudo fsck_msdos -n "$ESP_DEV"
     sudo sysctl -w machdep.elden_esp_rw_lease=0
     sudo reboot
     ```
  3. **方式 C（新版 3K 触控安装器）**：使用包含 Pitfall #158 修复的新版 `elden-installer-gki-v4.img` 执行一次「更新 macOS」，会自动检测并补生成 `EFI/DARWIN/IDENTITY.BIN`（同时保留已有身份绝不轮换）。
- **防轮换提醒**：一旦设备已经生成并登录过 Apple ID，**绝不要删除或替换有效的 `IDENTITY.BIN`**（更换 ECID 会使 `IOPlatformUUID`、数据保护钥匙串与蓝牙配对键失效）；建议将该 64 字节文件做个人离线备份，切勿提交到公开仓库。
- **补齐 `IDENTITY.BIN` 后的 Apple 生态实测边界（TB322FC macOS 27.3）**：
  - **✅ 已实证正常**：Apple ID 登录与双重认证、账户设备列表、App Store 浏览与下载、**iCloud 核心服务**（iCloud 云盘、邮件、日历、通讯录、备忘录、提醒事项、iCloud 钥匙串同步 / Octagon `CliqueStatusIn`、查找 `Find My` HTTP 200、照片推送引擎）、APNs 推送、**隔空投送 AirDrop（平板端设为「所有人」）**——无论对端 iPhone / Mac 设为「仅联系人」还是「所有人」，均可经 AWDL 双向正常互传（接收时无需保持 AirDrop 窗口打开）。
  - **⚠️ 部分受限**：
    - **AirDrop（平板端设为「仅联系人」）**：发送方向（平板 → iPhone/Mac）正常，但接收方向对端看不到平板；根因为 `AirDropNW.IDS` 假名（pseudonym）预置报 `IDSPseudonymErrorDomain Code=400 "Invalid URI"`（与 IDS 注册失败同源），日常请将平板端保持「所有人」即可。
    - **Game Center**：面板登录与配置包缓存正常，但好友/联机等依赖 IDS 批量查询的功能受限。
  - **❌ 平台级硬件限制（无 Apple SEP → 服务端 BAA 拒签 IDS）**：macOS 26.7+/27 对 Apple 芯片机型（`Mac17,11`）的 **IDS 服务注册**强制要求安全隔区（SEP）出具出厂硬件引用密钥证明（BAA）。由于高通平台无 SEP，`identityservicesd` 报 `IDSBAASignerErrorDomain Code=4` / `x-apple-baa-error`，Apple 服务器拒绝注册全部 IDS 服务（`ErrorCode=20 / InternalErrorCode=31`，iMessage 报 `FTErrorDomain Code=6001`）。因此 **iMessage、FaceTime、接力（Handoff）、通用剪贴板、连续互通相机、iPhone 镜像、Apple Pay / 钱包** 均属硬件平台边界，无法通过本机设置绕过。
  - **防账号风控提醒**：**请勿在已确认上述现象后高频反复重试登录 iMessage / FaceTime**，以免触发 Apple 服务器风控限制。

### 7.11 Apple Music 在线播放失败或自动跳歌（HLS / `-42765`，Pitfall #160） {#apple-music-nohls}

- **症状**：登录 Apple Music 后，播放未下载的订阅歌曲会卡在开头、进度条跳动或自动跳到下一首。同一首歌下载为普通 AAC 后可以播放。系统日志常见 `FAILED to create SPC`、`OSStatus -42765`、`ICError -7101`。
- **根因**：本机没有 Apple Secure Enclave。上游 `disabled-jobs` 会停用 `com.apple.mobileactivationd`。Music 默认走 HLS + FairPlay Streaming，`lskdd` 向该服务请求 SDCRT 硬件证明失败。`noHLS=true` 后改走渐进式 256 kbps AAC（`.m4p`），仍保留 FairPlay 与订阅校验。无损 ALAC 和杜比全景声只有 HLS 路径，仍然不可用。
- **本仓库做法**：组装 `project.img` 时把 `com.apple.Music noHLS=true` 写入 `opt/erhai/share/system-settings`（仅在尚未设置时写入）。开机 `erhai-project-links` 会应用到 `/Library/Preferences/com.apple.Music`。全新安装、机内安装器和机内 OTA 重拼 `BOOT.BIN` 都会带上该文件。已装用户需完成一次包含本修复的系统更新并重启。
- **核对**：
  ```bash
  defaults read /Library/Preferences/com.apple.Music noHLS
  ```
  期望输出 `1`。然后打开「音乐」，播放一首未下载的订阅歌曲，确认进度持续前进。

### 7.12 MacBook 把平板当 AirPlay 扩展屏时连接成功但全黑（Pitfall #161） {#airplay-extend-display}

- **症状**：MacBook 在「系统设置 → 显示器」里能连上平板，丢包很少，但平板画面全黑。iPhone 投屏到平板也可能失败。
- **根因**：macOS 之间的 AirPlay 镜像默认走 AVConference UDP，并编码 HEVC 4:4:4。本机 `Sm8750VideoHEVC` 只接受 HEVC profile `1/2/3` 且色度为 4:2:0，硬解失败后解码帧数为 0。不要在平板上关闭 `AVConfBasedMirroringReceiverAllowAllDevices`，否则 macOS 27 发送端会因 `/info` 缺少 `hasUDPMirroringSupport` 把平板从显示器列表隐藏。
- **本仓库做法**：开机默认写入 `com.apple.airplay receiverSupports444=false`（仅在尚未设置时）。MacBook 把平板当扩展屏时，仅改接收端往往不够，还要在 **MacBook** 上强制回到经典 TCP `APEndpointStreamScreen` + 4:2:0。
- **操作**：
  1. 平板（接收端）：
     ```bash
     sudo bash tools/elden-airplay-fix.sh receiver
     ```
  2. MacBook（发送端）：
     ```bash
     sudo bash tools/elden-airplay-fix.sh sender
     ```
     若 SIP 拦截 `AirPlayXPCHelper` 重启，重启一次 MacBook。
  3. 回滚：两端分别执行 `sudo bash tools/elden-airplay-fix.sh uninstall`。
- **核对**：MacBook 再次把平板加为扩展显示器，平板应显示桌面而不是全黑。iPhone 控制中心「屏幕镜像」选择平板后，平板应出现画面。

### 7.13 开关「屏幕共享 / 远程管理」或辅助功能权限后黑屏（残留 `loginwindow` 实例风暴，Pitfall #162） {#loginwindow-tccd-zombie-storm}

- **症状**：平板亮屏背光正常，但画面突然全黑且无法显示桌面或锁屏界面；日志里同时出现大量 `com.apple.loginwindow.<UUID>` 实例每隔 10 秒互相顶掉，并伴随 `WindowServer` 崩溃重启（`PAC_EXCEPTION`）。
- **根因**：每次通过快速用户切换锁屏/解锁后，macOS 27.3 会在 `launchd` 里留下已退出但仍监听 `com.apple.tccd.events` 的临时 `com.apple.loginwindow.<UUID>` 实例。开关「屏幕共享 / 远程管理」或修改辅助功能 / 输入监控等隐私权限时，系统广播 `com.apple.tccd.events` 会把所有残留实例同时唤醒，引起 10 秒循环互踢并撞崩 `WindowServer`。
- **本仓库做法**：`elden-unlockd` 已内置自动回收机制，会在启动后及每次解锁返回桌面后，严格核验控制台处于桌面会话、至少有 1 个运行中的 `loginwindow.<UUID>` 且目标确为已退出的克隆实例后，自动调用 `launchctl bootout` 将其清理出 `launchd`。
- **临时急救与核对**：
  - 未更新旧版 `elden-unlockd` 时，若已黑屏，可经 USB 串口刷盘并软重启恢复；多次锁屏解锁后如需修改共享或辅助功能权限，先重启一次再改。
  - 更新后在终端核对：`launchctl list | grep com.apple.loginwindow` 应仅保留模板项 `com.apple.loginwindow` 与当前正在运行的 1 个带 PID 的 `com.apple.loginwindow.<UUID>`。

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

### 8.1 Windows / 跨平台通过 USB 串口（`ERHAIDBG3`）与 USB NCM / SSH 排障 {#windows-usb-serial-ssh}

在桌面未开启 Wi-Fi、手机热点存在 AP 隔离或锁屏无键盘时，可将平板**长边 USB-C 口**直连电脑，利用带外通道（`ERHAIDBG` 串口 + USB NCM 网卡）完成诊断与急救。Windows 实机排查需特别注意以下 6 个常见陷阱：

1. **按 USB VID/PID 锁定平板，勿扫热点/局域网 IP 盲猜**：
   - 同机若插着其他 Android 手机（或连着存在 AP 隔离的手机热点），切勿凭局域网 IP 或模糊设备名操作。Y700 四代进入 macOS 后枚举的 USB 调试设备固定为 **`VID_1209&PID_0001`**（包含两路 CDC-ACM 串口与一路 USB NCM 网卡）。
2. **Windows 双 `COMx` 串口必须拉高 DTR/RTS 并用探针区分 `DBG1` / `DBG3`**：
   - macOS 下会直接区分 `/dev/cu.usbmodemERHAIDBG1`（只读内核日志）与 `ERHAIDBG3`（免密 root shell）；但 Windows 下两路串口都只显示为普通 `COMx`（共用 `VID_1209&PID_0001`）。
   - 用 PowerShell / `.NET SerialPort` 等脚本打开串口时，**必须显式置位 `DtrEnable=true`、`RtsEnable=true`**（115200 8N1），否则串口无输出；随后逐口发送一条 `echo` 标记探针，有命令回显的即为 `ERHAIDBG3` root shell，持续吐内核日志的为 `ERHAIDBG1`（单行发送尽量保持 `< 220` 字符）。
3. **串口卡在 `pipe>` / `quote>` 续行提示符**：
   - `ERHAIDBG3` 是持久化交互 shell，前一条命令若引号或管道未闭合（或被行长截断），后续输入会一直卡在 `pipe>` / `quote>` 无响应；向串口发送 **`Ctrl+C`（`0x03`）** 再补一个回车即可清空恢复。
4. **桌面未开「远程登录」时经串口紧急拉起 `sshd`**：
   - 在 `ERHAIDBG3` root shell 中直接执行：`launchctl load -w /System/Library/LaunchDaemons/ssh.plist`。
5. **USB NCM 的 IPv4（`169.254.x.x`）每次重启变化 & 接口名勿写死**：
   - Windows 收件箱 `UsbNcm` 驱动与平板建立点对点链路后，APIPA `169.254.x.x` 地址**每次重启都会变化**，且平板外接扩展坞/USB 网卡时接口名未必固定为 `en1`。每次重启后请先通过 `ERHAIDBG3` 串口扫描 `ifconfig` 中的 `169.254.` 地址（或直接使用固定 MAC 派生的链路本地 IPv6 `fe80::50:49ff:fe41:4e02%<if>`）；换 IP 或重装后用 SSH 连接可加 `-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null`（Windows 为 `NUL`）跳过主机指纹变动拦截。
6. **Windows PowerShell → OpenSSH 多层引号被吃、偏好域混淆与 `bootout` 无效**：
   - **防引号被吃**：PowerShell 调 `ssh` 传给远端 zsh 时引号极易在多层解析中丢失，复杂命令建议本地 base64 编码后走 `echo <b64> | base64 -d | bash -l`；Windows 无 `sshpass` 时非交互脚本可用 `SSH_ASKPASS` + `SSH_ASKPASS_REQUIRE=force`（勿将明文密码写入仓库或日志）。
   - **偏好域勿写串（含 Pitfall #16）**：`virtualKeyboardOnOff` 位于**当前登录用户域** `com.apple.universalaccess`（在 `ERHAIDBG3` root shell 下直接运行 `defaults write` 会误写进 `/var/root` 而对桌面用户无效）；关闭 `Assistive Control` 须先 `pkill -9 -x "Assistive Control"`（`SIGKILL`）再写 `false`，防止进程在 `SIGTERM` 退出时把 `virtualKeyboardOnOff=1` 回写覆盖。
   - **锁屏急救勿用 `launchctl bootout gui/501`**：`autoLoginUserScreenLocked` 位于**系统全局域** `/Library/Preferences/com.apple.loginwindow`；卡在锁屏无键盘时，在 `ERHAIDBG3` 串口执行 `defaults delete /Library/Preferences/com.apple.loginwindow autoLoginUserScreenLocked && sync && shutdown -r now`。**不要**使用 `launchctl bootout gui/501` 试图“免重启重新自动登录”——该命令不会触发重新自动登录，反而会踢断当前会话。

---

## 9. macOS 原生屏幕共享卡在“正在连接”（Issue #27） {#screen-sharing}

自动登录后，另一台 Mac 通过「屏幕共享」或 VNC 连接平板，迟迟看不到认证窗口，服务端日志反复出现 `no agent on console`。在 macOS 27.3 上，`screensharingd` 收到 TCP 5900 端口的连接请求时按需启动，空闲约 15 秒后退出。**保持客户端停在“正在连接”，在平板终端检查**：

```bash
bash scripts/elden_screensharing_heal.sh --check
```

出现 `idle` 时重新发起连接再查。出现 `missing`（当前用户缺少 Agent）或 `stale`（Agent 早于本次服务启动，可能未重新 check-in）时，执行一次：

```bash
sudo bash scripts/elden_screensharing_heal.sh --heal
```

可先用 `--heal --dry-run` 预览。脚本只处理当前登录用户（UID ≥ 500）的 `ScreensharingAgent`。重启前，若 Agent 已禁用，脚本会先启用它；若尚未加载，则从系统 plist 加载。修复后，确认客户端能进入认证并显示桌面。

存在多个同名进程时，脚本比较最新的 root `screensharingd` 和当前用户最新的 Agent。停在登录窗口、`screensharingd` 未运行、Agent 与服务同秒或稍后启动时均跳过。

### 复现时保留现场

在修复前执行 `sudo bash scripts/collect_blackbox_logs.sh --skip-system-log`，反馈时只需附上 `screen-sharing.txt`。其中 `autoLoginUser` 只记录开关，进程按 PID、UID、运行时长和名称列出。手动排查时按下列三步对照，原始命令行可能带有个人信息，请勿直接公开。

```bash
# 1. 区分服务、当前用户的 Agent 和其他会话
pgrep -fl 'screensharing|Screensharing'

# 2. 检查当前用户的触发器、运行次数和禁用表
U=$(stat -f %u /dev/console)
if [ "$U" -ge 500 ]; then
  sudo launchctl print "gui/$U/com.apple.screensharing.agent" | grep -E 'state =|runs =|last exit|notifyd|WatchPaths|throttl'
  launchctl print-disabled "gui/$U" | grep -i screensharing || true
fi
```

**3. 仅供维护者在隔离测试机复核通知**。下面的 Darwin 通知面向全系统，可能唤起 LoginWindow 的 Agent。日常修复直接使用上面的 `--heal`。在当前用户 Agent 缺失、服务仍运行时，比较通知前后的 `runs`：

```bash
if [ "$U" -ge 500 ]; then
  notifyutil -p com.apple.screensharing.agent.launchd
  sleep 1
  sudo launchctl print "gui/$U/com.apple.screensharing.agent" | grep -E 'state =|runs =|last exit'
fi
```

若 `runs` 未增加，检查禁用表、`com.apple.notifyd.matching` 和启动限流状态；若次数增加但连接仍卡住，检查日志中是否出现 `SSDaemon_Checkin success`。

---

## 10. Wi-Fi 连不上特定路由器或连上后假死断流（Pitfall #140 / #154 / #155） {#wifi-compat}

- **症状**：部分 Wi-Fi 6 / HE160 路由器连不上、WPA2/WPA3 握手或重协商失败，或连接一段时间后图标仍显示已连接（仍在接收 beacon），但实际全部发包超时断流。
- **近期已合入的三类修复**：
  1. **TX 假死自动恢复与严格 AP/PMF 兼容（Pitfall #140）**：低 ACK 踢出后 beacon 存活可能掩盖站侧 TX 停滞；最新 `Sm8750Wifi` 已加入持续 WBM 发送进度检测、有冷却上限的自动恢复，并在主动重建链路前发送 Deauth（开启 PMF 时带 CCMP 保护），避免严格 AP 丢弃立即重连的 Auth 帧。
  2. **握手帧与密钥下发顺序（Pitfall #154）**：修复高负载或同轮次下 EAPOL M4 被成对密钥（PTK）抢跑导致握手/重密钥失败的问题。
  3. **HE160 / 5 GHz 信道表与 VHT/HT 能力协商（Pitfall #155）**：修正 HE160 误继承 `VHT80` 标志、按当前 RegDomain 上报完整 5 GHz 信道与 VHT/HT 能力，并在 AP 响应更窄频宽时安全回退至 HE80。
- **处理与反馈**：通过机内 OTA 或电脑向导升级至包含最新 `Sm8750Wifi` 补丁的内核；若特定路由器仍复现，请第一时间执行 `sudo bash scripts/collect_blackbox_logs.sh` 并附上脱敏日志与路由器型号/频段/加密模式（WPA2/WPA3、PMF、是否开启 160 MHz）。

---

## 11. 外接显示器（DP / HDMI）分辨率、高刷与音频排障（Pitfall #112 / #125 / #126） {#external-display}

- **切换外接显示器分辨率后画面冻结或黑屏（Pitfall #112）**：
  - 切换到链路带宽不足或显示器不支持的分辨率时，旧版内核未回滚原时序且外屏 DMA 管线会无限重试。新版内核已加入模式切换失败自动回滚与重试上限保护；遇到旧版冻结时拔插一次 DP/扩展坞线缆并升级内核即可。
- **HDMI 扩展坞接 1080p 120 Hz 显示器只能选 60 Hz（Pitfall #125，Issue #46）**：
  - 部分 HDMI 扩展坞未在 EDID 中透传 CTA VIC 63（1080p120）时序。升级包含 Pitfall #125 修复的内核与 `EldenStatus` 后，可在确认链路兼容的前提下开启 `elden-dp-1080p120` 选项启用额外 1080p120 模式（拔线或带宽不足时自动撤回）。
- **外接 DP / HDMI 显示器音频无法调节音量或静音（Pitfall #126，Issue #48）**：
  - 旧版内核未给 DisplayPort 音频设备发布 CoreAudio 音量与静音控件；升级至 `v1.0.3-elden` 及更新版本内核后即可在系统音量滑块正常调节。

---

## 12. 机内 OTA 授权与回滚、触控锁屏（`EldenUnlock`）与更新后权限失效（Pitfall #116 / #120 / #123 / #168） {#ota-unlock-tcc}

- **预装的 EldenCenter 显示已是最新，解锁设置却提示无法确认服务状态（Pitfall #172）**
  - 打开「组件与自启」点「一键对齐」。首次初始化会补齐配套组件。之后修复会保留已关闭的自启项和已卸载的可选组件。
  - 若提示服务未启动，先检查「系统设置 → 通用 → 登录项与扩展」里的后台权限，再回到组件页启用对应服务。应用登录自启和系统后台服务可以分别控制。
- **系统更新停在第 2 步，日志出现 `export-scan` 和 `sudo: a terminal is required to read the password`（Pitfall #168）**
  - 旧版更新工具需要从启动分区读取本机装机记录，图形窗口无法接收终端密码。装好修复版机内 OTA 更新工具后，点「重新尝试」，按系统提示授权读取。已有匹配记录时会直接进入下载。
  - 旧版可在平板的「终端」运行 `/usr/local/bin/elden-self-update --stage-only`，按提示输入管理员密码。看到第 2 步显示记录已就绪后，可按 Control+C 停止，再回到系统更新窗口重试。
- **机内 OTA 重启后卡进度条，随后自动回滚回旧版本（Pitfall #116 / #120）**：
  - **原因**：机内无盘组装依赖 ESP 里的 `EFI/DARWIN/scan/disk.json` 计算持久化存储种子（`SHNGSEED2`）；若 `disk.json` 记录的逻辑容量与本机 `NativeRamBlock` 不一致（或早期 Linux 扫描漏计尾部 1 MiB 备 GPT 预留），新内核会拒绝挂载真实 Data 卷并触发 `BOOT.PREV.BIN` 自动回滚（数据无损）。
  - **解决**：先用独立 `EldenToolbox`「一键对齐」把 `elden-ota` 与 `elden-self-update` 升级到最新版（已内置 `NativeRamBlock` 实时容量校验与自动校准）；若本机缺少历史装机扫描记录，请取回该平板本次装机产出的 `volumes` 扫描记录，或改用电脑向导执行「更新 macOS」。
- **装完 `EldenUnlock` 设了 PIN/图案但锁屏还是原生界面，或锁屏冒出黑色无障碍键盘（Pitfall #123）**：
  - 旧版 `EldenUnlock.app` 设完密码后不会自动切换 `system.login.console`（`AuthDB`），且未按 CFPreferences 正确抑制 LoginWindow 无障碍键盘。升级到最新版 `EldenUnlock` 后，首次设 PIN/图案会自动启用自绘锁屏并在应用内提供带密码校验的开关（也可随时运行 `/Library/Application Support/org.elden.EldenUnlock/restore_authdb.sh` 回退原生锁屏）。
  - **安全红线**：**切勿在「未启用 `EldenUnlock` 且开启了锁屏密码」时关闭系统无障碍键盘**，否则锁屏时无法弹出任何软键盘输入密码。
- **更新工具箱组件后，辅助功能 / 输入监控等权限突然失效**：
  - 组件重新编译签名后若身份标识（`csreq`）变化，macOS 会认为其与原 TCC 授权记录不匹配。新版 `EldenCenter` / `EldenToolbox` 与 `tools/install_elden_toolkit.sh` 已支持本机证书封签以保留既有 TCC 签名标识并主动拉起系统原生权限弹窗；如遇旧版分体工具升级遗留权限异常，打开工具箱自检权限，或在「系统设置 → 隐私与安全性 → **系统与 App 保护覆盖**（macOS 27.3 中原「辅助功能」改称此名）/ 输入监控」中**先点 `-` 移除旧条目（仅勾选旧项仍会失效）再点 `+` 重新添加勾选**即可。

### 12.1 正式版旧键盘文件被拒绝，或系统和配套工具版本不一致（Pitfall #159） {#ota-release-pairing}

- 正式版 `v1.0.6-elden` 的用户态包包含旧输入法 `ErhaiTouchKeyboard.app`。若校验只报这个旧组件，使用包含本修复的向导或机内更新工具重新检查。安装时会核对原始摘要，在解包时丢弃已停用的工具。新包发布检查仍拒绝这些文件。不要改写已发布的归档或校验文件。
- 机内更新提示先对齐 OTA 工具时，在工具箱或 EldenCenter 中选择目标渠道，完成组件对齐后重新检查。切换版本后应重新暂存系统。离线安装时使用同一版本的预编译包、配套工具和校验清单。若组件清单摘要不符，重新获取匹配版本的工具包。

### 12.2 息屏/锁屏后按电源键永久黑屏，但调试口/SSH 在线且报 `Cannot sustain full wake due to emergency sleep`（Pitfall #164） {#thermal-emergency-sleep-black-screen}

- **症状**：平板未关机也未死机（USB 调试口/SSH 正常响应、背光无报错但码值为 `0`），按电源键或侧键后屏幕始终黑屏不亮；`pmset -g log` 在息屏前曾出现 `ThermalEvent: Thermal State is 5`，统一日志中 `powerd` 反复输出 `wake_ts:0x0 ...` → `Cannot sustain full wake due to emergency sleep` / `In a darkwake state and cannot sustain full wake`。
- **根因**：macOS 27.3 `powerd` 在收到 `kIOMessageCanSystemSleep` 时，会将**任何非 `0` 且非 `0xff` 的 `Thermal_Level_Warning`（含 `5` 和 `10`）**判定为紧急过热睡眠并置位内存标志 `gEmergencySleep = 1`。若系统因后台防休眠断言（如 `caffeinate` 或保持断言）停留在 `DarkWake` 而未完成硬件深睡/唤醒（`Sleep Count = 0`、`kern.wake_abs_time = 0`），该标志永不清零，此后所有唤醒请求都会被 `powerd` 拦截亮屏。
- **免重启临时恢复**：通过 USB 调试口或 SSH 执行 `sudo launchctl kickstart -k system/com.apple.powerd && caffeinate -u -t 2`（清空内存中的旧状态并重新唤醒显示），并确认是否存在遗留的长时间 `caffeinate` 进程。
- **根本修复**：升级包含 Pitfall #164 修复的内核/预编译包（`Sm8750Thermal` 固定上报 `Thermal_Level_Warning = 0`，系统热压力继续由 `thermal-state` → `erhai-thermald` → `com.apple.system.thermalpressurelevel` 与 `CPU_Power_Limits` 正常发布，不影响硬件被动温控降频）。

---

## 13. 近期社区上报、尚在排查中的已知现象与临时规避 {#known-investigating}

> 以下条目来自近期 GitHub 开放 Issue，**根因或修复尚未最终合入验证**，仅作现象对照与临时规避参考；复现时欢迎先运行 `sudo bash scripts/collect_blackbox_logs.sh` 附上脱敏日志协助定位。

- **`EldenKeyboard` 后台驻留导致息屏无法进入自动休眠（Issue #83，主线 PR #84 已修复）**：
  - 在 `v1.0.6-elden` 正式包上有实机反馈：`EldenKeyboard.app` 驻留后台时可能持续占用 `coreaudiod` 扬声器上下文（并连带触发 `elden-refreshd` 音频防休眠保护），导致息屏长时间不进入 `Idle Sleep` 并掉电。
  - **处理与临时规避**：主线已通过 PR #84（`497b651`，空闲与睡眠时自动释放按键音音频会话）修复；尚在使用 `v1.0.6-elden` 旧版 `EldenKeyboard` 的用户，在升级到含该修复的版本前，长时间息屏待机前先退出 `EldenKeyboard.app` 即可规避。
- **`s2idle state=3` 深睡期间纯 PD/PPS 充电异常（Issue #76，排查中）**：
  - 实机反馈两类现象：① 先进入 `s2idle` 深睡再插充电器，可能锁死约 `14 V` 且 `IsCharging=0`，唤醒后仍净放电，**临时规避为重新拔插一次充电线**；② 亮屏正常 PPS 快充后再进入长时间深睡，可能几分钟后中途断充，唤醒后无需拔插约 8 秒自动恢复。
- **连接 4K60 外接 DP 显示器时用 `EldenUnlock` 解锁瞬间仅剩背光假死（Issue #90，待对照验证）**：
  - 社区报告在 `v1.0.3-elden` 下连接 4K60 DP 外屏后通过 `EldenUnlock` 解锁进入桌面瞬间可能内外屏假死；如遇到同类问题，建议先升级最新工具箱与内核并采集复现后的黑匣子日志反馈。
- **`EldenKeyboard 3.4` 离线语音「按住说」按下无反应（Issue #88，排查中）**：
  - 社区报告在 `v1.0.4-elden` 上模型已就位但按住「按住说」未触发录音；排查时请先确认麦克风权限与独立语音模型状态，并附带 `EldenKeyboard` 版本与系统日志反馈。
