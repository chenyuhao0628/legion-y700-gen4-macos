# 首次从零安装完整指南（`TB322FC` / `elden` · 16+512 & 12+256）

[返回中文首页](../README.md) · [English Home](../README.en.md) · [排错指南](TROUBLESHOOTING.md) · [安全红线](../SECURITY.md) · [开发者指南](DEVELOPERS.zh.md)

> **合规边界说明**：为严格遵守开源协议与版权合规，本仓库**不分发**任何苹果 macOS 系统镜像（`BOOT.BIN`、`disk.img`、`disk.sparse`）、签名后的 `boot_a.img`、联想/高通专有固件（`.mbn`/`.elf`/`.bin`）或 Firehose 引导文件。本手册提供 **100% 可在本地复现** 的从零构建、LUN0 GPT 安全切分、Stage 2A/2B 打包刷写与无损还原闭环。

---

## 0. 先分清：你是「首次装机」还是「已装机更新」？

- **首次从原厂安卓装机**（平板 LUN0 还是原厂 `sda1..sda16` 16 个分区）：**严禁直接运行 `scripts/flash_esp.sh`！** 原厂 `sda16`（`userdata`）占据了 `LBA 5,972,392` 之后的全部空间，未先切分出 `sda17..sda19`（`macos_esp` / `macos_nvram` / `macos`）就直接刷 ESP 会写进安卓 `userdata`。请完整按本文 **第 1～7 步** 执行。
- **已完成首次装机、日常更新内核**：直接在 macOS 机内用 `tools/EldenOta/elden-ota`（或宿主机 `scripts/ota_push.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip --reboot` / 9008 `scripts/flash_esp.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip`）即可，耗时约 6 秒，绝不触碰 `sda19` 数据盘。

---

## 1. 9008 只读备份与本机版本矩阵判定（必做第一步）

进 9008 方法：长按「电源 + 音量减」约 10 秒彻底关机，随后**只按住音量加键**将**长边 USB-C 口**连入电脑 3～5 秒（电量保持 ≥ 50%）。

### 1.1 只读备份原厂救命三件套（绝不写盘）

使用 `qdl`（或 Windows QFIL / Partition Manager）先把以下原厂分区读回电脑并妥善留存两份：
1. **LUN0 主/备分区表**：`0/0+6` -> `gpt_main0.bin`（24,576 B），以及末尾 5 个扇区 -> `gpt_backup0.bin`（20,480 B）
2. **LUN4 启动与校验链**：`boot_a`（`4/113318+24576`，96 MiB = `100,663,296 B`）、`vbmeta_a`、`dtbo_a`
3. **本机专有固件提取源**：`vendor_a`、`modem_a`、`bluetooth_a`

### 1.2 跑只读体检，确认本机 ZUXOS AVB 路线

```bash
python3 scripts/elden-sign-boot.py inspect <你的原厂boot_a.img>
python3 scripts/elden_gpt_carve.py --gpt-main <你的原厂gpt_main0.bin> --inspect-only
```

根据 `inspect` 输出的 `pubkey_sha1` 与 `rollback_index` 对号入座：

| 当前平板 ZUXOS 版本 | `pubkey_sha1` | `boot_a` `rollback_index` | 推荐首次安装路线 |
| --- | --- | --- | --- |
| **Android 15 `1.5.10.096`**（仓库默认基线） | `2597c218...`（AOSP `testkey`） | `0` | **直通免解 BL 绿锁**：固件 100% 命中仓库默认 pin，直接进入第 2 步。 |
| **Android 15 `1.1.11.073`**（lolinet 官方 9008 包 `TB322FC_S200001_2506121310_250612_PRC.7z`） | `2597c218...`（AOSP `testkey`） | `1738713600`（`vbmeta rb=0`） | **双路线任选**：① **免解 BL 绿锁**：签名时加 `--match-reference-rollback` 继承 `1738713600`，并同步本机差异固件 pin；② **在 `.073` 解锁 BL**（见下方 1.3），彻底解除 AVB 密钥与回滚限制。 |
| **Android 16 `1.5.10.259` / `1.5.10.358`** | `8fcb864f...`（联想私有 OEM 密钥） | `boot=1738713600`（另 `vbmeta_system@loc2=1777939200`、`recovery@loc1=1`） | **推荐优先评估「免降级整机 · LUN4 三分区 testkey 重签」路线（见下方 1.3）**：`ZUXOS 1.5.10.138` 及更早版本为 AOSP `testkey`（`.259`/`.358` 已切联想 OEM 密钥）；`LTBox`（PR #96 / Issues #86–#87）已在 TB322FC `.259` 实机证实：**无需全量降级 `.259` 底层（`xbl`/`tz`/`super`/`userdata` 均不动）**，仅换旧版 testkey `abl_a` + 用 AOSP `testkey` 重签 `vbmeta_a`/`boot_a`（保留原厂回滚值与 `vbmeta_system`/`recovery` 原厂链公钥）即可在锁 BL 绿锁下运行。动手前请先跑 `scripts/elden_avb_downgrade_diag.py compare` 核对本地包，再用 `scripts/elden_resign_testkey_chain.py` 生成并通过 Stage A 原厂安卓绿锁冒烟测试。 |

