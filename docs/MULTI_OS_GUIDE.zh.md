<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->

# 联想拯救者 Y700 四代（`TB322FC` / `elden`）多系统共存安装中文教程

[返回中文首页](../README.md) · [首次单系统安装指南](FIRST_INSTALL.md) · [英文多系统架构规范](MULTI_OS_COEXISTENCE_SPEC.md) · [排错与黑匣子日志](TROUBLESHOOTING.md) · [安全红线](../SECURITY.md)

> **当前状态诚实说明**：
> - **多系统引导、图形选单与工具链已完整打通**：
>   - 开机图形选单（`UniXNU.efi`）已适配 Y700 四代原生 `1904×3040` 竖屏 GOP，通过软件 90° 横屏旋转呈现 **3040×1904 暗色中英双语卡片选单**（最多支持 6 个 OS 卡片），并支持零专有固件合规的运行时触控加载（将本机 `novatek_ts_csot_3k_fw.bin` 放到 `/EFI/UniXNU/touch.bin` 即可直接触控点选，未放时自动无缝退回音量键+电源键操作）。
>   - 系统内一键切换：macOS 侧 [EldenStatus](../tools/EldenStatus) 菜单栏已内置「多系统切换」面板（通过 `ErhaiBootMailbox` IOKit 直连，**免 `sudo` 密码**，一键预约下次重启进入 Android / Linux / 启动菜单并支持随时取消）。
>   - 离线与机内安装方案：[`elden.py`](../elden.py)（电脑端一键向导）、`scripts/elden_multiboot.py`、`scripts/multiboot/` 与机内触控安装器 `elden-installer-gki-v4.img`（`scripts/installer/elden_on_device_engine.py`）均已打通 **Android（ZUXOS）+ macOS 27.3 + Mainline Linux（`elden-linux`）** 任意组合、**自定义分区比例**、**零专有固件 Linux 预构建包自动下载与本机固件注入（含 `boot-switch` 健康打卡）**、256GB / 512GB / 1TB、A/B 槽、免解 BL 绿锁（单 `boot_a` Stage 0 挂载）及共享 exFAT 分区。
  - **新手推荐入口**：Windows/Mac/Linux 通用请用 `python3 elden.py tablet-installer`（6 秒刷入机内 3K 触控安装器，免手动提固件、触控 `-16G/+16G` 自定义比例一键装三系统）；Mac/Linux 用户也可直接跑 `python3 elden.py` 选三系统自动打包 `linux_rootfs.sparse` 一并刷入。
> - **实机验证边界**：单系统 macOS 已通过实机长期验证；多系统工具链、3K 旋转选单与 `EldenStatus` 一键切换已通过全部主机 C（ASan/UBSan）、Swift 与 Python 单元测试及 `doctor` 红线门禁，**多系统完整真机刷写切换仍建议动手前务必做好第 1 步的原厂三件套双份备份**。

---

## 0. 先选好你的多系统组合与空间分配

**缩小安卓分区前，请把照片、文件和应用数据备份到电脑。** 缩容后首次进入安卓前，需在 Recovery 执行 `Format data`，这会清空安卓个人数据。原厂引导和分区表备份只用于恢复启动和分区布局。

原厂保护分区 `sda1..sda15`（`LBA 6..5,972,391`，约 22.8 GiB）**100% 保持原样绝不触碰**。剩余可用空间约为 **449.75 GiB（512GB 版）** 或 **211.41 GiB（256GB 版）**：

| 预设名（`--preset`） | 包含系统 | 锁 BL 绿锁 | 512GB 推荐分配 | 256GB 推荐分配 |
| --- | --- | :---: | --- | --- |
| `android-macos` | Android + macOS（最稳双系统） | ✅ | 128G 安卓 + 1G ESP + 8M NVRAM + ~320G macOS | 64G 安卓 + 1G ESP + 8M NVRAM + ~146G macOS |
| `android-linux-macos` | Android + Linux + macOS（全能三系统） | ✅ | 128G 安卓 + 96G Linux + ~224G macOS | 64G 安卓 + 56G Linux + ~90G macOS |
| `linux-macos` | Linux + macOS（留 1G 安卓占位） | ✅ | 1G 占位 + 96G Linux + ~351G macOS | 1G 占位 + 56G Linux + ~153G macOS |
| `android-linux` | Android + Linux | ✅ | 128G 安卓 + ~320G Linux | 64G 安卓 + ~146G Linux |

