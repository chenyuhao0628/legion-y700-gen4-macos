#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Build and verify EFI/DARWIN/erhai-sensors.pack (SSCPACK1) for Lenovo Legion Y700 Gen 4 (TB322FC / elden).

Why this tool exists (Pitfall #82):
  Sm8750Sensors (drivers/soc/sensors/Sm8750Sensors/Sm8750Sensors.cpp) refuses to start its
  FastRPC file service unless `EFI/DARWIN/erhai-sensors.pack` is present and valid on `macos_esp`.
  Without it, ADSP QMI SNS (0x190) never receives `/vendor/etc/sensors/sns_reg_config`,
  `/vendor/etc/sensors/config/json.lst`, or `/sys/devices/soc0/*`, leaving accelerometer
  auto-rotation (`sm8750-rotated`) and ALS auto-brightness permanently inactive on fresh installs.

Upstream `drivers/soc/sensors/make-erhai-sensor-pack.py` hard-requires OnePlus `/odm/etc/sensor/config/json_list`
and mandatory `--persist` + `--soc0` directories. TB322FC (`elden`) uses Lenovo's
`/vendor/etc/sensors/config/json.lst` (no `odm-config`) and can be built offline on macOS/Linux hosts
using the verified TB322FC SM8750P `soc0` attributes plus optional per-device `persist` (`sda6`) calibration.

Usage:
  # Build from extracted/mounted TB322FC vendor_a (+ optional persist sda6 for factory IMU calibration):
  python3 scripts/elden_sensor_pack.py build \\
    --vendor-dir /path/to/vendor_a \\
    --persist-dir /path/to/persist \\
    --out /tmp/erhai-sensors.pack

  # Build without persist (uses stock sensor defaults from vendor_a/etc/sensors/config/json.lst):
  python3 scripts/elden_sensor_pack.py build \\
    --vendor-dir /path/to/vendor_a \\
    --out /tmp/erhai-sensors.pack

  # Inspect & validate an existing erhai-sensors.pack:
  python3 scripts/elden_sensor_pack.py inspect /tmp/erhai-sensors.pack
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import struct
import sys
import tempfile

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent

PACK_MAGIC = b"SSCPACK1"
HEADER_SIZE = 32
ENTRY_SIZE = 24
SSP_DIRECTORY = 1
MAX_ENTRIES = 8192
MAX_NAMES = 0x100000
MAX_PACK = 4 << 20

SOC_ATTRS: tuple[str, ...] = (
    "hw_platform",
    "platform_subtype",
    "platform_subtype_id",
    "platform_version",
    "soc_id",
    "revision",
)

# Verified live on Lenovo Legion Y700 Gen 4 (TB322FC / SM8750P / elden) for offline host builds
# when `/sys/devices/soc0` is not present (on-device Linux installer reads live `/sys/devices/soc0`).
TB322FC_DEFAULT_SOC0: dict[str, bytes] = {
    "hw_platform": b"MTP\n",
    "platform_subtype": b"Unknown\n",
    "platform_subtype_id": b"0\n",
    "platform_version": b"65536\n",
    "soc_id": b"639\n",
    "revision": b"2.0\n",
}

PERSIST_TOP_FILES: tuple[str, ...] = (
    "sns_reg_version",
    "parsed_file_list.csv",
    "file1",
    "file2",
)


def _read_regular_file(path: Path) -> bytes:
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"Expected a regular non-symlink file: {path}")
    return path.read_bytes()


def _add_regular_tree(files: dict[str, bytes], root: Path, prefix: str) -> int:
    if root.is_symlink() or not root.is_dir():
        raise ValueError(f"Expected a regular non-symlink directory: {root}")
    count = 0
    for path in sorted(root.rglob("*")):
        if path.is_symlink():
            raise ValueError(f"Symlinks are not accepted in sensor pack inputs: {path}")
        if path.is_dir():
            continue
        if path.name == ".DS_Store":
            continue
        rel = path.relative_to(root).as_posix()
        files[prefix.rstrip("/") + "/" + rel] = _read_regular_file(path)
        count += 1
    if count == 0:
        raise ValueError(f"Empty sensor input directory: {root}")
    return count


