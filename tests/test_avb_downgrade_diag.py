#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit tests for scripts/elden_avb_downgrade_diag.py."""
from __future__ import annotations

import hashlib
import importlib.util
import lzma
from pathlib import Path
import struct
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "scripts" / "elden_avb_downgrade_diag.py"

_spec = importlib.util.spec_from_file_location("elden_avb_downgrade_diag", SCRIPT_PATH)
assert _spec and _spec.loader
diag = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(diag)


def _encode_adr(rd: int, pc: int, target: int) -> int:
    imm = target - pc
    immlo = imm & 0x3
    immhi = (imm >> 2) & 0x7FFFF
    return 0x1000_0000 | (immlo << 29) | (immhi << 5) | (rd & 0x1F)


def _make_fake_avb_key_blob(bits: int = 2048) -> bytes:
    # Construct a mathematically valid odd modulus of exact bit length `bits`
    n = (1 << (bits - 1)) | 0x123456789ABCDEF1
    mod_sz = bits // 8
    n0inv = (-pow(n & 0xFFFFFFFF, -1, 1 << 32)) & 0xFFFFFFFF
    rr = pow(1 << bits, 2, n).to_bytes(mod_sz, "big")
    return struct.pack(">II", bits, n0inv) + n.to_bytes(mod_sz, "big") + rr


