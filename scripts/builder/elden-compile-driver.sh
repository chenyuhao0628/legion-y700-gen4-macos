#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build-host fast incremental driver compiler using an EXISTING locked Docker image
# (never triggers Docker rebuild or wipes builder/out/k27/kernel.macho).
#
# Usage:
#   ./scripts/builder/elden-compile-driver.sh [--validate-only] <DriverName> <RelativeCppPath> <RelativeDescriptorJson> [extra_cpp ...]
# Example:
#   ./scripts/builder/elden-compile-driver.sh ErhaiTouch drivers/board/erhai/touch/Nt36536.cpp drivers/board/erhai/touch/ErhaiTouch.json
set -euo pipefail

VALIDATE_ONLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --validate-only) VALIDATE_ONLY=1; shift ;;
    -h|--help)
      sed -n '2,9p' "$0"
      exit 0
      ;;
    --) shift; break ;;
    -*)
      echo "ERROR: unknown option '$1'" >&2
      exit 2
      ;;
    *) break ;;
  esac
done

if [[ $# -lt 3 ]]; then
  echo "Usage: $0 [--validate-only] <DriverName> <RelativeCppPath> <RelativeDescriptorJson> [extra_cpp ...]" >&2
  exit 2
fi

DRIVER="$1"
CPP_REL="$2"
DESC_REL="$3"
shift 3
EXTRA_CPPS=("$@")

# Pitfall #59 arg-order validation: arg 3 MUST be a descriptor .json and source args MUST be C/C++/ObjC sources.
if [[ "$DESC_REL" != *.json ]]; then
  echo "ERROR (Pitfall #59): arg 3 (<RelativeDescriptorJson>) must end in '.json', got '$DESC_REL'!" >&2
  echo "Usage: $0 <DriverName> <RelativeCppPath> <RelativeDescriptorJson> [extra_cpp ...]" >&2
  exit 2
fi

for src in "$CPP_REL" ${EXTRA_CPPS[@]+"${EXTRA_CPPS[@]}"}; do
  case "$src" in
    *.c|*.cc|*.cpp|*.cxx|*.m|*.mm) ;;
    *.json)
      echo "ERROR (Pitfall #59): descriptor '$src' passed in source-file slot; descriptor .json must be arg 3!" >&2
      exit 2
      ;;
    *)
      echo "ERROR (Pitfall #59): source argument '$src' must end in .c/.cc/.cpp/.cxx/.m/.mm" >&2
      exit 2
      ;;
  esac
done

