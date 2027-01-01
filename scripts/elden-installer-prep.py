#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Cross-platform (Windows / macOS / Linux) host helper for Plan B (`elden-installer.img`).

Verify the installer, prepare a signed GKI v4 image and optionally emit the
slot-specific QDL XML. --image-only produces the Fastboot image without
requiring a LUN4 partition map.
"""
from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import shutil
import struct
import sys
import tempfile
import tomllib


REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT / "scripts") not in sys.path:
    sys.path.insert(0, str(REPO_ROOT / "scripts"))
from elden_boot_image import (
    BOOT_PARTITION_BYTES,
    boot_image_kind,
    embed_android_seed_into_signed_boot,
    extract_embedded_android_seed,
    prepare_installer_with_embedded_android_seed,
)
from elden_gpt_carve import detect_active_boot_slot_from_gpt4, resolve_lun4_boot_geometry

DEFAULT_CONFIG = REPO_ROOT / "config/elden_config.toml"
SIGN_SCRIPT = REPO_ROOT / "scripts/elden-sign-boot.py"

MAX_UNSIGNED_PAYLOAD_BYTES = BOOT_PARTITION_BYTES - 65_536  # leave >= 64 KiB for AVB vbmeta + footer


def _load_sign_module():
    spec = importlib.util.spec_from_file_location("elden_sign_boot", SIGN_SCRIPT)
    if not spec or not spec.loader:
        raise RuntimeError(f"Cannot load {SIGN_SCRIPT}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules["elden_sign_boot"] = mod
    spec.loader.exec_module(mod)
    return mod


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def inspect_installer_boot_image(path: Path) -> dict:
    """Validate that `path` is a valid TB322FC GKI v4 (default) or v2 Android boot image within 96 MiB."""
    size = path.stat().st_size
    if size < 4096 + 64:
        raise ValueError(f"{path}: file too small ({size} B)")
    with path.open("rb") as f:
        hdr = f.read(4096)
        khead = f.read(64)
    magic = hdr[:8]
    if magic != b"ANDROID!":
        raise ValueError(f"{path}: not an Android boot image (magic={magic!r})")
    hv = struct.unpack_from("<I", hdr, 40)[0]

    def _align(n: int, pg: int = 4096) -> int:
        return (n + pg - 1) // pg * pg

    if hv == 4:
        ksz, rsz, os_ver, h_sz = struct.unpack_from("<4I", hdr, 8)
        if h_sz != 1584:
            raise ValueError(f"{path}: GKI v4 expected header_size=1584, got {h_sz}")
        if ksz == 0:
            raise ValueError(f"{path}: GKI v4 kernel_size=0")
        if rsz != 0:
            raise ValueError(f"{path}: TB322FC GKI v4 boot_a requires ramdisk_size=0 (initramfs embedded in Image), got {rsz}")
        if khead[56:60] != b"ARMd":
            raise ValueError(f"{path}: GKI v4 kernel payload missing uncompressed ARM64 Image magic 'ARMd' @ +0x38")
        payload_end = 4096 + _align(ksz)
        if payload_end > size:
            raise ValueError(f"{path}: truncated GKI v4 bootimg (header declares {payload_end} B, file is {size} B)")
        if payload_end > MAX_UNSIGNED_PAYLOAD_BYTES:
            raise ValueError(
                f"{path}: GKI v4 payload {payload_end:,} B exceeds 96 MiB AVB budget ({MAX_UNSIGNED_PAYLOAD_BYTES:,} B)"
            )
        cmdline = hdr[44:1580].split(b"\x00", 1)[0].decode("ascii", errors="replace")
        return {
            "path": str(path),
            "file_size": size,
            "payload_size": payload_end,
            "header_version": 4,
            "header_size": h_sz,
            "page_size": 4096,
            "kernel_size": ksz,
            "ramdisk_size": rsz,
            "dtb_size": 0,
            "cmdline": cmdline,
            "free_avb_bytes": BOOT_PARTITION_BYTES - payload_end,
        }

    if hv != 2:
        raise ValueError(f"{path}: expected Android bootimg header_version=4 (or 2 for fastboot), got {hv}")
    ksz, kaddr, rsz, raddr, ssz, saddr, tags, pgsz, _hv = struct.unpack_from("<9I", hdr, 8)
    if pgsz != 4096:
        raise ValueError(f"{path}: expected page_size=4096, got {pgsz}")
    if ksz == 0 or rsz == 0:
        raise ValueError(f"{path}: v2 bootimg must contain both kernel (ksz={ksz}) and ramdisk (rsz={rsz})")
    dtb_size = struct.unpack_from("<I", hdr, 1648)[0]
    if dtb_size == 0:
        raise ValueError(f"{path}: v2 bootimg missing DTB (dtb_size=0)")
    payload_end = pgsz + _align(ksz, pgsz) + _align(rsz, pgsz) + _align(ssz, pgsz) + _align(dtb_size, pgsz)
    if payload_end > size:
        raise ValueError(f"{path}: truncated bootimg (header declares {payload_end} B, file is {size} B)")
    if payload_end > MAX_UNSIGNED_PAYLOAD_BYTES:
        raise ValueError(
            f"{path}: bootimg payload {payload_end:,} B exceeds 96 MiB AVB budget ({MAX_UNSIGNED_PAYLOAD_BYTES:,} B)"
        )
    cmdline = hdr[64:576].split(b"\x00", 1)[0].decode("ascii", errors="replace")
    return {
        "path": str(path),
        "file_size": size,
        "payload_size": payload_end,
        "header_version": hv,
        "page_size": pgsz,
        "kernel_size": ksz,
        "ramdisk_size": rsz,
        "dtb_size": dtb_size,
        "cmdline": cmdline,
        "free_avb_bytes": BOOT_PARTITION_BYTES - payload_end,
    }


# Backwards-compatible alias
inspect_android_boot_v2 = inspect_installer_boot_image


def _resolve_boot_slot_geometry(
    cfg: dict,
    *,
    slot: str = "a",
    gpt4: Path | None = None,
    rawprogram4: Path | None = None,
) -> tuple[str, int, int, int]:
    if slot == "a" and gpt4 is None and rawprogram4 is None:
        target = cfg["partitions"]["allowed_targets"]["boot_a"]
    else:
        target = resolve_lun4_boot_geometry(slot=slot, gpt4_path=gpt4, rawprogram4_path=rawprogram4)
    return f"boot_{slot}", int(target["lun"]), int(target["start_sector"]), int(target["num_sectors"])


def write_boot_a_only_xml(
    xml_path: Path,
    image_filename: str,
    cfg: dict,
    *,
    slot: str = "a",
    gpt4: Path | None = None,
    rawprogram4: Path | None = None,
    seed_inactive_boot_filename: str | None = None,
) -> None:
    """Emit a strict LUN4 boot_{a,b}-ONLY QDL rawprogram XML (zero LUN0 writes!).

    When `seed_inactive_boot_filename` is set (only when the inactive slot was verified empty on a
    never-OTA'd factory tablet), also seeds that blank inactive slot on LUN4 with the user's verified
    stock Android kernel so Stage 0 multi-OS hooking can recover it on-device.
    """
    label, lun, start_lba, sectors = _resolve_boot_slot_geometry(cfg, slot=slot, gpt4=gpt4, rawprogram4=rawprogram4)
    sector_bytes = int(cfg["partitions"].get("sector_size", 4096))
    if lun != 4 or sectors != 24576 or sector_bytes != 4096:
        raise ValueError(f"Unexpected TB322FC {label} geometry: lun={lun} sectors={sectors} sector_bytes={sector_bytes}")
    programs = [
        f'  <program SECTOR_SIZE_IN_BYTES="{sector_bytes}" file_sector_offset="0" '
        f'filename="{image_filename}" label="{label}" num_partition_sectors="{sectors}" '
        f'physical_partition_number="{lun}" sparse="false" start_sector="{start_lba}"/>'
    ]
    if seed_inactive_boot_filename:
        other_slot = "b" if slot == "a" else "a"
        o_label, o_lun, o_start, o_sectors = _resolve_boot_slot_geometry(
            cfg, slot=other_slot, gpt4=gpt4, rawprogram4=rawprogram4
        )
        if o_lun != 4 or o_sectors != 24576:
            raise ValueError(f"Unexpected TB322FC {o_label} geometry: lun={o_lun} sectors={o_sectors}")
        programs.append(
            f'  <program SECTOR_SIZE_IN_BYTES="{sector_bytes}" file_sector_offset="0" '
            f'filename="{seed_inactive_boot_filename}" label="{o_label}" num_partition_sectors="{o_sectors}" '
            f'physical_partition_number="{o_lun}" sparse="false" start_sector="{o_start}"/>'
        )
    xml = (
        '<?xml version="1.0" ?>\n'
        "<data>\n"
        f'  <!-- TB322FC Plan B on-device installer: LUN4 {label} ONLY (zero LUN0 / sda1..sda15 writes) -->\n'
        + "\n".join(programs)
        + "\n</data>\n"
    )
    xml_path.write_text(xml, encoding="utf-8")


def _stage_inactive_boot(
    stock_boot: Path | None, out_dir: Path, slot: str, *, gpt4: Path | None,
    rawprogram4: Path | None, sign_mod, allow_oem: bool,
) -> str:
    """A seed is a complete bootable output, not just a source of AVB properties."""
    if stock_boot is None or not stock_boot.is_file():
        raise ValueError("--seed-inactive-boot requires --stock-boot <backup_boot.img>.")
    if gpt4 is None and rawprogram4 is None:
        raise ValueError("--seed-inactive-boot requires --gpt4 or --rawprogram4 for exact inactive boot slot LBA.")
    if stock_boot.stat().st_size != BOOT_PARTITION_BYTES:
        raise ValueError(f"--seed-inactive-boot requires a full {BOOT_PARTITION_BYTES}-byte boot partition.")

    other = "b" if slot == "a" else "a"
    name = f"stock_boot_{other}_seed.img"
    with tempfile.TemporaryDirectory(dir=out_dir) as tmp:
        staged = Path(tmp) / name
        shutil.copyfile(stock_boot, staged)
        kind = boot_image_kind(staged)
        if kind != "stock_android":
            raise ValueError(f"--seed-inactive-boot requires a stock Android kernel, got {kind}.")
        report = sign_mod.inspect_avb_boot(staged, expected_rollback_index=None)
        issues = [i["code"] for i in report["issues"] if not (allow_oem and i["code"] == "pubkey_mismatch")]
        if issues:
            raise ValueError(f"--seed-inactive-boot failed AVB verification: {issues}")
        staged.replace(out_dir / name)
    return name


def prepare_locked_bl_installer(
    installer_img: Path,
    stock_boot: Path,
    out_dir: Path,
    *,
    cfg: dict,
    key_path: Path | None = None,
    expected_sha256: str | None = None,
    allow_unlocked: bool = False,
    slot: str = "a",
    gpt4: Path | None = None,
    rawprogram4: Path | None = None,
    seed_inactive_boot: bool = False,
    android_seed_boot: Path | None = None,
) -> dict:
    """Sign `installer_img` for TB322FC locked-BL green boot and generate LUN4 boot_a-only XML."""
    if expected_sha256:
        got = sha256_file(installer_img)
        if got != expected_sha256.lower():
            raise ValueError(f"Installer SHA-256 mismatch: got {got}, expected {expected_sha256}")

    v2 = inspect_installer_boot_image(installer_img)
    if v2["header_version"] != 4:
        raise ValueError(
            f"Refusing non-GKI-v4 boot image (header_version={v2['header_version']}) for TB322FC boot_a: "
            "TB322FC locked-BL ABL rejects header_version=2 (Pitfall #70). Build elden-installer.img as GKI v4 "
            "with embedded initramfs & DTB."
        )
    sign_mod = _load_sign_module()
    stock_report = sign_mod.inspect_avb_boot(stock_boot, expected_rollback_index=None, check_shim_payload=False)
    if not stock_report.get("pubkey_matches_aosp_testkey") and not allow_unlocked:
        raise ValueError(
            "Stock boot_a is signed with Lenovo OEM key "
            f"(pubkey_sha1={stock_report.get('pubkey_sha1')}, typical on ZUXOS >= 1.5.10.229/.259/.358). "
            "For Route 1 locked-BL green boot without downgrading the full OS, first run "
            "`python3 scripts/elden_resign_testkey_chain.py` (see Issue #4 & docs/TROUBLESHOOTING.md) "
            "to switch LUN4 vbmeta/boot to AOSP testkey, OR on an unlocked Bootloader use "
            "`fastboot boot elden-installer.img` / pass --allow-unlocked."
        )
    if not stock_report.get("passed"):
        raise ValueError(f"Stock reference boot_a failed inspection: {stock_report.get('issues')}")

    out_dir.mkdir(parents=True, exist_ok=True)
    # Strip any trailing AVB padding from installer_img so elden-sign-boot.py signs only the GKI v4 payload
    raw_payload = out_dir / ".elden-installer-payload.raw"
    signed_img = out_dir / "elden-installer-signed.img"
    xml_path = out_dir / f"flash_installer_boot_{slot}.xml"
    embedded_seed_summary: dict | None = None
    try:
        with installer_img.open("rb") as src:
            payload_bytes = src.read(v2["payload_size"])
        if len(payload_bytes) != v2["payload_size"]:
            raise ValueError("unexpected EOF copying installer payload")

        seed_source = android_seed_boot if (android_seed_boot is not None and android_seed_boot.is_file()) else stock_boot
        seed_prepared = prepare_installer_with_embedded_android_seed(
            payload_bytes, seed_source, slot, partition_bytes=BOOT_PARTITION_BYTES
        )
        seed_meta: dict | None = None
        if seed_prepared is not None:
            payload_bytes, seed_meta = seed_prepared
        raw_payload.write_bytes(payload_bytes)

        pem = key_path
        if pem is None:
            bundled = REPO_ROOT / "keys/aosp_testkey_rsa4096.pem"
            if bundled.is_file():
                pem = bundled
        if pem is None or not pem.is_file():
            raise FileNotFoundError(
                f"AOSP testkey PEM not found (pass --key <path/to/testkey_rsa4096.pem>)"
            )
        sign_report = sign_mod.sign_boot(
            raw_path=raw_payload,
            out_path=signed_img,
            key_path=pem,
            ref_path=stock_boot,
            match_reference_rollback=True,
        )
        if seed_meta is not None:
            embed_android_seed_into_signed_boot(signed_img, seed_meta, partition_bytes=BOOT_PARTITION_BYTES)
            with tempfile.TemporaryDirectory(dir=out_dir) as check_td:
                extracted = extract_embedded_android_seed(
                    signed_img, slot, Path(check_td) / "seed.img", partition_bytes=BOOT_PARTITION_BYTES
                )
                if extracted is None or sha256_file(extracted) != seed_meta["uncompressed_sha256"]:
                    raise ValueError("Embedded Android seed failed round-trip verification")
            embedded_seed_summary = {k: v for k, v in seed_meta.items() if k != "container"}
    finally:
        raw_payload.unlink(missing_ok=True)

    verify_report = sign_mod.inspect_avb_boot(
        signed_img, expected_rollback_index=int(stock_report["rollback_index"])
    )
    if not verify_report.get("passed") or signed_img.stat().st_size != BOOT_PARTITION_BYTES:
        raise ValueError(f"Signed installer failed self-verification: {verify_report}")

    seed_name = None
    if seed_inactive_boot:
        seed_name = _stage_inactive_boot(
            stock_boot, out_dir, slot, gpt4=gpt4, rawprogram4=rawprogram4, sign_mod=sign_mod, allow_oem=False,
        )

    write_boot_a_only_xml(
        xml_path,
        signed_img.name,
        cfg,
        slot=slot,
        gpt4=gpt4,
        rawprogram4=rawprogram4,
        seed_inactive_boot_filename=seed_name,
    )
    return {
        "route": "locked_bl_green_boot" if stock_report.get("pubkey_matches_aosp_testkey") else "unlocked_bl_signed",
        "slot": slot,
        "seeded_inactive_boot": seed_name,
        "embedded_android_seed": embedded_seed_summary,
        "installer_v2": v2,
        "stock_rollback_index": int(stock_report["rollback_index"]),
        "stock_props": stock_report.get("props", {}),
        "signed_image": str(signed_img),
        "signed_sha256": verify_report["sha256"],
        "signed_size": signed_img.stat().st_size,
        "qdl_xml": str(xml_path),
        "sign_report": sign_report,
    }


def prepare_unlocked_bl_installer(
    installer_img: Path,
    out_dir: Path,
    *,
    cfg: dict,
    stock_boot: Path | None = None,
    key_path: Path | None = None,
    expected_sha256: str | None = None,
    slot: str = "a",
    gpt4: Path | None = None,
    rawprogram4: Path | None = None,
    seed_inactive_boot: bool = False,
    image_only: bool = False,
    android_seed_boot: Path | None = None,
) -> dict:
    """Pack an exact 96 MiB AVB-signed GKI v4 installer + strict LUN4 boot_{a,b}-only XML for Unlocked BL.

    Empirical TB322FC hardware fact: even in unlocked state (`unlocked: yes / flash_lock: no / secure: yes`),
    TB322FC ABL rejects GKI v4 boot images missing an `AVB0`/`AVBf` footer (`Failed to load/authenticate boot
    image: Load Error`) in BOTH 9008 boot_a flash and `fastboot boot`. Signing with the bundled public AOSP
    testkey (inheriting `stock_boot` rollback_index & props when supplied, without failing on OEM pubkey)
    satisfies ABL AVB metadata parsing on all unlocked-BL ROMs (ZUXOS .073/.096/.259/.358, HyperOS/OriginOS).
    """
    if expected_sha256:
        got = sha256_file(installer_img)
        if got != expected_sha256.lower():
            raise ValueError(f"Installer SHA-256 mismatch: got {got}, expected {expected_sha256}")

    v4 = inspect_installer_boot_image(installer_img)
    if v4["header_version"] != 4:
        raise ValueError(
            f"Refusing non-GKI-v4 boot image (header_version={v4['header_version']}) for TB322FC boot_{slot}: "
            "build elden-installer-gki-v4.img as GKI v4 with embedded initramfs & DTB."
        )

    out_dir.mkdir(parents=True, exist_ok=True)
    raw_payload = out_dir / ".elden-installer-unlocked-payload.raw"
    out_img = out_dir / "elden-installer-unlocked.img"
    xml_path = out_dir / f"flash_installer_boot_{slot}.xml"
    sign_mod = _load_sign_module()

    pem = key_path
    if pem is None:
        bundled = REPO_ROOT / "keys/aosp_testkey_rsa4096.pem"
        if bundled.is_file():
            pem = bundled
    if pem is None or not pem.is_file():
        raise FileNotFoundError(
            "AOSP testkey PEM not found (pass --key <path/to/testkey_rsa4096.pem>)"
        )

    embedded_seed_summary: dict | None = None
    try:
        with installer_img.open("rb") as src:
            payload_bytes = src.read(v4["payload_size"])
        if len(payload_bytes) != v4["payload_size"]:
            raise ValueError("unexpected EOF copying installer payload")

        seed_meta: dict | None = None
        seed_source = android_seed_boot if (android_seed_boot is not None and android_seed_boot.is_file()) else stock_boot
        if seed_source is not None and seed_source.is_file():
            seed_prepared = prepare_installer_with_embedded_android_seed(
                payload_bytes, seed_source, slot, partition_bytes=BOOT_PARTITION_BYTES
            )
            if seed_prepared is not None:
                payload_bytes, seed_meta = seed_prepared
        raw_payload.write_bytes(payload_bytes)

        sign_report = sign_mod.sign_boot(
            raw_path=raw_payload,
            out_path=out_img,
            key_path=pem,
            ref_path=stock_boot if (stock_boot is not None and stock_boot.is_file()) else None,
            match_reference_rollback=True,
            allow_unlocked=True,
            extra_props={"com.elden.bl_mode": "unlocked"},
        )
        if seed_meta is not None:
            embed_android_seed_into_signed_boot(out_img, seed_meta, partition_bytes=BOOT_PARTITION_BYTES)
            with tempfile.TemporaryDirectory(dir=out_dir) as check_td:
                extracted = extract_embedded_android_seed(
                    out_img, slot, Path(check_td) / "seed.img", partition_bytes=BOOT_PARTITION_BYTES
                )
                if extracted is None or sha256_file(extracted) != seed_meta["uncompressed_sha256"]:
                    raise ValueError("Embedded Android seed failed round-trip verification")
            embedded_seed_summary = {k: v for k, v in seed_meta.items() if k != "container"}
    finally:
        raw_payload.unlink(missing_ok=True)

    target_rb = int(sign_report["rollback_index"])
    verify_report = sign_mod.inspect_avb_boot(out_img, expected_rollback_index=target_rb)
    if not verify_report.get("passed") or out_img.stat().st_size != BOOT_PARTITION_BYTES:
        raise ValueError(f"Unlocked AVB installer failed self-verification: {verify_report}")

    seed_name = None
    if seed_inactive_boot:
        seed_name = _stage_inactive_boot(
            stock_boot, out_dir, slot, gpt4=gpt4, rawprogram4=rawprogram4, sign_mod=sign_mod, allow_oem=True,
        )

    if not image_only:
        write_boot_a_only_xml(
            xml_path,
            out_img.name,
            cfg,
            slot=slot,
            gpt4=gpt4,
            rawprogram4=rawprogram4,
            seed_inactive_boot_filename=seed_name,
        )
    return {
        "route": "unlocked_bl_fastboot" if image_only else "unlocked_bl_9008",
        "slot": slot,
        "seeded_inactive_boot": seed_name,
        "embedded_android_seed": embedded_seed_summary,
        "installer_v2": v4,
        "avb_signed": True,
        "rollback_index": target_rb,
        "props": verify_report.get("props", {}),
        "signed_image": str(out_img),
        "unsigned_image": str(out_img),
        "signed_sha256": verify_report["sha256"],
        "unsigned_sha256": verify_report["sha256"],
        "signed_size": out_img.stat().st_size,
        "unsigned_size": out_img.stat().st_size,
        "qdl_xml": None if image_only else str(xml_path),
    }


def main() -> int:
    for _stream in (sys.stdout, sys.stderr):
        if _stream is not None and hasattr(_stream, "reconfigure"):
            try:
                _stream.reconfigure(encoding="utf-8", errors="replace")
            except Exception:
                pass
    ap = argparse.ArgumentParser(description="Prepare TB322FC Plan B on-device installer (elden-installer.img)")
    ap.add_argument("--installer", type=Path, required=True, help="Path to downloaded elden-installer.img")
    ap.add_argument("--stock-boot", type=Path, default=None, help="Path to backed-up stock boot_a.img (required for Route 1 locked BL)")
    ap.add_argument("--out", type=Path, default=Path("elden-installer-out"), help="Output directory")
    ap.add_argument("--config", type=Path, default=DEFAULT_CONFIG, help="Path to elden_config.toml")
    ap.add_argument("--key", type=Path, default=None, help="Path to AOSP testkey_rsa4096.pem (defaults to bundled keys/aosp_testkey_rsa4096.pem)")
    ap.add_argument("--expected-sha256", type=str, default=None, help="Optional expected SHA-256 of elden-installer.img")
    ap.add_argument("--allow-unlocked", action="store_true", help="Allow signing against non-AOSP stock boot on unlocked BL")
    ap.add_argument("--unlocked-9008", action="store_true", help="Prepare exact 96 MiB signed GKI v4 image + LUN4 boot XML for unlocked BL 9008 flash")
    ap.add_argument("--slot", choices=("a", "b"), default="a", help="Active Android A/B boot slot on LUN4 (default: a)")
    ap.add_argument("--gpt4", type=Path, default=None, help="Optional LUN4 gpt_main4.bin to read exact boot_a/boot_b LBA")
    ap.add_argument("--rawprogram4", type=Path, default=None, help="Optional LUN4 rawprogram4.xml to read exact boot_a/boot_b LBA")
    ap.add_argument("--seed-inactive-boot", action="store_true", help="Also copy verified stock boot into blank inactive LUN4 boot slot")
    ap.add_argument("--android-seed-boot", type=Path, default=None, help="Optional alternate stock Android boot image to embed as ELDENSD1 seed")
    ap.add_argument("--image-only", action="store_true", help="Prepare the signed image for Fastboot without an EDL XML")
    ap.add_argument("--inspect-only", action="store_true", help="Only validate elden-installer.img header & budget")
    args = ap.parse_args()

    cfg = tomllib.loads(args.config.read_text(encoding="utf-8"))
    if args.image_only and (not args.unlocked_9008 or args.seed_inactive_boot or args.inspect_only):
        ap.error("--image-only requires --unlocked-9008 without --seed-inactive-boot or --inspect-only")
    if args.unlocked_9008 and not args.inspect_only:
        res = prepare_unlocked_bl_installer(
            args.installer,
            args.out,
            cfg=cfg,
            stock_boot=args.stock_boot,
            key_path=args.key,
            expected_sha256=args.expected_sha256,
            slot=args.slot,
            gpt4=args.gpt4,
            rawprogram4=args.rawprogram4,
            seed_inactive_boot=args.seed_inactive_boot,
            image_only=args.image_only,
            android_seed_boot=args.android_seed_boot,
        )
        print(json.dumps(res, indent=2))
        if args.image_only:
            print(f"  fastboot boot {res['signed_image']}")
            return 0
        print(f"\nPASS ✅ Ready for 6-second 9008 boot_{args.slot} flash (unlocked BL + AVB footer, zero LUN0 writes):")
        print(f"  qdl --storage ufs <firehose.elf> {res['qdl_xml']}")
        return 0

    if args.inspect_only or args.stock_boot is None:
        v2 = inspect_android_boot_v2(args.installer)
        print(json.dumps(v2, indent=2))
        if not args.inspect_only:
            print(
                f"\nPASS ✅ Valid TB322FC installer.img ({v2['payload_size']:,} B payload, "
                f"{v2['free_avb_bytes']:,} B free in 96 MiB boot_a)."
            )
            print("  - Route 2 (Unlocked BL): prepare with --unlocked-9008 --image-only")
            print(
                f"  - Route 1 (Locked BL):   re-run with --stock-boot <backup_boot_a.img> --out {args.out}"
            )
        return 0

    res = prepare_locked_bl_installer(
        args.installer,
        args.stock_boot,
        args.out,
        cfg=cfg,
        key_path=args.key,
        expected_sha256=args.expected_sha256,
        allow_unlocked=args.allow_unlocked,
        slot=args.slot,
        gpt4=args.gpt4,
        rawprogram4=args.rawprogram4,
        seed_inactive_boot=args.seed_inactive_boot,
        android_seed_boot=args.android_seed_boot,
    )
    print(json.dumps(res, indent=2))
    print(f"\nPASS ✅ Ready for 6-second 9008 boot_a flash (zero LUN0 writes):")
    print(f"  qdl --storage ufs <firehose.elf> {res['qdl_xml']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
