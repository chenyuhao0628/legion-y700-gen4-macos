#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Pre-flash hard gate & binary diff verifier for Lenovo Legion Y700 Gen 4 (TB322FC / elden).

Zero external dependencies (Python 3.11+ stdlib only).
Checks:
  1. BOOT.BIN / kernelcollection binary scan:
     - ZERO banned hardware-hazard modules (ErhaiPump, ErhaiAudio, ErhaiAudioOutput, ErhaiPenCharger, ErhaiKeyboard)
     - Required profile modules present
     - Required boot-args present (watchdog guard >= 180s, RTC offset 0xb0, builtin=1 for touch, USB cold-steps != bit 1)
     - Lenovo-signed gen80000_zap.mbn SHA-256 & cert marker present (and OPLUS zap absent)
     - Optional elden touch firmware & 6-file WCN7851 Wi-Fi firmware SHA-256 present (and OPLUS amss20.bin absent)
  2. boot_a image AVB Green Lock invariant check:
     - Exact 96 MiB (100,663,296 bytes)
     - AVBf footer + AVB0 header
     - rollback_index == 0, flags == 0, rollback_location == 0
     - Public key SHA-1 matches AOSP testkey_rsa4096.pem (2597c218...)
  3. qdl XML partition safety check:
     - Every <program> has file_sector_offset
     - ZERO writes overlapping protected LUN0 sda1..sda15 (6..5,972,391)
     - Every <program> matches an explicitly whitelisted target partition LBA/count
  4. Binary Diff against a baseline BOOT.BIN (e.g., KNOWN_GOOD)
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import struct
import sys
import tomllib
import xml.etree.ElementTree as ET
from pathlib import Path

_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_CONFIG = _ROOT / "config/elden_config.toml" if (_ROOT / "config/elden_config.toml").is_file() else _ROOT / "elden_config.toml"
DRIVER_RE = re.compile(rb"org\.erhai\.driver\.[A-Za-z0-9_]+")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def extract_boot_args(data: bytes) -> str | None:
    idx = data.find(b"-v sheng-smp=")
    if idx < 0:
        idx = data.find(b"sheng-smp=")
    if idx < 0:
        return None
    end = data.find(b"\x00", idx)
    if end < 0:
        end = min(len(data), idx + 2048)
    head = data[idx:end].decode("ascii", errors="replace").strip()

    # boot-build-kc.py splits boot-args > 896 B into CommandLine + ADT /chosen/erhai-boot-args
    # ADT property encoding: 32-byte NUL-padded name + uint32le length + value bytes.
    adt_key = b"erhai-boot-args".ljust(32, b"\x00")
    kidx = data.find(adt_key)
    if kidx >= 0 and kidx + 36 <= len(data):
        (val_len,) = struct.unpack_from("<I", data, kidx + 32)
        if 0 < val_len <= 4096 and kidx + 36 + val_len <= len(data):
            tail = data[kidx + 36 : kidx + 36 + val_len].rstrip(b"\x00").decode("ascii", errors="replace").strip()
            if tail:
                return f"{head} {tail}"
    return head


def inspect_boot_bin(path: Path) -> dict:
    data = path.read_bytes()
    drivers = sorted(set(m.decode("ascii") for m in DRIVER_RE.findall(data)))
    boot_args_str = extract_boot_args(data)
    boot_args_tokens = boot_args_str.split() if boot_args_str else []
    return {
        "path": str(path),
        "size": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
        "drivers": drivers,
        "boot_args": boot_args_str,
        "boot_args_tokens": boot_args_tokens,
        "raw": data,
    }


