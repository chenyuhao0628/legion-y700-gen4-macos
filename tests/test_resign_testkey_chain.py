#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit tests for scripts/elden_resign_testkey_chain.py."""
from __future__ import annotations

import hashlib
import importlib.util
import lzma
from pathlib import Path
import struct
import tempfile
import unittest
import xml.etree.ElementTree as ET

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

REPO_ROOT = Path(__file__).resolve().parent.parent


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, REPO_ROOT / rel)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


resign = _load("elden_resign_testkey_chain", "scripts/elden_resign_testkey_chain.py")
sign_mod = _load("elden_sign_boot", "scripts/elden-sign-boot.py")
diag_mod = _load("elden_avb_downgrade_diag", "scripts/elden_avb_downgrade_diag.py")


def _build_rsa4096_pem(path: Path) -> tuple[rsa.RSAPrivateKey, bytes, str]:
    priv = rsa.generate_private_key(public_exponent=65537, key_size=4096)
    pem = priv.private_bytes(
        encoding=serialization.Encoding.PEM,
        format=serialization.PrivateFormat.PKCS8,
        encryption_algorithm=serialization.NoEncryption(),
    )
    path.write_bytes(pem)
    pub_avb = sign_mod.encode_avb_pubkey(priv.public_key())
    return priv, pub_avb, hashlib.sha1(pub_avb).hexdigest()


