#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build-host single-entry relink + optional project.img rebuild + BOOT.BIN packager.
# Reads module list, banned-module list, and boot-args directly from config/elden_config.toml.
# NEVER silently falls back to full erhai modules and NEVER modifies disk.img.
#
# Set ELDEN_ROOT_IMAGE to reuse the existing system volume in a separate build directory.
# Usage:
#   ./scripts/builder/elden-pack-boot.sh --profile gpu_touch_wifi_usb_v017_dpuflip [--rebuild-project] [--verbose]
set -euo pipefail

SCRIPT_DIR="$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve().parent)' "${BASH_SOURCE[0]}")"
if [[ -n "${ELDEN_ENV_SCRIPT:-}" ]]; then
  source "$ELDEN_ENV_SCRIPT"
fi
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

PROFILE=""
REBUILD_PROJECT=0
VERBOSE_BOOT=0
CONFIG="${ELDEN_CONFIG:-$REPO_ROOT/config/elden_config.toml}"

need_arg() { [[ $# -ge 2 ]] || { echo "ERROR: $1 requires an argument" >&2; exit 2; }; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) need_arg "$@"; PROFILE="$2"; shift 2 ;;
    --config) need_arg "$@"; CONFIG="$2"; shift 2 ;;
    --rebuild-project) REBUILD_PROJECT=1; shift ;;
    --verbose) VERBOSE_BOOT=1; shift ;;
    -h|--help)
      sed -n '3,9p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

[[ -f "$CONFIG" ]] || { echo "ERROR: config not found: $CONFIG" >&2; exit 1; }

settings="$(python3 -B "$SCRIPT_DIR/elden_build.py" --config "$CONFIG" --check-version --profile "$PROFILE")"
eval "$settings"
PROFILE="${PROFILE:-$DEFAULT_PROFILE}"
ROOT_IMAGE="${ELDEN_ROOT_IMAGE:-$OUT/desktop/volumes/disk.img}"
ROOT_UUID="${ELDEN_ROOT_UUID:-}"
[[ -f "$ROOT_IMAGE" ]] || { echo "Missing system image: $ROOT_IMAGE" >&2; exit 1; }
if [[ -z "$ROOT_UUID" ]]; then
  ROOT_UUID="$(python3 - "$ROOT_IMAGE" "$OUT" <<'PY'
import json, sys
from pathlib import Path
layout = Path(sys.argv[1]).resolve().with_name("disk.json")
if not layout.is_file():
    layout = Path(sys.argv[2]) / "desktop/volumes/disk.json"
volumes = json.loads(layout.read_text())["main"]["volumes"]
print(next(v["uuid"] for v in volumes if v["role"] == 1))
PY
)"
fi
exec 9<"$OUT"
flock -n 9 || { echo "Build already running in $OUT" >&2; exit 1; }
for input in builder/out/k27/kernel.macho driver-inputs/desktop_collection.bin desktop/volumes/scratch-disk.img; do
  [[ -s "$OUT/$input" ]] || { echo "Missing build input: $OUT/$input" >&2; exit 1; }
done
export PROJECT_REVISION="${BUILD_REVISION:0:12}"
export PYTHONDONTWRITEBYTECODE=1
cd "$REPO"
echo "[1/5] Elden v$BUILD_VERSION: $REPO -> $OUT -> $REL"

# Pitfall #46 & #47 guard: block missing boards/elden/gop.toml and unadapted OnePlus prebuilt userland binaries
python3 - "$CONFIG" "$OUT" <<'PY'
import struct, sys, tomllib
from pathlib import Path
cfg = tomllib.loads(Path(sys.argv[1]).read_text())
out = Path(sys.argv[2])
if not Path("boards/elden/gop.toml").is_file():
    sys.exit("ABORT (Pitfall #47): missing boards/elden/gop.toml required by DPU/ADT")
