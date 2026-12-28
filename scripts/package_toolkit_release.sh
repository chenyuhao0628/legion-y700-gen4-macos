#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build & package a zero-proprietary-firmware companion toolkit & read-only
# self-check bundle for Lenovo Legion Y700 Gen 4 (TB322FC / elden).
#
# Usage:
#   bash scripts/package_toolkit_release.sh [--version <tag>] [--out <dir>] [--skip-build]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
VERSION="v0.17.0-elden-toolkit5.5"
OUT_DIR="$REPO_ROOT/.build/release"
SKIP_BUILD=0

while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION="$2"; shift 2 ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    -h|--help)
      sed -n '2,7p' "$0"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

PKG_NAME="legion-y700-gen4-macos-toolkit-${VERSION}-macos-arm64"
STAGE_PARENT="$(mktemp -d "${TMPDIR:-/tmp}/elden-release-XXXXXX")"
STAGE="$STAGE_PARENT/$PKG_NAME"
trap 'rm -rf "$STAGE_PARENT"' EXIT

mkdir -p "$OUT_DIR" \
  "$STAGE/tools/EldenOta" "$STAGE/tools/EldenStatus" "$STAGE/tools/EldenUnlock" "$STAGE/tools/EldenPowerKeySleep" \
  "$STAGE/scripts/builder" "$STAGE/scripts/installer" "$STAGE/scripts/multiboot" \
  "$STAGE/config" "$STAGE/boards/elden" "$STAGE/patches" "$STAGE/docs" "$STAGE/templates"

if [ "$SKIP_BUILD" -eq 0 ]; then
  if [ "$(uname -s)" != "Darwin" ]; then
    echo "ERROR: Building macOS arm64 companion binaries requires macOS (or pass --skip-build for scripts-only dry-run)." >&2
    exit 1
  fi
  echo "==> [1/4] Building all 6 arm64 companion tools..."
  bash "$REPO_ROOT/tools/EldenHaptics/build_elden_haptic.sh" --out "$STAGE/tools/EldenHaptics"
  bash "$REPO_ROOT/tools/EldenOta/build_elden_ota.sh" --out "$STAGE/tools/EldenOta"
  bash "$REPO_ROOT/tools/EldenStatus/build_elden_status.sh" --out "$STAGE/tools/EldenStatus"
  bash "$REPO_ROOT/tools/EldenKeyboard/build_elden_keyboard.sh" --out "$STAGE/tools/EldenKeyboard"
  bash "$REPO_ROOT/tools/EldenUnlock/build_elden_unlock.sh" --out "$STAGE/tools/EldenUnlock"
  bash "$REPO_ROOT/tools/EldenPowerKeySleep/build_elden_powerkey_sleep.sh" --out "$STAGE/tools/EldenPowerKeySleep"
  # Remove build intermediates (.o, test binaries, dSYM) before packaging
  rm -rf \
    "$STAGE/tools/EldenUnlock/"*.o \
    "$STAGE/tools/EldenUnlock/test_elden_unlock_core" \
    "$STAGE/tools/EldenUnlock/test_elden_unlock_core.dSYM" \
    "$STAGE/tools/EldenUnlock/test_admin_mechanism" \
    "$STAGE/tools/EldenUnlock/test_admin_mechanism.dSYM" \
    "$STAGE/tools/EldenUnlock/test_display_state" \
    "$STAGE/tools/EldenUnlock/test_display_state.dSYM" \
    "$STAGE/tools/EldenUnlock/test_admin_policy" \
    "$STAGE/tools/EldenUnlock/test_admin_policy.dSYM" \
    "$STAGE/tools/EldenUnlock/test_settings_session" \
    "$STAGE/tools/EldenUnlock/test_settings_session.dSYM"
fi

echo "==> [2/4] Copying companion LaunchDaemon/Agent plists, read-only diagnostics, board & subsystem patches..."
cp "$REPO_ROOT/tools/install_elden_toolkit.sh" "$STAGE/tools/"
cp "$REPO_ROOT/tools/EldenOta/org.elden.boot-healthy.plist" "$STAGE/tools/EldenOta/"
cp "$REPO_ROOT/tools/EldenStatus/org.elden.refreshd.plist" "$STAGE/tools/EldenStatus/"
cp "$REPO_ROOT/tools/EldenUnlock/org.elden.unlockd.plist" "$STAGE/tools/EldenUnlock/"
cp "$REPO_ROOT/tools/EldenUnlock/restore_authdb.sh" "$STAGE/tools/EldenUnlock/"
cp "$REPO_ROOT/tools/EldenPowerKeySleep/org.elden.powerkey-sleep.plist" "$STAGE/tools/EldenPowerKeySleep/"
cp "$REPO_ROOT/tools/EldenPowerKeySleep/install_powerkey_sleep.sh" "$STAGE/tools/EldenPowerKeySleep/"

