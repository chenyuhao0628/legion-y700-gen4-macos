#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build EldenPower.app + elden-powerd (arm64 macOS 15+) for Lenovo Legion Y700 Gen 4 (TB322FC / elden).
#
# Usage:
#   bash tools/EldenPower/build_elden_power.sh [--out <dir>]
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_DIR="$DIR/build"

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT_DIR="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,8p' "$0"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

APP="$OUT_DIR/EldenPower.app"
mkdir -p "$OUT_DIR/cache" "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Prefer a SDK matching the installed Swift compiler (CLT 26.5 SDK is known-good on macOS 27.3).
SDK="${ELDEN_SDK:-}"
if [ -z "$SDK" ]; then
  for cand in /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk \
              /Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk; do
    if [ -d "$cand" ]; then SDK="$cand"; break; fi
  done
fi
SDK_FLAGS=()
if [ -n "$SDK" ]; then SDK_FLAGS=(-sdk "$SDK"); fi

export CLANG_MODULE_CACHE_PATH="$OUT_DIR/cache"
export SWIFT_MODULE_CACHE_PATH="$OUT_DIR/cache"
export TMPDIR="$OUT_DIR"

echo "[1/4] Building elden-powerd"
swiftc -O -swift-version 5 -parse-as-library "${SDK_FLAGS[@]}" -target arm64-apple-macos15.0 \
  -framework Foundation -framework IOKit \
  "$DIR/PowerCore.swift" "$DIR/elden-powerd.swift" \
  -o "$OUT_DIR/elden-powerd"

echo "[2/4] Building EldenPower.app"
swiftc -O -swift-version 5 -parse-as-library "${SDK_FLAGS[@]}" -target arm64-apple-macos15.0 \
  -framework SwiftUI -framework AppKit -framework Foundation \
  "$DIR/PowerCore.swift" "$DIR/EldenPowerApp.swift" \
  -o "$APP/Contents/MacOS/EldenPower"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleExecutable</key><string>EldenPower</string>
  <key>CFBundleIdentifier</key><string>org.elden.EldenPower</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>EldenPower</string>
  <key>CFBundleDisplayName</key><string>EldenPower 性能调校</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>100</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleIconFile</key><string>AppIcon</string>
</dict>
</plist>
PLIST

echo "[3/4] Building icon"
ICON_DIR="$(mktemp -d)"
trap 'rm -rf "$ICON_DIR"' EXIT
if swiftc "${SDK_FLAGS[@]}" -framework AppKit "$DIR/IconGen.swift" -o "$OUT_DIR/icongen" 2>/dev/null; then
  "$OUT_DIR/icongen" "$ICON_DIR/AppIcon.iconset"
  iconutil -c icns "$ICON_DIR/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
fi

echo "[4/4] Signing"
codesign --force --sign - "$OUT_DIR/elden-powerd" >/dev/null
codesign --force --sign - "$APP" >/dev/null

echo "[OK] Built $APP"
echo "[OK] Built $OUT_DIR/elden-powerd"