def pack_sscpack1(files: dict[str, bytes]) -> bytes:
    """Serialize `{absolute_posix_path: bytes}` into kernel-compatible SSCPACK1 bytes."""
    if not files:
        raise ValueError("Sensor pack has no files")

    directories: set[str] = {"/"}
    for raw_path in files:
        if not raw_path.startswith("/") or raw_path == "/":
            raise ValueError(f"Invalid pack member path (must be absolute file path): {raw_path!r}")
        parent = PurePosixPath(raw_path).parent
        while str(parent) != "/":
            directories.add(str(parent))
            parent = parent.parent

    clash = directories & set(files)
    if clash:
        raise ValueError("Path is both a file and a directory: " + ", ".join(sorted(clash)))

    names = sorted(directories | set(files), key=lambda text: text.encode("utf-8"))
    if len(names) > MAX_ENTRIES:
        raise ValueError(f"{len(names)} entries exceed Sm8750Sensors limit ({MAX_ENTRIES})")

    area_parts: list[bytes] = []
    offsets: dict[str, int] = {}
    cursor = 0
    for name in names:
        encoded = name.encode("utf-8")
        if len(encoded) >= 256:
            raise ValueError(f"Sensor pack path too long (>=256 B): {name}")
        offsets[name] = cursor
        area_parts.append(encoded + b"\x00")
        cursor += len(encoded) + 1
    area = b"".join(area_parts)
    if len(area) > MAX_NAMES:
        raise ValueError(f"{len(area)} bytes of names exceed Sm8750Sensors limit ({MAX_NAMES})")

    data_offset = HEADER_SIZE + ENTRY_SIZE * len(names) + len(area)
    table_parts: list[bytes] = []
    data_parts: list[bytes] = []
    for name in names:
        if name in directories:
            table_parts.append(struct.pack("<QQII", 0, 0, offsets[name], SSP_DIRECTORY))
        else:
            body = files[name]
            table_parts.append(struct.pack("<QQII", data_offset, len(body), offsets[name], 0))
            data_parts.append(body)
            data_offset += len(body)

    if data_offset > MAX_PACK:
        raise ValueError(f"Sensor pack ({data_offset:,} B) exceeds Sm8750Sensors 4 MiB limit ({MAX_PACK:,} B)")

    head = b"".join(table_parts) + area
    header = PACK_MAGIC + struct.pack("<IIQII", len(names), len(area), data_offset, sum(head) & 0xFFFFFFFF, 0)
    return header + head + b"".join(data_parts)


def resolve_vendor_sensors_root(path: Path) -> Path:
    """Locate the directory containing `sns_reg_config` (or `sns_reg.conf`) and `config/json.lst`."""
    base = path.resolve()
    candidates = (
        base,
        base / "etc/sensors",
        base / "vendor/etc/sensors",
        base / "sensors",
        base / "sensors_rom",
        base / "elden_sensors",
    )
    for cand in candidates:
        if not cand.is_dir():
            continue
        has_reg = (cand / "sns_reg_config").is_file() or (cand / "sns_reg.conf").is_file()
        has_lst = (cand / "config/json.lst").is_file()
        if has_reg and has_lst:
            return cand
    raise FileNotFoundError(
        f"Cannot locate TB322FC sensor config under {path} "
        "(expected sns_reg_config + config/json.lst, e.g. vendor_a/etc/sensors)"
    )


def resolve_persist_registry_root(path: Path) -> Path:
    """Locate the directory containing `registry/` (and optional `parsed_file_list.csv`)."""
    base = path.resolve()
    candidates = (
        base / "sensors/registry",
        base / "registry",
        base,
        base / "persist/sensors/registry",
        base / "mnt/vendor/persist/sensors/registry",
    )
    for cand in candidates:
        if not cand.is_dir() or cand.is_symlink():
            continue
        inner = cand / "registry"
        if inner.is_dir() and not inner.is_symlink():
            if any(p.is_file() for p in inner.iterdir()):
                return cand
    raise FileNotFoundError(
        f"Cannot locate persist sensors registry under {path} "
        "(expected <persist>/sensors/registry/registry/*)"
    )


