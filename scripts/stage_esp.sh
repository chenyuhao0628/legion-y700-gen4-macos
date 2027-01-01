#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Stage a verified BOOT.BIN into <workdir>/stage2b/esp.fat with automatic archiving & pre-flash gate.
# Usage:
#   ELDEN_WORKDIR=/path/to/work ELDEN_BUILD_HOST=builder ./scripts/stage_esp.sh --profile gpu_touch_wifi_usb_v017_dpuflip
#   ./scripts/stage_esp.sh --profile gpu_touch_wifi_usb_v017_dpuflip --from-local <file>
#   ./scripts/stage_esp.sh --mark-known-good <release_dir_or_boot_bin>
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
if [[ -n "${ELDEN_ENV_SCRIPT:-}" ]]; then
  source "$ELDEN_ENV_SCRIPT"
fi
WORKDIR="${ELDEN_WORKDIR:-$REPO_ROOT/work}"
STAGE2B="$WORKDIR/stage2b"
RELEASES="$STAGE2B/releases"
VERIFY="$SCRIPT_DIR/verify_release.py"
CONFIG="${ELDEN_CONFIG:-$REPO_ROOT/config/elden_config.toml}"
settings="$(python3 -B "$SCRIPT_DIR/builder/elden_build.py" --config "$CONFIG")"
eval "$settings"
REMOTE_RELEASE_DIR="${ELDEN_REMOTE_RELEASE_DIR:-$REL}"

PROFILE="$DEFAULT_PROFILE"
FROM_LOCAL=""
MARK_GOOD=""
SKIP_ESP_WRITE=0
ALLOW_UNLISTED_MBN=0
IDENTITY_FILE="${ELDEN_IDENTITY_FILE:-}"
SKIP_IDENTITY=0
IDENTITY_TOOL="$SCRIPT_DIR/elden_identity.py"

need_arg() { [[ $# -ge 2 ]] || { echo "ERROR: $1 requires an argument" >&2; exit 2; }; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) need_arg "$@"; PROFILE="$2"; shift 2 ;;
    --workdir) need_arg "$@"; WORKDIR="$2"; STAGE2B="$WORKDIR/stage2b"; RELEASES="$STAGE2B/releases"; shift 2 ;;
    --from-local) need_arg "$@"; FROM_LOCAL="$2"; shift 2 ;;
    --remote-release-dir) need_arg "$@"; REMOTE_RELEASE_DIR="$2"; shift 2 ;;
    --identity) need_arg "$@"; IDENTITY_FILE="$2"; shift 2 ;;
    --skip-identity) SKIP_IDENTITY=1; shift ;;
    --allow-unlisted-lenovo-mbn) ALLOW_UNLISTED_MBN=1; shift ;;
    --mark-known-good) need_arg "$@"; MARK_GOOD="$2"; shift 2 ;;
    --archive-only) SKIP_ESP_WRITE=1; shift ;;
    -h|--help)
      sed -n '3,7p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$RELEASES"

if [[ -n "$MARK_GOOD" ]]; then
  if [[ -d "$MARK_GOOD" && -f "$MARK_GOOD/BOOT.BIN" ]]; then
    TARGET="$(cd "$MARK_GOOD" && pwd)/BOOT.BIN"
  elif [[ -f "$MARK_GOOD" ]]; then
    TARGET="$(cd "$(dirname "$MARK_GOOD")" && pwd)/$(basename "$MARK_GOOD")"
  else
    echo "ERROR: cannot find BOOT.BIN at $MARK_GOOD" >&2
    exit 1
  fi
  ln -sfn "$TARGET" "$RELEASES/KNOWN_GOOD.BOOT.BIN"
  echo "Updated KNOWN_GOOD -> $TARGET"
  shasum -a 256 "$TARGET"
  exit 0
fi

INCOMING="$(mktemp -d "$RELEASES/.incoming.XXXXXXXX")"
trap 'rm -rf "$INCOMING"' EXIT
TMP_BOOT="$INCOMING/BOOT.BIN"

