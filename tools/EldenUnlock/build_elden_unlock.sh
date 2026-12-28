#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build, test (ASan+UBSan), sign & optionally deploy EldenUnlock for Lenovo Legion Y700 Gen 4 (TB322FC / elden).
#
# Usage:
#   bash tools/EldenUnlock/build_elden_unlock.sh [--out <dir>] [--deploy <user@host>] [--skip-tests]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
OUT_DIR=""
DEPLOY_TARGET=""
SKIP_TESTS=0

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT_DIR="$2"; shift 2 ;;
    --deploy) DEPLOY_TARGET="$2"; shift 2 ;;
    --skip-tests) SKIP_TESTS=1; shift ;;
    -h|--help)
      sed -n '2,8p' "$0"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

[ -z "$OUT_DIR" ] && OUT_DIR="$REPO_ROOT/.build/EldenUnlock"
BUNDLE="$OUT_DIR/EldenUnlockPlugin.bundle"

unset SDKROOT
if [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi
SDK="$(xcrun --sdk macosx --show-sdk-path)"
TOOLCHAIN="/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain"
PLATFORM_PLUGINS="$(cd "$(dirname "$SDK")/../usr/lib/swift/host/plugins" 2>/dev/null && pwd || true)"
PLUGIN_ARGS=()
if [ -n "$PLATFORM_PLUGINS" ] && [ -d "$PLATFORM_PLUGINS" ] && [ -x "$TOOLCHAIN/usr/bin/swift-plugin-server" ]; then
  PLUGIN_ARGS=(-external-plugin-path "$PLATFORM_PLUGINS#$TOOLCHAIN/usr/bin/swift-plugin-server")
fi

mkdir -p "$OUT_DIR"

if [ "$SKIP_TESTS" -eq 0 ]; then
  echo "==> [0/5] Running host ASan+UBSan unit tests (EldenUnlockCore + EldenAudioSpinGuard)..."
  clang++ -std=c++17 -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer \
    -Wall -Wextra -Werror \
    -I"$SCRIPT_DIR" \
    "$SCRIPT_DIR/tests/test_elden_unlock_core.cpp" \
    -o "$OUT_DIR/test_elden_unlock_core"
  "$OUT_DIR/test_elden_unlock_core"
  clang++ -std=c++17 -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$SCRIPT_DIR" "$SCRIPT_DIR/tests/test_admin_policy.mm" -lpam \
    -framework Foundation -framework Security -framework OpenDirectory -framework IOKit \
    -o "$OUT_DIR/test_admin_policy"
  "$OUT_DIR/test_admin_policy"
  clang++ -std=c++17 -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$SCRIPT_DIR" "$SCRIPT_DIR/tests/test_admin_mechanism.mm" "$SCRIPT_DIR/Authorization/AdminMechanism.mm" \
    -framework AppKit -framework Security -o "$OUT_DIR/test_admin_mechanism"
  "$OUT_DIR/test_admin_mechanism"
  clang++ -std=c++17 -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$SCRIPT_DIR" "$SCRIPT_DIR/tests/test_display_state.mm" -framework Foundation \
    -o "$OUT_DIR/test_display_state"
  "$OUT_DIR/test_display_state"
  swiftc -parse-as-library -target arm64-apple-macos26.0 -sdk "$SDK" "${PLUGIN_ARGS[@]}" \
    "$SCRIPT_DIR/Settings/SettingsSession.swift" "$SCRIPT_DIR/tests/test_settings_session.swift" \
    -o "$OUT_DIR/test_settings_session"
  "$OUT_DIR/test_settings_session"
fi

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

echo "==> [1/5] Compiling elden-unlock-ctl & elden-unlockd..."
clang++ -arch arm64 -mmacosx-version-min=26.0 -isysroot "$SDK" \
  -std=c++17 -fobjc-arc -O2 -Wall -Wextra -Werror \
  -I"$SCRIPT_DIR" \
  "$SCRIPT_DIR/elden-unlock-ctl.mm" \
  -framework Foundation -framework ApplicationServices -framework OpenDirectory -framework Security -framework IOKit \
  -o "$OUT_DIR/elden-unlock-ctl"

clang++ -arch arm64 -mmacosx-version-min=26.0 -isysroot "$SDK" \
  -std=c++17 -fobjc-arc -O2 -Wall -Wextra -Werror \
  -I"$SCRIPT_DIR" \
  "$SCRIPT_DIR/elden-unlockd.mm" \
  -framework Foundation -framework OpenDirectory -framework Security -framework IOKit -framework SystemConfiguration -lpam \
  -o "$OUT_DIR/elden-unlockd"

echo "==> [2/5] Compiling EldenUnlockPlugin (ObjC++ mechanism + Liquid Glass SwiftUI)..."
clang++ -arch arm64 -mmacosx-version-min=26.0 -isysroot "$SDK" \
  -std=c++17 -fobjc-arc -O2 -Wall -Wextra -Werror \
  -I"$SCRIPT_DIR" -I"$SCRIPT_DIR/Plugin" \
  -c "$SCRIPT_DIR/Plugin/EldenUnlockMechanism.mm" \
  -o "$OUT_DIR/EldenUnlockMechanism.o"

swiftc -parse-as-library -whole-module-optimization -target arm64-apple-macos26.0 -sdk "$SDK" "${PLUGIN_ARGS[@]}" -O \
  -module-name EldenUnlockPlugin \
  -emit-object \
  "$SCRIPT_DIR/../EldenLockBackdrop.swift" "$SCRIPT_DIR/Plugin/EldenFaceIndicator.swift" "$SCRIPT_DIR/Plugin/EldenPatternGridView.swift" \
  "$SCRIPT_DIR/Plugin/EldenPinPadView.swift" \
  -o "$OUT_DIR/EldenUnlockSwiftUI.o"

echo "==> [3/5] Linking EldenUnlockPlugin.bundle & elden-unlock-preview..."
swiftc -target arm64-apple-macos26.0 -sdk "$SDK" \
  -Xlinker -bundle \
  "$OUT_DIR/EldenUnlockMechanism.o" "$OUT_DIR/EldenUnlockSwiftUI.o" \
  -framework Cocoa -framework SwiftUI -framework Combine -framework ImageIO \
  -framework Security -framework IOKit -framework CoreFoundation \
  -Xlinker -lc++ \
  -o "$BUNDLE/Contents/MacOS/EldenUnlockPlugin"

clang++ -arch arm64 -mmacosx-version-min=26.0 -isysroot "$SDK" \
  -std=c++17 -fobjc-arc -O2 -Wall -Wextra -Werror \
  -I"$SCRIPT_DIR/Plugin" \
  -c "$SCRIPT_DIR/Preview/EldenUnlockPreview.mm" \
  -o "$OUT_DIR/EldenUnlockPreview.o"

swiftc -target arm64-apple-macos26.0 -sdk "$SDK" \
  "$OUT_DIR/EldenUnlockPreview.o" "$OUT_DIR/EldenUnlockSwiftUI.o" \
  -framework Cocoa -framework SwiftUI -framework Combine -framework ImageIO \
  -Xlinker -lc++ \
  -o "$OUT_DIR/elden-unlock-preview"

cat > "$BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>EldenUnlockPlugin</string>
    <key>CFBundleIdentifier</key>
    <string>org.elden.EldenUnlockPlugin</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>EldenUnlockPlugin</string>
    <key>CFBundlePackageType</key>
    <string>BNDL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
</dict>
</plist>
PLIST

echo "==> [4/5] Signing binaries & AuthorizationPlugin bundle..."
SIGN_ID="${ELDEN_CODESIGN_ID:--}"
codesign --force --sign "$SIGN_ID" "$OUT_DIR/elden-unlock-ctl"
codesign --force --sign "$SIGN_ID" "$OUT_DIR/elden-unlockd"
codesign --force --sign "$SIGN_ID" "$OUT_DIR/elden-unlock-preview"
codesign --force --sign "$SIGN_ID" "$BUNDLE"

clang -arch arm64 -mmacosx-version-min=26.0 -isysroot "$SDK" -Wall -Wextra -Werror -O2 -bundle \
  "$SCRIPT_DIR/Authorization/pam_elden.c" -lpam -o "$OUT_DIR/pam_elden.so"
codesign --force --sign "$SIGN_ID" "$OUT_DIR/pam_elden.so"

bash "$SCRIPT_DIR/Authorization/build.sh" "$OUT_DIR"
bash "$SCRIPT_DIR/Settings/build.sh" "$OUT_DIR"

echo "PASS: Built EldenUnlock.app, EldenUnlockPlugin.bundle ($(du -sh "$BUNDLE" | awk '{print $1}')), elden-unlockd, elden-unlock-ctl, elden-unlock-preview"

if [ -n "$DEPLOY_TARGET" ]; then
  echo "==> [5/5] Deploying EldenUnlock safely to $DEPLOY_TARGET (AuthorizationDB remains stock until user enables)..."
  COPYFILE_DISABLE=1 tar -cf - -C "$OUT_DIR" \
    EldenUnlock.app EldenUnlockPlugin.bundle EldenAdmin.bundle pam_elden.so elden-unlockd elden-unlock-ctl elden-unlock-preview \
    -C "$SCRIPT_DIR" org.elden.unlockd.plist restore_authdb.sh | \
  ssh "$DEPLOY_TARGET" '
    set -euo pipefail
    rm -rf /tmp/elden_unlock_stage && mkdir -p /tmp/elden_unlock_stage
    tar -xf - -C /tmp/elden_unlock_stage
    RUN_ROOT=(bash -euo pipefail -c)
    [ "$(id -u)" -ne 0 ] && RUN_ROOT=(sudo bash -euo pipefail -c)
    "${RUN_ROOT[@]}" "
      mkdir -p \"/Library/Application Support/org.elden.EldenUnlock\" /usr/local/bin /Library/Security/SecurityAgentPlugins
      chmod 0700 \"/Library/Application Support/org.elden.EldenUnlock\"
      chown root:wheel \"/Library/Application Support/org.elden.EldenUnlock\"

      install -d -m 0755 -o root -g wheel /Library/Security/EldenUnlock
      install -m 0755 -o root -g wheel /tmp/elden_unlock_stage/pam_elden.so /Library/Security/EldenUnlock/pam_elden.so
      rsync -a --delete /tmp/elden_unlock_stage/EldenAdmin.bundle/ /Library/Security/SecurityAgentPlugins/EldenAdmin.bundle/
      chown -R root:wheel /Library/Security/SecurityAgentPlugins/EldenAdmin.bundle
      chmod -R u+rwX,go+rX,go-w /Library/Security/SecurityAgentPlugins/EldenAdmin.bundle
      rsync -a --delete /tmp/elden_unlock_stage/EldenUnlock.app/ /Applications/EldenUnlock.app/
      chown -R root:wheel /Applications/EldenUnlock.app
      chmod -R u+rwX,go+rX,go-w /Applications/EldenUnlock.app
      rm -rf /Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle
      cp -R /tmp/elden_unlock_stage/EldenUnlockPlugin.bundle /Library/Security/SecurityAgentPlugins/
      chown -R root:wheel /Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle
      chmod -R 755 /Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle

      install -o root -g wheel -m 0755 /tmp/elden_unlock_stage/elden-unlock-ctl /usr/local/bin/elden-unlock-ctl
      install -o root -g wheel -m 0755 /tmp/elden_unlock_stage/elden-unlock-preview /usr/local/bin/elden-unlock-preview
      install -o root -g wheel -m 0700 /tmp/elden_unlock_stage/restore_authdb.sh \"/Library/Application Support/org.elden.EldenUnlock/restore_authdb.sh\"
      install -o root -g wheel -m 0700 /tmp/elden_unlock_stage/elden-unlockd \"/Library/Application Support/org.elden.EldenUnlock/elden-unlockd.new\"
      mv -f \"/Library/Application Support/org.elden.EldenUnlock/elden-unlockd.new\" \"/Library/Application Support/org.elden.EldenUnlock/elden-unlockd\"

      install -o root -g wheel -m 0644 /tmp/elden_unlock_stage/org.elden.unlockd.plist /Library/LaunchDaemons/org.elden.unlockd.plist
      /usr/local/bin/elden-unlock-ctl backup-authdb

      launchctl enable system/org.elden.unlockd 2>/dev/null || true
      if launchctl print system/org.elden.unlockd >/dev/null 2>&1; then
        launchctl kickstart -k system/org.elden.unlockd
      else
        launchctl bootstrap system /Library/LaunchDaemons/org.elden.unlockd.plist
      fi
      sleep 0.5
      pgrep -x elden-unlockd >/dev/null || { echo \"FAIL: elden-unlockd did not start\" >&2; exit 1; }
      ls -la /var/run/org.elden.unlock.sock /Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle
      /usr/local/bin/elden-unlock-ctl status
    "
    rm -rf /tmp/elden_unlock_stage
  '
fi
