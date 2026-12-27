# 首次从零安装完整指南（`TB322FC` / `elden` · 16+512 & 12+256）

[返回中文首页](../README.md) · [English Home](../README.en.md) · [中文多系统安装教程](MULTI_OS_GUIDE.zh.md) · [排错与黑匣子日志](TROUBLESHOOTING.md) · [安全红线](../SECURITY.md) · [开发者指南](DEVELOPERS.zh.md)

> **合规边界说明**：为严格遵守开源协议与版权合规，本仓库**不分发**任何苹果 macOS 系统镜像（`BOOT.BIN`、`disk.img`、`disk.sparse`）、签名后的 `boot_a.img`、联想/高通专有固件（`.mbn`/`.elf`/`.bin`）或 Firehose 引导文件。本手册提供 **100% 可在本地复现** 的从零构建、LUN0 GPT 安全切分、Stage 2A/2B 打包刷写与无损还原闭环。

---

## 0. 先分清：你是「首次装机」还是「已装机更新」？

- **首次从原厂安卓装机**（平板 LUN0 还是原厂 `sda1..sda16` 16 个分区）：**严禁直接运行 `scripts/flash_esp.sh`！** 原厂 `sda16`（`userdata`）占据了 `LBA 5,972,392` 之后的全部空间，未先切分出 `sda17..sda19`（`macos_esp` / `macos_nvram` / `macos`）就直接刷 ESP 会写进安卓 `userdata`。请完整按本文 **第 1～7 步** 执行。
- **已完成首次装机、日常更新内核**：直接在 macOS 机内用 `tools/EldenOta/elden-ota`（或宿主机 `scripts/ota_push.sh --profile gpu_touch_wifi_usb_v017_dpuflip --reboot` / 9008 `scripts/flash_esp.sh --profile gpu_touch_wifi_usb_v017_dpuflip --custom-gpt`）即可，耗时约 6 秒，绝不触碰 `sda19` 数据盘。

---

## 1. 9008 只读备份与本机版本矩阵判定（必做第一步）

进 9008 方法：长按「电源 + 音量减」约 10 秒彻底关机，随后**只按住音量加键**将**长边 USB-C 口**连入电脑 3～5 秒（电量保持 ≥ 50%）。

### 1.1 只读备份原厂救命三件套（绝不写盘）

使用 `qdl`（或 Windows QFIL / Partition Manager）先把以下原厂分区读回电脑并妥善留存两份：
1. **LUN0 主/备分区表**：`0/0+6` -> `gpt_main0.bin`（24,576 B），以及末尾 5 个扇区 -> `gpt_backup0.bin`（20,480 B）
2. **LUN4 启动与校验链**：`boot_a`（`4/113318+24576`，96 MiB = `100,663,296 B`）、`vbmeta_a`、`dtbo_a`
3. **本机专有固件与传感器提取源**：`vendor_a`、`modem_a`、`bluetooth_a`，以及 **`persist`**（LUN0 `sda6`，推荐只读备份，用于打包 `erhai-sensors.pack` 保留原厂加速度计/陀螺仪校准）

### 1.2 跑只读体检，确认本机 ZUXOS AVB 路线

```bash
python3 scripts/elden-sign-boot.py inspect <你的原厂boot_a.img>
python3 scripts/elden_gpt_carve.py --gpt-main <你的原厂gpt_main0.bin> --inspect-only
```

根据 `inspect` 输出的 `pubkey_sha1` 与 `rollback_index` 对号入座：

| 当前平板 ZUXOS 版本 | `pubkey_sha1` | `boot_a` `rollback_index` | 推荐首次安装路线 |
| --- | --- | --- | --- |
| **Android 15 `1.5.10.096`**（仓库默认基线） | `2597c218...`（AOSP `testkey`） | `0` | **直通免解 BL 绿锁**：固件 100% 命中仓库默认 pin，直接进入第 2 步。 |
| **Android 16 `1.5.10.063`**（早期 A16，`BQ2A.250610` / `ST_260111`） | `2597c218...`（AOSP `testkey`） | `1738713600`（`vbmeta rb=0`，`vbmeta_system rb=1762300800`） | **直通免解 BL 绿锁（无需降级或换 `abl_a`）**：`boot_a` 与 `vbmeta_a` 仍为 AOSP `testkey`，签名时加 `--match-reference-rollback` 继承 `1738713600`；最新预构建包已内置 `.063` 的 GPU ZAP（`176c7933...`）与 VPU35（`65ef7638...`）多版本白名单，可直接走第 4 步路线 A 免重编。 |
| **Android 15 `1.1.11.073`**（lolinet 官方 9008 包 `TB322FC_S200001_2506121310_250612_PRC.7z`） | `2597c218...`（AOSP `testkey`） | `1738713600`（`vbmeta rb=0`） | **双路线任选**：① **免解 BL 绿锁**：签名时加 `--match-reference-rollback` 继承 `1738713600`（最新预编译包与驱动已原生内置 `.073` 触控固件 `1f8c12e8...` 动态头解析及三层联想 PIL 鉴权，直接走路线 A 即可）；② **在 `.073` 解锁 BL**（见下方 1.3），彻底解除 AVB 密钥与回滚限制。 |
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

