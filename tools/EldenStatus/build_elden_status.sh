#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build EldenStatus.app (arm64 macOS 27.3) for Lenovo Legion Y700 Gen 4 (TB322FC / elden).
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$DIR/build/EldenStatus.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleExecutable</key><string>EldenStatus</string>
  <key>CFBundleIdentifier</key><string>org.elden.EldenStatus</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>EldenStatus</string>
  <key>CFBundleDisplayName</key><string>Legion Y700 状态中心</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

swiftc -O -target arm64-apple-macos15.0 \
  -framework AppKit -framework Foundation -framework IOKit -framework SystemConfiguration \
  "$DIR/EldenStatus.swift" -o "$APP/Contents/MacOS/EldenStatus"

codesign --force --sign - "$APP"
echo "[OK] Built $APP ($(ls -lh "$APP/Contents/MacOS/EldenStatus" | awk '{print $5}'))"

DAEMON="$DIR/build/elden-refreshd"
swiftc -O -target arm64-apple-macos15.0 \
  -framework Foundation -framework IOKit \
  "$DIR/elden-refreshd.swift" -o "$DAEMON"
codesign --force --sign - "$DAEMON"
echo "[OK] Built $DAEMON ($(ls -lh "$DAEMON" | awk '{print $5}'))"
