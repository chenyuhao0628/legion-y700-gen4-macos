#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:?build directory required}"
bundle="$out/EldenAdmin.bundle"
mkdir -p "$bundle/Contents/MacOS"
clang++ -arch arm64 -mmacosx-version-min=26.0 -std=c++17 -fobjc-arc -O2 -Wall -Wextra -Werror \
    -c "$root/Authorization/AdminMechanism.mm" -o "$out/AdminMechanism.o"
swiftc -parse-as-library -target arm64-apple-macos26.0 -O -module-name EldenAdmin -Xlinker -bundle \
    "$root/Authorization/AdminPrompt.swift" "$root/Settings/UnlockService.swift" \
    "$root/Plugin/EldenLockscreenTheme.swift" "$root/Plugin/EldenPatternGridView.swift" "$root/Plugin/EldenFaceIndicator.swift" \
    "$root/Settings/UnlockDigits.swift" "$out/AdminMechanism.o" -framework Security -Xlinker -lc++ \
    -o "$bundle/Contents/MacOS/EldenAdmin"
cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>EldenAdmin</string>
<key>CFBundleIdentifier</key><string>org.elden.EldenAdmin</string>
<key>CFBundlePackageType</key><string>BNDL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST
codesign --force --sign "${ELDEN_CODESIGN_ID:--}" "$bundle"
codesign --verify --deep --strict "$bundle"