- 若为 **`1.5.10.096`、`1.5.10.063` 或 `1.5.10.096_ST_260201`**：全部 13 项直接精确命中 `PASS`。
- 若为其他版本（如 **`1.1.11.073` / `1.5.10.138` / `1.5.10.259` / `1.5.10.358` 或未来新 ZUXOS OTA**）：**无需等仓库登记哈希**！最新版 `v0.17.0` 驱动与全部组装/校验脚本已默认支持**联想三层原厂证书链识别**（永久封杀一加固件，同时对合法联想 TB322FC `gen80000_zap.mbn` / `vpu35_4v.mbn` 自动核验 `Elden Attestation CA1` + `Elden Root CA1` 证书链并放行，开机时由高通硬件 QTEE 验签）；触控与 Wi-Fi 固件也会在确认不属于一加黑名单后自动放行。若遇到 `aw882xx_acf.bin` 等罕见差异，可在 Issue 贴出只读 SHA-256 协助核对。

### 2.1 生成传感器配置包 `erhai-sensors.pack`（首次装机必做：自动旋转与自动亮度依赖）

内核驱动 `Sm8750Sensors` 启动时必须在 `macos_esp` 分区读取 `EFI/DARWIN/erhai-sensors.pack` 才会拉起 ADSP 传感器文件服务（Pitfall #82）。**缺失该文件会导致首次装机后自动旋转与自动亮度完全不工作**（预构建包因合规不含厂商 JSON 与单机校准，需用本机分区生成）：

```bash
# 从第 1 步备份并解包/只读挂载的 vendor_a（含 etc/sensors/sns_reg_config 与 config/json.lst）
# 及可选的 persist（sda6，保留本机出厂 IMU 校准）生成到仓库外路径：
python3 scripts/elden_sensor_pack.py build \
  --vendor-dir <你解包或挂载的vendor_a根目录> \
  --persist-dir <可选：你解包或挂载的persist根目录> \
  --out /tmp/erhai-sensors.pack

# 可选只读验包（核对 SSCPACK1 校验和与 json.lst）：
python3 scripts/elden_sensor_pack.py inspect /tmp/erhai-sensors.pack
```
> 若手头暂未备份 `persist`（`sda6`），可省略 `--persist-dir`——生成的包会使用 `vendor_a` 原厂默认参数（`stock defaults`）正常启用自动旋转与自动亮度；后续也可随时补入 `persist` 校准并原地更新 ESP。
> 若在第 4 步 `elden-assemble-{macos,linux}.py` 中直接传入 `--vendor-dir`（及可选 `--persist-dir`），或将 `vendor_a/etc/sensors` 放入 `--fw-dir/sensors`，组装脚本也会自动把 `erhai-sensors.pack` 生成到 `release/` 目录中供第 5 步自动发现。

---

## 3. 安全切分 LUN0 分区表（16+512 / 12+256 通用）

使用纯 Python 工具 `scripts/elden_gpt_carve.py` 基于你备份的 `gpt_main0.bin` 生成分区表与配套 `qdl` XML。该工具会**强制校验 `sda1..sda15`（`LBA 6..5,972,391`）与 `boards/elden/board.toml` 100% 原字节一致**，且输出的主 GPT 严格只有 **24,576 B（`LBA 0..5`）**，物理上绝不会触碰 `LBA 6` 起步的 `proinfo`：

