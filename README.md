<div align="center">

# 联想拯救者 Y700 四代原生 macOS

**把满血桌面级原生 macOS 27.3，塞进 8.8 英寸 · 3K 165Hz 骁龙 8 至尊版旗舰小平板**

[English](README.en.md) · [安全红线](SECURITY.md) · [开发者与结构化架构索引](docs/DEVELOPERS.md)

<table>
  <tr>
    <td align="center" width="58%">
      <img src="docs/images/hero-handheld-landscape.webp" alt="联想拯救者 Y700 四代横屏原生 macOS 27.3" width="100%" /><br/>
      <b>横屏生产力形态（3040×1904 · 60–165Hz 自适应）</b><br/>
      <sub>屏幕内为实机直出截图 · <a href="docs/images/desktop-showcase.png">查看无损原图</a></sub>
    </td>
    <td align="center" width="42%">
      <img src="docs/images/hero-handheld-portrait.webp" alt="联想拯救者 Y700 四代竖屏掌持与液态玻璃软键盘" width="100%" /><br/>
      <b>竖屏掌持形态（裸机触控 · 液态玻璃软键盘）</b><br/>
      <sub>屏幕内为实机直出截图 · <a href="docs/images/portrait-keyboard.png">查看无损原图</a></sub>
    </td>
  </tr>
</table>

<p>
  <img src="docs/images/about-system-settings.webp" alt="系统设置关于本机实机截图" width="88%" /><br/>
  <sub><b>系统设置 → 关于本机（实机直出）</b>：Lenovo Legion Y700 Gen 4 · Snapdragon 8 Elite · 14.94 GB · 9 英寸 3040×1904 · 60 Hz 静置 3.0 W</sub>
</p>

</div>

> **无需解锁 Bootloader（保留原厂绿锁）**，不修改原厂系统保护分区，随时可一键无损还原回原厂安卓。  
> 当前已验证稳定版本：**`062b5775`**（`gpu_touch_wifi_usb_s4b6b_dpuflip` · `v0.14.1` 基线 · 全屏零拷贝 DPU Flip + 2-LM 单配对硬件光标零欠载 · 原子级 `elden-ota` + UEFI `BOOT.PREV.BIN` 自动回滚 · 双 AW86937 线性马达 · 后置手电筒 2 路 `0x09` 500 mA 免 sudo 开关 · 源码级 SDCC2 microSD 只读优先控制器 · 双 AW88461 外放 + WCD9395 双麦 · 80%/40–60%/旁路+45°C过温充放保护 · Adreno 830 1.76 TFLOPS Metal + 并行 BO 锁页 · AP501U 主动笔实机落屏可用 · 前摄 GC08A8 + 后摄 S5KJNS 前后双摄 30 fps CMIO 实时流、高光防粉偏与零漏电 · `asmb` SIP 状态与内核 `0x86f` 一致 `csrutil disabled`）

---

## 现在能用什么？