def check_boot_bin(path: Path, cfg: dict, profile_name: str, strict_caution: bool = False) -> tuple[list[str], list[str], dict]:
    errors: list[str] = []
    warnings: list[str] = []

    if not path.is_file():
        return [f"BOOT.BIN not found: {path}"], warnings, {}

    profiles = cfg.get("profiles", {})
    if profile_name not in profiles:
        return [f"Unknown profile '{profile_name}'. Available: {sorted(profiles.keys())}"], warnings, {}

    prof = profiles[profile_name]
    info = inspect_boot_bin(path)
    data = info["raw"]
    drivers_set = set(info["drivers"])

    # 1. Banned modules — absolute hard fail
    banned = cfg["modules"]["banned_bundle_ids"]
    leaked = [b for b in banned if b in drivers_set or b.encode("ascii") in data]
    if leaked:
        errors.append(f"BANNED module(s) leaked into {path.name}: {leaked}")

    # 2. Caution modules — transparent warning (or fail if --strict-caution)
    caution = [c for c in cfg["modules"].get("caution_bundle_ids", []) if c in drivers_set]
    if caution:
        msg = f"Caution board module(s) present in {path.name}: {caution}"
        if strict_caution:
            errors.append(msg)
        else:
            warnings.append(msg)

    # 3. Required profile modules
    req_mods = prof.get("required_bundle_ids", [])
    missing_mods = [m for m in req_mods if m not in drivers_set]
    if missing_mods:
        errors.append(f"Required module(s) missing for profile '{profile_name}': {missing_mods}")

    # 4. Boot-args checks
    if not info["boot_args"]:
        errors.append(f"Could not locate boot-args string in {path.name}")
    else:
        tokens = set(info["boot_args_tokens"])
        req_args = list(cfg["modules"].get("required_boot_args", [])) + list(prof.get("extra_boot_args", []))
        missing_args = [a for a in req_args if a not in tokens]
        if missing_args:
            errors.append(f"Required boot-arg(s) missing for profile '{profile_name}': {missing_args}")

        # Hard invariant: ErhaiTouch requires native-gop-display-builtin=1 (0 breaks direct touch routing)
        if "org.erhai.driver.ErhaiTouch" in req_mods and "native-gop-display-builtin=0" in tokens:
            errors.append("FORBIDDEN: native-gop-display-builtin=0 breaks ErhaiTouch direct-touch routing; must be 1")

        # Hard invariant: erhai-boot-guard must be present and >= 180s (warn if < 300s)
        guard_vals = [int(t.split("=", 1)[1], 0) for t in tokens if t.startswith("erhai-boot-guard=") and t.split("=", 1)[1].isdigit()]
        if not guard_vals:
            errors.append("Required boot-arg 'erhai-boot-guard=<seconds>' missing (32s hardware watchdog hazard!)")
        elif guard_vals[0] < 180:
            errors.append(f"erhai-boot-guard={guard_vals[0]} is too short (< 180s)")
        elif guard_vals[0] < 300:
            warnings.append(f"erhai-boot-guard={guard_vals[0]} < 300s (may trip on slow post-power-cut APFS fsck)")

        # Hard invariant: if sm8750-usb=2 is active on elden, forbid kStepRepeater (bit 1 = erhai PMIC @fd00)
        if "sm8750-usb=2" in tokens:
            step_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("sm8750-usb-cold-steps=")]
            if not step_toks:
                errors.append("sm8750-usb=2 without sm8750-usb-cold-steps defaults to touching PMIC repeater @fd00; set 0x15!")
            else:
                try:
                    step_val = int(step_toks[0], 0)
                    if step_val & 0x02:
                        errors.append(
                            f"FORBIDDEN: sm8750-usb-cold-steps={step_toks[0]} has bit 1 (kStepRepeater @fd00) set; "
                            f"elden uses external NXP PTN3222 @4f (use 0x15)"
                        )
                    if not (step_val & 0x01):
                        warnings.append(
                            f"sm8750-usb-cold-steps={step_toks[0]} omits bit 0 (kStepRails); "
                            f"USB may fail to enumerate on cold boot (recommended 0x15)"
                        )
                except ValueError:
                    errors.append(f"Unparseable sm8750-usb-cold-steps={step_toks[0]}")

    # 5. Firmware digest checks
    fw = cfg["firmware"]
    if prof.get("require_lenovo_zap", False):
        lenovo_zap = bytes.fromhex(fw["zap_mbn_sha256"])
        oplus_zap = bytes.fromhex(fw["oplus_zap_sha256_banned"])
        cert_marker = fw["zap_cert_marker"].encode("ascii")
        if lenovo_zap not in data:
            errors.append(f"Lenovo gen80000_zap.mbn SHA-256 ({fw['zap_mbn_sha256'][:12]}...) NOT found in {path.name}")
        if oplus_zap in data:
            errors.append(f"BANNED OPLUS gen80000_zap.mbn SHA-256 ({fw['oplus_zap_sha256_banned'][:12]}...) still present!")
        if cert_marker not in data:
            errors.append(f"Lenovo ZAP certificate marker '{fw['zap_cert_marker']}' NOT found in {path.name}")

    if prof.get("require_touch_fw", False):
        touch_sha = bytes.fromhex(fw["touch_fw_sha256"])
        touch_name = fw["touch_fw_name"].encode("ascii")
        if touch_sha not in data:
            errors.append(f"Lenovo touch firmware SHA-256 ({fw['touch_fw_sha256'][:12]}...) NOT found in {path.name}")
        if touch_name not in data:
            errors.append(f"Lenovo touch firmware filename '{fw['touch_fw_name']}' NOT found in {path.name}")

    if prof.get("require_lenovo_wifi", False):
        wifi_checks = [
            ("amss20.bin", "wifi_amss_sha256"),
            ("phy_ucode20.elf", "wifi_phy_ucode_sha256"),
            ("aux_ucode20.elf", "wifi_aux_ucode_sha256"),
            ("bdwlan.elf", "wifi_bdwlan_sha256"),
            ("regdb.bin", "wifi_regdb_sha256"),
            ("qdss_trace_config_v2.cfg", "wifi_qdss_sha256"),
        ]
        for fname, key in wifi_checks:
            if key in fw and bytes.fromhex(fw[key]) not in data:
                errors.append(f"Lenovo Wi-Fi {fname} SHA-256 ({fw[key][:12]}...) NOT found in {path.name}")
        banned_amss_hex = fw.get("oplus_amss_sha256_banned", "f89a5348a4076d4db062eb335ac97b5fb028397bd3d21c96a837fb138503d84e")
        if bytes.fromhex(banned_amss_hex) in data:
            errors.append(f"BANNED OnePlus Wi-Fi amss20.bin SHA-256 still present in {path.name}!")

    summary = {k: v for k, v in info.items() if k != "raw"}
    summary["caution_drivers"] = caution
    return errors, warnings, summary