```bash
# 默认 --userdata-gib 1（留 1 GiB userdata 占位，其余全部给 macOS；--disk-size-mib 已自动扣除 UniXNU 持久化 store 的头块与位图块）：
#   - 512GB 机型：sda17 macos_esp=6234536+262144(1GiB), sda18 macos_nvram=6496680+2048(8MiB), sda19 macos=6498728+117372499 (447.74 GiB / --disk-size-mib 458472)
#   - 256GB 机型：sda17 macos_esp=6234536+262144(1GiB), sda18 macos_nvram=6496680+2048(8MiB), sda19 macos=6498728+54892115  (209.40 GiB / --disk-size-mib 214415)
# 如需保留更大安卓空间做双系统备份，把 --userdata-gib 1 改成例如 --userdata-gib 128 即可。
# 如果平板当前活动槽位是 B 槽（_b），额外加上 --slot b --gpt4 <你的gpt_main4.bin>（或 --rawprogram4 <rawprogram4.xml>）。
cp config/elden_config.toml /tmp/elden_my_config.toml
python3 scripts/elden_gpt_carve.py \
  --gpt-main <你的原厂gpt_main0.bin> \
  --userdata-gib 1 \
  --out-dir /tmp/elden-stage2b \
  --update-config /tmp/elden_my_config.toml
```

记住终端打印的 `--disk-size-mib <数值>`（例如 512GB 纯 macOS 为 `458472`，256GB 纯 macOS 为 `214415`；**切勿**直接拿分区总容量 `458486` / `214422` 传入，否则会因未预留 `1` 个 store 头块 + bitmap 位图块而被内核 `NativeRamBlock` 拒挂，见 Pitfall #74）。下一步构建系统盘时会用到该数值。

---

## 4. 组装 `disk.img` 与 `BOOT.BIN`（路线 A1：macOS 预编译组装 / 路线 A2：Linux 预编译组装 / 路线 B：x86_64 Linux 从源码构建）

### 路线 A1（Mac 用户推荐，免 Linux / Docker / KVM / Xcode / KDK）

如果你使用 **Apple Silicon 或 Intel Mac**，配合 GitHub Release 发布的合规预构建包（`elden-prebuilt-{boot,kernel,userland}.tar.zst` + `PREBUILT-SHA256SUMS`，约 13 MB，零苹果文件、零联想固件）以及第 2 步从自己平板提取的 10 个本地固件，可直接用 [`scripts/elden-assemble-macos.py`](../scripts/elden-assemble-macos.py) 在 macOS 本机原生组装（需安装 `zstd` 与 Xcode Command Line Tools 的 `clang`；无需 `dtc`、Docker 或 KVM）：

```bash
# 1. 拉取上游 v0.17.0 源码并打入 elden 补丁（无需编译）
git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git
cd onepluspad-2pro-macos
git checkout 8ba1bacd308cd8c9f370867ffa0f331450a854c4
git apply <legion-y700-gen4-macos>/patches/v0.17.0-elden/*.patch
cp -r <legion-y700-gen4-macos>/boards/elden boards/

# 2. 在 macOS 本机原生组装 disk.img、project.img 与 BOOT.BIN（完整建盘需 sudo 保留 APFS 属主；
#    若复用已有 disk.img 仅更新 BOOT.BIN，加 --existing-disk 且无需 sudo；
#    强烈建议加上 --user / --password 或 --recipe 自定义开机密码，避免沿用上游默认密码；
#    12GB 内存机型可按需加 --gpu-ws-reserve-mib 1024，海外地区可加 --wifi-country US 等）：
sudo python3 <legion-y700-gen4-macos>/scripts/elden-assemble-macos.py \
  --prebuilt <下载的elden-prebuilt目录> \
  --upstream <打完补丁的onepluspad-2pro-macos目录> \
  --fw-dir <你提取的10个TB322FC本地固件目录> \
  --vendor-dir <你解包或挂载的vendor_a根目录> \
  --work /tmp/elden-mac-work \
  --disk-size-mib <第3步打印的disk-size-mib> \
  --user <你的用户名> \
  --password <你的开机密码>
```

