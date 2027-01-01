#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build standalone EldenKeyboard.app v3.4 (Full 6-Row Mac Liquid Glass Floating Keyboard + Kernel Virtual HID).
#
# Usage:
#   bash tools/EldenKeyboard/build_elden_keyboard.sh [--out <dir>]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_DIR="$SCRIPT_DIR/build"

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT_DIR="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,6p' "$0"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

APP="$OUT_DIR/EldenKeyboard.app"

if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi
unset SDKROOT
SDK="${ELDEN_MACOS_SDK:-$(xcrun --sdk macosx --show-sdk-path)}"
TARGET="${ELDEN_MACOS_TARGET:-arm64-apple-macos26.0}"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "[1/2] Compiling EldenKeyboard v3.4 (Full 6-Row Mac Liquid Glass + Kernel Virtual HID)..."
source "$SCRIPT_DIR/../TinyASR/native.sh"
cp "$tiny_src/LICENSE" "$APP/Contents/Resources/TinyASR-LICENSE.txt"
swiftc "${tiny_flags[@]}" -parse-as-library -target "$TARGET" -sdk "$SDK" -O \
  "$SCRIPT_DIR/../EldenPluginContract.swift" "$SCRIPT_DIR/KeyboardPackEngine.swift" \
  "$SCRIPT_DIR/EldenFullKeyboard.swift" "$SCRIPT_DIR/KeyClickPlayer.swift" "$SCRIPT_DIR/FocusPolicy.swift" "$SCRIPT_DIR/FocusProbe.swift" "$SCRIPT_DIR/Lexicon.swift" "$SCRIPT_DIR/Preferences.swift" "$SCRIPT_DIR/DoubaoVoice.swift" "$SCRIPT_DIR/ShortcutPad.swift" "$SCRIPT_DIR/NumberPad.swift" "$SCRIPT_DIR/WingGeometry.swift" "$SCRIPT_DIR/SplitKeyboard.swift" "$SCRIPT_DIR/SymbolPager.swift" \
  -framework AppKit -framework CoreGraphics -framework Carbon -framework ApplicationServices -framework AVFoundation -framework IOKit \
  -o "$APP/Contents/MacOS/EldenKeyboard"
# TinyASR's static archive leaves absolute build paths in Mach-O OSO entries.
# Remove the debug map before signing the app for the factory Toolbox.
xcrun strip -S "$APP/Contents/MacOS/EldenKeyboard"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>EldenKeyboard</string>
    <key>CFBundleIdentifier</key>
    <string>org.elden.EldenKeyboard</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>EldenKeyboard</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>3.4</string>
    <key>CFBundleVersion</key>
    <string>34</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key><string>按住语音按钮时录音，使用 TinyASR 在本机转成文字。</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

cp "$SCRIPT_DIR/Pinyin.txt" "$SCRIPT_DIR/Lexicon-LICENSE.txt" "$APP/Contents/Resources/"

source "$SCRIPT_DIR/../elden_codesign.sh"
SIGN_ID="$(elden_find_local_signing_id)"
echo "[2/2] Signing EldenKeyboard.app ($SIGN_ID)..."
ICON_DIR="$(mktemp -d)"
trap 'rm -rf "$ICON_DIR"' EXIT
mkdir "$ICON_DIR/AppIcon.iconset"
swift "$SCRIPT_DIR/../EldenIcon.swift" EldenKeyboard "$ICON_DIR/AppIcon.iconset"
iconutil -c icns "$ICON_DIR/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign "$SIGN_ID" --deep "$APP"
ls -lh "$APP/Contents/MacOS/EldenKeyboard"
echo "PASS ✅ Built $APP"