def discover_sensor_inputs(
    *,
    fw_dir: Path | None = None,
    vendor_dir: Path | None = None,
    sensors_dir: Path | None = None,
    persist_dir: Path | None = None,
) -> tuple[Path | None, Path | None]:
    """Resolve explicit or auto-discovered (vendor_sensors_root, persist_registry_root) pairs."""
    found_vendor: Path | None = None
    for cand in (sensors_dir, vendor_dir, fw_dir):
        if cand is None or not cand.exists():
            continue
        try:
            found_vendor = resolve_vendor_sensors_root(cand)
            break
        except FileNotFoundError:
            if cand in (sensors_dir, vendor_dir):
                raise

    found_persist: Path | None = None
    for cand in (persist_dir, fw_dir):
        if cand is None or not cand.exists():
            continue
        try:
            found_persist = resolve_persist_registry_root(cand)
            break
        except FileNotFoundError:
            if cand == persist_dir:
                raise

    return found_vendor, found_persist


def inspect_sensor_pack(source: Path | bytes) -> dict:
    """Parse and validate an SSCPACK1 blob/file using the exact Sm8750Sensors loader contract."""
    data = source.read_bytes() if isinstance(source, Path) else bytes(source)
    errors: list[str] = []
    if len(data) < HEADER_SIZE:
        return {"ok": False, "errors": [f"Pack too short ({len(data)} B < {HEADER_SIZE} B)"], "size_bytes": len(data)}
    if len(data) > MAX_PACK:
        return {"ok": False, "errors": [f"Pack exceeds 4 MiB limit ({len(data):,} B)"], "size_bytes": len(data)}

    magic, count, name_bytes, total, checksum, pad = struct.unpack_from("<8sIIQII", data, 0)
    if magic != PACK_MAGIC:
        errors.append(f"Bad magic {magic!r} (expected {PACK_MAGIC!r})")
    if pad != 0:
        errors.append(f"Non-zero header padding ({pad:#x})")
    if count == 0 or count > MAX_ENTRIES:
        errors.append(f"Entry count {count} out of range 1..{MAX_ENTRIES}")
    if name_bytes == 0 or name_bytes > MAX_NAMES:
        errors.append(f"Name table size {name_bytes} out of range 1..{MAX_NAMES}")
    if total != len(data):
        errors.append(f"Header total {total} != actual size {len(data)}")

    table_bytes = count * ENTRY_SIZE
    head_end = HEADER_SIZE + table_bytes + name_bytes
    if head_end > len(data):
        errors.append(f"Header+table+names ({head_end}) exceeds pack size ({len(data)})")
        return {"ok": False, "errors": errors, "size_bytes": len(data)}

    head = data[HEADER_SIZE:head_end]
    actual_sum = sum(head) & 0xFFFFFFFF
    if actual_sum != checksum:
        errors.append(f"Header+table+names checksum {actual_sum:#010x} != expected {checksum:#010x}")

    names_start = HEADER_SIZE + table_bytes
    prev_name_bytes: bytes | None = None
    file_names: set[str] = set()
    dir_count = 0
    file_count = 0
    for i in range(count):
        off, sz, noff, flags = struct.unpack_from("<QQII", data, HEADER_SIZE + i * ENTRY_SIZE)
        if noff >= name_bytes:
            errors.append(f"Entry {i} name offset {noff} >= name_bytes {name_bytes}")
            break
        nul = data.find(b"\x00", names_start + noff, head_end)
        if nul < 0:
            errors.append(f"Entry {i} name is not NUL-terminated")
            break
        raw_name = data[names_start + noff : nul]
        if prev_name_bytes is not None and raw_name <= prev_name_bytes:
            errors.append(f"Entries are not strictly sorted at index {i}: {raw_name!r} <= {prev_name_bytes!r}")
            break
        prev_name_bytes = raw_name
        name = raw_name.decode("utf-8", errors="replace")
        if flags & SSP_DIRECTORY:
            dir_count += 1
        else:
            file_count += 1
            if off < head_end or off + sz > total:
                errors.append(f"Entry {i} ({name}) body [{off}..{off + sz}) outside [{head_end}..{total})")
                break
            file_names.add(name)

    has_reg_config = "/vendor/etc/sensors/sns_reg_config" in file_names
    has_lenovo_json_lst = "/vendor/etc/sensors/config/json.lst" in file_names
    has_oplus_json_list = "/odm/etc/sensor/config/json_list" in file_names
    has_soc_id = "/sys/devices/soc0/soc_id" in file_names
    registry_files = [n for n in file_names if n.startswith("/mnt/vendor/persist/sensors/registry/registry/")]
    vendor_json_files = [n for n in file_names if n.startswith("/vendor/etc/sensors/config/") and n.endswith(".json")]
    soc0_files = [n for n in file_names if n.startswith("/sys/devices/soc0/")]

    if not has_reg_config:
        errors.append("Missing required /vendor/etc/sensors/sns_reg_config")
    if not (has_lenovo_json_lst or has_oplus_json_list):
        errors.append("Missing required /vendor/etc/sensors/config/json.lst")
    if not has_soc_id:
        errors.append("Missing required /sys/devices/soc0/soc_id")
    if not has_lenovo_json_lst and has_oplus_json_list:
        errors.append("Pack contains OnePlus /odm/etc/sensor/config/json_list without Lenovo /vendor/etc/sensors/config/json.lst")

    return {
        "ok": not errors,
        "errors": errors,
        "size_bytes": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
        "entry_count": count,
        "dir_count": dir_count,
        "file_count": file_count,
        "has_reg_config": has_reg_config,
        "has_json_lst": has_lenovo_json_lst,
        "has_registry": bool(registry_files),
        "registry_file_count": len(registry_files),
        "vendor_json_count": len(vendor_json_files),
        "soc0_count": len(soc0_files),
        "has_soc0": has_soc_id,
    }