for sc in \
  check_firmware_pins.py \
  collect_blackbox_logs.sh \
  elden-assemble-linux.py \
  elden-assemble-macos.py \
  elden-installer-prep.py \
  elden-sign-boot.py \
  elden_avb_downgrade_diag.py \
  elden_gpt_carve.py \
  elden_identity.py \
  elden_multiboot.py \
  elden_powerkey_sleep.c \
  elden_resign_testkey_chain.py \
  elden_sensor_pack.py \
  prepare_stage2b.py \
  patch_invariants.py \
  verify_release.py \
  split_elden_patch.py \
  tablet_selfcheck.py \
  restore_android_boot.sh
do
  cp "$REPO_ROOT/scripts/$sc" "$STAGE/scripts/"
done
cp "$REPO_ROOT/scripts/builder/elden-compile-driver.sh" "$STAGE/scripts/builder/"
cp "$REPO_ROOT/scripts/builder/elden-pack-boot.sh" "$STAGE/scripts/builder/"
cp "$REPO_ROOT/scripts/builder/elden-pack-prebuilt.py" "$STAGE/scripts/builder/"
cp "$REPO_ROOT/scripts/installer/"*.py "$STAGE/scripts/installer/"
cp "$REPO_ROOT/scripts/multiboot/"*.py "$STAGE/scripts/multiboot/"

cp "$REPO_ROOT/config/elden_config.toml" "$STAGE/config/"
cp -R "$REPO_ROOT/boards/elden/"* "$STAGE/boards/elden/"
cp -R "$REPO_ROOT/patches/v0.17.0-elden" "$STAGE/patches/"
cp "$REPO_ROOT/docs/FIRST_INSTALL.md" "$STAGE/docs/"
cp "$REPO_ROOT/docs/MULTI_OS_GUIDE.zh.md" "$STAGE/docs/"
cp "$REPO_ROOT/docs/MULTI_OS_COEXISTENCE_SPEC.md" "$STAGE/docs/"
cp "$REPO_ROOT/docs/PREBUILT_AND_INSTALLER_SPEC.md" "$STAGE/docs/"
cp "$REPO_ROOT/docs/TROUBLESHOOTING.md" "$STAGE/docs/"
cp "$REPO_ROOT/docs/USB_HOST_DEBUG_SPEC.md" "$STAGE/docs/"
cp "$REPO_ROOT/templates/recipe.example.toml" "$STAGE/templates/"
cp "$REPO_ROOT/LICENSE" "$REPO_ROOT/NOTICE" "$REPO_ROOT/SECURITY.md" "$STAGE/"

cat > "$STAGE/README-TOOLKIT.md" <<EOF
# Legion Y700 Gen 4 (TB322FC / elden) 配套工具包 / Companion Toolkit (${VERSION})

