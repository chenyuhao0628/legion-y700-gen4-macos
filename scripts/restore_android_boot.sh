#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Safely restore verified stock Android/ZUXOS boot_a (LUN4: 113318+24576) with post-flash readback check.
# Supports default ZUXOS 1.5.10.096 (rb=0, AOSP testkey), ZUXOS 1.1.11.073 (--expected-rollback-index 1738713600),
# and OEM-signed ZUXOS 1.5.10.259/.358 backups (--allow-stock-oem, when tablet vbmeta_a/super match or BL is unlocked).
# Optionally also restore your original LUN0 GPT backup (LBA 0..5 + backup GPT only; LBA 6+ untouched).
#
# Usage:
#   ./scripts/restore_android_boot.sh --boot-img /path/to/stock_boot_a.img --dry-run
#   ./scripts/restore_android_boot.sh --boot-img /path/to/stock_boot_a.img [--expected-rollback-index 1738713600] [--allow-stock-oem]
#   ./scripts/restore_android_boot.sh --boot-img /path/to/stock_boot_a.img --restore-gpt /path/to/gpt_main0.bin [--gpt-backup /path/to/gpt_backup0.bin]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WORKDIR="${ELDEN_WORKDIR:-$REPO_ROOT/work}"
VERIFY="$SCRIPT_DIR/verify_release.py"
SIGN_TOOL="$SCRIPT_DIR/elden-sign-boot.py"
CONFIG="${ELDEN_CONFIG:-$REPO_ROOT/config/elden_config.toml}"
STOCK_BOOT="${ELDEN_STOCK_BOOT:-$WORKDIR/boot.img}"
EDL_SERIAL="${ELDEN_EDL_SERIAL:-}"
GPT_MAIN=""
GPT_BACKUP=""
EXPECTED_RB=""
ALLOW_STOCK_OEM=0

DRY_RUN=0
need_arg() { [[ $# -ge 2 ]] || { echo "ERROR: $1 requires an argument" >&2; exit 2; }; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --workdir) need_arg "$@"; WORKDIR="$2"; STOCK_BOOT="$WORKDIR/boot.img"; shift 2 ;;
    --boot-img) need_arg "$@"; STOCK_BOOT="$2"; shift 2 ;;
    --restore-gpt) need_arg "$@"; GPT_MAIN="$2"; shift 2 ;;
    --gpt-backup) need_arg "$@"; GPT_BACKUP="$2"; shift 2 ;;
    --expected-rollback-index) need_arg "$@"; EXPECTED_RB="$2"; shift 2 ;;
    --allow-stock-oem) ALLOW_STOCK_OEM=1; shift ;;
    --serial) need_arg "$@"; EDL_SERIAL="$2"; shift 2 ;;
    -h|--help)
      sed -n '3,11p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

[[ -f "$STOCK_BOOT" ]] || { echo "ERROR: stock boot.img not found at $STOCK_BOOT" >&2; exit 1; }

if [[ "$ALLOW_STOCK_OEM" -eq 0 && -z "$EXPECTED_RB" ]]; then
  echo "[1/3] Verifying stock boot.img AVB Green Lock invariants (rb=0, AOSP testkey)..."
  if ! python3 "$VERIFY" --config "$CONFIG" --boot-a "$STOCK_BOOT"; then
    echo "  Hint: If restoring a genuine ZUXOS 1.1.11.073 backup (AOSP testkey, rb=1738713600), pass --expected-rollback-index 1738713600." >&2
    echo "  Hint: If restoring a genuine OEM-signed ZUXOS 1.5.10.259/.358 backup (when device vbmeta_a matches or BL is unlocked), pass --allow-stock-oem." >&2
    exit 1
  fi
else
  echo "[1/3] Verifying stock boot.img cryptographic AVB signature & payload digest (allow_oem=${ALLOW_STOCK_OEM}, expected_rb=${EXPECTED_RB:-any})..."
  python3 - "$SIGN_TOOL" "$STOCK_BOOT" "$ALLOW_STOCK_OEM" "$EXPECTED_RB" <<'PY'
import importlib.util, sys
from pathlib import Path

tool_path = Path(sys.argv[1])
boot_path = Path(sys.argv[2])
allow_oem = sys.argv[3] == "1"
exp_rb = int(sys.argv[4], 0) if sys.argv[4] else None

spec = importlib.util.spec_from_file_location("elden_sign_boot", tool_path)
assert spec and spec.loader
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

info = mod.inspect_avb_boot(boot_path, expected_rollback_index=exp_rb)
allowed_codes = {"pubkey_mismatch"} if allow_oem else set()
fatal = [it for it in info["issues"] if it["code"] not in allowed_codes]
if fatal or not info["signature_valid"] or not info["payload_hash_valid"]:
    for it in fatal:
        print(f"  [FAIL] [{it['code']}] {it['message']}", file=sys.stderr)
    sys.exit("ERROR: stock boot.img failed structural or cryptographic AVB verification")
