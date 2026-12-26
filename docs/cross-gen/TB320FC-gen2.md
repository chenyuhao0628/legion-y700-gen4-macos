# Y700 二代（`TB320FC` / `asphalt`）原生 macOS 可行性档案

[返回跨代总览](README.md) ｜ [交互式看板](index.html#gen2) ｜ [跨机型源码对比](COMPARISON.md) ｜ [原始评估与体检评论](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/7#issuecomment-8094880146)

> **更新时间**：2026-12-27 ｜ **当前阶段**：**M0 实机只读补齐**（不写盘、不跨代复用四代脚本）  
> **实机体检来源**：`@kapbale`（`TB320FC` 16+512 · 国行 PRC ZUI · 已解锁 BL + 已 Root · 100% 只读评估）

---

## 1. 一句话判定

| 项目 | 结论 | 关键事实依据 |
| --- | --- | --- |
| **底层能否跑 macOS 27.3** | 🟢 **Conditional Go（有条件可推进）** | `[同 SoC 上游验证]` 同平台 `SM8475` / Adreno 730 已有实机跑通桌面版 macOS 27.3（16 KiB 混合页表 + NativeMetal V2）的公开先例（[`a414339491-source/xiaomi-pad6max-macos`](https://github.com/a414339491-source/xiaomi-pad6max-macos)，MIT，`v1.0-ultimate-16k`）；`[本仓核实]` `Chengdong-Yu/UniXNU-pong` 也已推进至 SM8475 macOS 27.3；`[同机型实测]` `TB320FC / asphalt` 已有主线 Linux 7.3.11 完整硬件契约（[`Lik-Msj/y700-2023-mainline-linux`](https://github.com/Lik-Msj/y700-2023-mainline-linux)）。 |
| **今天能否直接开刷** | 🔴 **暂不可刷（No-Go）** | 精确同机型 `TB320FC` 尚无公开 UniXNU 仓与 `asphaltPkg` UEFI 板级包，也尚无点屏实测；须先在 M0 阶段用 ADB + Root / 9008 只读补齐本机 `dtbo`、`vendor_boot`、`gpt_main0.bin` 与专有固件哈希，再进入 M1 `fastboot boot` 内存试启。 |
| **当前引导模式** | 🟡 **标准解锁 BL + Header v4 三镜像** | `[机主确认]` 本机已解锁 BL + Root；二代**没有**四代式的免解 BL 绿锁路线，且采用 **Header v4 三镜像启动**（`boot` + `vendor_boot` + `dtbo`，stock `dtbo` 施加 Gunyah HypOverlay），仅刷单个 `boot.img` 会卡 Logo。 |

---

## 2. 二代硬件契约与四代关键差异（严禁跨代复用驱动或 LBA）

- **SoC / 页表 / GPU** `[同 SoC 上游验证]`：`SM8475`（1×Cortex-X2 + 3×A710 + 4×A510，`ID_AA64MMFR0_EL1.TGran16=0b0001`，支持 16 KiB CPU + 4 KiB GPU 混合页表）+ Adreno 730（最高 900 MHz `TURBO_L1`）。
- **核心外设拓扑** `[同机型实测]`：
  - **显示与背光**：8.8" `2560×1600` 144Hz IPS LCD，`panel-novatek-nt36523` + `ktz8866` 背光（非四代 CSOT + `AW99706`）。
  - **触控与主动笔**：`novatek-nt36523n-spi`（TDDI，支持 4096 压感主动笔，SPI `0x7b 0x01`）。
  - **音频与马达**：双 `cs35l45` SmartPA（**强依赖 `persist` 每台出厂阻抗校准**）+ `wcd938x` 麦克风 + 双 `fsa4480` Type-C 音频开关；双 `aw86927` 线性马达。
  - **无线与多媒体**：`WCN6855`（`ath11k_pci` Wi-Fi 6E + `hci_qca` BT 5.3）、`vpu20_4v.mbn`（VPU20 编解码，128 px 宽度对齐）、三摄 `hi1339`/`s5k4h7`/`sc202cs` + `dw9768` VCM。
  - **双 Type-C 与电源/RTC**：长边 USB 3.1 + DP Alt-Mode + MicroSD；短边 USB 2.0 经 `TLMM GPIO 88` 切换、`eusb2_repeater@4f` + Southchip `SC2150`（VCONN 已知问题）；PMIC GLINK UCSI + `wl2864c`；`pmk8350_sdam_2@0x74` 可写 RTC。
- **防砖红线分区** `[同机型实测]`：A/B 分区含 `super` 与独立 `recovery`、无 `init_boot`。**`persist`（含扬声器出厂阻抗校准与设备信息）为最高优先级永久禁写分区**，`modemst1/2`、`fsc/fsg`、`fpinfo`、`proinfo`、`lenovolock`、`misc` 同属禁写区。

---

## 3. 阶段 M0 本机只读补齐清单（ADB + Root + 9008 只读备份）

当前 `@kapbale` 的实机已具备 **已解锁 BL + ADB + Root** 条件，补齐以下 5 项实机只读锚点后，即可进入 M1 `asphaltPkg`（`fastboot boot` 零写盘点屏）阶段：

- [ ] **1. 本机身份与内核实测字段（ADB 只读）**：补齐具体 ZUI 版本号、`ro.product.device`/`ro.board.platform`、`ro.boot.verifiedbootstate`/`flash.locked`/`slot_suffix`、`/proc/cpuinfo` 与 `/sys/class/power_supply/*` 实测输出。
- [ ] **2. 只读备份关键镜像与分区表**：通过 Root `dd`（或 9008 只读回读）将本机 `boot_a`、`vbmeta_a`、`vendor_boot_a`、`dtbo_a`、`gpt_main0.bin` 与 **`persist`** 备份至本地安全目录（**`persist` 仅备份禁写**，且严禁上传专有镜像）。
- [ ] **3. AVB 与 LUN0 4K LBA 精确表**：对本机 `boot_a` / `vbmeta_a` 运行 `avbtool info_image`，并解析 `gpt_main0.bin` 锁定禁写分区起止 LBA 与 `userdata` 边界（**严禁套用四代 `elden_config.toml` LBA**）。
- [ ] **4. `vendor_boot_a` / `dtbo_a` 设备树反编译**：使用 `unpack_bootimg` / `mkdtboimg` + `dtc` 反编译，锁定本机精确 `reserved-memory` 全表（含 `gunyah-hyp`、`cont-splash`、`ramoops`、`smem`）、`ktz8866` / `cs35l45` / `nt36523n` 引脚与地址。
- [ ] **5. 专有固件指纹与官方 9008 救砖底线**：仅记录并核对本机 `vendor_a`/`modem_a` 中 Adreno 730 ZAP、`vpu20_4v.mbn`、WCN6855、触控与音频固件文件名及 SHA-256（**严禁上传原文件**），同时备妥对应版本的官方 9008 包并确认 Firehose 可只读通信。

---

## 4. 上游仓库核验与安全红线

- **同 SoC 桌面 macOS 标杆**（本仓已核实）：
  - [`a414339491-source/xiaomi-pad6max-macos`](https://github.com/a414339491-source/xiaomi-pad6max-macos)（MIT，`SM8475` 小米平板 6 Max 14 `yudi`，`v1.0-ultimate-16k` 实机跑通 16 KiB macOS 27.3 + 120Hz DPU + Adreno 730 NativeMetal）。
  - [`Chengdong-Yu/UniXNU-pong`](https://github.com/Chengdong-Yu/UniXNU-pong)（`SM8475` Nothing Phone (2)，2026-12-26 已推进至 macOS 27.3）。
  - [`TunJinshou050608/UniXNU-liuqin`](https://github.com/TunJinshou050608/UniXNU-liuqin)（`SM8475` 小米平板 6 Pro，早期框架）。
- **精确同机型 Linux / Recovery 参考**（本仓已核实）：
  - [`Lik-Msj/y700-2023-mainline-linux`](https://github.com/Lik-Msj/y700-2023-mainline-linux)（`TB320FC / asphalt` 主线 Linux 7.3.11 DTS、30–144Hz、VPU20、可写 RTC、GPU 900 MHz、1.3%/h 深睡）。
  - [`polygraphene/android_device_lenovo_TB320FC`](https://github.com/polygraphene/android_device_lenovo_TB320FC)（TB320FC TWRP 设备树）。
- **绝对安全红线**：① 严禁跨代套用四代 `TB322FC` 的 `board.toml`、96 MiB `boot_a`、绿锁脚本或 `AW88461` / `AW99706` / `WL2868C` 驱动（I2C/SPMI 错配可烧硬件）；② `persist` 永久禁写；③ 国行 PRC 2024-04 后批次注意区域锁与防回滚，未备妥官方 9008 恢复手段前严禁乱刷分区。
