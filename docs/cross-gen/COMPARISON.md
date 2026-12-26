# 三机型源码级架构对比（`TB324ZC` vs `TB323FU` vs `TB322FC`）

[返回跨代总览](README.md) ｜ [交互式看板](index.html) ｜ [无极 TB324ZC 档案](TB324ZC-wuji.md)

基于一手源码核验（`K1ym/uefi-wuji`、`K1ym/UniXNU-wuji-macos`、`K1ym/NativeMetal-wuji`、`juniorWee/y700-gen5-macos` 与本仓库 `legion-y700-gen4-macos`），汇总三款机型在引导、硬件、驱动复用与日用短板上的核心差异。

---

## 1. 全栈子系统对比矩阵

| 子系统 | 四代 `TB322FC`（`elden`） | 五代 `TB323FU`（`baldur`） | 无极 `TB324ZC`（`wuji`） | 跨仓复用与避坑结论 |
| --- | --- | --- | --- | --- |
| **SoC / 页表** | `SM8750P` · **原生 16 KiB** | `SM8850P` · **4 KiB-only**（4K 补丁） | `SM8850P` · **4 KiB-only**（4K 补丁） | 五代与无极共用 4K 39/47-bit VA 补丁栈，与四代完全不同 |
| **内存** | 16 / 12 GiB 全量可用 | 16 GiB 中可用 13 GiB | 12 GiB 目标 10.5–11.2 GiB（iPadOS 稳 6G） | 需 `BOOTSTRAP_TABLE_SIZE=34` + `outside-memory-adoption` |
| **解锁与开机** | ✅ `.096`/`.073` 免解 BL 绿锁；**脱机独立开机** + 6 秒 OTA | 🟡 解 BL + Root；联机 `fastboot boot`；32 KiB `stage0` 菜单 RAM 已通 | 🔴 联机 `fastboot boot`；UEFI 缺 `UFSDxe`；ZUXOS 2.5 解锁未测 | 脱机需补 `UFSDxe` + ESP 或移植五代 `stage0`（共用 `0xFC800000` + `GPIO101`） |
| **存储布局** | LUN0 切分 `sda17..19`（`proinfo=sda1`），140K IOPS | F2FS pinned 容器（DMA-Coherent 4.46 GB/s 读） | F2FS pinned 容器（**`proinfo=sda13`**），2.5 LBA 待核 | 严禁套用跨代 LBA；可复用五代 `ShengUfs` 6-read 一致性验证 |
| **屏幕与背光** | 8.8" CSOT LCD 165Hz + `AW99706` + UBWC 5.0 + QSEED4 | 8.8" LCD 165Hz + `AW99706` + D65 校准 | 8.4" 天马 `RM693A0` OLED 165Hz + DCS 调光 + `sgm66075` | 无极 OLED 不可套四/五代 LCD 驱动或 `AW99706` |
| **GPU / Metal** | Adreno 830 · `TurnipMetal` v0.15.0 | Adreno 840 · `NativeMetal` 已进桌面 | Adreno 840v2 (`0x44050A01`) · `NativeMetal-wuji` 待实测 | 无极需先核对 ZUXOS 2.5 下 4 个 `gen80200_*` 哈希 |
| **触控与键盘** | `NT36536` + `AP501U` 笔 + 虚拟 HID 键盘 | `NT36536` + 26/9 键拼音软键盘 + 锁屏辅助键盘 | Goodix `GT9976N`（iPadOS 125Hz 已通，macOS/笔待测） | 硬件驱动不可互换，五代用户态软键盘可直接复用 |
| **Wi-Fi** | `WCN7851` Wi-Fi 6（直连 DMA TX） | `WCN7860` Wi-Fi 7（573 Mbps） | `WCN7860` Wi-Fi 6（576–648 Mbps，已避让 `0xB0000000`） | ⚠️ `ath12k` 为 GPL-2.0，编进内核仅限个人自用 |
| **蓝牙 / AirDrop** | ✅ BT 6 + 原生 AirDrop | ✅ `BaldurBluetooth`（`encoding=3` + HCI shim）+ AirDrop | 🔴 禁用 `wuji-bt=0`（`encoding=1` 启动挂起） | **直接收益最高**：移植五代 BSD 许可的 `BaldurBluetooth` 救活无极蓝牙 |
| **音频与马达** | 双 `AW88461` + `WCD9395` 双麦 + 双 `AW86937` | 双 `AW88461`（-20 dB 防烧）+ 麦克风 + 双 `AW86937` | 双 **`AW88480`**（iPadOS 出声）+ 双 `AW86937` | ⚠️ 功放芯片不同，严禁互换 `aw882xx_acf.bin`，首测保留 ≥ 20 dB 衰减 |
| **视频硬解 / DP** | VPU 3.5 编解码 + 2K UBWC DP + 音频 | VPU 4.0（4K 296 fps）+ 4K60 DP（2 GB/s 拷贝） | 均未移植（已确认 `9ad2000` DP 节点） | 可复用五代 `BaldurVideo` / `BaldurDp` + 四代零拷贝（注意 `VideoGeometry.h` GPL-2.0） |
| **深度休眠 (`s2idle`)** | ✅ **真 `s2idle` state 3（CXSD + DDR）** | 🔴 仅 WFI/retention 方案（首测 panic 待重测） | 🔴 无休眠，仅运行态 PSCI C4 | **最大长期短板**：SM8850P 社区尚未打通真 CXSD/DDR 深睡 |

---

## 2. 无极达到“四代同级体验”的两条脱机启动路线

1. **路线一（轻量不改 GPT）**：移植五代 `juniorWee/y700-gen5-macos` 的 32 KiB `stage0` 双系统菜单（复用无极与五代完全一致的 `0xFC800000` splash 显存与 `TLMM GPIO101` 音量上键），前提是将引导包压进 `boot_a` 容量或改由后续阶段读盘。
2. **路线二（四代同构 OTA）**：在 `K1ym/uefi-wuji` 的 `DXE.inc` 中补齐 UFS 块设备驱动（提取本机 `xbl_config` 的 `UFSDxe` 或接入开源 UFS DXE），使 `boot_a` 仅存放约 3 MiB UEFI 并从独立 FAT32 ESP 加载 `BOOT.BIN`，从而复刻四代的 6 秒机内 OTA 与 `BOOT.PREV.BIN` 原子防砖回滚。
