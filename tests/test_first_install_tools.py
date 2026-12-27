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
        # Pitfall #74: --disk-size-mib MUST reserve 1 header + ceil(pages/32768) bitmap blocks!
        self.assertEqual(lay512["macos"]["disk_size_mib"], 458_472)
        self.assertEqual(lay512["macos"]["size_mib"], 458_472)
        self.assertLessEqual(
            s2b_mod.store_required_blocks(lay512["macos"]["disk_size_mib"] * 256),
            lay512["macos"]["num_sectors"],
        )
        self.assertGreater(
            s2b_mod.store_required_blocks((lay512["macos"]["disk_size_mib"] + 1) * 256),
            lay512["macos"]["num_sectors"],
        )

        # 1b. 512 GB dual-boot layout (explicit macos_esp_start_lba = 86,835,200 -> 140.27 GiB macos)
        res_512_dual = gpt_mod.carve_lun0_gpt(stock_512, board_toml=BOARD_TOML, macos_esp_start_lba=86_835_200)
        lay512_dual = res_512_dual["layout"]
        self.assertEqual(lay512_dual["userdata"]["num_sectors"], 80_862_808)
        self.assertEqual(lay512_dual["macos_esp"]["start_sector"], 86_835_200)
        self.assertEqual(lay512_dual["macos_nvram"]["start_sector"], 87_097_344)
        self.assertEqual(lay512_dual["macos"]["start_sector"], 87_099_392)
        self.assertEqual(lay512_dual["macos"]["num_sectors"], 36_771_835)
        self.assertEqual(lay512_dual["macos"]["disk_size_mib"], 143_635)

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
        self.assertEqual(lay256["macos"]["disk_size_mib"], 214_415)
        self.assertLessEqual(
            s2b_mod.store_required_blocks(lay256["macos"]["disk_size_mib"] * 256),
            lay256["macos"]["num_sectors"],
        )

        # 2b. 1 TB SKU (synthetic ~1 TB UFS LUN0 -> sku_guess == "1TB", sda1..sda15 untouched)
        stock_1tb = _make_synthetic_stock_lun0_gpt(247_742_458)
        res_1tb = gpt_mod.carve_lun0_gpt(stock_1tb, board_toml=BOARD_TOML, userdata_gib=1)
        lay1tb = res_1tb["layout"]
        self.assertEqual(lay1tb["sku_guess"], "1TB")
        self.assertEqual(lay1tb["macos"]["start_sector"], 6_498_728)
        self.assertEqual(lay1tb["macos"]["num_sectors"], 247_742_458 - 6_498_728 + 1)
        self.assertGreater(lay1tb["macos"]["size_gib"], 900.0)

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
        """Pitfall #74: Stage 2B sparse pair MUST wrap disk.img in UniXNU SHNGDATA+SHNGEXT1 persistent store."""
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            raw_p = td_p / "disk.img"
            body_p = td_p / "disk.sparse"
            hdr_p = td_p / "disk-header.sparse"

            # 1 MiB (256 pages): pages 0, 15, 32, 35 hold non-zero APFS/GPT data; rest are zeros.
            pages = 256
            part_sectors = 300  # > 1 header + 1 bitmap + 256 pages = 258
            blocks = [b"\x00" * 4096 for _ in range(pages)]
            blocks[0] = b"NXSB" + b"\xaa" * 4092
            blocks[15] = b"HEAD15" + b"\xbb" * 4090
            blocks[32] = b"DATA32" + b"\xcc" * 4090
            blocks[35] = b"DATA35" + b"\xdd" * 4090
            raw_p.write_bytes(b"".join(blocks))

            meta = s2b_mod.write_android_sparse_pair(
                raw_p,
                body_p,
                hdr_p,
                partition_sectors=part_sectors,
                require_mib_aligned=True,
            )
            self.assertEqual(meta["format"], "unixnu_persistent_store_v1")
            self.assertEqual(meta["total_blocks"], part_sectors)
            self.assertEqual(meta["disk_pages"], pages)
            self.assertEqual(meta["bitmap_blocks"], 1)
            self.assertEqual(meta["first_page_block"], 2)
            self.assertEqual(meta["present_pages"], 4)

            def _apply_sparse(target: bytearray, sp_bytes: bytes, expected_blocks: int) -> None:
                magic, maj, min_v, fhdr, chdr, bsz, tblks, tchunks, _csum = struct.unpack_from("<I4H4I", sp_bytes, 0)
                self.assertEqual((magic, maj, min_v, fhdr, chdr, bsz, tblks), (0xED26FF3A, 1, 0, 28, 12, 4096, expected_blocks))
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
                self.assertEqual(out_blk, expected_blocks)

            # 1. Applying ONLY disk.sparse must zero block 0 (no premature SHNGDATA), write bitmap at block 1,
            #    and write non-zero pages at 1 + bitmap_blocks + page_index.
            disk_buf = bytearray(b"\xff" * (part_sectors * 4096))
            _apply_sparse(disk_buf, body_p.read_bytes(), part_sectors)
            self.assertEqual(disk_buf[:4096], b"\x00" * 4096)
            bitmap = disk_buf[4096 : 2 * 4096]
            for idx in range(pages):
                bit = (bitmap[idx >> 3] >> (idx & 7)) & 1
                self.assertEqual(bit, 1 if idx in (0, 15, 32, 35) else 0)
            for idx in (0, 15, 32, 35):
                blk_off = (2 + idx) * 4096
                self.assertEqual(bytes(disk_buf[blk_off : blk_off + 4096]), blocks[idx])

            # 2. Applying disk-header.sparse afterwards writes valid SHNGDATA+SHNGEXT1 header to block 0 ONLY.
            _apply_sparse(disk_buf, hdr_p.read_bytes(), part_sectors)
            self.assertEqual(disk_buf[:8], b"SHNGDATA")
            self.assertEqual(disk_buf[64:72], b"SHNGEXT1")
            magic, ver, hsz, stored_pages, _seed, gen, crc1 = struct.unpack_from("<8sIIQ32sII", disk_buf, 0)
            ext_magic, flags, rsv, present = struct.unpack_from("<8sIIQ", disk_buf, 64)
            crc2 = struct.unpack_from("<I", disk_buf, 124)[0]
            self.assertEqual((magic, ver, hsz, stored_pages, gen), (b"SHNGDATA", 1, 64, pages, 1))
            self.assertEqual((ext_magic, flags, rsv, present), (b"SHNGEXT1", 5, 0, 4))
            self.assertEqual(crc1, zlib.crc32(disk_buf[:60]) & 0xFFFFFFFF)
            self.assertEqual(crc2, zlib.crc32(bytes(disk_buf[:60]) + bytes(disk_buf[64:124])) & 0xFFFFFFFF)

            # 3. verify_release.py::check_store_sparse_pair() MUST pass on valid store pair.
            v_errs, v_meta = vr_mod.check_store_sparse_pair(body_p, hdr_p, expected_partition_sectors=part_sectors)
            self.assertEqual(v_errs, [], v_errs)
            self.assertEqual(v_meta["store_pages"], pages)
            self.assertEqual(v_meta["present_pages"], 4)

            # 4. Pitfall #74 negative test: partition smaller than 1 + bitmap + pages MUST raise ValueError!
            with self.assertRaisesRegex(ValueError, "STORE OVERFLOW.*Pitfall #74"):
                s2b_mod.write_android_sparse_pair(raw_p, body_p, hdr_p, partition_sectors=pages)

            # 5. Pitfall #74 negative test: legacy raw APFS disk-header.sparse (holding 16 blocks, no SHNGDATA) MUST fail gate!
            bad_hdr = td_p / "legacy-raw-header.sparse"
            with bad_hdr.open("wb") as bf:
                bf.write(struct.pack("<I4H4I", 0xED26FF3A, 1, 0, 28, 12, 4096, part_sectors, 2, 0))
                bf.write(struct.pack("<2H2I", 0xCAC1, 0, 16, 12 + 16 * 4096) + b"NXSB" + b"\x00" * (16 * 4096 - 4))
                bf.write(struct.pack("<2H2I", 0xCAC3, 0, part_sectors - 16, 12))
            bad_errs, _ = vr_mod.check_store_sparse_pair(body_p, bad_hdr, expected_partition_sectors=part_sectors)
            self.assertTrue(any("Pitfall #74" in e for e in bad_errs), bad_errs)

            # 6. Exact regression check for reported 256 GB shortage (214422 MiB needs 1594 more sectors than 54,892,115).
            self.assertEqual(s2b_mod.store_required_blocks(214_422 * 256) - 54_892_115, 1594)
            self.assertEqual(s2b_mod.max_store_disk_mib(54_892_115), 214_415)
            self.assertEqual(s2b_mod.max_store_disk_mib(117_372_499), 458_472)

    def test_sparse_coalescing_16mib_cap_and_split_metadata_bitmap(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            raw_p = td_p / "disk.img"
            body_p = td_p / "disk.sparse"
            hdr_p = td_p / "disk-header.sparse"
            pages = 96
            part_sectors = pages + 6
            # Non-zero pages at 0, 3 (gap=2 <= 4 -> bridged), 5 (gap=1 <= 4 -> bridged, hits max_raw_pages=6),
            # 6 (adjacent -> starts next RAW chunk), and 40 (gap=33 > 4 -> DONT_CARE).
            nz_pages = {
                0: b"P0" + b"\x11" * 4094,
                3: b"P3" + b"\x22" * 4094,
                5: b"P5" + b"\x33" * 4094,
                6: b"P6" + b"\x44" * 4094,
                40: b"P40" + b"\x55" * 4093,
            }
            buf = bytearray(pages * 4096)
            for idx, data in nz_pages.items():
                buf[idx * 4096 : (idx + 1) * 4096] = data
            raw_p.write_bytes(buf)

            # First test: small-gap coalescing with cap=6 blocks and gap=4 blocks.
            res = s2b_mod.write_android_sparse_pair(
                raw_p,
                body_p,
                hdr_p,
                partition_sectors=part_sectors,
                max_raw_pages=6,
                coalesce_gap_pages=4,
            )
            self.assertEqual(res["present_pages"], len(nz_pages))
            self.assertEqual(res["bridged_zero_pages"], 3)  # pages 1, 2, 4 bridged as zeros inside RAW
            self.assertEqual(res["max_raw_blocks"], 6)

            # Decode disk.sparse and verify exact chunk sizes, bitmap (ONLY true non-zero pages set), and payload.
            sp = body_p.read_bytes()
            magic, maj, min_v, fhdr, chdr, bsz, tblks, tchunks, _csum = struct.unpack_from("<I4H4I", sp, 0)
            self.assertEqual((magic, maj, min_v, fhdr, chdr, bsz, tblks), (0xED26FF3A, 1, 0, 28, 12, 4096, part_sectors))
            disk_buf = bytearray(b"\xee" * (part_sectors * 4096))
            off = 28
            out_blk = 0
            dont_care_count = 0
            for _ in range(tchunks):
                ctype, _r, cblks, tsz = struct.unpack_from("<2H2I", sp, off)
                if ctype == 0xCAC1:
                    self.assertLessEqual(cblks, 6)
                    self.assertEqual(tsz, 12 + cblks * 4096)
                    disk_buf[out_blk * 4096 : (out_blk + cblks) * 4096] = sp[off + 12 : off + tsz]
                elif ctype == 0xCAC3:
                    self.assertEqual(tsz, 12)
                    dont_care_count += 1
                else:
                    self.fail(f"Unexpected chunk type {ctype:#x}")
                out_blk += cblks
                off += tsz
            self.assertEqual(out_blk, part_sectors)
            self.assertGreaterEqual(dont_care_count, 2)  # large gap (7..39) + trailing gap
            self.assertEqual(disk_buf[:4096], b"\x00" * 4096)
            bitmap = disk_buf[4096 : 2 * 4096]
            for idx in range(pages):
                bit = (bitmap[idx >> 3] >> (idx & 7)) & 1
                self.assertEqual(bit, 1 if idx in nz_pages else 0, f"bitmap mismatch at page {idx}")
            for idx, data in nz_pages.items():
                self.assertEqual(bytes(disk_buf[(2 + idx) * 4096 : (3 + idx) * 4096]), data)
            for bridged_idx in (1, 2, 4):
                self.assertEqual(bytes(disk_buf[(2 + bridged_idx) * 4096 : (3 + bridged_idx) * 4096]), b"\x00" * 4096)

            v_errs, v_meta = vr_mod.check_store_sparse_pair(body_p, hdr_p, expected_partition_sectors=part_sectors)
            self.assertEqual(v_errs, [], v_errs)
            self.assertEqual(v_meta["body_max_raw_blocks"], 6)

            # Second test: split metadata/bitmap across multiple RAW chunks (max_raw_pages=1 -> block 0 and bitmap split).
            body_split = td_p / "disk-split.sparse"
            hdr_split = td_p / "disk-split-header.sparse"
            res_split = s2b_mod.write_android_sparse_pair(
                raw_p,
                body_split,
                hdr_split,
                partition_sectors=part_sectors,
                max_raw_pages=1,
                coalesce_gap_pages=4,
            )
            self.assertEqual(res_split["max_raw_blocks"], 1)
            self.assertEqual(res_split["store_meta_sha256"], res["store_meta_sha256"])
            split_errs, _ = vr_mod.check_store_sparse_pair(body_split, hdr_split, expected_partition_sectors=part_sectors)
            self.assertEqual(split_errs, [], split_errs)

            # Third test: verify_release MUST reject oversized RAW chunks (> 64 MiB = 16384 blocks) to block qdl 32-bit overflow.
            oversized_p = td_p / "oversized-body.sparse"
            huge_blks = 16385
            with oversized_p.open("wb") as of:
                of.write(struct.pack("<I4H4I", 0xED26FF3A, 1, 0, 28, 12, 4096, huge_blks, 1, 0))
                of.write(struct.pack("<2H2I", 0xCAC1, 0, huge_blks, 12 + huge_blks * 4096))
                of.truncate(28 + 12 + huge_blks * 4096)
            huge_hdr = td_p / "oversized-hdr.sparse"
            hdr_blk = s2b_mod.build_store_header(huge_blks - 2, 1)
            with huge_hdr.open("wb") as hf:
                hf.write(struct.pack("<I4H4I", 0xED26FF3A, 1, 0, 28, 12, 4096, huge_blks, 2, 0))
                hf.write(struct.pack("<2H2I", 0xCAC1, 0, 1, 12 + 4096) + hdr_blk)
                hf.write(struct.pack("<2H2I", 0xCAC3, 0, huge_blks - 1, 12))
            ov_errs, _ = vr_mod.check_store_sparse_pair(oversized_p, huge_hdr, expected_partition_sectors=huge_blks)
            self.assertTrue(any("RAW chunk" in e and "64 MiB" in e for e in ov_errs), ov_errs)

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

    def test_pitfall78_docs_and_xml_prevent_mid_flash_qdl_reset(self) -> None:
        """Pitfall #78: FIRST_INSTALL, multiboot runbook, and carved XMLs must combine GPT + Stage 2B
        into one qdl session (or pass -R/--skip-reset) and document rapid-bootloop 9008 rescue."""
        first_install = (REPO_ROOT / "docs/FIRST_INSTALL.md").read_text(encoding="utf-8")
        self.assertIn("flash_gpt0_macos.xml flash_stage2b_full.xml", first_install)
        self.assertIn("-R", first_install)
        # Ensure we no longer instruct two consecutive non-(-R) live qdl calls
        self.assertNotIn(
            "qdl -s ufs <你的prog_firehose_ddr.elf> flash_gpt0_macos.xml\n   qdl -s ufs <你的prog_firehose_ddr.elf> flash_stage2b_full.xml",
            first_install,
        )

        troubleshooting = (REPO_ROOT / "docs/TROUBLESHOOTING.md").read_text(encoding="utf-8")
        self.assertIn("快速无限重启", troubleshooting)
        self.assertIn("拔掉双口全部 USB 线", troubleshooting)
        self.assertIn("长边 USB-C 口", troubleshooting)

        esp_packager = (REPO_ROOT / "scripts/multiboot/esp_packager.py").read_text(encoding="utf-8")
        self.assertIn("flash_gpt0_multiboot.xml flash_multiboot_esp_boot.xml", esp_packager)
        self.assertIn("qdl -R -s ufs", esp_packager)

        stock_512 = _make_synthetic_stock_lun0_gpt(123_871_226)
        res_512 = gpt_mod.carve_lun0_gpt(stock_512, board_toml=BOARD_TOML, userdata_gib=1)
        xmls = gpt_mod.render_qdl_xmls(res_512["layout"])
        self.assertIn("flash_gpt0_macos.xml flash_stage2b_full.xml", xmls["flash_gpt0_macos.xml"])
        self.assertIn("flash_gpt0_macos.xml flash_stage2b_full.xml", xmls["flash_stage2b_full.xml"])

    def test_pitfall82_elden_sensor_pack_and_stage2b_wiring(self) -> None:
        """Pitfall #82: elden_sensor_pack builds & validates Lenovo json.lst SSCPACK1 packs,
        rejects corrupt/OnePlus/in-repo packs, and wires cleanly into Plan A & Stage 2B."""
        sp_mod = _load_script_mod("elden_sensor_pack", "scripts/elden_sensor_pack.py")
        asm_mod = _load_script_mod("elden_assemble_macos", "scripts/elden-assemble-macos.py")

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            vendor = root / "vendor_a"
            (vendor / "etc/sensors/config").mkdir(parents=True)
            (vendor / "etc/sensors/sns_reg_config").write_text("version=1\nfile=input=json.lst\n", encoding="utf-8")
            (vendor / "etc/sensors/config/json.lst").write_text("pakala_icm4x6xa_0.json\n", encoding="utf-8")
            (vendor / "etc/sensors/config/pakala_icm4x6xa_0.json").write_text('{"config":{}}\n', encoding="utf-8")

            persist = root / "persist"
            (persist / "sensors/registry/registry").mkdir(parents=True)
            (persist / "sensors/registry/parsed_file_list.csv").write_text("pakala_icm4x6xa_0.json\n", encoding="utf-8")
            (persist / "sensors/registry/registry/pakala_icm4x6xa_0.json.icm4x6xa_0").write_text('{"bias":[0,0,0]}\n', encoding="utf-8")

            # 1. Build with vendor_a only (no persist -> stock defaults allowed, 6 TB322FC soc0 defaults)
            pack_nopersist = root / "out-nopersist.pack"
            s1 = sp_mod.build_elden_sensor_pack(vendor_sensors_root=vendor, out_path=pack_nopersist)
            self.assertTrue(s1["ok"])
            self.assertTrue(s1["has_reg_config"])
            self.assertTrue(s1["has_json_lst"])
            self.assertFalse(s1["has_registry"])
            self.assertEqual(s1["soc0_count"], 6)
            self.assertEqual(s1["soc0_source"], "default_tb322fc")
            vr_errs1, vr_meta1 = vr_mod.check_sensor_pack(pack_nopersist)
            self.assertEqual(vr_errs1, [])
            self.assertTrue(vr_meta1["passed"])

            # 2. Build with vendor_a + persist (includes factory IMU calibration registry)
            pack_full = root / "out-full.pack"
            s2 = sp_mod.build_elden_sensor_pack(vendor_sensors_root=vendor, persist_root=persist, out_path=pack_full)
            self.assertTrue(s2["ok"])
            self.assertTrue(s2["has_registry"])
            self.assertEqual(s2["registry_file_count"], 1)
            vr_errs2, vr_meta2 = vr_mod.check_sensor_pack(pack_full)
            self.assertEqual(vr_errs2, [])
            self.assertEqual(vr_meta2["registry_file_count"], 1)

            # 3. Counterexample A: corrupted checksum must fail BOTH inspect_sensor_pack & verify_release
            bad_pack = root / "corrupt.pack"
            bad_raw = bytearray(pack_full.read_bytes())
            bad_raw[24] ^= 0xFF
            bad_pack.write_bytes(bad_raw)
            self.assertFalse(sp_mod.inspect_sensor_pack(bad_pack)["ok"])
            bad_vr_errs, _ = vr_mod.check_sensor_pack(bad_pack)
            self.assertTrue(any("checksum" in e.lower() for e in bad_vr_errs), msg=bad_vr_errs)

            # 4. Counterexample B: OnePlus /odm/etc/sensor/config/json_list without Lenovo json.lst MUST fail
            oplus_blob = sp_mod.pack_sscpack1({
                "/vendor/etc/sensors/sns_reg_config": b"version=1\n",
                "/odm/etc/sensor/config/json_list": b"oplus.json\n",
                "/sys/devices/soc0/soc_id": b"639\n",
            })
            oplus_pack = root / "oplus.pack"
            oplus_pack.write_bytes(oplus_blob)
            self.assertFalse(sp_mod.inspect_sensor_pack(oplus_pack)["ok"])
            oplus_vr_errs, _ = vr_mod.check_sensor_pack(oplus_pack)
            self.assertTrue(any("OnePlus" in e for e in oplus_vr_errs), msg=oplus_vr_errs)

            # 5. Counterexample C: refusing to write private sensor pack inside git repository
            with self.assertRaisesRegex(ValueError, "git repository"):
                sp_mod.build_elden_sensor_pack(
                    vendor_sensors_root=vendor,
                    out_path=REPO_ROOT / "erhai-sensors.pack",
                )

            # 6. Plan A assembly helper auto-builds release/erhai-sensors.pack from --vendor-dir (+ --persist-dir)
            rel_dir = root / "release"
            sp_out, sp_info = asm_mod.prepare_sensor_pack_for_release(
                fw_dir=None,
                vendor_dir=vendor,
                persist_dir=persist,
                sensors_pack=None,
                release_dir=rel_dir,
                dry_run=False,
            )
            self.assertEqual(sp_out, rel_dir / "erhai-sensors.pack")
            self.assertTrue(sp_out.is_file())
            self.assertTrue(sp_info["has_registry"])

            # 7. prepare_stage2b.py rejects invalid --sensors-pack and warns clearly when absent
            p2b_src = (REPO_ROOT / "scripts/prepare_stage2b.py").read_text(encoding="utf-8")
            self.assertIn("Pitfall #82", p2b_src)
            self.assertIn("--vendor-dir", p2b_src)
            boot_dummy = root / "BOOT.BIN"
            boot_dummy.write_bytes(b"BOOT")
            efi_dummy = root / "UniXNU.efi"
            efi_dummy.write_bytes(b"EFI")
            r_bad = subprocess.run(
                [
                    sys.executable,
                    str(REPO_ROOT / "scripts/prepare_stage2b.py"),
                    "--work-dir", str(root / "w-bad"),
                    "--boot-bin", str(boot_dummy),
                    "--unixnu-efi", str(efi_dummy),
                    "--sensors-pack", str(bad_pack),
                    "--skip-gate",
                ],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r_bad.returncode, 0)
            self.assertIn("Invalid --sensors-pack", r_bad.stderr)

    def test_rendered_qdl_xmls_are_strict_xml10_parseable(self) -> None:
        """Regression: every generated qdl XML (incl. flash_gpt0_macos.xml) must parse cleanly under XML 1.0 / libxml2."""
        import re
        import xml.etree.ElementTree as ET

        stock_512 = _make_synthetic_stock_lun0_gpt(123_871_226)
        res_512 = gpt_mod.carve_lun0_gpt(stock_512, board_toml=BOARD_TOML, userdata_gib=1)
        xmls = gpt_mod.render_qdl_xmls(res_512["layout"])
        self.assertTrue({"flash_gpt0_macos.xml", "flash_stage2b_full.xml", "flash_esp.xml"}.issubset(xmls))
        for name, body in xmls.items():
            if not name.endswith(".xml"):
                continue
            # XML 1.0 §2.5 forbids '--' anywhere inside <!-- ... --> comments (rejected by libxml2/qdl).
            for comment_body in re.findall(r"<!--(.*?)-->", body, flags=re.S):
                self.assertNotIn("--", comment_body, f"{name} has illegal '--' inside XML comment")
            root = ET.fromstring(body)
            self.assertEqual(root.tag, "data", name)
            self.assertGreater(len(root.findall("program")), 0, name)

    def test_format_fat32_image_prefers_mformat_and_uses_valid_4k_cluster_size(self) -> None:
        """Regression: 1024 MiB 4K-sector FAT32 needs >=65,525 clusters (-c/-s 1), and macOS must prefer mformat."""
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            esp = Path(td) / "esp.fat"

            # 1. Linux mkfs.fat present -> uses -s 1 (not -s 8)
            def _which_linux(cmd: str) -> str | None:
                return "/sbin/mkfs.fat" if cmd == "mkfs.fat" else None

            with mock.patch.object(s2b_mod.shutil, "which", side_effect=_which_linux), \
                 mock.patch.object(s2b_mod.subprocess, "run") as m_run:
                s2b_mod._format_fat32_image(esp, 1024)
                argv = m_run.call_args[0][0]
                self.assertEqual(argv[0], "/sbin/mkfs.fat")
                self.assertEqual(argv[argv.index("-s") + 1], "1")

            # 2. macOS with both /sbin/newfs_msdos and Homebrew mformat -> prefers mformat with -c 1
            def _which_macos_mtools(cmd: str) -> str | None:
                return {"newfs_msdos": "/sbin/newfs_msdos", "mformat": "/opt/homebrew/bin/mformat"}.get(cmd)

            with mock.patch.object(s2b_mod.shutil, "which", side_effect=_which_macos_mtools), \
                 mock.patch.object(s2b_mod.subprocess, "run") as m_run:
                s2b_mod._format_fat32_image(esp, 1024)
                argv = m_run.call_args[0][0]
                self.assertEqual(argv[0], "/opt/homebrew/bin/mformat")
                self.assertEqual(argv[argv.index("-c") + 1], "1")
                self.assertEqual(argv[argv.index("-T") + 1], str(1024 * 256))

            # 3. Fallback when only newfs_msdos is available -> uses -c 1 and explicit -s total sectors
            def _which_newfs_only(cmd: str) -> str | None:
                return "/sbin/newfs_msdos" if cmd == "newfs_msdos" else None

            with mock.patch.object(s2b_mod.shutil, "which", side_effect=_which_newfs_only), \
                 mock.patch.object(s2b_mod.subprocess, "run") as m_run:
                s2b_mod._format_fat32_image(esp, 1024)
                argv = m_run.call_args[0][0]
                self.assertEqual(argv[0], "/sbin/newfs_msdos")
                self.assertEqual(argv[argv.index("-c") + 1], "1")
                self.assertEqual(argv[argv.index("-s") + 1], str(1024 * 256))


if __name__ == "__main__":
    unittest.main()
