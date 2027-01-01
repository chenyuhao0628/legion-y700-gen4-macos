#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build unified single-app EldenCenter.app (org.elden.EldenCenter) for Lenovo Legion Y700 Gen 4 (TB322FC / elden).
#
# One visible app in /Applications and System Settings Privacy lists; isolated bare Mach-O helpers under Contents/Helpers/:
#   - Contents/MacOS/EldenCenter       (microkernel .accessory menu bar host, sleep handshake, Broker, HelperSupervisor)
#   - Contents/Helpers/EldenCenter     (on-demand .regular SwiftUI management, permissions, plugins & settings window)
#   - Contents/Helpers/EldenUnlock     (on-demand .regular Lockscreen / PIN / Gesture / Face enrollment settings window)
#   - Contents/Helpers/elden-kbd-worker (virtual keyboard inheriting single-app TCC grant)
#   - Contents/Helpers/elden-pad-worker (virtual trackpad inheriting single-app TCC grant)
#   - Contents/Resources/BuiltinPlugins (official sandboxed plugins: offline TinyASR voice input & rotation HUD)
#
# Usage:
#   bash tools/EldenCenter/build_elden_center.sh [--out <dir>] [--skip-tests]
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
TOOLS_DIR="$(cd "$DIR/.." && pwd)"
REPO_ROOT="$(cd "$TOOLS_DIR/.." && pwd)"
OUT_DIR="$REPO_ROOT/.build/EldenCenter"
SKIP_TESTS=0

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT_DIR="$2"; shift 2 ;;
    --skip-tests) SKIP_TESTS=1; shift ;;
    -h|--help)
      sed -n '2,14p' "$0"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