> **零专有文件声明 / Zero Proprietary Binaries**：本压缩包仅包含 \`BSD-2-Clause-Patent\` 开源协议的 macOS arm64 配套工具、只读刷前体检脚本、板级配置与基于上游 \`onepluspad-2pro-macos\` \`v0.17.0\` (\`8ba1bacd\`) 的纯文本补丁集；**不含**任何苹果 macOS 系统镜像或联想/高通专有固件。
>
> This archive ships **ONLY** open-source (\`BSD-2-Clause-Patent\`) macOS arm64 utilities, read-only pre-flight scripts, board metadata, and pure-text patches on top of upstream \`v0.17.0\` (\`8ba1bacd\`). It contains **NO** Apple macOS binaries, **NO** Lenovo/Qualcomm firmware blobs, and **NO** Firehose programmers.

---

## 中文快速指南

### 1. 包含的 6 套预编译 macOS arm64 配套工具（\`tools/\`，不强行预装在系统镜像中）
解压后直接运行统一交互脚本按需选装、卸载或管理自启：
\`\`\`bash
bash tools/install_elden_toolkit.sh                  # 中文交互式菜单
bash tools/install_elden_toolkit.sh --status         # 查看安装层级与自启状态
bash tools/install_elden_toolkit.sh --install status,keyboard,powerkey,ota
\`\`\`
- \`tools/EldenStatus/EldenStatus.app\`（应用级，默认不自启）+ \`elden-refreshd\`（系统级 LaunchDaemon，默认自启）：菜单栏控制中心（60–165Hz 自适应刷新率、80%/40–60%/旁路充放保护、固件限充检测与一键解除、四档手电筒、旋转锁、PD/PPS 双口功率与温控实时显示）
- \`tools/EldenKeyboard/EldenKeyboard.app\`（应用级，默认不自启）：8.8 寸屏专用 6 行液态玻璃浮动软键盘（内核虚拟 HID，免辅助功能弹窗）
- \`tools/EldenOta/elden-ota\`（系统级 CLI）+ \`org.elden.boot-healthy.plist\`（登录一次性打卡，非常驻）：免 9008 机内 \`BOOT.BIN\` 原子级更新与 \`BOOT.PREV.BIN\` 自动回滚工具
- \`tools/EldenHaptics/elden-haptic\`（系统级 CLI，无自启）：免 sudo 双线性马达震动反馈命令行工具
- \`tools/EldenUnlock/\`（强系统级锁屏插件，默认不改 AuthorizationDB）：触控 PIN/图案锁屏插件 + 1 秒还原脚本 \`restore_authdb.sh\`
- \`tools/EldenPowerKeySleep/elden-powerkey-sleep\`（系统级 LaunchDaemon，默认自启）+ \`install_powerkey_sleep.sh\`：电源键息屏/瞬时锁屏守护进程（解决 \`disablesleep 1\` 或外接 USB 扩展坞抑制深睡时的电源键息屏问题）
- \`scripts/collect_blackbox_logs.sh\`：黑匣子日志一键采集与脱敏脚本（读取 \`machdep.sm8750_last_reset\` / \`last_panic\` / \`last_console\` 三大硬件黑匣子 + \`dmesg\` + 硬件遥测）
- \`scripts/elden_sensor_pack.py\`：TB322FC 传感器配置包（\`EFI/DARWIN/erhai-sensors.pack\`）生成与校验脚本（从本机 \`vendor_a\` 与可选 \`persist\` 打包，解决首次装机后自动旋转与自动亮度不工作）
- \`templates/recipe.example.toml\`：自定义开机用户名/密码与纯净原生引导（\`--clean-setup\`）配置模板
- \`docs/FIRST_INSTALL.md\`：从零构建与 9008 首次安装完整手册（含 GKI v4 签包、\`.259/.358\` 免降级 LUN4 重签 \`elden_resign_testkey_chain.py\`、\`elden_gpt_carve.py\` 分区雕刻与 \`prepare_stage2b.py\` 刷机产物打包）
- \`docs/MULTI_OS_GUIDE.zh.md\` + \`docs/MULTI_OS_COEXISTENCE_SPEC.md\` + \`scripts/elden_multiboot.py\`：中文多系统安装教程、架构规范与工具包（支持 Android / macOS / Mainline Linux Tier 1 组合及实验性 iPadOS / WOA 规划、LUN0 4K GPT 规划、\`unixnu.toml\` 菜单、单 \`boot_a\` Stage 0 挂载与无损还原）
- \`docs/PREBUILT_AND_INSTALLER_SPEC.md\` + \`scripts/elden-installer-prep.py\` + \`scripts/installer/\`：方案 A 零 Linux 预编译组装与方案 B 机内离线/在线安装器编排工具
- \`docs/TROUBLESHOOTING.md\`：刷前诊断（含 \`elden_avb_downgrade_diag.py\` AVB/ABL/MBN 离线体检）、锁屏睡眠排障、AVB \`rollback_index\`（Android 15/16）、固件指纹与分区 QDL 报错速查排障手册
- \`docs/USB_HOST_DEBUG_SPEC.md\`：平板 USB-C 主机/设备调试手册（Android \`adb/fastboot/9008\`、iPhone \`usbmuxd\`、串口开发板与 \`en1\` CDC-NCM 互连）

### 2. 刷机前只读体检（12+256 / 16+512、多版 ZUXOS 通用）
先备份原厂 \`boot_a.img\`（或当前激活的 \`boot_b.img\`）与分区表，再运行（不同 ZUXOS 版本会自动按联想证书链核验；报错处理见 \`docs/TROUBLESHOOTING.md\`）：
\`\`\`bash
python3 scripts/elden-sign-boot.py inspect <原厂boot镜像>
python3 scripts/elden-sign-boot.py verify <原厂boot镜像>
python3 scripts/check_firmware_pins.py --fw-root <本机提取的固件目录> --require-video --require-audio
\`\`\`

### 3. 应用 \`v0.17.0-elden\` 子系统补丁集
\`\`\`bash
git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git && cd onepluspad-2pro-macos
git checkout 8ba1bacd
git apply <本工具包目录>/patches/v0.17.0-elden/*.patch
cp -r <本工具包目录>/boards/elden boards/
\`\`\`

---

## English Quick Guide

### 1. Included Pre-Built macOS arm64 Utilities (\`tools/\`)
- \`tools/EldenStatus/EldenStatus.app\` + \`elden-refreshd\`: Menu bar control center (60–165 Hz adaptive refresh, 80%/40–60%/bypass charge limits, firmware charge-limit detection & one-click unlock, 4-level rear torch, rotation lock, live PD/PPS dual-port power & thermal telemetry)
- \`tools/EldenKeyboard/EldenKeyboard.app\`: 6-row Liquid Glass floating keyboard via Kernel Virtual HID (zero TCC prompts)
- \`tools/EldenOta/elden-ota\` + \`org.elden.boot-healthy.plist\`: Atomic on-device \`BOOT.BIN\` updater & UEFI \`BOOT.PREV.BIN\` auto-rollback helper
- \`tools/EldenHaptics/elden-haptic\`: Zero-sudo dual AW86937 linear haptics CLI
- \`tools/EldenUnlock/\`: PIN/pattern touch lockscreen AuthorizationPlugin + 1-second \`restore_authdb.sh\` recovery
- \`tools/EldenPowerKeySleep/elden-powerkey-sleep\` + \`install_powerkey_sleep.sh\`: Power-key display-sleep & instant-lock daemon (restores physical power-key screen-off when \`disablesleep 1\` or USB Host/DP dock sleep hold is active)
- \`docs/FIRST_INSTALL.md\`: End-to-end first-time EDL 9008 install & reproducible stage2b packaging guide (including \`elden_sensor_pack.py\` for auto-rotation & ALS, GKI v4 boot signing, \`.259/.358\` LUN4 zero-downgrade \`elden_resign_testkey_chain.py\`, \`elden_gpt_carve.py\`, and \`prepare_stage2b.py\`)
- \`docs/MULTI_OS_COEXISTENCE_SPEC.md\` + \`scripts/elden_multiboot.py\`: Multi-OS coexistence spec & CLI toolkit (Android / macOS / Mainline Linux Tier 1 presets plus opt-in experimental iPadOS / WOA planning, 4K LUN0 GPT planner, \`unixnu.toml\` menu builder, single-\`boot_a\` Stage 0 hook/unhook, and offline \`doctor\`)
- \`docs/PREBUILT_AND_INSTALLER_SPEC.md\` + \`scripts/elden-installer-prep.py\` + \`scripts/installer/\`: Plan A zero-Linux prebuilt assembly and Plan B on-device installer orchestration helpers
- \`docs/TROUBLESHOOTING.md\`: Troubleshooting guide for sleep/lockscreen debugging, offline AVB/ABL/MBN diagnostics (\`elden_avb_downgrade_diag.py\`), AVB \`rollback_index\` (Android 15/16), firmware pins, and QDL/partition errors
- \`docs/USB_HOST_DEBUG_SPEC.md\`: Tablet-as-USB-Debugger guide (Android \`adb/fastboot/9008\`, iPhone \`usbmuxd\`, USB-UART boards, and \`en1\` CDC-NCM PC debugging)

### 2. Read-Only Pre-Flight Check (12+256 / 16+512, Multi-ZUXOS)
Back up your stock \`boot_a.img\` (or active \`boot_b.img\`) and partition table first, then run (unlisted Lenovo ZUXOS batches are verified automatically via the Lenovo certificate chain; see \`docs/TROUBLESHOOTING.md\` if any check flags an issue):
\`\`\`bash
python3 scripts/elden-sign-boot.py inspect <your-stock-boot-img>
python3 scripts/elden-sign-boot.py verify <your-stock-boot-img>
python3 scripts/check_firmware_pins.py --fw-root <your-extracted-fw-dir> --require-video --require-audio
\`\`\`

### 3. Apply the \`v0.17.0-elden\` Patch Series
\`\`\`bash
git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git && cd onepluspad-2pro-macos
git checkout 8ba1bacd
git apply <this-bundle>/patches/v0.17.0-elden/*.patch
cp -r <this-bundle>/boards/elden boards/
\`\`\`
EOF

echo "==> [3/4] Running strict zero-proprietary-firmware & privacy audit on staged bundle..."
BAD_FILES=$(find "$STAGE" -type f | grep -iE '\.(img|sparse|dmg|pkg|ipsw|bin|mbn|elf|fw|fat|fd|dtb|dtbo|raw|zst|pem|key)$|BOOT\.BIN' || true)
if [ -n "$BAD_FILES" ]; then
  echo "ERROR: Forbidden binary/proprietary files found in release stage:" >&2
  echo "$BAD_FILES" >&2
  exit 1
fi
PRIV_HITS=$(python3 - "$STAGE" <<'PY'
import re, sys
from pathlib import Path
stage = Path(sys.argv[1])
pat = re.compile(r"/Users/(?!Shared\b)[A-Za-z0-9._-]+|192\.168\.\d+\.\d+")
hits = []
for sub in ("scripts", "config", "boards", "patches", "docs"):
    root = stage / sub
    if not root.exists():
        continue
    for p in root.rglob("*"):
        if not p.is_file():
            continue
        txt = p.read_text(encoding="utf-8", errors="ignore")
        for m in pat.finditer(txt):
            # Ignore example RFC1918 docs in README/comments only if needed; keep strict here
            hits.append(f"{p.relative_to(stage)}: {m.group(0)}")
if hits:
    print("\n".join(hits[:20]))
PY
)
if [ -n "$PRIV_HITS" ]; then
  echo "ERROR: Private path/IP leaked into release stage:" >&2
  echo "$PRIV_HITS" >&2
  exit 1
fi
echo "PASS: zero proprietary binaries and zero private identifiers in stage."

echo "==> [4/4] Creating tar.gz archive & SHA256SUMS.txt..."
ARCHIVE="$OUT_DIR/${PKG_NAME}.tar.gz"
COPYFILE_DISABLE=1 tar -czf "$ARCHIVE" -C "$STAGE_PARENT" "$PKG_NAME"
(
  cd "$OUT_DIR"
  shasum -a 256 "${PKG_NAME}.tar.gz" > SHA256SUMS.txt
)

PATCH_FILE_COUNT="$(grep -c '^diff --git ' "$STAGE"/patches/v0.17.0-elden/*.patch | awk -F: '{s+=$2} END{print s}')"

cat > "$OUT_DIR/RELEASE_NOTES.md" <<EOF
## 联想拯救者 Y700 四代（TB322FC）macOS 配套工具包 — \`${VERSION}\`

> **实机验证版本编号**：**\`9ad51f6b\`**（33 项实机检测与多轮物理休眠唤醒震动恢复全部通过，已完成完整图形、触控、Wi-Fi、声音、休眠与充电验证）。
> **合规说明**：本工具包与预编译组件仅包含开源工具、安全检查脚本与文本补丁，**不含**任何苹果系统镜像或联想/高通专有固件，均由用户在自己设备上本地提取或下载。

---

### 本次更新重点（通俗说明）

- **紧急修好 v5.0 / v5.1 / v5.2 首次装机刷入启动分区后直接进 Qualcomm CrashDump（无法看到启动界面）**：
  - 此前 v5.0–v5.2 预编译引导包里的启动垫片在打包时误将引导固件大小记成了 4 KB（实际应为 2.78 MB），导致新装机平板开机后只拷贝了前 4 KB 就跳转执行，256GB / 512GB / 1TB 机型在首次验证启动分区时都会立刻触发 CrashDump（此前老用户因为沿用旧启动分区未触发）；
  - 现已用完整 2.78 MB 引导固件重新编译修复（与实机长期验证通过的引导垫片逐字节一致），并在打包、签名与刷前自检全部加入自动拦截检查，杜绝此类截断引导文件再次流出。受影响的新装机用户只需重新下载新版引导预编译包（约 283 KB）重新生成并刷入启动分区即可，无需重下 29 GB 苹果系统缓存。
- **包含 v5.2 触控多版本修复（含 ZUXOS \`1.1.11.073\`）**：
  - 以前触控驱动把 \`1.5.10.096\` 原厂触控固件的内部校验码与分段长度写死在程序里，且只认这一版触控固件；导致停在 \`1.1.11.073\` 等其他 ZUXOS 版本的平板虽然能顺利进桌面，但触控芯片验签通不过、手指点屏幕完全没反应；
  - 现已改为自动读取每个联想原厂触控固件自带的头部校验信息与分段表，并在装机自检和内核里全面放行 \`073\`、\`096\` 以及未来任意版本联想原厂触控固件（同时依然严格拦截一加平板触控固件，防刷错）。遇到触控失效的用户只需用新版预编译内核包重新生成启动文件并更新启动分区，无需重刷整个 macOS 系统盘。
- **包含 v5.1 全部首次装机与显示修复**：
  - **首次装机黑屏无法挂载系统盘（256GB / 512GB 通用）**：自动预留启动存储头与位图空间（512GB 用 \`458472 MiB\`、256GB 用 \`214415 MiB\`），按标准持久化格式封装并在刷机前强制校验；
  - **源码编译启动固件出现噪点横带与条纹花屏滚代码**：补齐 Y700 四代专属 \`1904×3040\` 启动屏幕适配并自动拦截错误分辨率的引导文件。
- **延续 v5.0 全部核心能力**：
  - 升级到最新版图形渲染引擎，桌面动画与视频播放更稳、更流畅；
  - 60 / 90 / 120 / 144 / 165 Hz 刷新率切换更顺滑，修复了息屏唤醒后屏幕亮度偶尔慢半拍、背光不同步的问题；
  - 恢复了双 USB-C 口快充功率与温控实时显示，高负载长时间使用不花屏、不卡死。
- **不再挑剔平板当前的安卓系统版本与硬件配置**：
  - 装机、升级和刷前自检工具**不再死卡少数几个 ZUXOS 版本号**——以后哪怕平板升级了新版联想官方系统，只要是从自己 Y700 四代提取的正版联想固件，工具都会自动识别放行，不用再等作者手动登记版本（同时依然会严格拦截一加等非本机固件，防止刷错）；
  - 全面兼容 **12+256 / 16+512** 不同容量与自定义分区大小、**A 槽 / B 槽** 不同启动槽位，以及 **锁 BL（绿锁）与已解锁 BL** 两种装机路线，首次从头装机和后续还原安卓都不再被硬编码报错拦住。
- **装机与日常使用更省心**：
  - 同步提供免 Linux 电脑、在 Mac 上就能直接组装的预编译组件，以及机内直接安装与多系统共存（安卓 / macOS / Linux 自由切换）工具；
  - 继续严格保护原厂底层的 15 个关键分区，并支持随时无损还原回原厂安卓系统。

### 往期已包含的重要修复回顾

- **修好不同显示缩放下的高速滑动撕裂 / 画面分裂**：以前在系统设置里调成非默认缩放比例（如 150%、175%、225%）后，快速滚动网页或应用窗口时画面会上下错位分裂；现已全部改走硬件缩放，全缩放档位 × 60–165 Hz 滑动都不再撕裂。
- **修好鼠标指针残影与双光标问题**：以前在 60 / 90 Hz 下快速移动鼠标、划过窗口边缘或切换文字输入光标时，屏幕上偶尔会留下半截旧指针或双光标重影；现已彻底消除。
- **修好锁屏休眠自动重启、插充电器睡不深与电源键息屏**：
  - 修复了锁屏或合盖几秒后偶发闪屏重启的问题；
  - 修复了插着普通 PD 快充头无法进入深度休眠省电的问题；
  - 修复了外接蓝牙键盘或 USB 扩展坞时的休眠冲突；
  - 内置电源键息屏小工具：就算手动关闭了系统休眠或接了扩展坞，短按电源键也能立刻熄屏并锁屏。
- **修好首次装机反复退回 Fastboot 或黑屏重启**：修复了部分高版本系统首次刷机后进不去启动界面或开机黑屏循环的问题，并提供免降级整个安卓系统的安全重签方案。
- **修好空密码解锁与存储卡热插拔异常**：修复了系统空密码登录弹窗偶发校验失败，以及外接 TF 存储卡弹出或休眠唤醒后认不出来的问题。

### 压缩包内包含什么
- **6 款开箱即用的平板配套软件**：
  - **状态栏控制中心（EldenStatus）**：一键切 60–165 Hz 刷新率、80% / 40–60% / 旁路充电保护、一键解除固件限充、四档手电筒、旋转锁、快充功率与温度监控；
  - **浮动软键盘（EldenKeyboard）**：专为 8.8 寸屏设计的 6 行悬浮键盘，无弹窗权限打扰；
  - **免电脑机内更新工具（EldenOta）**：在平板 macOS 里直接更新内核/驱动，更新失败自动回滚到上一个可用版本；
  - **双马达震动工具（EldenHaptics）**：免管理员密码触发双线性马达触感反馈；
  - **触控锁屏插件（EldenUnlock）**：支持 PIN 码与图案触控解锁，附带 1 秒还原脚本；
  - **电源键息屏小工具（EldenPowerKeySleep）**：防休眠或接扩展坞时保持电源键正常熄屏锁屏。
- **完整中文教程与安全脚本**：涵盖首次从头装机手册、多系统共存手册、常见问题排障指南、刷前只读体检脚本与一键还原安卓脚本，以及全套 ${PATCH_FILE_COUNT} 个改动文件的纯文本补丁包。

---

## Lenovo Legion Y700 Gen 4 (TB322FC) macOS Companion Toolkit — \`${VERSION}\`

> **Hardware-verified build**: **\`9ad51f6b\`** (33/33 live device checks + multi-cycle physical sleep/wake haptics recovery passed across graphics, touch, Wi-Fi, audio, sleep, and charging).
> **Compliance Notice**: This toolkit and prebuilt bundle contain only open-source utilities, safety-check scripts, and text patches. **No** Apple macOS images or Lenovo/Qualcomm proprietary firmware are included.

---

### What's New (Plain-Language Summary)

- **Critical Fix for Immediate Qualcomm CrashDump on Fresh v5.0 / v5.1 / v5.2 Installs**:
  - The prebuilt boot shim shipped in v5.0–v5.2 mistakenly recorded the embedded boot firmware length as 4 KB instead of the full 2.78 MB, so fresh installs (256GB / 512GB / 1TB) copied only the first 4 KB before jumping into UEFI and immediately hit Qualcomm CrashDump (existing users who kept their earlier boot partition were unaffected);
  - Rebuilt the boot shim against the full 2.78 MB boot firmware (byte-for-byte identical to the hardware-verified boot shim) and added strict automatic guards across packaging, signing, and pre-flash verification. Affected first-time installers only need to download the ~283 KB updated boot prebuilt archive and regenerate/re-sign the boot partition — no need to re-download the 29 GB Apple installer cache.
- **Includes v5.2 Multi-ZUXOS Touchscreen Fix (Including \`1.1.11.073\`)**:
  - Previously, the touch driver hardcoded the internal section sizes, checksums, and file fingerprint from ZUXOS \`1.5.10.096\`, so tablets running \`1.1.11.073\` (or other ZUXOS builds with a different touch firmware revision) booted cleanly to the macOS desktop yet left the touchscreen completely unresponsive because the touch controller rejected the mismatched checksum;
  - The touch driver now dynamically reads the section layout and checksums directly from the firmware header itself and supports \`073\`, \`096\`, and future genuine Lenovo Y700 Gen 4 touch firmware revisions automatically (while still strictly blocking OnePlus touch firmware). Affected users only need to rebuild and update the boot partition with the new prebuilt kernel archive — no need to re-flash the macOS system disk.
- **Includes All v5.1 First-Install & Early-Boot Display Fixes**:
  - **First-install black screen unable to mount the system disk (256GB & 512GB)**: automatically reserves persistent storage header and bitmap space (\`458472 MiB\` on 512GB, \`214415 MiB\` on 256GB), wraps the system disk in the proper persistent storage format, and verifies it before flashing;
  - **Horizontal noise bands & garbled striped boot text on source-built boot firmware**: includes the Y700 Gen 4 \`1904×3040\` early boot display patch and automatic pre-flash checks blocking wrong-resolution boot firmware.
- **Includes All v5.0 Highlights**:
  - Upgraded to the latest graphics engine for smoother desktop animations and hardware video playback;
  - Improved 60 / 90 / 120 / 144 / 165 Hz refresh-rate switching and fixed the occasional screen backlight lag or mismatch after waking from sleep;
  - Restored live dual USB-C fast-charging power and temperature readings, with rock-solid stability under sustained load.
- **Works Out of the Box Across Different ZUXOS Versions & Tablet Configurations**:
  - Installation, update, and pre-flight checks **no longer block users just because their tablet is on a newer or different Lenovo ZUXOS version** — genuine Lenovo firmware extracted from your own Y700 Gen 4 is recognized automatically without waiting for manual hash updates (while wrong-device OnePlus firmware is still strictly blocked);
  - Full out-of-the-box support for both **12+256 and 16+512** models, custom partition layouts, active **Slot A or Slot B**, and both **Locked Bootloader (Green Boot)** and **Unlocked Bootloader** setups.
- **Easier First-Time Setup & Daily Use**:
  - Ships updated zero-Linux prebuilt components for direct macOS assembly, plus on-device installer and multi-OS coexistence (Android / macOS / Linux) tools;
  - Preserves strict protection over all 15 factory system partitions and supports one-command lossless restore back to stock Android.

### Key Fixes Included from Previous Releases

- **Fixed Screen Splitting When Scrolling at Non-Default Display Scaling**: Scrolling web pages or app windows quickly at scaled resolutions (150%, 175%, 225%, etc.) previously caused horizontal splits; hardware scaling now works cleanly across all display scales from 60 to 165 Hz.
- **Fixed Mouse Cursor Ghosting & Double Cursors**: Eliminated leftover cursor fragments and double pointers when moving rapidly across windows or text fields at 60 / 90 Hz.
- **Fixed Lock-Screen Sleep Reboots, Charging Deep Sleep & Power-Key Screen Off**:
  - Fixed unexpected screen flashes and reboots a few seconds after locking the tablet or letting it sleep;
  - Fixed regular USB-C PD wall chargers preventing deep power-saving sleep;
  - Fixed sleep conflicts when Bluetooth keyboards or USB-C hubs/docks are connected;
  - Included the Power-Key Sleep helper so pressing the physical power button still turns off the screen and locks immediately even when system sleep is disabled or a dock is attached.
- **Fixed First-Install Fastboot Loops & Black-Screen Bootloops**: Fixed boot-image packaging and wrong-board boot issues that caused first-time installs on newer stock systems to loop back to Fastboot or reboot on a black screen, and added a zero-downgrade install option for newer Android 16 ZUXOS builds.
- **Fixed Empty-Password Login & MicroSD Re-Detection**: Fixed empty-password unlock prompt failures and microSD card ejection/wake re-detection issues.

### What's Inside
- **6 Ready-to-Use macOS Companion Apps & Tools**:
  - **EldenStatus**: Menu bar control center for 60–165 Hz refresh rate, 80% / 40–60% / bypass battery protection, one-click firmware charge-limit unlock, 4-level flashlight, rotation lock, and live charging/thermal stats;
  - **EldenKeyboard**: 6-row floating soft keyboard tailored for the 8.8-inch display with zero accessibility permission popups;
  - **EldenOta**: Update macOS boot files directly on the tablet without a PC, with automatic rollback to the previous working version if anything goes wrong;
  - **EldenHaptics**: Dual linear-motor haptic feedback helper;
  - **EldenUnlock**: Touch-friendly PIN and pattern lock-screen plugin with a 1-second restore script;
  - **EldenPowerKeySleep**: Keeps physical power-button screen-off and instant lock working while docked or with sleep disabled.
- **Full Guides, Safety Scripts & Text Patches**: First-install guide, multi-OS guide, troubleshooting guide, read-only pre-flight checks, stock Android restore helper, and the complete ${PATCH_FILE_COUNT}-file open-source patch series.

### Call for 12+256 Feedback / 征集 12+256 实测反馈 ([Issue #1](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/1))
If you own a **TB322FC 12GB+256GB** (or a newer ZUXOS release) and want to share your read-only pre-flight report, please post the sanitized output on [Issue #1](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/1).

### Checksums (\`SHA-256\`)
\`\`\`text
$(cat "$OUT_DIR/SHA256SUMS.txt")
\`\`\`
EOF

ls -lh "$ARCHIVE" "$OUT_DIR/SHA256SUMS.txt" "$OUT_DIR/RELEASE_NOTES.md"
echo "PASS ✅ Packaged $ARCHIVE"