print(
    f"  AVB OK: size={info['size']} rb={info['rollback_index']} flags={info['flags']} "
    f"loc={info['location']} pubkey_sha1={info['pubkey_sha1']} "
    f"aosp_testkey={info['pubkey_matches_aosp_testkey']}"
)
if allow_oem and not info["pubkey_matches_aosp_testkey"]:
    print(
        "  [WARN] OEM-signed stock boot_a detected: ensure your tablet's vbmeta_a/super belong to "
        "this same ZUXOS build (or Bootloader is unlocked) before booting Android."
    )
PY
fi
EXPECTED_SHA="$(shasum -a 256 "$STOCK_BOOT" | awk '{print $1}')"
echo "  Verified stock boot.img SHA-256: $EXPECTED_SHA"

GPT_MAIN_SECTORS=0
GPT_MAIN_SAFE=""
GPT_BACKUP_LBA=""
GPT_BACKUP_SECTORS=0
if [[ -n "$GPT_MAIN" ]]; then
  echo "[1b/3] Validating original LUN0 GPT backup ($GPT_MAIN)..."
  mkdir -p "$WORKDIR"
  GPT_MAIN_SAFE="$WORKDIR/.verified_gpt0_lba0_5.bin"
  GPT_INFO="$(python3 - "$GPT_MAIN" "$GPT_BACKUP" "$GPT_MAIN_SAFE" <<'PY'
import struct, sys, zlib
from pathlib import Path

main_p = Path(sys.argv[1])
bak_p = Path(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[2] else None
safe_out = Path(sys.argv[3])
if not main_p.is_file():
    sys.exit(f"ERROR: GPT primary backup not found: {main_p}")
raw = main_p.read_bytes()
if len(raw) < 24576 or len(raw) % 4096 != 0:
    sys.exit(f"ERROR: {main_p} size {len(raw)} must be >= 24576 B (6x4K UFS sectors) and 4096-byte aligned")
hdr = bytearray(raw[4096:4096 + 92])
if hdr[:8] != b"EFI PART":
    sys.exit(f"ERROR: {main_p} missing 'EFI PART' signature at LBA 1 (4K sector offset 4096)")
hdr_sz = struct.unpack("<I", hdr[12:16])[0]
orig_crc = struct.unpack("<I", hdr[16:20])[0]
hdr[16:20] = b"\x00\x00\x00\x00"
calc_crc = zlib.crc32(raw[4096:4096 + 16] + b"\x00\x00\x00\x00" + raw[4096 + 20:4096 + hdr_sz]) & 0xFFFFFFFF
if calc_crc != orig_crc:
    sys.exit(f"ERROR: {main_p} primary GPT header CRC32 mismatch (got {calc_crc:#x}, expected {orig_crc:#x})")
cur_lba, bak_lba, first_lba, last_lba = struct.unpack("<QQQQ", raw[4096 + 24:4096 + 56])
if cur_lba != 1 or first_lba != 6:
    sys.exit(f"ERROR: unexpected LUN0 GPT geometry (cur_lba={cur_lba}, first_usable_lba={first_lba}; expected 1 and 6)")
# Strictly write ONLY GPT metadata sectors LBA 0..5 (24,576 B) so protected sda1..sda15 (LBA 6+) are NEVER touched.
raw_sectors = len(raw) // 4096
main_sectors = 6
safe_out.write_bytes(raw[:24576])
sliced_note = f"sliced-from-{raw_sectors}" if raw_sectors > 6 else "exact-6"
bak_start = ""
bak_sectors = 0
if bak_p:
    if not bak_p.is_file():
        sys.exit(f"ERROR: GPT backup file not found: {bak_p}")
    braw = bak_p.read_bytes()
    if len(braw) < 4096 or len(braw) % 4096 != 0:
        sys.exit(f"ERROR: {bak_p} size {len(braw)} must be 4096-byte aligned")
    if braw[-4096:-4096 + 8] != b"EFI PART":
        sys.exit(f"ERROR: {bak_p} missing 'EFI PART' signature in last 4K sector")
    bak_sectors = len(braw) // 4096
    bak_start = str(bak_lba - bak_sectors + 1)
print(f"{main_sectors} {bak_start or '-'} {bak_sectors} {sliced_note}")
PY
)"
  read -r GPT_MAIN_SECTORS GPT_BACKUP_LBA GPT_BACKUP_SECTORS GPT_SLICED_NOTE <<< "$GPT_INFO"
  GPT_MAIN_SHA="$(shasum -a 256 "$GPT_MAIN_SAFE" | awk '{print $1}')"
  echo "  Verified primary LUN0 GPT: ${GPT_MAIN_SECTORS} sectors (LBA 0..5, ${GPT_SLICED_NOTE}, SHA-256 ${GPT_MAIN_SHA:0:12}..., LBA 6+ untouched)"
  if [[ "$GPT_BACKUP_LBA" != "-" ]]; then
    GPT_BACKUP_SHA="$(shasum -a 256 "$GPT_BACKUP" | awk '{print $1}')"
    echo "  Verified backup  LUN0 GPT: ${GPT_BACKUP_SECTORS} sectors (LBA ${GPT_BACKUP_LBA}+${GPT_BACKUP_SECTORS}, SHA-256 ${GPT_BACKUP_SHA:0:12}...)"
  fi
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  rm -f "$GPT_MAIN_SAFE"
  echo "[DRY-RUN PASS] Stock boot.img$( [[ -n "$GPT_MAIN" ]] && echo " + LUN0 GPT backup" ) verified. No device write performed."
  exit 0
