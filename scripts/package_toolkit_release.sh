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
# Legion Y700 Gen 4 (TB322FC / elden) Companion Toolkit (${VERSION})

**Zero proprietary binaries included**: This archive contains ONLY open-source
(\`BSD-2-Clause-Patent\`) macOS arm64 companion utilities, read-only pre-flight
verification scripts, board metadata, and pure-text subsystem patches on top of
upstream \`onepluspad-2pro-macos\` \`v0.15.0\` (\`c5dee36\`).

It contains **NO** Apple macOS images/kernels/frameworks, **NO** Lenovo/Qualcomm
firmware blobs, and **NO** Firehose programmers.

## Quick Read-Only Pre-Flight Check (for 12+256 / 16+512 TB322FC users)

Before modifying any partition on your tablet, back up your stock \`boot_a.img\`
and LUN0 GPT table, then run:

\`\`\`bash
python3 scripts/elden-sign-boot.py verify <your-stock-boot_a.img>
python3 scripts/check_firmware_pins.py --fw-root <your-extracted-fw-dir> --require-video --require-audio
\`\`\`

## Included macOS arm64 Utilities (\`tools/\`)

- \`tools/EldenStatus/EldenStatus.app\` + \`elden-refreshd\`: Menu bar control center (60–165 Hz, 80%/40–60%/bypass charge limit, 4-level rear torch, rotation lock, dual USB-C & thermal telemetry)
- \`tools/EldenKeyboard/EldenKeyboard.app\`: 6-row Liquid Glass floating keyboard (Kernel Virtual HID, zero TCC prompts)
- \`tools/EldenOta/elden-ota\` + \`org.elden.boot-healthy.plist\`: Atomic on-device \`BOOT.BIN\` updater & UEFI \`BOOT.PREV.BIN\` auto-rollback helper
- \`tools/EldenHaptics/elden-haptic\`: Zero-sudo dual AW86937 linear haptics CLI
- \`tools/EldenUnlock/\`: PIN/pattern touch lockscreen AuthorizationPlugin + 1-second \`restore_authdb.sh\` recovery

## Applying the Subsystem Patch Series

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
## Legion Y700 Gen 4 (\`TB322FC\` / \`elden\`) Toolkit Release — \`${VERSION}\`

Zero-proprietary-firmware toolkit release built on top of upstream \`onepluspad-2pro-macos\` **\`v0.15.0\` (\`c5dee36\`, TurnipMetal)** and verified against hardware baseline **\`3fa7608f\`** (**\`gpu_touch_wifi_usb_s4b6b_dpuflip\`, kernel SIP \`0x86f\` / \`csrutil disabled\`**).

> **Compliance Notice**: This release contains **only** \`BSD-2-Clause-Patent\` open-source utilities, read-only safety/verification scripts, board metadata, and pure-text subsystem patches. It contains **zero** Apple macOS binaries and **zero** Lenovo/Qualcomm proprietary firmware.

### What's New Since \`v0.14.1-elden-toolkit2\`
- **USB-C DisplayPort Alt-Mode Native 2K Dual-Display (Boot Plug-and-Play)**:
  - Clean-room long-edge USB-C DP bring-up (FSA4480 break-before-make SBU + QMP DP PLL + HBR2×2 TPS3 link training + disjoint DPU \`CTL1+LM4+DMA0+INTF0\` pipeline) with **100% hardware UBWC 5.0 zero-copy direct flip** at \`2560×1440@60Hz\`, physical hot-unplug/replug, HDMI 1.4 TMDS \`<=297 MHz\` filtering, \`Sm8750DisplayFollow\`, and \`Sm8750Policy\` docked sleep guard (prevents \`AppleUSBXHCI\` 32 s WDT hang while preserving full undocked \`s2idle state=3\` deep sleep: 29.46 s, \`cxsd/ddr\` 22 entries / 27.5 s, 0.55 s wake).
- **Upstream \`v0.15.0\` TurnipMetal Rebase (\`c5dee36\`)**:
  - Adreno 830 TurnipMetal (45 ms cold open, 21.9 µs submit, **1.88 TFLOPS** FP32 FMA, 6 MiB LLCC + IFPC), 100% DPU UBWC 5.0 compressed scanout with 0 underruns, Wi-Fi PCIe0 MSI zero-loss IRQs, \`asmb\` SIP \`0x86f\` parity, and 30 MB smaller \`BOOT.BIN\`.
- **PD/PPS 68 W Direct-Charge Power Telemetry Fix**:
  - Fixed \`PowerSourceMap.h\` and \`EldenStatus.app\` so ADSP 2:1 charge-pump direct-charge reports real battery/adapter wattage (verified up to ~50 W net battery charge on both USB-C ports).

### What's Included
- **5 Pre-built macOS arm64 Companion Utilities** (ad-hoc signed):
  - \`EldenStatus.app\` + \`elden-refreshd\` (60–165 Hz adaptive refresh, 80%/40–60%/bypass charge limit, 4-level rear torch, rotation lock, live PD/PPS dual-port power & thermal readout)
  - \`EldenKeyboard.app\` v3.4 (6-row Liquid Glass floating keyboard via Kernel Virtual HID)
  - \`elden-ota\` + \`org.elden.boot-healthy.plist\` (atomic on-device ESP updater with UEFI \`BOOT.PREV.BIN\` auto-rollback)
  - \`elden-haptic\` (zero-sudo dual AW86937 linear haptics CLI)
  - \`EldenUnlockPlugin.bundle\` + \`elden-unlockd\` + \`elden-unlock-ctl\` + \`restore_authdb.sh\`
- **Subsystem-Split \`v0.15.0\` Patch Series** (\`patches/v0.15.0-elden/01..08\`, ${PATCH_FILE_COUNT} files, pure text, 0 binary placeholders)
- **Read-Only Pre-Flight Diagnostic Suite** (\`elden-sign-boot.py\`, \`check_firmware_pins.py\`, \`verify_release.py\`, \`restore_android_boot.sh\`)

### Call for \`TB322FC 12+256\` & External Verification Data (Issue #1)
If you own a **TB322FC 12GB+256GB** (or another ZUXOS revision) and want to help add verified 256 GB partition templates without unlocking Bootloader, please run the read-only checks in \`README-TOOLKIT.md\` and share the non-sensitive output on [Issue #1](https://github.com/chenyuhao0628/legion-y700-gen4-macos/issues/1).

### Checksums (\`SHA-256\`)
\`\`\`text
$(cat "$OUT_DIR/SHA256SUMS.txt")
\`\`\`
EOF

ls -lh "$ARCHIVE" "$OUT_DIR/SHA256SUMS.txt" "$OUT_DIR/RELEASE_NOTES.md"
echo "PASS ✅ Packaged $ARCHIVE"
