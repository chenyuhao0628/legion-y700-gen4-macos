#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build & ad-hoc sign elden-powerkey-sleep (arm64 macOS) for Lenovo Legion Y700 Gen 4 (TB322FC / elden).
#
# Bridges Sm8750Policy power-key events:
#   - sm8750-sleep=1: coordinates instant pre-lock black curtain + Mach-O s2idle state=3 ack
#   - sm8750-sleep=0 / disablesleep=1 / USB-host docked: drives pmset displaysleepnow on short power-key press
#
# Usage:
#   bash tools/EldenPowerKeySleep/build_elden_powerkey_sleep.sh [--out <dir>] [--install <dir>]
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$DIR/../.." && pwd)"
SRC="$REPO_ROOT/scripts/elden_powerkey_sleep.c"
OUT_DIR="$DIR/build"
INSTALL_DIR=""

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT_DIR="$2"; shift 2 ;;
    --install) INSTALL_DIR="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,11p' "$0"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$OUT_DIR"
BIN="$OUT_DIR/elden-powerkey-sleep"

clang -O2 -arch arm64 -mmacosx-version-min=15.0 \
  -Wall -Wextra -Werror \
  -framework CoreFoundation -framework CoreGraphics -framework IOKit -framework SystemConfiguration \
  "$SRC" -o "$BIN"

codesign --force --sign - "$BIN"
echo "[OK] Built $BIN ($(ls -lh "$BIN" | awk '{print $5}'))"

if [ -n "$INSTALL_DIR" ]; then
  mkdir -p "$INSTALL_DIR"
  cp -f "$BIN" "$INSTALL_DIR/elden-powerkey-sleep"
  echo "[OK] Installed $INSTALL_DIR/elden-powerkey-sleep"
fi
