#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build & package a zero-proprietary-firmware companion toolkit & read-only
# self-check bundle for Lenovo Legion Y700 Gen 4 (TB322FC / elden).
#
# Usage:
#   bash scripts/package_toolkit_release.sh [--version <tag>] [--out <dir>] [--skip-build] [--npu]
#                                           [--upstream <dir>] [--face-dir <dir>] [--face-cache <dir>] [--face-python <bin>] [--no-face]
# --npu requires verified pack-npu archives already in --out.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
VERSION="v1.0.5-elden"
OUT_DIR="$REPO_ROOT/.build/release"
SKIP_BUILD=0
NPU=0
UPSTREAM_DIR="${ELDEN_UPSTREAM_DIR:-}"
FACE_DIR=""
FACE_CACHE=""
FACE_PYTHON="${PYTHON:-}"
INCLUDE_FACE=1

while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION="$2"; shift 2 ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --npu) NPU=1; shift ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    --upstream) UPSTREAM_DIR="$2"; shift 2 ;;
    --face-dir) FACE_DIR="$2"; shift 2 ;;
    --face-cache) FACE_CACHE="$2"; shift 2 ;;
    --face-python) FACE_PYTHON="$2"; shift 2 ;;
    --no-face) INCLUDE_FACE=0; shift ;;
    -h|--help)
      sed -n '2,9p' "$0"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

PATCH_BASE=v1.0.0
UPSTREAM_REV=4c19514fc7847b5dd0d81e6828c0347e28923fb3
if [ "$NPU" -eq 1 ]; then
  if [ "$SKIP_BUILD" -eq 1 ]; then
    echo "NPU releases require a built Toolkit" >&2
    exit 2
  fi
  python3 -B "$REPO_ROOT/scripts/builder/elden-pack-prebuilt.py" verify --dist "$OUT_DIR"
  python3 - "$OUT_DIR/prebuilt-manifest.json" <<'PYTHON'
import json, sys
with open(sys.argv[1]) as f:
    manifest = json.load(f)
if (manifest.get("upstream_commit") != "4c19514fc7847b5dd0d81e6828c0347e28923fb3" or
        manifest.get("npu") != {"abi": 1, "default_enabled": False}):
    raise SystemExit("Expected matching pack-npu archives in --out")
PYTHON
  if [ "$VERSION" = "v1.0.5-elden" ]; then VERSION=v1.0.5-elden-toolkit-npu; fi
fi
if [[ "$VERSION" == v0.17.* ]]; then
  if [ "$NPU" -eq 1 ]; then
    echo "NPU releases require a v1 version" >&2
    exit 2
  fi
  PATCH_BASE=v0.17.0
  UPSTREAM_REV=8ba1bacd
elif [[ "$VERSION" != v1.* ]] && [ "$NPU" -eq 1 ]; then
  echo "NPU releases require a v1 version" >&2
  exit 2