def _make_signed_vbmeta(
    priv: rsa.RSAPrivateKey,
    pub_avb: bytes,
    chains: list[tuple[str, int, bytes]],
    extra_hash_desc: bytes = b"",
    rb: int = 0,
) -> bytes:
    desc_buf = bytearray()
    for pname, loc, cpk in chains:
        pn = pname.encode("utf-8")
        body = struct.pack(">IIII", loc, len(pn), len(cpk), 0) + (b"\x00" * 60) + pn + cpk
        while len(body) % 8 != 0:
            body += b"\x00"
        desc_buf.extend(struct.pack(">QQ", 4, len(body)) + body)
    desc_buf.extend(extra_hash_desc)

    aux = bytes(desc_buf) + pub_avb
    aux_sz = ((len(aux) + 63) // 64) * 64
    aux_block = aux.ljust(aux_sz, b"\x00")
    auth_sz = 576
    hdr = bytearray(256)
    struct.pack_into(
        ">4sIIQQIQQQQQQQQQQQII",
        hdr,
        0,
        b"AVB0",
        1,
        0,
        auth_sz,
        aux_sz,
        2,
        0,
        32,
        32,
        512,
        len(desc_buf),
        len(pub_avb),
        len(desc_buf) + len(pub_avb),
        0,
        0,
        len(desc_buf),
        rb,
        0,
        0,
    )
    hdr[128:141] = b"avbtool 1.3.0"
    payload = bytes(hdr) + aux_block
    digest = hashlib.sha256(payload).digest()
    sig = priv.sign(payload, padding.PKCS1v15(), hashes.SHA256())
    blob = bytes(hdr) + (digest + sig).ljust(auth_sz, b"\x00") + aux_block
    return blob.ljust(65536, b"\x00")


def _make_signed_boot_partition(
    priv: rsa.RSAPrivateKey,
    pub_avb: bytes,
    payload: bytes,
    rb: int = 1738713600,
    part_size: int = sign_mod.PARTITION_BYTES,
) -> bytes:
    salt = bytes.fromhex("1a1b2ccd543c29311e2799d34ddf3f03")
    digest = hashlib.sha256(salt + payload).digest()
    pn = b"boot"
    hbody = (
        struct.pack(">Q32sIIII", len(payload), b"sha256".ljust(32, b"\x00"), len(pn), len(salt), len(digest), 0)
        + (b"\x00" * 60)
        + pn
        + salt
        + digest
    )
    while len(hbody) % 8 != 0:
        hbody += b"\x00"
    desc = struct.pack(">QQ", 2, len(hbody)) + hbody

    # Property descriptor
    pk = b"com.android.build.boot.os_version"
    pv = b"16"
    pbody = struct.pack(">QQ", len(pk), len(pv)) + pk + b"\x00" + pv + b"\x00"
    while len(pbody) % 8 != 0:
        pbody += b"\x00"
    desc += struct.pack(">QQ", 0, len(pbody)) + pbody

    aux = desc + pub_avb
    aux_sz = ((len(aux) + 63) // 64) * 64
    aux_block = aux.ljust(aux_sz, b"\x00")
    auth_sz = 576
    hdr = bytearray(256)
    struct.pack_into(
        ">4sIIQQIQQQQQQQQQQQII",
        hdr,
        0,
        b"AVB0",
        1,
        0,
        auth_sz,
        aux_sz,
        2,
        0,
        32,
        32,
        512,
        len(desc),
        len(pub_avb),
        len(desc) + len(pub_avb),
        0,
        0,
        len(desc),
        rb,
        0,
        0,
    )
    signed_data = bytes(hdr) + aux_block
    sig = priv.sign(signed_data, padding.PKCS1v15(), hashes.SHA256())
    vb_blob = bytes(hdr) + (hashlib.sha256(signed_data).digest() + sig).ljust(auth_sz, b"\x00") + aux_block
    vb_off = ((len(payload) + 4095) // 4096) * 4096
    footer = struct.pack(">4sIIQQQ", b"AVBf", 1, 0, len(payload), vb_off, len(vb_blob)).ljust(64, b"\x00")
    out = bytearray(part_size)
    out[: len(payload)] = payload
    out[vb_off : vb_off + len(vb_blob)] = vb_blob
    out[-64:] = footer
    return bytes(out)


def _make_abl_with_key(pub_avb: bytes) -> bytes:
    rdata = pub_avb.ljust(((len(pub_avb) + 0x1FF) // 0x200) * 0x200, b"\x00")
    # Single ADR x0, 0x2000 from PC 0x1000
    imm = 0x2000 - 0x1000
    adr = 0x1000_0000 | ((imm & 3) << 29) | (((imm >> 2) & 0x7FFFF) << 5)
    text = struct.pack("<I", adr).ljust(0x200, b"\x00")
    hdr = bytearray(0x200)
    hdr[0:2] = b"MZ"
    struct.pack_into("<I", hdr, 0x3C, 0x40)
    hdr[0x40:0x44] = b"PE\x00\x00"
    struct.pack_into("<H", hdr, 0x46, 2)
    struct.pack_into("<H", hdr, 0x54, 0x70)
    opt = 0x58
    struct.pack_into("<H", hdr, opt, 0x20B)
    struct.pack_into("<I", hdr, opt + 60, 0x200)
    s0 = opt + 0x70
    hdr[s0 : s0 + 5] = b".text"
    struct.pack_into("<III", hdr, s0 + 12, 0x1000, len(text), 0x200)
    struct.pack_into("<I", hdr, s0 + 36, 0x6000_0020)
    s1 = s0 + 40
    hdr[s1 : s1 + 6] = b".rdata"
    struct.pack_into("<III", hdr, s1 + 12, 0x2000, len(rdata), 0x400)
    struct.pack_into("<I", hdr, s1 + 36, 0x4000_0040)
    pe = bytes(hdr) + text + rdata
    return (b"\x00" * 0x1078) + lzma.compress(pe, format=lzma.FORMAT_ALONE)


class TestResignTestkeyChain(unittest.TestCase):
    def test_resign_android_smoke_and_macos_esp_preserves_oem_chains_and_lun4_only(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            # Generate synthetic "OEM" key and "testkey" key; monkeypatch expected SHA1 for hermetic test
            oem_priv, oem_pub, oem_sha1 = _build_rsa4096_pem(root / "oem.pem")
            tk_priv, tk_pub, tk_sha1 = _build_rsa4096_pem(root / "testkey.pem")

            # Build synthetic .259 stock vbmeta_a (OEM-signed, all 3 chains OEM + 1 hash descriptor)
            extra_hash = sign_mod.make_hash_desc("init_boot", b"INIT_BOOT_RAMDISK", b"\x55" * 32)
            stock_vbmeta = root / "stock_vbmeta_a.img"
            stock_vbmeta.write_bytes(
                _make_signed_vbmeta(
                    oem_priv,
                    oem_pub,
                    [("boot", 3, oem_pub), ("recovery", 1, oem_pub), ("vbmeta_system", 2, oem_pub)],
                    extra_hash_desc=extra_hash,
                    rb=0,
                )
            )
            stock_boot = root / "stock_boot_a.img"
            stock_boot.write_bytes(
                _make_signed_boot_partition(oem_priv, oem_pub, b"ANDROID!" + b"\x42" * 4088, rb=1738713600)
            )
            good_abl = root / "abl_073.elf"
            good_abl.write_bytes(_make_abl_with_key(tk_pub))
            bad_abl = root / "abl_259_oem.elf"
            bad_abl.write_bytes(_make_abl_with_key(oem_pub))

            raw4 = root / "rawprogram4.xml"
            raw4.write_text(
                '<?xml version="1.0" ?><data>'
                '<program physical_partition_number="4" label="boot_a" start_sector="113318" num_partition_sectors="24576"/>'
                '<program physical_partition_number="4" label="vbmeta_a" start_sector="137946" num_partition_sectors="16"/>'
                '<program physical_partition_number="4" label="abl_a" start_sector="10000" num_partition_sectors="512"/>'
                "</data>",
                encoding="utf-8",
            )

            orig_resign_sha1 = resign.AOSP_TESTKEY_SHA1
            orig_sign_sha1 = resign.sign_mod.EXPECTED_PUBKEY_SHA1
            try:
                resign.AOSP_TESTKEY_SHA1 = tk_sha1
                resign.sign_mod.EXPECTED_PUBKEY_SHA1 = tk_sha1

                # 1. Must refuse OEM abl.elf
                with self.assertRaises(ValueError):
                    resign.build_testkey_chain_bundle(
                        stock_vbmeta=stock_vbmeta,
                        stock_boot=stock_boot,
                        testkey_abl=bad_abl,
                        avb_key=root / "testkey.pem",
                        out_dir=root / "out_bad",
                    )

                # 2. Stage A: Android smoke test
                out_a = root / "out_stage_a"
                man_a = resign.build_testkey_chain_bundle(
                    stock_vbmeta=stock_vbmeta,
                    stock_boot=stock_boot,
                    testkey_abl=good_abl,
                    avb_key=root / "testkey.pem",
                    out_dir=out_a,
                    rawprogram4=raw4,
                )
                self.assertEqual(man_a["mode"], "android-smoke")
                self.assertFalse(man_a["lun0_touched"])
                self.assertEqual(man_a["boot_a"]["rollback_index"], 1738713600)
                self.assertTrue(man_a["boot_a"]["signature_valid"])
                self.assertTrue(man_a["boot_a"]["payload_hash_valid"])
                self.assertEqual(man_a["vbmeta_a"]["overridden_chains"], ["boot"])
                # vbmeta_system and recovery keep OEM key untouched!
                self.assertEqual(man_a["vbmeta_a"]["preserved_chains"]["vbmeta_system"], oem_sha1)
                self.assertEqual(man_a["vbmeta_a"]["preserved_chains"]["recovery"], oem_sha1)
                # init_boot hash descriptor must be preserved verbatim
                rebuilt_vb_info = diag_mod.inspect_avb_image(out_a / "vbmeta_a_testkey.img")
                self.assertEqual(len(rebuilt_vb_info["hashes"]), 1)
                self.assertEqual(rebuilt_vb_info["hashes"][0]["partition"], "init_boot")

                # Verify QDL XML writes ONLY LUN4 and places abl_a LAST
                xml_root = ET.parse(out_a / "flash_testkey_chain_lun4.xml").getroot()
                progs = list(xml_root.iter("program"))
                self.assertEqual([p.attrib["label"] for p in progs], ["boot_a", "vbmeta_a", "abl_a"])
                self.assertTrue(all(p.attrib["physical_partition_number"] == "4" for p in progs))
                self.assertTrue(all(p.attrib["file_sector_offset"] == "0" for p in progs))

                # Reusing a faulty shim as the output must fail before writing an image.
                from _gpt_fixtures import make_synthetic_bootshim
                from multiboot.boot_hook_elden import _write_gki_v4

                old_payload = _write_gki_v4(make_synthetic_bootshim(poison_erhai=True))
                stock_boot.write_bytes(_make_signed_boot_partition(oem_priv, oem_pub, old_payload, rb=1738713600))
                rejected = root / "bad_payload"
                with self.assertRaisesRegex(ValueError, "Pitfall #71"):
                    resign.build_testkey_chain_bundle(
                        stock_vbmeta=stock_vbmeta, stock_boot=stock_boot, testkey_abl=good_abl,
                        avb_key=root / "testkey.pem", out_dir=rejected,
                    )
                self.assertFalse((rejected / "boot_a_testkey.img").exists())

                # 3. Stage B replaces that same payload while inheriting its verified metadata.
                raw_esp = root / "boot-elden-esp-raw.img"
                raw_esp.write_bytes(_write_gki_v4(make_synthetic_bootshim()))
                out_b = root / "out_stage_b"
                man_b = resign.build_testkey_chain_bundle(
                    stock_vbmeta=stock_vbmeta,
                    stock_boot=stock_boot,
                    testkey_abl=good_abl,
                    avb_key=root / "testkey.pem",
                    out_dir=out_b,
                    raw_esp_boot=raw_esp,
                )
                self.assertEqual(man_b["mode"], "macos-esp")
                self.assertEqual(man_b["boot_a"]["rollback_index"], 1738713600)
                self.assertNotEqual(man_b["boot_a"]["sha256"], man_a["boot_a"]["sha256"])
            finally:
                resign.AOSP_TESTKEY_SHA1 = orig_resign_sha1
                resign.sign_mod.EXPECTED_PUBKEY_SHA1 = orig_sign_sha1


if __name__ == "__main__":
    unittest.main()