| 功能体验 | 状态 | 说明 |
| --- | :---: | --- |
| **3K 16:10 视网膜屏幕 & 60–165 Hz 自适应高刷** | ✅ 可用 | 原生 `3040×1904` 16:10 Retina + 全屏 DPU 硬件零拷贝 Flip + 2-LM `singlePair` 硬件光标（零欠载、零闪屏），支持 60–165 Hz 切换及静置自动降 60 Hz 省电 |
| **夜览护眼 & 自动亮度 & 四向自动旋屏** | ✅ 可用 | 硬件级夜览暖色温（休眠唤醒保持）、环境光自动调节亮度、四向重力自动旋转（右手系 `a-x+y-z` 全方向正向，状态栏支持一键旋转锁） |
| **GPU 硬件加速 & 4K 视频硬解** | ✅ 可用 | Adreno 830 Metal 图形加速（实测 1.76 TFLOPS FP32 FMA、45.3 GB/s 内存带宽、跨进程着色器缓存提速 717×、`sm8750-gpu-wire-workers=4` 并行锁页）与硬件视频编解码 |
| **原生多点触控、软键盘 & 手写笔** | ✅ 可用 | 支持原生手指直触、内置 **EldenKeyboard `v3.4`** 与 **EldenStatus**；**AP501U** 主动笔 SPI HID（`19040×30400` / 4095 级压感 / ±60° 倾角，免蓝牙配对实笔落屏书写验证通过） |
| **双线性马达、后置手电筒 & 机内安全更新** | ✅ 可用 | 双 AW86937 线性马达（`0x5A/0x5B`、`0x9370`、7.0V 升压上限、`elden-haptic` 免 sudo 触发）；后置 PM8550 手电筒（TB322FC `led-sources=<1 4>` 2 路 `0x09`、500 mA 硬顶、`EldenStatus` 四档免 sudo 开关）；硬件围栏 `EldenEspDisk` + 原子级 `elden-ota`（UEFI `BOOT.PREV.BIN` 自动回滚） |
| **microSD / TF 读卡器（SDCC2）** | 🚧 只读就绪 | 源码级 `EldenSdhcDisk`（`ldob9`/`ldob8`、SDHCI-MSM v5 `0x7202`、默认只读 `elden-sdhc=1`、双边缘热插拔 + 空槽零空转锁存）已实机上线，待实体 TF 卡插卡验读盘 |
| **Wi-Fi 6 & 蓝牙耳机 / 外设** | ✅ 可用 | 支持 5 GHz WPA3 Wi-Fi 6、自动选优漫游、Finder 原生 SMB 局域网共享，以及蓝牙耳机/键鼠连接 |
| **USB-C 扩展坞 & 外接存储** | ✅ 可用 | 长边口支持即插即用扩展坞、无线鼠标、读卡器与外置硬盘；支持同时用短边口供电，拔线自动回退调试口 |
| **深度休眠、充放电保护 & 实体按键** | ✅ 可用 | 电源键一键深睡 / 秒唤醒（整夜 7.8 h 实测掉电 ~3%、CXSD/DDR 87% 深睡驻留）；支持 80% / 40–60% / 旁路 + 45°C/42°C 过温滞回充放保护（状态栏免 sudo 切换）、双 USB-C 接口温度监控与 16 秒冷开机 |
| **内置双扬声器 & 双麦克风** | ✅ 可用 | 双 AW88461 立体声功放（Secondary MI2S SD1 · 48 kHz · 防烧毁衰减 `atten=110 ≥ 107`）+ WCD9395 内置模拟双麦（AMIC1 + AMIC4 经 SoundWire `swr2/swr1` 48 kHz 立体声采集） |
| **前后摄像头** | ✅ 前后双摄可用 | 前摄 **GC08A8**（8 MP `3264×2448` RGGB10 · CSIPHY4）与后摄 **S5KJNS**（50 MP / 12.5 MP 四合一 `4080×3072` GRBG10 · CSIPHY3）均已完成 30 fps 实时流与原厂签名入 `graphics.trustcache` 的联想品牌 CMIO 扩展（`Front Camera` + `Rear Camera` · `Lenovo Legion Y700 Gen 4`）：36 MiB SMMU 双缓冲 Ping-Pong DMA + 自动曝光 / 50·60 Hz 抗频闪 + 逐通道高光饱和防粉偏 + 前后无缝切流与停流/休眠零漏电（`EndEnable=0x80`、`AW99706 err=0`） |
| **原厂超级快充协议** | ❌ 暂不支持 | 禁用不兼容快充泵，支持标准 USB PD/PPS 供电（实测短边 68W 原厂充电器稳定供电）与安全 80%/旁路限流控制 |

---

## 安全须知（刷机前必读）

> [!CAUTION]
> 本项目面向有一定折腾经验的玩家。操作前请确认：
> 1. **仅限联想拯救者 Y700 四代（`TB322FC`）**，请勿直接刷入其他型号；
> 2. **刷机前务必完整备份**原厂 `boot_a`、`vbmeta_a` 与 LUN0 分区表，且保持设备电量 **≥ 50%**；
> 3. 本仓库**不包含任何苹果 macOS 镜像或联想/高通专有固件**，所有固件均需从你自己的设备提取；
> 4. 刷写脚本内置多重安全门禁，严格禁止写入原厂保护分区（`sda1..sda15`），详见 [SECURITY.md](SECURITY.md)。

