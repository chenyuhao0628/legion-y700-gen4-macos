#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit tests for first-time install tooling (elden_gpt_carve.py, prepare_stage2b.py, restore_android_boot.sh)."""
from __future__ import annotations

import importlib.util
import struct
import subprocess
import sys
import tempfile
import unittest
import uuid
import zlib
from pathlib import Path

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
BOARD_TOML = REPO_ROOT / "boards/elden/board.toml"


def _load_script_mod(name: str, rel: str):
    path = REPO_ROOT / rel
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


gpt_mod = _load_script_mod("elden_gpt_carve", "scripts/elden_gpt_carve.py")
s2b_mod = _load_script_mod("prepare_stage2b", "scripts/prepare_stage2b.py")
sign_mod = _load_script_mod("elden_sign_boot", "scripts/elden-sign-boot.py")
vr_mod = _load_script_mod("verify_release", "scripts/verify_release.py")


def _make_synthetic_stock_lun0_gpt(last_usable_lba: int) -> bytes:
    """Construct a valid 6-sector (24,576 B) stock TB322FC LUN0 primary GPT (sda1..sda16)."""
    sec = 4096
    mbr = bytearray(sec)
    mbr[450] = 0xEE  # Protective MBR type
    mbr[510:512] = b"\x55\xaa"

    prot = gpt_mod.load_protected_contract(BOARD_TOML)
    num_entries = 128
    entries = bytearray(4 * sec)
    basic_guid = uuid.UUID("EBD0A0A2-B9E5-4433-87C0-68B6B72699C7")
    disk_guid = uuid.UUID("11111111-2222-3333-4444-555555555555")

    for p in prot:
        idx = p["number"] - 1
        ug = uuid.uuid5(disk_guid, f"prot-{p['number']}-{p['name']}")
        ent = gpt_mod._pack_entry(basic_guid, ug, p["first"], p["last"], 0x1000000000000000, p["name"])
        entries[idx * 128 : (idx + 1) * 128] = ent

    # sda16: stock full-tail userdata
    u_guid = uuid.UUID("AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
    ent16 = gpt_mod._pack_entry(basic_guid, u_guid, 5_972_392, last_usable_lba, 0, "userdata")
    entries[15 * 128 : 16 * 128] = ent16

    entries_crc = zlib.crc32(entries) & 0xFFFFFFFF
    backup_lba = last_usable_lba + 5
    hdr_wo_crc = struct.pack(
        gpt_mod.GPT_HEADER_FMT,
        b"EFI PART",
        0x00010000,
        92,
        0,
        0,
        1,
        backup_lba,
        6,
        last_usable_lba,
        disk_guid.bytes_le,
        2,
        num_entries,
        128,
        entries_crc,
    )
    hdr_crc = zlib.crc32(hdr_wo_crc) & 0xFFFFFFFF
    hdr = (hdr_wo_crc[:16] + struct.pack("<I", hdr_crc) + hdr_wo_crc[20:]).ljust(sec, b"\x00")
    return bytes(mbr) + hdr + bytes(entries)


def _make_signed_avb_boot(path: Path, priv: rsa.RSAPrivateKey, rollback_index: int) -> None:
    """Create a synthetically signed 96 MiB AVB v1.0 boot_a image with arbitrary RSA-4096 key & rollback_index."""
    payload = b"ANDROID!" + b"\x42" * (64 * 1024 - 8)
    orig_size = len(payload)
    vb_off = sign_mod.round_up(orig_size, 4096)
    pk_blob = sign_mod.encode_avb_pubkey(priv.public_key())
    salt = b"\x11" * 32
    desc_blob = sign_mod.make_hash_desc("boot", payload, salt) + sign_mod.make_prop_desc("com.android.build.boot.os_version", "16")
    aux_raw = desc_blob + pk_blob
    aux_sz = sign_mod.round_up(len(aux_raw), 64)
    aux = aux_raw.ljust(aux_sz, b"\x00")
    auth_sz = sign_mod.round_up(32 + 512, 64)
    header = struct.pack(
        ">4sIIQQIQQQQQQQQQQQII48s80s",
        b"AVB0", 1, 0,
        auth_sz, aux_sz, 2,
        0, 32, 32, 512,
        len(desc_blob), len(pk_blob), 0, 0,
        0, len(desc_blob),
        rollback_index, 0, 0,
        b"avbtool 1.3.0".ljust(48, b"\x00"), b"\x00" * 80,
    )
    signed_payload = header + aux
    h_digest = sign_mod.hashlib.sha256(signed_payload).digest()
    sig = priv.sign(signed_payload, padding.PKCS1v15(), hashes.SHA256())
    auth = (h_digest + sig).ljust(auth_sz, b"\x00")
    vbmeta = header + auth + aux
    footer = struct.pack(">4sIIQQQ28s", b"AVBf", 1, 0, orig_size, vb_off, len(vbmeta), b"\x00" * 28)

    with path.open("wb") as f:
        f.truncate(sign_mod.PARTITION_BYTES)
        f.seek(0)
        f.write(payload)
        f.seek(vb_off)
        f.write(vbmeta)
        f.seek(sign_mod.PARTITION_BYTES - 64)
        f.write(footer)


class TestFirstInstallTools(unittest.TestCase):
    def test_gpt_carve_512g_and_256g_preserves_protected_sda1_to_sda15(self) -> None:
        # 1. 512 GB SKU (exact live-verified last_usable_lba = 123,871,226 -> 447.74 GiB macos at userdata_gib=1)
        stock_512 = _make_synthetic_stock_lun0_gpt(123_871_226)
        res_512 = gpt_mod.carve_lun0_gpt(stock_512, board_toml=BOARD_TOML, userdata_gib=1)
        self.assertEqual(len(res_512["primary_blob"]), 24576)  # Strictly LBA 0..5 ONLY!
        self.assertEqual(len(res_512["backup_blob"]), 20480)
        # sda1..sda15 raw 128-byte entries must be 100% byte-identical
        self.assertEqual(
            res_512["primary_blob"][2 * 4096 : 2 * 4096 + 15 * 128],
            stock_512[2 * 4096 : 2 * 4096 + 15 * 128],
        )
        lay512 = res_512["layout"]
        self.assertEqual(lay512["sku_guess"], "512GB")
        self.assertEqual(lay512["macos_esp"]["start_sector"], 6_234_536)
        self.assertEqual(lay512["macos_esp"]["num_sectors"], 262_144)
        self.assertEqual(lay512["macos_nvram"]["start_sector"], 6_496_680)
        self.assertEqual(lay512["macos_nvram"]["num_sectors"], 2_048)
        self.assertEqual(lay512["macos"]["start_sector"], 6_498_728)
        self.assertEqual(lay512["macos"]["num_sectors"], 117_372_499)

        # 1b. 512 GB dual-boot layout (explicit macos_esp_start_lba = 86,835,200 -> 140.27 GiB macos)
        res_512_dual = gpt_mod.carve_lun0_gpt(stock_512, board_toml=BOARD_TOML, macos_esp_start_lba=86_835_200)
        lay512_dual = res_512_dual["layout"]
        self.assertEqual(lay512_dual["userdata"]["num_sectors"], 80_862_808)
        self.assertEqual(lay512_dual["macos_esp"]["start_sector"], 86_835_200)
        self.assertEqual(lay512_dual["macos_nvram"]["start_sector"], 87_097_344)
        self.assertEqual(lay512_dual["macos"]["start_sector"], 87_099_392)
        self.assertEqual(lay512_dual["macos"]["num_sectors"], 36_771_835)

        # Generated qdl XMLs + updated elden_config.toml must pass verify_release.py::check_qdl_xml
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            cfg_copy = td_p / "elden_config.toml"
            cfg_copy.write_text((REPO_ROOT / "config/elden_config.toml").read_text(encoding="utf-8"), encoding="utf-8")
            gpt_mod.update_elden_config_targets(cfg_copy, lay512)
            xmls = gpt_mod.render_qdl_xmls(lay512)
            for xname in ("flash_stage2b_full.xml", "flash_esp.xml"):
                xp = td_p / xname
                xp.write_text(xmls[xname], encoding="utf-8")
            cfg_loaded = vr_mod.tomllib.loads(cfg_copy.read_text(encoding="utf-8"))
            errs_s2b, _ = vr_mod.check_qdl_xml(td_p / "flash_stage2b_full.xml", cfg_loaded, allow_boot_a=True)
            errs_esp, _ = vr_mod.check_qdl_xml(td_p / "flash_esp.xml", cfg_loaded, allow_boot_a=False)
            self.assertEqual(errs_s2b, [])
            self.assertEqual(errs_esp, [])

        # 2. 256 GB SKU (last_usable_lba = 61,390,842 -> 209.40 GiB macos at userdata_gib=1)
        stock_256 = _make_synthetic_stock_lun0_gpt(61_390_842)
        res_256 = gpt_mod.carve_lun0_gpt(stock_256, board_toml=BOARD_TOML, userdata_gib=1)
        lay256 = res_256["layout"]
        self.assertEqual(lay256["sku_guess"], "256GB")
        self.assertEqual(lay256["macos"]["start_sector"], 6_498_728)
        self.assertEqual(lay256["macos"]["num_sectors"], 54_892_115)

        # 3. Tampering with sda1..sda15 in input GPT MUST raise ValueError immediately
        tampered = bytearray(stock_512)
        # Corrupt sda1 last_lba at entry 0 offset 40..48 and fix CRCs so only redline check catches it
        struct.pack_into("<Q", tampered, 2 * 4096 + 40, 800)
        new_ecrc = zlib.crc32(tampered[2 * 4096 : 6 * 4096]) & 0xFFFFFFFF
        struct.pack_into("<I", tampered, 4096 + 88, new_ecrc)
        struct.pack_into("<I", tampered, 4096 + 16, 0)
        hcrc = zlib.crc32(tampered[4096 : 4096 + 92]) & 0xFFFFFFFF
        struct.pack_into("<I", tampered, 4096 + 16, hcrc)
        with self.assertRaisesRegex(ValueError, "REDLINE MISMATCH on protected partition sda1"):
            gpt_mod.carve_lun0_gpt(bytes(tampered), board_toml=BOARD_TOML)

    def test_sparse_encoder_roundtrip_and_deferred_apfs_header(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            raw_p = td_p / "disk.img"
            body_p = td_p / "disk.sparse"
            hdr_p = td_p / "disk-header.sparse"

            # 64 blocks (256 KiB): blocks 0..15 hold "NXSB" header, 16..31 zeros, 32..35 data, 36..63 zeros
            blocks = [b"\x00" * 4096 for _ in range(64)]
            blocks[0] = b"NXSB" + b"\xaa" * 4092
            blocks[15] = b"HEAD15" + b"\xbb" * 4090
            blocks[32] = b"DATA32" + b"\xcc" * 4090
            blocks[35] = b"DATA35" + b"\xdd" * 4090
            expected_raw = b"".join(blocks)
            raw_p.write_bytes(expected_raw)

            meta = s2b_mod.write_android_sparse_pair(raw_p, body_p, hdr_p)
            self.assertEqual(meta["total_blocks"], 64)

            def _apply_sparse(target: bytearray, sp_bytes: bytes) -> None:
                magic, maj, min_v, fhdr, chdr, bsz, tblks, tchunks, _csum = struct.unpack_from("<I4H4I", sp_bytes, 0)
                self.assertEqual((magic, maj, min_v, fhdr, chdr, bsz, tblks), (0xED26FF3A, 1, 0, 28, 12, 4096, 64))
                off = 28
                out_blk = 0
                for _ in range(tchunks):
                    ctype, _r, cblks, tsz = struct.unpack_from("<2H2I", sp_bytes, off)
                    if ctype == 0xCAC1:
                        payload = sp_bytes[off + 12 : off + tsz]
                        self.assertEqual(len(payload), cblks * 4096)
                        target[out_blk * 4096 : (out_blk + cblks) * 4096] = payload
                    elif ctype == 0xCAC3:
                        self.assertEqual(tsz, 12)
                    else:
                        self.fail(f"Unexpected sparse chunk type {ctype:#x}")
                    out_blk += cblks
                    off += tsz
                self.assertEqual(out_blk, 64)

            # Applying ONLY disk.sparse must wipe block 0 (no premature NXSB magic!) while writing block 32..35
            disk_buf = bytearray(b"\xff" * (64 * 4096))
            _apply_sparse(disk_buf, body_p.read_bytes())
            self.assertEqual(disk_buf[:4096], b"\x00" * 4096)
            self.assertEqual(disk_buf[32 * 4096 : 33 * 4096], blocks[32])

            # Applying disk-header.sparse afterwards must reconstruct the exact original image
            _apply_sparse(disk_buf, hdr_p.read_bytes())
            for idx in (0, 15, 32, 35):
                self.assertEqual(bytes(disk_buf[idx * 4096 : (idx + 1) * 4096]), blocks[idx])

    def test_restore_android_boot_dry_run_supports_oem_259_and_rejects_corrupt(self) -> None:
        restore_sh = SCRIPTS_DIR / "restore_android_boot.sh"
        oem_priv = rsa.generate_private_key(public_exponent=65537, key_size=4096)

        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            oem_boot = td_p / "stock_259_oem_boot.img"
            _make_signed_avb_boot(oem_boot, oem_priv, rollback_index=1738713600)
            stock_gpt = td_p / "gpt_main0.bin"
            stock_gpt.write_bytes(_make_synthetic_stock_lun0_gpt(123_871_226))

            # 1. Without --allow-stock-oem, default rb=0/testkey check must reject OEM .259 boot_a with actionable hint
            r_default = subprocess.run(
                ["bash", str(restore_sh), "--workdir", str(td_p), "--boot-img", str(oem_boot), "--dry-run"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r_default.returncode, 0)
            self.assertIn("--allow-stock-oem", r_default.stderr)

            # 2. With --allow-stock-oem (and --restore-gpt), genuine cryptographically valid OEM boot_a passes dry-run
            r_oem = subprocess.run(
                [
                    "bash",
                    str(restore_sh),
                    "--workdir",
                    str(td_p),
                    "--boot-img",
                    str(oem_boot),
                    "--allow-stock-oem",
                    "--expected-rollback-index",
                    "1738713600",
                    "--restore-gpt",
                    str(stock_gpt),
                    "--dry-run",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r_oem.returncode, 0, msg=r_oem.stderr + r_oem.stdout)
            self.assertIn("[DRY-RUN PASS]", r_oem.stdout)

            # 3. Corrupting 1 payload byte in OEM boot_a MUST still be rejected even with --allow-stock-oem!
            corrupt_boot = td_p / "corrupt_oem_boot.img"
            raw = bytearray(oem_boot.read_bytes())
            raw[16] ^= 0xFF
            corrupt_boot.write_bytes(raw)
            r_corrupt = subprocess.run(
                ["bash", str(restore_sh), "--workdir", str(td_p), "--boot-img", str(corrupt_boot), "--allow-stock-oem", "--dry-run"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r_corrupt.returncode, 0)
            self.assertIn("payload_hash_mismatch", r_corrupt.stderr)


if __name__ == "__main__":
    unittest.main()