# Pitfall #59 multi-kext & board-flag safety guards (require explicit override or canonical multi-kext entrypoint).
ALLOW_SINGLE="${ELDEN_ALLOW_SINGLE_COMPILE:-0}"
case "$DRIVER" in
  NativeUfs)
    echo "[WARN] (Pitfall #47/#59) NativeUfs requires BOTH storage_driver(persistent=False) and storage_driver(persistent=True) to preserve _native_ufs_esp_rw_active." >&2
    if [[ "$ALLOW_SINGLE" != "1" ]]; then
      echo "REFUSING single-object compile for NativeUfs: build both variants via drivers.py::storage_driver(persistent=False/True) (or set ELDEN_ALLOW_SINGLE_COMPILE=1)." >&2
      exit 2
    fi
    ;;
  Sm8750Wifi)
    echo "[WARN] (Pitfall #59) Wi-Fi changes typically require rebuilding BOTH Sm8750Wifi and Sm8750WifiEthernet together via 'ERHAI_BOARD=elden python3 /project/tools/build-support/wifi-kexts.py' inside the locked Docker image." >&2
    ;;
  Sm8750WifiEthernet)
    echo "[WARN] (Pitfall #59) Sm8750WifiEthernet requires generated /build/wifi/ErhaiWifiBoard.h and drivers/soc/wifi/include headers." >&2
    if [[ "$ALLOW_SINGLE" != "1" ]]; then
      echo "REFUSING generic single-object compile for Sm8750WifiEthernet: run 'ERHAI_BOARD=elden python3 /project/tools/build-support/wifi-kexts.py' inside locked Docker (or set ELDEN_ALLOW_SINGLE_COMPILE=1)." >&2
      exit 2
    fi
    ;;
  Sm8750Gpu)
    echo "Build Sm8750Gpu with drivers.py --groups gpu and mount the pinned TurnipMetal source at /turnipmetal:ro." >&2
    exit 2
    ;;
  Sm8750Dpu|NativeGopDisplay)
    echo "[WARN] (Pitfall #59) $DRIVER requires board flags SM8750_DPU_IOSURFACE_CACHE_MODE=1 and NATIVE_GOP_IOMFB_ABI=2." >&2
    if [[ "$ALLOW_SINGLE" != "1" ]]; then
      echo "REFUSING generic single-object compile for $DRIVER: run 'ERHAI_BOARD=elden python3 /project/tools/build-support/drivers.py --groups display' inside locked Docker (or set ELDEN_ALLOW_SINGLE_COMPILE=1)." >&2
      exit 2
    fi
    ;;
  ErhaiAudio)
    echo "[WARN] (Pitfall #31/#59) ErhaiAudio MUST compile with ERHAI_BOARD=elden (Aw88461.o only, ZERO Aw88261.o)." >&2
    if [[ "$ALLOW_SINGLE" != "1" ]]; then
      echo "REFUSING generic single-object compile for ErhaiAudio: build via 'ERHAI_BOARD=elden' drivers/soc/audio/compile.py (or set ELDEN_ALLOW_SINGLE_COMPILE=1)." >&2
      exit 2
    fi
    ;;
  ErhaiPower)
    echo "[WARN] (Pitfall #30/#59) ErhaiPower MUST compile with ERHAI_BOARD=elden (enforces -DELDEN_POWER_READONLY=1 via drivers/soc/power/compile.py)." >&2
    if [[ "$ALLOW_SINGLE" != "1" ]]; then
      echo "REFUSING generic single-object compile for ErhaiPower: build via 'ERHAI_BOARD=elden' drivers/soc/power/compile.py (or set ELDEN_ALLOW_SINGLE_COMPILE=1)." >&2
      exit 2
    fi
    ;;
  Sm8750Bluetooth)
    echo "[WARN] (Pitfall #18/#59) Sm8750Bluetooth requires ELDEN_BT_WCN7861=1 (added only by bluetooth_driver() in drivers.py, NOT generic compile_driver())." >&2
    if [[ "$ALLOW_SINGLE" != "1" ]]; then
      echo "REFUSING generic single-object compile for Sm8750Bluetooth: run 'ERHAI_BOARD=elden python3 /project/tools/build-support/drivers.py --groups bluetooth' inside locked Docker (or set ELDEN_ALLOW_SINGLE_COMPILE=1)." >&2
      exit 2
    fi
    ;;
esac

if [[ "$VALIDATE_ONLY" -eq 1 ]]; then
  echo "PASS ✅ Validated arguments for $DRIVER ($CPP_REL + ${#EXTRA_CPPS[@]} extra, desc=$DESC_REL)"
  exit 0
fi

SCRIPT_DIR="$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve().parent)' "${BASH_SOURCE[0]}")"
if [[ -n "${ELDEN_ENV_SCRIPT:-}" ]]; then
  source "$ELDEN_ENV_SCRIPT"
fi
settings="$(python3 -B "$SCRIPT_DIR/elden_build.py" --config "${ELDEN_CONFIG:-$SCRIPT_DIR/../../config/elden_config.toml}" --check-version --source-only)"
eval "$settings"
BOARD="${ERHAI_BOARD:-elden}"

[[ -d "$REPO" ]] || { echo "ERROR: repo not found: $REPO" >&2; exit 1; }
[[ -f "$REPO/$DESC_REL" ]] || { echo "ERROR: descriptor not found under repo: $REPO/$DESC_REL" >&2; exit 1; }
for src in "$CPP_REL" ${EXTRA_CPPS[@]+"${EXTRA_CPPS[@]}"}; do
  [[ -f "$REPO/$src" ]] || { echo "ERROR: source file not found under repo: $REPO/$src" >&2; exit 1; }
done
[[ -d "$OUT/builder" ]] || { echo "ERROR: $OUT/builder missing (refusing to invoke tools/build)" >&2; exit 1; }
docker image inspect "$DOCKER_IMG" >/dev/null 2>&1 || {
  echo "ERROR: locked Docker image $DOCKER_IMG not found locally! Refusing to rebuild." >&2
  exit 1
}

exec 9<"$OUT"
flock -n 9 || { echo "Build already running in $OUT" >&2; exit 1; }
OBJ_DIR="$OUT/native-kexts/$DRIVER"
STAGED="$(mktemp -d "$OUT/.compile-XXXXXXXX")"
trap 'rm -rf "$STAGED"' EXIT
if [[ -d "$OUT/native-kexts/include" ]]; then
  cp -a "$OUT/native-kexts/include" "$STAGED/"
