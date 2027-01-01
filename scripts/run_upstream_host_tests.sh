#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
#
# Compile and execute patched upstream (7e6ee045 / v1.1.0 + patches/v1.1.0-elden + boards/elden)
# C/C++ host regression test suites under AddressSanitizer + UndefinedBehaviorSanitizer.
# Portable across Ubuntu Linux (ubuntu-latest CI) and macOS (bash 3.2+).
set -euo pipefail

UPSTREAM_REPO="https://github.com/yzddmr6/onepluspad-2pro-macos.git"
UPSTREAM_COMMIT="7e6ee045c7da64aacc8f24fb7ec8e6a7ea2e34e0"
UPSTREAM_SHORT="7e6ee045"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
UPSTREAM_DIR=""
KEEP_WORKDIR=0
NO_SANITIZERS=0
JOBS=""

usage() {
  cat <<'EOF'
Usage: scripts/run_upstream_host_tests.sh [options]

Shallow-fetches upstream onepluspad-2pro-macos pinned to 7e6ee045 (or copies
--upstream-dir), verifies and applies all patches in patches/v1.1.0-elden/,
copies boards/elden/, generates board headers, and compiles + executes all
portable C/C++ host test suites under ASan + UBSan.

Options:
  --upstream-dir <dir>   Use an existing clean upstream checkout at 7e6ee045 (copied read-only)
  --repo-root <dir>      Path to legion-y700-gen4-macos repo root (default: auto-detected)
  --keep-workdir         Preserve temporary build/test directory for debugging
  --no-sanitizers        Build without -fsanitize=address,undefined
  --jobs <N>             Parallel compile/run workers (default: auto, capped at 8)
  --help                 Show this help message and exit
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --upstream-dir)
      [ $# -ge 2 ] || { echo "ERROR: --upstream-dir requires a directory argument" >&2; exit 2; }
      UPSTREAM_DIR="$2"
      shift 2
      ;;
    --repo-root)
      [ $# -ge 2 ] || { echo "ERROR: --repo-root requires a directory argument" >&2; exit 2; }
      REPO_ROOT="$2"
      shift 2
      ;;
    --keep-workdir)
      KEEP_WORKDIR=1
      shift
      ;;
    --no-sanitizers)
      NO_SANITIZERS=1
      shift
      ;;
    --jobs)
      [ $# -ge 2 ] || { echo "ERROR: --jobs requires a positive integer" >&2; exit 2; }
      JOBS="$2"
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown option '$1' (run with --help)" >&2
      exit 2
      ;;
  esac
done

if [ ! -d "$REPO_ROOT" ]; then
  echo "ERROR: --repo-root directory not found: $REPO_ROOT" >&2
  exit 2
fi
REPO_ROOT="$(cd "$REPO_ROOT" && pwd)"
PATCH_DIR="$REPO_ROOT/patches/v1.1.0-elden"
SERIES_FILE="$PATCH_DIR/series"
BOARD_SRC="$REPO_ROOT/boards/elden"

if [ ! -f "$SERIES_FILE" ]; then
  echo "ERROR: missing patch series file: $SERIES_FILE" >&2
  exit 2
fi
if [ ! -d "$BOARD_SRC" ]; then
  echo "ERROR: missing board directory: $BOARD_SRC" >&2
  exit 2
fi
if [ -n "$UPSTREAM_DIR" ]; then
  if [ ! -d "$UPSTREAM_DIR" ]; then
    echo "ERROR: --upstream-dir directory not found: $UPSTREAM_DIR" >&2
    exit 2
  fi
  UPSTREAM_DIR="$(cd "$UPSTREAM_DIR" && pwd)"
fi

if [ -z "$JOBS" ]; then
  if command -v nproc >/dev/null 2>&1; then
    JOBS="$(nproc)"
  elif command -v sysctl >/dev/null 2>&1; then
    JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
  else
    JOBS=4
  fi
  if [ "$JOBS" -gt 8 ]; then
    JOBS=8
  fi
fi
case "$JOBS" in
  ''|*[!0-9]*|0)
    echo "ERROR: --jobs must be a positive integer (got '$JOBS')" >&2
    exit 2
    ;;
esac

if [ -z "${CXX:-}" ]; then
  if command -v clang++ >/dev/null 2>&1; then
    CXX="clang++"
  else
    CXX="c++"
  fi
fi
if [ -z "${CC:-}" ]; then
  if command -v clang >/dev/null 2>&1; then
    CC="clang"
  else
    CC="cc"
  fi
fi

for tool in git python3 "$CC" "$CXX"; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: required tool not found in PATH: $tool" >&2
    exit 1
  fi
done

if [ "$NO_SANITIZERS" -eq 1 ]; then
  SAN_FLAGS=""
  SAN_LABEL="none"
else
  SAN_FLAGS="-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer"
  SAN_LABEL="ASan+UBSan"
fi

CXXFLAGS_BASE="-std=c++20 -O1 -g $SAN_FLAGS -Wall -Wextra"
CFLAGS_BASE="-std=c11 -O1 -g $SAN_FLAGS -Wall -Wextra"

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/elden-host-tests.XXXXXX")"
cleanup() {
  if [ "$KEEP_WORKDIR" -eq 1 ]; then
    echo "NOTE: keeping workdir: $WORKDIR"
  else
    rm -rf "$WORKDIR"
  fi
}
trap cleanup EXIT

UP="$WORKDIR/upstream"
OUT="$WORKDIR/out"
mkdir -p "$UP" "$OUT/gen-elden" "$OUT/gen-erhai" "$OUT/obj" "$OUT/bin" "$OUT/results"

echo "=== ELDEN UPSTREAM HOST TESTS (upstream=$UPSTREAM_SHORT, sanitizers=$SAN_LABEL, jobs=$JOBS) ==="
echo "  Compiler : $CXX ($("$CXX" --version | head -n 1))"
echo "  Python   : $(python3 --version)"

if [ -n "$UPSTREAM_DIR" ]; then
  echo "[1/4] Copying pre-cloned upstream directory into isolated workdir..."
  cp -R "$UPSTREAM_DIR/." "$UP/"
else
  echo "[1/4] Shallow-fetching upstream $UPSTREAM_REPO @ $UPSTREAM_COMMIT..."
  git -C "$UP" init -q
  git -C "$UP" remote add origin "$UPSTREAM_REPO"
  git -C "$UP" fetch --depth 1 origin "$UPSTREAM_COMMIT"
  git -C "$UP" checkout -q --detach FETCH_HEAD
fi

ACTUAL_HEAD="$(git -C "$UP" rev-parse HEAD 2>/dev/null || true)"
if [ -n "$ACTUAL_HEAD" ] && [ "$ACTUAL_HEAD" != "$UPSTREAM_COMMIT" ]; then
  echo "ERROR: upstream HEAD is '$ACTUAL_HEAD', expected '$UPSTREAM_COMMIT'" >&2
  exit 1
fi

echo "[2/4] Verifying and applying patches/v1.1.0-elden/ + copying boards/elden/..."
PATCH_COUNT=0
while IFS= read -r p || [ -n "$p" ]; do
  case "$p" in
    ""|\#*) continue ;;
  esac
  PF="$PATCH_DIR/$p"
  if [ ! -f "$PF" ]; then
    echo "ERROR: patch listed in series not found: $PF" >&2
    exit 1
  fi
  git -C "$UP" apply --check "$PF"
  git -C "$UP" apply "$PF"
  PATCH_COUNT=$((PATCH_COUNT + 1))
done < "$SERIES_FILE"
rm -rf "$UP/boards/elden"
cp -R "$BOARD_SRC" "$UP/boards/elden"
echo "  Applied $PATCH_COUNT patches cleanly (0 fuzz) and installed boards/elden/."

