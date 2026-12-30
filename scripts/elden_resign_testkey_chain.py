#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Zero-downgrade AOSP-testkey AVB chain builder for locked-BL TB322FC (.259 / .358+).

Instead of performing a risky full-ROM downgrade from Android 16 ZUXOS 1.5.10.259/.358
to Android 15 1.1.11.073, this tool implements the LUN4-only testkey root-of-trust
transition (proven by LTBox PR #96 & Issues #86/#87 on TB322FC .259):

  - Keeps .259/.358 XBL, TZ, HYP, modem, vendor, super, userdata, metadata, recovery_a,
    and LUN0 sda1..sda15 (including vbmeta_system_a on LUN0 sda12) 100% UNTOUCHED.
  - Rebuilds `vbmeta_a` (LUN4, 64 KiB) signed at top level with AOSP testkey_rsa4096
    (2597c218...), updating ONLY the `boot` chain descriptor (loc 3) to AOSP testkey
    while keeping `vbmeta_system` (loc 2, Lenovo OEM 8fcb864f...), `recovery` (loc 1,
    Lenovo OEM 8fcb864f...), all hash/hashtree descriptors, props, flags=0, and
    rollback_index=0 byte-for-byte intact.
  - Signs `boot_a` (LUN4, 96 MiB) with AOSP testkey_rsa4096 inheriting the stock .259
    boot_a rollback_index (e.g. 1738713600) and props:
      * Stage A (Android smoke test, omit --raw-esp-boot): re-signs stock .259 boot_a
        payload so you can verify locked-BL green boot on stock .259 Android first!
      * Stage B (macOS UEFI boot, pass --raw-esp-boot): signs boot-elden-esp-raw.img
        to boot UniXNU -> macOS directly on .259 without downgrading Android.
  - Verifies the supplied testkey `abl.elf` (from .073/.096/.138) embeds AOSP testkey
    2597c218... via static PE analysis before staging it.
  - Optionally parses the device's own `gpt_main4.bin` or `rawprogram4.xml` to emit
    strictly LUN4-ONLY QDL XMLs (`flash_testkey_chain_lun4.xml` with `abl_a` LAST,
    plus `restore_stock_lun4.xml` for instant 3-partition rollback).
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
import xml.etree.ElementTree as ET

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

SCRIPT_DIR = Path(__file__).resolve().parent


def _load_sibling(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPT_DIR / filename)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


sign_mod = _load_sibling("elden_sign_boot", "elden-sign-boot.py")
diag_mod = _load_sibling("elden_avb_downgrade_diag", "elden_avb_downgrade_diag.py")
boot_img_mod = _load_sibling("elden_boot_image", "elden_boot_image.py")

AOSP_TESTKEY_SHA1 = sign_mod.EXPECTED_PUBKEY_SHA1
SECTOR_SIZE = 4096


def round_up(val: int, align: int) -> int:
    return ((val + align - 1) // align) * align


def _parse_avb0_raw(blob: bytes) -> dict:
    if len(blob) < 256 or blob[:4] != b"AVB0":
        raise ValueError("Input vbmeta does not start with AVB0 magic")
    (
        _magic,
        maj,
        minv,
        auth_sz,
        aux_sz,
        alg,
        h_off,
        h_sz,
        s_off,
        s_sz,
        pk_off,
        pk_sz,
        pkm_off,
        pkm_sz,
        desc_off,
        desc_sz,
        rb,
        flags,
        rb_loc,
    ) = struct.unpack_from(">4sIIQQIQQQQQQQQQQQII", blob, 0)
    if 256 + auth_sz + aux_sz > len(blob):
        raise ValueError("AVB0 auth/aux exceeds image length")
    auth = blob[256 : 256 + auth_sz]
    aux = blob[256 + auth_sz : 256 + auth_sz + aux_sz]
    rel_str = blob[128:175]
    pkm = aux[pkm_off : pkm_off + pkm_sz] if pkm_sz > 0 else b""
    pk = aux[pk_off : pk_off + pk_sz] if pk_sz > 0 else b""

    descs: list[tuple[int, bytes]] = []
    pos = desc_off
    end = desc_off + desc_sz
    while pos + 16 <= end:
        tag, nb = struct.unpack_from(">QQ", aux, pos)
        body = aux[pos + 16 : pos + 16 + nb]
        if len(body) != nb:
            raise ValueError(f"Truncated AVB descriptor at offset {pos}")
        descs.append((tag, body))
        pos += 16 + nb

    return {
        "maj": maj,
        "minv": minv,
        "alg": alg,
        "rb": rb,
        "flags": flags,
        "rb_loc": rb_loc,
        "rel_str": rel_str,
        "auth": auth,
        "aux": aux,
        "pk": pk,
        "pkm": pkm,
        "descs": descs,
        "h_off": h_off,
        "h_sz": h_sz,
        "s_off": s_off,
        "s_sz": s_sz,
    }


def rebuild_vbmeta_override_chains(
    stock_vbmeta_path: Path,
    out_vbmeta_path: Path,
    key_path: Path,
    override_chains: set[str] | None = None,
) -> dict:
    """Rebuild vbmeta.img signed with AOSP testkey_rsa4096, overriding only selected chain keys."""
    override_set = set(override_chains or {"boot"})
    stock_bytes = stock_vbmeta_path.read_bytes()
    if len(stock_bytes) < 4096 or len(stock_bytes) % SECTOR_SIZE != 0:
        raise ValueError(
            f"Unexpected vbmeta size {len(stock_bytes)} (expected 4096-aligned, typically 65536 B)"
        )

    parsed = _parse_avb0_raw(stock_bytes)
    if parsed["flags"] != 0:
        raise ValueError(
            f"Refusing non-zero stock vbmeta flags={parsed['flags']} (green-lock requires flags=0)"
        )

    priv = serialization.load_pem_private_key(key_path.read_bytes(), password=None)
    if not isinstance(priv, rsa.RSAPrivateKey):
        raise ValueError("AVB key must be an RSA private key")
    pub_avb = sign_mod.encode_avb_pubkey(priv.public_key())
    pub_sha1 = hashlib.sha1(pub_avb).hexdigest()
    if pub_sha1 != AOSP_TESTKEY_SHA1:
        raise ValueError(
            f"Refusing non-AOSP testkey {pub_sha1} (expected {AOSP_TESTKEY_SHA1})"
        )

    new_desc_buf = bytearray()
    overridden: list[str] = []
    preserved_chains: dict[str, str] = {}

    for tag, body in parsed["descs"]:
        if tag == 4 and len(body) >= 76:
            loc, pn_len, cpk_len, cflags = struct.unpack_from(">IIII", body, 0)
            pname = body[76 : 76 + pn_len].decode("utf-8", "replace")
            old_cpk = body[76 + pn_len : 76 + pn_len + cpk_len]
            if pname in override_set:
                pn_bytes = pname.encode("utf-8")
                new_body = (
                    struct.pack(">IIII", loc, len(pn_bytes), len(pub_avb), cflags)
                    + (b"\x00" * 60)
                    + pn_bytes
                    + pub_avb
                )
                pad_len = round_up(len(new_body), 8) - len(new_body)
                new_body += b"\x00" * pad_len
                new_desc_buf.extend(struct.pack(">QQ", 4, len(new_body)) + new_body)
                overridden.append(pname)
                continue
            preserved_chains[pname] = hashlib.sha1(old_cpk).hexdigest()
        # Copy all non-overridden descriptors verbatim
        new_desc_buf.extend(struct.pack(">QQ", tag, len(body)) + body)

    missing = sorted(override_set - set(overridden))
    if missing:
        raise ValueError(f"Stock vbmeta does not contain chain descriptor(s): {', '.join(missing)}")

    desc_off = 0
    desc_sz = len(new_desc_buf)
    pk_off = desc_sz
    pk_sz = len(pub_avb)
    pkm_off = pk_off + pk_sz
    pkm_sz = len(parsed["pkm"])
    raw_aux = bytes(new_desc_buf) + pub_avb + parsed["pkm"]
    aux_sz = round_up(len(raw_aux), 64)
    aux_block = raw_aux.ljust(aux_sz, b"\x00")

    h_off, h_sz = 0, 32
    s_off, s_sz = 32, 512
    auth_sz = round_up(h_sz + s_sz, 64)  # 576 B

    hdr = bytearray(256)
    struct.pack_into(
        ">4sIIQQIQQQQQQQQQQQII",
        hdr,
        0,
        b"AVB0",
        parsed["maj"],
        parsed["minv"],
        auth_sz,
        aux_sz,
        2,  # AVB_ALGORITHM_TYPE_SHA256_RSA4096
        h_off,
        h_sz,
        s_off,
        s_sz,
        pk_off,
        pk_sz,
        pkm_off,
        pkm_sz,
        desc_off,
        desc_sz,
        parsed["rb"],
        0,  # flags=0 (strict green-lock verification)
        parsed["rb_loc"],
    )
    hdr[128:175] = parsed["rel_str"]

    signed_payload = bytes(hdr) + aux_block
    digest = hashlib.sha256(signed_payload).digest()
    signature = priv.sign(signed_payload, padding.PKCS1v15(), hashes.SHA256())
    if len(signature) != 512:
        raise ValueError(f"Unexpected RSA-4096 signature length {len(signature)}")
    auth_block = (digest + signature).ljust(auth_sz, b"\x00")

    out_blob = bytes(hdr) + auth_block + aux_block
    if len(out_blob) > len(stock_bytes):
        raise ValueError(
            f"Rebuilt vbmeta ({len(out_blob)} B) exceeds stock partition size ({len(stock_bytes)} B)"
        )
    out_padded = out_blob.ljust(len(stock_bytes), b"\x00")
    out_vbmeta_path.parent.mkdir(parents=True, exist_ok=True)
    out_vbmeta_path.write_bytes(out_padded)

    # Cryptographic self-verification
    verify_vbmeta_image(
        out_vbmeta_path,
        expected_pubkey_sha1=AOSP_TESTKEY_SHA1,
        expected_rollback=parsed["rb"],
        expected_chain_keys={
            **preserved_chains,
            **{name: AOSP_TESTKEY_SHA1 for name in overridden},
        },
        expected_size=len(stock_bytes),
    )

    return {
        "path": out_vbmeta_path.name,
        "size": len(out_padded),
        "sha256": hashlib.sha256(out_padded).hexdigest(),
        "stock_pubkey_sha1": hashlib.sha1(parsed["pk"]).hexdigest() if parsed["pk"] else None,
        "new_pubkey_sha1": pub_sha1,
        "rollback_index": parsed["rb"],
        "flags": 0,
        "overridden_chains": overridden,
        "preserved_chains": preserved_chains,
        "descriptor_count": len(parsed["descs"]),
    }


def verify_vbmeta_image(
    vbmeta_path: Path,
    expected_pubkey_sha1: str,
    expected_rollback: int,
    expected_chain_keys: dict[str, str],
    expected_size: int | None = None,
) -> dict:
    """Verify RSA-4096 signature, auth SHA-256, flags=0, rollback, and chain pubkeys."""
    data = vbmeta_path.read_bytes()
    if expected_size is not None and len(data) != expected_size:
        raise ValueError(f"vbmeta size {len(data)} != expected {expected_size}")
    p = _parse_avb0_raw(data)
    if p["alg"] != 2:
        raise ValueError(f"vbmeta algorithm {p['alg']} != SHA256_RSA4096 (2)")
    if p["flags"] != 0:
        raise ValueError(f"vbmeta flags {p['flags']} != 0")
    if p["rb"] != expected_rollback:
        raise ValueError(f"vbmeta rollback_index {p['rb']} != {expected_rollback}")

    pk_sha1 = hashlib.sha1(p["pk"]).hexdigest() if p["pk"] else ""
    if pk_sha1 != expected_pubkey_sha1:
        raise ValueError(f"vbmeta pubkey {pk_sha1} != {expected_pubkey_sha1}")

    signed_payload = data[:256] + p["aux"]
    stored_hash = p["auth"][p["h_off"] : p["h_off"] + p["h_sz"]]
    signature = p["auth"][p["s_off"] : p["s_off"] + p["s_sz"]]
    if hashlib.sha256(signed_payload).digest() != stored_hash:
        raise ValueError("vbmeta auth SHA-256 mismatch")

    pub = rsa.RSAPublicNumbers(65537, int.from_bytes(p["pk"][8:520], "big")).public_key()
    pub.verify(signature, signed_payload, padding.PKCS1v15(), hashes.SHA256())

    actual_chains: dict[str, str] = {}
    for tag, body in p["descs"]:
        if tag == 4 and len(body) >= 76:
            _loc, pn_len, cpk_len, _cf = struct.unpack_from(">IIII", body, 0)
            pname = body[76 : 76 + pn_len].decode("utf-8", "replace")
            cpk = body[76 + pn_len : 76 + pn_len + cpk_len]
            actual_chains[pname] = hashlib.sha1(cpk).hexdigest()

    for pname, exp_sha1 in expected_chain_keys.items():
        got = actual_chains.get(pname)
        if got != exp_sha1:
            raise ValueError(f"vbmeta chain '{pname}' key {got} != expected {exp_sha1}")

    return {"verified": True, "pubkey_sha1": pk_sha1, "chains": actual_chains}


def _extract_lun4_partitions_from_gpt(gpt_path: Path) -> dict[str, tuple[int, int]]:
    data = gpt_path.read_bytes()
    if len(data) < SECTOR_SIZE * 2 or data[SECTOR_SIZE : SECTOR_SIZE + 8] != b"EFI PART":
        raise ValueError(f"Invalid LUN4 GPT header in {gpt_path}")
    num_entries, entry_sz = struct.unpack_from("<II", data, SECTOR_SIZE + 80)
    entries_lba = struct.unpack_from("<Q", data, SECTOR_SIZE + 72)[0]
    base = entries_lba * SECTOR_SIZE
    out: dict[str, tuple[int, int]] = {}
    for i in range(num_entries):
        off = base + i * entry_sz
        if off + 128 > len(data):
            break
        if data[off : off + 16] == b"\x00" * 16:
            continue
        first_lba, last_lba = struct.unpack_from("<QQ", data, off + 32)
        name = data[off + 56 : off + 128].decode("utf-16-le", "replace").rstrip("\x00")
        out[name] = (first_lba, last_lba - first_lba + 1)
    return out


def _extract_lun4_partitions_from_xml(xml_path: Path) -> dict[str, tuple[int, int]]:
    root = ET.parse(xml_path).getroot()
    out: dict[str, tuple[int, int]] = {}
    for elem in root.iter("program"):
        if elem.attrib.get("physical_partition_number") != "4":
            continue
        label = elem.attrib.get("label", "")
        if not label:
            continue
        try:
            start = int(elem.attrib["start_sector"])
            num = int(elem.attrib["num_partition_sectors"])
        except (KeyError, ValueError):
            continue
        out[label] = (start, num)
    return out


def _write_lun4_qdl_xml(
    out_xml: Path,
    entries: list[tuple[str, str, int, int]],
) -> None:
    """Emit a strictly LUN4-only QDL XML (compatible with qdl v2.9.1)."""
    lines = ['<?xml version="1.0" ?>', "<data>"]
    for label, filename, start_sector, num_sectors in entries:
        lines.append(
            f'  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" '
            f'filename="{filename}" label="{label}" '
            f'num_partition_sectors="{num_sectors}" partofsingleimage="false" '
            f'physical_partition_number="4" readbackverify="false" sparse="false" '
            f'start_byte_hex="{hex(start_sector * SECTOR_SIZE)}" '
            f'start_sector="{start_sector}" />'
        )
    lines.append("</data>")
    out_xml.write_text("\n".join(lines) + "\n", encoding="utf-8")


def _sign_boot_inheriting_stock(
    payload_bytes: bytes,
    out_boot_path: Path,
    avb_key_path: Path,
    stock_boot_info: dict,
) -> dict:
    """Sign a 96 MiB boot_a image with AOSP testkey inheriting verified stock props & rollback_index."""
    non_key_issues = [it for it in stock_boot_info["issues"] if it["code"] != "pubkey_mismatch"]
    if non_key_issues:
        summary = "; ".join(it["message"] for it in non_key_issues)
        raise ValueError(f"Reference stock boot_a failed structural/crypto validation: {summary}")
    if not stock_boot_info["signature_valid"] or not stock_boot_info["payload_hash_valid"]:
        raise ValueError("Reference stock boot_a RSA signature or payload hash is invalid")

    target_rb = int(stock_boot_info["rollback_index"])
    priv = serialization.load_pem_private_key(avb_key_path.read_bytes(), password=None)
    if not isinstance(priv, rsa.RSAPrivateKey):
        raise ValueError("AVB key must be an RSA private key")
    pk_blob = sign_mod.encode_avb_pubkey(priv.public_key())
    if hashlib.sha1(pk_blob).hexdigest() != AOSP_TESTKEY_SHA1:
        raise ValueError("Provided private key does NOT match expected AOSP testkey!")

    orig_size = len(payload_bytes)
    vb_off = round_up(orig_size, SECTOR_SIZE)
    salt = hashlib.sha256(b"elden-boot-salt:" + payload_bytes[:4096] + struct.pack(">Q", orig_size)).digest()
    desc_blob = sign_mod.make_hash_desc("boot", payload_bytes, salt)
    for k, v in stock_boot_info["props"].items():
        desc_blob += sign_mod.make_prop_desc(k, v)

    aux_raw = desc_blob + pk_blob
    aux_sz = round_up(len(aux_raw), 64)
    aux = aux_raw.ljust(aux_sz, b"\x00")
    auth_sz = round_up(32 + 512, 64)  # 576 B
    release = b"avbtool 1.3.0".ljust(48, b"\x00")
    header = struct.pack(
        ">4sIIQQIQQQQQQQQQQQII48s80s",
        b"AVB0", 1, 0,
        auth_sz, aux_sz, sign_mod.EXPECTED_ALG,
        0, 32, 32, 512,
        len(desc_blob), len(pk_blob), 0, 0,
        0, len(desc_blob),
        target_rb, sign_mod.EXPECTED_FLAGS, sign_mod.EXPECTED_LOCATION,
        release, b"\x00" * 80,
    )
    signed_payload = header + aux
    h_digest = hashlib.sha256(signed_payload).digest()
    sig = priv.sign(signed_payload, padding.PKCS1v15(), hashes.SHA256())
    vbmeta_blob = header + (h_digest + sig).ljust(auth_sz, b"\x00") + aux
    vb_len = len(vbmeta_blob)

    if vb_off + vb_len + 64 > sign_mod.PARTITION_BYTES:
        raise ValueError(f"Payload too large ({orig_size} B) to fit in 96 MiB boot_a with AVB footer")

    footer = struct.pack(">4sIIQQQ28s", b"AVBf", 1, 0, orig_size, vb_off, vb_len, b"\x00" * 28)
    out = bytearray(sign_mod.PARTITION_BYTES)
    out[:orig_size] = payload_bytes
    out[vb_off : vb_off + vb_len] = vbmeta_blob
    out[-64:] = footer
    out_boot_path.parent.mkdir(parents=True, exist_ok=True)
    out_boot_path.write_bytes(out)

    verified = sign_mod.parse_avb_boot(out_boot_path, expected_rollback_index=target_rb)
    if verified["props"] != stock_boot_info["props"]:
        raise ValueError("Signed boot_a props mismatch reference stock boot_a")
    return verified


def build_testkey_chain_bundle(
    *,
    stock_vbmeta: Path,
    stock_boot: Path,
    testkey_abl: Path,
    avb_key: Path,
    out_dir: Path,
    raw_esp_boot: Path | None = None,
    gpt4: Path | None = None,
    rawprogram4: Path | None = None,
    slot: str = "a",
) -> dict:
    """Build and cryptographically verify the 3-partition LUN4 testkey bundle for slot _a or _b."""
    if slot not in ("a", "b"):
        raise ValueError(f"Unsupported Android slot {slot!r} (expected 'a' or 'b')")
    boot_part = f"boot_{slot}"
    vbmeta_part = f"vbmeta_{slot}"
    abl_part = f"abl_{slot}"
    out_dir.mkdir(parents=True, exist_ok=True)

    # 1. Verify supplied ABL embeds AOSP testkey (hard gate)
    abl_info = diag_mod.inspect_abl_image(testkey_abl)
    if not abl_info.get("linuxloader_found"):
        raise ValueError(f"Supplied --abl does not contain a valid LinuxLoader PE: {testkey_abl.name}")
    if abl_info.get("avb_key_sha1") != AOSP_TESTKEY_SHA1:
        raise ValueError(
            f"REFUSING --abl: embedded AVB key is {abl_info.get('avb_key_sha1')} "
            f"({abl_info.get('avb_key_class')}), MUST be AOSP testkey {AOSP_TESTKEY_SHA1} "
            "(from ZUXOS 1.1.11.073 / 1.5.10.096 / 1.5.10.138)."
        )

    # 2. Inspect stock boot_{slot} to inherit exact rollback_index & props (accepts OEM-signed stock boot)
    # The Android smoke image reuses the original payload, so it must pass output checks.
    stock_boot_info = sign_mod.inspect_avb_boot(
        stock_boot, expected_rollback_index=None, check_shim_payload=raw_esp_boot is None
    )
    if stock_boot_info["rollback_index"] is None or stock_boot_info["original_image_size"] is None:
        raise ValueError(f"Stock {boot_part} is missing valid AVB footer: {stock_boot_info['issues']}")

    # 3. Sign boot_{slot} payload (Stage A: stock Android payload; Stage B: macOS raw ESP boot / installer)
    out_boot = out_dir / f"{boot_part}_testkey.img"
    mode = "macos-esp" if raw_esp_boot is not None else "android-smoke"
    seed_meta: dict | None = None
    embedded_seed_summary: dict | None = None
    if raw_esp_boot is not None:
        payload_bytes, _ = sign_mod.repack_v2_to_gki_v4(raw_esp_boot.read_bytes())
        if boot_img_mod.boot_image_kind(raw_esp_boot) == "elden_installer":
            seed_prepared = boot_img_mod.prepare_installer_with_embedded_android_seed(
                payload_bytes, stock_boot, slot
            )
            if seed_prepared is not None:
                payload_bytes, seed_meta = seed_prepared
    else:
        orig_sz = int(stock_boot_info["original_image_size"])
        payload_bytes = stock_boot.read_bytes()[:orig_sz]

    boot_verify = _sign_boot_inheriting_stock(
        payload_bytes=payload_bytes,
        out_boot_path=out_boot,
        avb_key_path=avb_key,
        stock_boot_info=stock_boot_info,
    )
    if seed_meta is not None:
        boot_img_mod.embed_android_seed_into_signed_boot(out_boot, seed_meta)
        with tempfile.TemporaryDirectory(dir=out_dir) as check_td:
            extracted = boot_img_mod.extract_embedded_android_seed(out_boot, slot, Path(check_td) / "seed.img")
            if extracted is None or hashlib.sha256(extracted.read_bytes()).hexdigest() != seed_meta["uncompressed_sha256"]:
                raise ValueError("Embedded Android seed failed round-trip verification")
        boot_verify = sign_mod.parse_avb_boot(
            out_boot, expected_rollback_index=int(stock_boot_info["rollback_index"])
        )
        embedded_seed_summary = {k: v for k, v in seed_meta.items() if k != "container"}

    # 4. Rebuild vbmeta_{slot}: top-level AOSP testkey, ONLY `boot` chain -> AOSP testkey;
    #    `vbmeta_system` and `recovery` keep stock OEM chain keys untouched!
    out_vbmeta = out_dir / f"{vbmeta_part}_testkey.img"
    vbmeta_summary = rebuild_vbmeta_override_chains(
        stock_vbmeta_path=stock_vbmeta,
        out_vbmeta_path=out_vbmeta,
        key_path=avb_key,
        override_chains={"boot"},
    )

    # 5. Stage verified testkey abl_{slot}
    out_abl = out_dir / f"{abl_part}_testkey.elf"
    shutil.copyfile(testkey_abl, out_abl)

    # 6. Optional: emit strictly LUN4-only flash & rollback XMLs using device's own GPT4 / rawprogram4
    xml_info = None
    if gpt4 is not None or rawprogram4 is not None:
        if gpt4 is not None:
            lun4_map = _extract_lun4_partitions_from_gpt(gpt4)
        else:
            assert rawprogram4 is not None
            lun4_map = _extract_lun4_partitions_from_xml(rawprogram4)

        required = (boot_part, vbmeta_part, abl_part)
        missing = [p for p in required if p not in lun4_map]
        if missing:
            raise ValueError(f"LUN4 partition map missing required entries: {', '.join(missing)}")

        for part, fpath in ((boot_part, out_boot), (vbmeta_part, out_vbmeta), (abl_part, out_abl)):
            start, num = lun4_map[part]
            cap = num * SECTOR_SIZE
            if fpath.stat().st_size > cap:
                raise ValueError(
                    f"{part} image ({fpath.stat().st_size} B) exceeds LUN4 slot capacity ({cap} B)"
                )

        # Flash order: boot_{slot} -> vbmeta_{slot} -> abl_{slot} LAST
        flash_xml = out_dir / "flash_testkey_chain_lun4.xml"
        _write_lun4_qdl_xml(
            flash_xml,
            [
                (boot_part, out_boot.name, lun4_map[boot_part][0], lun4_map[boot_part][1]),
                (vbmeta_part, out_vbmeta.name, lun4_map[vbmeta_part][0], lun4_map[vbmeta_part][1]),
                (abl_part, out_abl.name, lun4_map[abl_part][0], lun4_map[abl_part][1]),
            ],
        )

        # Instant rollback XML (user places their stock backups in the same dir or adjusts filenames)
        restore_xml = out_dir / "restore_stock_lun4.xml"
        _write_lun4_qdl_xml(
            restore_xml,
            [
                (abl_part, f"stock_{abl_part}.elf", lun4_map[abl_part][0], lun4_map[abl_part][1]),
                (vbmeta_part, f"stock_{vbmeta_part}.img", lun4_map[vbmeta_part][0], lun4_map[vbmeta_part][1]),
                (boot_part, f"stock_{boot_part}.img", lun4_map[boot_part][0], lun4_map[boot_part][1]),
            ],
        )
        xml_info = {
            "flash_xml": flash_xml.name,
            "restore_xml": restore_xml.name,
            "slot": slot,
            "lun4_geometry": {
                p: {"start_sector": lun4_map[p][0], "num_sectors": lun4_map[p][1]}
                for p in required
            },
        }

    manifest = {
        "mode": mode,
        "slot": slot,
        "lun0_touched": False,
        "xbl_tz_downgraded": False,
        "boot_a": {
            "partition": boot_part,
            "file": out_boot.name,
            "size": boot_verify["size"],
            "sha256": boot_verify["sha256"],
            "rollback_index": boot_verify["rollback_index"],
            "pubkey_sha1": boot_verify["pubkey_sha1"],
            "signature_valid": boot_verify["signature_valid"],
            "payload_hash_valid": boot_verify["payload_hash_valid"],
            "embedded_android_seed": embedded_seed_summary,
        },
        "vbmeta_a": vbmeta_summary,
        "abl_a": {
            "partition": abl_part,
            "file": out_abl.name,
            "size": abl_info["size"],
            "sha256": abl_info["sha256"],
            "embedded_avb_key_sha1": abl_info["avb_key_sha1"],
            "rollback_protection": abl_info["rollback_protection"],
            "mbn": abl_info.get("mbn"),
        },
        "qdl_xml": xml_info,
    }
    (out_dir / "testkey_chain_manifest.json").write_text(
        json.dumps(manifest, indent=2) + "\n", encoding="utf-8"
    )
    return manifest


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description=(
            "Build a verified LUN4-only AOSP-testkey chain (boot_a + vbmeta_a + abl_a) "
            "for locked-BL TB322FC .259/.358 without downgrading XBL/TZ/super/userdata."
        )
    )
    parser.add_argument("--stock-vbmeta", type=Path, required=True, help="Stock .259/.358 vbmeta_a.img")
    parser.add_argument("--stock-boot", type=Path, required=True, help="Stock .259/.358 boot_a.img")
    parser.add_argument(
        "--abl",
        type=Path,
        required=True,
        help="AOSP-testkey abl.elf (from ZUXOS 1.1.11.073 / 1.5.10.096 / 1.5.10.138)",
    )
    _bundled_key = Path(__file__).resolve().parent.parent / "keys/aosp_testkey_rsa4096.pem"
    parser.add_argument(
        "--avb-key",
        type=Path,
        default=_bundled_key if _bundled_key.is_file() else None,
        help="Path to AOSP testkey_rsa4096.pem (defaults to bundled keys/aosp_testkey_rsa4096.pem)",
    )
    parser.add_argument("--out-dir", type=Path, required=True, help="Output staging directory")
    parser.add_argument(
        "--raw-esp-boot",
        type=Path,
        default=None,
        help=(
            "Optional macOS UEFI raw boot image (boot-elden-esp-raw.img). "
            "Omit for Stage A stock-.259 Android smoke test."
        ),
    )
    parser.add_argument("--slot", choices=("a", "b"), default="a", help="Active Android A/B slot on LUN4 (default: a)")
    parser.add_argument("--gpt4", type=Path, default=None, help="Device LUN4 gpt_main4.bin to emit LUN4 QDL XML")
    parser.add_argument(
        "--rawprogram4",
        type=Path,
        default=None,
        help="Official rawprogram4.xml to emit LUN4 QDL XML (alternative to --gpt4)",
    )

    args = parser.parse_args(argv)
    if args.avb_key is None or not args.avb_key.is_file():
        parser.error("AOSP testkey PEM not found; pass --avb-key <path/to/testkey_rsa4096.pem>")
    manifest = build_testkey_chain_bundle(
        stock_vbmeta=args.stock_vbmeta,
        stock_boot=args.stock_boot,
        testkey_abl=args.abl,
        avb_key=args.avb_key,
        out_dir=args.out_dir,
        raw_esp_boot=args.raw_esp_boot,
        gpt4=args.gpt4,
        rawprogram4=args.rawprogram4,
        slot=args.slot,
    )
    print(json.dumps(manifest, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
