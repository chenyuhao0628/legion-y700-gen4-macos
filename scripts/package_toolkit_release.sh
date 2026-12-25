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
VERSION="v0.15.0-elden-toolkit4"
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
  "$STAGE/tools/EldenOta" "$STAGE/tools/EldenStatus" "$STAGE/tools/EldenUnlock" \
  "$STAGE/scripts" "$STAGE/config" "$STAGE/boards/elden" "$STAGE/patches" "$STAGE/docs"

if [ "$SKIP_BUILD" -eq 0 ]; then
  if [ "$(uname -s)" != "Darwin" ]; then
    echo "ERROR: Building macOS arm64 companion binaries requires macOS (or pass --skip-build for scripts-only dry-run)." >&2
    exit 1
  fi
  echo "==> [1/4] Building all 5 arm64 companion tools..."
  bash "$REPO_ROOT/tools/EldenHaptics/build_elden_haptic.sh" --out "$STAGE/tools/EldenHaptics"
  bash "$REPO_ROOT/tools/EldenOta/build_elden_ota.sh" --out "$STAGE/tools/EldenOta"
  bash "$REPO_ROOT/tools/EldenStatus/build_elden_status.sh" --out "$STAGE/tools/EldenStatus"
  bash "$REPO_ROOT/tools/EldenKeyboard/build_elden_keyboard.sh" --out "$STAGE/tools/EldenKeyboard"
  bash "$REPO_ROOT/tools/EldenUnlock/build_elden_unlock.sh" --out "$STAGE/tools/EldenUnlock"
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

for sc in \
  check_firmware_pins.py \
  elden-sign-boot.py \
  verify_release.py \
  split_elden_patch.py \
  tablet_selfcheck.py \
  restore_android_boot.sh
do
  cp "$REPO_ROOT/scripts/$sc" "$STAGE/scripts/"
done

cp "$REPO_ROOT/config/elden_config.toml" "$STAGE/config/"
cp "$REPO_ROOT/boards/elden/board.toml" "$STAGE/boards/elden/"
cp "$REPO_ROOT/boards/elden/gop.toml" "$STAGE/boards/elden/"
cp -R "$REPO_ROOT/patches/v0.15.0-elden" "$STAGE/patches/"
cp "$REPO_ROOT/docs/USB_HOST_DEBUG_SPEC.md" "$STAGE/docs/"
cp "$REPO_ROOT/LICENSE" "$REPO_ROOT/NOTICE" "$REPO_ROOT/SECURITY.md" "$STAGE/"

cat > "$STAGE/README-TOOLKIT.md" <<EOF
# Legion Y700 Gen 4 (TB322FC / elden) 配套工具包 / Companion Toolkit (${VERSION})