- 如需在 Android / macOS / Linux 之间互传文件，可追加 `--shared-gib 32` 切出一个独立的跨系统 `shared_data`（exFAT）分区。**注意（Pitfall #115 / Issue #31）**：`shared_data` 必须使用 `0FC63DAF-8483-4772-8E79-3D69D8477DE4`（Linux Filesystem Data，新版脚本已默认修正），**严禁在 LUN0 上创建任何 `0700` Microsoft Basic Data（`EBD0A0A2-B9E5-4433-87C0-68B6B72699C7`）分区**，否则会与 LUN4 `modem_a` 的唯一 `0700` 冲突，导致原厂 `uefi_a` 的 `SPSSDxe.efi` 加载失败并在切回安卓时触发 `188101c.remoteproc-spss` CrashDump！
- 实验性 iPadOS（`--allow-experimental`）与研究占位 Windows ARM64（`--allow-research`，目前因无 ACPI UEFI 和 SM8750 移动驱动尚不可日常使用）详见英文架构文档 [MULTI_OS_COEXISTENCE_SPEC.md](MULTI_OS_COEXISTENCE_SPEC.md)。

---

## 1. 必做第一步：9008 只读备份与版本体检

按 [FIRST_INSTALL.md §1](FIRST_INSTALL.md#1-9008-只读备份与本机版本矩阵判定必做第一步) 进 9008（关机后**只按住音量加**插长边 USB-C 口），只读备份并留存**两份**原厂文件：
- LUN0：`gpt_main0.bin`（`0/0+6`，24,576 B）、`gpt_backup0.bin`
- LUN4：`boot_a.img`（若当前在 B 槽则备份 `boot_b.img` 与 `gpt_main4.bin`）、`vbmeta_a.img`
- 固件提取源：`vendor_a.img`、`modem_a.img`（按 [FIRST_INSTALL.md §2](FIRST_INSTALL.md#2-提取本机专有固件并核对-sha-256-指纹) 提取 10 个本机固件到 `<本地固件目录>`）

先做只读体检：

```bash
python3 scripts/elden-sign-boot.py inspect <原厂boot_a.img>
python3 scripts/elden_multiboot.py plan --gpt-main <原厂gpt_main0.bin> --inspect-only
python3 scripts/check_firmware_pins.py --fw-root <本地固件目录> --require-video --require-audio
```

> **`.259` / `.358` 锁 BL 用户前置说明**：如果 `inspect` 显示 `pubkey_sha1` 是联想 OEM 密钥（`8fcb864f...`），请先按 [FIRST_INSTALL.md §1.3](FIRST_INSTALL.md#13-关于-259--358-用户的两条路线对比) 用 `scripts/elden_resign_testkey_chain.py` 完成 Stage A（LUN4 三分区 testkey 重签并验证原厂安卓绿锁开机），然后再继续下面步骤。

---

## 2. 规划多系统分区并获取准确的 macOS 容量参数

下面以最常用的 **Android + macOS 双系统**（512GB 留 128G 安卓）为例；若是三系统把 `--preset android-macos` 换成 `--preset android-linux-macos --linux-gib 96`，若在 B 槽额外加 `--slot b --gpt4 <原厂gpt_main4.bin>`：

```bash
python3 scripts/elden_multiboot.py plan \
  --preset android-macos \
  --gpt-main <原厂gpt_main0.bin> \
  --android-gib 128 \
  --shared-gib 32 \
  --out-dir /tmp/elden-mb-plan
```

命令会打印出完整的 LUN0 分区表，并生成 `/tmp/elden-mb-plan/layout_summary.json`。记下终端里 `macos` 那一行输出的两个关键数字（也可用下面一行直接读出）：

```bash
python3 -c '
import json
lay = json.load(open("/tmp/elden-mb-plan/layout_summary.json"))
m = lay["by_name"]["macos"]
print("MACOS_DISK_SIZE_MIB =", m["macos_disk_size_mib"])
print("MACOS_PART_SECTORS  =", m["num_sectors"])
'
```

> 切勿手动拍脑袋填 `--disk-size-mib`！必须使用上面打印的 `MACOS_DISK_SIZE_MIB`（已自动扣除 UniXNU `SHNGDATA` 持久化 store 的头块与位图扇区，避免 Pitfall #74 拒挂系统盘）。

---

## 3. 组装对应容量的 macOS `disk.img` 与 `BOOT.BIN`

拿着第 2 步算出的 `MACOS_DISK_SIZE_MIB`，用预编译组装脚本（Mac 走路线 A1，Linux / WSL2-KVM 走路线 A2）生成缩容后的 macOS 系统盘与 `BOOT.BIN`。推荐顺手传入 `--user` / `--password` 或 `--recipe` 自定义开机账号密码（不再沿用上游默认 `erhai`/`yzddmr6`）：

```bash
# Mac 用户（Linux/WSL2-KVM 用户把 elden-assemble-macos.py 换成 elden-assemble-linux.py 即可）：
sudo python3 scripts/elden-assemble-macos.py \
  --prebuilt <下载的elden-prebuilt目录> \
  --upstream <打完v1.0.0补丁的onepluspad-2pro-macos目录> \
  --fw-dir <本地10个TB322FC固件目录> \
  --work /tmp/elden-mb-macos \
  --disk-size-mib <第2步的MACOS_DISK_SIZE_MIB> \
  --user <你的用户名> \
  --password <你的开机密码>
```

完成后确认以下两个文件已生成：
- `/tmp/elden-mb-macos/volumes/disk.img`
- `/tmp/elden-mb-macos/release/BOOT.BIN`
- `/tmp/elden-mb-macos/out/UniXNU.efi`

---

## 4. 把 `disk.img` 封装为多系统尺寸的 `SHNGDATA` `disk.sparse` + `disk-header.sparse`

⚠️ **关键衔接点**：单独开一个临时目录 `/tmp/elden-mb-sparse` 运行 `scripts/prepare_stage2b.py`，**不要**直接输出到下一步的多系统 `stage` 目录（否则会覆盖多系统专属的 `esp.fat`）：

```bash
python3 scripts/prepare_stage2b.py \
  --work-dir /tmp/elden-mb-sparse \
  --profile gpu_touch_wifi_usb_v017_dpuflip \
  --boot-bin /tmp/elden-mb-macos/release/BOOT.BIN \
  --unixnu-efi /tmp/elden-mb-macos/out/UniXNU.efi \
  --disk-img /tmp/elden-mb-macos/volumes/disk.img \
  --partition-sectors <第2步的MACOS_PART_SECTORS>
```

这一步会生成经 `verify_release.py` 硬门禁校验的 `/tmp/elden-mb-sparse/disk.sparse`、`disk-header.sparse` 和本机独立硬件身份 `/tmp/elden-mb-sparse/IDENTITY.BIN`。

---

## 5. 一键打包多系统全家桶（GPT + Stage 0 `boot_a` + 多系统 `esp.fat` + `macos_nvram.img`）

现在用 `scripts/elden_multiboot.py stage` 把原厂 `boot_a.img`、预编译引导包 `elden-prebuilt-boot.tar.zst`（含 `stage0.bin` / `esp-shim.bin` / `erhai-esp.fd` / `UniXNU.efi` / `Ext4Dxe.efi`）、第 3 步的 `BOOT.BIN` 和第 4 步的 `IDENTITY.BIN` 组装成最终刷机包：

```bash
# 路线 1（锁 BL 绿锁）：提供 --avb-key <AOSP_testkey_rsa4096.pem>
# 路线 2（已解锁 BL）：把 --avb-key ... 替换为 --unsigned-avb
# 注意：--preset、--android-gib、--linux-gib、--shared-gib 必须与第 2 步完全一致！
python3 scripts/elden_multiboot.py stage \
  --preset android-macos \
  --gpt-main <原厂gpt_main0.bin> \
  --prebuilt-boot <下载的elden-prebuilt目录>/elden-prebuilt-boot.tar.zst \
  --android-boot <原厂boot_a.img> \
  --avb-key <AOSP_testkey_rsa4096.pem> \
  --android-gib 128 \
  --shared-gib 32 \
  --boot-bin /tmp/elden-mb-macos/release/BOOT.BIN \
  --identity-bin /tmp/elden-mb-sparse/IDENTITY.BIN \
  --touch-fw <本地固件目录>/novatek_ts_csot_3k_fw.bin \
  --lang zh \
  --rotation 270 \
  --build-esp-fat \
  --out-dir /tmp/elden-multiboot-bundle

# 说明：`--rotation 270`（或在 `unixnu.toml` 的 `[ui]` 中写入 `rotation = 270`）用于将 3K 触控选单画面与触控同时翻转 180°（默认 `90` 保持兼容）。
# 把第 4 步封装好的 macOS 系统盘 sparse 文件放进同一个刷机目录：
cp /tmp/elden-mb-sparse/disk.sparse /tmp/elden-mb-sparse/disk-header.sparse /tmp/elden-multiboot-bundle/
```

---

## 6. 刷前体检、`qdl -n` 空跑与单会话一次性刷写

旧刷机包也要用新版 `doctor` 重新检查。部分 Windows QFIL / `fh_loader` 会写错大空洞之后的数据。若出现 `oversized DONT_CARE`，回到第 4 步用原 `disk.img` 重新打包，按第 5 步替换两个 sparse 文件后再检查。

```bash
# 1. 多系统安全红线体检（必须 0 errors）：
python3 scripts/elden_multiboot.py doctor --bundle /tmp/elden-multiboot-bundle --require-user-payloads
python3 scripts/elden_multiboot.py inspect-boot /tmp/elden-multiboot-bundle/boot-elden-multiboot-signed.img

# 2. 确认电量 >= 50%、直连电脑主板原生 USB 口（禁用 Hub），先跑 qdl -n 空跑校验：
cd /tmp/elden-multiboot-bundle
qdl -n -s ufs <prog_firehose_ddr.elf> flash_gpt0_multiboot.xml flash_stage2b_multiboot.xml

# 3. 单条命令同一次 9008 会话连续刷完 GPT + 四件套（严禁拆成两条不带 -R 的 qdl，避免 Pitfall #78）：
qdl -s ufs <prog_firehose_ddr.elf> flash_gpt0_multiboot.xml flash_stage2b_multiboot.xml
```

> 写入 `disk.sparse`（约 22 GB）耗时约 20 分钟，请勿触碰数据线。

---

## 7. 各系统首次初始化（务必按此顺序）

### 7.1 Android 侧：缩容后格式化 `userdata` 一次
- 如果已经进了安卓，且 `df -h /data` 仍显示旧容量，请先把个人数据备份到电脑，再进 Recovery 格式化。即使已用空间低于新容量，文件系统仍可能访问分区范围外的块。
- 由于原厂加密的 `sda16`（`userdata`）尾部被缩容，**首次切回 Android 前必须进一次 Android Recovery 执行 `Format data / Wipe userdata`**，让文件级加密（FBE）尾元数据对齐新的 `sda16` 结束扇区。
- 不同 ZUXOS/Android 版本的原厂 Recovery 菜单名称与清除范围略有差异：例如在 Android 17 `ZUXOS 2.5.10.038` 上执行恢复出厂设置时，原厂 Recovery 屏幕实测会同时格式化 `/data`（`sda16`）与 **`/metadata`（`sda13`）** 并重置 `memtag`（Issue #87）。请务必区分**本项目刷写脚本红线禁写 `sda1..sda15`** 与**原厂 Recovery 自身执行的清数据操作**，不可据此假设 `sda13` 内容不变。不过原厂 Recovery 的 `Format data` / `Wipe data/factory reset` 不会改动 LUN0 分区表，也不会动到 `sda17`（`macos_esp`）、`sda18`（`macos_nvram`）、`macos`、`linux_rootfs` 或 LUN4 `boot_a`。
- 切回安卓后按正常首次开机走完 ZUXOS 向导即可，后续即可随时和 macOS / Linux 互切。

### 7.2 macOS 侧：首次开机与配套工具安装
- 刷完重启后，UniXNU 启动菜单会自动弹出（或按默认倒计时进入 macOS）。
- 进桌面后，按需运行统一安装脚本安装配套小工具：
  ```bash
  bash tools/install_elden_toolkit.sh
  ```

### 7.3 Mainline Linux 侧（仅三系统 / 含 Linux 组合需要）
1. **格式化与解包 rootfs**：在 Linux 主机、已启动的 macOS/Linux 或 Recovery 中，把 `linux_rootfs` 格式化为 ext4（`mkfs.ext4 -L linux_rootfs /dev/disk/by-partlabel/linux_rootfs`），解包 `elden-linux`（Debian/Ubuntu/Phosh arm64）根文件系统，并把本机提取的 `adsp`/`cdsp`/`peach`/`bt`/`vpu35`/`novatek` 固件放入 `/lib/firmware`。
2. **写入 UniXNU 要求的 4 个内核文件**（缺任意一个 UniXNU 都会自动隐藏 Linux 菜单项）：
   ```bash
   sudo bash /tmp/elden-multiboot-bundle/linux_kit/elden-linux-prepare-boot.sh \
     <带CONFIG_EFI_STUB的Image> <initrd.img> <sm8750-lenovo-elden.dtb>
   ```
   > 注意：在 UEFI 引导下 `efifb` 会先占 `/dev/dri/card0`，因此 `drm/msm` 是 **`/dev/dri/card1`**。
3. **安装 Boot Guard 健康打卡服务**（必做！否则连续启动 Linux 2 次后 `macos_nvram` 会暂停自动启动 Linux）：
   - 在 Linux 上把上游 `tools/boot-switch/boot-switch.c` 编译为 `aarch64` 并安装到 `/usr/local/bin/boot-switch`；
   - 运行 `sudo bash /tmp/elden-multiboot-bundle/linux_kit/install-linux-boot-guard.sh` 启用 `elden-linux-boot-healthy.service`。

---

## 8. 日常系统切换与 1 分钟无损还原原厂安卓

### 8.1 怎么切换系统？
- **插线关机充电**：配套更新 `boot_a` 中的 Stage 0 和 ESP 上的 `UniXNU.efi`。Stage 0 从 `/chosen/bootargs` 和 GKI v4 的 `#BOOTCONFIG` 识别启动模式，恢复模式优先。装有 Android 时由 Android 接管离线充电。
  - **仅装 macOS**：用 `scripts/elden_multiboot.py hook-boot`（省略 `--android`）或上游 `tools/boot-hook.py --no-android` 将 `have_android=0` 的 Stage 0 封装到 `boot_a`，才能启用 UniXNU 的 `ChargerWait` 等待页。`elden-assemble-*.py` 直接生成的裸单系统镜像没有 Stage 0 交接记录，插线关机仍会直接启动 macOS。
  - **等待页操作**：短按电源键启动默认系统，按音量键进入菜单。有触控时轻点可唤醒提示。拔线后仍等待按键。
- **3K 图形化开机选单（触控 + 按键双支持）**：
  - 开机自动弹出 `3040×1904` 暗色中英双语大卡片菜单（也可在开机瞬间按住音量键强制呼出）。
  - 若打包时传入了 `--touch-fw`（本机触控固件已安装到 `/EFI/UniXNU/touch.bin`），**直接轻点卡片选中、再点一次启动**，右上角/底部胶囊支持中英文切换、重启、关机与 Fastboot；未放触控固件时自动使用 **音量加/减选择、电源键确认**。
  - **可选极简黑白主题（`theme = "minimal"`）**：在 `unixnu.toml` 的 `[ui]` 下设置 `theme = "minimal"`（可用 `invert = false` 白底黑字或 `invert = true` 黑底白字，同时兼容 `rotation = 90 | 270`），或生成菜单时传入 `--theme minimal [--invert] [--rotation 270] [--include-edl]`，即可切换为左对齐极简黑白 3K 触控界面，并支持点按右上角齿轮进入机内设置页修改默认启动系统、等待时间（3/5/8/10/15 秒）与白黑配色并经 TOML 校验后持久化写回 `unixnu.toml`（保留既有 `rotation` 等字段）。
- **macOS 菜单栏免密一键切换（推荐）**：
  - 打开菜单栏 **EldenStatus** 弹窗底部的「**多系统切换**」区域，直接点选 **Android** / **Linux** / **启动菜单**（无需终端、无需 `sudo` 密码），弹窗可选择「立即重启」「稍后重启」或随时点击「取消切换」。
- **命令行一键指定下次启动目标**（macOS 镜像内置 `/usr/local/bin/boot-switch`，Linux 侧按 7.3 安装后同样可用）：
  ```bash
  sudo boot-switch next android   # 下次重启直接进原厂安卓
  sudo boot-switch next macos     # 下次重启进 macOS
  sudo boot-switch next linux     # 下次重启进 Linux
  sudo boot-switch next menu      # 下次重启强制停留启动菜单（用于选 iPadOS / Windows 实验项等）
  ```
- **修改默认启动项**：也可离线更新 `unixnu.toml`：`python3 scripts/elden_multiboot.py menu set-default <esp/EFI/UniXNU/unixnu.toml> macos`。

---

## 9. 扩展研究：iPadOS 与 Windows 11 ARM64 槽位现状与实验路径

如果你想在同一块 512GB UFS 上预留 **iPadOS** 或 **Windows 11 ARM64** 实验槽位，可在第 2/5 步使用 `--preset android-linux-macos-ipados --allow-experimental` 或 `--preset all-5os-lab --allow-experimental --allow-research`（`UniXNU.efi` 3K 卡片菜单现已扩展至最多 6 张 OS 卡片，5 系统也能同屏显示）：

1. **iPadOS（`UniXNU_elden` · Tier 2 实验级，支持免解 BL 绿锁链式启动）**
   - **已验证实机进展**：基于 `UniXNU_elden`（v91，iPadOS 17.7.11 `21H461`）已在 TB322FC 上跑通自有源码构建链与 GUI 启动（软件上滑打开 Settings、帧缓冲 WC 优化 716→134 ms）。
   - **隔离共存方式**：`elden_multiboot.py stage` 会自动划出独立 `ipados` APFS 分区，并在 ESP 生成 `/EFI/IPADOS/README_IPADOS_STAGE.md` 和 `/EFI/IPADOS/unixnu-ipados.toml.example`，主菜单通过 `type = "efi"` 链式拉起 `/EFI/IPADOS/UniXNU-iPadOS.efi`，与 macOS 的 `/EFI/DARWIN/BOOT.BIN` 完全物理隔离、互不污染。
   - **当前仍未日用化的缺口**：真手指触控验收、GPU GUI 显示发布、带衰减保护的 AW88461 扬声器、持久 Data 分区标签动态绑定与深睡休眠（`s2idle`）仍在研发推进中。
2. **Windows 11 ARM64（`WOA` · Tier 3 研发占位，当前不可日用）**
   - **四道实测硬阻塞**：
     1. 当前 `erhai-esp.fd` 为精简启动体积显式注释掉了 `AcpiTableDxe.inf` / `AcpiPlatformDxe.inf` / `AcpiTables.inf`（`uefi-erhai.patch:1300-1302`），而 Windows 内核强制要求 UEFI ACPI（`FADT`/`MADT`/`GTDT`/`DSDT`），不能像 Linux 那样靠设备树（DTB）启动；
     2. 骁龙 8 至尊版移动端（`SM8750`）目前没有公开的 Windows **PEP 电源引擎驱动**（缺少会触发空闲看门狗重启）、**Adreno 830 移动版 WDDM 显卡驱动**，以及 Gunyah EL2 下的 UFS+SMMU、NT36536 触控、WCN7851 Wi-Fi 与 AW88461 音频驱动；
     3. 社区 SM8750 WOA 移植（`Project-Silicium` / `Mu-Aloha` / `SunUEFI`）目前仅停留在早期 WinPE / 启动调研阶段；
     4. **与原厂安卓 SPSS 互斥（Pitfall #115 / Issue #31）**：Windows 分区标准类型 GUID `0700`（`EBD0A0A2-...`）会与 LUN4 活动槽 `modem_a` 的全局唯一 `0700` 冲突，导致原厂 `SPSSDxe.efi` / `PILDxe.efi`（要求全盘仅 1 个 `0700`）失败并在原厂安卓开机时触发 `188101c.remoteproc-spss` CrashDump。需要保留原厂安卓时请勿启用 `all-5os-lab`。
   - **实验与实用建议**：`all-5os-lab` 预设已为你预留 16 MiB `windows_msr` + NTFS `windows` 分区及 `/EFI/Microsoft/Boot/bootmgfw.efi` 链式菜单入口（未来只需将独立开启了 `AcpiTableDxe` 的 SM8750 Project Mu UEFI 链式接入即可实验）；**当下要在平板上运行 Windows 软件/游戏，优先推荐 macOS 侧 CrossOver / Wine / GPTK，或 Linux 侧 FEX/Box64 + Proton + Freedreno/Turnip Vulkan**。

### 8.2 不想折腾了：1 分钟无损恢复原厂单系统安卓

```bash
# （可选）从 Stage 0 混合 boot_a 里逐字节还原出原始安卓内核核对：
python3 scripts/elden_multiboot.py unhook-boot \
  /tmp/elden-multiboot-bundle/boot-elden-multiboot-signed.img \
  -o /tmp/restored-android-Image

# 9008 一键写回原厂 boot_a + 原厂完整分区表：
scripts/restore_android_boot.sh \
  --boot-img <原厂boot_a.img> \
  --restore-gpt <原厂gpt_main0.bin> \
  --gpt-backup <原厂gpt_backup0.bin>
```
恢复后进安卓 Recovery 执行一次 `Format data`，即可恢复满容量单系统原厂安卓。