def _build_synthetic_abl_pe(include_compare: bool, include_cmp_bcs: bool, include_callbacks: bool = True) -> tuple[bytes, str]:
    """Build a minimal valid PE64 image wrapped in LZMA matching Qualcomm ABL layout."""
    key_blob = _make_fake_avb_key_blob(2048)
    key_sha1 = hashlib.sha1(key_blob).hexdigest()

    # Layout:
    # 0x000..0x200: DOS + PE + 2 section headers (.text @ RVA 0x1000 raw 0x200, .rdata @ RVA 0x2000 raw 0x400)
    rdata = bytearray()
    offsets: dict[str, int] = {}

    def add_blob(name: str, b: bytes) -> None:
        while len(rdata) % 8 != 0:
            rdata.append(0)
        offsets[name] = 0x2000 + len(rdata)
        rdata.extend(b + b"\x00")

    add_blob("key", key_blob)
    if include_compare:
        add_blob("compare", diag.ABL_COMPARE_MESSAGE)
    if include_callbacks:
        add_blob("read_loc", diag.ABL_READ_LOCATION)
        add_blob("write_loc", diag.ABL_WRITE_LOCATION)
        add_blob("read_noinit", diag.ABL_READ_NOT_INIT)
        add_blob("write_noinit", diag.ABL_WRITE_NOT_INIT)
        add_blob("not_updating", diag.ABL_NOT_UPDATING_SKIP)
        add_blob("vbrw", diag.ABL_VBRW_DEVICE_STATE)
        add_blob("updating", diag.ABL_UPDATING_INDEX)

    # Build .text instructions referencing key + strings
    text_insns: list[int] = []
    text_rva = 0x1000

    def emit(word: int) -> None:
        text_insns.append(word)

    def emit_adr(name: str, rd: int = 0) -> None:
        pc = text_rva + len(text_insns) * 4
        emit(_encode_adr(rd, pc, offsets[name]))

    emit_adr("key", 0)
    emit_adr("key", 1)  # 2 references
    if include_callbacks:
        for nm in ("read_loc", "write_loc", "read_noinit", "write_noinit", "not_updating", "vbrw", "updating"):
            emit_adr(nm, 2)
    if include_compare:
        if include_cmp_bcs:
            emit(0xEB0C_011F)  # cmp x8, x12
            emit(0x5400_01C2)  # b.cs ...
        emit_adr("compare", 3)

    text_bytes = b"".join(struct.pack("<I", w) for w in text_insns)
    text_padded = text_bytes.ljust(0x200, b"\x00")
    rdata_padded = bytes(rdata).ljust(((len(rdata) + 0x1FF) // 0x200) * 0x200, b"\x00")

    hdr = bytearray(0x200)
    hdr[0:2] = b"MZ"
    struct.pack_into("<I", hdr, 0x3C, 0x40)
    hdr[0x40:0x44] = b"PE\x00\x00"
    struct.pack_into("<H", hdr, 0x40 + 6, 2)     # NumberOfSections
    struct.pack_into("<H", hdr, 0x40 + 20, 0x70) # SizeOfOptionalHeader
    opt = 0x40 + 24
    struct.pack_into("<H", hdr, opt, 0x20B)      # PE32+
    struct.pack_into("<I", hdr, opt + 60, 0x200) # SizeOfHeaders

    sec0 = opt + 0x70
    hdr[sec0 : sec0 + 5] = b".text"
    struct.pack_into("<I", hdr, sec0 + 12, 0x1000)
    struct.pack_into("<I", hdr, sec0 + 16, len(text_padded))
    struct.pack_into("<I", hdr, sec0 + 20, 0x200)
    struct.pack_into("<I", hdr, sec0 + 36, 0x6000_0020)  # executable

    sec1 = sec0 + 40
    hdr[sec1 : sec1 + 6] = b".rdata"
    struct.pack_into("<I", hdr, sec1 + 12, 0x2000)
    struct.pack_into("<I", hdr, sec1 + 16, len(rdata_padded))
    struct.pack_into("<I", hdr, sec1 + 20, 0x200 + len(text_padded))
    struct.pack_into("<I", hdr, sec1 + 36, 0x4000_0040)

    pe_bytes = bytes(hdr) + text_padded + rdata_padded
    compressed = lzma.compress(pe_bytes, format=lzma.FORMAT_ALONE)
    # Wrap at typical Qualcomm offset 0x1078 inside a dummy container
    wrapped = (b"\x00" * 0x1078) + compressed
    return wrapped, key_sha1


def _build_synthetic_mbn_v7_elf(sw_id: int, oem_arb: int, qti_arb: int = 0, signed_qti: bool = False) -> bytes:
    """Build a minimal valid 64-bit ELF with a Qualcomm MBN v7 hash segment."""
    cm = struct.pack("<6I", 0, 0, sw_id, 0, 3, 0)  # 24B CommonMetadataV00
    qti_meta = bytearray(224)
    struct.pack_into("<IIII", qti_meta, 0, 2, 0, qti_arb, 0)
    oem_meta = bytearray(224)
    struct.pack_into("<IIII", oem_meta, 0, 3, 0, oem_arb, 0)
    struct.pack_into("<II", oem_meta, 136, 0x51, 0x100)
    ht = b"\xAB" * 96
    qsig = (b"\x11" * 104) if signed_qti else b""
    osig = b"\x22" * 104

    hdr = struct.pack(
        "<10I",
        0,
        7,
        len(cm),
        len(qti_meta) if signed_qti else 0,
        len(oem_meta),
        len(ht),
        len(qsig),
        0,
        len(osig),
        0,
    )
    hash_seg = hdr + cm + (bytes(qti_meta) if signed_qti else b"") + bytes(oem_meta) + ht + qsig + osig

    elf = bytearray(0x200)
    elf[0:4] = b"\x7fELF"
    elf[4] = 2  # ELF64
    elf[5] = 1  # little-endian
    struct.pack_into("<Q", elf, 32, 64)  # e_phoff
    struct.pack_into("<HH", elf, 54, 56, 1)  # e_phentsize, e_phnum
    # p_type=0 (PT_NULL), p_flags=0x02000000 (QCOM HASH), p_offset=0x200, p_filesz=len(hash_seg)
    struct.pack_into("<IIQQQQQQ", elf, 64, 0, 0x02000000, 0x200, 0, 0, len(hash_seg), len(hash_seg), 0x1000)
    return bytes(elf) + hash_seg


def _build_synthetic_vbmeta(rollback_index: int, pubkey_blob: bytes, chains: list[tuple[str, int, bytes]] | None = None) -> bytes:
    """Build a minimal valid AVB0 struct."""
    desc_bytes = bytearray()
    for pname, loc, cpk in chains or []:
        pn_b = pname.encode("utf-8")
        body = struct.pack(">IIII", loc, len(pn_b), len(cpk), 0) + (b"\x00" * 60) + pn_b + cpk
        while len(body) % 8 != 0:
            body += b"\x00"
        desc_bytes.extend(struct.pack(">QQ", 4, len(body)) + body)

    aux = bytearray()
    desc_off = 0
    aux.extend(desc_bytes)
    pk_off = len(aux)
    aux.extend(pubkey_blob)
    while len(aux) % 64 != 0:
        aux.append(0)

    auth_sz = 64
    hdr = bytearray(256)
    struct.pack_into(
        ">4sIIQQIQQQQQQQQQQQII",
        hdr,
        0,
        b"AVB0",
        1,
        0,
        auth_sz,
        len(aux),
        2,  # SHA256_RSA4096
        0,
        32,
        32,
        32,
        pk_off,
        len(pubkey_blob),
        0,
        0,
        desc_off,
        len(desc_bytes),
        rollback_index,
        0,
        0,
    )
    return bytes(hdr) + (b"\x00" * auth_sz) + bytes(aux)


class TestAvbDowngradeDiag(unittest.TestCase):
    def test_abl_rollback_protection_yes_no_undetermined(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p_no = Path(td) / "abl_tb322.elf"
            raw_no, sha_no = _build_synthetic_abl_pe(include_compare=False, include_cmp_bcs=False)
            p_no.write_bytes(raw_no)
            res_no = diag.inspect_abl_image(p_no)
            self.assertTrue(res_no["linuxloader_found"])
            self.assertEqual(res_no["avb_key_sha1"], sha_no)
            self.assertEqual(res_no["rollback_protection"], "NO")

            p_yes = Path(td) / "abl_arb.elf"
            raw_yes, sha_yes = _build_synthetic_abl_pe(include_compare=True, include_cmp_bcs=True)
            p_yes.write_bytes(raw_yes)
            res_yes = diag.inspect_abl_image(p_yes)
            self.assertEqual(res_yes["avb_key_sha1"], sha_yes)
            self.assertEqual(res_yes["rollback_protection"], "YES")

            p_unk = Path(td) / "abl_unk.elf"
            raw_unk, _ = _build_synthetic_abl_pe(include_compare=False, include_cmp_bcs=False, include_callbacks=False)
            p_unk.write_bytes(raw_unk)
            res_unk = diag.inspect_abl_image(p_unk)
            self.assertEqual(res_unk["rollback_protection"], "UNDETERMINED")

    def test_mbn_v7_arb_extraction_and_compare(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            old_dir = Path(td) / "rom_073"
            new_dir = Path(td) / "rom_259"
            old_dir.mkdir()
            new_dir.mkdir()

            # Synthetic AVB images
            old_pk = b"OLD_KEY_PLACEHOLDER"
            new_pk = b"NEW_KEY_PLACEHOLDER"
            (old_dir / "vbmeta.img").write_bytes(
                _build_synthetic_vbmeta(0, old_pk, [("vbmeta_system", 2, old_pk), ("boot", 3, old_pk)])
            )
            (new_dir / "vbmeta.img").write_bytes(
                _build_synthetic_vbmeta(0, new_pk, [("vbmeta_system", 2, new_pk), ("boot", 3, new_pk)])
            )
            (old_dir / "vbmeta_system.img").write_bytes(_build_synthetic_vbmeta(1748736000, old_pk))
            (new_dir / "vbmeta_system.img").write_bytes(_build_synthetic_vbmeta(1777939200, new_pk))

            # Synthetic MBN v7 xbl & tz (tz bumps OEM ARB 0 -> 1)
            (old_dir / "xbl_s.melf").write_bytes(_build_synthetic_mbn_v7_elf(0x36, oem_arb=0))
            (new_dir / "xbl_s.melf").write_bytes(_build_synthetic_mbn_v7_elf(0x36, oem_arb=0))
            (old_dir / "tz.mbn").write_bytes(_build_synthetic_mbn_v7_elf(0x07, oem_arb=0, qti_arb=0, signed_qti=True))
            (new_dir / "tz.mbn").write_bytes(_build_synthetic_mbn_v7_elf(0x07, oem_arb=1, qti_arb=0, signed_qti=True))

            old_abl, _ = _build_synthetic_abl_pe(include_compare=False, include_cmp_bcs=False)
            new_abl, _ = _build_synthetic_abl_pe(include_compare=False, include_cmp_bcs=False)
            (old_dir / "abl.elf").write_bytes(old_abl)
            (new_dir / "abl.elf").write_bytes(new_abl)

            old_rep = diag.inspect_rom_dir(old_dir, label="073")
            new_rep = diag.inspect_rom_dir(new_dir, label="259")
            cmp_rep = diag.compare_roms(old_rep, new_rep)

            vbs_row = next(r for r in cmp_rep["avb_diff"] if r["partition"] == "vbmeta_system")
            self.assertTrue(vbs_row["old_below_new"])
            self.assertEqual(vbs_row["old_rb"], 1748736000)
            self.assertEqual(vbs_row["new_rb"], 1777939200)

            tz_row = next(r for r in cmp_rep["mbn_diff"] if r["firmware"] == "tz")
            self.assertTrue(tz_row["arb_regression"])
            self.assertEqual(tz_row["old_oem_arb"], 0)
            self.assertEqual(tz_row["new_oem_arb"], 1)

            xbl_row = next(r for r in cmp_rep["mbn_diff"] if r["firmware"] == "xbl")
            self.assertFalse(xbl_row["arb_regression"])

            md = diag.render_compare_markdown(cmp_rep)
            self.assertIn("BLOCK RISK", md)
            self.assertIn("rollback_protection=NO", md)
            # Privacy: temp host path must NOT appear in markdown report
            self.assertNotIn(td, md)

    def test_lun4_gpt_slot_attributes(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            gpt = bytearray(4096 * 6)
            gpt[4096 : 4096 + 8] = b"EFI PART"
            struct.pack_into("<Q", gpt, 4096 + 72, 2)  # entries start LBA 2
            struct.pack_into("<II", gpt, 4096 + 80, 4, 128)  # 4 entries, 128B each

            # Entry 0: boot_a, active=1, retry=7, successful=1, unbootable=0 => byte6 = 0x04 | (7<<3) | 0x40 = 0x7c
            e0 = 4096 * 2
            gpt[e0 : e0 + 16] = b"\x01" * 16
            struct.pack_into("<Q", gpt, e0 + 48, 0x7C << 48)
            gpt[e0 + 56 : e0 + 56 + 12] = "boot_a".encode("utf-16-le")

            # Entry 1: boot_b, unbootable=1 => byte6 = 0x80
            e1 = e0 + 128
            gpt[e1 : e1 + 16] = b"\x02" * 16
            struct.pack_into("<Q", gpt, e1 + 48, 0x80 << 48)
            gpt[e1 + 56 : e1 + 56 + 12] = "boot_b".encode("utf-16-le")

            p = Path(td) / "gpt_main4.bin"
            p.write_bytes(gpt)
            res = diag.inspect_lun4_gpt_slots(p)
            self.assertTrue(res["slots"]["boot_a"]["active"])
            self.assertEqual(res["slots"]["boot_a"]["retry_count"], 7)
            self.assertTrue(res["slots"]["boot_a"]["successful"])
            self.assertFalse(res["slots"]["boot_a"]["unbootable"])
            self.assertTrue(res["slots"]["boot_b"]["unbootable"])


if __name__ == "__main__":
    unittest.main()
