#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Pack, compliance-audit, and hydrate zero-Apple / zero-vendor-firmware prebuilt archives for TB322FC (elden).

Produces deterministic .tar.zst archives from a Linux builder $OUT directory so macOS (and Linux) users
can assemble BOOT.BIN and disk.img locally without Docker, KVM, Xcode SDK, or KDK while keeping Route 1
locked-BL green boot and strict IP compliance.

Archives emitted:
  - elden-prebuilt-boot.tar.zst      (erhai-esp.fd [elden FD], UniXNU.efi, Ext4Dxe.efi, stage0.bin, boot-inputs/*)
  - elden-prebuilt-kernel.tar.zst    (kernel.macho + unlinked persistent/native kext .o/.json for active profile)
  - elden-prebuilt-userland.tar.zst  (TurnipMetal.bundle, adreno-firmware, wifi/rotate/utilities — ZERO vendor FW)
  - prebuilt-manifest.json           (profile, upstream commit, component metadata, firmware SHA-256 pins, archive digests)
  - PREBUILT-SHA256SUMS              (SHA-256 sums covering manifest + all 3 archives)

Usage:
  python3 scripts/builder/elden-pack-prebuilt.py pack --repo <src> --out <out> --dist <dist> [--profile <p>]
  python3 scripts/builder/elden-pack-prebuilt.py verify --dist <dist> [--config <toml>]
  python3 scripts/builder/elden-pack-prebuilt.py hydrate --dist <dist> --out <target-out> [--config <toml>]
"""
from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import tomllib

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parents[1]
DEFAULT_CONFIG = REPO_ROOT / "config/elden_config.toml"
DEFAULT_PROFILE = "gpu_touch_wifi_usb_s4b6b_dpuflip"

MANIFEST_FORMAT = 1
MANIFEST_NAME = "prebuilt-manifest.json"
SUMS_NAME = "PREBUILT-SHA256SUMS"
ARCHIVE_NAMES = {
    "boot": "elden-prebuilt-boot.tar.zst",
    "kernel": "elden-prebuilt-kernel.tar.zst",
    "userland": "elden-prebuilt-userland.tar.zst",
}

# Strict zero-Apple / zero-vendor-firmware path redlines (modeled on upstream prebuilt.py + elden pins).
FORBIDDEN_SUBSTRINGS = (
    "kernelcollection",
    "boot.bin",
    "boot.img",
    "boot-esp",
    "disk.img",
    "disk.sparse",
    "disk-header.sparse",
    "esp.fat",
    "apple.trustcache",
    "graphics.trustcache",
    "scratch-disk.img",
    "scratch-project.img",
    "macosx",
    "iphoneos",
    "kernel_debug_kit",
    "command_line_tools",
    "cltools",
    "libclang_rt.cc_kext",
    "desktop_collection",
    "iomobileframebufferabi",
    "library/firmware/",
    "firmware/vendor/",
    "wcn7860/",
    "adreno830/",
    "novatek/",
    "sm8750video-elden/",
    "eldenaudio/",
    "vpu35_4v",
    "amss20.bin",
    "amss.bin",
    "phy_ucode20",
    "aux_ucode20",
    "bdwlan.elf",
    "regdb.bin",
    "qdss_trace_config",
    "board-2.bin",
    "gen80000_",
    "novatek_ts",
    "aw882xx_acf",
    "aw88261_acf",
    "erhai-bt-probe",
    "erhai-abi-probe",
    "erhai-sensors.pack",
    "identity.bin",
    "erhaistatus.app",
    "org.erhai.status.plist",
    "org.erhai.osk.plist",
    "erhai-osk",
    "aw88261.o",
)

FORBIDDEN_SUFFIXES = (
    ".dmg",
    ".ipsw",
    ".xip",
    ".pkg",
    ".aea",
    ".fcs.pem",
    ".mbn",
    ".mdt",
    ".elf",
)

FORBIDDEN_KERNEL_MARKERS = (
    b"libclang_rt.cc_kext",
    b"LLVM_PROFILE_FILE",
    b"___llvm_profile_register_function",
    b"lprofGetHostName",
)

FORBIDDEN_ELDEN_AUDIO_MARKERS = (
    b"all six AW88261",
    b"ErhaiAudio: amp probe bus",
    b"elden_aw88461_profile",
    b"LicenseRef-Lenovo-TB322FC-Stock",
)

ELDEN_SKIP_UTILITIES = (
    "Library/LaunchAgents/org.erhai.osk.plist",
    "Library/LaunchAgents/org.erhai.status.plist",
    "Applications/ErhaiStatus.app",
    "usr/local/libexec/erhai-osk",
    "usr/local/bin/erhai-bt-probe",
    "usr/local/bin/erhai-abi-probe",
)

HOST_PATH_RE = re.compile(rb"/(?:home|Users)/(?!Shared/)([A-Za-z0-9._-]+)/")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with Path(path).open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _zstd_cmd() -> str:
    zstd = shutil.which("zstd")
    if not zstd:
        raise RuntimeError("Missing 'zstd' binary on PATH (macOS: brew install zstd; Ubuntu: apt install zstd)")
    return zstd


def _zstd_compress(src_tar: Path, dst_zst: Path) -> None:
    subprocess.run([_zstd_cmd(), "-q", "-15", "--threads=0", "-f", str(src_tar), "-o", str(dst_zst)], check=True)


def _zstd_decompress(src_zst: Path, dst_tar: Path) -> None:
    subprocess.run([_zstd_cmd(), "-q", "-d", "-f", str(src_zst), "-o", str(dst_tar)], check=True)


def _write_deterministic_tar(tar_path: Path, items: list[tuple[str, Path, int | None]]) -> None:
    seen: set[str] = set()
    with tarfile.open(tar_path, "w") as tar:
        for arcname, src, mode_override in sorted(items, key=lambda x: x[0]):
            norm = PurePosixPath(arcname).as_posix()
            if norm in seen:
                raise ValueError(f"Duplicate archive member: {norm}")
            if norm.startswith("/") or ".." in PurePosixPath(norm).parts or norm in ("", "."):
                raise ValueError(f"Unsafe archive member path: {arcname}")
            seen.add(norm)
            src = Path(src)
            info = tarfile.TarInfo(norm)
            info.uid = 0
            info.gid = 0
            info.mtime = 0
            info.uname = "root"
            info.gname = "root"
            if src.is_symlink():
                target = os.readlink(src)
                if target.startswith("/") or ".." in PurePosixPath(target).parts:
                    raise ValueError(f"Unsafe symlink target in archive ({norm} -> {target})")
                info.type = tarfile.SYMTYPE
                info.linkname = target
                info.mode = 0o777
                tar.addfile(info)
            else:
                st = src.stat()
                info.size = st.st_size
                info.mode = mode_override if mode_override is not None else (st.st_mode & 0o777)
                with src.open("rb") as stream:
                    tar.addfile(info, stream)


def _pack_tar_zst(items: list[tuple[str, Path, int | None]], dest_zst: Path) -> None:
    dest_zst = Path(dest_zst).resolve()
    dest_zst.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest_zst.parent, prefix=".pack-zst-") as tmp:
        tmp_dir = Path(tmp)
        tar_path = tmp_dir / "archive.tar"
        out_zst = tmp_dir / dest_zst.name
        _write_deterministic_tar(tar_path, items)
        _zstd_compress(tar_path, out_zst)
        out_zst.replace(dest_zst)


def _collect_dir_items(
    src_dir: Path,
    arc_prefix: str,
    *,
    skip_prefixes: tuple[str, ...] = (),
    skip_names: tuple[str, ...] = (".DS_Store",),
) -> list[tuple[str, Path, int | None]]:
    src_dir = Path(src_dir)
    items: list[tuple[str, Path, int | None]] = []
    for path in sorted(src_dir.rglob("*")):
        if path.is_dir() and not path.is_symlink():
            continue
        if path.name in skip_names:
            continue
        rel = path.relative_to(src_dir).as_posix()
        if any(rel == sp or rel.startswith(sp + "/") for sp in skip_prefixes):
            continue
        arc = f"{arc_prefix}/{rel}" if arc_prefix else rel
        items.append((arc, path, None))
    return items


def _check_forbidden_path(archive_name: str, member_name: str, violations: list[str]) -> None:
    lower = member_name.lower()
    for token in FORBIDDEN_SUBSTRINGS:
        if token in lower:
            violations.append(f"{archive_name}: forbidden member {member_name!r} (matched {token!r})")
            return
    for suffix in FORBIDDEN_SUFFIXES:
        if lower.endswith(suffix):
            violations.append(f"{archive_name}: forbidden suffix on {member_name!r} ({suffix})")
            return


def _scan_stream_for_host_paths(archive_name: str, member_name: str, stream, violations: list[str]) -> None:
    tail = b""
    while True:
        chunk = stream.read(1 << 20)
        if not chunk:
            break
        window = tail + chunk
        m = HOST_PATH_RE.search(window)
        if m:
            sample = window[m.start() : m.start() + 80].split(b"\0", 1)[0].decode("utf-8", "replace")
            violations.append(f"{archive_name}:{member_name}: embeds build-host personal path {sample!r}")
            return
        tail = window[-128:]


def _verify_clean_kernel_macho(data: bytes, violations: list[str]) -> None:
    if len(data) < 32:
        violations.append("kernel.macho: truncated Mach-O header")
        return
    magic, cputype, _sub, filetype, ncmds, sizeofcmds, _flags, _res = struct.unpack_from("<8I", data, 0)
    if magic != 0xFEEDFACF or cputype != 0x0100000C or filetype != 2:
        violations.append(
            f"kernel.macho: expected arm64 MH_EXECUTE Mach-O, got magic={magic:#x} cpu={cputype:#x} type={filetype}"
        )
        return
    off = 32
    end = min(len(data), 32 + sizeofcmds)
    for _ in range(ncmds):
        if off + 8 > end:
            violations.append("kernel.macho: truncated load command table")
            break
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmdsize < 8 or off + cmdsize > end:
            violations.append("kernel.macho: malformed load command size")
            break
        if cmd == 0x19:  # LC_SEGMENT_64
            if off + 72 > end:
                violations.append("kernel.macho: truncated LC_SEGMENT_64")
                break
            nsects = struct.unpack_from("<I", data, off + 64)[0]
            sect_off = off + 72
            for _ in range(nsects):
                if sect_off + 80 > off + cmdsize:
                    break
                sectname = data[sect_off : sect_off + 16].split(b"\0", 1)[0].decode("ascii", "replace")
                if sectname.startswith("__llvm_prf_"):
                    violations.append(f"kernel.macho: contains Apple compiler-rt PGO section {sectname!r}")
                sect_off += 80
        off += cmdsize
    for marker in FORBIDDEN_KERNEL_MARKERS:
        if marker in data:
            violations.append(f"kernel.macho: contains forbidden Apple runtime marker {marker.decode()!r}")


def _verify_aw88461_object(data: bytes, cfg: dict, violations: list[str]) -> None:
    for marker in FORBIDDEN_ELDEN_AUDIO_MARKERS:
        if marker in data:
            violations.append(f"Aw88461.o: contains forbidden marker {marker.decode('ascii', 'replace')!r}")
    if b"EldenAw88461:" not in data:
        violations.append("Aw88461.o: missing 'EldenAw88461:' runtime driver marker")
    if b"/Library/Firmware/EldenAudio/aw882xx_acf.bin" not in data:
        violations.append("Aw88461.o: missing runtime VFS path '/Library/Firmware/EldenAudio/aw882xx_acf.bin'")
    acf_hex = cfg.get("firmware", {}).get("aw88461_acf_sha256", "")
    if acf_hex and bytes.fromhex(acf_hex) not in data:
        violations.append(f"Aw88461.o: missing Lenovo AW88461 ACF SHA-256 pin ({acf_hex[:12]}...)")


def _verify_wcn7860_firmware_helper(data: bytes, cfg: dict, violations: list[str]) -> None:
    fw = cfg.get("firmware", {})
    lenovo_sz = struct.pack("<Q", int(fw.get("wifi_amss_bytes", 6959168)))
    oplus_sz = struct.pack("<Q", int(fw.get("oplus_amss_bytes_banned", 6840384)))
    if oplus_sz in data or lenovo_sz not in data:
        violations.append(
            "wcn7860-firmware (Pitfall #46): does not embed Lenovo amss20.bin byte size (or still embeds OnePlus size)"
        )


ERHAI_RAMOOPS_BASE_U64 = struct.pack("<Q", 0xAFFF00000)
ERHAI_RAMOOPS_CONSOLE_U64 = struct.pack("<Q", 0xAFFFA0000)
ELDEN_RAMOOPS_BASE_U64 = struct.pack("<Q", 0xC2000000)
ELDEN_CONSOLE_SIZE_U32 = struct.pack("<I", 0x200000)


def _verify_elden_esp_shim(data: bytes, violations: list[str]) -> None:
    """Reject OnePlus erhai esp-shim.bin (CONSOLE_BASE=0xAFFFA0000 -> SEC system_reset boot loop, Pitfall #71)."""
    if ERHAI_RAMOOPS_CONSOLE_U64 in data or ERHAI_RAMOOPS_BASE_U64 in data:
        violations.append(
            "boot-inputs/esp-shim.bin (Pitfall #71): embeds OnePlus erhai ramoops 0xAFFFA0000/0xAFFF00000; "
            "rebuild compile_esp_parts with ERHAI_BOARD=elden (CONSOLE_BASE=0xC2000000, CONSOLE_SIZE=0x200000)"
        )
    elif ELDEN_RAMOOPS_BASE_U64 not in data or ELDEN_CONSOLE_SIZE_U32 not in data:
        violations.append(
            "boot-inputs/esp-shim.bin (Pitfall #71): missing TB322FC elden ramoops 0xC2000000 / 0x200000; "
            "rebuild compile_esp_parts with ERHAI_BOARD=elden"
        )


def _verify_elden_unixnu_efi(data: bytes, violations: list[str]) -> None:
    """Reject OnePlus erhai UniXNU.efi embedding 0xAFFF00000 instead of TB322FC 0xC2000000 (Pitfall #71)."""
    if ERHAI_RAMOOPS_BASE_U64 in data or ERHAI_RAMOOPS_CONSOLE_U64 in data:
        violations.append(
            "UniXNU.efi (Pitfall #71): embeds OnePlus erhai ramoops 0xAFFF00000; "
            "use ERHAI_BOARD=elden UniXNU.efi (0xC2000000)"
        )
    elif ELDEN_RAMOOPS_BASE_U64 not in data:
        violations.append(
            "UniXNU.efi (Pitfall #71): missing TB322FC elden ramoops 0xC2000000; "
            "use ERHAI_BOARD=elden UniXNU.efi"
        )


def _verify_elden_hw_dtb(data: bytes, violations: list[str]) -> None:
    """Reject OnePlus erhai-hw.dtb instead of Lenovo TB322FC elden.dts DTB (Pitfall #71)."""
    if b"oneplus,erhai" in data or b"OnePlus Pad 2 Pro" in data:
        violations.append(
            "boot-inputs/erhai-hw.dtb (Pitfall #71): embeds OnePlus Pad 2 Pro / oneplus,erhai; "
            "rebuild compile_esp_parts with ERHAI_BOARD=elden (boards/elden/elden.dts)"
        )
    elif b"lenovo,elden" not in data:
        violations.append(
            "boot-inputs/erhai-hw.dtb (Pitfall #71): missing 'lenovo,elden' compatible string; "
            "rebuild compile_esp_parts with ERHAI_BOARD=elden"
        )


def pack_prebuilt(
    *,
    repo: Path,
    out: Path,
    dist: Path,
    cfg: dict,
    profile_name: str,
) -> dict:
    repo = Path(repo).resolve()
    out = Path(out).resolve()
    dist = Path(dist).resolve()
    dist.mkdir(parents=True, exist_ok=True)

    profiles = cfg.get("profiles", {})
    if profile_name not in profiles:
        raise ValueError(f"Unknown profile {profile_name!r}; available: {sorted(profiles)}")
    prof = profiles[profile_name]
    modules: list[str] = list(prof["modules"])
    banned = set(cfg["modules"]["banned_module_names"])
    if not prof.get("require_elden_aw88461", False):
        banned |= set(cfg["modules"].get("audio_opt_in_modules", ["ErhaiAudio", "ErhaiAudioOutput"]))
    hit = sorted(banned.intersection(modules))
    if hit:
        raise ValueError(f"Profile {profile_name!r} contains banned modules: {hit}")

    # 1. Boot archive (prefer elden FD/DTB/shim from elden-release, falling back to $OUT canonical paths).
    fd_src = out / "elden-release/elden-esp-v0.14.0.fd"
    if not fd_src.is_file():
        fd_src = out / "erhai-esp.fd"
    hw_dtb_src = out / "elden-release/erhai-hw.dtb"
    if not hw_dtb_src.is_file():
        hw_dtb_src = out / "boot-inputs/erhai-hw.dtb"
    shim_src = out / "elden-release/esp-shim.bin"
    if not shim_src.is_file():
        shim_src = out / "boot-inputs/esp-shim.bin"
    abl_dtb_src = out / "boot-inputs/erhai-abl.dtb"
    unixnu_src = out / "elden-release/UniXNU.efi"
    if not unixnu_src.is_file():
        unixnu_src = out / "UniXNU.efi"

    required_boot = [
        ("erhai-esp.fd", fd_src, 0o644),
        ("UniXNU.efi", unixnu_src, 0o644),
        ("boot-inputs/erhai-abl.dtb", abl_dtb_src, 0o644),
        ("boot-inputs/erhai-hw.dtb", hw_dtb_src, 0o644),
        ("boot-inputs/esp-shim.bin", shim_src, 0o644),
    ]
    boot_items: list[tuple[str, Path, int | None]] = []
    for arc, src, mode in required_boot:
        if not src.is_file():
            raise FileNotFoundError(f"Missing required boot artifact for prebuilt: {src}")
        boot_items.append((arc, src, mode))
    for opt_name in ("Ext4Dxe.efi", "stage0.bin"):
        opt_p = out / opt_name
        if opt_p.is_file():
            boot_items.append((opt_name, opt_p, 0o644))

    # 2. Kernel archive (kernel.macho + unlinked objects/descriptors for ONLY profile modules).
    kernel_macho = out / "builder/out/k27/kernel.macho"
    if not kernel_macho.is_file():
        raise FileNotFoundError(f"Missing kernel.macho: {kernel_macho}")
    kernel_items: list[tuple[str, Path, int | None]] = [
        ("builder/out/k27/kernel.macho", kernel_macho, 0o644),
    ]
    seen_kext: set[str] = set()
    for mod in modules:
        # NativeUfs needs persistent-kexts/NativeUfs (for --persistent-data) plus native-kexts/NativeUfs if present.
        roots = [out / "persistent-kexts", out / "native-kexts"] if mod == "NativeUfs" else [out / "native-kexts"]
        found_any = False
        for base in roots:
            prefix = base.name
            desc = base / f"{mod}.json"
            if desc.is_file():
                found_any = True
                arc = f"{prefix}/{mod}.json"
                if arc not in seen_kext:
                    seen_kext.add(arc)
                    kernel_items.append((arc, desc, 0o644))
            lic = base / f"{mod}.json.license"
            if lic.is_file():
                arc = f"{prefix}/{mod}.json.license"
                if arc not in seen_kext:
                    seen_kext.add(arc)
                    kernel_items.append((arc, lic, 0o644))
            obj_dir = base / mod
            if obj_dir.is_dir():
                found_any = True
                for arc, src, mode in _collect_dir_items(obj_dir, f"{prefix}/{mod}"):
                    if arc not in seen_kext:
                        seen_kext.add(arc)
                        kernel_items.append((arc, src, mode))
        if not found_any:
            raise FileNotFoundError(f"Missing kext objects/descriptor for module {mod!r} in {out}")

    # 3. Userland archive (TurnipMetal.bundle + helpers + wifi/rotate/utilities — ZERO vendor firmware).
    userland_items: list[tuple[str, Path, int | None]] = []
    bundle_dir = out / "graphics/TurnipMetal.bundle"
    if not bundle_dir.is_dir():
        raise FileNotFoundError(f"Missing TurnipMetal.bundle: {bundle_dir}")
    userland_items.extend(_collect_dir_items(bundle_dir, "graphics/TurnipMetal.bundle"))
    for helper in ("adreno-firmware", "erhai-metal-probe"):
        hp = out / "graphics" / helper
        if not hp.is_file():
            raise FileNotFoundError(f"Missing graphics helper: {hp}")
        userland_items.append((f"graphics/{helper}", hp, 0o755))

    wifi_inst = out / "wifi/install"
    if not wifi_inst.is_dir():
        raise FileNotFoundError(f"Missing wifi/install: {wifi_inst}")
    # Strictly exclude Library/Firmware/** so zero Lenovo/Qualcomm WCN7851 blobs enter the release archive.
    userland_items.extend(_collect_dir_items(wifi_inst, "wifi/install", skip_prefixes=("Library/Firmware",)))

    rot_inst = out / "rotate/install"
    if not rot_inst.is_dir():
        raise FileNotFoundError(f"Missing rotate/install: {rot_inst}")
    # Pitfall #46 freshness check before packing.
    rot_built = out / "rotate/sm8750-rotated"
    rot_staged = rot_inst / "usr/local/libexec/sm8750-rotated"
    if not rot_staged.is_file():
        raise FileNotFoundError(f"Missing sm8750-rotated: {rot_staged}")
    if rot_built.is_file() and rot_built.read_bytes() != rot_staged.read_bytes():
        raise ValueError("Pitfall #46: rotate/install/usr/local/libexec/sm8750-rotated is stale vs rotate/sm8750-rotated")
    userland_items.extend(_collect_dir_items(rot_inst, "rotate/install"))

    util_inst = out / "utilities/install"
    if not util_inst.is_dir():
        raise FileNotFoundError(f"Missing utilities/install: {util_inst}")
    userland_items.extend(_collect_dir_items(util_inst, "utilities/install", skip_prefixes=ELDEN_SKIP_UTILITIES))

    archives_meta: dict[str, dict] = {}
    for role, items in (("boot", boot_items), ("kernel", kernel_items), ("userland", userland_items)):
        filename = ARCHIVE_NAMES[role]
        dest_zst = dist / filename
        _pack_tar_zst(items, dest_zst)
        archives_meta[role] = {
            "filename": filename,
            "bytes": dest_zst.stat().st_size,
            "sha256": sha256_file(dest_zst),
            "members": len(items),
        }

    upstream_commit = ""
    if (repo / ".git").exists():
        res = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True)
        if res.returncode == 0:
            upstream_commit = res.stdout.strip()
    upstream_version = (repo / "VERSION").read_text().strip() if (repo / "VERSION").is_file() else "0.15.0"

    fw = cfg.get("firmware", {})
    firmware_pins = {k: v for k, v in fw.items() if k.endswith("_sha256") or k.endswith("_bytes")}

    manifest = {
        "format": MANIFEST_FORMAT,
        "board": "elden",
        "model": cfg.get("device", {}).get("model", "LENOVO TB322FC"),
        "upstream_version": upstream_version,
        "upstream_commit": upstream_commit,
        "profile": profile_name,
        "modules": modules,
        "require_elden_aw88461": bool(prof.get("require_elden_aw88461", False)),
        "built_at_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "firmware_pins": firmware_pins,
        "archives": archives_meta,
    }
    manifest_path = dist / MANIFEST_NAME
    manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")

    sum_files = sorted([MANIFEST_NAME, *ARCHIVE_NAMES.values()])
    sums = "".join(f"{sha256_file(dist / name)}  {name}\n" for name in sum_files)
    (dist / SUMS_NAME).write_text(sums)

    violations = verify_prebuilt_dist(dist, cfg)
    if violations:
        raise ValueError("Prebuilt compliance gate failed:\n  - " + "\n  - ".join(violations))
    return manifest


def verify_prebuilt_dist(dist: Path, cfg: dict) -> list[str]:
    """Mandatory compliance & integrity gate for elden prebuilt release archives. Returns list of violations."""
    dist = Path(dist).resolve()
    violations: list[str] = []
    manifest_path = dist / MANIFEST_NAME
    sums_path = dist / SUMS_NAME
    if not manifest_path.is_file():
        return [f"Missing {MANIFEST_NAME} in {dist}"]
    if not sums_path.is_file():
        return [f"Missing {SUMS_NAME} in {dist}"]

    try:
        manifest = json.loads(manifest_path.read_text())
    except (OSError, ValueError) as exc:
        return [f"Invalid {MANIFEST_NAME}: {exc}"]

    if manifest.get("format") != MANIFEST_FORMAT:
        violations.append(f"Unsupported manifest format: {manifest.get('format')!r}")
    if manifest.get("board") != "elden":
        violations.append(f"Unexpected manifest board: {manifest.get('board')!r} (expected 'elden')")

    sums: dict[str, str] = {}
    for line in sums_path.read_text().splitlines():
        if not line.strip():
            continue
        m = re.fullmatch(r"([0-9a-f]{64})  (.+)", line)
        if not m:
            violations.append(f"Malformed line in {SUMS_NAME}: {line!r}")
            continue
        sums[m.group(2)] = m.group(1)

    expected_sum_files = {MANIFEST_NAME, *ARCHIVE_NAMES.values()}
    if set(sums) != expected_sum_files:
        violations.append(f"{SUMS_NAME} file set mismatch: got {sorted(sums)}, expected {sorted(expected_sum_files)}")

    for name, want in sums.items():
        p = dist / name
        if not p.is_file():
            violations.append(f"Missing file listed in {SUMS_NAME}: {name}")
        elif sha256_file(p) != want:
            violations.append(f"SHA-256 mismatch for {name}")

    archives = manifest.get("archives", {})
    if set(archives) != set(ARCHIVE_NAMES):
        violations.append(f"Manifest archives mismatch: got {sorted(archives)}, expected {sorted(ARCHIVE_NAMES)}")
    for role, filename in ARCHIVE_NAMES.items():
        entry = archives.get(role, {})
        p = dist / filename
        if entry.get("filename") != filename:
            violations.append(f"Manifest role {role} filename mismatch: {entry.get('filename')!r}")
        if p.is_file():
            if entry.get("sha256") != sha256_file(p) or entry.get("bytes") != p.stat().st_size:
                violations.append(f"Manifest digest/size mismatch for {filename}")

    if violations:
        return violations

    banned_mods = set(cfg.get("modules", {}).get("banned_module_names", []))
    require_aw = bool(manifest.get("require_elden_aw88461", False))

    saw_kernel = False
    saw_aw88461 = False
    saw_wcn_helper = False
    saw_rotated = False
    saw_fd = False
    saw_hw_dtb = False
    saw_shim = False
    saw_unixnu = False
    saw_turnip = False

    with tempfile.TemporaryDirectory(prefix=".verify-elden-prebuilt-") as tmp:
        tmp_dir = Path(tmp)
        for role, filename in ARCHIVE_NAMES.items():
            tar_path = tmp_dir / f"{role}.tar"
            _zstd_decompress(dist / filename, tar_path)
            with tarfile.open(tar_path, "r") as tar:
                for member in tar.getmembers():
                    rel = PurePosixPath(member.name)
                    if rel.is_absolute() or ".." in rel.parts or not rel.parts:
                        violations.append(f"{filename}: unsafe member path {member.name!r}")
                        continue
                    if member.isdev() or member.isfifo() or member.islnk():
                        violations.append(f"{filename}: forbidden entry type {member.name!r}")
                        continue
                    if member.issym():
                        link = PurePosixPath(member.linkname)
                        if link.is_absolute() or ".." in link.parts:
                            violations.append(f"{filename}: unsafe symlink {member.name!r} -> {member.linkname!r}")
                        continue
                    _check_forbidden_path(filename, member.name, violations)
                    if role == "kernel":
                        for bmod in banned_mods:
                            if f"/{bmod}/" in f"/{member.name}" or member.name.endswith(f"/{bmod}.json"):
                                violations.append(f"{filename}: banned OnePlus module {bmod!r} leaked ({member.name})")
                    if not member.isfile():
                        continue
                    fobj = tar.extractfile(member)
                    assert fobj is not None
                    if member.name == "builder/out/k27/kernel.macho":
                        saw_kernel = True
                        kdata = fobj.read()
                        _verify_clean_kernel_macho(kdata, violations)
                        if HOST_PATH_RE.search(kdata):
                            violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                    elif member.name == "native-kexts/ErhaiAudio/Aw88461.o":
                        saw_aw88461 = True
                        adata = fobj.read()
                        _verify_aw88461_object(adata, cfg, violations)
                        if HOST_PATH_RE.search(adata):
                            violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                    elif member.name == "wifi/install/usr/local/libexec/wcn7860-firmware":
                        saw_wcn_helper = True
                        wdata = fobj.read()
                        _verify_wcn7860_firmware_helper(wdata, cfg, violations)
                        if HOST_PATH_RE.search(wdata):
                            violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                    elif member.name == "boot-inputs/esp-shim.bin":
                        saw_shim = True
                        sdata = fobj.read()
                        _verify_elden_esp_shim(sdata, violations)
                        if HOST_PATH_RE.search(sdata):
                            violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                    elif member.name == "UniXNU.efi":
                        saw_unixnu = True
                        udata = fobj.read()
                        _verify_elden_unixnu_efi(udata, violations)
                        if HOST_PATH_RE.search(udata):
                            violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                    elif member.name == "boot-inputs/erhai-hw.dtb":
                        saw_hw_dtb = True
                        ddata = fobj.read()
                        _verify_elden_hw_dtb(ddata, violations)
                        if HOST_PATH_RE.search(ddata):
                            violations.append(f"{filename}:{member.name}: embeds build-host personal path")
                    else:
                        if member.name == "rotate/install/usr/local/libexec/sm8750-rotated":
                            saw_rotated = True
                        elif member.name == "erhai-esp.fd":
                            saw_fd = True
                        elif member.name == "graphics/TurnipMetal.bundle/Contents/MacOS/TurnipMetal":
                            saw_turnip = True
                        _scan_stream_for_host_paths(filename, member.name, fobj, violations)

    if not saw_fd:
        violations.append("boot archive missing erhai-esp.fd")
    if not saw_unixnu:
        violations.append("boot archive missing UniXNU.efi")
    if not saw_hw_dtb:
        violations.append("boot archive missing boot-inputs/erhai-hw.dtb")
    if not saw_shim:
        violations.append("boot archive missing boot-inputs/esp-shim.bin")
    if not saw_kernel:
        violations.append("kernel archive missing builder/out/k27/kernel.macho")
    if require_aw and not saw_aw88461:
        violations.append("kernel archive missing native-kexts/ErhaiAudio/Aw88461.o for AW88461 profile")
    if not saw_turnip:
        violations.append("userland archive missing graphics/TurnipMetal.bundle/Contents/MacOS/TurnipMetal")
    if not saw_wcn_helper:
        violations.append("userland archive missing wifi/install/usr/local/libexec/wcn7860-firmware")
    if not saw_rotated:
        violations.append("userland archive missing rotate/install/usr/local/libexec/sm8750-rotated")

    return violations


def _safe_extract_tar(tar_path: Path, dest_root: Path) -> None:
    dest_root = Path(dest_root).resolve()
    dest_root.mkdir(parents=True, exist_ok=True)
    with tarfile.open(tar_path, "r") as tar:
        members = tar.getmembers()
        for member in members:
            rel = PurePosixPath(member.name)
            if rel.is_absolute() or ".." in rel.parts or not rel.parts:
                raise ValueError(f"Unsafe archive path: {member.name}")
            if member.isdev() or member.isfifo() or member.islnk():
                raise ValueError(f"Unsupported archive entry type: {member.name}")
            if member.issym():
                link = PurePosixPath(member.linkname)
                if link.is_absolute() or ".." in link.parts:
                    raise ValueError(f"Unsafe symlink in archive: {member.name} -> {member.linkname}")
                resolved = (dest_root / rel.parent / link).resolve()
                if not resolved.is_relative_to(dest_root):
                    raise ValueError(f"Symlink escapes extraction root: {member.name} -> {member.linkname}")
        for member in members:
            rel = PurePosixPath(member.name)
            parent = (dest_root / rel.parent).resolve()
            if not parent.is_relative_to(dest_root):
                raise ValueError(f"Extraction path escapes root: {member.name}")
            target = parent / rel.name
            if member.isdir():
                target.mkdir(parents=True, exist_ok=True)
            elif member.issym():
                target.parent.mkdir(parents=True, exist_ok=True)
                if target.is_symlink() or target.exists():
                    target.unlink()
                target.symlink_to(member.linkname)
            elif member.isfile():
                target.parent.mkdir(parents=True, exist_ok=True)
                if target.is_symlink() or target.exists():
                    target.unlink()
                with tar.extractfile(member) as src, target.open("wb") as dst:
                    assert src is not None
                    shutil.copyfileobj(src, dst)
                target.chmod(member.mode & 0o777)


def hydrate_prebuilt(dist: Path, out: Path, cfg: dict) -> dict:
    """Verify compliance + SHA-256sums, then safely extract all 3 archives into target $OUT."""
    violations = verify_prebuilt_dist(dist, cfg)
    if violations:
        raise ValueError("Refusing to hydrate non-compliant prebuilt dist:\n  - " + "\n  - ".join(violations))
    out = Path(out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out, prefix=".hydrate-") as tmp:
        tmp_dir = Path(tmp)
        for role, filename in ARCHIVE_NAMES.items():
            tar_path = tmp_dir / f"{role}.tar"
            _zstd_decompress(dist / filename, tar_path)
            _safe_extract_tar(tar_path, out)
    return json.loads((dist / MANIFEST_NAME).read_text())


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_pack = sub.add_parser("pack", help="Pack compliance-audited elden prebuilt archives from Linux $OUT")
    p_pack.add_argument("--repo", type=Path, required=True, help="Patched onepluspad-2pro-macos repo path")
    p_pack.add_argument("--out", type=Path, required=True, help="Linux builder $OUT directory")
    p_pack.add_argument("--dist", type=Path, required=True, help="Destination directory for .tar.zst + manifest + sums")
    p_pack.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    p_pack.add_argument("--profile", default=DEFAULT_PROFILE)

    p_ver = sub.add_parser("verify", help="Run full compliance + SHA-256 verification on a prebuilt dist directory")
    p_ver.add_argument("--dist", type=Path, required=True)
    p_ver.add_argument("--config", type=Path, default=DEFAULT_CONFIG)

    p_hyd = sub.add_parser("hydrate", help="Verify and extract prebuilt archives into an assembly output directory")
    p_hyd.add_argument("--dist", type=Path, required=True)
    p_hyd.add_argument("--out", type=Path, required=True)
    p_hyd.add_argument("--config", type=Path, default=DEFAULT_CONFIG)

    args = ap.parse_args()
    cfg = tomllib.loads(args.config.read_text())

    try:
        if args.cmd == "pack":
            man = pack_prebuilt(
                repo=args.repo,
                out=args.out,
                dist=args.dist,
                cfg=cfg,
                profile_name=args.profile,
            )
            total = sum(a["bytes"] for a in man["archives"].values())
            print(f"PASS ✅ Packed compliant elden prebuilt release ({total:,} B total, profile={man['profile']}):")
            for role, meta in man["archives"].items():
                print(f"  - {meta['filename']}: {meta['bytes']:,} B ({meta['members']} members, sha256={meta['sha256'][:12]}...)")
            return 0

        if args.cmd == "verify":
            violations = verify_prebuilt_dist(args.dist, cfg)
            if violations:
                print("FAIL ❌ Prebuilt compliance gate failed:", file=sys.stderr)
                for v in violations:
                    print(f"  - {v}", file=sys.stderr)
                return 1
            man = json.loads((args.dist / MANIFEST_NAME).read_text())
            print(f"PASS ✅ Verified compliant elden prebuilt dist ({args.dist}, profile={man['profile']})")
            return 0

        man = hydrate_prebuilt(args.dist, args.out, cfg)
        print(f"PASS ✅ Hydrated elden prebuilt dist -> {args.out} (profile={man['profile']})")
        return 0
    except Exception as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