def check_boot_a_avb(path: Path, cfg: dict) -> tuple[list[str], dict]:
    errors: list[str] = []
    if not path.is_file():
        return [f"boot_a image not found: {path}"], {}

    avb = cfg["avb_redlines"]
    data = path.read_bytes()
    size = len(data)
    if size != avb["boot_partition_bytes"]:
        errors.append(f"boot_a size mismatch: got {size}, expected {avb['boot_partition_bytes']} (96 MiB)")

    if size < 1024:
        return errors + ["boot_a image too small to contain AVB footer"], {}

    footer = data[-64:]
    magic = footer[:4]
    if magic != b"AVBf":
        return errors + [f"Missing AVB footer magic (got {magic!r}, expected b'AVBf')"], {}

    _, _, orig_sz, vb_off, vb_sz = struct.unpack(">IIQQQ", footer[4:36])
    if vb_off + vb_sz > size or vb_sz < 256:
        return errors + [f"Invalid VBMeta bounds: offset={vb_off}, size={vb_sz}"], {}

    vb = data[vb_off : vb_off + vb_sz]
    if vb[:4] != b"AVB0":
        return errors + [f"Invalid VBMeta magic: {vb[:4]!r}"], {}

    auth_sz, _aux_sz, _algo = struct.unpack(">QQI", vb[12:32])
    pk_off, pk_sz = struct.unpack(">QQ", vb[64:80])
    rb_idx, flags, rb_loc = struct.unpack(">QII", vb[112:128])
    aux_start = 256 + auth_sz
    pubkey = vb[aux_start + pk_off : aux_start + pk_off + pk_sz]
    pk_sha1 = hashlib.sha1(pubkey).hexdigest()

    if rb_idx != avb["required_rollback_index"]:
        errors.append(f"GREEN LOCK REDLINE VIOLATION: rollback_index={rb_idx} (MUST be {avb['required_rollback_index']})")
    if flags != avb["required_flags"]:
        errors.append(f"GREEN LOCK REDLINE VIOLATION: flags={flags} (MUST be {avb['required_flags']})")
    if rb_loc != avb["required_rollback_location"]:
        errors.append(f"GREEN LOCK REDLINE VIOLATION: rollback_location={rb_loc} (MUST be {avb['required_rollback_location']})")
    if pk_sha1 != avb["required_pubkey_sha1"]:
        errors.append(f"GREEN LOCK REDLINE VIOLATION: pubkey SHA-1={pk_sha1} (MUST be {avb['required_pubkey_sha1']})")

    meta = {
        "path": str(path),
        "size": size,
        "sha256": hashlib.sha256(data).hexdigest(),
        "original_image_size": orig_sz,
        "rollback_index": rb_idx,
        "flags": flags,
        "rollback_location": rb_loc,
        "pubkey_sha1": pk_sha1,
    }
    return errors, meta