def build_elden_sensor_pack(
    *,
    vendor_sensors_root: Path,
    out_path: Path,
    persist_root: Path | None = None,
    soc0_dir: Path | None = None,
    allow_in_repo: bool = False,
) -> dict:
    """Build and atomically write a verified TB322FC `erhai-sensors.pack`."""
    out_abs = out_path.resolve()
    if not allow_in_repo and out_abs.is_relative_to(REPO_ROOT.resolve()):
        raise ValueError(
            f"Refusing to write private sensor pack inside git repository ({out_abs}); "
            "choose an output path outside the repo (e.g. /tmp/erhai-sensors.pack)"
        )

    sensors_root = resolve_vendor_sensors_root(vendor_sensors_root)
    reg_cfg = sensors_root / "sns_reg_config"
    if not reg_cfg.is_file():
        reg_cfg = sensors_root / "sns_reg.conf"

    files: dict[str, bytes] = {
        "/vendor/etc/sensors/sns_reg_config": _read_regular_file(reg_cfg),
    }
    _add_regular_tree(files, sensors_root / "config", "/vendor/etc/sensors/config")
    if "/vendor/etc/sensors/config/json.lst" not in files:
        raise ValueError(f"Missing /vendor/etc/sensors/config/json.lst under {sensors_root}")

    if persist_root is not None:
        reg_root = resolve_persist_registry_root(persist_root)
        prefix = "/mnt/vendor/persist/sensors/registry"
        _add_regular_tree(files, reg_root / "registry", prefix + "/registry")
        for top_name in PERSIST_TOP_FILES:
            top_file = reg_root / top_name
            if top_file.is_file() and not top_file.is_symlink():
                files[prefix + "/" + top_name] = _read_regular_file(top_file)

    soc0_source = "default_tb322fc"
    if soc0_dir is not None and soc0_dir.is_dir():
        live_loaded = 0
        for attr in SOC_ATTRS:
            p = soc0_dir / attr
            if p.is_file():
                raw = p.read_bytes()
                if raw and not raw.endswith(b"\n"):
                    raw += b"\n"
                files["/sys/devices/soc0/" + attr] = raw
                live_loaded += 1
            else:
                files["/sys/devices/soc0/" + attr] = TB322FC_DEFAULT_SOC0[attr]
        soc0_source = "live_sysfs" if live_loaded == len(SOC_ATTRS) else f"mixed({live_loaded}/{len(SOC_ATTRS)})"
    else:
        for attr in SOC_ATTRS:
            files["/sys/devices/soc0/" + attr] = TB322FC_DEFAULT_SOC0[attr]

    blob = pack_sscpack1(files)
    summary = inspect_sensor_pack(blob)
    if not summary["ok"]:
        raise ValueError("Internal sensor pack validation failed: " + "; ".join(summary["errors"]))

    out_abs.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".erhai-sensors-", dir=str(out_abs.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(blob)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp_path, 0o644)
        os.replace(tmp_path, out_abs)
    finally:
        tmp_path.unlink(missing_ok=True)

    summary["out_path"] = str(out_abs)
    summary["soc0_source"] = soc0_source
    summary["vendor_sensors_root"] = str(sensors_root)
    return summary


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    pb = sub.add_parser("build", help="Build TB322FC EFI/DARWIN/erhai-sensors.pack (SSCPACK1)")
    pb.add_argument(
        "--vendor-dir",
        type=Path,
        required=True,
        help="Path to extracted/mounted TB322FC vendor_a root OR vendor_a/etc/sensors directory",
    )
    pb.add_argument(
        "--persist-dir",
        type=Path,
        default=None,
        help="Optional path to TB322FC persist (sda6) root or persist/sensors/registry (preserves factory IMU calibration)",
    )
    pb.add_argument(
        "--soc0-dir",
        type=Path,
        default=None,
        help="Optional path to /sys/devices/soc0 (defaults to verified TB322FC SM8750P values when omitted)",
    )
    pb.add_argument("--out", type=Path, required=True, help="Output path outside git repo (e.g. /tmp/erhai-sensors.pack)")
    pb.add_argument("--json", action="store_true", help="Print JSON summary")

    pi = sub.add_parser("inspect", help="Inspect & validate an existing erhai-sensors.pack")
    pi.add_argument("pack", type=Path, help="Path to erhai-sensors.pack")
    pi.add_argument("--json", action="store_true", help="Print JSON summary")

    args = ap.parse_args(argv)

    if args.cmd == "build":
        try:
            summary = build_elden_sensor_pack(
                vendor_sensors_root=args.vendor_dir,
                out_path=args.out,
                persist_root=args.persist_dir,
                soc0_dir=args.soc0_dir,
            )
        except Exception as exc:
            print(f"FAIL ❌ {exc}", file=sys.stderr)
            return 1
        if args.json:
            print(json.dumps(summary, indent=2))
        else:
            reg_note = (
                f"registry={summary['registry_file_count']} files (factory IMU calibration included)"
                if summary["has_registry"]
                else "registry=none (stock json.lst defaults; pass --persist-dir to include factory IMU calibration)"
            )
            print(
                f"PASS ✅ Built {summary['out_path']} ({summary['size_bytes']:,} B, "
                f"{summary['file_count']} files, vendor_json={summary['vendor_json_count']}, "
                f"{reg_note}, soc0={summary['soc0_source']}, sha256={summary['sha256'][:12]}...)"
            )
        return 0

    if args.cmd == "inspect":
        if not args.pack.is_file():
            print(f"FAIL ❌ File not found: {args.pack}", file=sys.stderr)
            return 1
        summary = inspect_sensor_pack(args.pack)
        if args.json:
            print(json.dumps(summary, indent=2))
        elif summary["ok"]:
            print(
                f"PASS ✅ Valid TB322FC SSCPACK1: {args.pack} ({summary['size_bytes']:,} B, "
                f"{summary['file_count']} files / {summary['dir_count']} dirs, "
                f"vendor_json={summary['vendor_json_count']}, registry={summary['registry_file_count']}, "
                f"soc0={summary['soc0_count']}, sha256={summary['sha256'][:12]}...)"
            )
        else:
            print(f"FAIL ❌ Invalid erhai-sensors.pack ({args.pack}):", file=sys.stderr)
            for err in summary["errors"]:
                print(f"  - {err}", file=sys.stderr)
        return 0 if summary["ok"] else 1

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