python3 "$REPO_ROOT/tests/installer_assembly_smoke.py" "$UP"
python3 -m unittest discover -s "$UP/firmware/boot-manager/tests" -p "test_menu_watchdog.py" -v

echo "[3/4] Generating board headers & shared host fixtures..."
cd "$UP"
if [ -z "${TURNIPMETAL:-}" ] && [ -z "${TURNIPMETAL_DIR:-}" ]; then
  TURNIPMETAL="$WORKDIR/metal-source.git"
  export TURNIPMETAL
  git init -q "$TURNIPMETAL"
  python3 - "$TURNIPMETAL" <<'PYTM'
import subprocess, sys, tomllib
from pathlib import Path
pin = tomllib.loads(Path("pins/turnipmetal.lock.toml").read_text())["source"]
subprocess.run(["git", "-C", sys.argv[1], "fetch", "--depth=1", pin["url"], pin["commit"]], check=True)
PYTM
fi
TURNIPMETAL_SOURCE="$(python3 tools/build-support/turnipmetal.py "$WORKDIR")"
# Stage SurfacePixels.h in an isolated include dir so TurnipMetal's top-level VERSION file
# never shadows C++20 <version> on case-insensitive macOS APFS.
mkdir -p "$OUT/turnipmetal-hdr"
cp "$TURNIPMETAL_SOURCE/SurfacePixels.h" "$OUT/turnipmetal-hdr/SurfacePixels.h"
# Exercise the release overlays against the actual pin. A local development
# override can deliberately contain changes that fail the release digests.
if [ -z "${TURNIPMETAL_DIR:-}" ]; then
  python3 -B - "$REPO_ROOT" "$TURNIPMETAL_SOURCE" "$OUT" <<'PYTM'
import hashlib
from pathlib import Path
import sys
import tomllib

sys.path.insert(0, sys.argv[1])
from tools.EldenMetalNPU.native import graphics, stage
from tools.EldenMetalNPU.runtime import air, driver

source, out = map(Path, sys.argv[2:])
pin = tomllib.loads(Path("pins/turnipmetal.lock.toml").read_text())["source"]["commit"]
if not pin == stage.METAL == driver.PIN:
    sys.exit("TurnipMetal board, kernel and driver pins disagree")
if hashlib.sha256((source / "tools/metal_driver.py").read_bytes()).hexdigest() != driver.BUILDER:
    sys.exit("unexpected TurnipMetal driver build helper")
if driver.tree_digest(source / "kernel") != graphics.KERNEL:
    sys.exit("unexpected TurnipMetal kernel sources")
driver.stage(source, out / "driver-stage", isolated=False, trial=True)
air.stage(source, out / "air-stage")
print(f"  TurnipMetal {pin[:8]} driver and AIR patches applied cleanly.")
PYTM
fi
python3 - "$TURNIPMETAL_SOURCE" <<'PYTM'
from pathlib import Path
import sys
import tomllib

source = Path(sys.argv[1])
texture = (source / "driver/Texture.mm").read_text()
usage = texture.split("MTLTextureUsage usageOf(", 1)[1].split("}", 1)[0]
for token in ("descriptor.usage != MTLTextureUsageUnknown", "MTLTextureUsageShaderRead",
              "MTLTextureUsagePixelFormatView", "MTLTextureUsageShaderWrite", "MTLTextureUsageRenderTarget"):
    if token not in usage:
        sys.exit(f"TurnipMetal default texture usage missing {token}")
if ".usage = usageOf(descriptor)" not in texture:
    sys.exit("TurnipMetal does not apply default texture usage")