unset SDKROOT
if [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi
SDK="$(xcrun --sdk macosx --show-sdk-path)"
TARGET="${ELDEN_MACOS_TARGET:-arm64-apple-macos26.0}"

mkdir -p "$OUT_DIR"
APP="$OUT_DIR/EldenCenter.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers"

source "$TOOLS_DIR/elden_codesign.sh"
SIGN_ID="$(elden_find_local_signing_id)"

if [ "$SKIP_TESTS" -eq 0 ]; then
  echo "==> [0/7] Running core Swift host tests..."
  bash "$TOOLS_DIR/EldenStatus/test_sleep_policy.sh"
  bash "$TOOLS_DIR/EldenStatus/test_power_profiles.sh"
  bash "$TOOLS_DIR/EldenStatus/test_plugin_system.sh"
  bash "$TOOLS_DIR/EldenStatus/test_pad.sh"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleExecutable</key><string>EldenCenter</string>
  <key>CFBundleIdentifier</key><string>org.elden.EldenCenter</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>EldenCenter</string>
  <key>CFBundleDisplayName</key><string>EldenCenter</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>3.1.0</string>
  <key>CFBundleVersion</key><string>310</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSAppleEventsUsageDescription</key><string>显示重启或关机确认窗口，以及在确认系统更新时请求管理员授权写入启动区。</string>
  <key>NSMicrophoneUsageDescription</key><string>按住语音按钮或使用语音插件时录音，使用 TinyASR 在本机转成文字。</string>
  <key>NSCameraUsageDescription</key><string>仅在确认录入人脸解锁或使用相机插件时访问前置摄像头。</string>
  <key>NSScreenCaptureUsageDescription</key><string>仅在使用屏幕录制插件或旋转过渡视觉效果时采集屏幕画面。</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Elden 插件与主题包</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>CFBundleTypeExtensions</key><array><string>eldenpack</string></array>
      <key>LSItemContentTypes</key><array><string>org.elden.pack</string></array>
      <key>LSHandlerRank</key><string>Owner</string>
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

STATUS_DIR="$TOOLS_DIR/EldenStatus"
TB_DIR="$TOOLS_DIR/EldenToolbox"
KB_DIR="$TOOLS_DIR/EldenKeyboard"
UNLOCK_DIR="$TOOLS_DIR/EldenUnlock"

echo "==> [1/7] Compiling EldenCenter microkernel host..."
swiftc -O -target arm64-apple-macos15.0 -sdk "$SDK" \
  -framework AppKit -framework SwiftUI -framework Foundation -framework IOKit -framework SystemConfiguration \
  -framework Carbon -framework Security -framework CoreAudio -framework AudioToolbox \
  -import-objc-header "$TOOLS_DIR/EldenLockSwitch.h" \
  "$TOOLS_DIR/EldenLockBackdrop.swift" "$TOOLS_DIR/EldenPluginContract.swift" "$STATUS_DIR/CenterOverlayPacks.swift" "$STATUS_DIR/AutomationEngine.swift" "$STATUS_DIR/SlotManager.swift" "$STATUS_DIR/PluginSupervisor.swift" \
  "$STATUS_DIR/NPU.swift" "$STATUS_DIR/SleepPolicy.swift" "$STATUS_DIR/BootSwitch.swift" \
  "$TOOLS_DIR/SystemUpdate.swift" "$STATUS_DIR/LockWakeState.swift" "$STATUS_DIR/EldenStatus.swift" \
  -o "$APP/Contents/MacOS/EldenCenter"

echo "==> [2/7] Compiling hosted EldenCenter UI (management & plugin center)..."
swiftc -parse-as-library -whole-module-optimization -target "$TARGET" -sdk "$SDK" -O \
  "$TOOLS_DIR/SystemUpdate.swift" "$TOOLS_DIR/EldenPluginContract.swift" "$TB_DIR/ToolboxUpdates.swift" "$TB_DIR/PluginStore.swift" \
  "$TB_DIR/ToolboxModels.swift" "$TB_DIR/ToolboxScanner.swift" "$TB_DIR/DeviceConnect.swift" "$TB_DIR/EldenToolboxApp.swift" \
  -framework AppKit -framework SwiftUI -framework Foundation -framework Security \
  -o "$APP/Contents/Helpers/EldenCenter"

echo "==> [3/7] Compiling hosted EldenUnlock UI (independent lockscreen/face settings window)..."
swiftc -O -parse-as-library -target "$TARGET" -sdk "$SDK" \
  "$UNLOCK_DIR/Settings/SettingsSession.swift" "$UNLOCK_DIR/Settings/UnlockDigits.swift" \
  "$UNLOCK_DIR/Settings/AdminSettings.swift" "$UNLOCK_DIR/Settings/Authorization.swift" \
  "$UNLOCK_DIR/Settings/EldenUnlock.swift" "$UNLOCK_DIR/Settings/UnlockService.swift" \
  "$UNLOCK_DIR/Plugin/EldenLockscreenTheme.swift" "$UNLOCK_DIR/Plugin/EldenFaceIndicator.swift" "$UNLOCK_DIR/Plugin/EldenPatternGridView.swift" \
  -o "$APP/Contents/Helpers/EldenUnlock"

echo "==> [4/7] Compiling hosted elden-pad-worker & elden-kbd-worker..."
swiftc -O -target arm64-apple-macos15.0 -sdk "$SDK" \
  -parse-as-library "$TOOLS_DIR/EldenPluginContract.swift" "$STATUS_DIR/EldenPad.swift" -o "$APP/Contents/Helpers/elden-pad-worker"

if [ -f "$KB_DIR/EldenFullKeyboard.swift" ] && [ -f "$TOOLS_DIR/TinyASR/native.sh" ]; then
  source "$TOOLS_DIR/TinyASR/native.sh"
  cp "$tiny_src/LICENSE" "$APP/Contents/Resources/TinyASR-LICENSE.txt"
  cp "$KB_DIR/Pinyin.txt" "$KB_DIR/Lexicon-LICENSE.txt" "$APP/Contents/Resources/"
  swiftc "${tiny_flags[@]}" -parse-as-library -target "$TARGET" -sdk "$SDK" -O \
    "$TOOLS_DIR/EldenPluginContract.swift" "$KB_DIR/KeyboardPackEngine.swift" \
    "$KB_DIR/EldenFullKeyboard.swift" "$KB_DIR/KeyClickPlayer.swift" "$KB_DIR/FocusPolicy.swift" \
    "$KB_DIR/FocusProbe.swift" "$KB_DIR/Lexicon.swift" "$KB_DIR/Preferences.swift" \
    "$KB_DIR/DoubaoVoice.swift" "$KB_DIR/ShortcutPad.swift" "$KB_DIR/NumberPad.swift" \
    "$KB_DIR/WingGeometry.swift" "$KB_DIR/SplitKeyboard.swift" "$KB_DIR/SymbolPager.swift" \
    -framework AppKit -framework CoreGraphics -framework Carbon -framework ApplicationServices \
    -framework AVFoundation -framework IOKit \
    -o "$APP/Contents/Helpers/elden-kbd-worker"
  # Remove TinyASR archive paths from the Mach-O debug map before signing.
  xcrun strip -S "$APP/Contents/Helpers/elden-kbd-worker"
fi

echo "==> [5/7] Compiling official built-in sandboxed plugins into Contents/Resources/BuiltinPlugins..."
BUILTIN_PLUGINS_DIR="$APP/Contents/Resources/BuiltinPlugins"
mkdir -p "$BUILTIN_PLUGINS_DIR"

for pack_group in keyboard-packs center-packs overlay-packs trackpad-packs lockscreen-packs automation-packs; do
  PACK_GROUP_SRC="$REPO_ROOT/plugins/builtin/$pack_group"
  if [ -d "$PACK_GROUP_SRC" ]; then
    for pack in "$PACK_GROUP_SRC"/*; do
      [ -d "$pack" ] || continue
      pack_dst="$BUILTIN_PLUGINS_DIR/${pack_group}-$(basename "$pack")"
      if [ -e "$pack_dst" ]; then
        echo "ERROR: Duplicate builtin pack destination: $pack_dst" >&2
        exit 1
      fi
      cp -R "$pack" "$pack_dst"
    done
  fi
done

VOICE_PLUGIN_SRC="$REPO_ROOT/plugins/examples/elden-voice-input"
if [ -f "$VOICE_PLUGIN_SRC/main.swift" ] && [ -f "$TOOLS_DIR/TinyASR/native.sh" ]; then
  VOICE_DST="$BUILTIN_PLUGINS_DIR/elden-voice-input"
  mkdir -p "$VOICE_DST"
  swiftc -O -parse-as-library -target "$TARGET" -sdk "$SDK" \
    -import-objc-header "$tiny_dir/Bridge.h" -I "$tiny_src/include" \
    "$tiny_src/target/aarch64-apple-darwin/release/libtinyasr.a" -lz \
    "$tiny_dir/Catalog.swift" "$tiny_dir/Packs.swift" "$tiny_dir/Recognition.swift" \
    "$VOICE_PLUGIN_SRC/main.swift" \
    -framework AVFoundation -framework Foundation \
    -o "$VOICE_DST/elden-voice-input"
  # Remove TinyASR archive paths from the Mach-O debug map before signing.
  xcrun strip -S "$VOICE_DST/elden-voice-input"
  chmod 755 "$VOICE_DST/elden-voice-input"
  cat > "$VOICE_DST/manifest.json" <<'JSON'
{
  "id": "org.elden.builtin.voice-input",
  "name": "离线语音输入 (TinyASR)",
  "version": "1.0.0",
  "author": "Elden",
  "description": "使用本机 TinyASR 引擎离线录音转文字，并通过宿主 Broker 的 input.insert_text 安全插入到非密码输入框。",
  "entrypoint": "elden-voice-input",
  "capabilities": [
    "ui.card",
    "ui.overlay",
    "input.insert_text"
  ],
  "min_host_version": "2.4.0",
  "ui_placement": "plugins_page"
}
JSON
fi

ROT_PLUGIN_SRC="$REPO_ROOT/plugins/examples/rotation-hud"
if [ -f "$ROT_PLUGIN_SRC/main.swift" ]; then
  ROT_DST="$BUILTIN_PLUGINS_DIR/rotation-hud"
  mkdir -p "$ROT_DST"
  swiftc -O -target arm64-apple-macos15.0 -sdk "$SDK" \
    -framework AppKit -framework CoreGraphics \
    "$ROT_PLUGIN_SRC/main.swift" \
    -o "$ROT_DST/rotation-hud"
  chmod 755 "$ROT_DST/rotation-hud"
  cat > "$ROT_DST/manifest.json" <<'JSON'
{
  "id": "org.elden.builtin.rotation-hud",
  "name": "屏幕旋转方向 HUD",
  "version": "1.0.0",
  "author": "Elden",
  "description": "监听内置屏幕方向变化，通过宿主 ui.overlay 弹出无焦点旋转方向提示，并在扩展插件页提供快捷开关。",
  "entrypoint": "rotation-hud",
  "capabilities": [
    "ui.card",
    "ui.overlay"
  ],
  "min_host_version": "2.4.0",
  "ui_placement": "plugins_page"
}
JSON
fi

echo "==> [6/7] Generating unified AppIcon & bundling resources..."
ICON_DIR="$(mktemp -d)"
trap 'rm -rf "$ICON_DIR"' EXIT
mkdir "$ICON_DIR/AppIcon.iconset"
swift "$TOOLS_DIR/EldenIcon.swift" EldenCenter "$ICON_DIR/AppIcon.iconset"
iconutil -c icns "$ICON_DIR/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
if [ -f "$REPO_ROOT/scripts/collect_blackbox_logs.sh" ]; then
  cp "$REPO_ROOT/scripts/collect_blackbox_logs.sh" "$APP/Contents/Resources/collect_blackbox_logs.sh"
  chmod 755 "$APP/Contents/Resources/collect_blackbox_logs.sh"
fi

echo "==> [7/7] Seal-signing helpers & builtin plugins first, then EldenCenter.app ($SIGN_ID)..."
elden_seal_sign_status_app "$APP" "$SIGN_ID"
echo "[OK] Built $APP ($(du -sh "$APP" | awk '{print $1}'), sign=$SIGN_ID)"
