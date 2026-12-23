<div align="center">

# Legion Y700 Gen 4 (`TB322FC` / `elden`) — Bare-Metal macOS 27.3

**非串流 · 非虚拟机 · 绿锁可无损回退 — 联想拯救者 Y700 四代（骁龙 8 至尊版 / SM8750P）裸机原生运行 macOS 27.3**

[![License: BSD-2-Clause-Patent](https://img.shields.io/badge/License-BSD--2--Clause--Patent-blue.svg)](LICENSE)
[![macOS 27.3](https://img.shields.io/badge/macOS-27.3%20(26C62)-black.svg)](#硬件支持矩阵)
[![Device: TB322FC](https://img.shields.io/badge/Device-Lenovo%20Y700%20Gen%204%20(elden)-red.svg)](#硬件支持矩阵)
[![Safety Gate](https://img.shields.io/badge/Pre--Flash%20Gate-verify__release.py-brightgreen.svg)](#安全工程体系核心卖点)

**简体中文** | [English](README.en.md)

</div>

---

<p align="center">
  <img src="docs/images/desktop-showcase.png" width="88%" alt="Lenovo Legion Y700 Gen 4 running bare-metal macOS 27.3 in 3040x1904 landscape mode" />
</p>
<p align="center">
  <img src="docs/images/system-info.png" width="88%" alt="macOS System Information showing Lenovo Legion Y700 Gen 4 with Snapdragon 8 Elite, 14.94 GB RAM, Wi-Fi 6, and live 95% 15W PD battery telemetry" />
</p>
<p align="center"><sub>实机原生帧缓冲无损直出截图（<code>3040×1904</code> Retina，非串流、非虚拟机，通过适配后的 <code>gop-shot</code> 直接从内核显存抓取）</sub></p>

> [!IMPORTANT]
> **声明：本仓库仅包含开源源码补丁、板级描述、固件 SHA-256 校验值、自动化门禁脚本与工程文档。**
> 不包含也不分发任何 Apple 专有系统镜像/内核/二进制，不包含任何联想或高通闭源固件（`.mbn`/`.elf`/`.bin`/`.img`）。所有专有固件需由用户从**自己的真机原厂分区**本地提取，并经脚本校验后自行构建。

---

## 项目亮点

- **真·裸机原生 macOS 27.3（`26C62`）**：8.8 英寸掌上性能平板（骁龙 8 至尊版 SM8750P，16 GB + 512 GB）裸机启动 XNU 27.3，**内核冷开机仅 `15.96 秒`进桌面（`WindowServer @ 9.95 s`，整机重启到 Wi-Fi 桌面 `32.3 s`，相比早期 `-v` 滚屏提速 `22.3×`）+ 全关 SIP（`0x86f`）**，配备 **Adreno 830 Metal 硬件加速**、**SM8750 Iris VPU 3.5 硬件视频解码与编码（1,436 帧零丢帧）**、**原生 `0°` 横屏 `3040×1904 @ 120 Hz`（4.15 ms 整帧拷贝 / 实测 84 FPS）与 NT36536 多点直触（`v0.14.1` 事件驱动 `displayUUID` + 1–2 ms 秒唤醒）**、**原生 USB-C xHCI Host 动态热切换（0.6s 识别扩展坞 / 无线鼠标 / 读卡器 / 外置硬盘 + 短边口同时 `+3.06 A` 快充零干扰 + 拔线自动回退 `ERHAIDBG`）**、**Wi-Fi 6 5GHz WPA3-SAE & `awdl0` 联网**、**WCN7861 原生蓝牙 6.0（已实测配对蓝牙耳机）**、**AW99706 12-bit 硬件背光调光与息屏零报错唤醒**、**8.8 寸 `85°C` 主动温控降频**、**ADSP 纯只读 Lenovo 电池与双口 WLS 零超时遥测（拔线 `4.11 W` / ~6.5 h 亮屏续航）**、**实体三键与电源键息屏/1.1 ms 唤醒**、**内核级虚拟硬件 HID 键盘（零 TCC）+ MacBook 6 行液态玻璃全键盘 `EldenKeyboard`** 以及 **原生 `3040×1904` 帧缓冲截屏**。
- **绿锁（`flash_locked=1`）Route 1 方案 + 无损一键回退原厂安卓**：严格遵守 AVB `rollback_index=0` / `flags=0` 红线，**绝不写入** LUN0 保护分区 `sda1..sda15`，随时可通过 9008 刷回原厂 `boot_a` 并做读回 SHA-256 校验，无损回启原厂 Android / ZUI / ColorOS。
- **把“防变砖 / 防烧硬件”做成自动化硬门禁**：内置 `verify_release.py` 刷前门禁、`collection.py` 链接期卫兵、硬件高危模块永久黑名单、`qdl -n` 干跑拦截与 `tablet_selfcheck.py` 离线+实机自检体系，告别“野路子盲刷”。

---

## 硬件支持矩阵

> 当前已验证稳定基准：`KNOWN_GOOD` `4d0e805d`（profile `gpu_touch_wifi_usb_s4b5g_elden_clean`，内核冷开机 `15.96 s` / 全关 SIP `0x86f` / **16:10 原比例 Retina HiDPI + 双 USB-C 热敏电阻 + 零未适配摄像头与自动黑框键盘 + 全链路 Lenovo 标识 + 原生 `3040×1904 @ 60–165 Hz` 准 ProMotion 无感自适应刷新率 + 四向重力自动旋转 & 原生 ALS 自动亮度 + `v0.14.1` Wi-Fi 5 GHz 漫游 & Metal Performance HUD + Finder 原生 SMB + 硬件 Night Shift + `s2idle state=3` `CXSD 99.0% + DDR 99.0%` 深睡** / 离线+实机全绿 / CI 43/43 回归与文档代码化门禁全绿，完整台账见 [docs/EXPERIMENTS.md](docs/EXPERIMENTS.md)）

| 子系统 | 状态 | 实测详情与备注 |
| --- | :---: | --- |
| **绿锁引导 & UEFI (`boot_a` GKI v4)** | ✅ 已跑通 | `rb=0` / `flags=0` / AOSP `testkey_rsa4096`；原生 `1904×3040` 分辨率；音量键映射按 `dtbo_51.dts` 修正 |
| **16 GB 内存 & 8 核 SMP** | ✅ 已跑通 | 动态 FDT 内存表 + `elden` 保留内存映射（[boards/elden/elden.dts](boards/elden/elden.dts)） |
| **UFS & APFS 根系统盘 (`sda17..sda19`)** | ✅ 已跑通 | 无损从 `userdata` 末尾切出 `macos_esp` / `macos_nvram` / `macos`，保护分区 `sda1..sda15` 零触碰 |
| **Adreno 830 Metal GPU (`Sm8750Gpu`)** | ✅ 已跑通 | 提取并替换为联想真机签名 `gen80000_zap.mbn`（`Elden Attestation CA1`）；已合入 **`v0.14.1` `NativeAdrenoMetal.bundle`**（支持 `MTL_HUD_ENABLED=1` Metal Performance HUD） |
| **原生多点触控 (`ErhaiTouch` / NT36536)** | ✅ 已跑通 | SPI4 (`GPIO 48..51`) + `IRQ=GPIO 162` + `RST=GPIO 98`；联想 `novatek_ts_csot_3k_fw.bin`；移植 `v0.14.1` 事件驱动 `TouchDisplaySync` + `reloadOnWake` 校验，亮屏触控恢复从 2.8 秒提速至 **~1–2 ms** |
| **原生 `0°` 横屏 `60–165 Hz` 自适应 & 硬件 Night Shift** | ✅ 已跑通 | `CSOT PP8807HB1-1` 同像素时钟 `172.87 MHz` porch 无感热切（`60/90/120/144/165 Hz` 零闪屏）+ `Sm8750Dpu ↔ NativeGopDisplay` `<10 ms` 原子 VSync 同步 + `elden-refreshd` & `EldenStatus v2.2`（静置落 `60 Hz` `3.02 W` / 日常 `90`/`120 Hz` / 低电量 `60 Hz` / 游戏白名单 `165 Hz` 峰值 `158 FPS` / 菜单栏五档手动切换）；硬件 `DSPP0+DSPP1` PCC **Night Shift**（醒后自动保持）；配套 `EldenVirtualKbdHID` + `EldenKeyboard` v3.4 与 `gop-shot` 截屏 |
| **硬件视频编解码 (`Sm8750Video` / Iris VPU 3.5)** | ✅ 已跑通 | 联想 `vpu35_4v.mbn`（`a4ffc2ce...`）部署于 `/Library/Firmware/Sm8750Video-elden/`，`sm8750-video=6 sm8750-video-vt=1` 按需上电；实测 `avconvert` **1,436 帧硬解 + 1,434 帧硬编**零丢帧、`fault-bits=0`、空闲自动降频 `OPP 6→0` |
| **USB-C Host 扩展坞 & 双口快充共生 (`Sm8750XhciHost` / `Sm8750Dwc3`)** | ✅ 已跑通 | `sm8750-usb-cold-steps=0x15` + `sm8750-usb-smmu=2` 共享 36-bit SMMU（`fault_bits=0`）+ `v0.14.1` role-swap 恢复 + 双口 UCSI `DrainOther` 防干扰：长边口 **+0.6s** 热切入苹果原生 xHCI（主动 OTG VBUS `5.9 V`），实测识别扩展坞 + 无线鼠标 + 读卡器 + **外置硬盘**；同时短边口 **`+3.06 A` 快充零干扰**；拔掉扩展坞插回 Mac 自动零重启恢复 `ERHAIDBG1`/`ERHAIDBG3` + CDC-NCM（实测 `3 to host, 3 to device, 0 failed`） |
| **Wi-Fi 6 (`Sm8750Wifi` / WCN7851 `peach`) & Finder SMB** | ✅ 已跑通 | 联想 `modem_a` 6 件套固件 + **11 处 `TB322FC` 协议补丁** + **`WifiDp.h` `decodeLinkCookie()` 越界根治** + **`v0.14.1` 5 GHz 强信号优选 & `-75 dBm` 早期漫游**；实机 5 GHz WPA3-SAE + `awdl0` 长稳 0% 丢包；内核自带 `com.apple.filesystems.smbfs (7.0)`，Finder `⌘K` 原生 SMB 共享开箱即用 |
| **8.8" 温控降频 (`Sm8750Thermal`)** | ✅ 已跑通 | 针对 8.8 寸机身将一加 13.2 寸 `cpuPassive=118°C` 下调为 **`85°C / 5°C`**、`xoPassive=52°C/56°C`，实测瞬峰自动压回 `56–76°C`，杜绝硬件过温硬复位 |
| **电池电量、真深睡 `s2idle state=3` 与拔线续航 (`ErhaiAdsp` + `ErhaiPower` + `Sm8750Dpu` + `sm8750-sleep`)** | ✅ 已跑通 | `adspslpi=0x03a80000` + **`-DELDEN_POWER_READONLY=1` 严格纯只读模式**（零充电写命令、零 OPLUS 扩展，支持 `erhai-ucsi-observe=1` 双口安全观察）；已全量打通 **`sm8750-cpuidle=2`** + **`sm8750-gpu-idle=2`** + **`Sm8750Dpu` `CSOT PP8807HB1-1` 双 DSI 3-trio C-PHY Depth 3 冷重建（`225 ms`）** + **`ErhaiTouch` 冷唤醒自动重载（`2.31 s`）** + **全功能 `s2idle state=3`（`gpu-suspend-rails=0`）**：拔线纯电池实测 **`CXSD 99.0% + DDR 99.0% + APSS 99.9%`** 深睡驻留（`160.4 s` 含唤醒峰值仅掉 `4 mAh` / `< 0.39 W` 折算上限），亮屏 `98 nits` `3.96 W`（~6.8 h），醒后 19/19 外设全绿，`BatteryErrors=0, BatteryTimeouts=0` |
| **实体三键 & 电源键息屏秒唤醒 (`ErhaiButtons` + `Sm8750Policy`)** | ✅ 已跑通 | SPMI 纯只读轮询（`Vol+`/`Vol-`/`Power` 按 `elden` 引脚互换适配）；短按电源键支持息屏（`pmset displaysleepnow`）与 **1.1 ms 唤醒亮屏** |
| **蓝牙 6.0 (`Sm8750Bluetooth` / WCN7861)** | ✅ 已跑通 | Brahma v2 8 Mbps UART14 + 实时 H4 IBS `0xfd→0xfc`（`capturePeri=true`）+ 补齐 6 个 `_BCM_ByteStreamEventParser` VSC 防 15s `VSCommandStall`；实机 `State: On`，已成功配对并连接蓝牙耳机（`Redmi Buds 6 活力版`），零丢包 |
| **屏幕背光调光 (`AW99706`)** | ✅ 已跑通 | I2C10 (`0x00888000`, `addr=0x76`, `HWEN=GPIO88`) 12-bit 硬件调光 + 寄存器写白名单 + 最低档钳位 `code=35` 防黑屏 + 唤醒单次 clear-on-read 重读根治 `err=-5`（连续 11+ 次休眠唤醒 0 错误） |
| **重力感应自动旋转 & 环境光 (`Sm8750Sensors`)** | ✅ 已跑通 | `ERHAI_BOARD=elden` 编译 + `SensorsLoad.c` 兼容联想 `json.lst` + 本机 `vendor_a`/`persist` 打包 `EFI/DARWIN/erhai-sensors.pack`（511 条目）+ 横屏校准矩阵 `[[0,-1,0],[1,0,0],[0,0,-1]]`；实机全检出 `icm4x6xa`（accel/gyro）、`qmc6308`（mag）、`eminent mn`（ALS/prox），**ALS 已实时接入 `IOHIDEventService` 自动亮度**，`sm8750-rotate=2` 四向精准自动旋屏 + `EldenStatus v2.2` 一键旋转锁 |
| **扬声器功放 / 充电泵 / 磁吸键盘** | 🔴 永久禁装 | `ErhaiPump` / `ErhaiAudio` / `ErhaiAudioOutput` / `ErhaiPenCharger` / `ErhaiKeyboard` 已列入永久黑名单，防异构板级芯片受损 |

---

## 安全工程体系（核心卖点）

本项目将每一次真实踩坑都沉淀为**代码级硬门禁**，而非口头提醒：

1. **单一事实配置源（[config/elden_config.toml](config/elden_config.toml)）**
   - 统一锁定分区 LBA 白名单、`sda1..sda15` 保护区红线、AVB 绿锁参数、联想固件 SHA-256 校验值（GPU / 触控 / Wi-Fi 6 / VPU 3.5）、高危黑名单模块与全量分层构建 Profile。
2. **链接期卫兵（[scripts/builder/patch_collection_guard.py](scripts/builder/patch_collection_guard.py)）**
   - 给上游 `collection.py` 注入 `ELDEN_SAFETY_GUARD_V1`：`ERHAI_BOARD=elden` 下若漏传 `ELDEN_MODULES` 或混入黑名单模块，链接器直接抛异常中止，杜绝静默回退到一加全量驱动。
3. **刷前硬门禁（[scripts/verify_release.py](scripts/verify_release.py)）**
   - **纯 Python 3.11+ 标准库，2 秒完成四重扫描**：
     - 扫描 `BOOT.BIN` 二进制：零黑名单模块泄露、必需模块齐全、校验所有 9 份联想固件 SHA-256 且严禁残留一加 `zap`/`amss20` 摘要；
     - 校验启动参数铁律：强制 `erhai-boot-guard >= 180`（建议 `300`）、启用触控时严禁 `native-gop-display-builtin=0`、启用 USB 时严禁 `sm8750-usb-cold-steps` 置位 bit 1（`kStepRepeater`）；
     - 校验 `qdl` XML：逐条核对 `<program>` 是否具备 `file_sector_offset`、是否严格命中白名单 LBA、与 `sda1..sda15` 零重叠；
     - 校验 `boot_a` AVB：严格验证 `100,663,296 B`、`rollback_index=0`、`flags=0`、`rollback_location=0` 与 AOSP `testkey_rsa4096`。
4. **一键离线 + 实机自检（[scripts/tablet_selfcheck.py](scripts/tablet_selfcheck.py)）**
   - 离线校验全部固件摘要、补丁完整性与 `KNOWN_GOOD` 门禁；连上长边 USB-C 后通过 `ERHAIDBG3` 自动检查显示唤醒、`WindowServer`/`airportd`、横屏与触控角度同步、Wi-Fi DHCP、公网连通性与 SMMU/固件零崩溃，并提供 `--keep-awake`、`--rotate 90`、`--sync` 快捷运维指令。
5. **一键无损回退原厂安卓（[scripts/restore_android_boot.sh](scripts/restore_android_boot.sh)）**
   - 刷写原厂 `boot.img` 前做 AVB 校验，刷后自动执行 `qdl read` 读回并比对 SHA-256 逐字节一致；支持可选 `--restore-gpt <gpt_main0.bin>`（经 `EFI PART` + CRC32 校验）一键恢复原始 LUN0 分区表并回收全部 512 GB `userdata`。

---

## 仓库目录结构

```text
legion-y700-gen4-macos/
├── boards/elden/                 # TB322FC (elden) 板级配置、DTS 与 GOP 几何定义
├── config/
│   ├── elden_config.toml         # 单一事实配置源（分区/AVB/固件校验值/Profile/黑名单）
│   └── pitfall_registry.toml     # 可执行踩坑-门禁注册表（Docs-as-Code，由 CI 强制核验）
├── patches/
│   └── onepluspad-2pro-macos-v0.14.0-elden.patch  # 基于上游 v0.14.0 的纯文本完整补丁（GPU/触控/虚拟HID/Wi-Fi/蓝牙/背光/VPU/USB Host/WLS/卫兵，零二进制占位）
├── scripts/
│   ├── verify_release.py         # 刷前硬门禁与二进制 diff 工具
│   ├── check_docs_and_pitfalls.py # 可执行文档一致性与踩坑门禁核验脚本（接入 CI）
│   ├── tablet_selfcheck.py       # 离线 + 实机 USB 自检与快捷运维脚本
│   ├── check_firmware_pins.py    # 本地提取固件 SHA-256 一键校验器（支持 --require-video）
│   ├── elden-sign-boot.py        # 绿锁 Route 1 AVB boot_a 签名与防呆校验器
│   ├── elden_powerkey_sleep.c    # 电源键短按息屏轻量守护进程（监听 Policy 序号调 pmset）
│   ├── stage_esp.sh              # 拉取、归档、过门禁并写入 esp.fat
│   ├── flash_esp.sh              # 仅刷 6 秒 macos_esp + macos_nvram 的门禁刷机脚本
│   ├── restore_android_boot.sh   # 原厂 boot_a + LUN0 GPT (LBA 0..5) 无损恢复与读回校验脚本
│   ├── watch_qdl.py              # 大镜像 9008 写入实时进度监控
│   └── builder/                  # Linux 构建机防呆脚本（增量编译、打包、卫兵补丁）
├── tools/
│   ├── EldenKeyboard/            # 独立 MacBook 6 行液态玻璃软键盘 v3.4（直连内核虚拟 HID）
│   └── EldenStatus/              # 菜单栏状态面板（Legion Y700 Gen 4 定制版）
├── templates/qdl/                # 通过门禁白名单校验的 qdl XML 模板
├── docs/
│   ├── ARCHITECTURE.md           # 分区表、绿锁引导链、TB322FC 硬件差异、充电与离线双系统架构分析
│   ├── EXPERIMENTS.md            # 实机从首亮到 16:10 HiDPI、60–165 Hz 自适应与全链路本地化的 53 轮试验台账
│   └── PITFALLS.md               # 30 项真机踩坑复盘（全部注册于 pitfall_registry.toml 并接入 CI 门禁）
├── tests/                        # 43 项门禁与源码补丁回归单测（CI 持续验证）
├── LICENSE                       # BSD-2-Clause-Patent
├── NOTICE                        # 上游致谢与零专有二进制声明
└── SECURITY.md                   # 硬件安全红线与救砖恢复指引
```

---

## 快速复现总览（面向进阶玩家）

> [!WARNING]
> 在执行任何 9008 写操作之前，请务必先完整备份自己设备的原厂 `boot_a`、`vbmeta_a` 与 LUN0 GPT，确认电量 ≥ 50%，并通读 [SECURITY.md](SECURITY.md) 与 [docs/PITFALLS.md](docs/PITFALLS.md)。

### 1. 准备上游源码并应用 `elden` 补丁

```bash
# 拉取上游固定基线版本 v0.14.0 (commit 190aa67ffd30)
git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git
cd onepluspad-2pro-macos
git checkout 190aa67ffd30

# 合入 elden 纯文本补丁与板级目录
git apply /path/to/legion-y700-gen4-macos/patches/onepluspad-2pro-macos-v0.14.0-elden.patch
cp -r /path/to/legion-y700-gen4-macos/boards/elden boards/
cp /path/to/legion-y700-gen4-macos/scripts/elden-sign-boot.py tools/
```

### 2. 从自己的真机提取并校验原厂固件

从你自己的 `TB322FC` 设备的 `vendor_a` 和 `modem_a` 分区提取以下 12 个固件文件，放入本地工作目录后执行校验（WCN7861 蓝牙 5 份固件由内核开机时直接只读挂载本机 `bluetooth_a` + `modem_a` 加载，无需打进 `BOOT.BIN`）：

```bash
python3 scripts/check_firmware_pins.py --fw-root /path/to/your_extracted_fw --require-video
```

覆盖范围：
- **Adreno 830 GPU**（`vendor_a`）：`gen80000_zap.mbn`、`gen80000_gmu.bin`、`gen80000_sqe.fw`、`gen80000_aqe.fw`
- **Novatek NT36536 触控**（`vendor_a`）：`novatek_ts_csot_3k_fw.bin`
- **WCN7851 Wi-Fi 6**（`modem_a ::/image/peach/`）：`amss20.bin`、`phy_ucode20.elf`、`aux_ucode20.elf`、`bdwlan.elf`、`regdb.bin`、`qdss_trace_config_v2.cfg`
- **Iris VPU 3.5 视频硬编解码**（`vendor_a`）：`vpu35_4v.mbn`（部署于平板 `/Library/Firmware/Sm8750Video-elden/vpu35_4v.mbn`）

### 3. 构建、过门禁与安全刷写

```bash
# 在 Linux 构建机打包（默认推荐最新 KNOWN_GOOD profile：gpu_touch_wifi_usb_s4b5b_165hz）
ELDEN_REPO=/path/to/onepluspad-2pro-macos \
ELDEN_OUT=/path/to/out-desktop \
ELDEN_REL=/path/to/release \
./scripts/builder/elden-pack-boot.sh --profile gpu_touch_wifi_usb_s4b5b_165hz --rebuild-project

# 在 Mac 侧校验 XML 与 BOOT.BIN（严禁跳过）
python3 scripts/verify_release.py \
  --boot-bin /path/to/work/stage2b/BOOT.BIN \
  --profile gpu_touch_wifi_usb_s4b5b_165hz \
  --xml templates/qdl/flash_esp.xml

# 仅更新 1 GiB macos_esp + 8 MiB macos_nvram（~6 秒，不动系统盘与保护分区）
ELDEN_WORKDIR=/path/to/work ./scripts/flash_esp.sh --profile gpu_touch_wifi_usb_s4b5b_165hz --dry-run
ELDEN_WORKDIR=/path/to/work ./scripts/flash_esp.sh --profile gpu_touch_wifi_usb_s4b5b_165hz
```

### 4. 进入桌面后一键自检与运维

插入**长边 USB-C 口**，进入桌面后 Mac 端会自动枚举 `/dev/cu.usbmodemERHAIDBG3`（`gpu_touch_wifi_usb_s4b5b_165hz` 已默认启用原生 `165 Hz`、硬件 Night Shift、内核原生 `0°` 横屏、成对触控旋转与 `s2idle state=3` 深睡，无需手动 `--rotate 90`；仅在竖屏基线 profile 下需要旋转）：

```bash
# 运行离线 + 实机全套自检（显示/触控/温控/Wi-Fi/蓝牙/背光/电池/黑匣子）
python3 scripts/tablet_selfcheck.py --workdir /path/to/work --live

# 关机/切 9008 前落盘 APFS 并清除自动登录锁屏标记
python3 scripts/tablet_selfcheck.py --sync

# 若使用早期竖屏 profile（未启用 native-gop-display-rotate=90），可手动切横屏：
python3 scripts/tablet_selfcheck.py --rotate 90
```

> **提示**：TB322FC 实测进入 9008 的正确手法是：**拔线 → 长按电源+音量减 10 秒彻底关机 → 松手后仅按住【音量+】插入长边 USB-C 口 3~5 秒**（双音量键在 TB322FC 上无效）。

---

## 致谢与合规说明

本项目站在开源社区前人的肩膀上完成，特此郑重致谢：

- **[yzddmr6/onepluspad-2pro-macos](https://github.com/yzddmr6/onepluspad-2pro-macos)**：提供完整的 SM8750 裸机 macOS 27.3 驱动框架、内核集合链接器与构建系统（本仓库补丁基于 `v0.14.0` 构建，完整保留 `BSD-2-Clause-Patent` 与上游署名）。
- **[xiaquwan1001/lenovo-legion-y700-gen4-tb322fc-elden-linux](https://github.com/xiaquwan1001/lenovo-legion-y700-gen4-tb322fc-elden-linux)**：提供详尽的联想拯救者 Y700 四代主线 Linux 设备树与外设硬件拓扑参考（双口 USB-C 切换、PTN3222 中继器、显示与引脚信息）。
- **[jerry-2009/UNIXNU_elden](https://github.com/jerry-2009/UNIXNU_elden)**：提供同机型 `elden` 的 UniXNU 适配与高通 WCN7851 `peach` 协议关键线索，直接促成了 5GHz WPA3 Wi-Fi 6 的零故障跑通。
- 以及 DroidVM、UniXNU、Mesa/Turnip 与高通 SM8750 主线 Linux 社区的每一位贡献者。

详细许可条款与第三方来源清单请见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)。
