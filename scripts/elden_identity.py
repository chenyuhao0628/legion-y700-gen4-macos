#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Per-device hardware identity (EFI/DARWIN/IDENTITY.BIN) generator, validator, and ESP guard.

Implements the exact 64-byte version 2 DRID layout parsed by DarwinBundle.c:
  offset  bytes  field
       0      4  magic "DRID"
       4      2  version (LE u16): 2
       6      2  zero
       8      8  ECID (/chosen/unique-chip-id, LE u64, non-zero)
      16      6  Wi-Fi MAC & NVRAM ROM (unicast, locally administered, non-zero)
      22      6  zero
      28     10  serial number (10 uppercase ASCII alphanumeric chars)
      38     17  MLB (17 uppercase ASCII alphanumeric chars)
      55      5  zero
      60      4  CRC-32 (IEEE 802.3, LE u32) of bytes 0..59

Invariant:
  Changing ECID invalidates IOPlatformUUID, Bluetooth link keys, Data Protection
  Keychain, and Apple FairPlay/ADI state. Once generated for a tablet, the file
  MUST be preserved across all ESP updates and NEVER committed to git.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import secrets
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

ESP_IDENTITY_PATH = "::/EFI/DARWIN/IDENTITY.BIN"
MAGIC = b"DRID"
VERSION = 2
IDENTITY_BYTES = 64
SERIAL_LEN = 10
MLB_LEN = 17
ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
_VALID_ASCII = frozenset(b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")
PLACEHOLDER_WIFI_MAC = bytes.fromhex("025049414e01")


def _valid_mac(mac: bytes) -> bool:
    return len(mac) == 6 and not (mac[0] & 1) and any(mac) and mac != PLACEHOLDER_WIFI_MAC


def _check_mac(mac: bytes) -> None:
    if not _valid_mac(mac):
        raise ValueError("Wi-Fi MAC must be a non-placeholder, non-zero unicast address")


def _check_token(value: str | bytes, length: int, label: str) -> bytes:
    raw = value.encode("ascii") if isinstance(value, str) else bytes(value)
    if len(raw) != length or any(b not in _VALID_ASCII for b in raw):
        raise ValueError(f"{label} must be {length} uppercase ASCII alphanumeric chars")
    return raw


def _random_token(length: int) -> str:
    return "".join(secrets.choice(ALPHABET) for _ in range(length))


def pack_identity(ecid: bytes, mac: bytes, serial: str | bytes, mlb: str | bytes) -> bytes:
    """Pack a 64-byte version 2 DRID IDENTITY.BIN record."""
    if len(ecid) != 8 or not any(ecid):
        raise ValueError("ECID must be 8 non-zero bytes")
    _check_mac(mac)
    serial_bytes = _check_token(serial, SERIAL_LEN, "serial")
    mlb_bytes = _check_token(mlb, MLB_LEN, "MLB")
    body = (
        MAGIC
        + struct.pack("<HH", VERSION, 0)
        + bytes(ecid)
        + bytes(mac)
        + bytes(6)
        + serial_bytes
        + mlb_bytes
        + bytes(5)
    )
    crc = zlib.crc32(body) & 0xFFFFFFFF
    return body + struct.pack("<I", crc)


def _identity_fields(data: bytes) -> tuple[bytes, bytes, str, str]:
    """Verify the original checksum and every field except the replaceable MAC."""
    if len(data) != IDENTITY_BYTES or data[:4] != MAGIC:
        raise ValueError("Not a valid 64-byte DRID identity record")
    ver, reserved = struct.unpack_from("<HH", data, 4)
    if ver != VERSION or reserved != 0 or any(data[22:28]) or any(data[55:60]):
        raise ValueError("Unsupported DRID version or non-zero reserved bytes")
    expected_crc = struct.unpack_from("<I", data, 60)[0]
    actual_crc = zlib.crc32(data[:60]) & 0xFFFFFFFF
    if expected_crc != actual_crc:
        raise ValueError(f"CRC-32 mismatch (got 0x{actual_crc:08x}, expected 0x{expected_crc:08x})")
    ecid = bytes(data[8:16])
    mac = bytes(data[16:22])
    if not any(ecid):
        raise ValueError("ECID must be 8 non-zero bytes")
    serial = _check_token(data[28:38], SERIAL_LEN, "serial").decode("ascii")
    mlb = _check_token(data[38:55], MLB_LEN, "MLB").decode("ascii")
    return ecid, mac, serial, mlb


def unpack_identity(data: bytes) -> tuple[bytes, bytes, str, str]:
    fields = _identity_fields(data)
    _check_mac(fields[1])
    return fields


def _random_mac() -> bytes:
    while True:
        mac = bytearray(secrets.token_bytes(6))
        mac[0] = (mac[0] | 0x02) & ~0x01
        if mac != PLACEHOLDER_WIFI_MAC:
            return bytes(mac)


def generate_identity() -> bytes:
    """Generate a fresh per-device DRID v2 identity with locally administered unicast MAC."""
    ecid = bytes(8)
    while not any(ecid):
        ecid = secrets.token_bytes(8)
    return pack_identity(ecid, _random_mac(), _random_token(SERIAL_LEN), _random_token(MLB_LEN))


def recover_identity(primary: bytes | None, backup: bytes | None) -> tuple[str, bytes] | None:
    """Only trust a MAC repair after validating the unmodified DRID record."""
    repair = None
    for action, raw in (("preserved", primary), ("restored_from_backup", backup)):
        if not raw:
            continue
        try:
            ecid, mac, serial, mlb = _identity_fields(raw)
        except ValueError:
            continue
        core = (ecid, serial, mlb)
        if repair is not None and core != repair:
            # A different tablet's backup must never replace a recoverable live identity.
            continue
        if _valid_mac(mac):
            return action, raw
        repair = core
    if repair is not None:
        ecid, serial, mlb = repair
        return "repaired_mac", pack_identity(ecid, _random_mac(), serial, mlb)
    return None


def read_from_esp(esp_fat: Path) -> bytes | None:
    """Extract ::/EFI/DARWIN/IDENTITY.BIN from an ESP FAT image if present."""
    if not shutil.which("mcopy"):
        raise RuntimeError("mcopy (mtools) is required to read ESP FAT images")
    with tempfile.TemporaryDirectory() as td:
        out = Path(td) / "IDENTITY.BIN"
        proc = subprocess.run(
            ["mcopy", "-n", "-i", str(esp_fat), ESP_IDENTITY_PATH, str(out)],
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0 or not out.is_file():
            return None
        return out.read_bytes()


def write_to_esp(esp_fat: Path, data: bytes) -> None:
    """Write validated IDENTITY.BIN into ::/EFI/DARWIN/IDENTITY.BIN in esp.fat."""
    unpack_identity(data)
    if not shutil.which("mcopy"):
        raise RuntimeError("mcopy (mtools) is required to write ESP FAT images")
    with tempfile.TemporaryDirectory() as td:
        src = Path(td) / "IDENTITY.BIN"
        src.write_bytes(data)
        subprocess.run(
            ["mcopy", "-o", "-i", str(esp_fat), str(src), ESP_IDENTITY_PATH],
            check=True,
        )


def _write_private_file(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        tmp.write(data)
        tmp.flush()
        os.fsync(tmp.fileno())
    os.replace(tmp.name, path)


def fingerprint(data: bytes) -> str:
    """Return a non-reversible SHA-256[:12] fingerprint safe for logs."""
    return hashlib.sha256(data).hexdigest()[:12]


def ensure_identity(store_path: Path, esp_fat: Path | None = None, create_if_missing: bool = True) -> tuple[str, bytes]:
    """Ensure a persistent per-device identity exists and is synced to esp_fat without ever rotating an existing ECID.

    Precedence (strictly anti-rotation):
      1. Existing valid IDENTITY.BIN already inside esp_fat (also backed up to store_path if missing)
      2. Existing valid IDENTITY.BIN at store_path (injected into esp_fat if esp_fat lacks it)
      3. Newly generated IDENTITY.BIN saved to store_path (mode 0600) and injected into esp_fat
    """
    esp_data: bytes | None = None
    if esp_fat is not None and esp_fat.is_file():
        esp_data = read_from_esp(esp_fat)

    store_data: bytes | None = None
    if store_path.is_file():
        store_data = store_path.read_bytes()

    # A host store may belong to another tablet. Permit only a MAC-only
    # difference with intact checksums on both sides, never a change of device.
    records = [raw for raw in (esp_data, store_data) if raw is not None]
    fields = [_identity_fields(raw) for raw in records]
    if any(not _valid_mac(mac) for _, mac, _, _ in fields):
        if len({(ecid, serial, mlb) for ecid, _, serial, mlb in fields}) != 1:
            raise ValueError("IDENTITY MISMATCH: refusing to replace the host or ESP identity")
        _, chosen = recover_identity(esp_data, store_data)
        for raw in records:
            if raw != chosen:
                _write_private_file(store_path.parent / "identity-originals" / (fingerprint(raw) + ".bin"), raw)
        if store_data != chosen:
            _write_private_file(store_path, chosen)
        if esp_fat is not None and esp_fat.is_file() and esp_data != chosen:
            write_to_esp(esp_fat, chosen)
            if read_from_esp(esp_fat) != chosen:
                raise RuntimeError("IDENTITY.BIN readback mismatch after repair")
        return "repaired_mac", chosen

    if esp_data is not None and store_data is not None:
        if esp_data != store_data:
            raise ValueError(
                f"IDENTITY MISMATCH: {esp_fat} ({fingerprint(esp_data)}) != {store_path} ({fingerprint(store_data)}). "
                "Refusing to overwrite ECID; resolve manually to avoid resetting Keychain/BT/Apple ID."
            )
        return "preserved_both", esp_data

    if esp_data is not None:
        _write_private_file(store_path, esp_data)
        return "backed_up_from_esp", esp_data

    if store_data is not None:
        if esp_fat is not None and esp_fat.is_file():
            write_to_esp(esp_fat, store_data)
            return "injected_from_store", store_data
        return "verified_store", store_data

    if not create_if_missing:
        raise FileNotFoundError(f"No IDENTITY.BIN found in {store_path} or {esp_fat}")

    fresh = generate_identity()
    _write_private_file(store_path, fresh)
    if esp_fat is not None and esp_fat.is_file():
        write_to_esp(esp_fat, fresh)
        return "generated_and_injected", fresh
    return "generated", fresh


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_ens = sub.add_parser("ensure", help="Ensure persistent IDENTITY.BIN exists and sync into esp.fat without rotation")
    p_ens.add_argument("--file", type=Path, required=True, help="Local persistent backup path (outside git)")
    p_ens.add_argument("--esp-fat", type=Path, default=None, help="Optional stage2b/esp.fat to inspect/inject")
    p_ens.add_argument("--no-create", action="store_true", help="Fail instead of generating a new identity if missing")

    p_ver = sub.add_parser("verify", help="Validate DRID v2 IDENTITY.BIN in a file and/or esp.fat")
    p_ver.add_argument("--file", type=Path, default=None, help="Path to IDENTITY.BIN")
    p_ver.add_argument("--esp-fat", type=Path, default=None, help="Path to esp.fat")

    args = ap.parse_args()

    if args.cmd == "ensure":
        action, data = ensure_identity(args.file, args.esp_fat, create_if_missing=not args.no_create)
        print(f"IDENTITY.BIN OK ({action}, sha256={fingerprint(data)}, bytes={len(data)})")
        return 0

    if args.cmd == "verify":
        checked = 0
        if args.file is not None:
            data = args.file.read_bytes()
            unpack_identity(data)
            print(f"PASS file {args.file.name} (DRID v2, sha256={fingerprint(data)})")
            checked += 1
        if args.esp_fat is not None:
            data = read_from_esp(args.esp_fat)
            if data is None:
                print(f"FAIL {args.esp_fat} missing {ESP_IDENTITY_PATH}", file=sys.stderr)
                return 1
            unpack_identity(data)
            print(f"PASS esp {args.esp_fat.name}:{ESP_IDENTITY_PATH} (DRID v2, sha256={fingerprint(data)})")
            checked += 1
        if checked == 0:
            ap.error("Provide --file and/or --esp-fat")
        return 0

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
