#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Gated on-device OTA pusher for Lenovo Legion Y700 Gen 4 (TB322FC / elden).
# Runs local verify_release.py hard gate first, copies staged BOOT.BIN to the tablet,
# and invokes `sudo /usr/local/bin/elden-ota apply ...` (leased macos_esp RW -> atomic rename -> fsck_msdos -> RO).
#
# Usage:
#   ELDEN_WORKDIR=/path/to/work ./scripts/ota_push.sh --profile gpu_touch_wifi_usb_s4b6b_dpuflip [--host <user@host>] [--reboot]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WORKDIR="${ELDEN_WORKDIR:-$REPO_ROOT/work}"
CONFIG="${ELDEN_CONFIG:-$REPO_ROOT/config/elden_config.toml}"
PROFILE="gpu_touch_wifi_usb_s4b6b_dpuflip"
HOST="${ELDEN_OTA_HOST:-erhai@Lenovo-Legion-Y700-Gen-4.local}"
BOOT_BIN=""
REBOOT_FLAG=""

need_arg() { [[ $# -ge 2 ]] || { echo "ERROR: $1 requires an argument" >&2; exit 2; }; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) need_arg "$@"; PROFILE="$2"; shift 2 ;;
    --workdir) need_arg "$@"; WORKDIR="$2"; shift 2 ;;
    --boot-bin) need_arg "$@"; BOOT_BIN="$2"; shift 2 ;;
    --host) need_arg "$@"; HOST="$2"; shift 2 ;;
    --reboot) REBOOT_FLAG="--reboot"; shift ;;
    -h|--help)
      sed -n '3,8p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

BOOT_BIN="${BOOT_BIN:-$WORKDIR/stage2b/BOOT.BIN}"
[[ -f "$BOOT_BIN" ]] || { echo "ERROR: $BOOT_BIN not found; run stage_esp.sh first or pass --boot-bin" >&2; exit 1; }

echo "[1/3] Running pre-flash gate on $BOOT_BIN (profile=$PROFILE)..."
python3 "$SCRIPT_DIR/verify_release.py" --config "$CONFIG" --boot-bin "$BOOT_BIN" --profile "$PROFILE"

SHA256="$(shasum -a 256 "$BOOT_BIN" | awk '{print $1}')"
echo "[2/3] Streaming verified BOOT.BIN (${SHA256:0:12}...) to $HOST:/tmp/elden_ota_BOOT.BIN..."
scp -q "$BOOT_BIN" "$HOST:/tmp/elden_ota_BOOT.BIN"

echo "[3/3] Applying via on-device elden-ota (atomic rename + BOOT.PREV.BIN rollback + F_FULLFSYNC/F_NOCACHE + fsck_msdos -n)..."
ssh -t "$HOST" "sudo /usr/local/bin/elden-ota apply /tmp/elden_ota_BOOT.BIN --expected-sha256 $SHA256 $REBOOT_FLAG; rc=\$?; rm -f /tmp/elden_ota_BOOT.BIN; exit \$rc"
