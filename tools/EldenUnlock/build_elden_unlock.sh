#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build, test (ASan+UBSan), sign & optionally deploy EldenUnlock for Lenovo Legion Y700 Gen 4 (TB322FC / elden).
#
# Usage:
#   bash tools/EldenUnlock/build_elden_unlock.sh [--out <dir>] [--deploy <user@host>] [--skip-tests]
#                                                [--upstream <dir>] [--face-dir <dir>] [--face-cache <dir>] [--face-python <bin>] [--no-face]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
OUT_DIR=""
DEPLOY_TARGET=""
SKIP_TESTS=0
UPSTREAM_DIR="${ELDEN_UPSTREAM_DIR:-}"
FACE_DIR=""
FACE_CACHE=""
FACE_PYTHON="${PYTHON:-}"
NO_FACE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT_DIR="$2"; shift 2 ;;
    --deploy) DEPLOY_TARGET="$2"; shift 2 ;;
    --skip-tests) SKIP_TESTS=1; shift ;;
    --upstream) UPSTREAM_DIR="$2"; shift 2 ;;
    --face-dir) FACE_DIR="$2"; shift 2 ;;
    --face-cache) FACE_CACHE="$2"; shift 2 ;;
    --face-python) FACE_PYTHON="$2"; shift 2 ;;
    --no-face) NO_FACE=1; shift ;;
    -h|--help)
      sed -n '2,9p' "$0"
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
    -I"$SCRIPT_DIR" "$SCRIPT_DIR/tests/test_unlock_mechanism.mm" \
    -framework AppKit -framework Security -framework CoreGraphics -framework IOKit \
    -o "$OUT_DIR/test_unlock_mechanism"
  "$OUT_DIR/test_unlock_mechanism"
  clang++ -std=c++17 -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$SCRIPT_DIR" "$SCRIPT_DIR/tests/test_unlock_daemon.mm" -lpam \
    -framework Foundation -framework OpenDirectory -framework Security -framework IOKit -framework SystemConfiguration \
    -o "$OUT_DIR/test_unlock_daemon"
  "$OUT_DIR/test_unlock_daemon"
  clang++ -std=c++17 -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$SCRIPT_DIR" "$SCRIPT_DIR/tests/test_display_state.mm" -framework Foundation \
    -o "$OUT_DIR/test_display_state"
  "$OUT_DIR/test_display_state"
  swiftc -parse-as-library -target arm64-apple-macos26.0 -sdk "$SDK" ${PLUGIN_ARGS[@]+"${PLUGIN_ARGS[@]}"} \
    "$SCRIPT_DIR/Settings/SettingsSession.swift" "$SCRIPT_DIR/tests/test_settings_session.swift" \
    -o "$OUT_DIR/test_settings_session"
  "$OUT_DIR/test_settings_session"
  swiftc -parse-as-library -target arm64-apple-macos26.0 -sdk "$SDK" ${PLUGIN_ARGS[@]+"${PLUGIN_ARGS[@]}"} \
    "$SCRIPT_DIR/Plugin/EldenLockscreenTheme.swift" "$SCRIPT_DIR/tests/test_lockscreen_theme.swift" \
    -o "$OUT_DIR/test_lockscreen_theme"
  "$OUT_DIR/test_lockscreen_theme"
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

swiftc -parse-as-library -whole-module-optimization -target arm64-apple-macos26.0 -sdk "$SDK" ${PLUGIN_ARGS[@]+"${PLUGIN_ARGS[@]}"} -O \
  -module-name EldenUnlockPlugin \
  -emit-object \
  "$SCRIPT_DIR/../EldenLockBackdrop.swift" "$SCRIPT_DIR/Plugin/EldenLockscreenTheme.swift" "$SCRIPT_DIR/Plugin/EldenFaceIndicator.swift" "$SCRIPT_DIR/Plugin/EldenPatternGridView.swift" \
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

