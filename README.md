<div align="center">

# 联想拯救者 Y700 四代 · 原生 macOS

**把满血桌面级 macOS 27.3 装进 8.8 英寸掌机平板**

不是虚拟机，不是远程桌面，也不是模拟器——原生 macOS 27.3 直接运行在联想拯救者 Y700 四代（`TB322FC` · 骁龙 8 至尊版）的硬件上。

**免解 Bootloader · 保留原厂绿锁 · 多版 ZUXOS 自动兼容 · 随时一键无损回原厂安卓**

[English](README.en.md) · [核心亮点](#为什么装它) · [功能支持一览](#支持状态分模块完整展示) · [配套工具](#好用的配套小工具) · [快速上手](#怎么上手) · [首次安装](docs/FIRST_INSTALL.md) · [多系统教程](docs/MULTI_OS_GUIDE.zh.md) · [其他代数](#其他代数支持说明) · [任务看板](https://github.com/users/chenyuhao0628/projects/1) · [Releases](https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases) · [排错与黑匣子](docs/TROUBLESHOOTING.md) · [交流群：1139398175](#社区交流与反馈)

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
  <sub><b>系统设置 → 关于本机（实机直出）</b>：Lenovo Legion Y700 Gen 4 · Snapdragon 8 Elite · macOS 27.3 · 最新正式版 <code>v1.0.6-elden</code>（实机基线 <code>b80c3c3f</code>）</sub>
</p>

</div>

---

## 为什么装它？

- **原生运行，真桌面级性能**：macOS 内核直驱骁龙 8 至尊版 8 核与 Adreno 830 Metal 4，写代码、跑应用、看 4K 视频都流畅。
- **多容量多版本兼容，保留绿锁**：自动识别 **12+256 / 16+512 / 16+1TB**、**A/B 槽**与多版 ZUXOS，可免解 BL 留绿锁，随时一键无损回原厂安卓。
- **出门掌持，回家一线双屏**：8.8 寸 3K 165Hz 屏，支持 5 档刷新率与 250% 缩放对齐、固定刷新率同步；长边 Type-C 一线 2K 双屏扩展，不支持分辨率自动回退防卡死。
- **不带键鼠也顺手**：多点直触、液态玻璃 6 行软键盘（连实体键盘自动隐藏，适配浏览器/Electron/Spotlight）、AP501U 压感笔、触控 PIN 锁屏、双摄、双扬、双麦、双线性马达与手电筒。
- **16 秒开机，息屏后台与深睡兼得**：息屏/锁屏/休眠独立可配（按电池/插电分别设电源键动作、音频/大文件传输息屏保活、快速回亮与自动息屏触控解锁），支持双口 68W 快充与 80%/旁路供电。
- **免折腾组装，机内安全升级**：提供免 Linux 本地组装预编译套装与多系统共存方案；装好后平板内一键安全更新，失败自动回滚。

---

## 支持状态（分模块完整展示）

✅ 可用　🟡 部分支持 / 持续完善　❌ 暂不支持

### 系统与性能

| 状态 | 模块 | 实际体验与说明 |
| :---: | --- | --- |
| ✅ | **macOS 系统** | 原生运行 macOS 27.3（26C62），约 16 秒冷开机直接进桌面，支持原生 arm64 与自签名应用 |
| ✅ | **处理器与内存** | 骁龙 8 至尊版 8 核全开；12 GB / 16 GB 内存开机动态识别、全量可用 |
| ✅ | **内置高速存储** | UFS 4.1 满速读写，数据持久保存；支持 12+256 / 16+512 / 16+1TB 及自定义分区大小 |
| ✅ | **多系统与 A/B 槽** | 可与 Android / Mainline Linux 多系统共存切换；全面兼容平板当前激活的 A 槽或 B 槽 |
| ✅ | **免解 BL 与无损还原** | 支持免解 Bootloader 保留原厂绿锁（`.259`/`.358` 支持免降级重签），也支持已解锁 BL；随时一键无损回原厂安卓 |
| ✅ | **机内安全更新** | 装好后日常升级直接在平板内完成，免连电脑进 9008，更新失败自动回滚到上一个可用版本 |
| ✅ | **独立身份与 AirDrop** | 每台平板独立硬件身份，支持与附近 Mac / iPhone 双向 AirDrop 收发文件（需设为「所有人」） |
| ❌ | **系统限制** | 暂不支持 macOS 系统在线升级、FileVault 全盘加密与 x86 应用（仅支持 arm64） |

### 显示与输入

| 状态 | 模块 | 实际体验与说明 |
| :---: | --- | --- |
| ✅ | **3K 165Hz 内屏** | 原生 `3040×1904` 16:10 视网膜屏，**系统设置原生切换 60 / 90 / 120 / 144 / 165Hz**，全缩放档位（含 250% HiDPI）硬件缩放不撕裂、固定刷新率持久同步、光标无残影 |
| ✅ | **Metal 4 图形加速** | Adreno 830 原生 **Metal 4** 硬件加速与着色器预热保护，桌面动画与图形/视频应用流畅稳定 |
| ✅ | **亮度、夜览与旋屏** | 原生亮度调节、自动亮度、独立内屏黑屏防黑死保护、硬件夜览、智能省电降帧与四向自动旋屏（触控联动） |
| ✅ | **触控屏与软键盘** | 原生多点直触、防误触与极速唤醒；配 **EldenKeyboard `v3.4`** 6 行液态玻璃浮动软键盘，连实体键盘自动隐藏，支持浏览器/Electron/Spotlight 输入框焦点 |
| ✅ | **压感手写笔** | 支持联想 **AP501U** 主动笔（免蓝牙直连，支持压感与倾角） |
| ✅ | **外接 2K 显示器** | 长边 Type-C 一线直连显示器或扩展坞，即插即用 2K 60Hz 双屏扩展与外屏音频；修改不支持分辨率自动回退防卡死，内屏触控绑定自动跳过外接屏 |

### 网络与外设

| 状态 | 模块 | 实际体验与说明 |
| :---: | --- | --- |
| ✅ | **Wi-Fi 6** | 通过系统菜单连接 5 GHz 开放 / WPA2 / WPA3 网络，高速稳定，休眠唤醒自动重连 |
| ✅ | **蓝牙 6** | 支持经典蓝牙与低功耗蓝牙，稳定配对耳机、键盘、鼠标等外设，重启保留配对 |
| ✅ | **USB-C 扩展坞与调试** | 长边口支持扩展坞、键鼠、U 盘、有线网卡及 USB 主机调试；长边接纯视频线时自动将短边口切为 USB 主机，短边口并支持与长边快充共存的 USB 2.0 外设 |
| 🟡 | **内置 microSD 读卡器** | 两套 dpuflip 配置默认开启读写（`elden-sdhc=2`）。v0.17.0 仅在一张 exFAT 卡上验证过小文件读写，v1.0.0 仍待实测，仍有[写入丢失风险](config/roadmap.toml)。请先备份，换卡前安全弹出。如需只读，将所用[构建配置](config/elden_config.toml)里的参数改为 `elden-sdhc=1`，重新构建、安装并重启。 |

### 电源与休眠

| 状态 | 模块 | 实际体验与说明 |
| :---: | --- | --- |
| ✅ | **电池与 68W 双口快充** | 实时电量、双口快充功率与温度监控；双口单插均支持 68W 快充（约 50W 入电池）；注：长边连电脑时受 ADSP 长边优先策略限制短边不取电（[说明](docs/TROUBLESHOOTING.md#dual-usbc-charging)） |
| ✅ | **护电池与旁路供电** | 菜单栏一键切换 **80% 限充 / 40–60% 护电池 / 旁路供电**，支持检测并一键解除固件限充 |
| ✅ | **息屏、锁屏与深度休眠** | 息屏/锁屏/休眠独立可配（电池与插电各自设置电源键行为、定时休眠、快速回亮与自动息屏触控解锁）；息屏时支持音频与大文件传输后台保活，整夜深睡掉电约 3% |
| ✅ | **低电量模式与温控** | 原生低电量模式与硬件温度实时监测，高负载过热自动保护 |

### 影音、相机与触感

| 状态 | 模块 | 实际体验与说明 |
| :---: | --- | --- |
| ✅ | **双扬声器与双麦克风** | 双扬声器立体声外放 + 双麦克风录音，唤醒后自动恢复正常出声 |
| ✅ | **4K 视频硬件编解码** | 内置 4K 10-bit HEVC 等硬件解码与硬件编码，本地与网页看 4K 视频、拖动进度条顺滑不卡顿 |
| ✅ | **前后双摄像头** | 前置 8MP + 后置 12.5MP 均接入为系统摄像头，FaceTime / 浏览器直接可用，后摄支持自动对焦与色彩校准 |
| ✅ | **双线性马达与手电筒** | 双 X 轴线性马达震动反馈，菜单栏一键开启四档亮度后置手电筒 |

---

## 好用的配套小工具

已装 macOS 的用户从 [最新发布页](https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases/latest) 下载 **EldenToolbox** 独立压缩包，解压后打开「组件与自启」→「一键对齐」，再按提示检查系统更新。新装用户可以直接打开内置工具箱，按需安装以下组件。

「更新下载源」可选官网镜像或 GitHub。

- **EldenStatus**（[tools/EldenStatus](tools/EldenStatus)）：菜单栏控制中心——一键切 60–165Hz 刷新率、电池/插电独立息屏与休眠策略、触控板模式、80%/旁路充电保护、解除固件限充、四档手电筒、旋转锁、双口功率温控及默认关闭的实验性 NPU 开关。
- **EldenPower**（[tools/EldenPower](tools/EldenPower)）：独立功耗与频率调校工具——自定义 CPU 两簇上限/定频、GPU 上限与 Boost 策略，可接管并替代 `elden-refreshd` 的功耗控制。
- **EldenKeyboard `v3.4`**（[tools/EldenKeyboard](tools/EldenKeyboard)）：专为 8.8 寸屏设计的 6 行液态玻璃软键盘，连实体键盘自动隐藏，兼容 Chrome/Edge/Electron/Spotlight。
- **EldenOta**（[tools/EldenOta](tools/EldenOta)）：机内一键安全更新与自动回滚工具，日常升级不用再进 9008。
- **EldenPowerKeySleep**（[tools/EldenPowerKeySleep](tools/EldenPowerKeySleep)）：电源键一键息屏与瞬时锁屏小工具，开启防休眠或接扩展坞时按电源键也能立刻关屏锁屏。
- **EldenUnlock**（[tools/EldenUnlock](tools/EldenUnlock)）& **EldenHaptics**（[tools/EldenHaptics](tools/EldenHaptics)）：大按钮触控 PIN/图案锁屏与双线性马达震动工具。

源码版键盘与 [EldenVoice](tools/EldenVoice) 支持 [TinyASR 离线语音](tools/TinyASR)。

---

## 开始前需要准备什么？

- 一台 **联想拯救者 Y700 四代（`TB322FC`）** 与一根支持数据传输的 USB-C 线；
- 一台电脑（**Mac 或 Linux / WSL2(KVM) 均可直接用预编译套装本地组装，免 Docker / Xcode / KDK 与源码编译**；Windows 也可配合 WSL2(KVM) / 云 Linux 或后续机内安装器完成）；
- **关于容量、槽位与系统版本（已去硬编码）**：
  - **12+256 / 16+512 / 16+1TB 与 A/B 槽通用**：前 15 个保护分区一致，首次安装用 `scripts/elden_gpt_carve.py` 自动切分；B 槽传入 `--slot b --gpt4 <原厂gpt_main4.bin>` 即可。
  - **多版 ZUXOS 自动识别**：本机正版联想固件自动按证书链放行；`.259`/`.358` 等高版本优先推荐免降级 LUN4 重签方案（见 [首次安装指南](docs/FIRST_INSTALL.md) 与 [排错指南](docs/TROUBLESHOOTING.md#avb-rollback-index)），亦支持已解锁 BL。
- 动手前备份本机原厂 `boot_a`（或 `boot_b`）、`vbmeta_a` 和分区表，刷写时保持电量 ≥ 50%；脚本写盘前会自动拦截危险操作，严防误碰原厂保护分区。

---

## 怎么上手？

### 方式一（推荐 · 图形化向导）：双击一步一步完成

- **全平台图形向导**：Mac 双击 **[`Elden一键向导.command`](Elden一键向导.command)**、Windows 双击 **[`Elden一键向导.bat`](Elden一键向导.bat)**、Linux 运行 `python3 elden_gui.py`（加 `--cli` 切终端版）。已内置公开 AOSP 绿锁密钥免下载，支持实时 9008 检测、文件弹窗选路径、滑块调单/双/三系统比例、加速源测速与一键还原。
- **零门槛装机路线**：在图形向导第 1 步直接选**「平板 3K 触控安装器（6 秒刷入）」**（Win/Mac/Linux 通用，免装 WSL2 与手动提固件），刷入后在平板屏幕选单/双/三系统并调比例、连 Wi-Fi 全自动装齐！

### 方式二：交给 AI 助手带你完成

在用 **Claude Code / Cursor / Codex / Antigravity / Gemini CLI**？把 **[AI 执行与排障手册](docs/AI_AGENT_PLAYBOOK.md)** 和下面这段话发给它：

```text
请按 https://github.com/chenyuhao0628/legion-y700-gen4-macos 的 docs/AI_AGENT_PLAYBOOK.md 帮我的 Y700 四代（TB322FC / elden）安装或更新原生 macOS（v1.0.6-elden / b80c3c3f）。
先做只读体检与 9008 备份，确认容量/内存、A/B 槽、BL 状态与单/多系统需求，优先用根目录 python3 elden.py 向导完成干跑校验与安全刷写（严守 sda1..sda15 禁写红线）。
```

### 方式三：自己动手（预编译组装 / 源码构建命令行）

> **首次从原厂安卓装机必读**：原厂 LUN0 只有 `sda1..sda16`，**切勿在未切分分区前直接跑 `scripts/flash_esp.sh`**！首次分区雕刻（`scripts/elden_gpt_carve.py`）与 Stage 2B 打包（`scripts/prepare_stage2b.py`）请按 **[首次安装完整指南 `docs/FIRST_INSTALL.md`](docs/FIRST_INSTALL.md)** 操作；下方第 3 步适用于已完成首次分区后的更新。

<details>
<summary><b>展开手动组装 / 源码构建、刷写与一键还原原厂安卓命令</b></summary>

1. **只读体检本机备份与提取的固件**（从本机 `vendor_a`/`modem_a` 提取，不同 ZUXOS 版本自动按联想证书链核验）：
   ```bash
   python3 scripts/elden-sign-boot.py inspect <原厂boot镜像>
   python3 scripts/check_firmware_pins.py --fw-root <本地固件目录> --require-video --require-audio
   ```
2. **构建/组装 `BOOT.BIN`（三选一）**：
   - **路线 A1（Mac · 用 Releases `v1.0.6-elden` 预编译包免 Linux/Docker/Xcode/KDK 本地组装）**：
     ```bash
     git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git && cd onepluspad-2pro-macos
     git checkout 4c19514fc7847b5dd0d81e6828c0347e28923fb3 && git apply <本仓库>/patches/v1.0.0-elden/*.patch && cp -r <本仓库>/boards/elden boards/
     # 1TB 用 --disk-size-mib 946609，512GB 用 458472，256GB 用 214415（以 elden_gpt_carve.py 输出为准；12GB 内存可加 --gpu-ws-reserve-mib 1024）
     sudo python3 <本仓库>/scripts/elden-assemble-macos.py \
       --prebuilt <预编译包目录> --upstream . --fw-dir <本地固件目录> --work /tmp/elden-work --disk-size-mib 458472
     ```
   - **路线 A2（Linux / WSL2-KVM · 用 Releases `v1.0.6-elden` 预编译包免 Docker/Xcode/KDK/源码编译本地组装）**：
     ```bash
     sudo apt install -y qemu-system-x86 busybox-static cpio build-essential git zstd liblzfse1 python3-cryptography mtools dosfstools
     python3 <本仓库>/scripts/elden-assemble-linux.py \
       --prebuilt <预编译包目录> --upstream . --fw-dir <本地固件目录> --work /tmp/elden-linux-work --disk-size-mib 458472
     ```
   - **路线 B（Linux / Docker 从源码完整编译，仅二次开发内核/驱动时需要）**：
     ```bash
     git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git && cd onepluspad-2pro-macos
     git checkout 4c19514fc7847b5dd0d81e6828c0347e28923fb3 && git apply <本仓库>/patches/v1.0.0-elden/*.patch && cp -r <本仓库>/boards/elden boards/
     <本仓库>/scripts/builder/elden-pack-boot.sh --profile gpu_touch_wifi_usb_v017_dpuflip --rebuild-project
     ```
3. **自动体检并写入启动分区**（256GB/自定义分区给 `flash_esp.sh` 加 `--custom-gpt`；已装好日常更新直接用 `ota_push.sh` 免 9008）：
   ```bash
   scripts/stage_esp.sh --profile gpu_touch_wifi_usb_v017_dpuflip
   scripts/flash_esp.sh --profile gpu_touch_wifi_usb_v017_dpuflip
   # 已装好后的日常免 9008 机内更新：
   scripts/ota_push.sh --profile gpu_touch_wifi_usb_v017_dpuflip --reboot
   ```
   > 进 9008 方法：长按「电源 + 音量减」彻底关机后，**只按住音量加键**，插上长边 USB-C 数据线 3～5 秒。
4. **随时一键无损还原原厂安卓**（`.096`/`.073`/`.063` 自动识别；B 槽加 `--slot b --gpt4 <原厂gpt_main4.bin>`；`.259`/`.358` OEM 备份加 `--allow-stock-oem`）：
   ```bash
   scripts/restore_android_boot.sh --boot-img <原厂boot镜像> [--restore-gpt <原厂gpt_main0.bin>]
   ```

</details>

---

## 其他代数支持说明

> **跨代红线提醒**：本仓库仅适配 **Y700 四代（`TB322FC` / 骁龙 8 至尊版 `SM8750P`）**。各代硬件与分区表完全不同，**严禁将四代镜像、分区表或刷写脚本直接用于二代、三代或五代设备**。

| 机型代数 | 常见型号（以实机为准） | SoC / GPU | 支持状态 |
| --- | --- | --- | :---: |
| **Y700 二代（2023）** | `TB320FC` | 骁龙 8+ Gen 1（`SM8475`） / Adreno 730 | 🟡 有条件可推进（[TB320FC 档案](docs/cross-gen/TB320FC-gen2.md) · [Issue #7](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/7)） |
| **Y700 三代（2024/2025）** | `TB321FU` | 骁龙 8 Gen 3（`SM8650`） / Adreno 750 | 🔍 征集实机体检（[Issue #7](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/7)） |
| **Y700 四代（2025）** | `TB322FC`（`elden`） | 骁龙 8 至尊版（`SM8750P`） / Adreno 830 | ✅ **已完整支持（本仓库主分支）** |
| **Y700 五代 / 无极（2026）** | `TB323FU` / `TB324ZC` | 第五代骁龙 8 至尊版（`SM8850P`） / Adreno 840(v2) | 🟡 跨代建档对比（[跨代总览](docs/cross-gen/README.md) · [交互页](https://chenyuhao0628.github.io/legion-y700-gen4-macos/cross-gen/)） |

---

## 常见疑问

- **会变砖吗？不想玩了能回原厂安卓吗？**  
  刷写前脚本会自动检查目标扇区和签名，严禁碰原厂保护分区；留好原厂 `boot_a`/`boot_b` 和分区表备份，随时跑一条 `restore_android_boot.sh` 即可无损回到原厂安卓。
- **12+256、B 槽或更新的 ZUXOS 系统能装吗？**  
  都可以。内存开机自动识别，256GB 与自定义空间由脚本自动切分，B 槽传入本机 `gpt_main4.bin` 即可适配；不同 ZUXOS 版本的联想正版固件会自动识别放行，`.259`/`.358` 等高版本可直接走免降级重签方案（详见 [首次安装指南](docs/FIRST_INSTALL.md) 与 [排错指南](docs/TROUBLESHOOTING.md)）。
- **为什么不直接提供打包好的 macOS 系统镜像？**  
  为遵守开源与版权合规，本仓库不分发苹果系统文件或联想/高通专有固件，所需固件均从你自己的平板提取并在本地组装。

---

## 社区交流与反馈

- **QQ 交流群**：**`1139398175`**（欢迎一起交流体验、协助构建与问题排查）
- **Spec 任务看板（欢迎认领或发布任务防撞车）**：[打开任务看板](https://github.com/users/chenyuhao0628/projects/1) · [发布/自认领新任务](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/new?template=spec_task.yml) · [贡献者荣誉墙](CONTRIBUTORS.md)（详见 [贡献指南](CONTRIBUTING.md)）
- **问题反馈 / 机型体检**：欢迎在 [GitHub Issues](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues) 提交报错日志（异常重启/睡死请先在平板跑 `sudo bash scripts/collect_blackbox_logs.sh` 一键取黑匣子日志，详见 [黑匣子排错](docs/TROUBLESHOOTING.md#blackbox-logs)）
- **开发者资料**：[首次安装指南](docs/FIRST_INSTALL.md) · [多系统教程](docs/MULTI_OS_GUIDE.zh.md)（[英文架构](docs/MULTI_OS_COEXISTENCE_SPEC.md)） · [账号配置模板](templates/recipe.example.toml) · [开发者文档](docs/DEVELOPERS.zh.md) · [安全红线](SECURITY.md) · [排错指南](docs/TROUBLESHOOTING.md) · [USB 调试手册](docs/USB_HOST_DEBUG_SPEC.md)
- 特别感谢上游项目 **[yzddmr6/onepluspad-2pro-macos](https://github.com/yzddmr6/onepluspad-2pro-macos)** 以及 UniXNU / Snapdragon SM8750 开源社区。本项目原创代码、工具与补丁采用 **BSD-2-Clause-Patent** 协议开源，详见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)。
