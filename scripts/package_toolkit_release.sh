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
VERSION="v0.15.0-elden-toolkit3"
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
  "$STAGE/scripts" "$STAGE/config" "$STAGE/boards/elden" "$STAGE/patches"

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
for sub in ("scripts", "config", "boards", "patches"):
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

基于上游 \`onepluspad-2pro-macos\` **\`v0.15.0\`（\`c5dee36\` · TurnipMetal + 精选补丁）** 构建，实机验收基线 **\`636d5575\`**（\`gpu_touch_wifi_usb_s4b6b_dpuflip\`，实机自检 \`32/32\` PASS，内核 SIP \`0x86f\` / \`csrutil disabled\`）。

> **合规声明**：本 Release 仅包含 \`BSD-2-Clause-Patent\` 开源配套工具、只读安全校验脚本、板级配置和纯文本补丁，**不含**任何苹果 macOS 镜像或联想/高通专有固件。

### 相比 \`v0.14.1-elden-toolkit2\` 的核心更新
- **USB-C 外接 2K 显示器（原生双屏即插即用）**：长边 Type-C 接扩展坞/显示器自动点亮原生 \`2560×1440@60Hz\` 扩展屏，100% 硬件 UBWC 5.0 零拷贝直出（0 欠载 / 0 SMMU 错），支持物理热插拔自动恢复与插坞锁屏守护。
- **全面升级上游 \`v0.15.0\` TurnipMetal（\`c5dee36\`）**：Adreno 830 实测 **1.88 TFLOPS** FP32（冷启动 45 ms、提交延迟 21.9 µs），100% DPU UBWC 5.0 压缩零拷贝，Wi-Fi 6 PCIe0 MSI 零丢包，\`BOOT.BIN\` 瘦身 30 MB。
- **存储、触控、无线与多媒体全面进阶**：UFS 4.1 启用运行时 **WriteBooster** + Hibern8 守卫；触控升级 **QUPv3 GENI SE4 SE-DMA 16 MHz**（读包 \`1058→101 µs\`、冷唤醒 \`408→131 ms\`、AP501U 防误触）；双摄支持后置 GT9764 自动对焦、运行时 EEPROM 校准与 5 色温 NEON Chromatix；回移植 Wi-Fi DTIM 省电修复、蓝牙 BLE Subrating 屏蔽、KeyStore/SecureToken 修复、+7 按需系统 kext、GPU \`sgx\` 声明、VPU Open-GOP 修复与 DPU 直接夜览矩阵。
- **PD/PPS 68W 快充遥测、固件限充解除与低唤醒优化**：直充功率准确显示（双口实测可达 ~50W 入电池）；\`ErhaiPower\` + \`EldenStatus.app\` 自动识别固件 80% 充放保护并提供显式一键解除（\`0x31 prop=24=0\`，开机零自动写入）；UCSI/温控消抖消除后台刷屏与 \`powerd\` 广播风暴，\`EldenStatus\` 静置唤醒降至 0/10 s。

### 压缩包内容
- **5 套预编译 macOS arm64 配套工具**：\`EldenStatus.app\` + \`elden-refreshd\`、\`EldenKeyboard.app\` v3.4、\`elden-ota\`、\`elden-haptic\`、\`EldenUnlock\`
- **\`v0.15.0-elden\` 8 模块纯文本补丁集**（${PATCH_FILE_COUNT} 个文件，零二进制占位）+ 双语 \`README-TOOLKIT.md\`
- **刷前只读体检与无损还原脚本**：\`elden-sign-boot.py\`、\`check_firmware_pins.py\`、\`verify_release.py\`、\`restore_android_boot.sh\`

---

## Legion Y700 Gen 4 (\`TB322FC\` / \`elden\`) Toolkit Release — \`${VERSION}\`

Zero-proprietary-firmware toolkit release built on top of upstream \`onepluspad-2pro-macos\` **\`v0.15.0\` (\`c5dee36\`, TurnipMetal + curated backports)** and verified against hardware baseline **\`636d5575\`** (**\`gpu_touch_wifi_usb_s4b6b_dpuflip\`, \`32/32\` live selfcheck PASS, kernel SIP \`0x86f\` / \`csrutil disabled\`**).

> **Compliance Notice**: This release contains **only** \`BSD-2-Clause-Patent\` open-source utilities, read-only safety/verification scripts, board metadata, and pure-text subsystem patches. It contains **zero** Apple macOS binaries and **zero** Lenovo/Qualcomm proprietary firmware.

### What's New Since \`v0.14.1-elden-toolkit2\`
- **USB-C DisplayPort Alt-Mode Native 2K Dual-Display (Boot Plug-and-Play)**:
  - Clean-room long-edge USB-C DP bring-up (FSA4480 SBU + QMP DP PLL + HBR2×2 TPS3 + disjoint DPU \`CTL1+LM4+DMA0+INTF0\`) with **100% hardware UBWC 5.0 zero-copy direct flip** at \`2560×1440@60Hz\`, physical hot-unplug/replug, \`Sm8750DisplayFollow\`, and \`Sm8750Policy\` docked sleep guard.
- **Upstream \`v0.15.0\` TurnipMetal Rebase (\`c5dee36\`)**:
  - Adreno 830 TurnipMetal (45 ms cold open, 21.9 µs submit, **1.88 TFLOPS** FP32 FMA, 6 MiB LLCC + IFPC), 100% DPU UBWC 5.0 compressed scanout with 0 underruns, Wi-Fi PCIe0 MSI zero-loss IRQs, \`asmb\` SIP \`0x86f\` parity, and 30 MB smaller \`BOOT.BIN\`.
- **Storage, Touch 16 MHz SE-DMA, Dual-Camera ISP & Upstream Backports**:
  - UFS 4.1 runtime **WriteBooster** + Hibern8 resume guard; **QUPv3 GENI SE4 16 MHz SE-DMA** touch (\`1058→101 µs\` read, \`408→131 ms\` cold-wake, AP501U palm rejection); Rear **GT9764 VCM AF (NEON CDAF)**, runtime **EEPROM cal**, & **5-CCT Chromatix**; curated backports for Wi-Fi DTIM PS fix, BT BLE subrating disable, KeyStore/SecureToken, +7 on-demand Apple KC kexts, \`ml-timeout-debug-ack=0\`, GPU \`AppleARMIODevice\`/\`sgx\`, VPU Open-GOP seek, and direct location-9 DPU Night Shift.
- **PD/PPS 68 W Direct-Charge Telemetry, Firmware Limit Unlock & Idle Wakeup Cleanup**:
  - Accurate ~50 W direct-charge wattage telemetry on both USB-C ports, BATTMGR \`0x30 prop=24..26\` firmware charge-limit detection & explicit one-click unlock (\`0x31 prop=24=0\`, 0 boot auto-writes), zero UCSI/thermal flapping (0 steady-state \`poweradapter\` broadcasts/30 s), and 0/10 s idle wakeups in \`EldenStatus.app\`.

### What's Included
- **5 Pre-built macOS arm64 Companion Utilities** (ad-hoc signed): \`EldenStatus.app\` + \`elden-refreshd\`, \`EldenKeyboard.app\` v3.4, \`elden-ota\`, \`elden-haptic\`, and \`EldenUnlock\`
- **Subsystem-Split \`v0.15.0\` Patch Series** (\`patches/v0.15.0-elden/01..08\`, ${PATCH_FILE_COUNT} files, pure text) + bilingual \`README-TOOLKIT.md\`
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