wf = out / "wifi/install/usr/local/libexec/wcn7860-firmware"
if wf.is_file():
    data = wf.read_bytes()
    lenovo_sz = struct.pack("<Q", int(cfg["firmware"]["wifi_amss_bytes"]))
    oplus_sz = struct.pack("<Q", int(cfg["firmware"].get("oplus_amss_bytes_banned", 6840384)))
    if oplus_sz in data or lenovo_sz not in data:
        sys.exit(
            "ABORT (Pitfall #46): wcn7860-firmware embeds OnePlus amss20.bin size instead of Lenovo 6959168 B; "
            "rebuild wifi.py services with ERHAI_BOARD=elden before packing!"
        )
rot_inst = out / "rotate/install/usr/local/libexec/sm8750-rotated"
rot_built = out / "rotate/sm8750-rotated"
if rot_inst.is_file():
    if not (out / "rotate/ErhaiSensorsBoard.h").is_file():
        sys.exit(
            "ABORT (Pitfall #46): missing $OUT/rotate/ErhaiSensorsBoard.h; "
            "rebuild sm8750-rotated with ERHAI_BOARD=elden (never ship OnePlus prebuilt sm8750-rotated)!"
        )
    if rot_built.is_file() and rot_inst.read_bytes() != rot_built.read_bytes():
        sys.exit(
            "ABORT (Pitfall #46): $OUT/rotate/install/usr/local/libexec/sm8750-rotated is stale vs $OUT/rotate/sm8750-rotated!"
        )
PY

profile_args="$(python3 - "$CONFIG" "$PROFILE" "$VERBOSE_BOOT" "$REPO_ROOT" <<'PY'
import runpy, shlex, sys, tomllib
from pathlib import Path

cfg = tomllib.loads(Path(sys.argv[1]).read_text())
profile = sys.argv[2]
if profile not in cfg["profiles"]:
    sys.exit(f"Unknown profile {profile}; available: {sorted(cfg['profiles'])}")
assembly = runpy.run_path(str(Path(sys.argv[4]) / "scripts/elden-assemble-macos.py"))
boot_args, mods, allow_aw, portrait = assembly["compute_boot_args"](cfg, profile, sys.argv[3] == "1")
# Follow board order (Sm8750Thermal before NativeUfs) even for a custom profile.
module_file = Path("boards/elden/modules.toml")
if module_file.is_file():
    order = {m: i for i, m in enumerate(tomllib.loads(module_file.read_text())["modules"])}
    mods.sort(key=lambda m: order.get(m, len(order)))
elif "Sm8750Thermal" in mods and "NativeUfs" in mods and mods.index("Sm8750Thermal") > mods.index("NativeUfs"):
    mods.remove("Sm8750Thermal")
    mods.insert(mods.index("NativeUfs"), "Sm8750Thermal")
print(f"ELDEN_MODULES_CSV={shlex.quote(','.join(mods))}")
print(f"BOOT_ARGS={shlex.quote(boot_args)}")
print(f"ELDEN_AUDIO_AW88461={'1' if allow_aw else '0'}")
print(f"ELDEN_HIDPI_PORTRAIT={int(portrait)}")
PY
)"
eval "$profile_args"

echo "[2/5] Linking kernelcollection-elden.bin (profile=$PROFILE)..."
ERHAI_BOARD=elden \
ELDEN_AUDIO_AW88461="$ELDEN_AUDIO_AW88461" \
ELDEN_MODULES="$ELDEN_MODULES_CSV" \
PYTHONDONTWRITEBYTECODE=1 \
python3 tools/build-support/collection.py "$OUT" --persistent-data
if [[ ",$ELDEN_MODULES_CSV," == *,Sm8750Policy,* ]]; then
  python3 -B "$SCRIPT_DIR/elden_build.py" --check-policy "$OUT/kernelcollection-persistent.bin"
fi

mkdir -p "$OUT/elden-release"
cp "$OUT/kernelcollection-persistent.bin" "$OUT/elden-release/kernelcollection-elden.bin"
cp "$OUT/kernelcollection-persistent.natives.json" "$OUT/elden-release/kernelcollection-elden.natives.json"

