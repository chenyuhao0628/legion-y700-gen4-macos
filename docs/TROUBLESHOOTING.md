# 常见报错与排错指南（TB322FC / `elden`）

面向首次上手、不同 ZUXOS 版本（如 Android 15 `1.5.10.096` vs Android 16 `1.5.10.259`/`.358`）或不同容量（12+256 vs 16+512）用户的速查表。按脚本输出的关键字定位原因与安全处理动作。

---

## 1. AVB 签名与 `rollback_index` 报错 {#avb-rollback-index}

### 常见报错
- `FAIL [rollback_index_mismatch]: REFUSING rollback_index=1738713600 (expected 0 ...)`
- `GREEN LOCK REDLINE VIOLATION: rollback_index=1738713600 (MUST be 0)`
- `FAIL [pubkey_mismatch]: Public key SHA-1 ... != expected AOSP testkey 2597c218...`

### 原因说明
- 本仓库默认验证基线是 **ZUXOS `1.5.10.096`**（Android 15，安全补丁 `2025-12-01`），其原厂 `boot_a` 与 `vbmeta_a` 均为 AOSP `testkey`（SHA-1 `2597c218aae470a130f61162feaae70afd97f011`）且 `rollback_index = 0`。
- Android 16 高版本（如 `1.5.10.259`、`1.5.10.358`）的原厂 `boot_a` 通常将 `rollback_index` 设为了 **`1738713600`**（但 AVB 主链公钥往往依然是标准 AOSP `testkey` `2597c218...`）。

### 怎么排查与处理
1. 先跑只读全量体检，确认本机 `boot_a` 的真实公钥与 `props`（不会因 `rb != 0` 提前中止）：
   ```bash
   python3 scripts/elden-sign-boot.py inspect <你的原厂boot_a.img>
   ```
2. 根据结果二选一（全程免解 BL）：
   - **路线 A（推荐，零改源码）**：用**官方完整 9008 线刷包（含对应 GPT，不用魔改包）**将平板降级到 **ZUXOS `1.5.10.096`**。TB322FC（Gen4）无 rollback-index 降级拦截，降级后 `boot_a` 回到 `rb = 0`，且全部固件 100% 命中仓库现有 pin（注意全量 9008 会清空 `userdata`，务必先备份）。
   - **路线 B（免降级留在当前 Android 16 版本）**：仅在 `inspect` 输出确认 `pubkey_matches_aosp_testkey: true`（`2597c218...`）时可用。校验与签名时显式继承本机原厂 `rollback_index`（**绝不要签出高于本机原厂的值**）：
     ```bash
     python3 scripts/elden-sign-boot.py verify <原厂boot_a.img> --expected-rollback-index 1738713600
     python3 scripts/elden-sign-boot.py sign --input <raw.img> --output <out.img> \
       --key <testkey.pem> --reference <原厂boot_a.img> --match-reference-rollback
     ```
     同时如 `verify_release.py` 校验 `boot_a`，需同步调整本地 `config/elden_config.toml` 中 `[avb_redlines].required_rollback_index`；若 `zap`/`vpu35` 哈希不同，另见第 2 节。

---

## 2. 固件指纹（`check_firmware_pins.py`）报错 {#firmware-pins}

### 常见报错
- `[MISSING] elden_wifi_fw/amss20.bin` 等 6 个 Wi-Fi 文件缺失
- `[FAIL] elden_gpu_fw/gen80000_zap.mbn` 或 `[FAIL] elden_video_fw/vpu35_4v.mbn`
- `[BANNED] ... matches BANNED OnePlus Pad 2 Pro (erhai) ...`
- `verify_release.py`: `Lenovo gen80000_zap.mbn / vpu35_4v.mbn SHA-256 NOT found in BOOT.BIN`

### 原因与处理
1. **Wi-Fi 6 个文件 `[MISSING]`**：`amss20.bin`、`phy_ucode20.elf`、`aux_ucode20.elf`、`bdwlan.elf`、`regdb.bin`、`qdss_trace_config_v2.cfg` 位于平板的 **`modem_a` 分区**（通常在 `/image/peach/`），不在 `vendor_a`。GPU / 触控 / VPU / 功放 ACF 才在 `vendor_a/firmware/`。
2. **`gen80000_zap.mbn` / `vpu35_4v.mbn` 哈希 `[FAIL]`**：
   - 仓库默认 pin 来自 **ZUXOS `1.5.10.096`**。不同 ZUXOS 版本的 `.mbn` 即使内容段一致，尾部高通 PIL 签名段不同也会导致 SHA-256 变化，且运行时必须与平板当前 XBL/TZ 固件版本匹配。
   - **走路线 A（降级到 `1.5.10.096`）**：从 `1.5.10.096` 的 `vendor_a` 提取即可直接全部 PASS。
   - **走路线 B（留在当前 ZUXOS）**：必须把本机实测哈希同步更新到 `config/elden_config.toml`、`drivers/soc/gpu/erhai/StockFirmware.h`（ZAP）和 `manifest.toml`（VPU35）后，带 `ERHAI_BOARD=elden` 重新编译并打包 `BOOT.BIN`。
