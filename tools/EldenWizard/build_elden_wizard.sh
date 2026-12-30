#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build native macOS AppKit + WKWebView shell (EldenWizard.app) for the Y700 Gen 4 graphical wizard.
#
# Usage:
#   bash tools/EldenWizard/build_elden_wizard.sh [--out <dir>]
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$DIR/../.." && pwd)"
OUT_DIR="$DIR/build"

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

ARCH="$(uname -m)"
if [[ "$ARCH" != "arm64" && "$ARCH" != "x86_64" ]]; then
  echo "Unsupported macOS arch: $ARCH" >&2
  exit 1
fi

APP="$OUT_DIR/EldenWizard.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleExecutable</key><string>EldenWizard</string>
  <key>CFBundleIdentifier</key><string>org.elden.EldenWizard</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>EldenWizard</string>
  <key>CFBundleDisplayName</key><string>Y700 四代安装向导</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.5</string>
  <key>CFBundleVersion</key><string>105</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

swiftc -O -target "${ARCH}-apple-macos13.0" \
  -framework AppKit -framework WebKit -framework Foundation \
  "$DIR/EldenWizard.swift" -o "$APP/Contents/MacOS/EldenWizard"

ICON_DIR="$(mktemp -d)"
trap 'rm -rf "$ICON_DIR"' EXIT
mkdir "$ICON_DIR/AppIcon.iconset"
swift "$DIR/WizardIcon.swift" "$ICON_DIR/AppIcon.iconset"
iconutil -c icns "$ICON_DIR/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

codesign --force --sign - "$APP"
echo "[OK] Built $APP ($(ls -lh "$APP/Contents/MacOS/EldenWizard" | awk '{print $5}'))"
