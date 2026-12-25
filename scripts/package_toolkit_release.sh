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
VERSION="v0.15.0-elden-toolkit4.1"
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

### 1. 包含的 5 套预编译 macOS arm64 配套工具（\`tools/\`）
- \`tools/EldenStatus/EldenStatus.app\` + \`elden-refreshd\`：菜单栏控制中心（60–165Hz 自适应刷新率、80%/40–60%/旁路充放保护、固件限充检测与一键解除、四档手电筒、旋转锁、PD/PPS 双口功率与温控实时显示）
- \`tools/EldenKeyboard/EldenKeyboard.app\`：8.8 寸屏专用 6 行液态玻璃浮动软键盘（内核虚拟 HID，免辅助功能弹窗）
- \`tools/EldenOta/elden-ota\` + \`org.elden.boot-healthy.plist\`：免 9008 机内 \`BOOT.BIN\` 原子级更新与 \`BOOT.PREV.BIN\` 自动回滚工具
- \`tools/EldenHaptics/elden-haptic\`：免 sudo 双线性马达震动反馈命令行工具
- \`tools/EldenUnlock/\`：触控 PIN/图案锁屏插件 + 1 秒还原脚本 \`restore_authdb.sh\`
- \`docs/TROUBLESHOOTING.md\`：刷前诊断、AVB \`rollback_index\`（Android 15/16）、固件指纹与分区 QDL 报错速查排障手册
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
- \`docs/TROUBLESHOOTING.md\`: Troubleshooting guide for AVB \`rollback_index\` (Android 15/16), firmware pins, and QDL/partition errors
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

基于上游 \`onepluspad-2pro-macos\` **\`v0.15.0\`（\`c5dee36\` · TurnipMetal + Waves 1–19）** 构建，实机验收基线 **\`1dad30f0\`**（\`gpu_touch_wifi_usb_s4b6b_dpuflip\`，实机自检 \`33/33\` PASS，内核 SIP \`0x86f\` / \`csrutil disabled\`，零专有二进制）。

> **合规声明**：本 Release 仅包含 \`BSD-2-Clause-Patent\` 开源配套工具、只读安全校验脚本、板级配置和纯文本补丁，**不含**任何苹果 macOS 镜像或联想/高通专有固件。

### 相比 \`v0.15.0-elden-toolkit4\` 的增量更新
- **刷前诊断脚本全面升级 & 新增排障手册（\`2392e89\`）**：
  - \`scripts/elden-sign-boot.py\` 新增只读全量 \`inspect\` 与 Android 15/16 \`rollback_index\` 排查指引（避免在 \`rb != 0\` 时盲目报错，给出降级或原厂继承安全路线）；
  - \`scripts/check_firmware_pins.py\` 增强固件缺失/错配提示（明确区分 \`modem_a\` Wi-Fi 固件与 \`vendor_a\` GPU/VPU/触控/功放固件及 \`erhai\` 禁用拦截）；
  - \`scripts/verify_release.py\` 升级 **320 项 \`boot-args\` 白名单**校验，更早拦截拼写错误或危险内核参数；
  - 工具包同步内置全新 **\`docs/TROUBLESHOOTING.md\`**，与 \`docs/USB_HOST_DEBUG_SPEC.md\` 共同作为开箱排障文档。
- **重写面向玩家的中英双语 README（\`81fdb61\`）**：聚焦上手路径、设备支持矩阵、风险提示与刷前体检入口，降低首次折腾门槛。
- **GitHub Actions 实跑 149/149 项上游 C/C++ ASan+UBSan 主机单测全绿（\`ea8fc7f\` / \`ebf2f2d\`）**：每次提交均在上游 \`c5dee36\` 干净应用全部 8 个补丁模块并启用 ASan+UBSan 运行 **149/149** 项 C/C++ 主机单测，与 \`verify\` 及 \`macos-tools\` 编译任务共同构成全绿 CI 门禁。
- **继承硬件实测基线 \`KNOWN_GOOD 1dad30f0\`（Waves 1–19）**：完整包含短边 USB-C（\`connector 2\` / \`TLMM GPIO 29\`）动态切换 USB 2.0 Host 与长边 PD 充电自动共存（含 \`EldenStatus\` 3 档路由开关）、TurnipMetal \`MTLTextureUsageUnknown\` 修复（解决 Photo Booth 实时预览黑屏）与前后双摄 \`90°/270°\` 随屏方向实时自动旋转、原生系统设置 \`60 / 90 / 120 / 144 / 165 Hz\` 5 档刷新率与 \`s2idle\` 深睡保持、内核 DP 音频 Gate A 零回归、UFS 4.1 pri-93 高优队列（\`140K IOPS\`）、Wi-Fi 6 1-copy 直写 DMA TX、智能 VRR 与 P8 温控平滑、USB-C 主机调试 kext 闭环及 5 套 arm64 配套工具。

### 压缩包内容
- **5 套预编译 macOS arm64 配套工具**：\`EldenStatus.app\` + \`elden-refreshd\`、\`EldenKeyboard.app\` v3.4、\`elden-ota\`、\`elden-haptic\`、\`EldenUnlock\`
- **\`v0.15.0-elden\` 8 模块纯文本补丁集**（${PATCH_FILE_COUNT} 个文件，零二进制占位）+ **\`docs/TROUBLESHOOTING.md\`** + \`docs/USB_HOST_DEBUG_SPEC.md\` + 双语 \`README-TOOLKIT.md\`
- **升级版刷前只读体检与无损还原脚本**：\`elden-sign-boot.py\`、\`check_firmware_pins.py\`、\`verify_release.py\`、\`restore_android_boot.sh\`

---

## Legion Y700 Gen 4 (\`TB322FC\` / \`elden\`) Toolkit Release — \`${VERSION}\`

Zero-proprietary-firmware toolkit release built on top of upstream \`onepluspad-2pro-macos\` **\`v0.15.0\` (\`c5dee36\`, TurnipMetal + Waves 1–19)** and verified against hardware baseline **\`1dad30f0\`** (**\`gpu_touch_wifi_usb_s4b6b_dpuflip\`, \`33/33\` live selfcheck PASS, kernel SIP \`0x86f\` / \`csrutil disabled\`, zero proprietary binaries**).

> **Compliance Notice**: This release contains **only** \`BSD-2-Clause-Patent\` open-source utilities, read-only safety/verification scripts, board metadata, and pure-text subsystem patches. It contains **zero** Apple macOS binaries and **zero** Lenovo/Qualcomm proprietary firmware.

### What's New Since \`v0.15.0-elden-toolkit4\`
- **Upgraded Pre-Flash Diagnostics & Newly Bundled Troubleshooting Guide (\`2392e89\`)**:
  - \`scripts/elden-sign-boot.py\`: adds read-only \`inspect\` mode with actionable AVB \`rollback_index\` / pubkey guidance across Android 15 (\`1.5.10.096\`) and Android 16 ZUXOS builds.
  - \`scripts/check_firmware_pins.py\`: clearer diagnostics distinguishing \`modem_a\` Wi-Fi firmware from \`vendor_a\` GPU/VPU/touch/audio blobs and banned OnePlus (\`erhai\`) firmware hits.
  - \`scripts/verify_release.py\`: adds a **320-key \`boot-args\` allowlist** to catch typos and unsafe boot arguments before flashing.
  - Newly bundles **\`docs/TROUBLESHOOTING.md\`** alongside \`docs/USB_HOST_DEBUG_SPEC.md\` inside the release archive.
- **Rewritten Player-Facing Bilingual READMEs (\`81fdb61\`)**: streamlined onboarding, hardware capability overview, and safety-first pre-flight instructions in both Chinese and English.
- **Verified by Live GitHub Actions CI — 149/149 C/C++ ASan+UBSan Upstream Host Tests (\`ea8fc7f\`, \`ebf2f2d\`)**: cleanly applies all 8 subsystem patches onto upstream \`c5dee36\` and passes **149/149** C/C++ ASan+UBSan host tests in CI alongside \`verify\` and \`macos-tools\`.
- **Built on Hardware-Verified \`KNOWN_GOOD 1dad30f0\` (Waves 1–19)**: adds short-edge USB-C (\`connector 2\` / \`TLMM GPIO 29\`) dynamic USB 2.0 Host switching with automatic long-edge PD charging coexistence & \`EldenStatus\` 3-mode routing toggle, TurnipMetal \`MTLTextureUsageUnknown\` resolution (fixing Photo Booth black preview) plus live \`90°/270°\` display-following auto-rotate for both Front & Rear cameras, and carries forward native 5-rate (\`60–165 Hz\`) System Settings refresh switching with \`s2idle\` persistence, DP audio Gate A zero-regression, UFS 4.1 pri-93 (\`140K IOPS\`), Wi-Fi 6 1-copy direct-DMA TX, Smart VRR & P8 thermal smoothing, and USB-C host debug kexts.

### What's Included
- **5 Pre-built macOS arm64 Companion Utilities** (ad-hoc signed): \`EldenStatus.app\` + \`elden-refreshd\`, \`EldenKeyboard.app\` v3.4, \`elden-ota\`, \`elden-haptic\`, and \`EldenUnlock\`
- **Subsystem-Split \`v0.15.0\` Patch Series** (\`patches/v0.15.0-elden/01..08\`, ${PATCH_FILE_COUNT} files, pure text) + **\`docs/TROUBLESHOOTING.md\`** + \`docs/USB_HOST_DEBUG_SPEC.md\` + bilingual \`README-TOOLKIT.md\`
- **Upgraded Read-Only Pre-Flight & Restore Suite**: \`elden-sign-boot.py\`, \`check_firmware_pins.py\`, \`verify_release.py\`, \`restore_android_boot.sh\`

### Call for \`TB322FC 12+256\` Data / 征集 12+256 分区体检数据 ([Issue #1](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/1))
If you own a **TB322FC 12GB+256GB** (or another ZUXOS revision) and want to help add verified 256 GB partition templates without unlocking Bootloader, run the read-only checks in \`README-TOOLKIT.md\` and share the sanitized output on [Issue #1](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/1).

### Checksums (\`SHA-256\`)
\`\`\`text
$(cat "$OUT_DIR/SHA256SUMS.txt")
\`\`\`
EOF

ls -lh "$ARCHIVE" "$OUT_DIR/SHA256SUMS.txt" "$OUT_DIR/RELEASE_NOTES.md"
echo "PASS ✅ Packaged $ARCHIVE"
