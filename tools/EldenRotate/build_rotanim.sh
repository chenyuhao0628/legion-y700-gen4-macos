#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build EldenRotate rotanim (arm64 macOS Mach-O) from source.
#
# Requirements:
#   - macOS 15+ with Command Line Tools (clang), or
#   - Linux/WSL cross toolchain: clang + lld + a macOS SDK (set SDK=/path/to/MacOSX.sdk).
#
# Usage:
#   bash build_rotanim.sh [output-path]
#   SDK=/path/to/MacOSX.sdk bash build_rotanim.sh [output-path]   # cross compile with -fuse-ld=lld
#
# The deployment target is macOS 15.0 because the optional --record path uses
# SCRecordingOutput (macOS 15+). CoreImage is no longer linked.
# The built binary must be ad-hoc signed (codesign -s - -f <out>) before running on macOS.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:-$DIR/rotanim}"
CC="${CC:-clang}"
FRAMEWORKS=(
  -framework Cocoa -framework QuartzCore -framework CoreGraphics -framework Foundation
  -framework ScreenCaptureKit -framework AVFoundation -framework CoreMedia
)
if [ -n "${SDK:-}" ]; then
  "$CC" -target arm64-apple-macos15.0 -isysroot "$SDK" -fobjc-arc -O2 -fuse-ld=lld \
    "${FRAMEWORKS[@]}" -o "$OUT" "$DIR/rotanim.m"
else
  "$CC" -target arm64-apple-macos15.0 -fobjc-arc -O2 \
    "${FRAMEWORKS[@]}" -o "$OUT" "$DIR/rotanim.m"
fi
file "$OUT" 2>/dev/null || true
ls -la "$OUT"