DISK_BEFORE="$(stat -Lc '%i %y %s' "$ROOT_IMAGE")"
if [[ "$REBUILD_PROJECT" -eq 1 ]]; then
  echo "[3/5] Rebuilding ONLY project.img + scratch-project.img + graphics.trustcache (disk.img locked)..."
  ERHAI_BOARD=elden ELDEN_HIDPI_PORTRAIT="$ELDEN_HIDPI_PORTRAIT" APFS_PREBUILT_DIR="$OUT/prebuilt-host-tools" PYTHONDONTWRITEBYTECODE=1 python3 - "$OUT" "$ROOT_IMAGE" "$REPO_ROOT" <<'PY'
import json, os, runpy, subprocess, sys, tempfile, tomllib
from pathlib import Path

sys.path.insert(0, str(Path("image").resolve()))
import apfs_vm
import trust_gate

output, root, elden_repo = map(Path, sys.argv[1:])
directory = output / "desktop"
work = directory / "volumes"
cached = work / "root-inventory.json"
if not trust_gate.root_matches(json.loads(cached.read_text()), root):
    sys.exit("The cached inventory does not match the selected system image")
desktop = runpy.run_path("tools/build-support/desktop.py")
recipe = desktop["desktop_recipe"](output, None, directory, development=False)
# Keep Apple Music noHLS (and later Elden preference seeds) on the builder pack-boot path.
import importlib.util
_asm_spec = importlib.util.spec_from_file_location(
    "elden_assemble_macos", elden_repo / "scripts/elden-assemble-macos.py"
)
_asm = importlib.util.module_from_spec(_asm_spec)
assert _asm_spec and _asm_spec.loader
_asm_spec.loader.exec_module(_asm)
_overlay_work = directory / "elden-settings"
_overlay_work.mkdir(parents=True, exist_ok=True)
_settings = _asm.overlay_elden_system_settings(Path(".").resolve(), _overlay_work)
_links = _asm.overlay_elden_project_links(Path(".").resolve(), _overlay_work)
_asm.rewrite_desktop_recipe_system_settings(Path(recipe), _settings, _links)
digests = desktop["_recipe_volume_digests"](recipe)
data_stamp = directory / "data-recipe.sha256"
if data_stamp.exists() and digests["Data"] != data_stamp.read_text():
    sys.exit("Data recipe changed. A project-only update cannot apply it")
guest = tomllib.loads(Path("pins/image-tools.lock.toml").read_text())["guest"]
os.environ.setdefault("APFS_GUEST_ROOT", str(work / "tools" / ("guest-" + guest["release"])))
build = tomllib.loads(Path("pins/kernel-build.lock.toml").read_text())["desktop_collection"]["build"]
# Only the project volume is writable in the guest. Reuse the verified system inventory.
with tempfile.TemporaryDirectory(dir=work) as tmp:
    stage = Path(tmp)
    subprocess.run([sys.executable, "image/build_volumes.py", "Project", work / "apple" / build,
                    stage, "--recipe", recipe], check=True)
    inv = trust_gate.scan(root, work / "scratch-disk.img", stage, trust_gate.prepare_scanner(stage),
                          root_inventory=cached, project_image=stage / "scratch-project.img",
                          tools=apfs_vm.Tools(stage))
    cache = trust_gate.make_trust(inv["records"], (work / "apple.trustcache").read_bytes())
    (stage / "graphics.trustcache").write_bytes(cache)
    for name in ("project.img", "scratch-project.img", "graphics.trustcache", "non-user-executable.json", "inventory.json"):
        (stage / name).replace(work / name)
(directory / "project-recipe.sha256").write_text(digests["Project"])
PY
else
  echo "[3/5] Skipping project.img rebuild (pass --rebuild-project if firmware files changed)."
fi
DISK_AFTER="$(stat -Lc '%i %y %s' "$ROOT_IMAGE")"
if [[ "$DISK_BEFORE" != "$DISK_AFTER" ]]; then
  echo "CRITICAL: disk.img metadata changed! before=$DISK_BEFORE after=$DISK_AFTER" >&2
  exit 1