> **零专有文件声明 / Zero Proprietary Binaries**：本压缩包仅包含 \`BSD-2-Clause-Patent\` 开源协议的 macOS arm64 配套工具、只读刷前体检脚本、板级配置与基于上游 \`onepluspad-2pro-macos\` \`v0.15.0\` (\`c5dee36\`) 的纯文本补丁集；**不含**任何苹果 macOS 系统镜像或联想/高通专有固件。
>
> This archive ships **ONLY** open-source (\`BSD-2-Clause-Patent\`) macOS arm64 utilities, read-only pre-flight scripts, board metadata, and pure-text patches on top of upstream \`v0.15.0\` (\`c5dee36\`). It contains **NO** Apple macOS binaries, **NO** Lenovo/Qualcomm firmware blobs, and **NO** Firehose programmers.

---

## 中文快速指南

### 1. 包含的 5 套预编译 macOS arm64 配套工具（\`tools/\`）
- \`tools/EldenStatus/EldenStatus.app\` + \`elden-refreshd\`：菜单栏控制中心（60–165Hz 自适应刷新率、80%/40–60%/旁路充放保护、固件限充检测与一键解除、四档手电筒、旋转锁、PD/PPS 双口功率与温控实时显示）
- \`tools/EldenKeyboard/EldenKeyboard.app\`：8.8 寸屏专用 6 行液态玻璃浮动软键盘（内核虚拟 HID，免辅助功能弹窗）
- \`tools/EldenOta/elden-ota\` + \`org.elden.boot-healthy.plist\`：免 9008 机内 \`BOOT.BIN\` 原子级更新与 \`BOOT.PREV.BIN\` 自动回滚工具
- \`tools/EldenHaptics/elden-haptic\`：免 sudo 双线性马达震动反馈命令行工具
- \`tools/EldenUnlock/\`：触控 PIN/图案锁屏插件 + 1 秒还原脚本 \`restore_authdb.sh\`
- \`docs/USB_HOST_DEBUG_SPEC.md\`：平板 USB-C 主机/设备调试手册（Android \`adb/fastboot/9008\`、iPhone \`usbmuxd\`、串口开发板与 \`en1\` CDC-NCM 互连）

### 2. 刷机前只读体检（12+256 / 16+512 通用）
先备份原厂 \`boot_a.img\` 与 LUN0 分区表，再运行：
\`\`\`bash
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
- \`docs/USB_HOST_DEBUG_SPEC.md\`: Tablet-as-USB-Debugger guide (Android \`adb/fastboot/9008\`, iPhone \`usbmuxd\`, USB-UART boards, and \`en1\` CDC-NCM PC debugging)

### 2. Read-Only Pre-Flight Check (12+256 / 16+512 TB322FC)
Back up your stock \`boot_a.img\` and LUN0 GPT table first, then run:
\`\`\`bash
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

基于上游 \`onepluspad-2pro-macos\` **\`v0.15.0\`（\`c5dee36\` · TurnipMetal + Waves 1–16）** 构建，实机验收基线 **\`c07917cb\`**（\`gpu_touch_wifi_usb_s4b6b_dpuflip\`，实机自检 \`33/33\` PASS，内核 SIP \`0x86f\` / \`csrutil disabled\`）。

> **合规声明**：本 Release 仅包含 \`BSD-2-Clause-Patent\` 开源配套工具、只读安全校验脚本、板级配置和纯文本补丁，**不含**任何苹果 macOS 镜像或联想/高通专有固件。

### 相比 \`v0.15.0-elden-toolkit3\` (\`3fa7608f\`) 的核心更新（Waves 11–16 + 基础加固）
- **原生系统设置 60–165 Hz 5 档刷新率切换与深睡保持（Wave 16）**：在 macOS 系统设置 / CoreGraphics 原生暴露并持久化切换 \`60 / 90 / 120 / 144 / 165 Hz\`（实现 \`IOMobileFramebuffer get_block(0x41)\` 与 \`gModeLock\` 串行冷切），0 欠载 / 0 SMMU 错 / 夜览自动重锁，跨 \`2×20 s\` \`s2idle state=3\` 深睡完整保持所选刷新率。
- **内核级 USB-C DP 外接显示音频 — Gate A 零回归验收（Wave 15）**：内置 \`IOAudio2Device\` \`sm8750-audio-dp\`（\`dprt\` 48 kHz 2ch 24-in-32 + CTA-861 EDID 检测 + 隔离 ADSP 子图 \`0x4002/0x4011\` + \`kern.elden_dp_audio\` 运行时开关）；未插外屏 Gate A 实测零回归，AW88461 扬声器与 WCD9395 麦克风零干扰（插屏音频 Gate B 待音频 DP 屏实测）。
- **UFS 4.1 专用高优完成队列 pri-93（Wave 11）**：4 线程 \`BASEPRI_PREEMPT_HIGH (93)\` 延迟交付池 + Dekker/SEQ_CST 唤醒合并 + 单 MMIO 提交 + 只读 \`MCQCAP\` 遥测；实测 \`RAND4K_Q16_RD\` 稳态 **\`140K IOPS\`**（\`543–549 MB/s\`，抖动 \`<1%\`）、\`irq2cb\` 降至 **\`12.4 µs\`**（较重载旧模式 \`-70%..-80%\`），跨 3 轮 \`s2idle\` Hibern8 与 64 MiB SHA-256 校验零误码。
- **Wi-Fi 6 (5 GHz) 1-Copy 直写 DMA TX 与空闲退避（Wave 13）**：WBM2SW0 主动回收 + 1-copy 直写 DMA TX + RX 单簇直拷 + \`associationTick\` \`250→2000 ms\` 空闲退避；实测 4 流 TX 达 **\`259.6 Mbps\`**（94.2% 直写）、重载 \`no_buffer\` 降幅 **\`-71.3%\`**（单流 100% 直写 \`204.6 Mbps\` / \`no_buffer=0\`），支持运行时开关回退。
- **智能 VRR、空载 DVFS 降频跳变与 P8 阻尼温控平滑（Wave 12）**：\`EldenStatus\` + \`elden-refreshd\` 升级温控滞回智能 VRR（\`cfprefsd\` 0% CPU / +0 唤醒）；内核空载 DVFS 跳频下降 **\`-48.6%\`**（小核 \`-85.0%\`）；P8 抗饱和阻尼温控将 6 线程烤机温度锯齿从 \`14.4 °C\` 压至 \`5.4 °C\`（**\`-62.5%\`**）。
- **USB-C 平板调试主机 kext 闭环 & 调试手册（Wave 14）**：\`desktop-kc-keep.txt\` 增补 \`AppleUSBEthernetHost\`、\`IOUserEthernet\`、\`AppleUSBHostPacketFilter\`、\`AppleUSBHostBillboardDevice\` 并显式锁定 \`cdc.ncm/cdc.ecm/ethernet.asix\`（仅 \`+65 KiB\`）；同步打包完整 \`docs/USB_HOST_DEBUG_SPEC.md\`（覆盖手机/开发板/PC 调试与 USB 3.0 延后 \`v0.16.0\` 结论）。
- **底层体验与门禁体系升级（Waves 5–10 + 事后固化）**：同步集成 16 MHz SE-DMA 触控（\`1058→101 µs\`）、双摄 GT9764 自动对焦 / 本机 EEPROM / 5 色温 NEON Chromatix、固件 80% 限充显式一键解除、上游 \`v0.15.0..dev\` 精选回移植，以及 **60 条实机踩坑自动化守卫**、**112 条实机台账**与 **\`98+13\` 项门禁单测**。

### 压缩包内容
- **5 套预编译 macOS arm64 配套工具**：\`EldenStatus.app\` + \`elden-refreshd\`、\`EldenKeyboard.app\` v3.4、\`elden-ota\`、\`elden-haptic\`、\`EldenUnlock\`
- **\`v0.15.0-elden\` 8 模块纯文本补丁集**（${PATCH_FILE_COUNT} 个文件，零二进制占位）+ \`docs/USB_HOST_DEBUG_SPEC.md\` + 双语 \`README-TOOLKIT.md\`
- **刷前只读体检与无损还原脚本**：\`elden-sign-boot.py\`、\`check_firmware_pins.py\`、\`verify_release.py\`、\`restore_android_boot.sh\`

---

## Legion Y700 Gen 4 (\`TB322FC\` / \`elden\`) Toolkit Release — \`${VERSION}\`

Zero-proprietary-firmware toolkit release built on top of upstream \`onepluspad-2pro-macos\` **\`v0.15.0\` (\`c5dee36\`, TurnipMetal + Waves 1–16)** and verified against hardware baseline **\`c07917cb\`** (**\`gpu_touch_wifi_usb_s4b6b_dpuflip\`, \`33/33\` live selfcheck PASS, kernel SIP \`0x86f\` / \`csrutil disabled\`**).

> **Compliance Notice**: This release contains **only** \`BSD-2-Clause-Patent\` open-source utilities, read-only safety/verification scripts, board metadata, and pure-text subsystem patches. It contains **zero** Apple macOS binaries and **zero** Lenovo/Qualcomm proprietary firmware.

### What's New Since \`v0.15.0-elden-toolkit3\` (\`3fa7608f\`) — Waves 11–16 & Hardening
- **Native System Settings 60–165 Hz Switching & \`s2idle\` Persistence (Wave 16)**:
  - Exposes all 5 TB322FC refresh rates (\`60 / 90 / 120 / 144 / 165 Hz\`) natively in macOS System Settings / CoreGraphics via \`IOMobileFramebuffer get_block(0x41)\` + \`gModeLock\`-serialized cold mode switch + bandwidth survey sync; 0 underruns, 0 SMMU faults, automatic Night Shift re-latch, and verified persistence (e.g., 144 Hz) across \`2×20 s\` \`s2idle state=3\` cycles.
- **In-Kernel USB-C DisplayPort Audio — Gate A Zero-Regression Verified (Wave 15)**:
  - Adds in-kernel \`IOAudio2Device\` \`sm8750-audio-dp\` (\`dprt\` 48 kHz 2ch 24-in-32, CTA-861 EDID audio detection, isolated ADSP subgraphs \`0x4002/0x4011\`, runtime \`kern.elden_dp_audio\` kill-switch); unplugged Gate A verified zero regression on built-in AW88461 speakers & WCD9395 mic (plugged Gate B ready for external CTA-861 audio DP monitor testing).
- **UFS 4.1 Dedicated Pri-93 Delivery Pool (Wave 11)**:
  - 4-worker \`BASEPRI_PREEMPT_HIGH (93)\` completion pool with Dekker/SEQ_CST wake coalescing, single-MMIO submit, and read-only \`MCQCAP\` telemetry; delivers steady **\`140K IOPS\`** \`RAND4K_Q16_RD\` (\`543–549 MB/s\`, \`<1%\` jitter) and **\`irq2cb 12.4 µs\`** (\`-70%..-80%\` vs loaded legacy mode), passing 3× \`s2idle\` Hibern8 + 64 MiB SHA-256 verification.
- **Wi-Fi 6 (5 GHz) 1-Copy Direct-DMA TX & Idle Backoff (Wave 13)**:
  - Proactive WBM2SW0 TX reap, 1-copy direct-to-DMA TX, RX single-cluster memcpy, and \`250→2000 ms\` idle \`associationTick\` backoff; reaches **\`259.6 Mbps\`** 4-stream TX (94.2% direct-DMA) with **\`-71.3% no_buffer\`** under heavy load (100% direct-DMA \`204.6 Mbps\` / \`no_buffer=0\` single-stream) and live sysctl rollback toggles.
- **Smart VRR, Idle DVFS Rate-Limit & P8 Anti-Windup Thermal Smoothing (Wave 12)**:
  - Updated \`EldenStatus.app\` + \`elden-refreshd\` with thermal-hysteresis Smart VRR (\`cfprefsd\` 0% CPU / +0 wakeups); kernel idle DVFS transitions reduced **\`-48.6%\`** (\`-85.0%\` on cluster 0); P8 damped anti-windup envelope cuts 6-thread CPU soak thermal swing from \`14.4 °C\` to \`5.4 °C\` (**\`-62.5%\`**).
- **USB-C Host Debug Kext Closure & \`USB_HOST_DEBUG_SPEC.md\` (Wave 14)**:
  - Adds \`AppleUSBEthernetHost\`, \`IOUserEthernet\`, \`AppleUSBHostPacketFilter\`, and \`AppleUSBHostBillboardDevice\` (+ explicit \`cdc.ncm/cdc.ecm/ethernet.asix\` pins, \`+65 KiB\` total) and ships \`docs/USB_HOST_DEBUG_SPEC.md\` covering phone/dev-board/PC debugging and the clean \`v0.16.0\` deferral of USB 3.0 SuperSpeed.
- **Platform Advances & Safety Gate Hardening (Waves 5–10 + Retrospective)**:
  - Bundles 16 MHz QUPv3 SE4 SE-DMA touch (\`1058→101 µs\`), rear GT9764 AF / runtime EEPROM cal / 5-CCT NEON Chromatix camera pipeline, explicit firmware 80% charge-limit unlock, curated \`v0.15.0..dev\` backports, and **60 automated hardware-pitfall guards** backed by **112 experiment records** and **\`98+13\` unit tests**.

### What's Included
- **5 Pre-built macOS arm64 Companion Utilities** (ad-hoc signed): \`EldenStatus.app\` + \`elden-refreshd\`, \`EldenKeyboard.app\` v3.4, \`elden-ota\`, \`elden-haptic\`, and \`EldenUnlock\`
- **Subsystem-Split \`v0.15.0\` Patch Series** (\`patches/v0.15.0-elden/01..08\`, ${PATCH_FILE_COUNT} files, pure text) + \`docs/USB_HOST_DEBUG_SPEC.md\` + bilingual \`README-TOOLKIT.md\`
- **Read-Only Pre-Flight & Restore Suite**: \`elden-sign-boot.py\`, \`check_firmware_pins.py\`, \`verify_release.py\`, \`restore_android_boot.sh\`

### Call for \`TB322FC 12+256\` Data / 征集 12+256 分区体检数据 ([Issue #1](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/1))
If you own a **TB322FC 12GB+256GB** (or another ZUXOS revision) and want to help add verified 256 GB partition templates without unlocking Bootloader, run the read-only checks in \`README-TOOLKIT.md\` and share the sanitized output on [Issue #1](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/1).

### Checksums (\`SHA-256\`)
\`\`\`text
$(cat "$OUT_DIR/SHA256SUMS.txt")
\`\`\`
EOF

ls -lh "$ARCHIVE" "$OUT_DIR/SHA256SUMS.txt" "$OUT_DIR/RELEASE_NOTES.md"
echo "PASS ✅ Packaged $ARCHIVE"
