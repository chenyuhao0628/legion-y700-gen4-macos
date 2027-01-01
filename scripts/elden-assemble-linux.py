#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Zero-Docker / Zero-Xcode / Zero-KDK Linux Prebuilt Assembler for TB322FC (elden).

Assembles a complete, verify_release-passing BOOT.BIN, GKI v4 boot-elden-esp-raw.img, and
(optionally) full APFS disk.img natively on x86_64 Linux (native Linux, cloud Linux VM, or
WSL2 with nested KVM) using:
  1. Compliance-audited elden prebuilt archives (elden-prebuilt-{boot,kernel,userland}.tar.zst)
  2. User's 10 stock TB322FC firmware files extracted locally from their own tablet
  3. Apple CDN macOS 27.3 (26C62) IPSW members (fetched & decrypted via upstream fetch-inputs.py + liblzfse)
  4. Upstream Linux APFS builder (image/build_volumes.py + image/apfs_vm.py):
       - Default KVM mode: throwaway qemu-system-x86_64 guest with pinned Debian/Ubuntu guest kernel +
         apfs.ko (ZERO Docker, ZERO Xcode SDK, ZERO KDK, ZERO XNU/UEFI/TurnipMetal compilation).
         Pass --apfs-prebuilt-dir <dir> to reuse prebuilt apfs.ko/mkapfs/apfsck/macho-inventory.
       - Optional --apfs-local mode (root Linux host without /dev/kvm): uses host apfs.ko + mkapfs +
         apfsck directly via apfs_vm.Local (losetup + unshare).
  5. Host-compiled macho-inventory -> graphics.trustcache + apple.trustcache
  6. Pure-Python upstream collection.py + boot-build-kc.py + Pitfall #70 GKI v4 repack + verify_release.py

Preserves Route 1 locked-BL green boot (.096 / .063 / .073 / .259-.358 resign) and sda1..sda15 redlines.

Usage:
  # Full first-time Linux assembly from Release prebuilt archives (512GB=458472, 256GB=214415):
  python3 scripts/elden-assemble-linux.py \\
    --prebuilt /path/to/elden-prebuilt \\
    --upstream /path/to/patched-onepluspad-2pro-macos \\
    --fw-dir /path/to/my-10-tb322fc-fw \\
    --work /tmp/elden-linux-work \\
    --disk-size-mib 458472

  # Fast update / BOOT.BIN + project.img rebuild against an existing disk.img:
  python3 scripts/elden-assemble-linux.py \\
    --prebuilt /path/to/elden-prebuilt \\
    --upstream /path/to/patched-onepluspad-2pro-macos \\
    --fw-dir /path/to/my-10-tb322fc-fw \\
    --work /tmp/elden-linux-work \\
    --existing-disk /path/to/disk.img \\
    --existing-root-inventory /path/to/root-inventory.json
