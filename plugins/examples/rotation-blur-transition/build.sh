#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build (and optionally install) the experimental rotation-blur-transition plugin.
#
# Requirements:
#   - macOS 15+ with Command Line Tools (clang), or
#   - Linux/WSL cross toolchain: clang + lld + a macOS SDK (set SDK=/path/to/MacOSX.sdk).
#
# Usage:
#   bash build.sh                 # build ./rotation-blur-transition
#   bash build.sh --install       # build, then copy manifest+binary to the user's Elden Plugins folder
#   SDK=/path/to/MacOSX.sdk bash build.sh
#
# The built binary is ad-hoc signed on macOS (codesign -s - -f <out>) before use.
# It is NOT installed or enabled automatically; approve it in the EldenCenter /
# EldenToolbox plugin manager after installation. Requires Screen Recording.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
NAME="rotation-blur-transition"
OUT="$DIR/$NAME"
CC="${CC:-clang}"
FRAMEWORKS=(
  -framework Cocoa -framework QuartzCore -framework CoreGraphics -framework Foundation
  -framework ScreenCaptureKit -framework AVFoundation -framework CoreMedia
)
if [ -n "${SDK:-}" ]; then
  "$CC" -target arm64-apple-macos15.0 -isysroot "$SDK" -fobjc-arc -O2 -fuse-ld=lld \
    "${FRAMEWORKS[@]}" -o "$OUT" "$DIR/main.m"
else
  "$CC" -target arm64-apple-macos15.0 -fobjc-arc -O2 \
    "${FRAMEWORKS[@]}" -o "$OUT" "$DIR/main.m"
fi
if command -v codesign >/dev/null 2>&1; then
  codesign --force --sign - "$OUT"
fi
echo "[OK] Built $OUT"

if [ "${1:-}" = "--install" ]; then
  DEST="$HOME/Library/Application Support/Elden/Plugins/$NAME"
  mkdir -p "$DEST"
  cp "$DIR/manifest.json" "$OUT" "$DEST/"
  chmod 755 "$DEST/$NAME"
  echo "[OK] Installed to $DEST"
  echo "     Approve/enable it in the EldenCenter / EldenToolbox plugin manager (插件管理)."
fi
