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
VERSION="v0.15.0-elden-toolkit4.5"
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
  "$STAGE/scripts/builder" "$STAGE/config" "$STAGE/boards/elden" "$STAGE/patches" "$STAGE/docs"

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
    "$STAGE/tools/EldenUnlock/test_elden_unlock_core.dSYM"
fi

echo "==> [2/4] Copying companion LaunchDaemon/Agent plists, read-only diagnostics, board & subsystem patches..."
cp "$REPO_ROOT/tools/EldenOta/org.elden.boot-healthy.plist" "$STAGE/tools/EldenOta/"
cp "$REPO_ROOT/tools/EldenStatus/org.elden.refreshd.plist" "$STAGE/tools/EldenStatus/"
cp "$REPO_ROOT/tools/EldenUnlock/org.elden.unlockd.plist" "$STAGE/tools/EldenUnlock/"
cp "$REPO_ROOT/tools/EldenUnlock/restore_authdb.sh" "$STAGE/tools/EldenUnlock/"
cp "$REPO_ROOT/tools/EldenPowerKeySleep/org.elden.powerkey-sleep.plist" "$STAGE/tools/EldenPowerKeySleep/"
cp "$REPO_ROOT/tools/EldenPowerKeySleep/install_powerkey_sleep.sh" "$STAGE/tools/EldenPowerKeySleep/"

for sc in \
  check_firmware_pins.py \
  elden-assemble-macos.py \
  elden-sign-boot.py \
  elden_avb_downgrade_diag.py \
  elden_gpt_carve.py \
  elden_identity.py \
  elden_powerkey_sleep.c \
  elden_resign_testkey_chain.py \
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

cp "$REPO_ROOT/config/elden_config.toml" "$STAGE/config/"
cp "$REPO_ROOT/boards/elden/board.toml" "$STAGE/boards/elden/"
cp "$REPO_ROOT/boards/elden/elden.dts" "$STAGE/boards/elden/"
cp "$REPO_ROOT/boards/elden/gop.toml" "$STAGE/boards/elden/"
cp -R "$REPO_ROOT/patches/v0.15.0-elden" "$STAGE/patches/"
cp "$REPO_ROOT/docs/FIRST_INSTALL.md" "$STAGE/docs/"
cp "$REPO_ROOT/docs/PREBUILT_AND_INSTALLER_SPEC.md" "$STAGE/docs/"
cp "$REPO_ROOT/docs/TROUBLESHOOTING.md" "$STAGE/docs/"
cp "$REPO_ROOT/docs/USB_HOST_DEBUG_SPEC.md" "$STAGE/docs/"
cp "$REPO_ROOT/LICENSE" "$REPO_ROOT/NOTICE" "$REPO_ROOT/SECURITY.md" "$STAGE/"

cat > "$STAGE/README-TOOLKIT.md" <<EOF
# Legion Y700 Gen 4 (TB322FC / elden) 配套工具包 / Companion Toolkit (${VERSION})

