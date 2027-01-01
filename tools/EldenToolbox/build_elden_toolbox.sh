#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build, unit-test & ad-hoc sign standalone EldenToolbox.app (arm64 macOS 26.0+)
# for Lenovo Legion Y700 Gen 4 (TB322FC / elden).
#
# Usage:
#   bash tools/EldenToolbox/build_elden_toolbox.sh [--out <dir>] [--skip-tests]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
OUT_DIR=""
SKIP_TESTS=0

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT_DIR="$2"; shift 2 ;;
    --skip-tests) SKIP_TESTS=1; shift ;;
    -h|--help)
      sed -n '2,7p' "$0"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

[ -z "$OUT_DIR" ] && OUT_DIR="$REPO_ROOT/.build/EldenToolbox"
APP="$OUT_DIR/EldenToolbox.app"

unset SDKROOT
if [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi
SDK="$(xcrun --sdk macosx --show-sdk-path)"
TARGET="${ELDEN_MACOS_TARGET:-arm64-apple-macos26.0}"

mkdir -p "$OUT_DIR"

if [ "$SKIP_TESTS" -eq 0 ]; then
  echo "==> [0/3] Running host unit tests (EldenToolbox permission & routing engine)..."
  swiftc -parse-as-library -target "$TARGET" -sdk "$SDK" \
    "$SCRIPT_DIR/../SystemUpdate.swift" "$SCRIPT_DIR/../EldenPluginContract.swift" "$SCRIPT_DIR/ToolboxUpdates.swift" "$SCRIPT_DIR/PluginStore.swift" \
    "$SCRIPT_DIR/ToolboxModels.swift" "$SCRIPT_DIR/ToolboxScanner.swift" "$SCRIPT_DIR/DeviceConnect.swift" "$SCRIPT_DIR/tests/test_elden_toolbox.swift" \
    -framework Security -o "$OUT_DIR/test_elden_toolbox"
  "$OUT_DIR/test_elden_toolbox"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "==> [1/3] Compiling EldenToolbox.app..."
swiftc -parse-as-library -whole-module-optimization -target "$TARGET" -sdk "$SDK" -O \
  "$SCRIPT_DIR/../SystemUpdate.swift" "$SCRIPT_DIR/../EldenPluginContract.swift" "$SCRIPT_DIR/ToolboxUpdates.swift" "$SCRIPT_DIR/PluginStore.swift" \
  "$SCRIPT_DIR/ToolboxModels.swift" "$SCRIPT_DIR/ToolboxScanner.swift" "$SCRIPT_DIR/DeviceConnect.swift" "$SCRIPT_DIR/EldenToolboxApp.swift" \
  -framework AppKit -framework SwiftUI -framework Foundation -framework Security \
  -o "$APP/Contents/MacOS/EldenToolbox"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>Elden 工具箱</string>
    <key>CFBundleExecutable</key>
    <string>EldenToolbox</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>org.elden.EldenToolbox</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>EldenToolbox</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.3</string>
    <key>CFBundleVersion</key>
    <string>103</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>在确认安装系统更新时请求管理员授权写入启动区，以及弹出重启确认。</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>Elden 插件与主题包</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>CFBundleTypeExtensions</key><array><string>eldenpack</string></array>
            <key>LSItemContentTypes</key><array><string>org.elden.pack</string></array>
            <key>LSHandlerRank</key><string>Alternate</string>
        </dict>
    </array>
    <key>UTExportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key><string>org.elden.pack</string>
            <key>UTTypeDescription</key><string>Elden 插件与主题包</string>
            <key>UTTypeConformsTo</key><array><string>public.zip-archive</string></array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key><array><string>eldenpack</string></array>
            </dict>
        </dict>
    </array>
</dict>
</plist>
PLIST

echo "==> [2/3] Generating icon, bundling diagnostics helper & signing EldenToolbox.app..."
if [ -f "$REPO_ROOT/scripts/collect_blackbox_logs.sh" ]; then
  cp "$REPO_ROOT/scripts/collect_blackbox_logs.sh" "$APP/Contents/Resources/collect_blackbox_logs.sh"
  chmod 755 "$APP/Contents/Resources/collect_blackbox_logs.sh"
fi
ICON_DIR="$(mktemp -d)"
trap 'rm -rf "$ICON_DIR"' EXIT
mkdir "$ICON_DIR/AppIcon.iconset"
swift "$SCRIPT_DIR/../EldenIcon.swift" EldenToolbox "$ICON_DIR/AppIcon.iconset"
iconutil -c icns "$ICON_DIR/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

SIGN_ID="${ELDEN_CODESIGN_ID:--}"
codesign --force --options runtime --sign "$SIGN_ID" "$APP"
codesign --verify --deep --strict "$APP"

echo "==> [3/3] Done: $APP ($(du -sh "$APP" | awk '{print $1}'))"