"""
from __future__ import annotations

import argparse
from contextlib import contextmanager
import ctypes
import ctypes.util
import datetime
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import struct
import subprocess
import sys
import tomllib

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
DEFAULT_CONFIG = REPO_ROOT / "config/elden_config.toml"
DEFAULT_PROFILE = "gpu_touch_wifi_usb_v017_dpuflip"
MIB = 1 << 20


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with Path(path).open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    if not spec or not spec.loader:
        raise RuntimeError(f"Failed to load module {name} from {path}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def _has_liblzfse() -> bool:
    for cand in (ctypes.util.find_library("lzfse"), "liblzfse.so.1", "liblzfse.so"):
        if not cand:
            continue
        try:
            ctypes.CDLL(cand)
            return True
        except OSError:
            continue
    return False


def _has_cryptography() -> bool:
    try:
        import cryptography.hazmat.primitives.ciphers.aead  # noqa: F401
        return True
    except Exception:
        return False


def check_linux_host_prerequisites(
    *,
    apfs_local: bool = False,
    apfs_prebuilt_dir: Path | None = None,
    apfs_ko: Path | None = None,
    apfs_bin_dir: Path | None = None,
    need_lzfse: bool = True,
    platform_name: str | None = None,
) -> list[str]:
    """Return a list of missing Linux host prerequisites with actionable apt hints."""
    plat = platform_name if platform_name is not None else sys.platform
    issues: list[str] = []
    apt_pkgs: list[str] = []

    if not plat.startswith("linux"):
        issues.append(
            f"scripts/elden-assemble-linux.py runs on Linux (got platform={plat!r}; "
            "on macOS use scripts/elden-assemble-macos.py instead)."
        )
        return issues

    if not shutil.which("zstd"):
        issues.append("Missing 'zstd' binary (needed to decompress elden-prebuilt-*.tar.zst).")
        apt_pkgs.append("zstd")

    if need_lzfse and not _has_liblzfse():
        issues.append("Missing shared library 'liblzfse.so.1' (needed for Apple IPSW/KernelCache LZFSE decode).")
        apt_pkgs.append("liblzfse1")

    if need_lzfse and not _has_cryptography():
        issues.append("Missing Python package 'cryptography' (needed for Apple AEA decryption).")
        apt_pkgs.append("python3-cryptography")

    if apfs_local:
        if os.geteuid() != 0:
            issues.append("--apfs-local requires root privileges (run with sudo) for insmod/losetup/unshare.")
        for tool in ("losetup", "unshare"):
            if not shutil.which(tool):
                issues.append(f"--apfs-local requires '{tool}' in PATH.")
                apt_pkgs.append("util-linux")
        if apfs_ko is None or not Path(apfs_ko).is_file():
            issues.append("--apfs-local requires --apfs-ko <path/to/apfs.ko>.")
        if apfs_bin_dir is None or not (Path(apfs_bin_dir) / "mkapfs").is_file() or not (Path(apfs_bin_dir) / "apfsck").is_file():
            issues.append("--apfs-local requires --apfs-bin-dir <dir> containing mkapfs and apfsck.")
    else:
        if not shutil.which("qemu-system-x86_64"):
            issues.append("Missing 'qemu-system-x86_64' (KVM APFS guest helper).")
            apt_pkgs.append("qemu-system-x86")
        if not shutil.which("busybox"):
            issues.append("Missing 'busybox' (KVM APFS guest initramfs shell).")
            apt_pkgs.append("busybox-static")
        if not shutil.which("cpio"):
            issues.append("Missing 'cpio' (needed to build the KVM APFS guest initramfs).")
            apt_pkgs.append("cpio")
        kvm = Path("/dev/kvm")
        if not kvm.exists() or not os.access(kvm, os.R_OK | os.W_OK):
            issues.append(
                "Missing read/write access to /dev/kvm (enable virtualization / add user to 'kvm' group, "
                "or use --apfs-local with a host apfs.ko)."
            )
        if apfs_prebuilt_dir is None:
            for tool, pkg in (("gcc", "build-essential"), ("make", "build-essential"), ("git", "git")):
                if not shutil.which(tool):
                    issues.append(f"Missing '{tool}' (needed to compile pinned apfsprogs/apfs.ko/macho-inventory without --apfs-prebuilt-dir).")
                    apt_pkgs.append(pkg)
        else:
            meta = Path(apfs_prebuilt_dir) / "host-tools.json"
            if not meta.is_file():
                issues.append(f"--apfs-prebuilt-dir is missing host-tools.json: {apfs_prebuilt_dir}")

    has_prebuilt_scanner = (
        apfs_prebuilt_dir is not None and (Path(apfs_prebuilt_dir) / "macho-inventory").is_file()
    ) or (
        apfs_bin_dir is not None and (Path(apfs_bin_dir) / "macho-inventory").is_file()
    )
    if not has_prebuilt_scanner and not (shutil.which("gcc") or shutil.which("clang")):
        issues.append("Missing 'gcc' or 'clang' to compile image/macho_inventory.c.")
        apt_pkgs.append("build-essential")

    if apt_pkgs:
        uniq = sorted(set(apt_pkgs))
        issues.append(f"Install missing Ubuntu/Debian packages: sudo apt update && sudo apt install -y {' '.join(uniq)}")
    return issues


def decode_lzfse_linux(payload: bytes) -> bytes:
    """Decode LZFSE payload via liblzfse.so.1 on Linux."""
    lib_name = ctypes.util.find_library("lzfse") or "liblzfse.so.1"
    lib = ctypes.CDLL(lib_name)
    lib.lzfse_decode_scratch_size.restype = ctypes.c_size_t
    lib.lzfse_decode_buffer.argtypes = [
        ctypes.c_char_p,
        ctypes.c_size_t,
        ctypes.c_char_p,
        ctypes.c_size_t,
        ctypes.c_void_p,
    ]
    lib.lzfse_decode_buffer.restype = ctypes.c_size_t
    scratch = ctypes.create_string_buffer(lib.lzfse_decode_scratch_size())
    cap = max(len(payload) * 4, 64 << 20)
    while cap <= 512 << 20:
        out = ctypes.create_string_buffer(cap)
        n = lib.lzfse_decode_buffer(out, cap, payload, len(payload), scratch)
        if 0 < n < cap:
            return out.raw[:n]
        cap *= 2
    raise RuntimeError("liblzfse decode failed or exceeded 512 MiB")


def decompress_im4p_kernelcache_linux(im4p_path: Path, out_bin: Path, expected_sha256: str) -> Path:
    """Decompress IM4P LZFSE kernelcache -> arm64e MH_FILESET Mach-O on Linux via liblzfse."""
    if out_bin.is_file() and sha256_file(out_bin) == expected_sha256:
        return out_bin
    raw = im4p_path.read_bytes()

    def der(buf: bytes, at: int) -> tuple[int, int, int]:
        tag, length = buf[at], buf[at + 1]
        at += 2
        if length & 0x80:
            cnt = length & 0x7F
            length = int.from_bytes(buf[at : at + cnt], "big")
            at += cnt
        return tag, at, length

    tag, start, length = der(raw, 0)
    if tag != 0x30:
        raise ValueError(f"{im4p_path}: not a DER IM4P")
    at, items = start, []
    while at < start + length:
        _, body, sz = der(raw, at)
        items.append(raw[body : body + sz])
        at = body + sz
    if len(items) < 4 or items[0] != b"IM4P":
        raise ValueError(f"{im4p_path}: missing IM4P magic")

    data = decode_lzfse_linux(items[3])
    if data[:4] == b"\xca\xfe\xba\xbe":
        count = struct.unpack(">I", data[4:8])[0]
        slices = [struct.unpack(">5I", data[8 + 20 * i : 28 + 20 * i]) for i in range(count)]
        arm64 = [s for s in slices if s[0] == 0x0100000C]
        if len(arm64) != 1:
            raise ValueError(f"{im4p_path}: expected 1 arm64 slice, found {len(arm64)}")
        data = data[arm64[0][2] : arm64[0][2] + arm64[0][3]]
    if data[:4] != b"\xcf\xfa\xed\xfe":
        raise ValueError(f"{im4p_path}: decompressed payload is not 64-bit Mach-O")
    got = hashlib.sha256(data).hexdigest()
    if got != expected_sha256:
        raise ValueError(f"Decompressed kernelcache SHA-256 mismatch: got {got}, expected {expected_sha256}")
    out_bin.parent.mkdir(parents=True, exist_ok=True)
    out_bin.write_bytes(data)
    return out_bin


def compile_host_macho_inventory(
    upstream: Path,
    work: Path,
    *,
    prebuilt_dir: Path | None = None,
    bin_dir: Path | None = None,
) -> Path:
    """Resolve prebuilt macho-inventory or compile image/macho_inventory.c natively on Linux (zero Docker)."""
    src = upstream / "image/macho_inventory.c"
    if not src.is_file():
        raise FileNotFoundError(f"Missing macho_inventory.c: {src}")
    src_sha = sha256_file(src)

    if prebuilt_dir is not None:
        meta_p = prebuilt_dir / "host-tools.json"
        cand = prebuilt_dir / "macho-inventory"
        if meta_p.is_file() and cand.is_file():
            meta = json.loads(meta_p.read_text(encoding="utf-8"))
            if meta.get("macho_inventory_sha256") == src_sha and sha256_file(cand) == meta.get("files", {}).get("macho-inventory"):
                return cand
    if bin_dir is not None and (bin_dir / "macho-inventory").is_file():
        return bin_dir / "macho-inventory"

    out_bin = work / "macho-inventory-linux"
    stamp = work / "macho-inventory-linux.sha256"
    if out_bin.is_file() and stamp.is_file() and stamp.read_text().strip() == src_sha:
        return out_bin

    cc = shutil.which("gcc") or shutil.which("clang")
    if not cc:
        raise RuntimeError("Missing 'gcc' or 'clang' to compile image/macho_inventory.c")
    # Prefer static binary for zero-dependency KVM guest initramfs; fall back to dynamic (apfs_vm._binaries bundles shared libs).
    res = subprocess.run([cc, "-O2", "-static", str(src), "-o", str(out_bin)], capture_output=True, text=True)
    if res.returncode != 0:
        subprocess.run([cc, "-O2", str(src), "-o", str(out_bin)], check=True)
    stamp.write_text(src_sha + "\n")
    return out_bin


def order_modules_for_elden(mods: list[str], repo_root: Path = REPO_ROOT) -> list[str]:
    """Order linked kext modules using boards/elden/modules.toml (Sm8750Thermal before NativeUfs)."""
    ordered = list(mods)
    modules_toml = repo_root / "boards/elden/modules.toml"
    if modules_toml.is_file():
        mod_order = {m: i for i, m in enumerate(tomllib.loads(modules_toml.read_text(encoding="utf-8")).get("modules", []))}
        ordered.sort(key=lambda m: mod_order.get(m, len(mod_order)))
    elif "Sm8750Thermal" in ordered and "NativeUfs" in ordered:
        ti, ui = ordered.index("Sm8750Thermal"), ordered.index("NativeUfs")
        if ti > ui:
            ordered.pop(ti)
            ordered.insert(ui, "Sm8750Thermal")
    return ordered


@contextmanager
def guest_safe_scanner_context(apfs_vm_mod, scanner: Path):
    """Map macho-inventory to /usr/bin/macho-inventory inside KVM guest if host path lies under /tmp (mounted tmpfs in guest)."""
    scanner_str = str(scanner)
    masked_prefixes = ("/tmp/", "/dev/", "/proc/", "/sys/", "/m/")
    if not scanner_str.startswith(masked_prefixes):
        yield
        return

    guest_bin = "/usr/bin/macho-inventory"
    orig_job = apfs_vm_mod.job

    def wrapped_job(tools, name, script, disks, log, *jargs, **jkwargs):
        if name == "macho-inventory" and not isinstance(tools, apfs_vm_mod.Local):
            script = script.replace(apfs_vm_mod.q(scanner), apfs_vm_mod.q(guest_bin))
            script = script.replace(scanner_str, guest_bin)
            bins = dict(jkwargs.get("binaries") or {})
            bins[guest_bin] = scanner
            jkwargs["binaries"] = bins
        return orig_job(tools, name, script, disks, log, *jargs, **jkwargs)

    apfs_vm_mod.job = wrapped_job
    try:
        yield
    finally:
        apfs_vm_mod.job = orig_job


def create_linux_apfs_tools(
    *,
    upstream: Path,
    apfs_vm_mod,
    vol_work: Path,
    apfs_inputs: Path,
    apfs_prebuilt_dir: Path | None,
    apfs_local: bool,
    apfs_ko: Path | None,
    apfs_bin_dir: Path | None,
):
    """Instantiate upstream apfs_vm Tools (KVM guest) or Local (root host) without requiring Docker."""
    if apfs_local:
        assert apfs_ko is not None and apfs_bin_dir is not None
        return apfs_vm_mod.Local(vol_work, str(apfs_ko.resolve()), str(apfs_bin_dir.resolve()))

    tools_lock = tomllib.loads((upstream / "pins/image-tools.lock.toml").read_text(encoding="utf-8"))
    if apfs_prebuilt_dir is not None:
        os.environ["APFS_PREBUILT_DIR"] = str(apfs_prebuilt_dir.resolve())
    for name in ("apfsprogs", "linux-apfs-rw"):
        pin = tools_lock[name]
        archive = apfs_inputs / f"{name}-{pin['commit'][:8]}.tar.gz"
        if archive.is_file():
            os.environ[pin["archive_env"]] = str(archive)

    volumes_mod = runpy.run_path(str(upstream / "tools/build-support/volumes.py"))
    need_headers = apfs_prebuilt_dir is None
    guest_root = volumes_mod["prepare_guest"](vol_work, apfs_inputs, tools_lock["guest"], need_headers=need_headers)
    os.environ["APFS_GUEST_ROOT"] = str(guest_root)
    return apfs_vm_mod.Tools(vol_work)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--prebuilt", type=Path, required=True, help="Directory with elden-prebuilt-*.tar.zst + PREBUILT-SHA256SUMS")
    ap.add_argument("--upstream", type=Path, required=True, help="Patched onepluspad-2pro-macos v0.17.0 checkout")
    ap.add_argument("--fw-dir", type=Path, required=True, help="Directory containing user's 10 local TB322FC stock firmware files")
    ap.add_argument("--vendor-dir", type=Path, default=None, help="Optional extracted TB322FC vendor_a root (or vendor_a/etc/sensors) to auto-build release/erhai-sensors.pack")
    ap.add_argument("--persist-dir", type=Path, default=None, help="Optional extracted TB322FC persist (sda6) root for factory IMU calibration in erhai-sensors.pack")
    ap.add_argument("--sensors-pack", type=Path, default=None, help="Optional pre-built erhai-sensors.pack to validate and copy into <release>/erhai-sensors.pack")
    ap.add_argument("--work", type=Path, required=True, help="Working directory outside the git repo")
    ap.add_argument("--out-release", type=Path, help="Output directory for BOOT.BIN + boot-elden-esp-raw.img (default: <work>/release)")
    ap.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    ap.add_argument("--profile", default=DEFAULT_PROFILE)
    ap.add_argument("--no-docker", action="store_true", help="Use stock EFI and kernel and omit Docker on fresh installs")
    ap.add_argument("--disk-size-mib", type=int, default=458472, help="Target macOS disk size in MiB reserving UniXNU store header+bitmap (512GB=458472, 256GB=214415)")
    ap.add_argument("--recipe", type=Path, help="Optional custom account/locale recipe.toml (see templates/recipe.example.toml)")
    ap.add_argument("--user", default=None, help="Custom local macOS admin username (overrides default 'erhai'; pair with --password)")
    ap.add_argument("--password", default=None, help="Custom local macOS admin password (overrides upstream default)")
    ap.add_argument("--no-auto-login", action="store_true", help="Disable auto-login so macOS stops at the login screen on cold boot")
    ap.add_argument("--language", default=None, help="Optional macOS system language (e.g. zh-Hans, en)")
    ap.add_argument("--locale", default=None, help="Optional macOS locale (e.g. zh_CN, en_US)")
    ap.add_argument("--time-zone", default=None, help="Optional macOS time zone (e.g. Asia/Shanghai, UTC)")
    ap.add_argument(
        "--clean-setup",
        action="store_true",
        help=(
            "Experimental / NOT WORKING on macOS 27.3 (26C62, Issue #31): boots into Setup Assistant without a pre-seeded "
            "user, which currently blocks at 'Manually Reformatted Disk Detected' (only Shut Down / Erase & Restore). "
            "Use --user / --password (skip_setup=true) instead."
        ),
    )
    ap.add_argument(
        "--initial-rotation",
        type=int,
        choices=(0, 90, 180, 270),
        default=None,
        help="Optional one-shot first-login display orientation (e.g. 90 or 270 for initial landscape; omitted by default, never locks auto-rotation)",
    )
    ap.add_argument("--apple-cache", type=Path, help="Cache directory for downloaded Apple IPSW members (default: <work>/apple-cache)")
    ap.add_argument("--apfs-inputs", type=Path, help="Optional offline cache for guest kernel .debs and apfsprogs/linux-apfs-rw archives (default: <work>/apfs-inputs)")
    ap.add_argument("--apfs-prebuilt-dir", type=Path, help="Optional directory containing prebuilt host-tools.json, apfs-*.ko, mkapfs, apfsck, macho-inventory")
    ap.add_argument("--apfs-local", action="store_true", help="Use host Linux apfs.ko + losetup + unshare instead of KVM (requires sudo + --apfs-ko + --apfs-bin-dir)")
    ap.add_argument("--apfs-ko", type=Path, help="Host apfs.ko path (for --apfs-local)")
    ap.add_argument("--apfs-bin-dir", type=Path, help="Directory with host mkapfs/apfsck/[macho-inventory] (for --apfs-local)")
    ap.add_argument("--existing-disk", type=Path, help="Reuse an existing disk.img (skips full APFS system disk creation)")
    ap.add_argument("--existing-root-inventory", type=Path, help="Reuse root-inventory.json for --existing-disk")
    ap.add_argument("--trust-external-root-inventory", action="store_true", help="Allow reusing a root-inventory.json generated on another host or path")
    ap.add_argument("--existing-apple-trustcache", type=Path, help="Reuse prebuilt apple.trustcache instead of fetching Apple trustcaches")
    ap.add_argument("--existing-desktop-collection", type=Path, help="Reuse decompressed desktop_collection.bin")
    ap.add_argument("--wifi-country", default=None, help="Optional 2-letter Wi-Fi country code override (e.g. CN, US, JP)")
    ap.add_argument("--gpu-ws-reserve-mib", type=int, default=None, help="Optional GPU WindowServer reserve MiB (0..4096; e.g. 1024 on 12 GB RAM)")
    ap.add_argument("--audio-atten", type=int, default=None, help="Optional AW88461 hardware attenuation (53..255 with HAGC RMS, 107..255 legacy open-loop; higher = quieter)")
    ap.add_argument("--strict-firmware-pins", action="store_true", help="Require exact registered SHA-256 pins (disable unlisted Lenovo PIL cert-chain auto-accept)")
    ap.add_argument("--verbose-boot", action="store_true")
    ap.add_argument("--skip-verify", action="store_true", help="Skip final scripts/verify_release.py check")
    ap.add_argument("--dry-run", action="store_true", help="Run host prerequisite, compliance, and firmware checks without writing images")
    args = ap.parse_args(argv)

    need_lzfse = not (args.existing_disk and args.existing_desktop_collection and args.existing_apple_trustcache)
    host_issues = check_linux_host_prerequisites(
        apfs_local=args.apfs_local,
        apfs_prebuilt_dir=args.apfs_prebuilt_dir,
        apfs_ko=args.apfs_ko,
        apfs_bin_dir=args.apfs_bin_dir,
        need_lzfse=need_lzfse,
    )
    if host_issues:
        print("FAIL ❌ Linux host prerequisite check failed:", file=sys.stderr)
        for item in host_issues:
            print(f"  - {item}", file=sys.stderr)
        return 1

    cfg = tomllib.loads(args.config.resolve().read_text(encoding="utf-8"))
    upstream = args.upstream.resolve()
    work = args.work.resolve()
    release_dir = (args.out_release or (work / "release")).resolve()
    apple_cache = (args.apple_cache or (work / "apple-cache")).resolve()
    apfs_inputs = (args.apfs_inputs or (work / "apfs-inputs")).resolve()

    if not (upstream / "tools/build-support/collection.py").is_file():
        print(f"FAIL: --upstream does not look like onepluspad-2pro-macos: {upstream}", file=sys.stderr)
        return 1

    # Load shared pure-Python compliance, firmware, recipe & boot-args helpers from sibling scripts
    prebuilt_mod = load_module("elden_pack_prebuilt", SCRIPT_DIR / "builder/elden-pack-prebuilt.py")
    shared_asm = load_module("elden_assemble_macos", SCRIPT_DIR / "elden-assemble-macos.py")

    # 1. Verify prebuilt archives compliance + SHA-256 & 10 local TB322FC firmware files
    print("==> [1/7] Auditing prebuilt archives & 10 local TB322FC stock firmware files...")
    violations = prebuilt_mod.verify_prebuilt_dist(args.prebuilt, cfg, for_install=True)
    if violations:
        print("FAIL ❌ Prebuilt compliance gate failed:", file=sys.stderr)
        for v in violations:
            print(f"  - {v}", file=sys.stderr)
        return 1
    verified_fw = shared_asm.locate_and_verify_firmware(args.fw_dir, upstream, cfg, strict_pins=args.strict_firmware_pins)
    boot_args, mods, allow_aw, hidpi_portrait = shared_asm.compute_boot_args(
        cfg,
        args.profile,
        args.verbose_boot,
        wifi_country=args.wifi_country,
        gpu_ws_reserve_mib=args.gpu_ws_reserve_mib,
        audio_atten=args.audio_atten,
    )
    mods = order_modules_for_elden(mods, REPO_ROOT)
    print(f"    PASS: prebuilt compliant, {len(verified_fw)} firmware pins verified, profile={args.profile} ({len(mods)} modules)")

    _, resolved_settings = shared_asm.resolve_account_settings(
        args.recipe,
        user=args.user,
        password=args.password,
        clean_setup=args.clean_setup,
        no_auto_login=args.no_auto_login,
        language=args.language,
        locale=args.locale,
        time_zone=args.time_zone,
    )
    initial_rotation = shared_asm.resolve_initial_rotation(args.recipe, args.initial_rotation)
    if initial_rotation is not None:
        print(f"    INITIAL ROTATION: one-shot {initial_rotation}° on first login (auto-rotation stays unlocked)")
    if not resolved_settings.get("user") and resolved_settings.get("skip_setup") is False:
        print("    ACCOUNT MODE: clean native Setup Assistant (0 pre-seeded users; prepare a USB/BT keyboard for first-boot setup)")
    elif resolved_settings.get("user") == "erhai" and resolved_settings.get("password") == "yzddmr6":
        print("    ACCOUNT MODE: upstream default 'erhai' (recommend passing --user/--password, --recipe, or changing password in System Settings)")
    else:
        print(f"    ACCOUNT MODE: custom local user '{resolved_settings.get('user')}' (auto_login={bool(resolved_settings.get('auto_login'))})")

    if args.dry_run:
        sp_path, sp_info = shared_asm.prepare_sensor_pack_for_release(
            fw_dir=args.fw_dir,
            vendor_dir=args.vendor_dir,
            persist_dir=args.persist_dir,
            sensors_pack=args.sensors_pack,
            release_dir=release_dir,
            dry_run=True,
        )
        if sp_path is not None and sp_info is not None:
            print(f"    SENSORS PACK: ready (vendor={sp_info.get('vendor_sensors_root', sp_path)}, persist_cal={bool(sp_info.get('has_registry'))})")
        else:
            print("    SENSORS PACK: not provided (for fresh installs, pass --vendor-dir <vendor_a> [--persist-dir <persist>] for auto-rotation & ALS)")
        mode_desc = "apfs-local" if args.apfs_local else ("kvm+prebuilt-apfs" if args.apfs_prebuilt_dir else "kvm+auto-apfs")
        print(f"DRY-RUN PASS ✅ All prebuilt archives, firmware pins, and Linux ({mode_desc}) prerequisites verified.")
        return 0

    work.mkdir(parents=True, exist_ok=True)
    release_dir.mkdir(parents=True, exist_ok=True)
    apfs_inputs.mkdir(parents=True, exist_ok=True)
    sensors_pack_out, sensors_pack_info = shared_asm.prepare_sensor_pack_for_release(
        fw_dir=args.fw_dir,
        vendor_dir=args.vendor_dir,
        persist_dir=args.persist_dir,
        sensors_pack=args.sensors_pack,
        release_dir=release_dir,
        dry_run=False,
    )
    if sensors_pack_out is not None and sensors_pack_info is not None:
        print(
            f"    SENSORS PACK: staged {sensors_pack_out} ({sensors_pack_info['size_bytes']:,} B, "
            f"{sensors_pack_info['file_count']} files, registry={sensors_pack_info['registry_file_count']})"
        )
    else:
        print(
            "    [WARN] Pitfall #82: No sensor config found (--vendor-dir / --sensors-pack not provided); "
            "fresh installs need EFI/DARWIN/erhai-sensors.pack for auto-rotation & ALS.",
            file=sys.stderr,
        )
    hydrated_out = work / "out"
    print("==> [2/7] Hydrating verified prebuilt archives...")
    prebuilt_manifest = prebuilt_mod.hydrate_prebuilt(args.prebuilt, hydrated_out, cfg)
    boot_args = shared_asm.reconcile_boot_args_for_hydrated_audio(
        boot_args, hydrated_out, allow_aw=allow_aw, explicit_audio_atten=args.audio_atten
    )
    elden_docker = prebuilt_mod.elden_docker
    docker = elden_docker.activate(cfg, hydrated_out, args.profile, mods,
                                   fresh=not args.existing_disk, disabled=args.no_docker)
    rev_short = (prebuilt_manifest.get("upstream_commit") or "")[:12]
    if rev_short and not os.environ.get("PROJECT_REVISION"):
        os.environ["PROJECT_REVISION"] = rev_short

    # Ensure upstream board.py resolves TB322FC (elden)
    os.environ["ERHAI_BOARD"] = "elden"
    os.environ["ELDEN_HIDPI_PORTRAIT"] = "1" if hidpi_portrait else "0"
    sys.path.insert(0, str(upstream / "image"))
    apfs_vm_mod = load_module("apfs_vm", upstream / "image/apfs_vm.py")
    build_volumes_mod = load_module("build_volumes", upstream / "image/build_volumes.py")
    sysdisk_mod = load_module("system_disk", upstream / "image/system_disk.py")
    packed_mod = load_module("packed_ramdisk", upstream / "image/packed_ramdisk.py")
    trust_mod = load_module("trust_gate", upstream / "image/trust_gate.py")
    apple_trust_mod = load_module("apple_trust", upstream / "image/apple_trust.py")

    # 3. Prepare Apple 27.3 (26C62) inputs (KernelCache, apple.trustcache, and OS/Cryptex if building disk.img)
    print("==> [3/7] Preparing Apple 27.3 (26C62) inputs on Linux...")
    kbuild_pin = tomllib.loads((upstream / "pins/kernel-build.lock.toml").read_text(encoding="utf-8"))
    dc_pin = kbuild_pin["desktop_collection"]
    dc_dst = hydrated_out / "driver-inputs/desktop_collection.bin"
    dc_dst.parent.mkdir(parents=True, exist_ok=True)

    if args.existing_desktop_collection:
        if sha256_file(args.existing_desktop_collection) != dc_pin["sha256"]:
            raise ValueError(f"--existing-desktop-collection SHA-256 mismatch (expected {dc_pin['sha256']})")
        if not dc_dst.is_file() or sha256_file(dc_dst) != dc_pin["sha256"]:
            shutil.copyfile(args.existing_desktop_collection, dc_dst)
    elif not dc_dst.is_file() or sha256_file(dc_dst) != dc_pin["sha256"]:
        apple_lock = tomllib.loads((upstream / "pins/apple.lock.toml").read_text(encoding="utf-8"))
        kc_member = next(m for m in apple_lock["member"] if m["file"] == dc_pin["member"] and m["source"] == dc_pin["build"])
        fetched, _ = shared_asm.ensure_apple_inputs(upstream, apple_cache, {kc_member["component"]})
        decompress_im4p_kernelcache_linux(fetched[kc_member["component"]], dc_dst, dc_pin["sha256"])

    vol_work = work / "volumes"
    vol_work.mkdir(parents=True, exist_ok=True)
    apple_tc_path = vol_work / "apple.trustcache"
    if args.existing_apple_trustcache:
        shutil.copyfile(args.existing_apple_trustcache, apple_tc_path)
    elif not apple_tc_path.is_file():
        tc_comps = {"StaticTrustCache", "Cryptex1,SystemTrustCache", "Cryptex1,AppTrustCache"}
        _, ver = shared_asm.ensure_apple_inputs(upstream, apple_cache, tc_comps)
        apple_lock = tomllib.loads((upstream / "pins/apple.lock.toml").read_text(encoding="utf-8"))
        ver_members = [m for m in apple_lock["member"] if m["source"] == ver]
        apple_tc_path.write_bytes(apple_trust_mod.apple_bundle(apple_cache / ver, ver_members))

    # 4. Build elden recipe + Linux APFS volumes (disk.img + project.img + scratch-project.img)
    print("==> [4/7] Building elden recipe & Linux APFS volumes (zero Docker/Xcode/KDK)...")
    settings, recipe_files, project_mounts = shared_asm.build_elden_recipe_files(
        upstream=upstream,
        hydrated_out=hydrated_out,
        verified_fw=verified_fw,
        work=vol_work,
        hidpi_portrait=hidpi_portrait,
        user_recipe=args.recipe,
        account_settings=resolved_settings,
        initial_rotation=initial_rotation,
    )
    if docker:
        elden_docker.append_data(recipe_files, hydrated_out)
    recipe_dict = {
        "base": vol_work,
        "settings": settings,
        "file": recipe_files,
        "project_mounts": project_mounts,
    }
    apfs_tools = create_linux_apfs_tools(
        upstream=upstream,
        apfs_vm_mod=apfs_vm_mod,
        vol_work=vol_work,
        apfs_inputs=apfs_inputs,
        apfs_prebuilt_dir=args.apfs_prebuilt_dir,
        apfs_local=args.apfs_local,
        apfs_ko=args.apfs_ko,
        apfs_bin_dir=args.apfs_bin_dir,
    )

    if args.existing_disk:
        disk_img = args.existing_disk.resolve()
        disk_json = vol_work / "disk.json"
        scratch_disk = vol_work / "scratch-disk.img"
        layout = sysdisk_mod.volumes(disk_img, apfs_tools.mkapfs())
        layout["size_mib"] = disk_img.stat().st_size // MIB
        disk_json.write_text(json.dumps(layout, indent=2) + "\n", encoding="utf-8")
        sysdisk_mod.empty_seed(scratch_disk, disk_img.stat().st_size)
    else:
        os_files, _ = shared_asm.ensure_apple_inputs(upstream, apple_cache, {"OS", "Cryptex1,SystemOS", "Cryptex1,AppOS"})
        disk_img = vol_work / "disk.img"
        disk_json = vol_work / "disk.json"
        scratch_disk = vol_work / "scratch-disk.img"
        for p in (disk_img, disk_json, scratch_disk):
            p.unlink(missing_ok=True)
        disk_tmp = vol_work / "disk-tmp"
        if disk_tmp.exists():
            shutil.rmtree(disk_tmp)
        disk_tmp.mkdir(parents=True, exist_ok=True)
        layout = build_volumes_mod.system(
            apfs_tools,
            disk_img,
            args.disk_size_mib * MIB,
            os_files.__getitem__,
            recipe_dict,
            False,
            tmp=disk_tmp,
        )
        layout["size_mib"] = args.disk_size_mib
        disk_json.write_text(json.dumps(layout, indent=2) + "\n", encoding="utf-8")
        sysdisk_mod.empty_seed(scratch_disk, args.disk_size_mib * MIB)
        apfsck_work = vol_work / "apfsck-work"
        apfsck_work.mkdir(parents=True, exist_ok=True)
        build_volumes_mod.check(apfs_tools, disk_img, layout, apfsck_work)

    proj_tmp = vol_work / "proj-tmp"
    if proj_tmp.exists():
        shutil.rmtree(proj_tmp)
    proj_tmp.mkdir(parents=True, exist_ok=True)
    proj_img = vol_work / "project.img"
    scratch_proj = vol_work / "scratch-project.img"
    for p in (proj_img, scratch_proj):
        p.unlink(missing_ok=True)
    proj_size_mib = max(256, int(build_volumes_mod.project_size_mib(recipe_dict)))
    build_volumes_mod.empty(proj_img, proj_size_mib * MIB)
    apfs_vm_mod.run([apfs_tools.mkapfs(), "-L", "Project", "-u", build_volumes_mod.UUID["Project"], proj_img])
    build_volumes_mod.project(apfs_tools, proj_img, proj_tmp, recipe_dict)
    packed_mod.pack(proj_img, scratch_proj)

    # 5. Linux Mach-O inventory + graphics.trustcache
    print("==> [5/7] Scanning APFS volumes with macho-inventory & building graphics.trustcache...")
    scanner = compile_host_macho_inventory(
        upstream,
        work,
        prebuilt_dir=args.apfs_prebuilt_dir,
        bin_dir=args.apfs_bin_dir,
    )
    root_inv_for_scan: Path | None = None
    if args.existing_root_inventory:
        src_root_inv = json.loads(args.existing_root_inventory.read_text(encoding="utf-8"))
        if not args.trust_external_root_inventory and not trust_mod.root_matches(src_root_inv, disk_img):
            raise ValueError(
                f"Root image {disk_img} stat differs from {args.existing_root_inventory}. "
                "Omit --existing-root-inventory to re-scan locally, or pass --trust-external-root-inventory."
            )
        rebound = dict(
            src_root_inv,
            root_stat=trust_mod.root_stat(disk_img),
            root_platform=sys.platform,
        )
        root_inv_for_scan = vol_work / "root-inventory-rebound.json"
        trust_mod.write_inventory(root_inv_for_scan, rebound)

    with guest_safe_scanner_context(apfs_vm_mod, scanner):
        inventory = trust_mod.scan(
            disk_img,
            scratch_disk,
            vol_work,
            scanner,
            root_inventory=root_inv_for_scan,
            project_image=scratch_proj,
            tools=apfs_tools,
            layout=layout,
        )
    graphics_tc = vol_work / "graphics.trustcache"
    graphics_tc.write_bytes(trust_mod.make_trust(inventory["records"], apple_tc_path.read_bytes()))
    print(f"    graphics.trustcache: {graphics_tc.stat().st_size:,} B ({len(inventory['records']):,} Mach-O slices)")

    # 6. Link kernelcollection-elden.bin (pure Python) & pack BOOT.BIN + GKI v4 boot-elden-esp-raw.img
    print(f"==> [6/7] Linking kernelcollection-elden.bin & packing BOOT.BIN (profile={args.profile})...")
    link_env = dict(
        os.environ,
        ERHAI_BOARD="elden",
        ELDEN_AUDIO_AW88461="1" if allow_aw else "0",
        ELDEN_MODULES=",".join(mods),
        PYTHONDONTWRITEBYTECODE="1",
    )
    if docker:
        elden_docker.link_env(link_env, hydrated_out, REPO_ROOT)
    subprocess.run(
        [sys.executable, str(upstream / "tools/build-support/collection.py"), str(hydrated_out), "--persistent-data"],
        cwd=str(upstream),
        env=link_env,
        check=True,
    )
    if docker:
        elden_docker.verify_link(upstream, hydrated_out)
    kc_bin = hydrated_out / "kernelcollection-persistent.bin"
    root_uuid = next(v["uuid"] for v in layout["main"]["volumes"] if v["role"] == 1)

    raw_esp_boot = release_dir / "boot-elden-esp-raw.img"
    boot_bin = release_dir / "BOOT.BIN"
    abl_dtb = hydrated_out / "boot-inputs/erhai-abl.dtb"
    kc_cmd = [
        sys.executable,
        str(upstream / "tools/boot-build-kc.py"),
        "--kc", str(kc_bin),
        "--fd", str(hydrated_out / "erhai-esp.fd"),
    ]
    if abl_dtb.is_file():
        kc_cmd.extend(["--dtb", str(abl_dtb)])
    kc_cmd.extend([
        "--abl-splash-region",
        "--board-config", str(REPO_ROOT / "boards/elden/board.toml"),
        "--shim", str(hydrated_out / "boot-inputs/esp-shim.bin"),
        "--board-dtb", str(hydrated_out / "boot-inputs/erhai-hw.dtb"),
        "--root-image", str(disk_img),
        "--trust-inventory", str(vol_work / "inventory.json"),
        "--root-volume-uuid", root_uuid,
        "--data-seed", str(scratch_disk),
        "--trust-cache", str(graphics_tc),
        "--project-image", str(scratch_proj),
        "--boot-args", boot_args,
        "--output", str(raw_esp_boot),
        "--esp-bundle", str(boot_bin),
    ])
    subprocess.run(kc_cmd, cwd=str(upstream), env=link_env, check=True)

    # Pitfall #70: normalize boot-elden-esp-raw.img to TB322FC GKI v4 (header_version=4, zero DTB)
    subprocess.run(
        [
            sys.executable,
            str(REPO_ROOT / "scripts/elden-sign-boot.py"),
            "repack-v4",
            "--input", str(raw_esp_boot),
            "--output", str(raw_esp_boot),
        ],
        check=True,
    )

    blob = boot_bin.read_bytes()
    drivers = sorted(set(m.decode("ascii") for m in re.findall(rb"org\.erhai\.driver\.[A-Za-z0-9_]+", blob)))
    boot_sha = hashlib.sha256(blob).hexdigest()
    manifest = {
        "built_at_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "assembled_on": "linux-prebuilt-local" if args.apfs_local else "linux-prebuilt-kvm",
        "profile": args.profile,
        "factory_docker": prebuilt_manifest["docker"]["abi"] if docker else None,
        "size_bytes": len(blob),
        "sha256": boot_sha,
        "driver_count": len(drivers),
        "drivers": drivers,
        "boot_args": boot_args,
        "root_volume_uuid": root_uuid,
    }
    (release_dir / "BOOT.BIN.manifest.json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    # 7. Run mandatory scripts/verify_release.py hard gate
    if docker or not args.skip_verify:
        print("==> [7/7] Running scripts/verify_release.py hard gate...")
        vr_cmd = [
            sys.executable,
            str(REPO_ROOT / "scripts/verify_release.py"),
            "--config", str(args.config.resolve()),
            "--profile", args.profile,
            "--boot-bin", str(boot_bin),
            *(["--factory-docker", "--unixnu-efi", str(hydrated_out / "UniXNU.efi")] if docker else []),
            "--project-img", str(scratch_proj),
        ]
        if not args.strict_firmware_pins:
            vr_cmd.append("--allow-unlisted-lenovo-mbn")
        subprocess.run(vr_cmd, check=True)

    print("\nPASS ✅ Linux prebuilt assembly complete (zero Docker / Xcode / KDK)!")
    print(f"  BOOT.BIN             : {boot_bin} ({len(blob):,} B, sha256={boot_sha[:12]}...)")
    print(f"  boot-elden-esp-raw   : {raw_esp_boot}")
    print(f"  UniXNU.efi           : {hydrated_out / 'UniXNU.efi'}")
    print(f"  disk.img             : {disk_img}")
    if sensors_pack_out is not None:
        print(f"  erhai-sensors.pack   : {sensors_pack_out}")
        sp_arg = f" --sensors-pack {sensors_pack_out}"
    else:
        print("  erhai-sensors.pack   : NOT GENERATED (fresh install: run scripts/elden_sensor_pack.py build or pass --vendor-dir)")
        sp_arg = " --vendor-dir <vendor_a_dir> [--persist-dir <persist_dir>]"
    print(f"  Next (first install) : python3 scripts/prepare_stage2b.py --work-dir <dir> --profile {args.profile} \\")
    print(f"                           --boot-bin {boot_bin} --unixnu-efi {hydrated_out / 'UniXNU.efi'} \\")
    print(f"                           --disk-img {disk_img} --raw-esp-boot {raw_esp_boot}{sp_arg} \\")
    print(f"                           --stock-boot <stock_boot_a.img> --avb-key <AOSP_testkey_rsa4096.pem>")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