def check_qdl_xml(xml_path: Path, cfg: dict, allow_boot_a: bool = False) -> tuple[list[str], list[dict]]:
    errors: list[str] = []
    programs: list[dict] = []
    if not xml_path.is_file():
        return [f"qdl XML not found: {xml_path}"], programs

    try:
        tree = ET.parse(xml_path)
    except ET.ParseError as e:
        return [f"XML parse error in {xml_path}: {e}"], programs

    part_cfg = cfg["partitions"]
    prot_s = part_cfg["lun0_protected_start"]
    prot_e = part_cfg["lun0_protected_end_inclusive"]
    allowed = part_cfg["allowed_targets"]

    root = tree.getroot()
    for idx, elem in enumerate(root.findall("program"), 1):
        attrib = elem.attrib
        label = attrib.get("label", "")
        lun = int(attrib.get("physical_partition_number", "-1"))
        start = int(attrib.get("start_sector", "-1"))
        count = int(attrib.get("num_partition_sectors", "0"))
        sec_sz = int(attrib.get("SECTOR_SIZE_IN_BYTES", "0"))
        fso = attrib.get("file_sector_offset")
        filename = attrib.get("filename", "")
        end_incl = start + count - 1

        entry = {
            "index": idx,
            "label": label,
            "lun": lun,
            "start_sector": start,
            "num_sectors": count,
            "filename": filename,
        }
        programs.append(entry)

        if sec_sz != part_cfg["sector_size"]:
            errors.append(f"XML <program #{idx} {label}>: SECTOR_SIZE_IN_BYTES={sec_sz}, expected {part_cfg['sector_size']}")
        if fso is None:
            errors.append(f"XML <program #{idx} {label}>: missing required attribute file_sector_offset (qdl v2.9.1 rejects it)")

        if lun == 0 and count > 0 and not (end_incl < prot_s or start > prot_e):
            errors.append(
                f"REDLINE VIOLATION: XML <program #{idx} {label}> writes LUN0 [{start}..{end_incl}], "
                f"overlapping protected sda1..sda15 [{prot_s}..{prot_e}]!"
            )

        if label not in allowed:
            errors.append(f"XML <program #{idx}> target label '{label}' is NOT in allowed_targets {sorted(allowed.keys())}")
            continue
        if label == "boot_a" and not allow_boot_a:
            errors.append(f"XML <program #{idx}> writes 'boot_a' without --allow-boot-a flag!")

        spec = allowed[label]
        if lun != spec["lun"] or start != spec["start_sector"] or count != spec["num_sectors"]:
            errors.append(
                f"XML <program #{idx} {label}> mismatch: got LUN{lun} {start}+{count}, "
                f"expected LUN{spec['lun']} {spec['start_sector']}+{spec['num_sectors']}"
            )

    if not programs:
        errors.append(f"XML {xml_path} contains no <program> elements")
    return errors, programs