3. **`[BANNED]` 命中一加固件**：严禁混用一加 Pad 2 Pro（`erhai`）的 `zap`/`amss20`/`vpu35`/`aw882xx_acf.bin`，请从联想 TB322FC 本机分区重新提取。

---

## 3. 分区 LBA 与 QDL XML（256GB / 自定义分区）报错 {#qdl-xml-lba}

### 常见报错
- `REDLINE VIOLATION: XML <program ...> writes LUN0 [...], overlapping protected sda1..sda15 [6..5972391]!`
- `XML <program ...> mismatch: got LUN0 ..., expected LUN0 ...`
- `missing required attribute file_sector_offset (qdl v2.9.1 rejects it)`

### 原因与处理
1. **绝对红线**：LUN0 的 `sda1..sda15`（`LBA 6..5,972,391`，4096B 扇区）在 12+256 与 16+512 机型上完全一致，**严禁写入**。
2. **256GB 机型适配**：仓库默认模板面向 512GB（`macos_esp` 在 `86835200` 附近，256GB 会越界）。请先 9008 只读备份本机 LUN0 GPT，按实测 `lastUsable`（12+256 实测为 `61,390,842`）同时更新 **`config/elden_config.toml`（`[partitions.allowed_targets.*]`）** 和 **`templates/qdl/*.xml`**。
   - 纯 macOS（不留安卓，1 GiB `userdata` 占位 + 兼容 `elden-ota` 的 `LBA ≥ 6,000,000` 围栏）12+256 参考布局：
     - `sda16` (`userdata` 占位, 1 GiB): `5972392..6234535` (`262144` 扇区)
     - `sda17` (`macos_esp`, 1 GiB, EFI GUID): `6234536..6496679` (`262144` 扇区)
     - `sda18` (`macos_nvram`, 8 MiB): `6496680..6498727` (`2048` 扇区)
     - `sda19` (`macos`, ~209.40 GiB): `6498728..61390842` (`54892115` 扇区)
3. **`file_sector_offset` 缺失**：`qdl v2.9.1+` 要求每条 `<program>` 均带有 `file_sector_offset="0"`。

---

## 4. 禁装模块与硬件保护报错 {#banned-modules}

- `ErhaiPump`（一加 SC8547A 电荷泵）、`ErhaiPenCharger`（一加磁吸笔充）、`ErhaiKeyboard`（一加触点键盘）及一加 6 功放 `AW88261` 会操作 TB322FC 上不存在或异构的 PMIC/I2C 器件，属于**永久硬禁红线**，任何 profile 都不得链接。
- 音频仅允许编译并链接适配 TB322FC 双 `AW88461`（`@0x34/@0x37`）+ 联想 `aw882xx_acf.bin` 的驱动。

---

## 5. `boot-args` 拼写与显示/触控旋转校验 {#boot-args}

- `UNKNOWN BOOT-ARG`：门禁会自动拦截拼写错误的内核参数（例如把 `sm8750-sleep-max=20` 误写成 `sm8750-sleep-max-s=20`），请对照 `config/elden_config.toml` 中的稳定 profile 核对。
- `native-gop-display-rotate` 与 `erhai-touch-fixed-rotate` 必须成对一致（同为 `0` 或同为 `90`），否则会出现画面与触控坐标错位。

---

## 6. 进 9008 与无损还原原厂安卓 {#recovery}

- **进 9008**：长按「电源 + 音量减」约 10 秒彻底关机，随后**只按住音量加键**插入**长边 USB-C 口**（建议直连电脑原生 C 口，刷前电量 ≥ 50%）。
- **无损回原厂**：
  ```bash
  scripts/restore_android_boot.sh --boot-img <原厂boot_a.img> [--restore-gpt <原厂gpt_main0.bin>]
  ```
