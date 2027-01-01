#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build (and optionally install) the official TinyASR offline voice-input sample plugin.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$DIR/../../.." && pwd)"
OUT="${DIR}/elden-voice-input"

source "$REPO_ROOT/tools/TinyASR/native.sh"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
TARGET="${ELDEN_MACOS_TARGET:-arm64-apple-macos26.0}"

swiftc -O -parse-as-library -target "$TARGET" -sdk "$SDK" \
  -import-objc-header "$tiny_dir/Bridge.h" -I "$tiny_src/include" \
  "$tiny_src/target/aarch64-apple-darwin/release/libtinyasr.a" -lz \
  "$tiny_dir/Catalog.swift" "$tiny_dir/Packs.swift" "$tiny_dir/Recognition.swift" \
  "$DIR/main.swift" \
  -framework AVFoundation -framework Foundation \
  -o "$OUT"

codesign --force --sign - "$OUT"
echo "[OK] Built $OUT"

if [ "${1:-}" = "--install" ]; then
  DEST="$HOME/Library/Application Support/Elden/Plugins/elden-voice-input"
  mkdir -p "$DEST"
  cp "$DIR/manifest.json" "$OUT" "$DEST/"
  chmod 755 "$DEST/elden-voice-input"
  echo "[OK] Installed to $DEST (approve in EldenToolbox -> 插件管理)"
fi