fi

# Pitfall #66 guard: never pack a stale or OnePlus-contaminated scratch-project.img missing Sm8750Video-elden
python3 - "$CONFIG" "$PROFILE" "$OUT/desktop/volumes/scratch-project.img" <<'PY'
import hashlib, struct, sys, tomllib
from pathlib import Path

cfg = tomllib.loads(Path(sys.argv[1]).read_text())
prof = cfg["profiles"][sys.argv[2]]
sp = Path(sys.argv[3])
need_video = bool(prof.get("require_lenovo_video", False)) or any(
    t.startswith("sm8750-video=") and int(t.split("=", 1)[1], 0) >= 3
    for t in prof.get("extra_boot_args", [])
)
if need_video:
    if not sp.is_file():
        sys.exit(f"ABORT (Pitfall #66): missing {sp}; pass --rebuild-project with ERHAI_BOARD=elden!")
    blob = sp.read_bytes()
    vpu_dir = (Path(cfg["firmware"].get("vpu35_mbn_name", "Sm8750Video-elden/vpu35_4v.mbn")).parent.name).encode("ascii")
    if vpu_dir not in blob:
        sys.exit(
            f"ABORT (Pitfall #66): {sp} lacks '{vpu_dir.decode()}' mount/directory! "
            f"Stage firmware/vendor/elden/Sm8750Video-elden/vpu35_4v.mbn and re-run with --rebuild-project."
        )
    if bool(prof.get("require_elden_aw88461", False)):
        if b"EldenAudio" not in blob or b"aw882xx_acf.bin" not in blob:
            sys.exit(
                f"ABORT (Plan A1 runtime ACF): {sp} lacks 'EldenAudio/aw882xx_acf.bin'! "
                f"Stage firmware/vendor/elden/audio/aw882xx_acf.bin and re-run with --rebuild-project."
            )
    banned_head4k = "9231e54078454ae02725b54268ef421ab6669c88d5f922d0085304c00be18b15"
    if blob.startswith(b"DBRDISK1") and len(blob) >= 32:
        _m, ver, page_sz, _log_sz, n_ext = struct.unpack_from("<8sIIQQ", blob, 0)
        tbl_end = 32 + n_ext * 16
        if ver == 1 and page_sz == 4096 and tbl_end <= len(blob):
            for off in range(tbl_end, len(blob), 4096):
                if hashlib.sha256(blob[off : off + 4096]).hexdigest() == banned_head4k:
                    sys.exit(f"ABORT (Pitfall #66): BANNED OnePlus vpu35_4v.mbn leaked into {sp}; re-run with --rebuild-project!")
PY

echo "[4/5] Packing BOOT.BIN..."
mkdir -p "$REL"
FD_IMG="$OUT/elden-release/elden-esp-v0.14.0.fd"
[[ -f "$FD_IMG" ]] || FD_IMG="$OUT/erhai-esp.fd/erhai-esp.fd"
[[ -f "$FD_IMG" ]] || FD_IMG="$OUT/erhai-esp.fd"
[[ -f "$FD_IMG" ]] || { echo "ERROR: UEFI FD image not found under $OUT" >&2; exit 1; }
SHIM_BIN="$OUT/elden-release/esp-shim.bin"
[[ -f "$SHIM_BIN" ]] || SHIM_BIN="$OUT/boot-inputs/esp-shim.bin"
BOARD_DTB="$OUT/elden-release/erhai-hw.dtb"
[[ -f "$BOARD_DTB" ]] || BOARD_DTB="$OUT/boot-inputs/erhai-hw.dtb"
# Pitfall #71 & #75 guard: block OnePlus erhai esp-shim.bin (0xAFFFA0000 -> SEC boot loop), erhai-hw.dtb,
# or 3392x2400 SimpleFbDxe inside erhai-esp.fd before packing
python3 - "$SHIM_BIN" "$BOARD_DTB" "$FD_IMG" <<'PY'
import lzma, struct, sys
from pathlib import Path
shim = Path(sys.argv[1]).read_bytes()
dtb = Path(sys.argv[2]).read_bytes()
fd = Path(sys.argv[3]).read_bytes()
if struct.pack("<Q", 0xAFFFA0000) in shim or struct.pack("<Q", 0xAFFF00000) in shim or struct.pack("<Q", 0xC2000000) not in shim:
    sys.exit(
        f"ABORT (Pitfall #71): {sys.argv[1]} is contaminated with OnePlus erhai ramoops 0xAFFFA0000 (or missing 0xC2000000); "
        f"rebuild compile_esp_parts with ERHAI_BOARD=elden!"
    )
