# Y700 无极（`TB324ZC` / `wuji`）原生 macOS 可行性档案

[返回跨代总览](README.md) ｜ [交互式看板](index.html) ｜ [三机型源码对比](COMPARISON.md) ｜ [原始实机体检评论](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/7#issuecomment-8087761947)

> **更新时间**：2026-12-26 ｜ **当前阶段**：**M0 离线只读核验**（不解锁、不写盘）  
> **实机体检来源**：`@kafukasun82-rgb`（`TB324ZC` 12+256 · `ZUXOS 2.5.10.116` / Android 17 · 绿锁未 Root · 100% 只读 ADB 采集）

---

## 1. 一句话判定

| 项目 | 结论 | 关键事实依据 |
| --- | --- | --- |
| **底层能否跑 macOS 27.3** | 🟢 **高度可行** | 同平台 `SM8850P`（4 KiB-only 硅片）已在兄弟机型跑通 macOS 27.3；精确同机型 `TB324ZC` 已有真机跑通 iPadOS 27 的 `K1ym/uefi-wuji` 与 `K1ym/UniXNU-wuji`，且 `K1ym/UniXNU-wuji-macos` 与 `K1ym/NativeMetal-wuji` 正密集推进中。 |
| **今天能否直接开刷** | 🔴 **暂不可刷（No-Go）** | ① `UniXNU-wuji-macos` 尚在 CI 编译联调，无真机进桌面记录；② 实机为跨大版本的 **ZUXOS 2.5.10.116（Android 17）**，尚缺同版本 9008 包与只读备份，无法核对 DTB/DXE/固件哈希/解锁兼容性；③ 目前无免解 BL 绿锁方案。 |
| **当前引导模式** | 🟡 **仅支持联机 RAM 启动** | `uefi-wuji` 的 `DXE.inc` 未引入 `UFSDxe`，190 MiB 引导包大于常规 96 MiB `boot_a`，须通过解锁 BL + 安卓 Root pinned 文件 + 电脑 `fastboot boot` 启动。 |

---

## 2. 本机已实测硬件档案（切勿与普通五代 `TB323FU` 或四代 `TB322FC` 混用）

- **核心芯片**：`SM8850P`（`canoe` v2，`soc_id=660` rev `2.0`，6+2 Oryon V3）+ `Adreno 840v2`（`0x44050A01`，18 MiB GMEM，UBWC 6.0），12 GiB RAM + 256 GB UFS。
- **差异化外设**：8.4" 天马 `RM693A0` 1600×2560 165Hz OLED CMD 屏（DCS 调光、`sgm66075` 供电，无 `AW99706`）、Goodix `GT9976N`（`spi19.0`）+ `lenovo-stylus`、双 `AW88480` 功放（`4-0034`/`4-0037`）、双 `AW86937` 马达（`6-005a`/`6-005b`）、`WCN7860/Peach` Wi-Fi 7 + BT、`ssusb-redriver` (`5-001c`) + `eusb2-repeater-nxp` (`5-004f`) + 双 UCSI、`9ad2000` DP、`WL2868C` 相机供电、`lsm6dsv` + `qmc6308` + `stk3a5x`、`st21nfc` 与 5G 基带。
- **防砖红线分区**：LUN0 实测为 `sda1`～`sda14`，**`proinfo` 位于 `sda13`**（不同于四代的 `sda1`），`userdata` 位于 `sda14`；LUN5 `modemst1/2`、`fsg`、`fsc`、`fs_bkup` 与 LUN4 `devinfo`/`secdata` 为永久禁写区。

---

## 3. ZUXOS 2.5.10.116 阶段 M0 五项离线只读核验清单

拿到与本机同版本的官方 9008 线刷包或经确认安全的只读备份（留存双份冷备份）后，在电脑端纯离线核对以下 5 项，即可决定能否进入 M1：

- [ ] **1. AVB 签名链与防回滚**：对 `boot_a.img`、`init_boot_a.img`、`vendor_boot_a.img`、`vbmeta_a.img` 运行 `avbtool info_image`，记录分区字节大小、`pubkey_sha1`、`algorithm`、`rollback_index` 与 `flags`。
- [ ] **2. LUN0 精确 4K LBA 表**：解析 `gpt_main0.bin` 或 `rawprogram0.xml`，锁定 `sda1..sda13`（含 `proinfo=sda13`）禁写终点，并核对 `sda14` 是否与 ZUXOS 2.0.10.262 参考值（`5661992..61390842`）一致。
- [ ] **3. DTB / DTBO 跨版本 Diff**：反编译本机 `vendor_boot_a` / `dtbo_a`（`dtb_idx=8`、`dtbo_idx=35`），比对以下 ZUXOS 2.0.10.262 保留内存基址与引脚是否漂移：
  - `gunyah-hyp@80000000` (`0xe00000`)、`smem@81d00000` (`0x200000`)、`mpss@8aa00000` (`0xeb00000`)、`gpu-microcode@9959a000` (`0x2000`)、`cdsp@9b500000` (`0x1900000`)、`adspslpi@a1400000` (`0x4600000`)、`display-demura@a7d00000` (`0x2c80000`)、`tz-merged@d8000000` (`0x800000`)、`cont-splash@fc800000` (`0x2b00000`)、`lcp-dare@880000000` (`0x6000000`)，以及 `video`（VPU 4.0）与 `ramoops`。
  - 核实 `RM693A0`/`sgm66075`、`AW88480` Reset/I2S、WCN7860 蓝牙 `BT_EN`/天线轨、`dp_display@9ad2000` SBU 切换芯片及双 USB-C 热敏 ADC。
- [ ] **4. `xbl_config` UEFI 内存图与 DXE 核对**：核实 `UEFI_FD`（`0xC6900000` / `0x300000`）、`UEFI_Stack`（`0xC6E0D000` / `0x40000`）、`DXE_Heap` 范围与 6 个必需 DXE（`EnvDxeEnhanced`、`SmemDxe`、`DALSys`、`ChipInfo`、`PlatformInfoDxeDriver`、`HWIODxeDriver`），并确认是否包含可用于未来脱机 ESP 引导的 **`UFSDxe`**。
- [ ] **5. 专有固件 SHA-256 指纹核对**（只贴哈希，严禁上传原文件）：

| 文件 | 来源分区 | ZUXOS 2.0.10.262 参考大小与 SHA-256 |
| --- | --- | --- |
| `gen80200_gmu.bin` | `vendor_a:/firmware/` | `114,231 B` · `259c6a9f3b59333da4d99a966dc313853b571989b35022464ceb38e9aaef4e8c` |
| `gen80200_sqe.fw` | `vendor_a:/firmware/` | `121,172 B` · `1f1c7bae8050a9910902ec42b3d741ff3a68bc21114dea966a502ade2a9b606d` |
| `gen80200_zap.mbn` | `vendor_a:/firmware/` | `12,288 B` · `218140bf234184d45a03558793c863b5d66dde7a6c20d0d0d3c067d8ab8e425b` |
| `gen80200_aqe.fw` | `vendor_a:/firmware/` | `25,880 B` · `ed7916ca84e663d63fa94b0d40cc8c222e362e6cff860c539a8cca30d3721b68` |
| `aw882xx_acf.bin` | `vendor_a:/firmware/` | 待补本机大小与 SHA-256（防烧喇叭必核） |
| `vpu40_2v.mbn` | `vendor_a:/firmware/` | 待补本机大小与 SHA-256（VPU 4.0 硬解核验） |
| `peach/*` & `brhbtfw20.*` / `brhbtnv20.*` | `modem_a` / `bluetooth_a` | 待列文件名、大小与 SHA-256（Wi-Fi + 蓝牙） |

---

## 4. 上游仓库追踪与关键安全红线

- **精确同机型**：[`K1ym/uefi-wuji`](https://github.com/K1ym/uefi-wuji)（UEFI）、[`K1ym/UniXNU-wuji`](https://github.com/K1ym/UniXNU-wuji)（iPadOS 27 `fix28` 实机基线）、[`K1ym/UniXNU-wuji-macos`](https://github.com/K1ym/UniXNU-wuji-macos)（macOS 27.3 CI 联调中）、[`K1ym/NativeMetal-wuji`](https://github.com/K1ym/NativeMetal-wuji)（A840v2 `0x44050A01`）。
- **同 SoC 参考**：[`juniorWee/y700-gen5-macos`](https://github.com/juniorWee/y700-gen5-macos)（`TB323FU`，已跑通蓝牙/AirDrop/VPU 4.0/4K DP/UFS 4.46 GB/s）、[`miner7222/LTBox`](https://github.com/miner7222/LTBox)（列出支持 `TB324ZC` EDL 读写，但注明 GKI rooting / boot rescue / AVB 区域转换不可用）。
- **硬红线**：① SM8850P TLMM 引脚基址为 `0x0F100000`（读 `0x0F000000` 死机）；② 禁写 SMMU 全局寄存器与 INTID 240；③ 双 `AW88480` 严禁套他机 `aw882xx_acf.bin`，首测保留 ≥ 20 dB 硬件衰减；④ 充电初期仅允许只读遥测；⑤ `ath12k` / `VideoGeometry.h` 等 GPL-2.0 代码编入内核仅限个人自用，不可公开分发。