#### 关于开机账号、密码与纯净原生引导（路线 A1 / A2 通用）
- **默认行为**：如果不传 `--user`/`--password` 也不传 `--recipe`，脚本会回退到上游默认账号密码（`erhai` / `yzddmr6`、自动登录、跳过设置助理）。装机后在 `toolkit5.4+`（含 `no-effaceable-storage = 1` 修复）上也可直接在「系统设置 → 用户与群组 → 更改密码」无损修改密码（老版本遇错见 [TROUBLESHOOTING.md §7.4](TROUBLESHOOTING.md#stage2b-store-and-uefi-fb)）。
- **方式 1（命令行直接改账号密码，最省事）**：组装时直接传入 `--user <用户名> --password <密码>`（可选加 `--no-auto-login` 让每次开机停在密码登录屏，或加 `--language en --locale en_US --time-zone UTC` 自定义语言时区）。
- **方式 2（配置文件模板）**：复制 [`templates/recipe.example.toml`](../templates/recipe.example.toml) 到仓库外（如 `/tmp/my-recipe.toml`），编辑后传入 `--recipe /tmp/my-recipe.toml`。
- **方式 3（纯净原生引导 · 实验性）**：传入 `--clean-setup`（不可与 `--user`/`--password` 同用），将**不预建任何本地账号**，首次开机直接进入苹果原生 Setup Assistant 欢迎设置向导。
  > ⚠️ 实操提醒：原生 Setup Assistant 不会预启辅助功能软键盘与中文输入法，且当前尚未做过实机完整向导验证；如选用 `--clean-setup`，建议首次开机准备外接 USB-C / 蓝牙键盘，并跳过 Touch ID / FileVault 等依赖苹果硬件安全芯片的步骤。

### 路线 A2（无 Mac 的 Linux / Windows WSL2-KVM 用户推荐，免 Docker / Xcode / KDK 与源码编译）

如果你没有 Mac，只要有一台 **x86_64 Linux 电脑、云 Linux 主机或开启嵌套虚拟化 KVM 的 Windows WSL2**，同样可以直接使用 GitHub Release 发布的 `elden-prebuilt-{boot,kernel,userland}.tar.zst`（约 13 MB）+ 第 2 步提取的 10 个本机固件，通过 [`scripts/elden-assemble-linux.py`](../scripts/elden-assemble-linux.py) 在本地完成 APFS 建盘、TrustCache 生成、`BOOT.BIN` 打包与 GKI v4 规范化——**全程不需要 Mac、Docker、Xcode SDK、KDK，也不用编译 XNU 内核、UEFI 或驱动**：

```bash
# 1. 安装基础依赖（Ubuntu/Debian x86_64，确保当前用户在 kvm 组且 /dev/kvm 可读写）：
sudo apt update && sudo apt install -y \
  qemu-system-x86 busybox-static build-essential git zstd liblzfse1 python3-cryptography

# 2. 拉取上游 v0.17.0 源码并打入 elden 补丁（无需编译）
git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git
cd onepluspad-2pro-macos
git checkout 8ba1bacd308cd8c9f370867ffa0f331450a854c4
git apply <legion-y700-gen4-macos>/patches/v0.17.0-elden/*.patch
cp -r <legion-y700-gen4-macos>/boards/elden boards/

# 3. 先跑 --dry-run 只读体检宿主机依赖、预编译包合规性与 10 个本地固件：
python3 <legion-y700-gen4-macos>/scripts/elden-assemble-linux.py \
  --prebuilt <下载的elden-prebuilt目录> \
  --upstream <打完补丁的onepluspad-2pro-macos目录> \
  --fw-dir <你提取的10个TB322FC本地固件目录> \
  --work /tmp/elden-linux-work \
  --dry-run

# 4. 正式组装 disk.img、project.img、BOOT.BIN 与 GKI v4 boot-elden-esp-raw.img
#    （后续升级复用已有 disk.img 可加 --existing-disk 与 --existing-root-inventory；
#      若已有预编译 Linux APFS 工具可加 --apfs-prebuilt-dir；无 /dev/kvm 的 root 主机可加 --apfs-local）：
python3 <legion-y700-gen4-macos>/scripts/elden-assemble-linux.py \
  --prebuilt <下载的elden-prebuilt目录> \
  --upstream <打完补丁的onepluspad-2pro-macos目录> \
  --fw-dir <你提取的10个TB322FC本地固件目录> \
  --vendor-dir <你解包或挂载的vendor_a根目录> \
  --work /tmp/elden-linux-work \
  --disk-size-mib <第3步打印的disk-size-mib>
```

> 详细架构、合规红线与后续机内安装器（`installer.img`）规划见 [`docs/PREBUILT_AND_INSTALLER_SPEC.md`](PREBUILT_AND_INSTALLER_SPEC.md)。

### 路线 B：在 x86_64 Linux 主机上从零编译 `$OUT` 并打包 `BOOT.BIN`（仅二次开发内核/驱动时需要）

> 构建环境要求与上游 **[yzddmr6/onepluspad-2pro-macos `v0.17.0`](https://github.com/yzddmr6/onepluspad-2pro-macos/tree/8ba1bacd308cd8c9f370867ffa0f331450a854c4)** 完全一致（Ubuntu/Debian `x86_64` + Docker + KVM + 本地 `$INPUTS` 目录准备好上游 `pins/apple.lock.toml` / `pins/kernel-build.lock.toml` 所需的 macOS 27.3 IPSW、KDK 与 Xcode SDK）。

```bash
# 1. 克隆上游 v0.17.0 并打入全部 8 个 elden 子系统补丁 + 板级描述（含 elden.dts、gop.toml 与 uefi.patch，确保 UEFI 帧缓冲为 1904×3040）
git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git
cd onepluspad-2pro-macos
git checkout 8ba1bacd308cd8c9f370867ffa0f331450a854c4
git apply <legion-y700-gen4-macos>/patches/v0.17.0-elden/*.patch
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
  --profile gpu_touch_wifi_usb_v017_dpuflip \
  --rebuild-project
```

构建完成后，你将获得：
- `$OUT/UniXNU.efi`（UEFI 启动管理器）
- `$OUT/desktop/volumes/disk.img`（完整 macOS 27.3 APFS 系统与数据容器）
- `$REL/BOOT.BIN`（内核集合 + 板级 ADT + `project.img` 只读挂载包）
- `$REL/boot-elden-esp-raw.img`（待用 AOSP `testkey_rsa4096.pem` 签名的 `boot_a` 载荷）

---

## 5. 一键打包 Stage 2B 刷机物料并通过刷前硬门禁

使用 `scripts/prepare_stage2b.py` 将上述产物自动打包为 `esp.fat`、`macos_nvram.img`、符合 UniXNU `SHNGDATA` 持久化 store 规范的 `disk.sparse` + `disk-header.sparse`（内置纯 Python 流式编码器，无需安装 `img2simg`，自动写入位图并延后写入块 0 store 头，同时强校验 `1 + bitmap + pages <= sda19` 扇区数）以及 AVB 签名的 96 MiB `boot-elden-esp-signed.img`：

```bash
# 默认自动继承原厂参考 boot_a/boot_b 的 rollback_index（通吃 .096 rb=0 及 .063/.073/.096_ST_260201 rb=1738713600）；
# 若平板已解锁 Bootloader，可去掉 --stock-boot 与 --avb-key，直接改传 --unlocked-bl：
python3 scripts/prepare_stage2b.py \
  --work-dir /tmp/elden-stage2b \
  --config /tmp/elden_my_config.toml \
  --profile gpu_touch_wifi_usb_v017_dpuflip \
  --boot-bin "$REL/BOOT.BIN" \
  --unixnu-efi "$OUT/UniXNU.efi" \
  --disk-img "$OUT/desktop/volumes/disk.img" \
  --raw-esp-boot "$REL/boot-elden-esp-raw.img" \
  --sensors-pack /tmp/erhai-sensors.pack \
  --stock-boot <当前底包对应的原厂boot_a.img> \
  --avb-key <AOSP_testkey_rsa4096.pem>

# 对生成的 qdl 刷机 XML 再跑一遍分区红线静态硬门禁（自定义分区或 B 槽加 --custom-gpt）：
python3 scripts/verify_release.py \
  --config /tmp/elden_my_config.toml \
  --xml /tmp/elden-stage2b/flash_stage2b_full.xml \
  --allow-boot-a \
  --custom-gpt
```

---

## 6. 分步安全刷写（先 Stage 2A 验证引导，再 Stage 2B 写盘）

1. **所有 XML 先跑 `qdl -n` 空跑（Dry-Run）**，确认零报错、**直连电脑主板原生 USB 口（禁用 USB Hub/扩展坞）**且电量 **≥ 50%**（`disk.sparse` 写入约 20 分钟，9008 下无 PD 快充，低电量易中途欠压重启）：
   ```bash
   cd /tmp/elden-stage2b
   qdl -n -s ufs <你的prog_firehose_ddr.elf> flash_gpt0_macos.xml flash_stage2b_full.xml
   ```
2. **（推荐）Stage 2A 无损探路**：先**只写 `boot_a`**（不改 LUN0，务必确认 `boot-elden-esp-signed.img` 经最新版 `elden-sign-boot.py` 封装为 **GKI v4 `header_version=4`、无内置 DTB**，且来自 `v0.17.0-elden-toolkit5.3+`，避免 Pitfall #70/#71/#77）：
   - 因为 `--esp` 分包结构下 `erhai-esp.fd` 不内嵌 `UniXNU.efi`（`UniXNU.efi` 位于 `macos_esp`），**无 `macos_esp` 时不会进入 UniXNU 图形菜单**；
   - **Stage 2A 正确成功判据**：开机过绿锁后屏幕进入 UEFI 文本提示 **`No macos_esp partition with the EFI system type`** 并停留约 **30 秒**后冷重启（而不是在 Fastboot 里选 `START` 后立刻秒退回 Fastboot，也不是黑屏秒重启）。看到该 UEFI 文本即证明 `ABL → AVB → shim → UEFI FD` 链路 100% 打通，随后关机重进 9008。
3. **Stage 2B 正式写入 LUN0 GPT（仅 `LBA 0..5` + 备 GPT）与 macOS 四件套（务必同一次 9008 会话连续刷完！）**：
   > ⚠️ **严禁拆成两条不带 `-R` 的独立 `qdl` 命令执行（Pitfall #78）**：`qdl` 默认每执行完一条命令就会立刻发送 `<power value="reset"/>` 自动重启退出 9008！若先单独刷 `flash_gpt0_macos.xml` 放任重启，平板会带着“已缩容 `userdata` + 未格式化的 `macos_esp`”进入半成品态甚至触发快速重启循环。请使用下方**单条合并命令**一次性刷完（若必须分两次执行，第一步务必加 `-R` / `--skip-reset` 保持留在 9008；使用 QFIL 等图形工具时，请先关闭“刷完自动重启”或在同一次会话内连续勾选两个 XML）：
   ```bash
   cd /tmp/elden-stage2b
   # 推荐：同一条 qdl 命令连续写入 GPT + Stage 2B 四件套，全部写完后再统一复位重启
   qdl -s ufs <你的prog_firehose_ddr.elf> flash_gpt0_macos.xml flash_stage2b_full.xml

   # 若确需分两条命令执行，第一条 MUST 加 -R (--skip-reset) 防止中途重启退出 9008：
   # qdl -R -s ufs <你的prog_firehose_ddr.elf> flash_gpt0_macos.xml
   # qdl -s ufs <你的prog_firehose_ddr.elf> flash_stage2b_full.xml
   ```
   > 如刷机中途不幸断连并出现快速无限重启 / 长按无法关机，请立刻查看 [`docs/TROUBLESHOOTING.md#recovery`](TROUBLESHOOTING.md#recovery) 的 **9008 强行截断脱困步骤**。
4. **首次进入 macOS 桌面后按需安装配套工具（统一交互脚本，可选装、可开关自启）**：
   这 6 套 `Elden*` 工具**不预装在系统镜像中**，请下载本仓库 [Releases](https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases) 最新 `toolkit` 压缩包，解压后在平板终端运行统一管理脚本按需选装或卸载：
   ```bash
   # 交互式中文菜单（查看层级/自启状态、勾选安装常用 4 件套或全部 6 套、卸载或单独开关自启）：
   bash tools/install_elden_toolkit.sh

   # 或者直接命令行安装推荐 4 件套（status + keyboard + powerkey + ota）：
   bash tools/install_elden_toolkit.sh --install status,keyboard,powerkey,ota
   # 若只想装程序、暂不开启后台自启，可加 --no-autostart；若想让状态栏/软键盘登录自启，可加 --autostart
   ```
   > 若只需单独安装电源键息屏/瞬时锁屏守护进程，也可直接运行 `sudo bash tools/EldenPowerKeySleep/install_powerkey_sleep.sh`。
   > 若早期首次装机漏放了 `erhai-sensors.pack` 导致自动旋转/自动亮度不工作，无需重装系统，按 [TROUBLESHOOTING.md §7.5](TROUBLESHOOTING.md#fresh-install-sensors-pack) 机内原地补入即可。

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