fi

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
  echo "==> [1/4] Building all 7 arm64 companion tools..."
  bash "$REPO_ROOT/tools/EldenHaptics/build_elden_haptic.sh" --out "$STAGE/tools/EldenHaptics"
  bash "$REPO_ROOT/tools/EldenOta/build_elden_ota.sh" --out "$STAGE/tools/EldenOta"
  bash "$REPO_ROOT/tools/EldenToolbox/build_elden_toolbox.sh" --out "$STAGE/tools/EldenToolbox"
  bash "$REPO_ROOT/tools/EldenStatus/build_elden_status.sh" --out "$STAGE/tools/EldenStatus"
  bash "$REPO_ROOT/tools/EldenKeyboard/build_elden_keyboard.sh" --out "$STAGE/tools/EldenKeyboard"

  UNLOCK_ARGS=(--out "$STAGE/tools/EldenUnlock")
  if [ "$INCLUDE_FACE" -eq 1 ]; then
    if [ -n "$FACE_DIR" ]; then
      UNLOCK_ARGS+=(--face-dir "$FACE_DIR")
    else
      FACE_UPSTREAM="$UPSTREAM_DIR"
      if [ -z "$FACE_UPSTREAM" ]; then
        FACE_UPSTREAM="$STAGE_PARENT/upstream-patched"
        LOCAL_UPSTREAM="$REPO_ROOT/../refs/onepluspad-2pro-macos"
        if [ -d "$LOCAL_UPSTREAM/.git" ] && git -C "$LOCAL_UPSTREAM" cat-file -e "${UPSTREAM_REV}^{commit}" 2>/dev/null; then
          git clone --quiet --local "$LOCAL_UPSTREAM" "$FACE_UPSTREAM"
        else
          git clone --quiet https://github.com/yzddmr6/onepluspad-2pro-macos.git "$FACE_UPSTREAM"
        fi
        git -C "$FACE_UPSTREAM" checkout --quiet "$UPSTREAM_REV"
        CAM_PATCH="$REPO_ROOT/patches/${PATCH_BASE}-elden/07-camera.patch"
        if [ "$PATCH_BASE" = v0.17.0 ]; then
          CAM_PATCH="$REPO_ROOT/patches/${PATCH_BASE}-elden/07-haptics-camera-ota-ufs.patch"
        fi
        if [ -f "$CAM_PATCH" ]; then
          git -C "$FACE_UPSTREAM" apply "$CAM_PATCH"
        else
          for p in "$REPO_ROOT/patches/${PATCH_BASE}-elden/"*.patch; do
            git -C "$FACE_UPSTREAM" apply "$p"
          done
        fi
      fi

      RESOLVED_FACE_PY="$FACE_PYTHON"
      if [ -z "$RESOLVED_FACE_PY" ]; then
        if python3 -c 'import onnxruntime as o; assert o.__version__ == "1.24.4"' >/dev/null 2>&1; then
          RESOLVED_FACE_PY="$(command -v python3)"
        else
          ORT_VENV="$STAGE_PARENT/ort-venv"
          echo "==> [1b/4] Bootstrapping isolated onnxruntime==1.24.4 venv for built-in EldenFace..."
          if command -v uv >/dev/null 2>&1; then
            uv venv --quiet --python 3.12 "$ORT_VENV"
            uv pip install --quiet --python "$ORT_VENV/bin/python" "onnxruntime==1.24.4"
          else
            python3 -m venv "$ORT_VENV"
            "$ORT_VENV/bin/pip" install --quiet "onnxruntime==1.24.4"
          fi
          RESOLVED_FACE_PY="$ORT_VENV/bin/python"
        fi
      fi
      UNLOCK_ARGS+=(--upstream "$FACE_UPSTREAM" --face-python "$RESOLVED_FACE_PY")
      if [ -n "$FACE_CACHE" ]; then
        UNLOCK_ARGS+=(--face-cache "$FACE_CACHE")
      fi
    fi
  else
    UNLOCK_ARGS+=(--no-face)
  fi
  bash "$REPO_ROOT/tools/EldenUnlock/build_elden_unlock.sh" "${UNLOCK_ARGS[@]}"
  bash "$REPO_ROOT/tools/EldenPowerKeySleep/build_elden_powerkey_sleep.sh" --out "$STAGE/tools/EldenPowerKeySleep"
  # Remove build intermediates (.o, test binaries, dSYM) before packaging
  rm -rf \
    "$STAGE/tools/EldenToolbox/test_elden_toolbox" \
    "$STAGE/tools/EldenToolbox/test_elden_toolbox.dSYM" \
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
cp "$REPO_ROOT/tools/EldenOta/elden-self-update.py" "$STAGE/tools/EldenOta/"
cp "$REPO_ROOT/elden.py" "$REPO_ROOT/elden_gui.py" "$STAGE/"
mkdir -p "$STAGE/scripts/elden_wizard"
cp "$REPO_ROOT/scripts/elden_wizard/"*.py "$STAGE/scripts/elden_wizard/"
cp "$REPO_ROOT/Elden一键向导.command" "$STAGE/"
cp "$REPO_ROOT/tools/EldenStatus/org.elden.npud.plist" "$STAGE/tools/EldenStatus/"
cp "$REPO_ROOT/tools/EldenStatus/org.elden.refreshd.plist" "$STAGE/tools/EldenStatus/"
cp "$REPO_ROOT/tools/EldenUnlock/org.elden.unlockd.plist" "$STAGE/tools/EldenUnlock/"
cp "$REPO_ROOT/tools/EldenUnlock/restore_authdb.sh" "$STAGE/tools/EldenUnlock/"
cp "$REPO_ROOT/tools/EldenPowerKeySleep/org.elden.powerkey-sleep.plist" "$STAGE/tools/EldenPowerKeySleep/"
cp "$REPO_ROOT/tools/EldenPowerKeySleep/install_powerkey_sleep.sh" "$STAGE/tools/EldenPowerKeySleep/"