fi

echo "[elden-compile-driver] Compiling $DRIVER (ERHAI_BOARD=$BOARD) inside locked image $DOCKER_IMG (with -i)..."
docker run --rm -i --platform linux/amd64 --network none \
  --user "$(id -u):$(id -g)" \
  -v "$OUT:/build:ro" \
  -v "$STAGED:/build/native-kexts" \
  -v "$REPO:/project:ro" \
  -v "$INP/MacOSX26.1.sdk:/macos-sdk:ro" \
  -w /build/builder \
  -e HOME=/tmp \
  -e PATH=/usr/lib/llvm-21/bin:/usr/bin:/bin \
  -e PYTHONDONTWRITEBYTECODE=1 \
  -e MACOS_SDK=/macos-sdk \
  -e ERHAI_BOARD="$BOARD" \
  -e DRIVER_NAME="$DRIVER" \
  -e CPP_LIST="$CPP_REL ${EXTRA_CPPS[*]+"${EXTRA_CPPS[*]}"}" \
  -e DESC_REL="$DESC_REL" \
  "$DOCKER_IMG" \
  python3 - <<'PY'
import os, runpy
from pathlib import Path

d = runpy.run_path("/project/tools/build-support/drivers.py")
d["stage_common_headers"]()
inc = Path("/build/native-kexts/include")
driver = os.environ["DRIVER_NAME"]
cpps = [Path("/project") / p for p in os.environ["CPP_LIST"].split() if p.strip()]
desc = Path("/project") / os.environ["DESC_REL"]

if driver == "ErhaiTouch" and cpps == [desc.parent / "Nt36536.cpp"] and desc.name == "ErhaiTouch.json":
    runpy.run_path(str(desc.parent / "compile.py"))
elif driver == "Sm8750Policy":
    if desc != Path("/project/drivers/common/policy/Sm8750Policy.json") or cpps != [desc.with_suffix("") / "Sm8750Policy.cpp"]:
        raise SystemExit("Sm8750Policy requires drivers/common/policy/Sm8750Policy/Sm8750Policy.cpp and Sm8750Policy.json")
    d["policy_driver"]()
elif driver == "Sm8750Wifi":
    wifi_work = Path("/build/wifi")
    board_hdr = wifi_work / "ErhaiWifiBoard.h"
    if not board_hdr.is_file():
        raise SystemExit(f"ERROR: {board_hdr} missing; generate via wifi-kexts.py first")
    wifi_root = Path("/project/drivers/soc/wifi")
    includes = [wifi_work, wifi_root / "Sm8750Wifi", wifi_root / "include", d["INCLUDE"]]
    d["compile_driver"](driver, cpps, includes, descriptor=desc)
else:
    d["compile_driver"](
        driver,
        cpps,
        [inc],
        ["U:TARGET_OS_OSX", "TARGET_OS_OSX=1"],
        descriptor=desc,
    )
print(f"Compiled {driver}: {[p.name for p in cpps]}")
PY

if [[ ! -s "$STAGED/$DRIVER.json" || ! -s "$STAGED/$DRIVER/objects.json" ]] || ! compgen -G "$STAGED/$DRIVER/*.o" >/dev/null; then
  echo "FAIL: incomplete compiler output for $DRIVER" >&2
  exit 1
fi
if [[ "$DRIVER" == Sm8750Policy ]]; then
  python3 -B "$SCRIPT_DIR/elden_build.py" --check-policy "$STAGED/$DRIVER/Sm8750Policy.o"
fi
mkdir -p "$OUT/native-kexts"
if [[ -d "$OBJ_DIR" ]]; then mv "$OBJ_DIR" "$STAGED/previous"; fi
if ! mv "$STAGED/$DRIVER" "$OBJ_DIR" || ! mv "$STAGED/$DRIVER.json" "$OBJ_DIR.json"; then
  if [[ -d "$OBJ_DIR" ]]; then mv "$OBJ_DIR" "$STAGED/failed"; fi
  if [[ -d "$STAGED/previous" ]]; then mv "$STAGED/previous" "$OBJ_DIR"; fi
  exit 1
fi
echo "PASS ✅ Updated $DRIVER under $OBJ_DIR:"
ls -lh "$OBJ_DIR"/*.o
