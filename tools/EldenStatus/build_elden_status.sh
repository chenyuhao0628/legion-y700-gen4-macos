#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build EldenStatus.app v2.3.0 + elden-refreshd (arm64 macOS 27.3) for Lenovo Legion Y700 Gen 4 (TB322FC / elden).
#
# Usage:
#   bash tools/EldenStatus/build_elden_status.sh [--out <dir>]
#
# First-time install on tablet:
#   sudo install -m 755 build/elden-refreshd /usr/local/bin/elden-refreshd
#   sudo cp org.elden.refreshd.plist /Library/LaunchDaemons/org.elden.refreshd.plist
#   sudo launchctl bootstrap system /Library/LaunchDaemons/org.elden.refreshd.plist
#   cp -R build/EldenStatus.app /Applications/ && open /Applications/EldenStatus.app
#
# In-place update (leave existing LaunchAgent/LaunchDaemon plists untouched and avoid
# bootout/bootstrap so macOS BTM keeps the same UUID and does not stack duplicate alerts):
#   sudo install -m 755 build/elden-refreshd /usr/local/bin/elden-refreshd
#   sudo launchctl kickstart -k system/org.elden.refreshd
#   rsync -a --delete build/EldenStatus.app/ /Applications/EldenStatus.app/
#   launchctl kickstart -k gui/$(id -u)/org.elden.EldenStatus
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_DIR="$DIR/build"

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT_DIR="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,19p' "$0"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

APP="$OUT_DIR/EldenStatus.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers"

source "$DIR/../elden_codesign.sh"
SIGN_ID="$(elden_find_local_signing_id)"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleExecutable</key><string>EldenStatus</string>
  <key>CFBundleIdentifier</key><string>org.elden.EldenStatus</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>EldenStatus</string>
  <key>CFBundleDisplayName</key><string>Legion Y700 状态中心</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>2.4.0</string>
  <key>CFBundleVersion</key><string>240</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSAppleEventsUsageDescription</key><string>显示重启或关机确认窗口，以及在确认系统更新时请求管理员授权写入启动区。</string>
  <key>NSMicrophoneUsageDescription</key><string>按住语音按钮时录音，使用 TinyASR 在本机转成文字。</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

swiftc -O -target arm64-apple-macos15.0 \
  -framework AppKit -framework SwiftUI -framework Foundation -framework IOKit -framework SystemConfiguration \
  -framework Carbon -framework Security -framework CoreAudio -framework AudioToolbox \
  -import-objc-header "$DIR/../EldenLockSwitch.h" \
  "$DIR/../EldenLockBackdrop.swift" "$DIR/../EldenPluginContract.swift" "$DIR/CenterOverlayPacks.swift" "$DIR/AutomationEngine.swift" "$DIR/SlotManager.swift" "$DIR/PluginSupervisor.swift" \
  "$DIR/NPU.swift" "$DIR/SleepPolicy.swift" "$DIR/BootSwitch.swift" \
  "$DIR/../SystemUpdate.swift" "$DIR/LockWakeState.swift" "$DIR/EldenStatus.swift" -o "$APP/Contents/MacOS/EldenStatus"

ICON_DIR="$(mktemp -d)"
trap 'rm -rf "$ICON_DIR"' EXIT
mkdir "$ICON_DIR/AppIcon.iconset"
swift "$DIR/../EldenIcon.swift" EldenStatus "$ICON_DIR/AppIcon.iconset"
iconutil -c icns "$ICON_DIR/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

# Stage 1 microkernel helpers: bare Mach-O binaries under Contents/Helpers/ spawned via Process()
# so they inherit EldenStatus's single TCC Accessibility/PostEvent grant while retaining OS process isolation.
PAD_HELPER="$APP/Contents/Helpers/elden-pad-worker"
swiftc -O -target arm64-apple-macos15.0 -parse-as-library "$DIR/../EldenPluginContract.swift" "$DIR/EldenPad.swift" -o "$PAD_HELPER"