hidpi = tomllib.loads(Path("boards/elden/board.toml").read_text())["display"]["hidpi"]
logical = hidpi["logical_sizes"]
low_res = hidpi.get("low_res_sizes", [])
def _ubwc_ok(w, h):
    au = lambda v, a: (v + a - 1) // a * a
    flags = au(au(au(w, 16) // 16, 64) * au(au(h, 4) // 4, 16), 4096)
    row = au(w * 4, 256)
    tiles = au(row * au(h, 16), 4096)
    return flags + tiles <= row * au(h, 64) + 65536
if not logical or any(
    w <= 0 or h <= 0 or (w & 1) or (h & 1) or 2 * w > 4096 or 2 * h > 4096
    or not _ubwc_ok(2 * h, 2 * w) or not _ubwc_ok(2 * w, 2 * h)
    for w, h in logical
):
    sys.exit("Elden HiDPI logical_sizes must be non-empty, even, <= 4096, and UBWC 5.0-safe in both orientations (Pitfall #87)")
if any(
    w <= 0 or h <= 0 or (w & 1) or (h & 1) or w > 4096 or h > 4096
    or not _ubwc_ok(h, w) or not _ubwc_ok(w, h)
    for w, h in low_res
):
    sys.exit("Elden HiDPI low_res_sizes must be even, <= 4096, and UBWC 5.0-safe in both orientations (Pitfall #87)")
PYTM

# Board headers generated directly from boards/elden/board.toml
python3 drivers/common/touch/board-header.py boards/elden/board.toml "$OUT/gen-elden/TouchBoard.h"
python3 drivers/soc/audio/board-header.py boards/elden/board.toml "$OUT/gen-elden/ErhaiAudioBoard.h"
python3 drivers/soc/display/dpu/board-header.py boards/elden/board.toml "$OUT/gen-elden/ErhaiDpuBoard.h"
python3 drivers/soc/sensors/board-header.py boards/elden/board.toml "$OUT/gen-elden/ErhaiSensorsBoard.h"
python3 drivers/soc/thermal/board-header.py boards/elden/board.toml "$OUT/gen-elden/ErhaiThermalConnectors.h"
python3 drivers/soc/usb/host/board-header.py boards/elden/board.toml "$OUT/gen-elden/ErhaiUsbHostBoard.h"
python3 drivers/soc/wifi/board-header.py boards/elden/board.toml "$OUT/gen-elden/ErhaiWifiBoard.h"
python3 drivers/soc/wifi/tooling/awdl-abi.py self-test
python3 drivers/soc/video/video-pin.py boards/elden/board.toml boards/elden/pins/vendor-firmware.lock.toml "$OUT/gen-elden/ErhaiVideoBoard.h"
python3 - "$OUT/gen-elden/ErhaiPowerBoard.h" "$OUT/gen-erhai/ErhaiPowerBoard.h" "$OUT/gen-elden/TouchFirmware.h" <<'PY'
import ast, sys, tomllib
from pathlib import Path
src = Path("drivers/soc/power/compile.py").read_text()
# Extract pure-Python helper functions (CELL, WIRED, literal, constant, write_board_header) without running top-level Docker build.
tree = ast.parse(src)
mod_body = [n for n in tree.body if isinstance(n, (ast.Import, ast.ImportFrom, ast.Assign, ast.FunctionDef))]
ns = {}
exec(compile(ast.Module(body=mod_body, type_ignores=[]), "power/compile.py", "exec"), ns)
ns["write_board_header"](Path("boards/elden/board.toml"), Path(sys.argv[1]))
ns["write_board_header"](Path("boards/erhai/board.toml"), Path(sys.argv[2]))
# Generate TouchFirmware.h from boards/elden/pins/vendor-firmware.lock.toml
pins = tomllib.loads(Path("boards/elden/pins/vendor-firmware.lock.toml").read_text())["file"]
touch_img = next(f for f in pins if "novatek" in f["path"])
alt_hashes = [h for h in touch_img.get("alt_sha256", ()) if h and h != touch_img["sha256"]]
alt_rows = ",\n".join("    {" + ", ".join(f"{v:#04x}" for v in bytes.fromhex(h)) + "}" for h in alt_hashes) or "    {0}"
oplus_touch_xor = ", ".join(
    f"{(v ^ 0x5A):#04x}" for v in bytes.fromhex("3e3596895975b28459b1937ea35c819b96386b82cbdcc9c61592af8488db702b")
)
Path(sys.argv[3]).write_text(
    "// SPDX-License-Identifier: BSD-2-Clause-Patent\n#pragma once\n#include <stdint.h>\n"
    f'namespace erhai {{\nconstexpr char firmwarePath[] = "/Library/Firmware/{touch_img["path"]}";\n'
    f'constexpr unsigned imageSize = {touch_img["size"]};\n'
    f'constexpr uint8_t digest[32] = {{{", ".join(f"{v:#04x}" for v in bytes.fromhex(touch_img["sha256"]))}}};\n'
    f'constexpr unsigned altDigestCount = {len(alt_hashes)}u;\n'
    f'constexpr uint8_t altDigests[{max(1, len(alt_hashes))}][32] = {{\n{alt_rows}\n}};\n'
    f'constexpr uint8_t kBannedOplusTouchXorMask = 0x5au;\n'
    f'constexpr uint8_t kBannedOplusTouchSha256Xor5A[32] = {{{oplus_touch_xor}}};\n}}\n'
)
PY

# Board headers generated from patched boards/erhai/board.toml (for subsystems whose schema lives there)
python3 drivers/common/touch/board-header.py boards/erhai/board.toml "$OUT/gen-erhai/TouchBoard.h"
python3 drivers/soc/audio/board-header.py boards/erhai/board.toml "$OUT/gen-erhai/ErhaiAudioBoard.h"
python3 drivers/soc/display/dpu/board-header.py boards/erhai/board.toml "$OUT/gen-erhai/ErhaiDpuBoard.h"
python3 drivers/soc/thermal/board-header.py boards/erhai/board.toml "$OUT/gen-erhai/ErhaiThermalConnectors.h"
python3 drivers/soc/usb/host/board-header.py boards/erhai/board.toml "$OUT/gen-erhai/ErhaiUsbHostBoard.h"
python3 drivers/soc/wifi/board-header.py boards/erhai/board.toml "$OUT/gen-erhai/ErhaiWifiBoard.h"
python3 drivers/soc/sensors/board-header.py boards/erhai/board.toml "$OUT/gen-erhai/ErhaiSensorsBoard.h"
python3 drivers/soc/camera/board-header.py boards/erhai/board.toml "$OUT/gen-erhai/ErhaiCameraBoard.h"
python3 drivers/soc/dp/dp-phy-tables.py header drivers/soc/dp "$OUT/gen-erhai/DpQmpTables.h"
python3 drivers/soc/video/video-pin.py boards/erhai/board.toml pins/vendor-firmware.lock.toml "$OUT/gen-erhai/ErhaiVideoBoard.h"
python3 -c 'import tomllib; t=tomllib.load(open("boards/erhai/board.toml","rb")); print(*(f"{{{reg:#x},{val:#x}}}," for reg,val in t["usb"]["repeater"]["tuning"]), sep="\n")' > "$OUT/gen-erhai/ErhaiUsbRepeater.inc"

# Verify DPU board header limits script (from upstream display/tests/run-host.sh)
if [ -f "drivers/soc/display/tests/board-limits.py" ]; then
  python3 drivers/soc/display/tests/board-limits.py "$OUT/gen-erhai/ErhaiDpuBoard.h"
fi

# Host header shims for touch/display-sync & display/display-scanout
mkdir -p "$OUT/shim-follow/IOKit" "$OUT/shim-follow/libkern/c++"
for h in IOKit/IOLib.h IOKit/IOLocks.h IOKit/IOMessage.h IOKit/IONotifier.h IOKit/IOService.h libkern/c++/OSBoolean.h libkern/c++/OSNumber.h libkern/c++/OSString.h; do
  echo '#include "display_follow_fixture.h"' > "$OUT/shim-follow/$h"
done

mkdir -p "$OUT/shim-display/IOKit/pwr_mgt" "$OUT/shim-display/libkern/c++" "$OUT/shim-display/pexpert"
cat > "$OUT/shim-display/Sm8750HostFixture.h" << 'EOF'
#pragma once
#include <cstdint>
#include <cstring>
#include <map>
#include <string>

using IOReturn = int;
using kern_return_t = int;
using UInt32 = uint32_t;
constexpr IOReturn kIOReturnSuccess = 0, kIOReturnNotReady = -1, kIOPMAckImplied = 0;
constexpr unsigned kIOPMPowerStateVersion1 = 1, kIOPMPowerOn = 2, kIOPMDeviceUsable = 0x8000;
struct IOPMPowerState { unsigned long version, capabilityFlags, outputPowerCharacter, inputPowerRequirement, staticPower, unbudgetedPower, powerToAttain, timeToAttain, settleUpTime, timeToLower, settleDownTime, powerDomainBudget; };
struct OSObject {
  virtual ~OSObject() = default;
  virtual void retain() { ++refs; }
  virtual void release() { if (--refs == 0) delete this; }
  int refs = 1;
};
struct OSBoolean final : OSObject {
  bool v;
  explicit OSBoolean(bool val) : v(val) {}
  bool isTrue() const { return v; }
  void release() override {}
};
inline OSBoolean gTrueBool{true}, gFalseBool{false};
#define kOSBooleanTrue (&gTrueBool)
#define kOSBooleanFalse (&gFalseBool)
struct OSString final : OSObject {
  std::string s;
  explicit OSString(const char *c) : s(c ? c : "") {}
  static OSString *withCString(const char *c) { return new OSString(c); }
  bool isEqualTo(const char *c) const { return c && s == c; }
};
struct OSDictionary final : OSObject {};
#define OSSafeReleaseNULL(obj) do { if (obj) { (obj)->release(); (obj) = nullptr; } } while (0)
template <class T> T *OSDynamicCast(const OSObject *) { return nullptr; }
template <> inline OSBoolean *OSDynamicCast<OSBoolean>(const OSObject *o) {
  return (o == kOSBooleanTrue || o == kOSBooleanFalse) ? const_cast<OSBoolean *>(static_cast<const OSBoolean *>(o)) : nullptr;
}
template <> inline OSString *OSDynamicCast<OSString>(const OSObject *o) {
  return (o && o != kOSBooleanTrue && o != kOSBooleanFalse) ? const_cast<OSString *>(static_cast<const OSString *>(o)) : nullptr;
}
struct IOService : OSObject {
  std::map<std::string, OSObject *> props;
  ~IOService() override { for (auto &kv : props) kv.second->release(); }
  void setProperty(const char *k, OSObject *v) {
    auto it = props.find(k);
    if (it != props.end()) it->second->release();
    if (v) { v->retain(); props[k] = v; } else props.erase(k);
  }
  OSObject *getProperty(const char *k) const { auto it = props.find(k); return it == props.end() ? nullptr : it->second; }
  void PMinit() {}
  IOService *getProvider() { return nullptr; }
  void PMRegisterDevice(IOService *, IOService *) {}
  IOReturn registerPowerDriver(IOService *, IOPMPowerState *, unsigned long) { return 0; }
  void changePowerStateTo(unsigned long) {}
  IOReturn callPlatformFunction(const char *, bool, void *, void *, void *, void *) { return 0; }
  static IOService *getPlatform() { static IOService p; return &p; }
  static IOService *getPMRootDomain() { return nullptr; }
  static OSDictionary *serviceMatching(const char *) { return nullptr; }
  static IOService *copyMatchingService(OSDictionary *) { return nullptr; }
};
#define OSDynamicCast(cls, obj) OSDynamicCast<cls>(static_cast<const OSObject *>(obj))
inline bool PE_parse_boot_argn(const char *, void *, int) { return false; }
EOF
for h in IOKit/IOService.h IOKit/IOPlatformExpert.h IOKit/pwr_mgt/RootDomain.h libkern/c++/OSString.h libkern/c++/OSBoolean.h pexpert/pexpert.h; do
  echo '#include "Sm8750HostFixture.h"' > "$OUT/shim-display/$h"
done

# Empty kernel-header shims for KeyStoreStandIn.cpp host suite (KeyStoreHostFixture.h supplies mocks)
for h in IOKit/IODeviceTreeSupport.h IOKit/IOLib.h IOKit/IOLocks.h IOKit/IOMemoryDescriptor.h \
         IOKit/IOService.h IOKit/IOUserClient.h kern/clock.h kern/thread_call.h \
         libkern/c++/OSBoolean.h libkern/c++/OSData.h libkern/copyio.h libkern/crypto/sha2.h \
         mach/mach_time.h sys/codesign.h sys/dirent.h sys/fcntl.h sys/kauth.h \
         sys/mount.h sys/random.h sys/uio.h sys/vnode.h; do
  mkdir -p "$OUT/shim-keystore/$(dirname "$h")"
  : > "$OUT/shim-keystore/$h"
done
KEYSTORE_CRYPTO_CFLAGS=""
KEYSTORE_CRYPTO_LIBS=""
if command -v pkg-config >/dev/null 2>&1 && pkg-config --exists libcrypto 2>/dev/null; then
  KEYSTORE_CRYPTO_CFLAGS="$(pkg-config --cflags libcrypto)"
  KEYSTORE_CRYPTO_LIBS="$(pkg-config --libs libcrypto)"
elif printf '#include <openssl/evp.h>\nint main(){return EVP_sha256()==0;}\n' | "$CC" -x c - -lcrypto -o "$OUT/obj/probe_crypto" >/dev/null 2>&1; then
  KEYSTORE_CRYPTO_LIBS="-lcrypto"
  rm -f "$OUT/obj/probe_crypto"
fi

# Stub for RootCommands.h OTA lease hook (compiled into NativeUfs.cpp in kernel builds)
printf '#include <stdbool.h>\nbool native_ufs_esp_rw_active(void) { return false; }\n' > "$OUT/obj/ufs_esp_stub.c"
# shellcheck disable=SC2086
"$CC" $CFLAGS_BASE -c "$OUT/obj/ufs_esp_stub.c" -o "$OUT/obj/ufs_esp_stub.o"

# Precompile shared C objects once
# shellcheck disable=SC2086
"$CC" $CFLAGS_BASE -I"$OUT/gen-elden" -Idrivers/soc/audio -Idrivers/soc/audio/Sm8750Audio -c drivers/soc/audio/Sm8750Audio/AudioSequence.c -o "$OUT/obj/AudioSequence_elden.o"
# shellcheck disable=SC2086
"$CC" $CFLAGS_BASE -I"$OUT/gen-elden" -Idrivers/soc/audio -Idrivers/soc/audio/Sm8750Audio -c drivers/soc/audio/Sm8750Audio/Sm8750AudioReach.c -o "$OUT/obj/Sm8750AudioReach_elden.o"
# shellcheck disable=SC2086
"$CC" $CFLAGS_BASE -I"$OUT/gen-elden" -Idrivers/soc/audio -Idrivers/soc/audio/Sm8750Audio -c drivers/soc/audio/Sm8750Audio/Sm8750Gpr.c -o "$OUT/obj/Sm8750Gpr_elden.o"
# shellcheck disable=SC2086
"$CC" $CFLAGS_BASE -Idrivers/soc/wifi/Sm8750Wifi -c drivers/soc/wifi/Sm8750Wifi/WifiQrtr.c -o "$OUT/obj/WifiQrtr.o"
for f in QcomGlink QcomQrtr QrtrPorts; do
  # shellcheck disable=SC2086
  "$CC" $CFLAGS_BASE -Idrivers/soc/power/Sm8750Power -Idrivers/common/include -c "drivers/soc/power/Sm8750Power/$f.c" -o "$OUT/obj/$f.o"
done

echo "[4/4] Compiling & executing host test suites (parallel jobs=$JOBS)..."

SUITE_COUNT=0
SUITE_NAMES=()
PIDS=()

wait_slot() {
  while [ "${#PIDS[@]}" -ge "$JOBS" ]; do
    local next=()
    local p
    for p in "${PIDS[@]}"; do
      if kill -0 "$p" 2>/dev/null; then
        next+=("$p")
      else
        wait "$p" || true
      fi
    done
    if [ "${#next[@]}" -eq 0 ]; then
      PIDS=()
    else
      PIDS=("${next[@]}")
    fi
    if [ "${#PIDS[@]}" -ge "$JOBS" ]; then
      sleep 0.05
    fi
  done
}

enqueue_suite() {
  local mode="$1"
  local name="$2"
  local extra_env="$3"
  shift 3
  SUITE_COUNT=$((SUITE_COUNT + 1))
  local idx="$SUITE_COUNT"
  SUITE_NAMES+=("$name")
  wait_slot
  (
    local bin="$OUT/bin/$(printf '%03d_%s' "$idx" "$name")"
    local log="$OUT/results/$(printf '%03d_%s.log' "$idx" "$name")"
    local st="$OUT/results/$(printf '%03d_%s.status' "$idx" "$name")"
    local build_ok=0
    if [ "$mode" = "cxx" ]; then
      # shellcheck disable=SC2086
      if "$CXX" $CXXFLAGS_BASE "$@" -o "$bin" >"$log" 2>&1; then
        build_ok=1
      fi
    else
      # shellcheck disable=SC2086
      if "$CC" $CFLAGS_BASE "$@" -o "$bin" >"$log" 2>&1; then
        build_ok=1
      fi
    fi
    if [ "$build_ok" -ne 1 ]; then
      echo "FAIL_BUILD" > "$st"
      exit 0
    fi
    if [ -n "$extra_env" ]; then
      # shellcheck disable=SC2086
      if env $extra_env "$bin" >>"$log" 2>&1; then
        echo "PASS" > "$st"
      else
        echo "FAIL_RUN" > "$st"
      fi
    else
      if "$bin" >>"$log" 2>&1; then
        echo "PASS" > "$st"
      else
        echo "FAIL_RUN" > "$st"
      fi
    fi
  ) &
  PIDS+=("$!")
}

run_cxx() {
  local name="$1"; shift
  enqueue_suite cxx "$name" "" "$@"
}

run_cxx_noleak() {
  local name="$1"; shift
  enqueue_suite cxx "$name" "ASAN_OPTIONS=detect_leaks=0" "$@"
}

run_c() {
  local name="$1"; shift
  enqueue_suite c "$name" "" "$@"
}

# --- Section A: Elden-added host regression suites ---
run_cxx elden_haptics_host -Idrivers/soc/input/ErhaiButtons drivers/soc/input/ErhaiButtons/tests/elden_haptics_host.cpp
run_cxx elden_pen_host -Idrivers/board/erhai/touch -Idrivers/common/touch -Idrivers/common/include drivers/board/erhai/touch/tests/elden_pen_host.cpp
run_cxx touch_fw_header_host -Idrivers/board/erhai/touch drivers/board/erhai/touch/tests/fw_header_host.cpp
run_cxx geni_spi_host -Idrivers/board/erhai/touch -Idrivers/common/touch drivers/board/erhai/touch/tests/geni_spi_host.cpp
run_cxx touch_dma_host -Idrivers/board/erhai/touch -Idrivers/common/touch drivers/board/erhai/touch/tests/touch_dma_host.cpp
run_cxx virtual_kbd_host -Idrivers/board/erhai/touch -Idrivers/common/touch drivers/board/erhai/touch/tests/virtual_kbd_host.cpp
run_cxx elden_sdhc_host -Idrivers/common/ramblock drivers/common/ramblock/tests/elden_sdhc_host.cpp
run_c   mi2s_sd1_host -I"$OUT/gen-elden" -Idrivers/soc/audio/Sm8750Audio drivers/soc/audio/Sm8750Audio/tests/mi2s_sd1_host.c "$OUT/obj/AudioSequence_elden.o" "$OUT/obj/Sm8750AudioReach_elden.o" "$OUT/obj/Sm8750Gpr_elden.o"
run_cxx aw88461_host -Idrivers/soc/audio drivers/soc/audio/tests/aw88461_host.cpp
run_cxx audio_playback -I"$OUT/gen-elden" -Idrivers/soc/audio -Idrivers/soc/audio/Sm8750Audio drivers/soc/audio/tests/playback.cpp "$OUT/obj/AudioSequence_elden.o" "$OUT/obj/Sm8750AudioReach_elden.o" "$OUT/obj/Sm8750Gpr_elden.o"
run_cxx elden_camera_af_host -Idrivers/soc/camera drivers/soc/camera/tests/elden_camera_af_host.cpp -lm
run_cxx elden_camera_c1_host -Idrivers/soc/camera drivers/soc/camera/tests/elden_camera_c1_host.cpp
run_cxx_noleak elden_camera_c2_host -Idrivers/soc/camera drivers/soc/camera/tests/elden_camera_c2_host.cpp
run_cxx elden_camera_chromatix_host -Idrivers/soc/camera -Iuserland/camera drivers/soc/camera/tests/elden_camera_chromatix_host.cpp -lm
run_cxx elden_camera_eeprom_cal_host -Idrivers/soc/camera -Iuserland/camera drivers/soc/camera/tests/elden_camera_eeprom_cal_host.cpp -lm
run_cxx rotate_tile -Idrivers/soc/display/NativeGopDisplay drivers/soc/display/tests/rotate-tile.cpp
run_cxx elden_fsa4480_host -Idrivers/soc/dp -Idrivers/common/include drivers/soc/dp/tests/elden_fsa4480_host.cpp
run_cxx elden_charge_limit -I"$OUT/gen-elden" -Idrivers/soc/power -Idrivers/soc/power/wired -Idrivers/soc/power/protocol drivers/soc/power/tests/elden_charge_limit.cpp
run_cxx thermal_pressure_filter -Idrivers/soc/thermal -Idrivers/common/include drivers/soc/thermal/tests/pressure_filter.cpp
run_cxx thermal_tuning -Idrivers/soc/thermal -Idrivers/common/include drivers/soc/thermal/tests/thermal_tuning.cpp -lm
run_cxx ufs_deliver_pool -pthread -Idrivers/soc/ufs drivers/soc/ufs/tests/deliver_pool.cpp
run_cxx ufs_write_booster -Idrivers/soc/ufs drivers/soc/ufs/tests/write_booster.cpp "$OUT/obj/ufs_esp_stub.o"
run_cxx wifi_poll_adapt_host -Idrivers/soc/wifi/Sm8750Wifi drivers/soc/wifi/Sm8750Wifi/tests/poll_adapt_host.cpp
run_cxx wifi_tx_recovery_host -I"$OUT/gen-elden" -Idrivers/soc/wifi/Sm8750Wifi -Idrivers/soc/wifi/include drivers/soc/wifi/Sm8750Wifi/tests/tx_recovery_host.cpp
run_cxx wifi_he_assoc -I"$OUT/gen-elden" -Idrivers/soc/wifi/Sm8750Wifi -Idrivers/soc/wifi/include drivers/soc/wifi/tests/he_assoc.cpp
run_cxx wifi_assoc_host -I"$OUT/gen-elden" -Idrivers/soc/wifi/Sm8750Wifi -Idrivers/soc/wifi/include drivers/soc/wifi/Sm8750Wifi/tests/assoc_host.cpp
run_cxx wifi_sta_host -I"$OUT/gen-elden" -Idrivers/soc/wifi/Sm8750Wifi -Idrivers/soc/wifi/include drivers/soc/wifi/Sm8750Wifi/tests/sta_host.cpp
run_cxx wifi_ps_dtim_host -I"$OUT/gen-erhai" -Idrivers/soc/wifi/Sm8750Wifi -Idrivers/soc/wifi/include drivers/soc/wifi/Sm8750Wifi/tests/ps_dtim_host.cpp
run_cxx wifi_perf_host -I"$OUT/gen-erhai" -Idrivers/soc/wifi/Sm8750Wifi -Idrivers/soc/wifi/include drivers/soc/wifi/Sm8750Wifi/tests/wifi_perf_host.cpp

# --- Section B: Display / DPU / NativeGopDisplay suites (all 17 run-host.sh binaries) ---
run_cxx display_density -Idrivers/soc/gpu -Idrivers/soc/display/NativeGopDisplay drivers/soc/display/tests/density.cpp
run_cxx display_scaling -Idrivers/soc/gpu -I"$OUT/gen-erhai" -Idrivers/soc/display/Sm8750Dpu drivers/soc/display/tests/scaling.cpp
run_cxx display_scanout_state -Idrivers/soc/gpu -I"$OUT/gen-erhai" -Idrivers/common/include -Idrivers/soc/display/Sm8750Dpu drivers/soc/display/tests/scanout-state.cpp
run_cxx display_scanout -Idrivers/soc/gpu -I"$OUT/shim-display" -I"$OUT/gen-erhai" -Idrivers/common/include -Idrivers/soc/display/Sm8750Dpu drivers/soc/display/tests/display-scanout.cpp
run_cxx display_sleep_scanout -Idrivers/soc/gpu -Idrivers/soc/display/dpu drivers/soc/display/tests/sleep-scanout.cpp
run_cxx display_cold_link -Idrivers/soc/gpu -I"$OUT/gen-erhai" -Idrivers/soc/display/Sm8750Dpu drivers/soc/display/tests/cold-link.cpp
run_cxx display_cold_path -Idrivers/soc/gpu -I"$OUT/gen-erhai" -Idrivers/soc/display/Sm8750Dpu drivers/soc/display/tests/cold-path.cpp
run_cxx display_scale_policy -Idrivers/soc/gpu -Idrivers/soc/display/NativeGopDisplay drivers/soc/display/tests/scale-policy.cpp
run_cxx display_flip_boot_back -Idrivers/soc/gpu -Idrivers/soc/display/NativeGopDisplay drivers/soc/display/tests/flip-boot-back.cpp
run_cxx display_swap_timeline -pthread -Idrivers/soc/gpu -Idrivers/soc/display drivers/soc/display/tests/swap-timeline.cpp
run_cxx dpu_clean_host -Idrivers/soc/gpu -Idrivers/soc/display/Sm8750Dpu drivers/soc/display/Sm8750Dpu/tests/dpu_clean_host.cpp
run_cxx_noleak dpu_flip_host -O2 -I"$OUT/turnipmetal-hdr" -Idrivers/soc/gpu -I"$OUT/gen-erhai" -Idrivers/common/include -Idrivers/soc/display/Sm8750Dpu drivers/soc/display/Sm8750Dpu/tests/dpu_flip_host.cpp
run_cxx dpu_refresh_host -Idrivers/soc/gpu -I"$OUT/gen-erhai" -Idrivers/soc/display/Sm8750Dpu drivers/soc/display/Sm8750Dpu/tests/dpu_refresh_host.cpp
run_cxx dpu_host -Idrivers/soc/gpu -I"$OUT/gen-erhai" -Idrivers/soc/display/Sm8750Dpu drivers/soc/display/Sm8750Dpu/tests/dpu_host.cpp
run_cxx dpu_panel_host -Idrivers/soc/gpu -I"$OUT/gen-erhai" -Idrivers/soc/display/Sm8750Dpu drivers/soc/display/Sm8750Dpu/tests/dpu_panel_host.cpp
run_cxx dpu_pcc_host -Idrivers/soc/gpu -I"$OUT/gen-erhai" -Idrivers/soc/display/Sm8750Dpu drivers/soc/display/Sm8750Dpu/tests/dpu_pcc_host.cpp
run_cxx_noleak dpu_external_host -Idrivers/soc/gpu -I"$OUT/gen-erhai" -Idrivers/common/include -Idrivers/soc/display/Sm8750Dpu drivers/soc/display/Sm8750Dpu/tests/external_host.cpp
run_cxx_noleak dpu_yuv_host -Idrivers/soc/gpu -I"$OUT/gen-erhai" -Idrivers/common/include -Idrivers/soc/display/Sm8750Dpu drivers/soc/display/Sm8750Dpu/tests/dpu_yuv_host.cpp
run_cxx gop_host -O2 -I"$OUT/turnipmetal-hdr" -Idrivers/common/include -Idrivers/soc/display/NativeGopDisplay drivers/soc/display/NativeGopDisplay/tests/gop_host.cpp

# --- Section C: Board / Touch / Backlight / Policy / Camera / Video ---
run_cxx backlight -Idrivers/board/erhai/backlight drivers/board/erhai/backlight/tests/backlight.cpp
run_cxx policy_host -Idrivers/common/policy/Sm8750Policy drivers/common/policy/Sm8750Policy/tests/policy_host.cpp
sensors=drivers/soc/sensors/Sm8750Sensors
run_c sensor_discovery -DELDEN_SENSOR_DISCOVERY_TEST -I"$OUT/gen-elden" -Idrivers/common/include -Idrivers/soc/power/Sm8750Power \
  "$sensors/tests/erhai_board.c" "$sensors"/Sensors{Guard,Policy,Fixed,Orient,Ssc,Pb,Rpc,Arena,Pack,Client}.c \
  drivers/soc/power/Sm8750Power/QcomQrtr.c -lm
run_cxx touch_display_sync -I"$OUT/shim-follow" -I"$OUT/gen-elden" -Idrivers/common/include/tests -Idrivers/common/include -Idrivers/common/touch -Idrivers/board/erhai/touch drivers/common/touch/tests/display-sync.cpp
run_cxx touch_irq -I"$OUT/gen-elden" -Idrivers/common/touch -Idrivers/board/erhai/touch -Idrivers/common/tlmm -Idrivers/common/irq drivers/board/erhai/touch/tests/irq.cpp
printf '#include "EldenSpiTiming.h"\nusing erhaitouch::pollTrimReady;\nusing erhaitouch::spiFastTxHalfCycleTicks;\n' > "$OUT/gen-elden/EldenSpiTimingShim.h"
run_cxx touch_spi_timing -Idrivers/common/touch -Idrivers/board/erhai/touch -include "$OUT/gen-elden/EldenSpiTimingShim.h" drivers/common/touch/tests/spi-timing.cpp
run_cxx touch_stylus -Idrivers/common/include -Idrivers/common/touch drivers/board/erhai/touch/tests/stylus.cpp
run_cxx touch_wake -Idrivers/common/touch -Idrivers/board/erhai/touch drivers/board/erhai/touch/tests/wake.cpp
run_c   touch_protocol -Idrivers/common/touch -Idrivers/board/erhai/touch -Idrivers/board/erhai/touch/tests drivers/board/erhai/touch/tests/protocol.c
# Note: camera_host.cpp & camera_sensor_host.cpp target OnePlus erhai SC820CS/CN3927 ABI;
# elden GC08A8/S5KJNS/GT9764 cameras & ISP are covered by the 5 elden_camera_*_host suites + camera_extension_isp.
run_c   camera_extension_isp -pthread -Idrivers/soc/camera -Iuserland/camera -Iuserland/camera-extension userland/camera-extension/tests/isp_host.c -lm
run_c   gop_shot_host -Iuserland/gop-shot userland/gop-shot/tests/gop_shot_host.c
run_cxx video_irq -pthread drivers/soc/video/tests/irq_host.cpp
for vt in direct_host vt_contract_host vt_sync_host geometry_host hevc_host video_host vt_host load_host; do
  run_cxx "video_$vt" -I"$OUT/gen-erhai" -Idrivers/soc/video -Idrivers/soc/video/vt -Idrivers/common/mdt -Idrivers/common/scm -Idrivers/common/rpmh -Idrivers/common/include "drivers/soc/video/tests/$vt.cpp"
done

# --- Section D: Audio / Bluetooth / DP ---
run_c   audio_gpr drivers/soc/audio/Sm8750Audio/tests/gpr_host.c drivers/soc/audio/Sm8750Audio/Sm8750Gpr.c
run_c   audio_control_wire -Idrivers/soc/audio/tests/host drivers/soc/audio/Sm8750Audio/tests/control_host.c -lm
run_c   audio_timing drivers/soc/audio/Sm8750Audio/tests/timing_host.c
run_cxx audio_recovery -I"$OUT/gen-elden" -Idrivers/soc/audio -Idrivers/soc/audio/Sm8750Audio drivers/soc/audio/tests/recovery.cpp "$OUT/obj/AudioSequence_elden.o" "$OUT/obj/Sm8750AudioReach_elden.o" "$OUT/obj/Sm8750Gpr_elden.o"
run_cxx audio_data_source -Idrivers/soc/audio drivers/soc/audio/tests/data_source.cpp
run_cxx audio_output_volume -Idrivers/soc/audio drivers/soc/audio/tests/output_volume.cpp -lm
run_cxx audio_speaker_route -I"$OUT/gen-elden" -Idrivers/soc/audio -Idrivers/common/include drivers/soc/audio/tests/speaker_route.cpp
run_cxx audio_driver_host -Idrivers/soc/audio -Idrivers/soc/audio/tests/host drivers/soc/audio/tests/driver_host.cpp
run_cxx audio_device_controls -Idrivers/soc/audio -Idrivers/common/privilege/tests/host drivers/soc/audio/tests/device_controls.cpp

# Host substitutes for the allocation and logging macros used by BtFirmware.c.
mkdir -p "$OUT/shim-bt/IOKit" "$OUT/shim-bt/sys"
printf '#include <string.h>\n#include <errno.h>\n' > "$OUT/shim-bt/sys/systm.h"
cat > "$OUT/shim-bt/IOKit/IOLib.h" <<'EOF'
#include <stddef.h>
extern void *bt_fw_alloc(size_t);
extern void bt_fw_free(void *);
#define IOMallocType(t) ((t *)bt_fw_alloc(sizeof(t)))
#define IOFreeType(p,t) bt_fw_free(p)
#define IOLog(...) ((void)0)
EOF
run_c bt_firmware -I"$OUT/shim-bt" -Idrivers/soc/bluetooth -Idrivers/common/fat \
  drivers/soc/bluetooth/tests/firmware_host.c drivers/soc/bluetooth/BtFirmware.c drivers/common/fat/FatVolume.c
run_cxx bt_hci_shim -Idrivers/soc/bluetooth drivers/soc/bluetooth/tests/hci_shim.cpp
run_cxx bt_h4_att_mtu -Idrivers/soc/bluetooth drivers/soc/bluetooth/tests/h4_att_mtu_replay.cpp
run_cxx bt_h4_decoder -Idrivers/soc/bluetooth drivers/soc/bluetooth/tests/h4_decoder_replay.cpp
run_cxx bt_uart_irq -Idrivers/soc/bluetooth drivers/soc/bluetooth/tests/uart_irq.cpp
run_cxx bt_nvm -Idrivers/soc/bluetooth drivers/soc/bluetooth/tests/nvm.cpp
run_cxx bt_host -I"$OUT/gen-erhai" -Idrivers/soc/bluetooth -Idrivers/soc/bluetooth/tests drivers/soc/bluetooth/tests/bt_host.cpp
run_cxx bt_sleep_resume -I"$OUT/gen-erhai" -Idrivers/soc/bluetooth -Idrivers/soc/bluetooth/tests drivers/soc/bluetooth/tests/sleep_resume_host.cpp
run_cxx bt_bringup -I"$OUT/gen-erhai" -Idrivers/soc/bluetooth -Idrivers/soc/bluetooth/tests -Idrivers/common/rpmh -Idrivers/common/include drivers/soc/bluetooth/tests/bt_bringup_host.cpp

run_cxx dp_d0_host -I"$OUT/gen-erhai" -Idrivers/common/include -Idrivers/soc/dp drivers/soc/dp/tests/dp_d0_host.cpp
run_cxx dp_d6_handoff -I"$OUT/gen-erhai" -Idrivers/common/include -Idrivers/soc/usb/Sm8750Dwc3 -Idrivers/soc/usb/host/Sm8750UsbHost -Idrivers/soc/dp drivers/soc/dp/tests/dp_d6_handoff_host.cpp
run_cxx dp_edid_aux_stress -I"$OUT/gen-erhai" -Idrivers/common/include -Idrivers/soc/usb/Sm8750Dwc3 -Idrivers/soc/usb/host/Sm8750UsbHost -Idrivers/soc/dp drivers/soc/dp/tests/dp_edid_aux_stress_host.cpp

# --- Section E: Power / ADSP / UFS / Storage / Common / GPU Board / Torch ---
run_c   elden_soc_serial -Idrivers/soc/gpu/Sm8750Gpu/adreno830/platform/sm8750 "$REPO_ROOT/tests/elden_soc_serial.c" drivers/soc/gpu/Sm8750Gpu/adreno830/platform/sm8750/Sm8750SocInfo.c
run_cxx elden_device_digest -Idrivers/soc/gpu/Sm8750Gpu/board -Idrivers/soc/gpu/Sm8750Gpu/adreno830 "$REPO_ROOT/tests/elden_device_digest.cpp" drivers/soc/gpu/Sm8750Gpu/adreno830/NativeAdrenoSha256.cpp
run_c   power_battmgr drivers/soc/power/protocol/Test/battmgr.c drivers/soc/power/protocol/BatteryBattmgr.c
run_c   power_wire_elden -DELDEN_POWER_READONLY -Idrivers/soc/power -Idrivers/soc/power/protocol drivers/soc/power/tests/wire.c drivers/soc/power/protocol/BatteryBattmgr.c
run_cxx power_controls -I"$OUT/gen-erhai" -Idrivers/board/erhai/charge -Idrivers/soc/power -Idrivers/soc/power/protocol -Idrivers/common/privilege/tests/host drivers/soc/power/tests/controls.cpp
run_cxx power_smc -I"$OUT/gen-erhai" -Idrivers/board/erhai/charge -Idrivers/soc/power drivers/soc/power/tests/smc.cpp
run_cxx power_reserve -Idrivers/soc/power drivers/soc/power/tests/reserve.cpp
run_cxx power_telemetry -I"$OUT/gen-erhai" -Idrivers/soc/power -Idrivers/soc/power/protocol -Idrivers/soc/power/Sm8750Power drivers/soc/power/tests/telemetry.cpp
run_cxx power_source -I"$OUT/gen-erhai" -Idrivers/soc/power/tests/power-source -Idrivers/soc/power -Idrivers/soc/power/protocol -Idrivers/soc/power/Sm8750Power drivers/soc/power/tests/power-source/power_source.cpp
run_cxx power_seam -I"$OUT/gen-erhai" -Idrivers/board/erhai/charge -Idrivers/soc/power -Idrivers/board/erhai/pump -Idrivers/soc/power/protocol drivers/soc/power/tests/seam.cpp
run_cxx power_ucsi_contract -Idrivers/soc/power/Sm8750Power -Idrivers/common/include drivers/soc/power/Sm8750Power/tests/contract_host.cpp
run_cxx power_ucsi_init -Idrivers/soc/power/Sm8750Power -Idrivers/common/include drivers/soc/power/Sm8750Power/tests/contract_init_host.cpp
run_cxx adsp_trace -Idrivers/soc/power/Sm8750Power drivers/soc/power/Sm8750Power/tests/trace_host.cpp
run_cxx adsp_observe -Idrivers/soc/power/Sm8750Power -Idrivers/common/include drivers/soc/power/Sm8750Power/tests/observe_host.cpp
run_c   adsp_glink_return -Idrivers/soc/power/Sm8750Power drivers/soc/power/Sm8750Power/tests/glink_return_host.c drivers/soc/power/Sm8750Power/QcomGlink.c
run_cxx adsp_ports -Idrivers/soc/power/Sm8750Power -Idrivers/common/include drivers/soc/power/Sm8750Power/tests/ports_host.cpp "$OUT/obj/QcomGlink.o" "$OUT/obj/QcomQrtr.o" "$OUT/obj/QrtrPorts.o"

run_cxx ufs_async_queue -pthread -Idrivers/soc/ufs drivers/soc/ufs/tests/async_queue.cpp
run_cxx ufs_reset -Idrivers/soc/ufs drivers/soc/ufs/tests/reset.cpp
run_cxx ufs_auto_hibern8 -Idrivers/soc/ufs drivers/soc/ufs/tests/auto_hibern8.cpp
run_cxx ufs_coherent_dma -Idrivers/soc/ufs -Idrivers/common/smmu drivers/soc/ufs/tests/coherent_dma.cpp "$OUT/obj/ufs_esp_stub.o"
run_cxx block_barrier -pthread -Idrivers/common/block-io drivers/common/block-io/tests/block_barrier.cpp
run_cxx ramblock_data_unmap drivers/common/ramblock/tests/data-unmap.cpp
run_cxx ramblock_persist_writeback -pthread -Idrivers/common/ramblock drivers/common/ramblock/tests/persist_writeback.cpp
run_cxx smmu_dram_stage1 -Idrivers/common/smmu drivers/common/smmu/tests/dram_stage1.cpp
run_cxx pmic_irq -Idrivers/common/irq drivers/common/irq/tests/pmic_irq.cpp
run_cxx tlmm_timed_i2c -Idrivers/common/tlmm drivers/common/tlmm/tests/timed-i2c.cpp
run_cxx common_log_line -Idrivers/common/log drivers/common/log/tests/log_line.cpp
run_cxx boot_mailbox_inventory drivers/common/boot-mailbox/tests/inventory.cpp
run_c   stage0_host tests/boot/test_stage0.c
run_c   boot_manager_host -Ifirmware/boot-manager -Ifirmware/boot-manager/generated firmware/boot-manager/tests/test_boot_manager.c
run_cxx caller_privilege -Idrivers/common/privilege/tests/host drivers/common/privilege/tests/caller.cpp
if [ -n "$KEYSTORE_CRYPTO_LIBS" ]; then
  # shellcheck disable=SC2086
  run_cxx platform_keystore -O2 -pthread -I"$OUT/shim-keystore" -Idrivers/common/platform/tests \
    -include drivers/common/platform/tests/KeyStoreHostFixture.h $KEYSTORE_CRYPTO_CFLAGS \
    drivers/common/platform/tests/keystore.cpp $KEYSTORE_CRYPTO_LIBS
fi
run_cxx platform_physical_memory -Idrivers/common/platform drivers/common/platform/tests/physical_memory_host.cpp
run_cxx gpu_idle -Idrivers/soc/gpu/Sm8750Gpu/board drivers/soc/gpu/Sm8750Gpu/board/tests/test_gpu_idle.cpp
run_cxx gpu_ceiling -Idrivers/soc/gpu/Sm8750Gpu/board drivers/soc/gpu/Sm8750Gpu/board/tests/test_gpu_ceiling.cpp
run_cxx vendor_firmware_host -I"$OUT/gen-elden" -Idrivers/board/erhai/gpu -Idrivers/soc/gpu -Idrivers/soc/video -Idrivers/common/mdt -Idrivers/common/scm -Idrivers/common/include drivers/soc/gpu/tests/vendor_firmware_host.cpp
run_cxx torch_core -Idrivers/soc/torch -Idrivers/common/include drivers/soc/torch/tests/torch_host.cpp

# --- Section F: USB / USB Host / Wi-Fi ---
run_cxx usb_ncm -Idrivers/soc/usb/Sm8750Dwc3 drivers/soc/usb/Sm8750Dwc3/tests/ncm_host.cpp
run_cxx usb_smmu_stream -Idrivers/soc/usb/Sm8750Dwc3 -Idrivers/common/include drivers/soc/usb/Sm8750Dwc3/tests/smmu_stream_host.cpp
run_cxx usb_handoff -Idrivers/soc/usb/Sm8750Dwc3 drivers/soc/usb/Sm8750Dwc3/tests/usb_handoff_host.cpp
run_cxx usb_log_cursor -Idrivers/soc/usb/Sm8750Dwc3 drivers/soc/usb/Sm8750Dwc3/tests/log_cursor_host.cpp
run_cxx usb_idle -Idrivers/soc/usb/Sm8750Dwc3 drivers/soc/usb/Sm8750Dwc3/tests/usb_idle_host.cpp
run_cxx usb_sleep -Idrivers/soc/usb/Sm8750Dwc3 drivers/soc/usb/Sm8750Dwc3/tests/usb_sleep_host.cpp
run_cxx usb_cold -I"$OUT/gen-erhai" -Idrivers/soc/usb/Sm8750Dwc3 drivers/soc/usb/Sm8750Dwc3/tests/usb_cold_host.cpp
run_cxx usb_gadget -Idrivers/soc/usb/Sm8750Dwc3 drivers/soc/usb/Sm8750Dwc3/tests/usb_gadget_host.cpp
run_cxx usb_sleep_clocks_gdsc -Idrivers/soc/usb/Sm8750Dwc3 drivers/soc/usb/tests/sleep_clocks_gdsc.cpp
run_cxx usb_hid_input -Idrivers/soc/usb/Sm8750Dwc3 -Idrivers/common/hid -Idrivers/board/erhai/keyboard drivers/soc/usb/Sm8750Dwc3/tests/hid_input_host.cpp
run_cxx usb_host_common_irq -Idrivers/common/irq drivers/soc/usb/host/common/tests/irq_host.cpp
run_cxx usb_host_trace -Idrivers/soc/usb/host/Sm8750UsbHost drivers/soc/usb/host/tests/host_trace.cpp
run_cxx usb_host_nub_interrupt -Idrivers/soc/usb/host/Sm8750UsbHost drivers/soc/usb/host/tests/nub_interrupt.cpp
run_cxx usb_host_session -I"$OUT/gen-elden" -Idrivers/common/include -Idrivers/soc/usb/host/Sm8750UsbHost -Idrivers/soc/usb/Sm8750Dwc3 -Idrivers/soc/power/Sm8750Power -Idrivers/common/smmu drivers/soc/usb/host/tests/host_session.cpp
run_cxx usb_host_lpm_ucsi -Idrivers/soc/power -Idrivers/soc/power/Sm8750Power drivers/soc/usb/host/tests/lpm_ucsi.cpp
run_cxx usb_host_mux -I"$OUT/gen-elden" -Idrivers/common/include -Idrivers/soc/usb/host/Sm8750UsbHost -Idrivers/soc/usb/Sm8750Dwc3 -Idrivers/soc/power/Sm8750Power drivers/soc/usb/host/Sm8750UsbHost/tests/mux_host.cpp
run_cxx usb_host_smmu_identity -Idrivers/soc/usb/host/Sm8750UsbHost -Idrivers/soc/usb/Sm8750Dwc3 -Idrivers/common/smmu drivers/soc/usb/host/Sm8750UsbHost/tests/smmu_identity_host.cpp
run_cxx usb_host_xhci -I"$OUT/gen-elden" -Idrivers/soc/usb/host/Sm8750UsbHost -Idrivers/soc/usb/Sm8750Dwc3 -Idrivers/common/smmu drivers/soc/usb/host/Sm8750UsbHost/tests/xhcihost_host.cpp
run_cxx usb_host_xhci_reg64 -Idrivers/soc/usb/host/Sm8750XhciHost drivers/soc/usb/host/Sm8750XhciHost/tests/reg64_host.cpp

wifi=drivers/soc/wifi/Sm8750Wifi
for wt in drivers/soc/wifi/tests/datapath.cpp drivers/soc/wifi/tests/he.cpp \
          "$wifi/tests/net_host.cpp" "$wifi/tests/phy_host.cpp" "$wifi/tests/ba_host.cpp" \
          "$wifi/tests/apple80211_host.cpp" "$wifi/tests/pmf_sae_host.cpp" "$wifi/tests/profile_host.cpp" \
          "$wifi/tests/user_control_host.cpp" "$wifi/tests/irq_host.cpp" "$wifi/tests/awdl_bridge_host.cpp"; do
  bname="wifi_$(basename "$wt" .cpp)"
  run_cxx "$bname" -pthread -I"$OUT/gen-erhai" -I"$wifi" -Idrivers/soc/wifi/include "$wt"
done
run_cxx wifi_qmi_host -I"$OUT/gen-erhai" -I"$wifi" "$wifi/tests/qmi_host.cpp" "$OUT/obj/WifiQrtr.o"
run_cxx wifi_airlink_state -Idrivers/soc/wifi/Sm8750AirLink -Idrivers/soc/wifi/include drivers/soc/wifi/Sm8750AirLink/tests/airlink_state_host.cpp

# Wait for all remaining background jobs
for pid in "${PIDS[@]}"; do
  wait "$pid" || true
done

PASS_COUNT=0
FAIL_COUNT=0
idx=0
for name in "${SUITE_NAMES[@]}"; do
  idx=$((idx + 1))
  st_file="$OUT/results/$(printf '%03d_%s.status' "$idx" "$name")"
  log_file="$OUT/results/$(printf '%03d_%s.log' "$idx" "$name")"
  status="FAIL_MISSING"
  if [ -f "$st_file" ]; then
    status="$(cat "$st_file")"
  fi
  if [ "$status" = "PASS" ]; then
    printf '  [PASS] %03d %-32s\n' "$idx" "$name"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    printf '  [FAIL] %03d %-32s (%s)\n' "$idx" "$name" "$status"
    if [ -f "$log_file" ]; then
      sed 's/^/         /' "$log_file" | tail -n 30
    fi
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
done

echo "=== UPSTREAM HOST TESTS SUMMARY: $PASS_COUNT/$SUITE_COUNT suites passed, $FAIL_COUNT failed (sanitizers=$SAN_LABEL, compiler=$CXX) ==="
if [ "$FAIL_COUNT" -ne 0 ] || [ "$PASS_COUNT" -ne "$SUITE_COUNT" ]; then
  exit 1
fi
