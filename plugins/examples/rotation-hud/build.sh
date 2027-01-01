#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build (and optionally install) the Rotation HUD official sample plugin.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
OUT="${DIR}/rotation-hud"
swiftc -O -target arm64-apple-macos15.0 -framework AppKit -framework CoreGraphics "$DIR/main.swift" -o "$OUT"
codesign --force --sign - "$OUT"
echo "[OK] Built $OUT"

if [ "${1:-}" = "--install" ]; then
  DEST="$HOME/Library/Application Support/Elden/Plugins/rotation-hud"
  mkdir -p "$DEST"
  cp "$DIR/manifest.json" "$OUT" "$DEST/"
  chmod 755 "$DEST/rotation-hud"
  echo "[OK] Installed to $DEST (approve in EldenToolbox -> 插件管理)"
fi