if [ "$NO_FACE" -eq 0 ]; then
  if [ -n "$FACE_DIR" ]; then
    echo "==> [4b/5] Staging prebuilt EldenFace component from $FACE_DIR..."
    for f in elden-face libonnxruntime.1.24.4.dylib yunet.onnx sface.onnx onnxruntime.LICENSE yunet.LICENSE sface.LICENSE; do
      [ -e "$FACE_DIR/$f" ] || { echo "ERROR: missing $FACE_DIR/$f" >&2; exit 1; }
    done
    rm -rf "$OUT_DIR/Face"
    mkdir -p "$OUT_DIR/Face"
    install -m 755 "$FACE_DIR/elden-face" "$FACE_DIR/libonnxruntime.1.24.4.dylib" "$OUT_DIR/Face/"
    install -m 644 "$FACE_DIR/"*.onnx "$FACE_DIR/"*.LICENSE "$OUT_DIR/Face/"
    "$OUT_DIR/Face/elden-face" --self-test
  elif [ -n "$UPSTREAM_DIR" ]; then
    echo "==> [4b/5] Building built-in EldenFace component..."
    rm -rf "$OUT_DIR/Face"
    face_args=("$UPSTREAM_DIR" "$OUT_DIR/Face")
    if [ -n "$FACE_CACHE" ]; then
      face_args+=("$FACE_CACHE")
    fi
    if [ -n "$FACE_PYTHON" ]; then
      PYTHON="$FACE_PYTHON" bash "$SCRIPT_DIR/Face/build_elden_face.sh" "${face_args[@]}"
    else
      bash "$SCRIPT_DIR/Face/build_elden_face.sh" "${face_args[@]}"
    fi
  fi
fi

FACE_NOTE=""
if [ -x "$OUT_DIR/Face/elden-face" ]; then
  FACE_NOTE=", Face/ ($(du -sh "$OUT_DIR/Face" | awk '{print $1}'))"
fi
echo "PASS: Built EldenUnlock.app, EldenUnlockPlugin.bundle ($(du -sh "$BUNDLE" | awk '{print $1}')), elden-unlockd, elden-unlock-ctl, elden-unlock-preview${FACE_NOTE}"

if [ -n "$DEPLOY_TARGET" ]; then
  echo "==> [5/5] Deploying EldenUnlock safely to $DEPLOY_TARGET (AuthorizationDB remains stock until user enables)..."
  TAR_ITEMS=(EldenUnlock.app EldenUnlockPlugin.bundle EldenAdmin.bundle pam_elden.so elden-unlockd elden-unlock-ctl elden-unlock-preview)
  if [ -x "$OUT_DIR/Face/elden-face" ]; then
    TAR_ITEMS+=(Face)
  fi
  COPYFILE_DISABLE=1 tar -cf - -C "$OUT_DIR" \
    "${TAR_ITEMS[@]}" \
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
      if [ -d /tmp/elden_unlock_stage/Face ] && [ -e /tmp/elden_unlock_stage/Face/elden-face ]; then
        install -d -m 0700 -o root -g wheel \"/Library/Application Support/org.elden.EldenUnlock/Face\"
        rsync -a --delete /tmp/elden_unlock_stage/Face/ \"/Library/Application Support/org.elden.EldenUnlock/Face/\"
        chown -R root:wheel \"/Library/Application Support/org.elden.EldenUnlock/Face\"
        chmod -R u+rwX,go+rX,go-w \"/Library/Application Support/org.elden.EldenUnlock/Face\"
        chmod 0700 \"/Library/Application Support/org.elden.EldenUnlock/Face\"
        chmod 0755 \"/Library/Application Support/org.elden.EldenUnlock/Face/elden-face\"
        if [ -e \"/Library/Application Support/org.elden.EldenUnlock/Face/libonnxruntime.1.24.4.dylib\" ]; then
          chmod 0755 \"/Library/Application Support/org.elden.EldenUnlock/Face/libonnxruntime.1.24.4.dylib\"
        fi
      fi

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
