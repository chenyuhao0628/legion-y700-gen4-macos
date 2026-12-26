# 跨机型源码级架构对比（`TB322FC` vs `TB323FU` vs `TB324ZC` vs `TB320FC`）

[返回跨代总览](README.md) ｜ [交互式看板](index.html) ｜ [无极 TB324ZC 档案](TB324ZC-wuji.md) ｜ [二代 TB320FC 档案](TB320FC-gen2.md)

基于一手源码核验（本仓库 `legion-y700-gen4-macos`、`juniorWee/y700-gen5-macos`、`K1ym/uefi-wuji` / `UniXNU-wuji-macos` / `NativeMetal-wuji`、`a414339491-source/xiaomi-pad6max-macos`、`Lik-Msj/y700-2023-mainline-linux`），汇总四款已建档机型在引导、硬件、驱动复用与日用短板上的核心差异。

---

## 1. 全栈子系统对比矩阵

| 子系统 | 四代 `TB322FC`（`elden`） | 五代 `TB323FU`（`baldur`） | 无极 `TB324ZC`（`wuji`） | 二代 `TB320FC`（`asphalt`） | 跨仓复用与避坑结论 |
| --- | --- | --- | --- | --- | --- |
| **SoC / 页表** | `SM8750P` · **原生 16 KiB** | `SM8850P` · **4 KiB-only**（4K 补丁） | `SM8850P` · **4 KiB-only**（4K 补丁） | `SM8475` · **16 KiB 混合页表**（同 SoC 已实机） | 五代/无极走 4K 补丁栈；二代可复用 `xiaomi-pad6max-macos` 16K 方案 |
| **内存** | 16 / 12 GiB 全量可用 | 16 GiB 中可用 13 GiB | 12 GiB 目标 10.5–11.2 GiB（iPadOS 稳 6G） | 16 / 12 GiB（保留内存以本机 DTB 为准） | 各代内存图不可互换；无极需 `BOOTSTRAP_TABLE_SIZE=34` |
| **解锁与开机** | ✅ `.096`/`.073` 免解 BL 绿锁；**脱机独立开机** + 6 秒 OTA | 🟡 解 BL + Root；联机 `fastboot boot`；32 KiB `stage0` 菜单 RAM 已通 | 🔴 联机 `fastboot boot`；UEFI 缺 `UFSDxe`；ZUXOS 2.5 解锁未测 | 🟡 标准解 BL；Header v4 三镜像（`boot`+`vendor_boot`+`dtbo`）；待建 `asphaltPkg` | 二代无公开免解绿锁方案；stock `dtbo` 施加 Gunyah HypOverlay，不可单刷 `boot` |
| **存储布局** | LUN0 切分 `sda17..19`（`proinfo=sda1`），140K IOPS | F2FS pinned 容器（DMA-Coherent 4.46 GB/s 读） | F2FS pinned 容器（**`proinfo=sda13`**），2.5 LBA 待核 | UFS 3.1 + MicroSD；`persist` 含出厂扬声器校准（最高优先级禁写） | 严禁套用跨代 LBA；二代 `persist` 与无极 `sda13` 为硬禁写红线 |
| **屏幕与背光** | 8.8" CSOT LCD 165Hz + `AW99706` + UBWC 5.0 + QSEED4 | 8.8" LCD 165Hz + `AW99706` + D65 校准 | 8.4" 天马 `RM693A0` OLED 165Hz + DCS 调光 + `sgm66075` | 8.8" `nt36523` LCD 144Hz + `ktz8866` 背光 | 无极 OLED / 二代 `ktz8866` 均不可套四/五代 `AW99706` 驱动 |
| **GPU / Metal** | Adreno 830 · `TurnipMetal` v0.15.0 | Adreno 840 · `NativeMetal` 已进桌面 | Adreno 840v2 (`0x44050A01`) · `NativeMetal-wuji` 待实测 | Adreno 730 · 同 SoC `NativeMetal V2` 已实机进桌面，待板级整合 | 二代不必停留在纯 GOP；无极需先核对 2.5 下 4 个 `gen80200_*` 哈希 |
| **触控与键盘** | `NT36536` + `AP501U` 笔 + 虚拟 HID 键盘 | `NT36536` + 26/9 键拼音软键盘 + 锁屏辅助键盘 | Goodix `GT9976N`（iPadOS 125Hz 已通，macOS/笔待测） | `novatek-nt36523n-spi`（TDDI + 4096 压感主动笔） | 触控硬件驱动不可互换，用户态软键盘可跨代复用 |
| **Wi-Fi** | `WCN7851` Wi-Fi 6（直连 DMA TX） | `WCN7860` Wi-Fi 7（573 Mbps） | `WCN7860` Wi-Fi 6（576–648 Mbps，已避让 `0xB0000000`） | `WCN6855`（`ath11k_pci` Wi-Fi 6E，同 SoC 已有先例） | ⚠️ `ath12k`/`ath11k` 为 GPL-2.0，编进内核仅限个人自用 |
| **蓝牙 / AirDrop** | ✅ BT 6 + 原生 AirDrop | ✅ `BaldurBluetooth`（`encoding=3` + HCI shim）+ AirDrop | 🔴 禁用 `wuji-bt=0`（`encoding=1` 启动挂起） | `hci_qca` BT 5.3（同 SoC 已通，待本机固件核验） | 移植五代 BSD 许可 `BaldurBluetooth` 是无极最高收益改进 |
| **音频与马达** | 双 `AW88461` + `WCD9395` 双麦 + 双 `AW86937` | 双 `AW88461`（-20 dB 防烧）+ 麦克风 + 双 `AW86937` | 双 **`AW88480`**（iPadOS 出声）+ 双 `AW86937` | 双 **`CS35L45A`**（依赖 `persist` 阻抗校准）+ `WCD938x` + 双 `AW86927` | ⚠️ 功放芯片各代不同，严禁跨代混用驱动或校准文件，首测留安全衰减 |
| **视频硬解 / DP** | VPU 3.5 编解码 + 2K UBWC DP + 音频 | VPU 4.0（4K 296 fps）+ 4K60 DP（2 GB/s 拷贝） | 均未移植（已确认 `9ad2000` DP 节点） | VPU 2.0（`vpu20_4v.mbn`）+ 长边 DP / 短边 `GPIO 88` + `SC2150` | 注意 `SC2150` VCONN 已知问题；`VideoGeometry.h` 为 GPL-2.0 |
| **深度休眠 (`s2idle`)** | ✅ **真 `s2idle` state 3（CXSD + DDR）** | 🔴 仅 WFI/retention 方案（首测 panic 待重测） | 🔴 无休眠，仅运行态 PSCI C4 | Linux 已有 1.3%/h 深睡；Darwin 侧尚待移植验证 | SM8850P 社区尚未打通真 CXSD/DDR 深睡；二代以先点屏进桌面为优先 |

---

## 2. 无极达到“四代同级体验”的两条脱机启动路线

1. **路线一（轻量不改 GPT）**：移植五代 `juniorWee/y700-gen5-macos` 的 32 KiB `stage0` 双系统菜单（复用无极与五代完全一致的 `0xFC800000` splash 显存与 `TLMM GPIO101` 音量上键），前提是将引导包压进 `boot_a` 容量或改由后续阶段读盘。
2. **路线二（四代同构 OTA）**：在 `K1ym/uefi-wuji` 的 `DXE.inc` 中补齐 UFS 块设备驱动（提取本机 `xbl_config` 的 `UFSDxe` 或接入开源 UFS DXE），使 `boot_a` 仅存放约 3 MiB UEFI 并从独立 FAT32 ESP 加载 `BOOT.BIN`，从而复刻四代的 6 秒机内 OTA 与 `BOOT.PREV.BIN` 原子防砖回滚。