for sc in \
  check_firmware_pins.py \
  collect_blackbox_logs.sh \
  elden-ota-files.txt \
  elden-install-runtime.sh \
  elden-self-update.sh \
  elden-assemble-linux.py \
  elden-assemble-macos.py \
  elden_docker.py \
  elden_gunyah_kc.py \
  elden-installer-prep.py \
  elden-sign-boot.py \
  elden_avb_downgrade_diag.py \
  elden_boot_image.py \
  elden_gpt_carve.py \
  elden_restore.py \
  elden_identity.py \
  elden_multiboot.py \
  elden_powerkey_sleep.c \
  elden_resign_testkey_chain.py \
  elden_runtime.py \
  elden_sensor_pack.py \
  prepare_stage2b.py \
  gui_assets.py \
  ota_push.sh \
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
cp -R "$REPO_ROOT/patches/${PATCH_BASE}-elden" "$STAGE/patches/"
if [ "$PATCH_BASE" != v1.0.0 ]; then
  cp -R "$REPO_ROOT/patches/v1.0.0-elden" "$STAGE/patches/"
fi
cp "$REPO_ROOT/docs/FIRST_INSTALL.md" "$STAGE/docs/"
cp "$REPO_ROOT/docs/MULTI_OS_GUIDE.zh.md" "$STAGE/docs/"
cp "$REPO_ROOT/docs/MULTI_OS_COEXISTENCE_SPEC.md" "$STAGE/docs/"
cp "$REPO_ROOT/docs/PREBUILT_AND_INSTALLER_SPEC.md" "$STAGE/docs/"
cp "$REPO_ROOT/docs/TROUBLESHOOTING.md" "$STAGE/docs/"
cp "$REPO_ROOT/docs/USB_HOST_DEBUG_SPEC.md" "$STAGE/docs/"
cp "$REPO_ROOT/docs/AI_AGENT_PLAYBOOK.md" "$STAGE/docs/"
mkdir -p "$STAGE/.agents/skills"
cp -R "$REPO_ROOT/.agents/skills/elden-installer" "$STAGE/.agents/skills/"
cp "$REPO_ROOT/docs/THIRD_PARTY_ANDROID_PORTS.md" "$STAGE/docs/"
cp "$REPO_ROOT/templates/recipe.example.toml" "$STAGE/templates/"
cp "$REPO_ROOT/LICENSE" "$REPO_ROOT/NOTICE" "$REPO_ROOT/SECURITY.md" "$STAGE/"

cat > "$STAGE/README-TOOLKIT.md" <<EOF
# Legion Y700 Gen 4 (TB322FC / elden) 配套工具包 / Companion Toolkit (${VERSION})

