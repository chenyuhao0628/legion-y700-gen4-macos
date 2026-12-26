<div align="center">

# 联想拯救者 Y700 四代 · 原生 macOS

**把满血桌面级 macOS 27.3 装进 8.8 英寸掌机平板**

不是虚拟机，不是远程桌面，也不是模拟器——原生 macOS 27.3 直接运行在联想拯救者 Y700 四代（`TB322FC` · 骁龙 8 至尊版）的硬件上。

**免解 Bootloader · 保留原厂绿锁 · 随时一键无损回原厂安卓**

[English](README.en.md) · [核心亮点](#为什么装它) · [功能一览](#现在都能用什么) · [快速上手](#怎么上手) · [首次安装](docs/FIRST_INSTALL.md) · [其他代数（二/三/五代）](#其他代数支持说明) · [配套工具 (Releases)](https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases) · [排错指南](docs/TROUBLESHOOTING.md) · [开发者文档](docs/DEVELOPERS.zh.md)

<table>
  <tr>
    <td align="center" width="58%">
      <img src="docs/images/hero-handheld-landscape.webp" alt="联想拯救者 Y700 四代横屏原生 macOS 27.3" width="100%" /><br/>
      <b>横屏桌面形态（3040×1904 · 60–165Hz 高刷）</b><br/>
      <sub>实机画面直出 · <a href="docs/images/desktop-showcase.png">查看原图</a></sub>
    </td>
    <td align="center" width="42%">
      <img src="docs/images/hero-handheld-portrait.webp" alt="联想拯救者 Y700 四代竖屏掌持与液态玻璃软键盘" width="100%" /><br/>
      <b>竖屏掌持形态（直接触控 · 液态玻璃软键盘）</b><br/>
      <sub>实机画面直出 · <a href="docs/images/portrait-keyboard.png">查看原图</a></sub>
    </td>
  </tr>
</table>

<p>
  <img src="docs/images/about-system-settings.webp" alt="系统设置关于本机实机截图" width="88%" /><br/>
  <sub><b>系统设置 → 关于本机（实机直出）</b>：Lenovo Legion Y700 Gen 4 · Snapdragon 8 Elite · macOS 27.3 · 当前稳定版 <code>f600f13c</code></sub>
</p>

</div>

---

## 为什么装它？

- **原生运行，真桌面级性能**：macOS 内核直接驱动骁龙 8 至尊版八核处理器与 Adreno 830 Metal GPU，写代码、跑应用、看 4K 视频都跟手流畅。
- **免解 Bootloader，保留原厂绿锁**：全程不用申请解 BL，不破坏原厂锁定状态，随时一键无损还原回原厂安卓。
- **出门单手掌持，回家一线变双屏**：8.8 寸 3K 165Hz 视网膜触控屏，系统设置原生切换 5 档刷新率；回家往长边 Type-C 插一根显示器线，即插即用 2K 双屏扩展。
- **不带键鼠也能顺手用**：直接多点触控、专为 8.8 寸设计的液态玻璃 6 行软键盘、免蓝牙直连 AP501U 压感笔，配触控 PIN 锁屏、前后自动对焦双摄、双扬声器、双麦克风、双线性马达和后置手电筒。
- **16 秒开机，整夜深睡只掉 ~3% 电**：电源键一按深睡秒醒，原厂 68W 充电器双口直充，菜单栏一键切 80% 护电池 / 旁路供电。
- **装好就告别反复连电脑**：自带机内安全更新与自动回滚工具，日常升级在平板里直接完成。

---

## 现在都能用什么？

| 体验项目 | 状态 | 实际体验 |
| --- | :---: | --- |
| **3K 165Hz 内屏 & 护眼旋屏** | ✅ 可用 | 原生 `3040×1904` 16:10 视网膜显示，**系统设置直接切 60 / 90 / 120 / 144 / 165Hz**（深睡后保持当前刷新率），支持智能省电降帧、硬件夜览、自动亮度与四向自动旋屏 |
| **一线外接 2K 显示器** | ✅ 可用 | 长边 Type-C 直连显示器或扩展坞，即插即用原生 2K 60Hz 双屏扩展，拔插自动切换，支持外屏音频输出 |
| **GPU 加速 & 4K 视频硬解** | ✅ 可用 | Adreno 830 原生 TurnipMetal 图形加速，日常动画与图形应用流畅；内置 4K 10-bit HEVC 硬件解码与编码，拖动进度条无压力 |
| **触控、软键盘 & 压感笔** | ✅ 可用 | 原生多点直触跟手顺滑、自带防误触与极速唤醒；配 **EldenKeyboard `v3.4`** 6 行液态玻璃软键盘与 **AP501U** 压感/倾角手写笔 |
| **扬声器、双麦 & 前后双摄** | ✅ 可用 | 双扬声器立体声外放 + 双麦克风录音；前后双摄（8MP / 12.5MP）支持 FaceTime / 浏览器直接调用，后摄支持自动对焦与色彩校准 |
| **Wi-Fi 6、蓝牙 6 & 高速存储** | ✅ 可用 | 5 GHz WPA3 Wi-Fi 6 高速稳定连接，蓝牙 6 配对耳机与键鼠顺畅，UFS 4.1 满速读写 |
| **USB-C 扩展坞 & 68W 双口快充** | ✅ 可用 | 长边口即插即用扩展坞、键鼠、U 盘与有线网卡；双口均支持原厂 68W 快充（实测 ~50W 入电池），可边用边充 |
| **深度休眠、护电池 & 机内更新** | ✅ 可用 | 16 秒冷开机，电源键一键深睡秒醒（整夜掉电约 3%）；菜单栏切换 80% 限充 / 旁路供电；支持免 9008 机内安全更新与崩溃自动回滚 |
| **双线性马达 & 后置手电筒** | ✅ 可用 | 双 X 轴线性马达震动反馈，菜单栏一键四档亮度手电筒 |
| **内置 microSD 读卡器** | 🚧 就绪 | 驱动与热插拔检测已内置，持续完善实卡读写体验 |

---

## 好用的配套小工具

直接到 [Releases](https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases) 下载预编译包即可使用：

- **EldenStatus**（[tools/EldenStatus](tools/EldenStatus)）：菜单栏控制中心——一键切刷新率、80% 护电池 / 旁路供电、四档手电筒、旋转锁，实时查看双口功率与温度。
- **EldenKeyboard `v3.4`**（[tools/EldenKeyboard](tools/EldenKeyboard)）：专为 8.8 寸小屏设计的 6 行液态玻璃软键盘，打字跟手，不弹辅助功能权限窗。
- **EldenOta**（[tools/EldenOta](tools/EldenOta)）：机内一键安全更新 `BOOT.BIN` 与回滚工具，日常升级不用再进 9008。
- **EldenPowerKeySleep**（[tools/EldenPowerKeySleep](tools/EldenPowerKeySleep)）：电源键瞬时遮罩锁屏、`s2idle` 深睡握手与接扩展坞/禁用睡眠态下的单关屏守护进程。
- **EldenUnlock**（[tools/EldenUnlock](tools/EldenUnlock)）& **EldenHaptics**（[tools/EldenHaptics](tools/EldenHaptics)）：大按钮触控 PIN 锁屏解锁与双线性马达震动反馈工具。

---

## 开始前需要准备什么？

- 一台 **联想拯救者 Y700 四代（`TB322FC`）** 与一根支持数据传输的 USB-C 线；
- 一台电脑（macOS / Windows / Linux 均可；如需从源码本地编译内核，可用 Linux 主机或 Docker 容器）；
- **关于容量与系统版本**：作者目前在 **16+512 · ZUXOS `1.5.10.096`** 上完成了全栈实测。
  - **12+256 / 16+512 分区自动适配**：前 15 个系统保护分区完全一致，首次安装用 `scripts/elden_gpt_carve.py` 即可安全切分 512GB（447.74 GiB）或 256GB（209.40 GiB）macOS 分区（详见 [首次安装指南](docs/FIRST_INSTALL.md)）。
  - **更新的 ZUXOS 版本**（如 Android 16 `.259` / `.358`，采用联想 OEM 密钥）：TB322FC 无熔丝防降级拦截，先用官方完整 9008 包降级到 AOSP `testkey` 签名的 `1.1.11.073`（或 `1.5.10.096`），即可选择免解 BL 绿锁或解锁 BL 安装（详见 [首次安装指南](docs/FIRST_INSTALL.md) 与 [排错指南](docs/TROUBLESHOOTING.md#avb-rollback-index)）。
- 动手前备份一下本机原厂 `boot_a`、`vbmeta_a` 和分区表，刷写时保持电量 ≥ 50%；脚本在写盘前会自动拦截危险操作，保护原厂分区不被误碰。

---

## 怎么上手？

### 方式一（推荐）：交给 AI 助手一步步带你完成

在用 **Claude Code、Cursor、Codex、Antigravity 或 Gemini CLI**？直接把下面这段话发给它，它会先只读体检你的设备和版本，再根据你的容量与系统情况一步步引导你备份、构建或更新：

```text
请根据 https://github.com/chenyuhao0628/legion-y700-gen4-macos 帮我的联想拯救者 Y700 四代（TB322FC / elden）准备或更新原生 macOS（v0.15.0 / f600f13c）。
先阅读 docs/FIRST_INSTALL.md、docs/TROUBLESHOOTING.md、SECURITY.md、docs/DEVELOPERS.zh.md 和 config/elden_config.toml，先对我的设备做只读体检：
- python3 scripts/elden-sign-boot.py inspect <boot_a.img>
- python3 scripts/elden_gpt_carve.py --gpt-main <gpt_main0.bin> --inspect-only
- python3 scripts/check_firmware_pins.py --fw-root <fw-dir> --require-video --require-audio
确认容量与系统版本后，严格遵守保护分区禁写红线，一步步带我完成构建、验证与刷写。
```

### 方式二：自己动手（源码构建与命令行）

> **首次从原厂安卓装机必读**：原厂 LUN0 只有 `sda1..sda16`，**切勿在未切分分区前直接跑 `scripts/flash_esp.sh`**（会写进安卓 `userdata`）！首次从零构建、切分 LUN0 GPT（`scripts/elden_gpt_carve.py`）与打包 Stage 2B（`scripts/prepare_stage2b.py`）请完整按 **[首次从零安装完整指南 `docs/FIRST_INSTALL.md`](docs/FIRST_INSTALL.md)** 操作；下方第 3 步适用于已完成首次分区后的更新。

<details>
<summary><b>展开手动构建、刷写与一键还原原厂安卓命令</b></summary>

1. **提取并核对本机固件**（从自己平板的 `vendor_a` 与 `modem_a` 提取）：
   ```bash
   python3 scripts/elden-sign-boot.py inspect <原厂boot_a.img>
   python3 scripts/check_firmware_pins.py --fw-root <本地固件目录> --require-video --require-audio
   ```
2. **拉取上游源码（`v0.15.0`）、打入 `elden` 补丁并打包**：
   ```bash
   git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git && cd onepluspad-2pro-macos
   git checkout c5dee36
   git apply <本仓库>/patches/v0.15.0-elden/*.patch
   cp -r <本仓库>/boards/elden boards/
   <本仓库>/scripts/builder/elden-pack-boot.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip --rebuild-project
   ```
3. **自动体检并写入启动分区**（约 6 秒；装好后日常升级直接用 `scripts/ota_push.sh` 免 9008 更新）：
   ```bash
   scripts/stage_esp.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip
   scripts/flash_esp.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip
   ```
   > 进 9008 方法：长按「电源 + 音量减」彻底关机后，**只按住音量加键**，插上长边 USB-C 数据线 3～5 秒。
4. **随时一键无损还原原厂安卓**（`.073` 加 `--expected-rollback-index 1738713600`；`.259`/`.358` OEM 备份加 `--allow-stock-oem`）：
   ```bash
   scripts/restore_android_boot.sh --boot-img <原厂boot_a.img> [--restore-gpt <原厂gpt_main0.bin>]
   ```

</details>

---

## 其他代数支持说明

> **跨代红线提醒**：本仓库目前仅适配 **Y700 四代（`TB322FC` / 骁龙 8 至尊版 `SM8750P`）**。各代 SoC、GPU、外设与分区表完全不同，**严禁将四代的镜像、分区表、补丁或刷写脚本直接用于二代、三代或五代设备**。

| 机型代数 | 常见型号（以实机为准） | SoC / GPU | 支持状态 |
| --- | --- | --- | :---: |
| **Y700 二代（2023）** | `TB320FC` | 骁龙 8+ Gen 1（`SM8475`） / Adreno 730 | 🟡 有条件可推进（M0 建档：[TB320FC 档案](docs/cross-gen/TB320FC-gen2.md) · [Issue #7](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/7)） |
| **Y700 三代（2024/2025）** | `TB321FU` | 骁龙 8 Gen 3（`SM8650`） / Adreno 750 | 🔍 征集实机体检与评估（[Issue #7](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/7)） |
| **Y700 四代（2025）** | `TB322FC`（`elden`） | 骁龙 8 至尊版（`SM8750P`） / Adreno 830 | ✅ **已完整支持（本仓库主分支）** |
| **Y700 五代 / 无极（2026）** | `TB323FU` / `TB324ZC` | 第五代骁龙 8 至尊版（`SM8850P`） / Adreno 840(v2) | 🟡 跨代建档与对比（[跨代总览](docs/cross-gen/README.md) · [交互页](https://chenyuhao0628.github.io/legion-y700-gen4-macos/cross-gen/)） |

作者手头目前没有二 / 三 / 五代实机。如果你手头有上述机型并愿意协助推进移植，欢迎前往置顶贴 **[Issue #7：Y700 二 / 三 / 五代跨代适配征集与 AI 只读体检指南](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/7)**，直接复制里面的 **100% 只读 AI 体检 Prompt** 跑一份脱敏硬件评估报告贴在评论区，方便社区统一汇总硬件参数与上游支持现状。

---

## 常见疑问

- **会变砖吗？不想玩了能回原厂安卓吗？**  
  基本不用担心。刷写前脚本会自动检查目标扇区和签名，严禁碰原厂保护分区；只要留好原厂 `boot_a` 和分区表备份，随时进 9008 跑一条 `restore_android_boot.sh` 就能无损回到原厂安卓。
- **12+256 或更新的 ZUXOS 系统能装吗？**  
  可以。内存会在开机时动态识别；256GB 只需改分区表参数；高版本 ZUXOS 可以用官方 9008 包降级到 `1.5.10.096`，或直接按 [排错指南](docs/TROUBLESHOOTING.md) 适配当前版本。
- **为什么不直接提供打包好的 macOS 系统镜像？**  
  为了遵守开源与版权合规，本仓库不分发苹果系统文件或联想/高通专有固件，所需固件均从你自己的平板提取并在本地组装。
- **遇到脚本报错怎么查？**  
  所有脚本报错都自带排错提示，也可以直接对照 [常见报错与排错指南](docs/TROUBLESHOOTING.md) 定位解决，或提 [Issue](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues) 一起交流。

---

## 开发者资料与致谢

- 深入开发、板级硬件参数与自动化门禁请看：[首次安装指南](docs/FIRST_INSTALL.md) · [开发者文档](docs/DEVELOPERS.zh.md) · [安全红线](SECURITY.md) · [排错指南](docs/TROUBLESHOOTING.md) · [USB 调试手册](docs/USB_HOST_DEBUG_SPEC.md)
- 特别感谢上游项目 **[yzddmr6/onepluspad-2pro-macos](https://github.com/yzddmr6/onepluspad-2pro-macos)** 以及 UniXNU / Snapdragon SM8750 开源社区的贡献。
- 本仓库原创代码、脚本、工具与补丁采用 **BSD-2-Clause-Patent** 协议开源，详见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)。