> **零专有文件声明 / Zero Proprietary Binaries**：本压缩包仅包含 \`BSD-2-Clause-Patent\` 开源协议的 macOS arm64 配套工具、只读刷前体检脚本、板级配置与基于上游 \`onepluspad-2pro-macos\` \`v0.15.0\` (\`c5dee36\`) 的纯文本补丁集；**不含**任何苹果 macOS 系统镜像或联想/高通专有固件。
>
> This archive ships **ONLY** open-source (\`BSD-2-Clause-Patent\`) macOS arm64 utilities, read-only pre-flight scripts, board metadata, and pure-text patches on top of upstream \`v0.15.0\` (\`c5dee36\`). It contains **NO** Apple macOS binaries, **NO** Lenovo/Qualcomm firmware blobs, and **NO** Firehose programmers.

---

## 中文快速指南

### 1. 包含的 6 套预编译 macOS arm64 配套工具（\`tools/\`）
- \`tools/EldenStatus/EldenStatus.app\` + \`elden-refreshd\`：菜单栏控制中心（60–165Hz 自适应刷新率、80%/40–60%/旁路充放保护、固件限充检测与一键解除、四档手电筒、旋转锁、PD/PPS 双口功率与温控实时显示）
- \`tools/EldenKeyboard/EldenKeyboard.app\`：8.8 寸屏专用 6 行液态玻璃浮动软键盘（内核虚拟 HID，免辅助功能弹窗）
- \`tools/EldenOta/elden-ota\` + \`org.elden.boot-healthy.plist\`：免 9008 机内 \`BOOT.BIN\` 原子级更新与 \`BOOT.PREV.BIN\` 自动回滚工具
- \`tools/EldenHaptics/elden-haptic\`：免 sudo 双线性马达震动反馈命令行工具
- \`tools/EldenUnlock/\`：触控 PIN/图案锁屏插件 + 1 秒还原脚本 \`restore_authdb.sh\`
- \`tools/EldenPowerKeySleep/elden-powerkey-sleep\` + \`install_powerkey_sleep.sh\`：电源键息屏/瞬时锁屏守护进程（解决 \`disablesleep 1\` 或外接 USB 扩展坞抑制深睡时的电源键息屏问题）
- \`docs/FIRST_INSTALL.md\`：从零构建与 9008 首次安装完整手册（含 GKI v4 签包、\`.259/.358\` 免降级 LUN4 重签 \`elden_resign_testkey_chain.py\`、\`elden_gpt_carve.py\` 分区雕刻与 \`prepare_stage2b.py\` 刷机产物打包）
- \`docs/TROUBLESHOOTING.md\`：刷前诊断（含 \`elden_avb_downgrade_diag.py\` AVB/ABL/MBN 离线体检）、锁屏睡眠排障、AVB \`rollback_index\`（Android 15/16）、固件指纹与分区 QDL 报错速查排障手册
- \`docs/USB_HOST_DEBUG_SPEC.md\`：平板 USB-C 主机/设备调试手册（Android \`adb/fastboot/9008\`、iPhone \`usbmuxd\`、串口开发板与 \`en1\` CDC-NCM 互连）

### 2. 刷机前只读体检（12+256 / 16+512 通用）
先备份原厂 \`boot_a.img\` 与 LUN0 分区表，再运行（报错处理见 \`docs/TROUBLESHOOTING.md\`）：
\`\`\`bash
python3 scripts/elden-sign-boot.py inspect <原厂boot_a.img>
python3 scripts/elden-sign-boot.py verify <原厂boot_a.img>
python3 scripts/check_firmware_pins.py --fw-root <本机提取的固件目录> --require-video --require-audio
\`\`\`

### 3. 应用 \`v0.15.0-elden\` 子系统补丁集
\`\`\`bash
git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git && cd onepluspad-2pro-macos
git checkout c5dee36
git apply <本工具包目录>/patches/v0.15.0-elden/*.patch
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
- \`docs/FIRST_INSTALL.md\`: End-to-end first-time EDL 9008 install & reproducible stage2b packaging guide (including GKI v4 boot signing, \`.259/.358\` LUN4 zero-downgrade \`elden_resign_testkey_chain.py\`, \`elden_gpt_carve.py\`, and \`prepare_stage2b.py\`)
- \`docs/TROUBLESHOOTING.md\`: Troubleshooting guide for sleep/lockscreen debugging, offline AVB/ABL/MBN diagnostics (\`elden_avb_downgrade_diag.py\`), AVB \`rollback_index\` (Android 15/16), firmware pins, and QDL/partition errors
- \`docs/USB_HOST_DEBUG_SPEC.md\`: Tablet-as-USB-Debugger guide (Android \`adb/fastboot/9008\`, iPhone \`usbmuxd\`, USB-UART boards, and \`en1\` CDC-NCM PC debugging)

### 2. Read-Only Pre-Flight Check (12+256 / 16+512 TB322FC)
Back up your stock \`boot_a.img\` and LUN0 GPT table first, then run (see \`docs/TROUBLESHOOTING.md\` if any check flags an issue):
\`\`\`bash
python3 scripts/elden-sign-boot.py inspect <your-stock-boot_a.img>
python3 scripts/elden-sign-boot.py verify <your-stock-boot_a.img>
python3 scripts/check_firmware_pins.py --fw-root <your-extracted-fw-dir> --require-video --require-audio
\`\`\`

### 3. Apply the \`v0.15.0-elden\` Patch Series
\`\`\`bash
git clone https://github.com/yzddmr6/onepluspad-2pro-macos.git && cd onepluspad-2pro-macos
git checkout c5dee36
git apply <this-bundle>/patches/v0.15.0-elden/*.patch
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

PATCH_FILE_COUNT="$(grep -c '^diff --git ' "$STAGE"/patches/v0.15.0-elden/*.patch | awk -F: '{s+=$2} END{print s}')"

cat > "$OUT_DIR/RELEASE_NOTES.md" <<EOF
## 联想拯救者 Y700 四代 (\`TB322FC\` / \`elden\`) 工具包发布 — \`${VERSION}\`

基于上游 \`onepluspad-2pro-macos\` **\`v0.15.0\`（\`c5dee36\` · TurnipMetal + Waves 1–19 + Issue #5/#6 + 方案 A 零 Linux 预编译与 macOS 原生组装 + Pitfall #69 纯 PD 充电器深睡修复）** 构建，实机验收基线 **\`f600f13c\`**（\`gpu_touch_wifi_usb_s4b6b_dpuflip\`，实机自检 \`33/33\` PASS，内核 SIP \`0x86f\` / \`csrutil disabled\`，零专有二进制）。

> **合规声明**：本 Release 仅包含 \`BSD-2-Clause-Patent\` 开源配套工具、只读安全校验脚本、板级配置、纯文本补丁以及零专有固件的自研开源预编译三件套（\`elden-prebuilt-{boot,kernel,userland}.tar.zst\`，约 13.1 MB），**不含**任何苹果 macOS 镜像或联想/高通专有固件。

### 相比 \`v0.15.0-elden-toolkit4.4\` 的增量更新
- **2026-12-27 资产刷新 — 首次安装 GKI v4 强制封包（Pitfall #70）、\`elden\` 引导防污染门禁（Pitfall #71）与 \`.259/.358\` 免降级 LUN4 重签工具（Issue #4 / #8）**：
  - 修复 \`elden-prebuilt-boot.tar.zst\` 中 \`esp-shim.bin\` / \`UniXNU.efi\` / \`erhai-hw.dtb\` 混入上游 OnePlus \`erhai\`（\`0xAFFFA0000\`）导致无 UEFI 文本循环重启的问题（Pitfall #71），并同步刷新本工具包压缩包与预编译校验和；
  - \`elden-sign-boot.py\`、\`elden-assemble-macos.py\`、\`elden-pack-boot.sh\` 与 \`verify_release.py\` 强制剥离 v2 头与异板 DTB 并转封为 **GKI v4**（\`header_version=4, header_size=1584\`，Pitfall #70），同时硬拦截任何 \`erhai\` 引导污染；
  - 工具包同步收录 \`.259/.358\` 免降级 LUN4 三分区重签工具 **\`scripts/elden_resign_testkey_chain.py\`**、离线只读 AVB/ABL/MBN 诊断工具 **\`scripts/elden_avb_downgrade_diag.py\`** 与 **\`scripts/patch_invariants.py\`**。
- **零 Linux 预编译与 macOS 原生组装（方案 A，\`docs/PREBUILT_AND_INSTALLER_SPEC.md\`）+ 纯 PD 充电器深睡阻断修复（Pitfall #69，新基线 \`f600f13c\`）**：
  - 将 \`AW88461\` 的 \`aw882xx_acf.bin\` 从编译期内联解耦为运行时 VFS 加载（\`/Library/Firmware/EldenAudio/aw882xx_acf.bin\`），新增 \`scripts/builder/elden-pack-prebuilt.py\`（13.1 MB 合规预编译三件套：\`boot\` 318 KB + \`kernel\` 9.11 MB + \`userland\` 3.69 MB，零苹果/零厂商固件）与 \`scripts/elden-assemble-macos.py\`（macOS 原生 28 秒组装 \`disk.img\` / \`project.img\` / \`BOOT.BIN\`，免 Linux / Docker / KVM / Xcode / KDK，同时完整保留免解 BL 绿锁）；
  - 修复 \`Sm8750UsbHost\` 将纯 PD 充电器（\`provider=0, PD, partnerFlags=0\`）误判为 \`Host\` 进而拉起 \`AppleUSBXHCI\` 与 \`sm8750-policy-usb-sleep-hold=Yes\` 拦截 \`s2idle\` 深睡的问题（Pitfall #69）；插电源实机验证 42.82 秒 \`s2idle state=3\` 深睡（\`cxsd 39.89 s\` / \`ddr 39.94 s\`，\`aborted=0\`）与唤醒后运行时 ACF 扬声器重放全部通过；
  - 补丁集同步包含 \`KeyStoreStandIn\` 空密码 ShadowHash 解锁校验与 \`EldenSdhc\` 弹出/休眠重识别状态机硬化，并清理历史冗余配置档位（232 文件分包与顶层 \`boards/elden/\` 100% 字节一致）。

### 此前 \`v0.15.0-elden-toolkit4.4\` 包含的重点更新
- **非默认 HiDPI 缩放分辨率高速滑动分裂根治 — 2-LM QSEED4 硬件缩放（Issue #6，Pitfall #68，新基线 \`174b7796\`）**：
  - 修复 \`Sm8750Dpu\`（\`DpuFlip.h\`）沿用上游 4 管线硬编码（\`scaleReady = path.count == 4\`）导致 TB322FC 2-LM（\`VIG0+VIG1\`）在非 200% 缩放档位下被拒并退回 CPU 单缓冲软缩放撕裂的问题，放开 2 管线 QSEED4（\`path.count == 2 || path.count == 4\`，保留 VIG/非 multirect/零偏移校验），感谢 @znc15 提供复现与实测补丁；
  - 实机全矩阵验证覆盖全部 5 档 HiDPI 缩放（\`250%/225%/200%/175%/150%\`）× \`60/90/120/144/165 Hz\`（含 \`150% @ 165 Hz\` 12 秒全屏不可压缩随机噪点压测），全程 \`0 underrun / 0 decode-error / 0 copied / 0 refused\`；
  - \`dpu_flip_host.cpp\`、\`verify_release.py\` 与 \`tests/test_verify_release.py\` 同步新增 2-LM QSEED4 ASan/UBSan 单测与 Pitfall #68 回归守卫。

### 此前 \`v0.15.0-elden-toolkit4.3\` 包含的重点更新
- **硬件光标切换残片 / 多光标重影根治（Issue #5，Pitfall #67）**：
  - 修复 \`NativeGopDisplay\`（\`GopCompose.h\` / \`NativeGopDisplay.cpp\`）在高刷新率提交与低刷新率扫描（90/60 Hz）错配时，被 \`fSlot\` 合并覆盖的旧纯光标 swap 滞留 \`fInFlight\` 导致 \`WindowServer\` 3+1 光标池耗尽、未清零复用的问题：被覆盖后立即释放 \`IOFence\` 并安全退场，同时规避 \`IOMobileFramebufferLegacy::surface_complete\` 非虚调用 \`surface_unmap()\` 的下溢隐患；
  - \`Sm8750Dpu\`（\`Sm8750DpuFlipClient.h\` / \`DpuFlip.h\`）新增 \`kSm8750DpuCursorShowDirty\` 并在全帧翻转路径透传光标像素脏标记，实机 165/120/90/60 Hz + 实时动画 25/25 轮（7,000 次切换）0 残影；
  - \`verify_release.py\` 与 \`tests/test_verify_release.py\` 同步新增 Pitfall #67 回归守卫。

### 此前 \`v0.15.0-elden-toolkit4.2\` 包含的重点更新
- **锁屏睡眠稳定性修复与 \`EldenPowerKeySleep\` 守护进程（Issue #3，Pitfalls #63–#64, #66）**：
  - 修复 \`tools/build-support/desktop.py\` 在 \`ERHAI_BOARD=elden\` 下 \`PROJECT_MOUNTS\` 与 \`video_firmware()\` 对 \`Library/Firmware/Sm8750Video-elden\` 的严格挂载（消除回退一加固件的隐患），并在 \`Sm8750Video\`（\`VideoBringup.h\`）中对 PAS 启动前的固件读取/校验失败（阶段 30..33）先完整下电 GDSC/时钟/SMMU/DMA 再置软解回退标志，彻底根除 \`V9c quarantine (power-held 1)\` 在 \`s2idle\` 撤回 \`BCM MM1\` 时引发的 32 秒看门狗硬重启（感谢 @BLACKXUAN233 精准定位），同时在 \`verify_release.py\` 与 \`elden-pack-boot.sh\` 新增 \`BOOT.BIN\` 内嵌 \`DBRDISK1\`（\`scratch-project.img\`）二进制直检；
  - 修复上游 \`tools/build\` 跨 Docker 容器丢失 \`ERHAI_BOARD=elden\` 环境变量并补齐纯净开源 **\`boards/elden/elden.dts\`**（防止从零构建时误编入一加 \`Tianma NT36532\` 面板驱动与错误 \`ramoops\` 地址导致锁屏 \`s2idle\` 闪屏看门狗硬重启，并在 \`verify_release.py\` 新增 \`BOOT.BIN\` 跨板符号拦截）；
  - \`Sm8750Policy\` 新增 USB Host / DP 扩展坞连接期间的 \`IOPMrootDomain\` CPU 睡眠抑制断言（\`syncUsbSleepHold\`）与 \`setPowerState(kOff)\` 兜底拦截，防止 \`powerd\` 锁屏 5 秒自动发起 \`Software Sleep\` 触发 32 秒看门狗复位；
  - \`Sm8750Bluetooth\` 补齐 WCN7861 IBS 跨 \`s2idle\` 唤醒状态同步（保留硬件流控暂停的半包 H4 计数），并新增免重刷运行时开关 \`sysctl machdep.sm8750_bt_park={0,1}\`（及启动参数 \`sm8750-bt-park\`）；
  - 新增第 6 套预编译 arm64 工具 **\`tools/EldenPowerKeySleep\`**（含 BTM 安全的 \`install_powerkey_sleep.sh\`），解决 \`pmset disablesleep 1\` 或外接扩展坞下按电源键无法息屏的问题。
- **首次安装完整可复现闭环（Issue #4，Pitfall #65）**：
  - 新增 **\`docs/FIRST_INSTALL.md\`** 首次安装端到端手册（覆盖 ZUXOS \`.259\` 降级 \`.073\` 的绿锁 \`Route A\` 与解锁 BL \`Route B\` 双路线对比、固件提取与 \`\$OUT\` 初始化）；
  - 新增纯 Python LUN0 分区表安全雕刻工具 **\`scripts/elden_gpt_carve.py\`**（字节级锁死 \`sda1..sda15\` 保护区，支持 512GB \`447.74 GiB\` / 256GB \`209.40 GiB\` 布局与 \`qdl\` XML 生成）与 stage2b 打包脚本 **\`scripts/prepare_stage2b.py\`**（纯流式生成 \`disk.sparse\`、延迟超块 \`disk-header.sparse\`、\`esp.fat\` 与 \`macos_nvram.img\`）；
  - \`scripts/builder/elden-pack-boot.sh\` 兼容全新 \`./tools/build\` 产物目录结构，\`scripts/restore_android_boot.sh\` 新增 \`--allow-stock-oem\` 与 \`--expected-rollback-index\` 原厂签名校验还原支持。

### 压缩包内容
- **6 套预编译 macOS arm64 配套工具**：\`EldenStatus.app\` + \`elden-refreshd\`、\`EldenKeyboard.app\` v3.4、\`elden-ota\`、\`elden-haptic\`、\`EldenUnlock\`、\`elden-powerkey-sleep\`
- **\`v0.15.0-elden\` 8 模块纯文本补丁集**（${PATCH_FILE_COUNT} 个文件，含 \`boards/elden/elden.dts\`，零二进制占位）+ **\`docs/FIRST_INSTALL.md\`** + **\`docs/TROUBLESHOOTING.md\`** + \`docs/USB_HOST_DEBUG_SPEC.md\` + 双语 \`README-TOOLKIT.md\`
- **升级版首次安装、刷前只读体检与无损还原脚本**：\`elden_gpt_carve.py\`、\`prepare_stage2b.py\`、\`elden-sign-boot.py\`、\`elden_resign_testkey_chain.py\`、\`elden_avb_downgrade_diag.py\`、\`check_firmware_pins.py\`、\`patch_invariants.py\`、\`verify_release.py\`、\`restore_android_boot.sh\`

---

## Legion Y700 Gen 4 (\`TB322FC\` / \`elden\`) Toolkit Release — \`${VERSION}\`

Zero-proprietary-firmware toolkit release built on top of upstream \`onepluspad-2pro-macos\` **\`v0.15.0\` (\`c5dee36\`, TurnipMetal + Waves 1–19 + Issue #5/#6 + Plan A zero-Linux prebuilt & macOS native assembly + Pitfall #69 PD charger \`s2idle\` fix)** and verified against hardware baseline **\`f600f13c\`** (**\`gpu_touch_wifi_usb_s4b6b_dpuflip\`, \`33/33\` live selfcheck PASS, kernel SIP \`0x86f\` / \`csrutil disabled\`, zero proprietary binaries**).

> **Compliance Notice**: This release contains **only** \`BSD-2-Clause-Patent\` open-source utilities, read-only safety/verification scripts, board metadata, pure-text subsystem patches, and zero-proprietary-firmware open-source prebuilt archives (\`elden-prebuilt-{boot,kernel,userland}.tar.zst\`, ~13.1 MB). It contains **zero** Apple macOS binaries and **zero** Lenovo/Qualcomm proprietary firmware.

### What's New Since \`v0.15.0-elden-toolkit4.4\`
- **2026-12-27 Asset Refresh — GKI v4 \`boot_a\` Enforcement (Pitfall #70), \`elden\` Boot Anti-Contamination Guard (Pitfall #71), & \`.259/.358\` LUN4 Zero-Downgrade Tooling (Issues #4 & #8)**:
  - Rebuilt \`elden-prebuilt-boot.tar.zst\` with genuine \`ERHAI_BOARD=elden\` \`esp-shim.bin\` (\`0xC2000000\`), \`UniXNU.efi\`, and \`erhai-hw.dtb\` (\`lenovo,elden\`), resolving the blank-screen bootloop caused by OnePlus \`erhai\` (\`0xAFFFA0000\`) contamination (Pitfall #71), and refreshed this toolkit archive so bundled scripts match \`main\`;
  - Enforced automatic v2→GKI v4 (\`header_version=4, header_size=1584\`, Pitfall #70) repacking and Pitfall #71 hard guards across \`elden-sign-boot.py\`, \`elden-assemble-macos.py\`, \`elden-pack-boot.sh\`, \`elden-pack-prebuilt.py\`, and \`verify_release.py\`;
  - Bundled **\`scripts/elden_resign_testkey_chain.py\`** (LUN4-only \`.259/.358\` zero-downgrade testkey re-signer), **\`scripts/elden_avb_downgrade_diag.py\`** (read-only AVB/ABL/MBN diagnostic), and **\`scripts/patch_invariants.py\`** directly inside the toolkit archive.
- **Zero-Linux Compliant Prebuilt & Native macOS Assembly (Plan A, \`docs/PREBUILT_AND_INSTALLER_SPEC.md\`) + Pure PD Wall Charger \`s2idle\` Fix (Pitfall #69, baseline \`f600f13c\`)**:
  - Decoupled \`AW88461\` \`aw882xx_acf.bin\` to runtime VFS load (\`/Library/Firmware/EldenAudio/aw882xx_acf.bin\`), added \`scripts/builder/elden-pack-prebuilt.py\` (13.1 MB compliant prebuilt bundle: \`boot\` 318 KB + \`kernel\` 9.11 MB + \`userland\` 3.69 MB, 0 Apple / 0 vendor firmware) and \`scripts/elden-assemble-macos.py\` (28 s native macOS assembly with zero Linux/Docker/KVM/Xcode/KDK while keeping Route 1 locked-BL green boot intact);
  - Fixed \`Sm8750UsbHost\` treating pure USB-C PD wall chargers (\`provider=0, PD, partnerFlags=0\`) as \`Host\` and triggering \`Sm8750Policy\` \`sm8750-policy-usb-sleep-hold=Yes\` (Pitfall #69); verified live 42.82 s \`s2idle state=3\` deep sleep while charging (\`cxsd 39.89 s\`, \`ddr 39.94 s\`, \`aborted=0\`) plus post-wake runtime-ACF stereo replay;
  - Synced \`KeyStoreStandIn\` empty-password ShadowHash verification and \`EldenSdhc\` eject/sleep state-machine hardening across the 232-file subsystem patch series.

### Previous Highlights from \`v0.15.0-elden-toolkit4.4\`
- **2-LM QSEED4 Hardware Scaling Across All HiDPI Resolutions & 60–165 Hz (Issue #6, Pitfall #68, baseline \`174b7796\`)**:
  - Fixed \`Sm8750Dpu\` (\`DpuFlip.h\`) where upstream's 4-pipe-only \`scaleReady = path.count == 4\` disabled QSEED4 hardware scaling on TB322FC's 2-LM \`VIG0+VIG1\` display path, forcing non-200% HiDPI resolutions onto single-buffered CPU bilinear \`compose()\` with visible scrolling splits (thanks to @znc15 for the report, root cause, and initial patch);
  - Enabled \`scaleReady = path.count == 2 || path.count == 4\` (retaining VIG / non-multirect / zero-offset / QSEED4 capture guards) and verified all 5 HiDPI scales (\`250%/225%/200%/175%/150%\`) × \`60/90/120/144/165 Hz\` on live TB322FC hardware (including 12 s worst-case incompressible RGB noise at \`150% @ 165 Hz\`) with \`0 underruns / 0 decode-errors / 0 copied / 0 steady-state refusals\`;
  - Added 2-LM QSEED4 ASan/UBSan tests in \`dpu_flip_host.cpp\` and Pitfall #68 guards in \`verify_release.py\` and \`tests/test_verify_release.py\`.

### Previous Highlights from \`v0.15.0-elden-toolkit4.3\`
- **Hardware Cursor Remnant / Double-Cursor Root-Cause Fix (Issue #5, Pitfall #67)**:
  - Fixed \`NativeGopDisplay\` (\`GopCompose.h\` / \`NativeGopDisplay.cpp\`) so unstarted cursor-only swaps superseded in \`fSlot\` are retired immediately (completing/releasing their \`IOFence\` and releasing/nulling \`IOSurface*\` before \`swap_complete_gated(false)\` to avoid \`IOMFB\`'s non-virtual \`surface_unmap()\` underflow), preventing \`WindowServer\`'s 3+1 cursor pool from exhausting into uncleared surface reuse under 90/60 Hz VRR rate mismatch;
  - Added \`kSm8750DpuCursorShowDirty\` in \`Sm8750Dpu\` (\`Sm8750DpuFlipClient.h\` / \`DpuFlip.h\`) and propagated \`job.overlayChanged\` on full-frame flips (verified 25/25 trials, 7,000 rapid switches, 0 dirty surfaces across 165/120/90/60 Hz + live animation, 0 \`QuartzCore\` pool evictions on 60 Hz \`dtrace\`);
  - Added Pitfall #67 regression guards to \`verify_release.py\` and \`tests/test_verify_release.py\`.

### Previous Highlights from \`v0.15.0-elden-toolkit4.2\`
- **Lockscreen / \`s2idle\` Sleep Stability Fixes & \`EldenPowerKeySleep\` Companion Daemon (Issue #3, Pitfalls #63–#64, #66)**:
  - Enforced strict \`Library/Firmware/Sm8750Video-elden\` \`PROJECT_MOUNTS\` + zero-fallback \`video_firmware()\` in \`tools/build-support/desktop.py\`, updated \`Sm8750Video\` (\`VideoBringup.h\`) to cleanly tear down VPU GDSCs/clocks/SMMU/DMA before latching software-decode fallback on pre-PAS firmware errors (stages 30..33, preventing \`V9c quarantine (power-held 1)\` from deadlocking \`s2idle\` \`BCM MM1\` withdrawal — root cause identified by @BLACKXUAN233), and added embedded \`DBRDISK1\` \`scratch-project.img\` binary inspection in \`verify_release.py\` and \`elden-pack-boot.sh\`;
  - Fixed \`tools/build\` board environment forwarding (\`ERHAI_BOARD=elden\`) across all Docker build stages, added clean-room **\`boards/elden/elden.dts\`**, and enforced \`BOOT.BIN\` board-leak guards in \`verify_release.py\` (blocking accidental \`Tianma NT36532\` / \`ktz8866\` builds that hard-reset on \`s2idle\` panel suspend);
  - Added \`IOPMrootDomain\` CPU sleep-hold assertions (\`syncUsbSleepHold\`) plus \`setPowerState(kOff)\` cancellation in \`Sm8750Policy\` whenever USB Host or a DP dock is active, blocking \`powerd\` auto-sleep 32 s watchdog resets;
  - Hardened WCN7861 Bluetooth IBS wake state synchronization across \`s2idle\` (preserving RTS/CTS-paused H4 frame counters) and added runtime \`sysctl machdep.sm8750_bt_park={0,1}\` + boot-arg \`sm8750-bt-park\`;
  - Added the 6th pre-built arm64 utility **\`tools/EldenPowerKeySleep\`** (with BTM-safe \`install_powerkey_sleep.sh\`) to restore physical power-key display sleep & instant lock when \`disablesleep 1\` or USB sleep hold is active.
- **Reproducible First-Time Install Closed Loop (Issue #4, Pitfall #65)**:
  - Added **\`docs/FIRST_INSTALL.md\`** covering ZUXOS \`.259 -> .073\` locked-BL (\`Route A\`) vs unlocked-BL (\`Route B\`) workflows, firmware extraction, and fresh \`\$OUT\` bring-up;
  - Added pure-Python LUN0 GPT inspector/carver **\`scripts/elden_gpt_carve.py\`** (byte-locking protected \`sda1..sda15\`) and stage2b packager **\`scripts/prepare_stage2b.py\`** (streaming Android Sparse \`disk.sparse\`, deferred-superblock \`disk-header.sparse\`, \`esp.fat\`, and \`macos_nvram.img\`);
  - Upgraded \`scripts/builder/elden-pack-boot.sh\` for fresh \`./tools/build\` trees and \`scripts/restore_android_boot.sh\` with \`--allow-stock-oem\` and \`--expected-rollback-index\`.

### What's Included
- **6 Pre-built macOS arm64 Companion Utilities** (ad-hoc signed): \`EldenStatus.app\` + \`elden-refreshd\`, \`EldenKeyboard.app\` v3.4, \`elden-ota\`, \`elden-haptic\`, \`EldenUnlock\`, and \`elden-powerkey-sleep\`
- **Subsystem-Split \`v0.15.0\` Patch Series** (\`patches/v0.15.0-elden/01..08\`, ${PATCH_FILE_COUNT} files + \`boards/elden/elden.dts\`, pure text) + **\`docs/FIRST_INSTALL.md\`** + **\`docs/TROUBLESHOOTING.md\`** + \`docs/USB_HOST_DEBUG_SPEC.md\` + bilingual \`README-TOOLKIT.md\`
- **Upgraded First-Install, Pre-Flight & Restore Suite**: \`elden_gpt_carve.py\`, \`prepare_stage2b.py\`, \`elden-sign-boot.py\`, \`elden_resign_testkey_chain.py\`, \`elden_avb_downgrade_diag.py\`, \`check_firmware_pins.py\`, \`patch_invariants.py\`, \`verify_release.py\`, \`restore_android_boot.sh\`

### Call for \`TB322FC 12+256\` Data / 征集 12+256 分区体检数据 ([Issue #1](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/1))
If you own a **TB322FC 12GB+256GB** (or another ZUXOS revision) and want to help add verified 256 GB partition templates without unlocking Bootloader, run the read-only checks in \`README-TOOLKIT.md\` and share the sanitized output on [Issue #1](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/1).

### Checksums (\`SHA-256\`)
\`\`\`text
$(cat "$OUT_DIR/SHA256SUMS.txt")
\`\`\`
EOF

ls -lh "$ARCHIVE" "$OUT_DIR/SHA256SUMS.txt" "$OUT_DIR/RELEASE_NOTES.md"
echo "PASS ✅ Packaged $ARCHIVE"
