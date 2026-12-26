#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit tests for user-facing diagnostic hints and AVB non-early-exit inspection."""
from __future__ import annotations

import hashlib
import importlib.util
import struct
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest import mock

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

REPO_ROOT = Path(__file__).resolve().parent.parent
CONFIG_PATH = REPO_ROOT / "config/elden_config.toml"


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


esb = _load_module("elden_sign_boot", REPO_ROOT / "scripts/elden-sign-boot.py")
cfp = _load_module("check_firmware_pins", REPO_ROOT / "scripts/check_firmware_pins.py")
vr = _load_module("verify_release_diag", REPO_ROOT / "scripts/verify_release.py")


def _build_avb_image(
    priv: rsa.RSAPrivateKey,
    part_bytes: int,
    rollback_index: int = 0,
    flags: int = 0,
    location: int = 0,
    props: dict[str, str] | None = None,
    payload: bytes = b"ANDROID!" + b"\x00" * 4088,
) -> bytes:
    pk_blob = esb.encode_avb_pubkey(priv.public_key())
    orig_size = len(payload)
    vb_off = esb.round_up(orig_size, esb.BLOCK_SIZE)
    salt = hashlib.sha256(b"unit-test-salt").digest()
    desc_blob = esb.make_hash_desc("boot", payload, salt)
    for k, v in (props or {}).items():
        desc_blob += esb.make_prop_desc(k, v)
    aux_raw = desc_blob + pk_blob
    aux_sz = esb.round_up(len(aux_raw), 64)
    aux = aux_raw.ljust(aux_sz, b"\0")
    auth_sz = esb.round_up(32 + 512, 64)
    header = struct.pack(
        ">4sIIQQIQQQQQQQQQQQII48s80s",
        b"AVB0", 1, 0,
        auth_sz, aux_sz, esb.EXPECTED_ALG,
        0, 32, 32, 512,
        len(desc_blob), len(pk_blob), 0, 0,
        0, len(desc_blob),
        rollback_index, flags, location,
        b"avbtool 1.3.0".ljust(48, b"\0"), b"\0" * 80,
    )
    signed_payload = header + aux
    h_digest = hashlib.sha256(signed_payload).digest()
    sig = priv.sign(signed_payload, padding.PKCS1v15(), hashes.SHA256())
    auth = (h_digest + sig).ljust(auth_sz, b"\0")
    vbmeta_blob = header + auth + aux
    footer = struct.pack(">4sIIQQQ28s", b"AVBf", 1, 0, orig_size, vb_off, len(vbmeta_blob), b"\0" * 28)
    out = bytearray(part_bytes)
    out[:orig_size] = payload
    out[vb_off : vb_off + len(vbmeta_blob)] = vbmeta_blob
    out[-64:] = footer
    return bytes(out)


