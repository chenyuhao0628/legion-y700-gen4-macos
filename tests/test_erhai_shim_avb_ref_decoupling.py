#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Regression tests for Pitfall #138: decoupling AVB reference validation from UEFI shim payload checks
and exact Stage 0 multiboot UEFI slicing in elden-sign-boot.py / verify_release.py."""
from __future__ import annotations

import gzip
import importlib.util
import io
from pathlib import Path
import struct
import sys
import tempfile
import tomllib
import unittest
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
INSTALLER_DIR = SCRIPTS_DIR / "installer"
CONFIG_TOML = REPO_ROOT / "config/elden_config.toml"
TESTKEY_PEM = REPO_ROOT / "keys/aosp_testkey_rsa4096.pem"

for p in (SCRIPTS_DIR, INSTALLER_DIR):
    if str(p) not in sys.path:
        sys.path.insert(0, str(p))


from cryptography.hazmat.primitives import serialization
from elden_wizard.backup import classify_boot_image_content
from multiboot import boot_hook_elden as hook
from test_diagnostics import _build_avb_image
from _gpt_fixtures import make_gpt4, make_synthetic_android_v4_boot, make_synthetic_bootshim, make_synthetic_stage0


def _load_mod(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


esb = _load_mod("elden_sign_boot_decouple_test", SCRIPTS_DIR / "elden-sign-boot.py")
vr = _load_mod("verify_release_decouple_test", SCRIPTS_DIR / "verify_release.py")
prep = _load_mod("elden_installer_prep_decouple_test", SCRIPTS_DIR / "elden-installer-prep.py")
ti = _load_mod("elden_tablet_install_decouple_test", INSTALLER_DIR / "elden_tablet_install.py")
bs = _load_mod("elden_boot_source_decouple_test", INSTALLER_DIR / "elden_boot_source.py")


def _make_v2(kernel: bytes) -> bytes:
    header = bytearray(hook.PAGE)
    struct.pack_into("<8sI", header, 0, b"ANDROID!", len(kernel))
    struct.pack_into("<II", header, 36, hook.PAGE, 2)
    return bytes(header) + kernel


class TestErhaiShimAvbRefDecoupling(unittest.TestCase):
    PART_BYTES = 256 * 1024

    @classmethod
    def setUpClass(cls) -> None:
        cls.key = serialization.load_pem_private_key(TESTKEY_PEM.read_bytes(), password=None)

    def signed_image(self, payload: bytes) -> bytes:
        return _build_avb_image(
            self.key, max(self.PART_BYTES, len(payload) + 8192),
            rollback_index=self.rb, props=self.props, payload=payload,
        )

    def setUp(self) -> None:
        self._td = tempfile.TemporaryDirectory()
        self.td = Path(self._td.name)
        self.props = {"com.android.build.boot.os_version": "16"}
        self.rb = 1738713600

        self.erhai_raw = hook._write_gki_v4(make_synthetic_bootshim(poison_erhai=True))
        self.clean_raw = hook._write_gki_v4(make_synthetic_bootshim())
        truncated = bytearray(self.clean_raw)
        struct.pack_into("<Q", truncated, hook.PAGE + 16, 8192)

        self.old_erhai_boot = self.td / "old_erhai_boot_a.img"
        self.old_erhai_boot.write_bytes(self.signed_image(self.erhai_raw))
        self.clean_raw_path = self.td / "clean_raw.img"
        self.clean_raw_path.write_bytes(self.clean_raw)
        self.erhai_raw_path = self.td / "erhai_raw.img"
        self.erhai_raw_path.write_bytes(self.erhai_raw)
        self.trunc_raw_path = self.td / "trunc_raw.img"
        self.trunc_raw_path.write_bytes(truncated)

    def tearDown(self) -> None:
        self._td.cleanup()

    def test_01_inspect_default_still_flags_erhai_while_ref_mode_passes_valid_avb(self) -> None:
        with mock.patch.object(esb, "PARTITION_BYTES", self.PART_BYTES):
            strict = esb.inspect_avb_boot(self.old_erhai_boot, expected_rollback_index=None)
            self.assertFalse(strict["passed"])
            self.assertIn("erhai_shim_ramoops_contamination", {i["code"] for i in strict["issues"]})

            ref_only = esb.inspect_avb_boot(
                self.old_erhai_boot, expected_rollback_index=None, check_shim_payload=False
            )
            self.assertTrue(ref_only["passed"], ref_only["issues"])
            self.assertEqual(ref_only["rollback_index"], self.rb)
            self.assertEqual(ref_only["props"], self.props)
            self.assertTrue(ref_only["signature_valid"])
            self.assertTrue(ref_only["payload_hash_valid"])

    def test_02_sign_boot_succeeds_from_contaminated_reference_and_produces_clean_output(self) -> None:
        out = self.td / "clean_signed.img"
        with mock.patch.object(esb, "PARTITION_BYTES", self.PART_BYTES):
            res = esb.sign_boot(
                self.clean_raw_path,
                out,
                TESTKEY_PEM,
                self.old_erhai_boot,
                match_reference_rollback=True,
            )
            self.assertTrue(res["passed"])
            self.assertEqual(res["rollback_index"], self.rb)
            self.assertEqual(res["props"], self.props)
            # Output passes strict inspect (check_shim_payload=True)
            strict_out = esb.inspect_avb_boot(out, expected_rollback_index=self.rb)
            self.assertTrue(strict_out["passed"], strict_out["issues"])

    def test_03_sign_boot_still_hard_blocks_contaminated_new_output(self) -> None:
        out = self.td / "bad_out.img"
        with mock.patch.object(esb, "PARTITION_BYTES", self.PART_BYTES):
            with self.assertRaisesRegex(ValueError, "Pitfall #71"):
                esb.sign_boot(
                    self.erhai_raw_path,
                    out,
                    TESTKEY_PEM,
                    self.old_erhai_boot,
                    match_reference_rollback=True,
                )
            with self.assertRaisesRegex(ValueError, "Pitfall #77"):
                esb.sign_boot(
                    self.trunc_raw_path,
                    out,
                    TESTKEY_PEM,
                    self.old_erhai_boot,
                    match_reference_rollback=True,
                )

    def test_04_repack_v2_and_pad_raw_still_hard_block_contaminated_output(self) -> None:
        v2_bad = _make_v2(make_synthetic_bootshim(poison_erhai=True))
        with self.assertRaisesRegex(ValueError, "Pitfall #71"):
            esb.repack_v2_to_gki_v4(v2_bad)

        pad_out = self.td / "padded.img"
        with mock.patch.object(ti, "BOOT_PARTITION_BYTES", self.PART_BYTES):
            with self.assertRaisesRegex(ValueError, "Pitfall #71"):
                ti.pad_raw_boot_to_partition(self.erhai_raw_path, pad_out)

    def test_repack_v4_checks_existing_v4_before_writing(self) -> None:
        out = self.td / "result.img"
        out.write_bytes(b"previous")
        argv = ["elden-sign-boot.py", "repack-v4", "--input", str(self.erhai_raw_path), "--output", str(out)]
        with mock.patch.object(sys, "argv", argv), mock.patch("sys.stderr", new=io.StringIO()) as err:
            self.assertEqual(esb.main(), 1)
            self.assertIn("Pitfall #71", err.getvalue())
        self.assertEqual(out.read_bytes(), b"previous")
        self.assertEqual(esb.repack_v2_to_gki_v4(self.clean_raw), (self.clean_raw, False))

    def test_05_verify_cli_accepts_contaminated_reference_but_rejects_contaminated_target(self) -> None:
        out = self.td / "clean_signed.img"
        with (
            mock.patch.object(esb, "PARTITION_BYTES", self.PART_BYTES),
            mock.patch("sys.stdout", new=io.StringIO()),
            mock.patch("sys.stderr", new=io.StringIO()),
        ):
            esb.sign_boot(
                self.clean_raw_path, out, TESTKEY_PEM, self.old_erhai_boot, match_reference_rollback=True
            )
            with mock.patch.object(sys, "argv", ["elden-sign-boot.py", "verify", str(out), "--reference", str(self.old_erhai_boot)]):
                self.assertEqual(esb.main(), 0)
            with mock.patch.object(sys, "argv", ["elden-sign-boot.py", "verify", str(self.old_erhai_boot), "--reference", str(self.old_erhai_boot)]):
                self.assertEqual(esb.main(), 1)

    def test_06_tablet_install_backup_and_final_sign_succeed_with_old_erhai_boot(self) -> None:
        bdir = self.td / "backup"
        out = self.td / "final_boot_a.img"
        with mock.patch.object(ti, "BOOT_PARTITION_BYTES", self.PART_BYTES), mock.patch.object(
            ti, "_load_module", return_value=esb
        ), mock.patch.object(esb, "PARTITION_BYTES", self.PART_BYTES):
            ref = ti.ensure_reference_boot_a(self.old_erhai_boot, bdir)
            self.assertIsNotNone(ref)
            ver = ti.sign_and_verify_final_boot_a(self.clean_raw_path, ref, out, key_path=TESTKEY_PEM)
            self.assertTrue(ver["passed"])
            self.assertEqual(ver["rollback_index"], self.rb)

    def test_07_detect_bootloader_unlocked_does_not_misclassify_locked_old_erhai_boot(self) -> None:
        missing_cmdline = self.td / "nonexistent_cmdline"
        with mock.patch.object(bs.ti, "_load_module", return_value=esb), mock.patch.object(
            esb, "PARTITION_BYTES", self.PART_BYTES
        ):
            self.assertFalse(
                bs.detect_bootloader_unlocked(
                    missing_cmdline, boot_dev=self.old_erhai_boot, probe_boot_dev=True
                )
            )

    def stage0_image(self, *, android: bool = True) -> tuple[bytes, int]:
        """Build with the production writer, so the test cannot redefine the metadata layout."""
        stock = None
        if android:
            stock = self.td / "android.img"
            boot, _ = make_synthetic_android_v4_boot()
            body = bytearray(boot)
            body[hook.PAGE + 1024 : hook.PAGE + 1032] = hook.ERHAI_RAMOOPS_CONSOLE_U64
            stock.write_bytes(body)
        raw = self.td / "multiboot.img"
        report = hook.build_multiboot_boot_a(
            stage0_bytes=make_synthetic_stage0(),
            bootshim_uefi_bytes=make_synthetic_bootshim(),
            android_boot_path=stock, out_path=raw, raw_only=True,
        )
        return raw.read_bytes(), hook.PAGE + report["uefi_offset"]

    def release_errors(self, raw: bytes) -> list[str]:
        signed = self.td / "multiboot_signed.img"
        signed.write_bytes(self.signed_image(raw))
        cfg = tomllib.loads(CONFIG_TOML.read_text())
        cfg["avb_redlines"]["boot_partition_bytes"] = signed.stat().st_size
        cfg["avb_redlines"]["required_rollback_index"] = self.rb
        errors, _ = vr.check_boot_a_avb(signed, cfg)
        return errors

    def test_08_stage0_exact_slice_ignores_coincidental_erhai_bytes_in_android_kernel(self) -> None:
        for android in (True, False):
            with self.subTest(android=android):
                raw, _ = self.stage0_image(android=android)
                size = struct.unpack_from("<I", raw, 8)[0]
                kernel = raw[hook.PAGE : hook.PAGE + size]
                expected = hook.try_unhook_kernel(kernel)["shim"]
                self.assertEqual(expected, make_synthetic_bootshim())
                self.assertTrue(esb._extract_stage0_uefi_slice(kernel) == expected, "wrong UEFI slice")
                self.assertEqual(esb.check_elden_boot_shim_payload(raw), [])
                self.assertEqual(self.release_errors(raw), [])

    def assert_rejected(self, raw: bytes, code: str, label: str) -> None:
        issues = esb.check_elden_boot_shim_payload(raw)
        errors = self.release_errors(raw)
        self.assertIn(code, {i["code"] for i in issues}, (issues, errors))
        self.assertTrue(any(label in error for error in errors), errors)

    def test_09_stage0_exact_slice_still_blocks_erhai_contamination_in_uefi_shim(self) -> None:
        raw, offset = self.stage0_image()
        bad = make_synthetic_bootshim(poison_erhai=True)
        self.assert_rejected(raw[:offset] + bad, "erhai_shim_ramoops_contamination", "Pitfall #71")

    def test_10_stage0_exact_slice_catches_truncated_fd_bytes_pitfall77(self) -> None:
        for android in (True, False):
            with self.subTest(android=android):
                raw, offset = self.stage0_image(android=android)
                image = bytearray(raw)
                struct.pack_into("<Q", image, offset + 16, 4096)
                self.assert_rejected(bytes(image), "shim_fd_bytes_truncated", "Pitfall #77")

    def test_multiboot_checks_the_compiled_fd_and_framebuffer_before_output(self) -> None:
        from test_prebuilt_and_macos_assembly import _fake_uefi_fd

        truncated = bytearray(make_synthetic_bootshim())
        struct.pack_into("<Q", truncated, 16, 8192)
        with self.assertRaisesRegex(ValueError, "Pitfall #77"):
            hook.compose_bootshim_uefi(truncated[:4096], truncated[4096:])

        bad_fb = bytearray(make_synthetic_bootshim())
        fv = _fake_uefi_fd(3392, 2400)
        bad_fb[4096 + 40 : 4096 + 40 + len(fv)] = fv
        raw, offset = self.stage0_image()
        self.assert_rejected(raw[:offset] + bad_fb, "erhai_uefi_framebuffer_3392x2400", "Pitfall #75")
        for shim, label in ((truncated, "Pitfall #77"), (bad_fb, "Pitfall #75")):
            for raw_only in (True, False):
                with self.subTest(label=label, raw_only=raw_only):
                    out = self.td / "bad-multiboot.img"
                    with self.assertRaisesRegex(ValueError, label):
                        hook.build_multiboot_boot_a(
                            stage0_bytes=make_synthetic_stage0(), bootshim_uefi_bytes=bytes(shim),
                            out_path=out, raw_only=raw_only, unsigned_avb=not raw_only,
                        )
                    self.assertFalse(out.exists())

    def test_invalid_stage0_metadata_is_rejected_by_both_output_checks(self) -> None:
        raw, _ = self.stage0_image()
        meta = raw.index(hook.STAGE0_META_MAGIC)
        for field, value in (("offset", meta - hook.PAGE), ("size", len(raw)), ("size", 1), ("size", 4096)):
            with self.subTest(field=field, value=value):
                image = bytearray(raw)
                struct.pack_into("<Q", image, meta + (32 if field == "offset" else 40), value)
                self.assert_rejected(bytes(image), "invalid_stage0_uefi", "Stage 0")
        self.assert_rejected(hook._write_gki_v4(raw[hook.PAGE : meta + 32]), "invalid_stage0_uefi", "Stage 0")

    def test_11_ref_mode_still_enforces_avb_signature_payload_hash_and_geometry(self) -> None:
        original = self.old_erhai_boot.read_bytes()
        vbmeta_offset = struct.unpack_from(">Q", original, len(original) - 44)[0]
        bad_sig = self.td / "bad_sig.img"
        data = bytearray(original)
        data[vbmeta_offset + 256 + 32] ^= 0xFF
        bad_sig.write_bytes(data)
        bad_hash = self.td / "bad_hash.img"
        data = bytearray(original)
        data[4096] ^= 0x55
        bad_hash.write_bytes(data)
        bad_size = self.td / "bad_size.img"
        bad_size.write_bytes(self.old_erhai_boot.read_bytes()[:-4096])

        with mock.patch.object(esb, "PARTITION_BYTES", self.PART_BYTES):
            r_sig = esb.inspect_avb_boot(bad_sig, expected_rollback_index=None, check_shim_payload=False)
            self.assertFalse(r_sig["passed"])
            self.assertIn("rsa_signature_invalid", {i["code"] for i in r_sig["issues"]})

            r_hash = esb.inspect_avb_boot(bad_hash, expected_rollback_index=None, check_shim_payload=False)
            self.assertFalse(r_hash["passed"])
            self.assertIn("payload_hash_mismatch", {i["code"] for i in r_hash["issues"]})

            r_sz = esb.inspect_avb_boot(bad_size, expected_rollback_index=None, check_shim_payload=False)
            self.assertFalse(r_sz["passed"])
            self.assertIn("partition_size_mismatch", {i["code"] for i in r_sz["issues"]})

    def test_12_unlocked_sign_inherits_props_and_rb_from_contaminated_ref(self) -> None:
        out = self.td / "unlocked_out.img"
        with mock.patch.object(esb, "PARTITION_BYTES", self.PART_BYTES):
            res = esb.sign_boot(
                self.clean_raw_path,
                out,
                TESTKEY_PEM,
                self.old_erhai_boot,
                match_reference_rollback=True,
                allow_unlocked=True,
            )
            self.assertTrue(res["passed"])
            self.assertEqual(res["rollback_index"], self.rb)
            self.assertEqual(res["props"], self.props)

    def prepare_installer(self, stock: Path, *, unlocked: bool, seed: bool, out_dir: Path) -> dict:
        installer = self.td / "installer.img"
        kernel = bytearray(4096)
        kernel[56:60] = b"ARMd"
        kernel[128:139] = b"-elden-inst"
        installer.write_bytes(hook._write_gki_v4(bytes(kernel)))
        gpt = self.td / "gpt4.bin"
        make_gpt4(gpt, "b")
        prepare = prep.prepare_unlocked_bl_installer if unlocked else prep.prepare_locked_bl_installer
        with (
            mock.patch.object(prep, "_load_sign_module", return_value=esb),
            mock.patch.object(prep, "BOOT_PARTITION_BYTES", stock.stat().st_size),
            mock.patch.object(esb, "PARTITION_BYTES", stock.stat().st_size),
        ):
            return prepare(
                installer_img=installer, stock_boot=stock, out_dir=out_dir, key_path=TESTKEY_PEM,
                cfg=tomllib.loads(CONFIG_TOML.read_text()), slot="b", gpt4=gpt, seed_inactive_boot=seed,
            )

    def test_13_installer_prep_succeeds_for_slot_b_with_contaminated_old_reference(self) -> None:
        for unlocked in (True, False):
            with self.subTest(unlocked=unlocked):
                result = self.prepare_installer(
                    self.old_erhai_boot, unlocked=unlocked, seed=False, out_dir=self.td / "prep-b",
                )
                self.assertTrue(Path(result["signed_image"]).is_file())
                self.assertEqual(Path(result["qdl_xml"]).name, "flash_installer_boot_b.xml")
                self.assertIsNone(result["seeded_inactive_boot"])

    def test_inactive_slot_requires_a_stock_android_image(self) -> None:
        candidate = self.td / "seed.img"
        android = bytearray(8192)
        android[56:60] = b"ARMd"
        stock = self.signed_image(hook._write_gki_v4(gzip.compress(android)))
        android[128:139] = b"-elden-inst"
        installer = self.signed_image(hook._write_gki_v4(gzip.compress(android)))
        multiboot, _ = self.stage0_image()
        bad_images = {
            "multiboot": self.signed_image(multiboot),
            "old_shim": self.old_erhai_boot.read_bytes(),
            "clean_shim": self.signed_image(self.clean_raw),
            "installer": installer,
            "empty_kernel": self.signed_image(hook._write_gki_v4(b"")),
        }
        for unlocked in (False, True):
            for name, image in bad_images.items():
                with self.subTest(unlocked=unlocked, source=name):
                    candidate.write_bytes(image)
                    out = self.td / f"bad-{unlocked}-{name}"
                    with self.assertRaisesRegex(ValueError, "seed-inactive-boot"):
                        self.prepare_installer(candidate, unlocked=unlocked, seed=True, out_dir=out)
                    self.assertFalse((out / "stock_boot_a_seed.img").exists())
                    self.assertFalse((out / "flash_installer_boot_b.xml").exists())
            with self.subTest(unlocked=unlocked, source="android"):
                candidate.write_bytes(stock)
                out = self.td / f"good-{unlocked}"
                result = self.prepare_installer(candidate, unlocked=unlocked, seed=True, out_dir=out)
                self.assertEqual(result["seeded_inactive_boot"], "stock_boot_a_seed.img")
                self.assertEqual((out / result["seeded_inactive_boot"]).read_bytes(), stock)

    def test_invalid_avb_cannot_replace_a_previously_verified_seed(self) -> None:
        out = self.td / "repeat"
        out.mkdir()
        seed = out / "stock_boot_a_seed.img"
        stock, _ = make_synthetic_android_v4_boot()
        previous = self.signed_image(stock)
        seed.write_bytes(previous)
        damaged = bytearray(previous)
        damaged[hook.PAGE + 1024] ^= 1
        candidate = self.td / "damaged.img"
        candidate.write_bytes(damaged)
        with self.assertRaisesRegex(ValueError, "payload_hash_mismatch"):
            self.prepare_installer(candidate, unlocked=True, seed=True, out_dir=out)
        self.assertEqual(seed.read_bytes(), previous)
        self.assertFalse((out / "flash_installer_boot_b.xml").exists())

    def test_desktop_and_device_agree_on_android_sources(self) -> None:
        raw, _ = self.stage0_image()
        image = self.td / "candidate.img"
        for payload, kind, usable in (
            (raw, "multiboot_with_android", True),
            (self.clean_raw, "macos_single_uefi", False),
            (hook._write_gki_v4(b""), "invalid", False),
            (_make_v2(make_synthetic_android_v4_boot()[1]), "invalid", False),
            (hook._write_gki_v4(b"\x1f\x8btruncated"), "invalid", False),
            (make_synthetic_android_v4_boot()[0], "stock_android", True),
        ):
            with self.subTest(kind=kind):
                image.write_bytes(payload)
                self.assertEqual(classify_boot_image_content(image)["kind"], kind)
                self.assertEqual(bs._is_valid_android_gki_boot(image), usable)


if __name__ == "__main__":
    unittest.main()