> **零专有文件声明 / Zero Proprietary Binaries**：本压缩包仅包含 \`BSD-2-Clause-Patent\` 开源协议的 macOS arm64 配套工具、只读刷前体检脚本、板级配置与基于上游 \`onepluspad-2pro-macos\` \`${PATCH_BASE}\` (\`${UPSTREAM_REV}\`) 的纯文本补丁集；**不含**任何苹果 macOS 系统镜像或联想/高通专有固件。
>
> This archive ships **ONLY** open-source (\`BSD-2-Clause-Patent\`) macOS arm64 utilities, read-only pre-flight scripts, board metadata, and pure-text patches on top of upstream \`${PATCH_BASE}\` (\`${UPSTREAM_REV}\`). It contains **NO** Apple macOS binaries, **NO** Lenovo/Qualcomm firmware blobs, and **NO** Firehose programmers.

---

## 中文快速指南

### 1. 包含的 7 套预编译 macOS arm64 配套工具（\`tools/\`，不强行预装在系统镜像中）
解压后直接运行统一交互脚本按需选装、卸载或管理自启：
\`\`\`bash
bash tools/install_elden_toolkit.sh                  # 中文交互式菜单
bash tools/install_elden_toolkit.sh --status         # 查看安装层级与自启状态
bash tools/install_elden_toolkit.sh --install status,keyboard,powerkey,ota
\`\`\`
- \`tools/EldenToolbox/EldenToolbox.app\`（独立应用级，出厂可预装，无常驻）：Y700 四代工具箱管理中心与权限设置页（实时检测未授权项并一键跳转系统设置、组件与登录自启管理、屏幕方向与黑匣子诊断）
- \`tools/EldenStatus/EldenStatus.app\`（应用级，默认不自启）+ elden-npud（实验性 NPU 加速默认关闭，需要配套内核和 Metal 驱动）+ \`elden-refreshd\`（系统级 LaunchDaemon，默认自启）：菜单栏控制中心（60–165Hz 自适应刷新率、80%/40–60%/旁路充放保护、固件限充检测与一键解除、四档手电筒、旋转锁、PD/PPS 双口功率与温控实时显示）
- \`tools/EldenKeyboard/EldenKeyboard.app\`（应用级，默认不自启）：8.8 寸屏专用 6 行液态玻璃浮动软键盘（内核虚拟 HID，免辅助功能弹窗）
- \`tools/EldenOta/elden-ota\`（系统级 CLI）+ \`org.elden.boot-healthy.plist\`（登录一次性打卡，非常驻）：免 9008 机内 \`BOOT.BIN\` 原子级更新与 \`BOOT.PREV.BIN\` 自动回滚工具
- \`tools/EldenHaptics/elden-haptic\`（系统级 CLI，无自启）：免 sudo 双线性马达震动反馈命令行工具
- \`tools/EldenUnlock/\`（强系统级锁屏插件，默认不改 AuthorizationDB）：触控 PIN/图案/离线人脸解锁插件（内置 \`Face/\` 人脸识别组件）+ 1 秒还原脚本 \`restore_authdb.sh\`
- \`tools/EldenPowerKeySleep/elden-powerkey-sleep\`（系统级 LaunchDaemon，默认自启）+ \`install_powerkey_sleep.sh\`：电源键息屏/瞬时锁屏守护进程（解决 \`disablesleep 1\` 或外接 USB 扩展坞抑制深睡时的电源键息屏问题）
- \`scripts/collect_blackbox_logs.sh\`：黑匣子日志一键采集与脱敏脚本（读取 \`machdep.sm8750_last_reset\` / \`last_panic\` / \`last_console\` 三大硬件黑匣子 + \`dmesg\` + 硬件遥测）
- \`scripts/elden_sensor_pack.py\`：TB322FC 传感器配置包（\`EFI/DARWIN/erhai-sensors.pack\`）生成与校验脚本（从本机 \`vendor_a\` 与可选 \`persist\` 打包，解决首次装机后自动旋转与自动亮度不工作）
- \`templates/recipe.example.toml\`：自定义开机用户名/密码与纯净原生引导（\`--clean-setup\`）配置模板
- \`docs/FIRST_INSTALL.md\`：从零构建与 9008 首次安装完整手册（含 GKI v4 签包、\`.259/.358\` 免降级 LUN4 重签 \`elden_resign_testkey_chain.py\`、\`elden_gpt_carve.py\` 分区雕刻与 \`prepare_stage2b.py\` 刷机产物打包）
- \`docs/MULTI_OS_GUIDE.zh.md\` + \`docs/MULTI_OS_COEXISTENCE_SPEC.md\` + \`scripts/elden_multiboot.py\`：中文多系统安装教程、架构规范与工具包（支持 Android / macOS / Mainline Linux Tier 1 组合及实验性 iPadOS / WOA 规划、LUN0 4K GPT 规划、\`unixnu.toml\` 菜单、单 \`boot_a\` Stage 0 挂载与无损还原）
- \`docs/AI_AGENT_PLAYBOOK.md\` + \`docs/THIRD_PARTY_ANDROID_PORTS.md\`：安装前完整备份与排障流程，以及澎湃 OS / ColorOS 的实验兼容边界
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

### 3. 应用 \`${PATCH_BASE}-elden\` 子系统补丁集
\`\`\`bash
git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git && cd onepluspad-2pro-macos
git checkout ${UPSTREAM_REV}
git apply <本工具包目录>/patches/${PATCH_BASE}-elden/*.patch
cp -r <本工具包目录>/boards/elden boards/
\`\`\`

---

## English Quick Guide

### 1. Included Pre-Built macOS arm64 Utilities (\`tools/\`)
- \`tools/EldenToolbox/EldenToolbox.app\`: Standalone management hub & permission center (live non-prompting permission audit, one-click jump to macOS Privacy & Security panes, component/autostart controls, and diagnostics)
- \`tools/EldenStatus/EldenStatus.app\` + \`elden-refreshd\`: Menu bar control center with elden-npud (experimental NPU off by default, requires matching kernel and Metal driver) (60–165 Hz adaptive refresh, 80%/40–60%/bypass charge limits, firmware charge-limit detection & one-click unlock, 4-level rear torch, rotation lock, live PD/PPS dual-port power & thermal telemetry)
- \`tools/EldenKeyboard/EldenKeyboard.app\`: 6-row Liquid Glass floating keyboard via Kernel Virtual HID (zero TCC prompts)
- \`tools/EldenOta/elden-ota\` + \`org.elden.boot-healthy.plist\`: Atomic on-device \`BOOT.BIN\` updater & UEFI \`BOOT.PREV.BIN\` auto-rollback helper
- \`tools/EldenHaptics/elden-haptic\`: Zero-sudo dual AW86937 linear haptics CLI
- \`tools/EldenUnlock/\`: PIN/pattern/offline face touch lockscreen AuthorizationPlugin (with built-in \`Face/\` worker & models) + 1-second \`restore_authdb.sh\` recovery
- \`tools/EldenPowerKeySleep/elden-powerkey-sleep\` + \`install_powerkey_sleep.sh\`: Power-key display-sleep & instant-lock daemon (restores physical power-key screen-off when \`disablesleep 1\` or USB Host/DP dock sleep hold is active)
- \`docs/FIRST_INSTALL.md\`: End-to-end first-time EDL 9008 install & reproducible stage2b packaging guide (including \`elden_sensor_pack.py\` for auto-rotation & ALS, GKI v4 boot signing, \`.259/.358\` LUN4 zero-downgrade \`elden_resign_testkey_chain.py\`, \`elden_gpt_carve.py\`, and \`prepare_stage2b.py\`)
- \`docs/MULTI_OS_COEXISTENCE_SPEC.md\` + \`scripts/elden_multiboot.py\`: Multi-OS coexistence spec & CLI toolkit (Android / macOS / Mainline Linux Tier 1 presets plus opt-in experimental iPadOS / WOA planning, 4K LUN0 GPT planner, \`unixnu.toml\` menu builder, single-\`boot_a\` Stage 0 hook/unhook, and offline \`doctor\`)
- \`docs/AI_AGENT_PLAYBOOK.md\` + \`docs/THIRD_PARTY_ANDROID_PORTS.md\`: backup and recovery workflow, plus the experimental compatibility boundary for HyperOS / ColorOS ports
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

### 3. Apply the \`${PATCH_BASE}-elden\` Patch Series
\`\`\`bash
git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git && cd onepluspad-2pro-macos
git checkout ${UPSTREAM_REV}
git apply <this-bundle>/patches/${PATCH_BASE}-elden/*.patch
cp -r <this-bundle>/boards/elden boards/
\`\`\`
EOF

if [ "$SKIP_BUILD" -eq 0 ]; then
  python3 -B "$REPO_ROOT/scripts/builder/elden_toolkit.py" "$STAGE" "$VERSION"
  toolbox="$STAGE/tools/EldenToolbox/EldenToolbox.app"
  codesign --force --options runtime --sign "${ELDEN_CODESIGN_ID:--}" "$toolbox"
  codesign --verify --deep --strict "$toolbox"
  bash "$toolbox/Contents/Resources/Toolkit/tools/install_elden_toolkit.sh" --dry-run --install all >/dev/null
fi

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

echo "==> [4/4] Creating tar.gz archive, standalone EldenToolbox zip & SHA256SUMS.txt..."
ARCHIVE="$OUT_DIR/${PKG_NAME}.tar.gz"
COPYFILE_DISABLE=1 tar -czf "$ARCHIVE" -C "$STAGE_PARENT" "$PKG_NAME"
TOOLBOX_ZIP=""
if [ "$SKIP_BUILD" -eq 0 ] && [ -d "$STAGE/tools/EldenToolbox/EldenToolbox.app" ]; then
  TOOLBOX_ZIP="EldenToolbox-${VERSION}-macos-arm64.zip"
  rm -f "$OUT_DIR/$TOOLBOX_ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$STAGE/tools/EldenToolbox/EldenToolbox.app" "$OUT_DIR/$TOOLBOX_ZIP"
  echo "    Standalone Toolbox zip: $OUT_DIR/$TOOLBOX_ZIP ($(du -sh "$OUT_DIR/$TOOLBOX_ZIP" | awk '{print $1}'))"
fi
(
  cd "$OUT_DIR"
  if [ -n "$TOOLBOX_ZIP" ]; then
    shasum -a 256 "${PKG_NAME}.tar.gz" "$TOOLBOX_ZIP" > SHA256SUMS.txt
    # Keep release metadata in the existing small asset. Standard checksum readers ignore comments.
    printf '# elden-components-v1 ' >> SHA256SUMS.txt
    cat "$STAGE/tools/components.json" >> SHA256SUMS.txt
  else
    shasum -a 256 "${PKG_NAME}.tar.gz" > SHA256SUMS.txt
  fi
)

(
  sums=(SHA256SUMS.txt)
  for file in PREBUILT-SHA256SUMS elden-installer-gki-v4.sha256; do
    if [ -f "$OUT_DIR/$file" ]; then
      sums+=("$file")
    fi
  done
  (cd "$OUT_DIR" && shasum -a 256 -c "${sums[@]}")
  if [ "$NPU" -eq 1 ]; then
    cat > "$OUT_DIR/RELEASE_NOTES.md" <<EOF
## 联想拯救者 Y700 四代 macOS 配套工具包 ${VERSION}

状态中心新增实验性 NPU 加速。安装配套的 v1 内核、Metal 驱动和状态中心后，可以在功耗模式下方反复开关，无需重启。每次启动默认关闭。只有部分矩阵计算适用，实际速度取决于工作负载。旧系统或服务未就绪时开关不可用。

### Plain-Language Summary

The optional NPU switch in EldenStatus requires matching v1 kernel and Metal components. It starts off, applies to eligible matrix operations, and can be toggled without rebooting. Use the matching verified prebuilt archives for local assembly.

### SHA-256

\`\`\`text
$(cd "$OUT_DIR" && sed '/^#/d' "${sums[@]}")
\`\`\`
EOF
    exit 0
  fi
  cat > "$OUT_DIR/RELEASE_NOTES.md" <<EOF
## 联想拯救者 Y700 四代（TB322FC）macOS 配套工具包 — \`${VERSION}\`

### 已装 macOS 27.3

1. 在平板上下载本页的 **EldenToolbox** 独立压缩包，解压后打开「组件与自启」→「一键对齐」。工具箱会补齐机内更新工具、更新已安装的组件，并保留原来的自启和锁屏设置。
2. 组件对齐后会自动检查系统更新。若提示缺少装机记录，请从原装机电脑取回这台平板的记录。确认安装后，等终端显示写入完成再重启。
3. 重启后打开工具箱，点「检查系统更新」核对结果。以后可以单独更新组件。

### 首次安装

按电脑系统选择 **EldenWizard** 的 macOS 或 Windows 压缩包。首次分区会清除安卓用户数据，请先备份。主线支持联想原厂 ZUXOS，澎湃 OS、ColorOS 等移植版仍需按设备验证。

### 这次更新

- **修复 Windows 安装向导刷入报错**：彻底解决 Windows 绿色免安装向导在「6 秒刷入触控安装器」等校验步骤中直接报错退出的问题，现已通过真实 Windows 打包与刷前校验测试。
- **新增「按分区 / 槽位独立清理」**：电脑向导支持识别 A/B 双槽引导与额外系统分区，在保护当前系统、安卓用户数据与共享分区的前提下，可按需单独清空非当前槽引导或移除旧系统分区项。
- **修复平板安装器共享分区识别**：解决平板端在已有共享数据分区时检测报错的问题，提升双系统与三系统状态识别的稳定性。
- **下载镜像与工具箱更新优化**：工具箱、状态栏与机内更新程序支持多镜像源切换与失败自动回退，改善国内网络下更新组件与系统包的成功率；系统底层沿用实机验收基线 \`b80c3c3f\`，本版尚未完成整机回归测试。

### Plain-Language Summary

On an existing macOS 27.3 installation, open the standalone EldenToolbox, choose **组件与自启 → 一键对齐**, then confirm the system update separately. Wait for the write to finish, restart and check again. For a first installation, download EldenWizard for your computer and back up Android data before repartitioning.

This release fixes two Windows portable wizard crashes during pre-flash verification (missing helper paths and non-UTF-8 console output), adds independent A/B slot and extra partition cleanup while protecting the active system and user data, fixes shared-data partition inspection in the on-device touch installer, and adds automatic mirror failover for toolbox and system updates.

The macOS 27.3 system payload reuses the build verified against hardware baseline \`b80c3c3f\`. Full device testing for this release is pending.

### 文件校验值（SHA-256）

\`\`\`text
$(cd "$OUT_DIR" && sed '/^#/d' "${sums[@]}")
\`\`\`
EOF
)

ls -lh "$ARCHIVE" "$OUT_DIR/SHA256SUMS.txt" "$OUT_DIR/RELEASE_NOTES.md"
echo "PASS ✅ Packaged $ARCHIVE"
