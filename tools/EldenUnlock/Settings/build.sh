#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app="${1:?provide a build output directory}/EldenUnlock.app"
icons=$(mktemp -d)
trap 'rm -rf "$icons"' EXIT
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$icons/AppIcon.iconset"
swiftc -O -parse-as-library -target arm64-apple-macos26.0 \
    "$here/SettingsSession.swift" "$here/UnlockDigits.swift" "$here/AdminSettings.swift" "$here/Authorization.swift" "$here/EldenUnlock.swift" "$here/UnlockService.swift" "$here/../Plugin/EldenLockscreenTheme.swift" "$here/../Plugin/EldenFaceIndicator.swift" "$here/../Plugin/EldenPatternGridView.swift" \
    -o "$app/Contents/MacOS/EldenUnlock"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>org.elden.EldenUnlock</string>
    <key>CFBundleName</key><string>EldenUnlock</string>
    <key>CFBundleExecutable</key><string>EldenUnlock</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>NSCameraUsageDescription</key><string>仅在确认录入时，通过平板的解锁服务使用前置摄像头。</string>
</dict></plist>
PLIST
swift "$here/../../EldenIcon.swift" EldenUnlock "$icons/AppIcon.iconset"
iconutil -c icns "$icons/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
codesign --force --options runtime --sign "${ELDEN_CODESIGN_ID:--}" "$app"
codesign --verify --deep --strict "$app"