MANIFEST_ARGS=()
if [[ -n "$FROM_LOCAL" ]]; then
  [[ -f "$FROM_LOCAL" ]] || { echo "ERROR: local file not found: $FROM_LOCAL" >&2; exit 1; }
  cp "$FROM_LOCAL" "$TMP_BOOT"
  MANIFEST_ARGS+=(--from-local)
  manifest="$FROM_LOCAL.manifest.json"
  if [[ -L "$FROM_LOCAL" && ! -e "$manifest" && ! -L "$manifest" ]]; then
    manifest="$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve())' "$FROM_LOCAL").manifest.json"
  fi
  if [[ -e "$manifest" || -L "$manifest" ]]; then
    cp "$manifest" "$TMP_BOOT.manifest.json"
  fi
else
  echo "[1/4] Streaming BOOT.BIN from $BUILD_SSH:$REMOTE_RELEASE_DIR..."
  printf -v remote_dir '%q' "$REMOTE_RELEASE_DIR"
  ssh "$BUILD_SSH" "zstd -T0 -3 -c $remote_dir/BOOT.BIN" | zstd -d -f -o "$TMP_BOOT"
  ssh "$BUILD_SSH" "cat $remote_dir/BOOT.BIN.manifest.json" > "$TMP_BOOT.manifest.json"
fi

SHA="$(python3 -B "$SCRIPT_DIR/builder/elden_build.py" --config "$CONFIG" --check-boot "$TMP_BOOT" \
  --profile "$PROFILE" ${MANIFEST_ARGS[@]+"${MANIFEST_ARGS[@]}"})"
SHORT="${SHA:0:8}"
STAMP="$(date +%Y%m%d-%H%M%S)"
REL_DIR="$RELEASES/${STAMP}_${PROFILE}_${SHORT}"

echo "[2/4] Running pre-flash gate (profile=$PROFILE)..."
EXTRA_VERIFY_ARGS=()
if [[ -L "$RELEASES/KNOWN_GOOD.BOOT.BIN" && -f "$RELEASES/KNOWN_GOOD.BOOT.BIN" ]]; then
  EXTRA_VERIFY_ARGS+=(--diff-against "$RELEASES/KNOWN_GOOD.BOOT.BIN")
fi
if [[ "$ALLOW_UNLISTED_MBN" -eq 1 ]]; then
  EXTRA_VERIFY_ARGS+=(--allow-unlisted-lenovo-mbn)
fi

python3 "$VERIFY" --config "$CONFIG" --boot-bin "$TMP_BOOT" --profile "$PROFILE" ${EXTRA_VERIFY_ARGS[@]+"${EXTRA_VERIFY_ARGS[@]}"} | tee "$INCOMING/gate_report.txt"
if [[ -e "$REL_DIR" ]]; then
  REL_DIR="$REL_DIR-$$"
fi
mv "$INCOMING" "$REL_DIR"

if [[ "$SKIP_ESP_WRITE" -eq 1 ]]; then
  echo "[DONE] Archived and verified only (esp.fat untouched): $REL_DIR"
  exit 0
fi

echo "[3/4] Copying verified BOOT.BIN into stage2b/BOOT.BIN and stage2b/esp.fat..."
cp "$REL_DIR/BOOT.BIN" "$STAGE2B/BOOT.BIN"
mcopy -o -i "$STAGE2B/esp.fat" "$STAGE2B/BOOT.BIN" ::/EFI/DARWIN/BOOT.BIN
mcopy -o -i "$STAGE2B/esp.fat" "$STAGE2B/BOOT.BIN" ::/EFI/UNIXNU/BOOT.BIN
if [[ "$SKIP_IDENTITY" -eq 0 && -f "$IDENTITY_TOOL" ]]; then
  _id_file="${IDENTITY_FILE:-$STAGE2B/IDENTITY.BIN}"
  python3 "$IDENTITY_TOOL" ensure --file "$_id_file" --esp-fat "$STAGE2B/esp.fat"
fi
mdir -i "$STAGE2B/esp.fat" ::/EFI/DARWIN/

echo "[4/4] Staged successfully!"
echo "  Archive : $REL_DIR"
echo "  SHA-256 : $SHA"
echo "  Next    : $SCRIPT_DIR/flash_esp.sh --profile $PROFILE"