if len(fd) < (1 << 20) or len(shim) < 64 or shim[56:60] != b"ARM\x64" or struct.unpack_from("<Q", shim, 16)[0] != len(shim) + len(fd):
    got_img = struct.unpack_from("<Q", shim, 16)[0] if len(shim) >= 24 else 0
    sys.exit(
        f"ABORT (Pitfall #77): {sys.argv[1]} ARM64 IMAGE_BYTES={got_img:#x} != len(shim)+len(fd)={len(shim)+len(fd):#x} "
        f"(fd={len(fd)} B); rebuild compile_esp_parts against the real ~2.78 MiB erhai-esp.fd file with ERHAI_BOARD=elden!"
    )
if b"oneplus,erhai" in dtb or b"lenovo,elden" not in dtb:
    sys.exit(
        f"ABORT (Pitfall #71): {sys.argv[2]} is OnePlus erhai DTB (missing 'lenovo,elden'); "
        f"rebuild compile_esp_parts with ERHAI_BOARD=elden!"
    )
lzma_guid = bytes.fromhex("98584eee143959429d6edc7bd79403cf")
pos = 0
checked_fb = False
while True:
    idx = fd.find(lzma_guid, pos)
    if idx < 0:
        break
    sec = idx - 4
    if sec >= 0 and idx + 18 <= len(fd):
        st = sec + struct.unpack_from("<H", fd, idx + 16)[0]
        try:
            dec = lzma.LZMADecompressor(format=lzma.FORMAT_ALONE).decompress(fd[st:])
        except lzma.LZMAError:
            dec = b""
        sf = dec.find(b"SimpleFbDxe.dll")
        if sf < 0:
            sf = dec.find(b"SimpleFbDxe")
        if sf >= 0:
            mz = dec.rfind(b"MZ", max(0, sf - 0x10000), sf)
            pe = dec[mz : mz + 0x8000] if mz >= 0 else dec[max(0, sf - 0x4000) : sf + 0x4000]
            imms = {
                (struct.unpack_from("<I", pe, o)[0] >> 5) & 0xFFFF
                for o in range(0, len(pe) - (len(pe) % 4), 4)
                if (struct.unpack_from("<I", pe, o)[0] & 0x7FE00000) == 0x52800000
            }
            if {3392, 2400}.issubset(imms) or 13568 in imms:
                sys.exit(
                    f"ABORT (Pitfall #75): {sys.argv[3]} SimpleFbDxe uses OnePlus 3392x2400/13568 framebuffer; "
                    f"rebuild firmware with boards/elden/uefi.patch (1904x3040, stride 7616)!"
                )
            if not {1904, 3040}.issubset(imms):
                sys.exit(
                    f"ABORT (Pitfall #75): {sys.argv[3]} SimpleFbDxe missing TB322FC 1904x3040 framebuffer immediates!"
                )
            checked_fb = True
            break
    pos = idx + 16
if not checked_fb:
    sys.exit(f"ABORT (Pitfall #75): could not verify SimpleFbDxe 1904x3040 geometry inside {sys.argv[3]}")
PY
DTB_ARGS=()
if python3 -c 'import tomllib; from pathlib import Path; b=tomllib.loads(Path("boards/elden/board.toml").read_text()); raise SystemExit(0 if b.get("boot", {}).get("device_tree") else 1)'; then
  DTB_ARGS=(--dtb "$OUT/boot-inputs/erhai-abl.dtb")