KB_DIR="$DIR/../EldenKeyboard"
if [ -f "$KB_DIR/EldenFullKeyboard.swift" ] && [ -f "$DIR/../TinyASR/native.sh" ]; then
  KBD_HELPER="$APP/Contents/Helpers/elden-kbd-worker"
  KBD_TARGET="${ELDEN_MACOS_TARGET:-arm64-apple-macos26.0}"
  KBD_SDK="$(xcrun --sdk macosx --show-sdk-path)"
  source "$DIR/../TinyASR/native.sh"
  cp "$tiny_src/LICENSE" "$APP/Contents/Resources/TinyASR-LICENSE.txt"
  cp "$KB_DIR/Pinyin.txt" "$KB_DIR/Lexicon-LICENSE.txt" "$APP/Contents/Resources/"
  swiftc "${tiny_flags[@]}" -parse-as-library -target "$KBD_TARGET" -sdk "$KBD_SDK" -O \
    "$DIR/../EldenPluginContract.swift" "$KB_DIR/KeyboardPackEngine.swift" \
    "$KB_DIR/EldenFullKeyboard.swift" "$KB_DIR/KeyClickPlayer.swift" "$KB_DIR/FocusPolicy.swift" \
    "$KB_DIR/FocusProbe.swift" "$KB_DIR/Lexicon.swift" "$KB_DIR/Preferences.swift" \
    "$KB_DIR/DoubaoVoice.swift" "$KB_DIR/ShortcutPad.swift" "$KB_DIR/NumberPad.swift" \
    "$KB_DIR/WingGeometry.swift" "$KB_DIR/SplitKeyboard.swift" "$KB_DIR/SymbolPager.swift" \
    -framework AppKit -framework CoreGraphics -framework Carbon -framework ApplicationServices \
    -framework AVFoundation -framework IOKit \
    -o "$KBD_HELPER"
  # Remove TinyASR archive paths from the Mach-O debug map before signing.
  xcrun strip -S "$KBD_HELPER"
fi

# Seal-sign helpers FIRST, then the host .app bundle so CodeResources stays intact for tccd inheritance.
elden_seal_sign_status_app "$APP" "$SIGN_ID"
echo "[OK] Built $APP ($(ls -lh "$APP/Contents/MacOS/EldenStatus" | awk '{print $5}'), sign=$SIGN_ID)"

DAEMON="$OUT_DIR/elden-refreshd"
cp "$DIR/elden-refreshd.swift" "$ICON_DIR/main.swift"
swiftc -O -target arm64-apple-macos15.0 \
  -framework Foundation -framework IOKit -framework CoreAudio \
  -import-objc-header "$DIR/../EldenLockSwitch.h" \
  "$DIR/../EldenKeyboard/FocusPolicy.swift" "$DIR/SleepPolicy.swift" "$DIR/SleepService.swift" \
  "$ICON_DIR/main.swift" -o "$DAEMON"
codesign --force --sign "$SIGN_ID" "$DAEMON"
echo "[OK] Built $DAEMON ($(ls -lh "$DAEMON" | awk '{print $5}'))"

WARMUP="$OUT_DIR/elden-shader-warmup"
swiftc -O -parse-as-library -target arm64-apple-macos15.0 \
  -framework AppKit -framework CoreImage -framework Foundation -framework Metal \
  "$DIR/EldenShaderWarmup.swift" -o "$WARMUP"
codesign --force --sign "$SIGN_ID" "$WARMUP"
echo "[OK] Built $WARMUP ($(ls -lh "$WARMUP" | awk '{print $5}'))"

NPU_DAEMON="$OUT_DIR/elden-npud"
xcrun clang++ -arch arm64 -mmacosx-version-min=15.0 -std=c++17 -O2 -Wall -Wextra -Werror \
  "$DIR/../EldenMetalNPU/runtime/npud.cpp" -o "$NPU_DAEMON" -framework IOKit -framework CoreFoundation
codesign --force --sign "$SIGN_ID" "$NPU_DAEMON"
echo "[OK] Built $NPU_DAEMON"