class TestEldenSignBootDiagnostics(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.part_bytes = 65536
        cls.test_priv = rsa.generate_private_key(public_exponent=65537, key_size=4096)
        cls.other_priv = rsa.generate_private_key(public_exponent=65537, key_size=4096)
        cls.test_pk_sha1 = hashlib.sha1(esb.encode_avb_pubkey(cls.test_priv.public_key())).hexdigest()
        cls.test_pem = cls.test_priv.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
        cls.props_a16 = {
            "com.android.build.boot.os_version": "16",
            "com.android.build.boot.security_patch": "2026-07-05",
        }
        cls.img_a16_testkey = _build_avb_image(
            cls.test_priv, cls.part_bytes, rollback_index=1738713600, props=cls.props_a16
        )
        cls.img_a16_other = _build_avb_image(
            cls.other_priv, cls.part_bytes, rollback_index=1738713600, props=cls.props_a16
        )

    def test_inspect_nonzero_rb_does_not_abort_before_pubkey_and_emits_hint(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "boot_a.img"
            p.write_bytes(self.img_a16_testkey)
            with mock.patch.object(esb, "PARTITION_BYTES", self.part_bytes), mock.patch.object(
                esb, "EXPECTED_PUBKEY_SHA1", self.test_pk_sha1
            ):
                info = esb.inspect_avb_boot(p)
        self.assertFalse(info["passed"])
        self.assertEqual(info["rollback_index"], 1738713600)
        self.assertEqual(info["pubkey_sha1"], self.test_pk_sha1)
        self.assertTrue(info["pubkey_matches_aosp_testkey"])
        self.assertTrue(info["signature_valid"])
        self.assertTrue(info["payload_hash_valid"])
        self.assertEqual(info["props"], self.props_a16)
        codes = [it["code"] for it in info["issues"]]
        self.assertEqual(codes, ["rollback_index_mismatch"])
        self.assertIn("1.5.10.096", info["issues"][0]["hint"])
        self.assertIn("--match-reference-rollback", info["issues"][0]["hint"])

    def test_inspect_reports_both_pubkey_and_rollback_issues_together(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "boot_oem.img"
            p.write_bytes(self.img_a16_other)
            with mock.patch.object(esb, "PARTITION_BYTES", self.part_bytes), mock.patch.object(
                esb, "EXPECTED_PUBKEY_SHA1", self.test_pk_sha1
            ):
                info = esb.inspect_avb_boot(p)
        self.assertFalse(info["passed"])
        self.assertFalse(info["pubkey_matches_aosp_testkey"])
        self.assertTrue(info["signature_valid"])
        codes = {it["code"] for it in info["issues"]}
        self.assertIn("pubkey_mismatch", codes)
        self.assertIn("rollback_index_mismatch", codes)

    def test_verify_and_sign_with_match_reference_rollback(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            ref = td_p / "ref_boot.img"
            raw = td_p / "raw_boot.img"
            out = td_p / "signed_boot.img"
            key = td_p / "testkey.pem"
            ref.write_bytes(self.img_a16_testkey)
            raw.write_bytes(b"ANDROID!" + b"\x11" * 4088)
            key.write_bytes(self.test_pem)

            with mock.patch.object(esb, "PARTITION_BYTES", self.part_bytes), mock.patch.object(
                esb, "EXPECTED_PUBKEY_SHA1", self.test_pk_sha1
            ):
                # Default sign still enforces rb=0 baseline
                with self.assertRaises(ValueError):
                    esb.sign_boot(raw, out, key, ref, match_reference_rollback=False)

                # Explicit opt-in inherits exact stock rollback_index=1738713600
                verified = esb.sign_boot(raw, out, key, ref, match_reference_rollback=True)
                self.assertTrue(verified["passed"])
                self.assertEqual(verified["rollback_index"], 1738713600)
                self.assertEqual(verified["props"], self.props_a16)

                # Never allows signing against a non-testkey reference even with flag
                bad_ref = td_p / "ref_oem.img"
                bad_ref.write_bytes(self.img_a16_other)
                with self.assertRaises(ValueError):
                    esb.sign_boot(raw, out, key, bad_ref, match_reference_rollback=True)

    def test_pitfall70_repack_v2_to_gki_v4_and_reject_v2_boot_a(self) -> None:
        # Build a synthetic Android Boot Header v2 image (with appended dummy DTB)
        kernel = b"\x10\x00\x00\x14" + (b"\x00" * 52) + b"ARMd" + (b"\xAB" * 5000)
        dtb = b"\xd0\x0d\xfe\xed" + (b"\xCD" * 1020)
        v2_hdr = bytearray(4096)
        struct.pack_into("<8s10I", v2_hdr, 0, b"ANDROID!", len(kernel), 0x8000, 0, 0, 0, 0, 0x100, 4096, 2, 0)
        struct.pack_into("<IIQ", v2_hdr, 1644, 1660, len(dtb), 0x1F00000)
        v2_raw = (
            bytes(v2_hdr)
            + kernel
            + b"\x00" * ((-len(kernel)) % 4096)
            + dtb
            + b"\x00" * ((-len(dtb)) % 4096)
        )

        # 1. repack_v2_to_gki_v4 strips DTB and emits GKI v4 (hv=4, hdr_sz=1584, exact kernel)
        v4_raw, changed = esb.repack_v2_to_gki_v4(v2_raw)
        self.assertTrue(changed)
        self.assertEqual(v4_raw[:8], b"ANDROID!")
        self.assertEqual(struct.unpack_from("<I", v4_raw, 8)[0], len(kernel))
        self.assertEqual(struct.unpack_from("<I", v4_raw, 20)[0], 1584)
        self.assertEqual(struct.unpack_from("<I", v4_raw, 40)[0], 4)
        self.assertEqual(v4_raw[4096 : 4096 + len(kernel)], kernel)
        self.assertNotIn(b"\xd0\x0d\xfe\xed", v4_raw)

        # 2. sign_boot auto-converts v2 input into GKI v4 output
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            ref = td_p / "ref_boot.img"
            raw = td_p / "raw_v2.img"
            out = td_p / "signed_v4.img"
            key = td_p / "testkey.pem"
            ref.write_bytes(self.img_a16_testkey)
            raw.write_bytes(v2_raw)
            key.write_bytes(self.test_pem)

            with mock.patch.object(esb, "PARTITION_BYTES", self.part_bytes), mock.patch.object(
                esb, "EXPECTED_PUBKEY_SHA1", self.test_pk_sha1
            ):
                verified = esb.sign_boot(raw, out, key, ref, match_reference_rollback=True)
                self.assertTrue(verified["passed"])
                self.assertEqual(verified["boot_header_version"], 4)

                # 3. inspect_avb_boot & verify_release.check_boot_a_avb hard-reject v2 signed boot_a
                bad_v2_signed = td_p / "signed_v2_bad.img"
                bad_v2_signed.write_bytes(
                    _build_avb_image(
                        self.test_priv,
                        self.part_bytes,
                        rollback_index=1738713600,
                        props=self.props_a16,
                        payload=v2_raw,
                    )
                )

                insp = esb.inspect_avb_boot(bad_v2_signed, expected_rollback_index=1738713600)
                self.assertFalse(insp["passed"])
                self.assertTrue(insp["signature_valid"])
                self.assertTrue(insp["payload_hash_valid"])
                self.assertIn("boot_header_v2_unsupported", {it["code"] for it in insp["issues"]})

                cfg = tomllib.loads(CONFIG_PATH.read_text())
                cfg["avb_redlines"]["boot_partition_bytes"] = self.part_bytes
                cfg["avb_redlines"]["required_rollback_index"] = 1738713600
                cfg["avb_redlines"]["required_pubkey_sha1"] = self.test_pk_sha1
                vr_errs, _ = vr.check_boot_a_avb(bad_v2_signed, cfg)
                self.assertTrue(any("Pitfall #70" in e for e in vr_errs))

    def test_pitfall71_rejects_erhai_shim_ramoops_in_boot_a(self) -> None:
        def _make_v4_with_shim(console_base: int, console_size: int) -> bytes:
            shim = (
                b"\x10\x00\x00\x14"
                + (b"\x00" * 52)
                + b"ARMd"
                + b"UEFI SHIM armed\x00"
                + struct.pack("<QI", console_base, console_size)
                + (b"\x00" * 100)
            )
            fd = (b"\x00" * 40) + b"_FVH" + (b"\x00" * 200)
            kernel = shim + fd
            hdr = bytearray(4096)
            struct.pack_into("<8sIIII16sI", hdr, 0, b"ANDROID!", len(kernel), 0, 0, 1584, b"\x00" * 16, 4)
            return bytes(hdr) + kernel + b"\x00" * ((-len(kernel)) % 4096)

        bad_erhai_raw = _make_v4_with_shim(0xAFFFA0000, 0x40000)
        good_elden_raw = _make_v4_with_shim(0xC2000000, 0x200000)

        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            ref = td_p / "ref_boot.img"
            bad_raw = td_p / "bad_raw.img"
            good_raw = td_p / "good_raw.img"
            out = td_p / "signed.img"
            key = td_p / "testkey.pem"
            ref.write_bytes(self.img_a16_testkey)
            bad_raw.write_bytes(bad_erhai_raw)
            good_raw.write_bytes(good_elden_raw)
            key.write_bytes(self.test_pem)

            with mock.patch.object(esb, "PARTITION_BYTES", self.part_bytes), mock.patch.object(
                esb, "EXPECTED_PUBKEY_SHA1", self.test_pk_sha1
            ):
                # sign_boot refuses OnePlus erhai shim (0xAFFFA0000)
                with self.assertRaisesRegex(ValueError, "Pitfall #71"):
                    esb.sign_boot(bad_raw, out, key, ref, match_reference_rollback=True)

                # sign_boot accepts clean TB322FC elden shim (0xC2000000)
                ok = esb.sign_boot(good_raw, out, key, ref, match_reference_rollback=True)
                self.assertTrue(ok["passed"])

                # inspect_avb_boot & verify_release.check_boot_a_avb reject already-signed erhai shim boot_a
                bad_signed = td_p / "bad_signed.img"
                bad_signed.write_bytes(
                    _build_avb_image(
                        self.test_priv,
                        self.part_bytes,
                        rollback_index=1738713600,
                        props=self.props_a16,
                        payload=bad_erhai_raw,
                    )
                )
                bad_info = esb.inspect_avb_boot(bad_signed, expected_rollback_index=1738713600)
                self.assertFalse(bad_info["passed"])
                self.assertIn("erhai_shim_ramoops_contamination", {i["code"] for i in bad_info["issues"]})

                cfg = tomllib.loads(CONFIG_PATH.read_text())
                cfg["avb_redlines"]["boot_partition_bytes"] = self.part_bytes
                cfg["avb_redlines"]["required_pubkey_sha1"] = self.test_pk_sha1
                cfg["avb_redlines"]["required_rollback_index"] = 1738713600
                errs, _meta = vr.check_boot_a_avb(bad_signed, cfg)
                self.assertTrue(any("Pitfall #71" in e for e in errs), errs)
                ok_errs, _meta2 = vr.check_boot_a_avb(out, cfg)
                self.assertEqual(ok_errs, [])


class TestFirmwarePinDiagnostics(unittest.TestCase):
    def test_missing_wifi_and_signed_mbn_mismatch_emit_actionable_hints(self) -> None:
        cfg = tomllib.loads(CONFIG_PATH.read_text())
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "elden_gpu_fw").mkdir()
            (root / "elden_video_fw").mkdir()
            (root / "elden_gpu_fw/gen80000_zap.mbn").write_bytes(b"zuxos-358-zap")
            (root / "elden_video_fw/vpu35_4v.mbn").write_bytes(b"zuxos-358-vpu")
            lines, hints, _passed, failed = cfp.check_firmware_dir(root, cfg, require_video=True)
        self.assertGreater(failed, 0)
        joined_hints = "\n".join(hints)
        self.assertIn("modem_a", joined_hints)
        self.assertIn("1.5.10.096", joined_hints)
        self.assertIn("StockFirmware.h", joined_hints)
        self.assertIn("docs/TROUBLESHOOTING.md#firmware-pins", joined_hints)
        self.assertTrue(any("[MISSING] elden_wifi_fw/amss20.bin" in ln for ln in lines))

    def test_banned_oplus_blob_is_flagged_explicitly(self) -> None:
        cfg = tomllib.loads(CONFIG_PATH.read_text())
        fake_oplus = b"fake-oplus-zap-blob"
        cfg["firmware"]["oplus_zap_sha256_banned"] = hashlib.sha256(fake_oplus).hexdigest()
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "elden_gpu_fw").mkdir()
            (root / "elden_gpu_fw/gen80000_zap.mbn").write_bytes(fake_oplus)
            lines, hints, _passed, failed = cfp.check_firmware_dir(root, cfg)
        self.assertGreater(failed, 0)
        self.assertTrue(any(ln.startswith("[BANNED]") and "gen80000_zap.mbn" in ln for ln in lines))
        self.assertTrue(any("BANNED OnePlus firmware" in h for h in hints))


class TestVerifyReleaseHints(unittest.TestCase):
    def test_format_error_hints_covers_key_failure_classes(self) -> None:
        sample_errors = [
            "GREEN LOCK REDLINE VIOLATION: rollback_index=1738713600 (MUST be 0)",
            "GREEN LOCK REDLINE VIOLATION: pubkey SHA-1=deadbeef (MUST be 2597c218)",
            "REDLINE VIOLATION: XML <program #1 macos_esp> writes LUN0 [100..200], overlapping protected sda1..sda15 [6..5972391]!",
            "XML <program #1 macos_esp> mismatch: got LUN0 6234536+262144, expected LUN0 86835200+262144",
            "XML <program #1 macos_esp>: missing required attribute file_sector_offset (qdl v2.9.1 rejects it)",
            "BANNED driver 'org.erhai.driver.ErhaiPump' found in BOOT.BIN!",
            "Lenovo gen80000_zap.mbn SHA-256 (fe464b2249e0...) NOT found in BOOT.BIN",
            "UNKNOWN BOOT-ARG 'sm8750-sleep-max-s=20' not in allowlist",
        ]
        hints = vr.format_error_hints(sample_errors)
        joined = "\n".join(hints)
        self.assertIn("docs/TROUBLESHOOTING.md#avb-rollback-index", joined)
        self.assertIn("docs/TROUBLESHOOTING.md#qdl-xml-lba", joined)
        self.assertIn("docs/TROUBLESHOOTING.md#banned-modules", joined)
        self.assertIn("docs/TROUBLESHOOTING.md#firmware-pins", joined)
        self.assertIn("docs/TROUBLESHOOTING.md#boot-args", joined)
        # Deduplicated: calling with duplicated errors does not double hints
        self.assertEqual(hints, vr.format_error_hints(sample_errors + sample_errors))


if __name__ == "__main__":
    unittest.main()