fi
STAGED="$(mktemp -d "$REL/.pack-XXXXXXXX")"
trap 'rm -rf "$STAGED"' EXIT
RAW_ESP_BOOT="$STAGED/boot-elden-esp-raw.img"
ERHAI_BOARD=elden PYTHONDONTWRITEBYTECODE=1 python3 tools/boot-build-kc.py \
  --kc "$OUT/elden-release/kernelcollection-elden.bin" \
  --fd "$FD_IMG" \
  ${DTB_ARGS[@]+"${DTB_ARGS[@]}"} \
  --abl-splash-region \
  --board-config boards/elden/board.toml \
  --shim "$SHIM_BIN" \
  --board-dtb "$BOARD_DTB" \
  --root-image "$ROOT_IMAGE" \
  --trust-inventory "$OUT/desktop/volumes/inventory.json" \
  --root-volume-uuid "$ROOT_UUID" \
  --data-seed "$OUT/desktop/volumes/scratch-disk.img" \
  --trust-cache "$OUT/desktop/volumes/graphics.trustcache" \
  --project-image "$OUT/desktop/volumes/scratch-project.img" \
  --boot-args "$BOOT_ARGS" \
  --output "$RAW_ESP_BOOT" \
  --esp-bundle "$STAGED/BOOT.BIN"

# Pitfall #70 (Issue #8): upstream boot-build-kc.py writes Android Boot Header v2 (+ erhai-abl.dtb),
# whereas TB322FC locked-BL ABL requires GKI v4 (header_version=4, header_size=1584, zero embedded DTB).
SIGN_BOOT_SCRIPT="$REPO_ROOT/scripts/elden-sign-boot.py"
if [[ -f "$SIGN_BOOT_SCRIPT" ]]; then
  python3 "$SIGN_BOOT_SCRIPT" repack-v4 --input "$RAW_ESP_BOOT" --output "$RAW_ESP_BOOT"
fi

echo "[5/5] Verifying BOOT.BIN and writing BOOT.BIN.manifest.json..."
python3 - "$REPO_ROOT/scripts" "$STAGED/BOOT.BIN" "$PROFILE" "$BUILD_VERSION" "$CONFIG" \
  "$UPSTREAM_COMMIT" "$BUILD_REVISION" "$SOURCE_STAMP" <<'PY'
import datetime, hashlib, json, sys, tomllib
from pathlib import Path

scripts, boot_path, profile, version, config, pin, revision, stamp = sys.argv[1:]
sys.path.insert(0, scripts)
import verify_release
from builder.elden_build import check_policy

boot = Path(boot_path)
config_data = Path(config).read_bytes()
errors, warnings, info = verify_release.check_boot_bin(boot, tomllib.loads(config_data.decode()), profile)
for message in warnings:
    print(f"[WARN] {message}")
if errors:
    sys.exit("\n".join(errors))
if "org.erhai.driver.Sm8750Policy" in info["drivers"]:
    check_policy(boot)

manifest = {
    "built_at_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "upstream_version": version,
    "upstream_commit": pin,
    "source_revision": revision,
    "source_stamp": stamp,
    "config_sha256": hashlib.sha256(config_data).hexdigest(),
    "profile": profile,
    "size_bytes": info["size"],
    "sha256": info["sha256"],
    "driver_count": len(info["drivers"]),
    "drivers": info["drivers"],
    "boot_args": info["boot_args"],
}
boot.with_suffix(".BIN.manifest.json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")
print(f"PASS ✅ BOOT.BIN ({info['size']:,} B, sha256={info['sha256'][:12]}..., {len(info['drivers'])} drivers)")
PY
mv -f "$RAW_ESP_BOOT" "$REL/"
mv -f "$STAGED/BOOT.BIN.manifest.json" "$REL/"
mv -f "$STAGED/BOOT.BIN" "$REL/"