def diff_boot_bins(cur_info: dict, base_path: Path) -> dict:
    base_info = inspect_boot_bin(base_path)
    cur_mods = set(cur_info["drivers"])
    base_mods = set(base_info["drivers"])
    cur_args = set(cur_info["boot_args_tokens"])
    base_args = set(base_info["boot_args_tokens"])
    return {
        "baseline_path": str(base_path),
        "baseline_sha256": base_info["sha256"],
        "size_delta_bytes": cur_info["size"] - base_info["size"],
        "added_drivers": sorted(cur_mods - base_mods),
        "removed_drivers": sorted(base_mods - cur_mods),
        "added_boot_args": sorted(cur_args - base_args),
        "removed_boot_args": sorted(base_args - cur_args),
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Hard pre-flash safety gate for Lenovo Legion Y700 Gen 4 (elden) macOS 27.3")
    ap.add_argument("--config", type=Path, default=DEFAULT_CONFIG, help="Path to elden_config.toml")
    ap.add_argument("--boot-bin", type=Path, help="Path to BOOT.BIN (or kernelcollection) to verify")
    ap.add_argument("--profile", default="gpu_touch_wifi_usb_safe", help="Profile name in elden_config.toml")
    ap.add_argument("--diff-against", type=Path, help="Optional baseline BOOT.BIN for module/boot-arg diff")
    ap.add_argument("--boot-a", type=Path, help="Optional boot_a image to verify AVB Green Lock invariants")
    ap.add_argument("--xml", type=Path, help="Optional qdl XML to verify partition whitelist & protected LBA redline")
    ap.add_argument("--allow-boot-a", action="store_true", help="Allow XML to target boot_a (requires explicit opt-in)")
    ap.add_argument("--strict-caution", action="store_true", help="Treat caution modules as hard failures")
    ap.add_argument("--json", action="store_true", dest="as_json", help="Print machine-readable JSON summary")
    args = ap.parse_args()

    if not any((args.boot_bin, args.boot_a, args.xml)):
        ap.error("Provide at least one of --boot-bin, --boot-a, or --xml")

    with args.config.open("rb") as f:
        cfg = tomllib.load(f)

    all_errors: list[str] = []
    all_warnings: list[str] = []
    report: dict = {"profile": args.profile, "checks": {}}

    if args.boot_bin:
        errs, warns, info = check_boot_bin(args.boot_bin, cfg, args.profile, strict_caution=args.strict_caution)
        all_errors.extend(errs)
        all_warnings.extend(warns)
        report["checks"]["boot_bin"] = info
        if args.diff_against and info:
            if args.diff_against.is_file():
                report["checks"]["diff"] = diff_boot_bins(info, args.diff_against)
            else:
                all_warnings.append(f"Baseline for diff not found: {args.diff_against}")

    if args.boot_a:
        errs, meta = check_boot_a_avb(args.boot_a, cfg)
        all_errors.extend(errs)
        report["checks"]["boot_a"] = meta

    if args.xml:
        errs, progs = check_qdl_xml(args.xml, cfg, allow_boot_a=args.allow_boot_a)
        all_errors.extend(errs)
        report["checks"]["xml"] = {"path": str(args.xml), "programs": progs}

    report["warnings"] = all_warnings
    report["errors"] = all_errors
    report["passed"] = len(all_errors) == 0

    if args.as_json:
        print(json.dumps(report, indent=2, ensure_ascii=False))
    else:
        print(f"=== ELDEN PRE-FLASH GATE (profile={args.profile}) ===")
        if "boot_bin" in report["checks"] and report["checks"]["boot_bin"]:
            bi = report["checks"]["boot_bin"]
            print(f"[BOOT.BIN] {bi['path']}")
            print(f"  Size   : {bi['size']:,} B | SHA-256: {bi['sha256']}")
            print(f"  Drivers: {len(bi['drivers'])} org.erhai.driver.* bundles")
            print(f"  Args   : {bi['boot_args']}")
        if "diff" in report["checks"]:
            d = report["checks"]["diff"]
            print(f"[DIFF vs {Path(d['baseline_path']).name}] size_delta={d['size_delta_bytes']:+,} B")
            print(f"  +drivers: {d['added_drivers']}")
            print(f"  -drivers: {d['removed_drivers']}")
            print(f"  +args   : {d['added_boot_args']}")
            print(f"  -args   : {d['removed_boot_args']}")
        if "boot_a" in report["checks"] and report["checks"]["boot_a"]:
            ba = report["checks"]["boot_a"]
            print(f"[boot_a] {ba['path']} | rb={ba['rollback_index']} flags={ba['flags']} loc={ba['rollback_location']} pk={ba['pubkey_sha1'][:12]}...")
        if "xml" in report["checks"]:
            progs = report["checks"]["xml"]["programs"]
            print(f"[qdl XML] {args.xml} ({len(progs)} <program> entries): " +
                  ", ".join(f"{p['label']}(LUN{p['lun']}:{p['start_sector']}+{p['num_sectors']})" for p in progs))
        for w in all_warnings:
            print(f"  [WARN] {w}")
        for e in all_errors:
            print(f"  [FAIL] {e}")
        print("RESULT:", "PASS ✅" if report["passed"] else "FAIL ❌ (FLASH BLOCKED)")

    return 0 if report["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