---

## 快速上手（4 步）

完整构建与分区细节请参阅 [docs/DEVELOPERS.md](docs/DEVELOPERS.md)。

1. **提取本机固件并校验**：从自己的 `TB322FC` 提取 GPU、触控、Wi-Fi、视频、音频功放（`aw882xx_acf.bin`）与传感器固件，运行校验器确认无误：
   ```bash
   python3 scripts/check_firmware_pins.py --fw-root <本地固件目录> --require-video --require-audio
   ```
2. **拉取上游源码（`v0.14.1`）、应用 `elden` 补丁并构建**：
   ```bash
   git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git && cd onepluspad-2pro-macos
   git checkout f28ed30
   git apply <本仓库>/patches/v0.14.1-elden/*.patch
   cp -r <本仓库>/boards/elden boards/
   <本仓库>/scripts/builder/elden-pack-boot.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip --rebuild-project
   ```
3. **刷前自动体检并写入启动分区（约 6 秒；日常迭代可直接用 `scripts/ota_push.sh` 免 9008 更新）**：
   ```bash
   scripts/stage_esp.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip
   scripts/flash_esp.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip
   ```
   > 进入 9008 手法：彻底关机黑屏后，**仅按住音量+键**插入长边 USB-C 线 3～5 秒。
4. **随时一键无损还原原厂安卓**：
   ```bash
   scripts/restore_android_boot.sh --boot-img <原厂boot_a.img> [--restore-gpt <原厂gpt_main0.bin>]
   ```
   脚本会自动校验原厂 AVB 绿锁参数（96 MiB 大小、`rb=0`、公钥指纹），并在刷写后逐字节回读核验（含可选 GPT 备份）。

---

## 配套桌面工具

- **EldenKeyboard `v3.4`**（[tools/EldenKeyboard](tools/EldenKeyboard)）：专为 8.8 英寸小屏设计的 MacBook 6 行液态玻璃软键盘，通过内核虚拟硬件键盘直接输入，免辅助功能弹窗。
- **EldenStatus**（[tools/EldenStatus](tools/EldenStatus)）：菜单栏控制中心，一站式切换 60–165 Hz 自适应刷新率、80%/旁路充电保护、一键锁定自动旋转、查看双 USB-C 端口状态与整机温控功耗。
- **EldenOta**（[tools/EldenOta](tools/EldenOta)）：免 9008 机内 `BOOT.BIN` 安全更新与一键回滚工具（`verify`/`apply`/`rollback`，租约围栏 + `F_FULLFSYNC`/`F_NOCACHE` 落盘核验 + 原子 `rename`）。
- **EldenHaptics**（[tools/EldenHaptics](tools/EldenHaptics)）：免 sudo 双 AW86937 线性马达触控震动命令行工具（`elden-haptic`），及触控锁屏插件 **EldenUnlock**（[tools/EldenUnlock](tools/EldenUnlock)）。

---

## 开发者与技术索引

面向贡献者与 AI 协作的硬件参数、踩坑门禁与试验数据均已结构化沉淀为代码与配置，不再维护冗长散文文档：

- **开发者速查入口**：[docs/DEVELOPERS.md](docs/DEVELOPERS.md)
- **板级硬件定义**：[boards/elden/board.toml](boards/elden/board.toml) · **单一配置真源**：[config/elden_config.toml](config/elden_config.toml)
- **可执行踩坑门禁注册表**：[config/pitfall_registry.toml](config/pitfall_registry.toml) · **结构化试验台账**：[config/experiments.jsonl](config/experiments.jsonl)
- **自动化门禁与回归测试**：`python3 scripts/check_docs_and_pitfalls.py && python3 -m unittest discover -s tests`

---

## 致谢与协议

- 衷心感谢上游项目 **[yzddmr6/onepluspad-2pro-macos](https://github.com/yzddmr6/onepluspad-2pro-macos)** 以及 UniXNU / Snapdragon SM8750 开源社区的开创性工作。
- 本仓库原创脚本、工具、配置与补丁采用 **BSD-2-Clause-Patent** 协议开源，完整声明见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)。
