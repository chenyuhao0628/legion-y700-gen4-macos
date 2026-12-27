#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build EldenStatus.app v2.2.0 + elden-refreshd (arm64 macOS 27.3) for Lenovo Legion Y700 Gen 4 (TB322FC / elden).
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
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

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
  <key>CFBundleShortVersionString</key><string>2.2.0</string>
  <key>CFBundleVersion</key><string>220</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSAppleEventsUsageDescription</key><string>点按电源菜单后显示系统的重新启动或关机确认窗口。</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

swiftc -O -target arm64-apple-macos15.0 \
  -framework AppKit -framework Foundation -framework IOKit -framework SystemConfiguration \
  "$DIR/../EldenLockBackdrop.swift" "$DIR/EldenStatus.swift" -o "$APP/Contents/MacOS/EldenStatus"

install -m 755 "$DIR/Pattern.command" "$APP/Contents/Resources/Pattern.command"
ICON_DIR="$(mktemp -d)"
trap 'rm -rf "$ICON_DIR"' EXIT
mkdir "$ICON_DIR/AppIcon.iconset"
swift "$DIR/../EldenIcon.swift" EldenStatus "$ICON_DIR/AppIcon.iconset"
iconutil -c icns "$ICON_DIR/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
PAD="$APP/Contents/PlugIns/EldenPad.app"
mkdir -p "$PAD/Contents/MacOS"
cat > "$PAD/Contents/Info.plist" <<'PADINFO'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>EldenPad</string>
<key>CFBundleIdentifier</key><string>org.elden.EldenPad</string>
<key>CFBundleName</key><string>EldenPad</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PADINFO
swiftc -O -target arm64-apple-macos15.0 "$DIR/EldenPad.swift" -o "$PAD/Contents/MacOS/EldenPad"
codesign --force --sign - "$PAD"
codesign --force --sign - "$APP"
echo "[OK] Built $APP ($(ls -lh "$APP/Contents/MacOS/EldenStatus" | awk '{print $5}'))"

DAEMON="$OUT_DIR/elden-refreshd"
swiftc -O -target arm64-apple-macos15.0 \
  -framework Foundation -framework IOKit \
  "$DIR/elden-refreshd.swift" -o "$DAEMON"
codesign --force --sign - "$DAEMON"
echo "[OK] Built $DAEMON ($(ls -lh "$DAEMON" | awk '{print $5}'))"