fi

SERIAL_ARGS=()
if [[ -n "$EDL_SERIAL" ]]; then
  SERIAL_ARGS=(-S "$EDL_SERIAL")
fi

echo "[2/3] Flashing stock boot_a (4/113318+24576)$( [[ -n "$GPT_MAIN" ]] && echo " + LUN0 GPT metadata" ) and reading back..."
cd "$WORKDIR"
TMP_READBACK="$WORKDIR/verify_restore_readback.img"
TMP_GPT_RB="$WORKDIR/verify_restore_gpt_readback.bin"
TMP_GPT_BAK_RB="$WORKDIR/verify_restore_gpt_backup_readback.bin"
rm -f "$TMP_READBACK" "$TMP_GPT_RB" "$TMP_GPT_BAK_RB"

QDL_OPS=(write 4/113318 "$STOCK_BOOT" read 4/113318+24576 "$TMP_READBACK")
if [[ -n "$GPT_MAIN" ]]; then
  QDL_OPS+=(write 0/0 "$GPT_MAIN_SAFE" read "0/0+${GPT_MAIN_SECTORS}" "$TMP_GPT_RB")
  if [[ "$GPT_BACKUP_LBA" != "-" ]]; then
    QDL_OPS+=(write "0/${GPT_BACKUP_LBA}" "$GPT_BACKUP" read "0/${GPT_BACKUP_LBA}+${GPT_BACKUP_SECTORS}" "$TMP_GPT_BAK_RB")
  fi
fi

qdl -s ufs "${SERIAL_ARGS[@]}" prog_firehose_ddr.elf "${QDL_OPS[@]}"
rm -f "$GPT_MAIN_SAFE"

echo "[3/3] Comparing readback SHA-256..."
RB_SHA="$(shasum -a 256 "$TMP_READBACK" | awk '{print $1}')"
if [[ "$RB_SHA" != "$EXPECTED_SHA" ]]; then
  echo "FAIL: boot_a readback SHA-256 mismatch! got=$RB_SHA expected=$EXPECTED_SHA" >&2
  exit 1
fi
if [[ -n "$GPT_MAIN" ]]; then
  GPT_RB_SHA="$(shasum -a 256 "$TMP_GPT_RB" | awk '{print $1}')"
  if [[ "$GPT_RB_SHA" != "$GPT_MAIN_SHA" ]]; then
    echo "FAIL: LUN0 primary GPT readback SHA-256 mismatch! got=$GPT_RB_SHA expected=$GPT_MAIN_SHA" >&2
    exit 1
  fi
  if [[ "$GPT_BACKUP_LBA" != "-" ]]; then
    GPT_BAK_RB_SHA="$(shasum -a 256 "$TMP_GPT_BAK_RB" | awk '{print $1}')"
    if [[ "$GPT_BAK_RB_SHA" != "$GPT_BACKUP_SHA" ]]; then
      echo "FAIL: LUN0 backup GPT readback SHA-256 mismatch! got=$GPT_BAK_RB_SHA expected=$GPT_BACKUP_SHA" >&2
      exit 1
    fi
    echo "PASS ✅ Stock boot_a ($RB_SHA) + LUN0 primary/backup GPT ($GPT_RB_SHA / $GPT_BAK_RB_SHA) restored and verified byte-for-byte."
  else
    echo "PASS ✅ Stock boot_a ($RB_SHA) + original LUN0 primary GPT ($GPT_RB_SHA) restored and verified byte-for-byte."
  fi
else
  echo "PASS ✅ Stock boot_a restored and verified byte-for-byte ($RB_SHA)."
  echo "Note: If you carved macos_esp/macos_nvram/macos in Stage 2B and want to reclaim full Android userdata, re-run with --restore-gpt <your_original_gpt_main0.bin>."
fi
