# 常见报错与排错指南（TB322FC / `elden`）

面向首次上手（完整从零安装请先读 **[首次从零安装完整指南 `docs/FIRST_INSTALL.md`](FIRST_INSTALL.md)**）、不同 ZUXOS 版本（`1.5.10.096` / `1.1.11.073` / `1.5.10.259` / `1.5.10.358`）或不同容量（12+256 vs 16+512）用户的速查手册。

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
2. **ZUXOS `1.1.11.073`（Android 15，lolinet 公开官方 9008 全量包 `TB322FC_S200001_2506121310_250612_PRC.7z`）**：`boot_a` 与 `vbmeta_a` 同样采用标准 **AOSP `testkey`（`2597c218...`）**，`vbmeta rb = 0`，`boot_a rb = 1738713600`，且其 `abl.elf` 支持正常解锁 BL。
3. **零售高版本 Android 16 ZUXOS `1.5.10.259` / `1.5.10.358`**：实测 `vbmeta_a`、`vbmeta_system_a`、`boot_a`、`recovery_a` 均已切换为**联想私有 OEM 密钥（`8fcb864f...`）**，且 4 个 AVB 链槽位实测回滚值为 `vbmeta@0 = 0`、`recovery@1 = 1`、`vbmeta_system@2 = 1777939200`（2026-05-05）、`boot@3 = 1738713600`（2025-02-05）。因此在未解锁 BL 的 `.259`/`.358` 上，无法直接用公开 AOSP `testkey` 签过 OEM `vbmeta` 链。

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
1. **Wi-Fi 6 个文件 `[MISSING]`**：`amss20.bin`、`phy_ucode20.elf`、`aux_ucode20.elf`、`bdwlan.elf`、`regdb.bin`、`qdss_trace_config_v2.cfg` 位于平板 **`modem_a` 分区**（`/image/peach/`），不在 `vendor_a`。GPU / 触控 / VPU / 功放 ACF 在 `vendor_a:/firmware/`。
2. **不同 ZUXOS 版本 `.mbn` 哈希 `[FAIL]`**：不同底包（如 `.073` vs `.096`）的高通 PIL 签名段不同，且运行时 `.mbn` 必须与平板当前槽位的 XBL/TZ 匹配。若留在 `.073`/`.259`，请按 [`docs/FIRST_INSTALL.md`](FIRST_INSTALL.md) 第 2 节将本机实测哈希同步更新到 `config/elden_config.toml`、`StockFirmware.h`、`pins/vendor-firmware.lock.toml`、`boards/erhai/board.toml` 与 `pins/audio.lock.toml` 后重新编译。
3. **`[BANNED]` 命中一加固件**：严禁混用一加 Pad 2 Pro（`erhai`）固件，请从本机 TB322FC 分区重新提取。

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
   - 输出的主 GPT 严格只有 24,576 B（`LBA 0..5`），配套 XML 自动带齐 `file_sector_offset="0"`。

---

## 4. 休眠硬重启、电源键不息屏与蓝牙外设排查（Issue #3） {#sleep-powerkey-bt}

1. **执行 `sudo pmset -a disablesleep 1`（或接扩展坞）后按电源键无法息屏**：
   - Apple Silicon 上 `IODisplayWrangler` 的 `IORequestIdle` 在禁用系统睡眠时是空操作（Pitfall #19），必须运行配套守护进程 **`elden-powerkey-sleep`** 监听 `Sm8750Policy` 事件触发息屏与瞬时锁屏：
     ```bash
     sudo bash tools/EldenPowerKeySleep/install_powerkey_sleep.sh
     ```
2. **锁屏/空闲进入系统睡眠约 5 秒后闪烁硬重启（无 panic 记录）**：
   - **检查 1（全新 `./tools/build` 板级透传，Pitfall #63）**：旧版上游 `tools/build` 在 `docker run` 时未透传 `ERHAI_BOARD=elden`，会误把 `Sm8750Dpu` 编译为一加 `Tianma NT36532`（GPIO 111/14），亮屏靠 UEFI GOP 能进桌面，但一进 `s2idle`（`sm8750-dpu-cold=3`）就会重置面板硬重启。更新最新补丁并跑 `python3 scripts/verify_release.py --boot-bin BOOT.BIN --profile gpu_touch_wifi_usb_s4b6b_dpuflip`（会自动拦截 `Tianma NT36532` / `ktz8866` 泄露）；机内也可临时执行 `sudo sysctl -w machdep.sm8750_dpu_cold=0` 做 10 秒 A/B 验证。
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

## 6. 进 9008 与无损还原原厂安卓 {#recovery}

```bash
# ZUXOS 1.5.10.096 原厂备份（rb=0, AOSP testkey）：
scripts/restore_android_boot.sh --boot-img <原厂boot_a.img> [--restore-gpt <原厂gpt_main0.bin>]

# ZUXOS 1.1.11.073 原厂备份（rb=1738713600, AOSP testkey）：
scripts/restore_android_boot.sh --boot-img <073原厂boot_a.img> --expected-rollback-index 1738713600 [--restore-gpt <原厂gpt_main0.bin>]

# ZUXOS 1.5.10.259 / .358 原厂 OEM 签名备份（需平板当前 vbmeta_a/super 匹配或已解锁 BL）：
scripts/restore_android_boot.sh --boot-img <259原厂boot_a.img> --allow-stock-oem --expected-rollback-index 1738713600 [--restore-gpt <原厂gpt_main0.bin>]
```
