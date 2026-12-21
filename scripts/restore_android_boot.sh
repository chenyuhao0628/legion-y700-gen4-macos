#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Safely restore verified stock Android/ColorOS boot_a (LUN4: 113318+24576, rb=0) with post-flash readback check.
# Usage:
#   ELDEN_WORKDIR=/path/to/work ./scripts/restore_android_boot.sh --dry-run
#   ELDEN_WORKDIR=/path/to/work [ELDEN_EDL_SERIAL=<serial>] ./scripts/restore_android_boot.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WORKDIR="${ELDEN_WORKDIR:-$REPO_ROOT/work}"
VERIFY="$SCRIPT_DIR/verify_release.py"
CONFIG="${ELDEN_CONFIG:-$REPO_ROOT/config/elden_config.toml}"
STOCK_BOOT="${ELDEN_STOCK_BOOT:-$WORKDIR/boot.img}"
EDL_SERIAL="${ELDEN_EDL_SERIAL:-}"

DRY_RUN=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --workdir) WORKDIR="$2"; STOCK_BOOT="$WORKDIR/boot.img"; shift 2 ;;
    --boot-img) STOCK_BOOT="$2"; shift 2 ;;
    --serial) EDL_SERIAL="$2"; shift 2 ;;
    -h|--help)
      sed -n '3,6p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

[[ -f "$STOCK_BOOT" ]] || { echo "ERROR: stock boot.img not found at $STOCK_BOOT" >&2; exit 1; }

echo "[1/3] Verifying stock boot.img AVB Green Lock invariants..."
python3 "$VERIFY" --config "$CONFIG" --boot-a "$STOCK_BOOT"
EXPECTED_SHA="$(shasum -a 256 "$STOCK_BOOT" | awk '{print $1}')"
echo "  Verified stock boot.img SHA-256: $EXPECTED_SHA"

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[DRY-RUN PASS] Stock boot.img verified. No device write performed."
  exit 0
fi

SERIAL_ARGS=()
if [[ -n "$EDL_SERIAL" ]]; then
  SERIAL_ARGS=(-S "$EDL_SERIAL")
fi

echo "[2/3] Flashing stock boot_a (4/113318+24576) and reading back to verify..."
cd "$WORKDIR"
TMP_READBACK="$WORKDIR/verify_restore_readback.img"
rm -f "$TMP_READBACK"
qdl -s ufs "${SERIAL_ARGS[@]}" prog_firehose_ddr.elf \
  write 4/113318 "$STOCK_BOOT" \
  read 4/113318+24576 "$TMP_READBACK"

echo "[3/3] Comparing readback SHA-256..."
RB_SHA="$(shasum -a 256 "$TMP_READBACK" | awk '{print $1}')"
if [[ "$RB_SHA" != "$EXPECTED_SHA" ]]; then
  echo "FAIL: readback SHA-256 mismatch! got=$RB_SHA expected=$EXPECTED_SHA" >&2
  exit 1
fi
echo "PASS ✅ Stock boot_a restored and verified byte-for-byte ($RB_SHA)."
