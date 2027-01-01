#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Gated on-device OTA pusher for Lenovo Legion Y700 Gen 4 (TB322FC / elden).
# Runs local verify_release.py hard gate first, copies staged BOOT.BIN to the tablet,
# and invokes `sudo /usr/local/bin/elden-ota apply ...` (leased macos_esp RW -> atomic rename -> fsck_msdos -> RO).
#
# Usage:
#   ELDEN_WORKDIR=/path/to/work ./scripts/ota_push.sh --profile gpu_touch_wifi_usb_v017_dpuflip [--host <user@host>] [--dbg3] [--reboot]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WORKDIR="${ELDEN_WORKDIR:-$REPO_ROOT/work}"
CONFIG="${ELDEN_CONFIG:-$REPO_ROOT/config/elden_config.toml}"
PROFILE="gpu_touch_wifi_usb_v017_dpuflip"
HOST="${ELDEN_OTA_HOST:-erhai@Lenovo-Legion-Y700-Gen-4.local}"
BOOT_BIN=""
OTA_BIN=""
OTA_SHA=""
REBOOT_FLAG=""
USE_DBG3=0
PYTHON_BIN="${ELDEN_PYTHON:-python3}"
DBG3_DEV="${ELDEN_DBG3_DEV:-/dev/cu.usbmodemERHAIDBG3}"

need_arg() { [[ $# -ge 2 ]] || { echo "ERROR: $1 requires an argument" >&2; exit 2; }; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) need_arg "$@"; PROFILE="$2"; shift 2 ;;
    --workdir) need_arg "$@"; WORKDIR="$2"; shift 2 ;;
    --boot-bin) need_arg "$@"; BOOT_BIN="$2"; shift 2 ;;
    --ota-bin) need_arg "$@"; OTA_BIN="$2"; shift 2 ;;
    --ota-sha256) need_arg "$@"; OTA_SHA="$2"; shift 2 ;;
    --host) need_arg "$@"; HOST="$2"; shift 2 ;;
    --dbg3) USE_DBG3=1; shift ;;
    --dbg3-dev) need_arg "$@"; USE_DBG3=1; DBG3_DEV="$2"; shift 2 ;;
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
"$PYTHON_BIN" "$SCRIPT_DIR/verify_release.py" --config "$CONFIG" --boot-bin "$BOOT_BIN" --profile "$PROFILE"

SHA256="$(shasum -a 256 "$BOOT_BIN" | awk '{print $1}')"
OTA_TOOL=/usr/local/bin/elden-ota
STAGE_OTA=""
VERIFY_OTA=""
CLEAN_OTA="/bin/rm -f /tmp/elden_ota_BOOT.BIN"
if [[ -n "$OTA_BIN" || -n "$OTA_SHA" ]]; then
  [[ -f "$OTA_BIN" && "$OTA_SHA" =~ ^[0-9a-f]{64}$ && "$(shasum -a 256 "$OTA_BIN" | awk '{print $1}')" == "$OTA_SHA" ]] ||
    { echo "ERROR: OTA helper checksum mismatch" >&2; exit 1; }
  # Verify the private copy after staging, before executing it as root.
  suffix="$RANDOM-$RANDOM"
  incoming="/tmp/eo-$suffix"
  OTA_TOOL="/var/root/eo-$suffix"
  scp -q "$OTA_BIN" "$HOST:$incoming"
  STAGE_OTA="/usr/bin/install -m 700 $incoming $OTA_TOOL"
  VERIFY_OTA="echo \"$OTA_SHA  $OTA_TOOL\" | /usr/bin/shasum -a 256 -c -"
  CLEAN_OTA="$CLEAN_OTA $incoming $OTA_TOOL"
fi
echo "[2/3] Streaming verified BOOT.BIN (${SHA256:0:12}...) to $HOST:/tmp/elden_ota_BOOT.BIN..."
scp -q "$BOOT_BIN" "$HOST:/tmp/elden_ota_BOOT.BIN"

if [[ "$USE_DBG3" -eq 1 ]]; then
  echo "[3/3] Applying non-interactively via USB DBG3 ($DBG3_DEV) root shell..."
  "$PYTHON_BIN" - "$SCRIPT_DIR/tablet_selfcheck.py" "$DBG3_DEV" "$SHA256" "$REBOOT_FLAG" \
    "$OTA_TOOL" "$STAGE_OTA" "$VERIFY_OTA" "$CLEAN_OTA" <<'PY'
import errno
import importlib.util
import sys

sc_path, dev, sha, rflag, ota, stage, verify, cleanup = sys.argv[1:]
spec = importlib.util.spec_from_file_location("sc", sc_path)
sc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sc)
# Confirm the remote exit status before reboot can tear down the serial link.
try:
    for cmd in (stage, verify, f"{ota} apply /tmp/elden_ota_BOOT.BIN --expected-sha256 {sha} --repair-identity"):
        if not cmd:
            continue
        result = sc.usb_shell_exec(dev, cmd + "; echo OTA_RC=$?", timeout=60.0)
        print(result)
        if "OTA_RC=0" not in result.splitlines():
            sys.exit("DBG3 did not confirm a successful OTA update")
finally:
    sc.usb_shell_exec(dev, cleanup, timeout=5.0)
if rflag == "--reboot":
    try:
        sc.usb_shell_exec(dev, "/sbin/reboot", timeout=5.0)
    except OSError as exc:
        if exc.errno not in (errno.ENXIO, errno.EIO):
            raise
        print(f"[ota_push] USB DBG3 disconnected on reboot ({exc}).")
        sys.exit(0)
PY
else
  echo "[3/3] Applying via on-device elden-ota (atomic rename + BOOT.PREV.BIN rollback + F_FULLFSYNC/F_NOCACHE + fsck_msdos -n)..."
  apply="$OTA_TOOL apply /tmp/elden_ota_BOOT.BIN --expected-sha256 $SHA256 --repair-identity"
  if [[ -n "$STAGE_OTA" ]]; then
    apply="$STAGE_OTA && $VERIFY_OTA && $apply"
  fi
  # One sudo prompt covers staging, verification, apply and cleanup.
  ssh -t "$HOST" "sudo /bin/sh -c 'trap \"$CLEAN_OTA\" EXIT; $apply $REBOOT_FLAG'"
fi