### 1.3 关于 `.259` / `.358` 用户的两条路线对比

- **路线 1（推荐优先：免降级整机 · LUN4 三分区 testkey 链重签，参考 `LTBox` PR #96）**：
  - **原理与红线优势**：不降级 `.259`/`.358` 的 `xbl`/`tz`/`hyp`/`modem`/`vendor`/`super`/`userdata`，也**不触碰 LUN0 `sda1..sda15`**（含位于 `sda12` 的 `vbmeta_system_a`）；仅在 **LUN4** 写入 3 个分区：`boot_a` -> `vbmeta_a` -> **`abl_a`（最后写入，取自 `.073`/`.096`/`.138` 的 AOSP testkey `abl.elf`）**。重签后的 `vbmeta_a` 仅将 `boot@loc3` 链公钥改为 AOSP `testkey`，原样保留 `vbmeta_system@loc2`（`8fcb864f...`、`rb=1777939200`）、`recovery@loc1`（`8fcb864f...`、`rb=1`）及全部 hash/hashtree 描述符，**零回滚索引倒退**。
  - **两步安全验证（先原厂安卓冒烟、再切 macOS UEFI）**：
    ```bash
    # Step 1 (Stage A 冒烟，不动 GPT/userdata)：重签 .259 原厂 boot_a + vbmeta_a + 核验 .073 testkey abl.elf
    python3 scripts/elden_resign_testkey_chain.py \
      --stock-vbmeta <259原厂vbmeta_a.img> \
      --stock-boot <259原厂boot_a.img> \
      --abl <073或096或138的abl.elf> \
      --avb-key <AOSP_testkey_rsa4096.pem> \
      --rawprogram4 <259官方rawprogram4.xml> \
      --out-dir /tmp/elden-259-stageA
    # 先干跑 qdl -n 核对仅写 LUN4 三分区，实刷后验证 .259 原厂安卓锁 BL 绿锁正常开机！
    # （若异常，用同目录自动生成的 restore_stock_lun4.xml 3 秒写回原厂 3 分区即可恢复）

    # Step 2 (Stage B 切 macOS UEFI)：加 --raw-esp-boot 生成 macOS boot_a，再同步第 2 步 .259 本地固件 pin
    python3 scripts/elden_resign_testkey_chain.py \
      --stock-vbmeta <259原厂vbmeta_a.img> \
      --stock-boot <259原厂boot_a.img> \
      --abl <073或096或138的abl.elf> \
      --avb-key <AOSP_testkey_rsa4096.pem> \
      --raw-esp-boot "$REL/boot-elden-esp-raw.img" \
      --rawprogram4 <259官方rawprogram4.xml> \
      --out-dir /tmp/elden-259-stageB
    ```
  - 亦可用开源 GUI 工具 [`miner7222/LTBox`](https://github.com/miner7222/LTBox)（PR #96：固件刷写向导中提供 testkey `abl.elf`）将 `.259` 切换为 testkey 信任链后，再按本文第 2～7 步装机。
- **路线 2（备选：全量降级 `.073` 后锁 BL 绿锁或解锁 BL）**：
  - ⚠️ 已有锁 BL `.259` 实机反馈直接刷 `.073` 后 A 槽不可启动（Issue #4，排查中）。若仍计划降级 `.073`，请务必先运行 `scripts/elden_avb_downgrade_diag.py compare --old <073目录> --new <259目录> --markdown` 确认高通 MBN 底层无 ARB 升级，并确保全量覆盖全部 LUN（含 `abl_a`/`xbl_a`/`super`）及清空 `userdata`+`metadata`。
  - 若在 `.073` 解锁 BL：进安卓「开发者选项」打开 **OEM 解锁** -> `fastboot oem unlock` -> 设备重置后**在首次开机前立即再进 `fastboot`** 执行 `fastboot flashing unlock_critical`。解锁后 AVB 公钥与 `rollback_index` 均不再拦截。

---

## 2. 提取本机专有固件并核对 SHA-256 指纹

从**平板当前实际运行的槽位**（`vendor_a` 与 `modem_a`）提取 10 个本机固件文件（挂载镜像或 `debugfs` / `7z` 解包均可）：

| 类别 | 来源分区与路径 | 放入源码树相对路径（`onepluspad-2pro-macos`） |
| --- | --- | --- |
| **Adreno 830 GPU ZAP** | `vendor_a:/firmware/gen80000_zap.mbn` | `firmware/vendor/erhai/Adreno830/gen80000_zap.mbn` |
| **Iris VPU 3.5 视频硬解** | `vendor_a:/firmware/vpu35_4v.mbn` | `firmware/vendor/erhai/Sm8750Video-elden/vpu35_4v.mbn` |
| **Novatek 3K 触控固件** | `vendor_a:/firmware/novatek_ts_csot_3k_fw.bin` | `firmware/vendor/erhai/novatek/novatek_ts_csot_3k_fw.bin` |
| **双 AW88461 功放配置** | `vendor_a:/firmware/aw882xx_acf.bin` | `firmware/vendor/elden/audio/aw882xx_acf.bin` |
| **WCN7851 Wi-Fi 6（6 文件）** | `modem_a:/image/peach/{amss20.bin,phy_ucode20.elf,aux_ucode20.elf,bdwlan.elf,regdb.bin,qdss_trace_config_v2.cfg}`（注：若 `bdwlan.elf`/`regdb.bin` 在 `vendor_a` 同名目录，以 `check_firmware_pins.py` 校验为准） | `firmware/vendor/erhai/WCN7860/` 同名覆盖 |

提取后先跑只读校验：
```bash
python3 scripts/check_firmware_pins.py --fw-root <你整理的本地固件目录> --require-video --require-audio
```

- 若为 **`1.5.10.096`**：全部 10 项直接 `PASS`。
- 若为 **`1.1.11.073` / `1.5.10.259`** 且个别文件（如 `gen80000_zap.mbn`、`vpu35_4v.mbn` 或 `amss20.bin`）因高通 PIL 签名批次不同提示 SHA-256 不一致（只要不是 `[BANNED]` 一加固件）：将该文件的实测 `size` 与 `sha256` 同步更新到以下单一真源位置后再编译：
  1. 本仓库 `config/elden_config.toml` 的 `[firmware]` 段；
  2. 打完补丁后的上游源码树：
     - GPU ZAP：`drivers/soc/gpu/erhai/StockFirmware.h` 与 `pins/vendor-firmware.lock.toml`
     - VPU35：`pins/vendor-firmware.lock.toml`（`Sm8750Video-elden/vpu35_4v.mbn`）
     - 触控 / Wi-Fi：`pins/vendor-firmware.lock.toml` 与 `boards/erhai/board.toml`（`[[wifi.firmware]]`，含 `sbl_sha256`）
     - 音频 ACF：`pins/audio.lock.toml`（`board = "elden"` 段）

---

## 3. 安全切分 LUN0 分区表（16+512 / 12+256 通用）

使用纯 Python 工具 `scripts/elden_gpt_carve.py` 基于你备份的 `gpt_main0.bin` 生成分区表与配套 `qdl` XML。该工具会**强制校验 `sda1..sda15`（`LBA 6..5,972,391`）与 `boards/elden/board.toml` 100% 原字节一致**，且输出的主 GPT 严格只有 **24,576 B（`LBA 0..5`）**，物理上绝不会触碰 `LBA 6` 起步的 `proinfo`：

```bash
# 默认 --userdata-gib 1（留 1 GiB userdata 占位，其余全部给 macOS APFS）：
#   - 512GB 机型：sda17 macos_esp=6234536+262144(1GiB), sda18 macos_nvram=6496680+2048(8MiB), sda19 macos=6498728+117372499 (447.74 GiB / --disk-size-mib 458486)
#   - 256GB 机型：sda17 macos_esp=6234536+262144(1GiB), sda18 macos_nvram=6496680+2048(8MiB), sda19 macos=6498728+54892115  (209.40 GiB / --disk-size-mib 214422)
# 如需保留更大安卓空间做双系统备份，把 --userdata-gib 1 改成例如 --userdata-gib 128 即可。
cp config/elden_config.toml /tmp/elden_my_config.toml
python3 scripts/elden_gpt_carve.py \
  --gpt-main <你的原厂gpt_main0.bin> \
  --userdata-gib 1 \
  --out-dir /tmp/elden-stage2b \
  --update-config /tmp/elden_my_config.toml
```

记住终端打印的 `--disk-size-mib <数值>`（例如 512GB 纯 macOS 为 `458486`，256GB 纯 macOS 为 `214422`），下一步构建系统盘时会用到，使 APFS 容器刚好填满 `sda19`。

---

## 4. 组装 `disk.img` 与 `BOOT.BIN`（路线 A：macOS 原生免 Linux，或路线 B：x86_64 Linux 从源码构建）

### 路线 A（推荐 Mac 用户，免 Linux / Docker / KVM / Xcode / KDK，保留 `.096`/`.073` 绿锁）

如果你使用 **Apple Silicon 或 Intel Mac**，配合 GitHub Release 发布的合规预构建包（`elden-prebuilt-{boot,kernel,userland}.tar.zst` + `PREBUILT-SHA256SUMS`，约 13 MB，零苹果文件、零联想固件）以及第 2 步从自己平板提取的 10 个本地固件，可直接用 [`scripts/elden-assemble-macos.py`](../scripts/elden-assemble-macos.py) 在 macOS 本机原生组装（需安装 `zstd` 与 Xcode Command Line Tools 的 `clang`；无需 `dtc`、Docker 或 KVM）：

```bash
# 1. 拉取上游 v0.15.0 源码并打入 elden 补丁（无需编译）
git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git
cd onepluspad-2pro-macos
git checkout c5dee36fa8637bc6b558168fc0609f5ae8750547
git apply <legion-y700-gen4-macos>/patches/v0.15.0-elden/*.patch
cp -r <legion-y700-gen4-macos>/boards/elden boards/

# 2. 在 macOS 本机原生组装 disk.img、project.img 与 BOOT.BIN（完整建盘需 sudo 保留 APFS 属主；
#    若复用已有 disk.img 仅更新 BOOT.BIN，加 --existing-disk 且无需 sudo）：
sudo python3 <legion-y700-gen4-macos>/scripts/elden-assemble-macos.py \
  --prebuilt <下载的elden-prebuilt目录> \
  --upstream <打完补丁的onepluspad-2pro-macos目录> \
  --fw-dir <你提取的10个TB322FC本地固件目录> \
  --work /tmp/elden-mac-work \
  --disk-size-mib <第3步打印的disk-size-mib>
```

> 详细架构、合规红线与后续机内安装器（`installer.img`）规划见 [`docs/PREBUILT_AND_INSTALLER_SPEC.md`](PREBUILT_AND_INSTALLER_SPEC.md)。

### 路线 B：在 x86_64 Linux 主机上从零编译 `$OUT` 并打包 `BOOT.BIN`

> 构建环境要求与上游 **[yzddmr6/onepluspad-2pro-macos `v0.15.0`](https://github.com/yzddmr6/onepluspad-2pro-macos/tree/c5dee36fa8637bc6b558168fc0609f5ae8750547)** 完全一致（Ubuntu/Debian `x86_64` + Docker + KVM + 本地 `$INPUTS` 目录准备好上游 `pins/apple.lock.toml` / `pins/kernel-build.lock.toml` 所需的 macOS 27.3 IPSW、KDK 与 Xcode SDK）。

```bash
# 1. 克隆上游 v0.15.0 并打入全部 8 个 elden 子系统补丁 + 板级描述（含 elden.dts 与 gop.toml）
git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git
cd onepluspad-2pro-macos
git checkout c5dee36fa8637bc6b558168fc0609f5ae8750547
git apply <legion-y700-gen4-macos>/patches/v0.15.0-elden/*.patch
cp -r <legion-y700-gen4-macos>/boards/elden boards/

# 2. 按第 2 步放入从本机提取的 10 个固件文件（放入 firmware/vendor/...）

# 3. 从零构建 XNU 内核、UEFI (erhai-esp.fd + UniXNU.efi)、TurnipMetal、APFS 系统盘与驱动集合
#    （注意：全程带上 ERHAI_BOARD=elden；补丁后的 tools/build 会自动将 ERHAI_BOARD=elden 透传进全部 Docker 容器）
export ERHAI_BOARD=elden
export ELDEN_MODULES="ARMPlatformStandIn,NativeUfs,NativeRamBlock,NativeGopDisplay,SoftwareAES,ErhaiBootMailbox,Sm8750Gpu,Sm8750Video,Sm8750Dpu,ErhaiButtons,Sm8750Thermal,ErhaiTouch,Sm8750Policy,Sm8750Dwc3,Sm8750Wifi,Sm8750WifiEthernet,Sm8750AirLink,Sm8750Bluetooth,ErhaiAdsp,ErhaiPower,ErhaiAudio,ErhaiAudioOutput,ErhaiBacklight,Sm8750Sensors,Sm8750UsbHost,Sm8750UsbHostStackA2,Sm8750XhciHost,Sm8750Torch,Sm8750Dp,Sm8750Camera"
export ELDEN_AUDIO_AW88461=1

./tools/build kernel   --inputs "$INPUTS" --output "$OUT"
./tools/build firmware --inputs "$INPUTS" --output "$OUT" --esp
./tools/build desktop  --inputs "$INPUTS" --output "$OUT" --esp --persistent-data \
  --reset-after 0 --disk-size-mib <第3步打印的disk-size-mib> --recipe <你的账户配置recipe.toml>

# 4. 使用 elden 标准打包入口生成经门禁核验的 BOOT.BIN 与未签名 ESP 引导镜像 boot-elden-esp-raw.img
ELDEN_REPO="$PWD" \
ELDEN_OUT="$OUT" \
ELDEN_INP="$INPUTS" \
ELDEN_REL="$REL" \
ELDEN_CONFIG=/tmp/elden_my_config.toml \
<legion-y700-gen4-macos>/scripts/builder/elden-pack-boot.sh \
  --profile gpu_touch_wifi_usb_s4b6b_dpuflip \
  --rebuild-project
```

构建完成后，你将获得：
- `$OUT/UniXNU.efi`（UEFI 启动管理器）
- `$OUT/desktop/volumes/disk.img`（完整 macOS 27.3 APFS 系统与数据容器）
- `$REL/BOOT.BIN`（内核集合 + 板级 ADT + `project.img` 只读挂载包）
- `$REL/boot-elden-esp-raw.img`（待用 AOSP `testkey_rsa4096.pem` 签名的 `boot_a` 载荷）

---

## 5. 一键打包 Stage 2B 刷机物料并通过刷前硬门禁

使用 `scripts/prepare_stage2b.py` 将上述产物自动打包为 `esp.fat`、`macos_nvram.img`、`disk.sparse` + `disk-header.sparse`（内置纯 Python 流式 Sparse 编码器，无需安装 `img2simg`，且自动延后写入前 64 KiB APFS 超块防止断电半残挂载）以及 AVB 签名的 96 MiB `boot-elden-esp-signed.img`：

```bash
# 若原厂参考 boot_a 为 1.5.10.096 (rb=0)，去掉下方 --match-reference-rollback；
# 若原厂参考 boot_a 为 1.1.11.073 (rb=1738713600, AOSP testkey)，保留 --match-reference-rollback：
python3 scripts/prepare_stage2b.py \
  --work-dir /tmp/elden-stage2b \
  --config /tmp/elden_my_config.toml \
  --profile gpu_touch_wifi_usb_s4b6b_dpuflip \
  --boot-bin "$REL/BOOT.BIN" \
  --unixnu-efi "$OUT/UniXNU.efi" \
  --disk-img "$OUT/desktop/volumes/disk.img" \
  --raw-esp-boot "$REL/boot-elden-esp-raw.img" \
  --stock-boot <当前底包对应的原厂boot_a.img> \
  --avb-key <AOSP_testkey_rsa4096.pem> \
  --match-reference-rollback

# 对生成的 qdl 刷机 XML 再跑一遍分区红线静态硬门禁：
python3 scripts/verify_release.py \
  --config /tmp/elden_my_config.toml \
  --xml /tmp/elden-stage2b/flash_stage2b_full.xml \
  --allow-boot-a
```

---

## 6. 分步安全刷写（先 Stage 2A 验证引导，再 Stage 2B 写盘）

1. **所有 XML 先跑 `qdl -n` 空跑（Dry-Run）**，确认零报错且电量 ≥ 50%：
   ```bash
   cd /tmp/elden-stage2b
   qdl -n -s ufs <你的prog_firehose_ddr.elf> flash_gpt0_macos.xml
   qdl -n -s ufs <你的prog_firehose_ddr.elf> flash_stage2b_full.xml
   ```
2. **（推荐）Stage 2A 无损探路**：先**只写 `boot_a`**（不改 LUN0，务必确认 `boot-elden-esp-signed.img` 经最新版 `elden-sign-boot.py` 封装为 **GKI v4 `header_version=4`、无内置 DTB**，Pitfall #70）：
   - 因为 `--esp` 分包结构下 `erhai-esp.fd` 不内嵌 `UniXNU.efi`（`UniXNU.efi` 位于 `macos_esp`），**无 `macos_esp` 时不会进入 UniXNU 图形菜单**；
   - **Stage 2A 正确成功判据**：开机过绿锁后屏幕进入 UEFI 文本提示 **`No macos_esp partition with the EFI system type`** 并停留约 **30 秒**后冷重启（而不是在 Fastboot 里选 `START` 后立刻秒退回 Fastboot）。看到该 UEFI 文本即证明 `ABL → AVB → shim → UEFI FD` 链路 100% 打通，随后关机重进 9008。
3. **Stage 2B 正式写入 LUN0 GPT（仅 `LBA 0..5` + 备 GPT）与 macOS 四件套**：
   ```bash
   cd /tmp/elden-stage2b
   qdl -s ufs <你的prog_firehose_ddr.elf> flash_gpt0_macos.xml
   qdl -s ufs <你的prog_firehose_ddr.elf> flash_stage2b_full.xml
   ```
4. **首次进入 macOS 桌面后安装 6 套配套工具**：
   下载本仓库 [Releases](https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases) 最新 `toolkit` 压缩包（含 `EldenStatus`、`EldenKeyboard`、`EldenPowerKeySleep`、`EldenOta`、`EldenHaptics`、`EldenUnlock`），尤其是运行：
   ```bash
   sudo bash tools/EldenPowerKeySleep/install_powerkey_sleep.sh
   ```
   以启用电源键瞬时锁屏、`s2idle` 睡眠握手及接扩展坞/禁用睡眠时的电源键息屏支持。

---

## 7. 随时一键无损还原原厂安卓

无论你之前是 `.096`、`.073` 还是 `.259` / `.358`，只要保留了第 1.1 步的原厂备份：

```bash
# 1. 恢复 1.5.10.096 原厂备份（rb=0, AOSP testkey）+ 恢复原厂完整 userdata 分区表：
scripts/restore_android_boot.sh \
  --boot-img <096原厂boot_a.img> \
  --restore-gpt <原厂gpt_main0.bin> \
  --gpt-backup <原厂gpt_backup0.bin>

# 2. 恢复 1.1.11.073 原厂备份（rb=1738713600, AOSP testkey）：
scripts/restore_android_boot.sh \
  --boot-img <073原厂boot_a.img> \
  --expected-rollback-index 1738713600 \
  --restore-gpt <原厂gpt_main0.bin>

# 3. 恢复 1.5.10.259 / .358 原厂 OEM 签名备份（需平板当前 vbmeta_a/super 同属该版本或已解锁 BL）：
scripts/restore_android_boot.sh \
  --boot-img <259原厂boot_a.img> \
  --allow-stock-oem \
  --expected-rollback-index 1738713600 \
  --restore-gpt <原厂gpt_main0.bin>
```
> 恢复原厂 `gpt_main0.bin` 后，首次进安卓 Recovery 执行一次 `Format data / Wipe userdata` 即可把 `sda16..sda19` 重新格式化回满容量安卓存储。
