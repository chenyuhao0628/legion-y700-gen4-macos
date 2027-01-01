#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit & integration tests for the TB322FC (elden) multi-OS coexistence toolkit."""
from __future__ import annotations

import hashlib
import json
import struct
import subprocess
import sys
import tempfile
import unittest
import uuid
import zlib
from pathlib import Path

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import elden_multiboot  # noqa: E402
from multiboot.boot_hook_elden import (  # noqa: E402
    ELDEN_RAMOOPS_BASE_U64,
    ERHAI_RAMOOPS_CONSOLE_U64,
    PARTITION_BYTES,
    STAGE0_META_MAGIC,
    V4_HEADER_BYTES,
    build_multiboot_boot_a,
    inspect_elden_boot_image,
    try_unhook_kernel,
)
from multiboot.doctor import audit_multiboot_bundle  # noqa: E402
from multiboot.gpt_planner import (  # noqa: E402
    BACKUP_GPT_BYTES,
    GPT_ENTRY_SIZE,
    GPT_HEADER_FMT,
    GPT_HEADER_SIZE,
    PRIMARY_GPT_BYTES,
    SECTOR_SIZE,
    USERDATA_FIRST_LBA,
    MultiBootSizing,
    carve_multiboot_gpt,
    inspect_lun0_gpt,
    load_protected_contract,
)
from multiboot.menu_builder import (  # noqa: E402
    generate_multiboot_unixnu_toml,
    set_default_in_toml,
    validate_unixnu_toml,
)
from multiboot.os_catalog import (  # noqa: E402
    GUID_ANDROID_USERDATA,
    GUID_EFI_SYSTEM,
    GUID_LINUX_FS,
    GUID_MACOS_NVRAM,
    GUID_MS_BASIC_DATA,
    normalize_systems,
)

from _gpt_fixtures import (  # noqa: E402
    BOARD_TOML,
    _crc32,
    make_synthetic_android_v4_boot,
    make_synthetic_bootshim,
    make_synthetic_stage0,
    make_synthetic_stock_lun0_gpt,
    overlapping_pair,
)


class TestOsCatalogAndTiers(unittest.TestCase):
    def test_tier_gating_blocks_experimental_and_research_without_flags(self):
        self.assertEqual(normalize_systems(["android", "macos", "ubuntu"]), ("macos", "linux", "android"))
        with self.assertRaises(ValueError):
            normalize_systems(["macos", "ipados"])
        with self.assertRaises(ValueError):
            normalize_systems(["macos", "windows"])
        self.assertEqual(
            normalize_systems(["win11", "ios", "android", "linux", "macos"], allow_experimental=True, allow_research=True),
            ("macos", "linux", "android", "ipados", "windows"),
        )


class TestMultiBootGptPlanner(unittest.TestCase):
    def test_triple_boot_512gb_and_256gb_carve_redlines(self):
        for sectors, expected_sku in ((247_742_464, "1TB"), (123_871_232, "512GB"), (61_400_000, "256GB")):
            stock = make_synthetic_stock_lun0_gpt(total_sectors=sectors)
            res = carve_multiboot_gpt(
                stock,
                ["android", "linux", "macos"],
                sizing=MultiBootSizing(shared_gib=16),
            )
            self.assertEqual(len(res["primary_blob"]), PRIMARY_GPT_BYTES)
            self.assertEqual(len(res["backup_blob"]), BACKUP_GPT_BYTES)
            # Protected sda1..sda15 MUST be 100% byte-identical
            self.assertEqual(
                res["primary_blob"][2 * SECTOR_SIZE : 2 * SECTOR_SIZE + 15 * GPT_ENTRY_SIZE],
                stock[2 * SECTOR_SIZE : 2 * SECTOR_SIZE + 15 * GPT_ENTRY_SIZE],
            )
            lay = res["layout"]
            self.assertEqual(lay["sku_guess"], expected_sku)
            by_name = lay["by_name"]
            self.assertEqual(by_name["macos_esp"]["type_guid"], GUID_EFI_SYSTEM)
            self.assertGreaterEqual(by_name["macos_esp"]["start_sector"], 6_000_000)
            self.assertEqual(by_name["macos_nvram"]["type_guid"], GUID_MACOS_NVRAM)
            self.assertEqual(by_name["macos_nvram"]["size_mib"], 8)
            self.assertIn("shared_data", by_name)
            self.assertEqual(by_name["shared_data"]["type_guid"], GUID_LINUX_FS)
            self.assertNotEqual(by_name["shared_data"]["type_guid"], GUID_MS_BASIC_DATA)
            self.assertGreater(by_name["macos"]["macos_disk_size_mib"], 60_000)
            # Only ONE EF00 partition and ZERO 0700 partitions on LUN0 (Pitfall #115)
            ef00 = [p["name"] for p in res["inspected"]["partitions"] if p["type_guid"] == GUID_EFI_SYSTEM]
            self.assertEqual(ef00, ["macos_esp"])
            ms_basic = [p["name"] for p in res["inspected"]["partitions"] if p["type_guid"] == GUID_MS_BASIC_DATA]
            self.assertEqual(ms_basic, [])

    def test_all_5os_lab_fits_inside_stock_32_gpt_entries_on_512gb(self):
        stock = make_synthetic_stock_lun0_gpt(total_sectors=123_871_232, num_entries=32)
        res = carve_multiboot_gpt(
            stock,
            ["android", "linux", "macos", "ipados", "windows"],
            sizing=MultiBootSizing(
                android_gib=64,
                linux_gib=64,
                ipados_gib=48,
                windows_gib=80,
                shared_gib=16,
            ),
            allow_experimental=True,
            allow_research=True,
        )
        names = [p["name"] for p in res["layout"]["partitions"]]
        self.assertEqual(
            names,
            ["userdata", "macos_esp", "macos_nvram", "linux_rootfs", "ipados", "windows_msr", "windows", "shared_data", "macos"],
        )
        self.assertLessEqual(len(res["inspected"]["partitions"]), 32)
        self.assertGreaterEqual(res["layout"]["by_name"]["macos"]["size_gib"], 160.0)

    def test_all_5os_on_256gb_rejected_cleanly_for_insufficient_capacity(self):
        stock_256 = make_synthetic_stock_lun0_gpt(total_sectors=61_400_000)
        with self.assertRaises(ValueError):
            carve_multiboot_gpt(
                stock_256,
                ["android", "linux", "macos", "ipados", "windows"],
                allow_experimental=True,
                allow_research=True,
            )

    def test_tampered_protected_sda1_is_rejected(self):
        stock = bytearray(make_synthetic_stock_lun0_gpt())
        # Corrupt sda1 first_lba (offset 2*4096 + 32) and recompute CRCs
        struct.pack_into("<Q", stock, 2 * SECTOR_SIZE + 32, 7)
        ecrc = _crc32(bytes(stock[2 * SECTOR_SIZE : 2 * SECTOR_SIZE + 32 * GPT_ENTRY_SIZE]))
        struct.pack_into("<I", stock, SECTOR_SIZE + 88, ecrc)
        struct.pack_into("<I", stock, SECTOR_SIZE + 16, 0)
        hcrc = _crc32(bytes(stock[SECTOR_SIZE : SECTOR_SIZE + GPT_HEADER_SIZE]))
        struct.pack_into("<I", stock, SECTOR_SIZE + 16, hcrc)
        with self.assertRaises(ValueError) as ctx:
            inspect_lun0_gpt(bytes(stock))
        self.assertIn("REDLINE MISMATCH", str(ctx.exception))

    def test_shared_repair_preserves_layout_and_requires_matched_backup(self):
        import elden_gpt_carve as gpt

        original = carve_multiboot_gpt(
            make_synthetic_stock_lun0_gpt(), ["android", "linux", "macos"],
            sizing=MultiBootSizing(android_gib=64, linux_gib=40, shared_gib=8),
        )
        expected = gpt.installed_partitions(original["inspected"])
        shared = expected["shared_data"]
        offset = (shared["number"] - 1) * GPT_ENTRY_SIZE

        def legacy(blob, entries, header):
            data = bytearray(blob)
            data[entries + offset : entries + offset + 16] = uuid.UUID(GUID_MS_BASIC_DATA).bytes_le
            struct.pack_into("<I", data, header + 88, _crc32(data[entries : entries + 32 * GPT_ENTRY_SIZE]))
            struct.pack_into("<I", data, header + 16, 0)
            struct.pack_into("<I", data, header + 16, _crc32(data[header : header + GPT_HEADER_SIZE]))
            return bytes(data)

        main = legacy(original["primary_blob"], 2 * SECTOR_SIZE, SECTOR_SIZE)
        tail = legacy(original["backup_blob"], 0, 4 * SECTOR_SIZE)
        with self.assertRaisesRegex(ValueError, "shared_data.*modem_a"):
            gpt.installed_partitions(inspect_lun0_gpt(main))
        with tempfile.TemporaryDirectory() as td:
            out = Path(td) / "repair"
            with self.assertRaisesRegex(ValueError, "Backup GPT"):
                gpt.export_shared_data_repair(main, original["backup_blob"], out)
            self.assertFalse(out.exists())
            gpt.export_shared_data_repair(main, tail, out)
            self.assertEqual((out / "gpt_main0.bin").read_bytes(), original["primary_blob"])
            self.assertEqual((out / "gpt_backup0.bin").read_bytes(), original["backup_blob"])
            with self.assertRaises(FileExistsError):
                gpt.export_shared_data_repair(main, tail, out)
            with self.assertRaisesRegex(ValueError, "未发现"):
                gpt.export_shared_data_repair(original["primary_blob"], original["backup_blob"], out)

    def test_unknown_tail_overlap_and_missing_partitions_block_planning(self):
        import elden_gpt_carve as gpt

        original = carve_multiboot_gpt(make_synthetic_stock_lun0_gpt(), ["android", "macos"],
                                       sizing=MultiBootSizing(android_gib=64, shared_gib=8))
        with self.assertRaisesRegex(ValueError, "refused removal.*shared_data"):
            carve_multiboot_gpt(original["primary_blob"], ["android", "macos"],
                                sizing=MultiBootSizing(android_gib=64), keep_existing=True)
        parts = gpt.installed_partitions(original["inspected"])
        shared = parts["shared_data"]
        pos = 2 * SECTOR_SIZE + (shared["number"] - 1) * GPT_ENTRY_SIZE

        def modified(**fields):
            entry = {**shared, **fields}
            data = bytearray(original["primary_blob"])
            data[pos : pos + GPT_ENTRY_SIZE] = gpt._pack_entry(
                uuid.UUID(entry["type_guid"]), uuid.UUID(entry["unique_guid"]),
                entry["first_lba"], entry["last_lba"], entry["attrs"], entry["name"],
            )
            struct.pack_into("<I", data, SECTOR_SIZE + 88, _crc32(data[8192 : 8192 + 32 * GPT_ENTRY_SIZE]))
            struct.pack_into("<I", data, SECTOR_SIZE + 16, 0)
            struct.pack_into("<I", data, SECTOR_SIZE + 16, _crc32(data[SECTOR_SIZE : SECTOR_SIZE + GPT_HEADER_SIZE]))
            return bytes(data)

        for bad, hint in (
            (modified(name="macos"), "重复"),
            (modified(first_lba=parts["macos_nvram"]["first_lba"]), "重叠"),
            (modified(last_lba=original["inspected"]["backup_lba"]), "超出"),
        ):
            for inspect in (inspect_lun0_gpt, gpt.inspect_lun0_gpt):
                with self.assertRaisesRegex(ValueError, hint):
                    inspect(bad)
        unknown = modified(name="rom_data")
        with self.assertRaisesRegex(ValueError, "rom_data"):
            gpt.carve_lun0_gpt(unknown)
        with self.assertRaisesRegex(ValueError, "rom_data"):
            carve_multiboot_gpt(unknown, ["android", "macos"])
        for name in ("macos", "macos_esp", "macos_nvram"):
            info = inspect_lun0_gpt(original["primary_blob"])
            info["partitions"] = [p for p in info["partitions"] if p["name"] != name]
            with self.assertRaisesRegex(ValueError, name):
                gpt.installed_partitions(info)
        parts["macos_nvram"]["num_sectors"] -= 1
        with self.assertRaisesRegex(ValueError, "macos_nvram"):
            gpt.installed_partitions(original["inspected"])

    def test_keep_existing_blocks_shifting_carved_partitions(self):
        stock = make_synthetic_stock_lun0_gpt()
        first = carve_multiboot_gpt(stock, ["android", "macos"], sizing=MultiBootSizing(android_gib=64))
        # Identical layout with keep_existing=True succeeds and preserves unique GUIDs
        same = carve_multiboot_gpt(
            first["primary_blob"], ["android", "macos"], sizing=MultiBootSizing(android_gib=64), keep_existing=True
        )
        self.assertEqual(
            same["layout"]["by_name"]["macos"]["unique_guid"],
            first["layout"]["by_name"]["macos"]["unique_guid"],
        )
        # Changing android_gib shifts macos_esp and MUST be rejected
        with self.assertRaises(ValueError):
            carve_multiboot_gpt(
                first["primary_blob"], ["android", "macos"], sizing=MultiBootSizing(android_gib=128), keep_existing=True
            )


class TestMenuBuilder(unittest.TestCase):
    def test_triple_boot_and_5os_menu_invariants(self):
        toml_3 = generate_multiboot_unixnu_toml(["android", "linux", "macos"])
        v3 = validate_unixnu_toml(toml_3)
        self.assertTrue(v3["passed"], v3)
        self.assertIn("/EFI/UniXNU/Ext4Dxe.efi", v3["summary"]["driver_paths"])
        self.assertEqual(v3["summary"]["default"], "macos")
        self.assertEqual(v3["summary"]["timeout"], 10)
        self.assertIs(v3["summary"]["remember_last"], True)

        # Single-OS stays instant 0 s boot with remember_last disabled
        toml_1 = generate_multiboot_unixnu_toml(["macos"])
        v1 = validate_unixnu_toml(toml_1)
        self.assertTrue(v1["passed"], v1)
        self.assertEqual(v1["summary"]["timeout"], 0)
        self.assertIs(v1["summary"]["remember_last"], False)

        # Explicit --no-remember-last / fixed default disables remember_last cleanly
        toml_fixed = generate_multiboot_unixnu_toml(["android", "macos"], remember_last=False)
        v_fixed = validate_unixnu_toml(toml_fixed)
        self.assertTrue(v_fixed["passed"], v_fixed)
        self.assertIs(v_fixed["summary"]["remember_last"], False)
        self.assertEqual(v_fixed["summary"]["timeout"], 10)

        # Update default in place: fixed OS clears remember_last; 'last' re-enables remember_last
        toml_3_lin = set_default_in_toml(toml_3, "linux")
        v3_lin = validate_unixnu_toml(toml_3_lin)
        self.assertEqual(v3_lin["summary"]["default"], "linux")
        self.assertIs(v3_lin["summary"]["remember_last"], False)
        toml_3_last = set_default_in_toml(toml_3_lin, "last")
        v3_last = validate_unixnu_toml(toml_3_last)
        self.assertEqual(v3_last["summary"]["default"], "linux")
        self.assertIs(v3_last["summary"]["remember_last"], True)

        # Invalid non-boolean remember_last must be rejected
        bad_rl = (
            'version = 1\n[boot]\ndefault = "macos"\nremember_last = "yes"\ntimeout = 10\nfallback_timeout = 15\n'
            '[[entry]]\nid = "macos"\ntitle = "macOS"\ntype = "xnu"\npath = "/EFI/DARWIN/BOOT.BIN"\n'
        )
        v_bad_rl = validate_unixnu_toml(bad_rl)
        self.assertFalse(v_bad_rl["passed"])
        self.assertTrue(any("remember_last" in e for e in v_bad_rl["errors"]))

        # 5-OS menu now supports theme='picker' (upgraded PICKER_MAX_OS=6 on 3040x1904 rotated GOP)
        toml_5 = generate_multiboot_unixnu_toml(
            ["android", "linux", "macos", "ipados", "windows"],
            allow_experimental=True,
            allow_research=True,
        )
        v5 = validate_unixnu_toml(toml_5)
        self.assertTrue(v5["passed"], v5)
        self.assertEqual(v5["summary"]["theme"], "picker")
        self.assertGreaterEqual(len(v5["warnings"]), 2)

        # >6 OS cards (e.g. 7 synthetic entries) must still be rejected for theme='picker'
        too_many_picker = (
            'version = 1\n[boot]\ndefault = "os1"\ntimeout = 5\nfallback_timeout = 15\n'
            '[ui]\ntheme = "picker"\n'
            + "".join(
                f'[[entry]]\nid = "os{i}"\ntitle = "OS {i}"\ntype = "efi"\npath = "/EFI/os{i}.efi"\n'
                for i in range(1, 8)
            )
        )
        v_over = validate_unixnu_toml(too_many_picker)
        self.assertFalse(v_over["passed"])
        self.assertTrue(any("PICKER_MAX_OS=6" in e for e in v_over["errors"]))

    def test_validator_catches_watchdog_timeout_and_missing_ext4(self):
        bad_timeout = (
            'version = 1\n[boot]\ndefault = "macos"\ntimeout = 5\nfallback_timeout = 25\n'
            '[[entry]]\nid = "macos"\ntitle = "macOS"\ntype = "xnu"\npath = "/EFI/DARWIN/BOOT.BIN"\n'
        )
        self.assertFalse(validate_unixnu_toml(bad_timeout)["passed"])

        bad_linux = (
            'version = 1\n[boot]\ndefault = "linux"\ntimeout = 5\nfallback_timeout = 15\n'
            '[[entry]]\nid = "linux"\ntitle = "Linux"\ntype = "linux"\nvolume = "linux_rootfs"\n'
            'path = "/boot/elden/vmlinuz"\ninitrd = "/boot/elden/initrd.img"\ndtb = "/boot/elden/dtb"\nargs_file = "/boot/elden/cmdline"\n'
        )
        res = validate_unixnu_toml(bad_linux)
        self.assertFalse(res["passed"])
        self.assertTrue(any("Ext4Dxe.efi" in e for e in res["errors"]))

    def test_picker_rotation_option_and_validation(self):
        default_toml = generate_multiboot_unixnu_toml(["android", "macos"])
        self.assertNotIn("rotation =", default_toml)
        v_def = validate_unixnu_toml(default_toml)
        self.assertTrue(v_def["passed"], v_def)
        self.assertEqual(v_def["summary"]["rotation"], 90)

        rot270_toml = generate_multiboot_unixnu_toml(["android", "macos"], rotation=270)
        self.assertIn("rotation = 270", rot270_toml)
        v_270 = validate_unixnu_toml(rot270_toml)
        self.assertTrue(v_270["passed"], v_270)
        self.assertEqual(v_270["summary"]["rotation"], 270)

        rot90_toml = generate_multiboot_unixnu_toml(["android", "macos"], rotation=90)
        self.assertIn("rotation = 90", rot90_toml)
        v_90 = validate_unixnu_toml(rot90_toml)
        self.assertTrue(v_90["passed"], v_90)
        self.assertEqual(v_90["summary"]["rotation"], 90)

        for bad_rot in (0, 180, "270", True):
            with self.assertRaises(ValueError):
                generate_multiboot_unixnu_toml(["android", "macos"], rotation=bad_rot)  # type: ignore[arg-type]

        for bad_val in ("0", "180", '"270"', "true"):
            bad_toml = (
                'version = 1\n[boot]\ndefault = "macos"\ntimeout = 5\nfallback_timeout = 15\n'
                f'[ui]\ntheme = "picker"\nrotation = {bad_val}\n'
                '[[entry]]\nid = "macos"\ntitle = "macOS"\ntype = "xnu"\npath = "/EFI/DARWIN/BOOT.BIN"\n'
            )
            res = validate_unixnu_toml(bad_toml)
            self.assertFalse(res["passed"], bad_val)
            self.assertTrue(any("rotation" in e for e in res["errors"]), res)

    def test_minimal_theme_invert_and_edl_invariants(self):
        toml_min = generate_multiboot_unixnu_toml(
            ["android", "macos"],
            theme="minimal",
            lang="zh",
            rotation=270,
            invert=False,
            include_edl=True,
        )
        v_min = validate_unixnu_toml(toml_min)
        self.assertTrue(v_min["passed"], v_min)
        self.assertEqual(v_min["summary"]["theme"], "minimal")
        self.assertEqual(v_min["summary"]["rotation"], 270)
        self.assertIs(v_min["summary"]["invert"], False)
        self.assertEqual(v_min["summary"]["os_ids"], ["macos", "android"])
        self.assertIn("rotation = 270", toml_min)
        self.assertIn('action = "edl"', toml_min)

        toml_dark = generate_multiboot_unixnu_toml(["android", "macos"], theme="minimal", invert=True)
        v_dark = validate_unixnu_toml(toml_dark)
        self.assertTrue(v_dark["passed"], v_dark)
        self.assertIs(v_dark["summary"]["invert"], True)
        self.assertEqual(v_dark["summary"]["rotation"], 90)

        too_many_min = (
            'version = 1\n[boot]\ndefault = "os1"\ntimeout = 5\nfallback_timeout = 15\n'
            '[ui]\ntheme = "minimal"\ninvert = false\n'
            + "".join(
                f'[[entry]]\nid = "os{i}"\ntitle = "OS {i}"\ntype = "efi"\npath = "/EFI/os{i}.efi"\n'
                for i in range(1, 8)
            )
        )
        v_over = validate_unixnu_toml(too_many_min)
        self.assertFalse(v_over["passed"])
        self.assertTrue(any("PICKER_MAX_OS=6" in e for e in v_over["errors"]))

        bad_invert = (
            'version = 1\n[boot]\ndefault = "macos"\ntimeout = 5\nfallback_timeout = 15\n'
            '[ui]\ntheme = "minimal"\ninvert = "yes"\n'
            '[[entry]]\nid = "macos"\ntitle = "macOS"\ntype = "xnu"\npath = "/EFI/DARWIN/BOOT.BIN"\n'
        )
        v_bad = validate_unixnu_toml(bad_invert)
        self.assertFalse(v_bad["passed"])
        self.assertTrue(any("invert" in e for e in v_bad["errors"]))

        # Stock theme='picker' must reject include_edl=True (UiPicker.c::IsUtil does not classify EDL as a utility).
        with self.assertRaisesRegex(ValueError, "theme='picker'"):
            generate_multiboot_unixnu_toml(["android", "macos"], theme="picker", include_edl=True)
        with self.assertRaisesRegex(ValueError, "theme='picker'"):
            generate_multiboot_unixnu_toml(["android", "macos"], include_edl=True)
        # Non-picker text theme accepts include_edl=True.
        toml_def_edl = generate_multiboot_unixnu_toml(["android", "macos"], theme="default", include_edl=True)
        self.assertTrue(validate_unixnu_toml(toml_def_edl)["passed"])
        # Hand-crafted 6 OS + EDL under theme='picker' must fail validation (both unsupported EDL and >6 OS card count).
        picker_6os_edl = (
            'version = 1\n[boot]\ndefault = "os1"\ntimeout = 5\nfallback_timeout = 15\n'
            '[ui]\ntheme = "picker"\n'
            + "".join(
                f'[[entry]]\nid = "os{i}"\ntitle = "OS {i}"\ntype = "efi"\npath = "/EFI/os{i}.efi"\n'
                for i in range(1, 7)
            )
            + '[[entry]]\nid = "edl"\ntitle = "9008"\ntype = "action"\naction = "edl"\n'
        )
        v_picker_edl = validate_unixnu_toml(picker_6os_edl)
        self.assertFalse(v_picker_edl["passed"])
        self.assertTrue(any("edl" in e for e in v_picker_edl["errors"]))
        self.assertTrue(any("PICKER_MAX_OS=6" in e for e in v_picker_edl["errors"]))

        # Omitted [ui].theme defaults to 'picker' in firmware Config.c::ApplyRoot; validator must enforce the same rules.
        omitted_theme_edl = (
            'version = 1\n[boot]\ndefault = "macos"\ntimeout = 5\nfallback_timeout = 15\n'
            '[[entry]]\nid = "macos"\ntitle = "macOS"\ntype = "xnu"\npath = "/EFI/DARWIN/BOOT.BIN"\n'
            '[[entry]]\nid = "edl"\ntitle = "9008"\ntype = "action"\naction = "edl"\n'
        )
        v_omitted_edl = validate_unixnu_toml(omitted_theme_edl)
        self.assertFalse(v_omitted_edl["passed"])
        self.assertEqual(v_omitted_edl["summary"]["theme"], "picker")
        self.assertTrue(any("edl" in e for e in v_omitted_edl["errors"]))

        omitted_theme_7os = (
            'version = 1\n[boot]\ndefault = "os1"\ntimeout = 5\nfallback_timeout = 15\n'
            + "".join(
                f'[[entry]]\nid = "os{i}"\ntitle = "OS {i}"\ntype = "efi"\npath = "/EFI/os{i}.efi"\n'
                for i in range(1, 8)
            )
        )
        v_omitted_7os = validate_unixnu_toml(omitted_theme_7os)
        self.assertFalse(v_omitted_7os["passed"])
        self.assertTrue(any("PICKER_MAX_OS=6" in e for e in v_omitted_7os["errors"]))


class TestBootHookAndDoctorE2E(unittest.TestCase):
    def test_pitfall118_doctor_audits_existing_sparse_pair(self):
        import prepare_stage2b as stage

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            bundle = root / "bundle"
            gpt = root / "gpt.bin"
            gpt.write_bytes(make_synthetic_stock_lun0_gpt())
            boot = root / "BOOT.BIN"
            boot.write_bytes(b"fixture")
            rc = elden_multiboot.main([
                "stage", "--preset", "android-macos", "--android-gib", "256", "--shared-gib", "0",
                "--gpt-main", str(gpt), "--out-dir", str(bundle), "--boot-bin", str(boot),
            ])
            self.assertEqual(rc, 0)
            self.assertTrue(audit_multiboot_bundle(bundle)["passed"])
            strict = audit_multiboot_bundle(bundle, require_user_payloads=True)
            self.assertTrue(any("missing disk.sparse" in err for err in strict["errors"]))

            layout = json.loads((bundle / "layout_summary.json").read_text())
            sectors = layout["by_name"]["macos"]["num_sectors"]
            raw, body, header = root / "disk.img", bundle / "disk.sparse", bundle / "disk-header.sparse"
            raw.write_bytes(bytes(4096))
            stage.write_android_sparse_pair(raw, body, header, partition_sectors=sectors)
            valid = audit_multiboot_bundle(bundle, require_user_payloads=True)
            self.assertTrue(valid["passed"], valid["errors"])
            for key in ("body_max_dont_care_blocks", "header_max_dont_care_blocks"):
                self.assertEqual(valid["store_sparse"][key], stage.MAX_DONT_CARE_PAGES)

            # Reproduce the old writer by merging the trailing holes after the leading RAW chunk.
            for path in (body, header):
                original = path.read_bytes()
                raw_blocks, raw_size = struct.unpack_from("<II", original, 32)
                legacy = bytearray(original[:28 + raw_size])
                struct.pack_into("<I", legacy, 20, 2)
                legacy.extend(struct.pack("<HHII", stage.CHUNK_TYPE_DONT_CARE, 0, sectors - raw_blocks, 12))
                path.write_bytes(legacy)
                errors = audit_multiboot_bundle(bundle)["errors"]
                self.assertTrue(any("#118" in err and path.name in err for err in errors), errors)
                path.write_bytes(original)

            header.unlink()
            self.assertFalse(audit_multiboot_bundle(bundle)["passed"])
            stage.write_android_sparse_pair(raw, body, header, partition_sectors=sectors - 1)
            errors = audit_multiboot_bundle(bundle)["errors"]
            self.assertTrue(any("target macos partition" in err for err in errors), errors)

    def test_hook_unhook_roundtrip_and_pitfall71_blocking(self):
        stage0 = make_synthetic_stage0()
        good_shim = make_synthetic_bootshim(poison_erhai=False)
        bad_shim = make_synthetic_bootshim(poison_erhai=True)
        android_v4, orig_kern = make_synthetic_android_v4_boot()

        with tempfile.TemporaryDirectory() as td:
            tdir = Path(td)
            stock_boot = tdir / "stock_boot_a.img"
            stock_boot.write_bytes(android_v4)
            out_boot = tdir / "boot-hooked.img"

            # Pitfall #71: OnePlus erhai ramoops MUST be blocked
            with self.assertRaises(ValueError) as ctx:
                build_multiboot_boot_a(
                    stage0_bytes=stage0,
                    bootshim_uefi_bytes=bad_shim,
                    out_path=out_boot,
                    android_boot_path=stock_boot,
                    unsigned_avb=True,
                )
            self.assertIn("PITFALL #71", str(ctx.exception))

            # Clean TB322FC Stage 0 + Android hook -> exact 96 MiB AVB NONE + GKI v4
            rep = build_multiboot_boot_a(
                stage0_bytes=stage0,
                bootshim_uefi_bytes=good_shim,
                out_path=out_boot,
                android_boot_path=stock_boot,
                unsigned_avb=True,
            )
            self.assertTrue(rep["passed"], rep)
            self.assertEqual(rep["total_bytes"], PARTITION_BYTES)
            self.assertEqual(rep["boot_header_version"], 4)
            self.assertTrue(rep["have_android"])
            self.assertEqual(rep["stage0_meta"]["mailbox_base"], 0x9CB00000)
            self.assertEqual(rep["stage0_meta"]["sdam_offset"], 0x50)

            # Idempotent re-hook produces byte-identical output
            out_rehook = tdir / "boot-rehooked.img"
            build_multiboot_boot_a(
                stage0_bytes=stage0,
                bootshim_uefi_bytes=good_shim,
                out_path=out_rehook,
                android_boot_path=out_boot,
                unsigned_avb=True,
            )
            self.assertEqual(out_boot.read_bytes(), out_rehook.read_bytes())

            # Unhook recovers 100% byte-identical original Android kernel
            body = out_boot.read_bytes()[: rep["payload_bytes"]]
            ksz = struct.unpack_from("<I", body, 8)[0]
            unh = try_unhook_kernel(body[4096 : 4096 + ksz])
            self.assertIsNotNone(unh)
            self.assertEqual(hashlib.sha256(unh["orig_kernel"]).hexdigest(), hashlib.sha256(orig_kern).hexdigest())

    def test_route1_locked_bl_rsa4096_avb_signing_and_rollback_inheritance(self):
        from unittest import mock
        import multiboot.boot_hook_elden as bhe

        priv = rsa.generate_private_key(public_exponent=65537, key_size=4096)
        pem = priv.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
        sign_mod = bhe._load_sign_module()
        pk_sha1 = hashlib.sha1(sign_mod.encode_avb_pubkey(priv.public_key())).hexdigest()

        stage0 = make_synthetic_stage0()
        shim = make_synthetic_bootshim()
        android_v4, _ = make_synthetic_android_v4_boot()

        with tempfile.TemporaryDirectory() as td:
            tdir = Path(td)
            key_path = tdir / "ephemeral_rsa4096.pem"
            key_path.write_bytes(pem)
            raw_ref = tdir / "raw_ref.img"
            raw_ref.write_bytes(android_v4)

            # Build a synthetic signed stock reference boot_a with rollback_index=1738713600 (.073/.259)
            stock_ref = tdir / "stock_ref_signed.img"
            with mock.patch.object(sign_mod, "EXPECTED_PUBKEY_SHA1", pk_sha1):
                # Craft an initial signed reference via sign_mod internals
                payload = android_v4
                orig_size = len(payload)
                vb_off = sign_mod.round_up(orig_size, 4096)
                salt = b"\x11" * 32
                desc = (
                    sign_mod.make_hash_desc("boot", payload, salt)
                    + sign_mod.make_prop_desc("com.android.build.boot.os_version", "16")
                )
                pk_blob = sign_mod.encode_avb_pubkey(priv.public_key())
                aux_raw = desc + pk_blob
                aux_sz = sign_mod.round_up(len(aux_raw), 64)
                aux = aux_raw.ljust(aux_sz, b"\x00")
                auth_sz = sign_mod.round_up(32 + 512, 64)
                header = struct.pack(
                    ">4sIIQQIQQQQQQQQQQQII48s80s",
                    b"AVB0", 1, 0, auth_sz, aux_sz, 2,
                    0, 32, 32, 512, len(desc), len(pk_blob), 0, 0, 0, len(desc),
                    1738713600, 0, 0, b"avbtool 1.3.0".ljust(48, b"\x00"), b"\x00" * 80,
                )
                signed_payload = header + aux
                from cryptography.hazmat.primitives import hashes
                from cryptography.hazmat.primitives.asymmetric import padding
                sig = priv.sign(signed_payload, padding.PKCS1v15(), hashes.SHA256())
                vb = header + (hashlib.sha256(signed_payload).digest() + sig).ljust(auth_sz, b"\x00") + aux
                footer = struct.pack(">4sIIQQQ28s", b"AVBf", 1, 0, orig_size, vb_off, len(vb), b"\x00" * 28)
                ref_img = bytearray(PARTITION_BYTES)
                ref_img[:orig_size] = payload
                ref_img[vb_off : vb_off + len(vb)] = vb
                ref_img[-64:] = footer
                stock_ref.write_bytes(bytes(ref_img))

                out_signed = tdir / "boot-multiboot-route1.img"
                with mock.patch.object(bhe, "_load_sign_module", return_value=sign_mod):
                    rep = build_multiboot_boot_a(
                        stage0_bytes=stage0,
                        bootshim_uefi_bytes=shim,
                        out_path=out_signed,
                        android_boot_path=stock_ref,
                        avb_key_path=key_path,
                        reference_boot_path=stock_ref,
                        match_reference_rollback=True,
                    )
                self.assertTrue(rep["passed"], rep)
                self.assertEqual(rep["sealing_mode"], "avb_rsa4096_locked_bl")
                ver = sign_mod.inspect_avb_boot(out_signed, expected_rollback_index=1738713600)
                self.assertTrue(ver["passed"], ver)
                self.assertTrue(ver["signature_valid"])
                self.assertTrue(ver["payload_hash_valid"])
                self.assertEqual(ver["rollback_index"], 1738713600)
                self.assertEqual(ver["props"].get("com.android.build.boot.os_version"), "16")

    def test_full_cli_stage_and_doctor_with_negative_counterexamples(self):
        stock_gpt = make_synthetic_stock_lun0_gpt()
        stage0 = make_synthetic_stage0()
        shim = make_synthetic_bootshim()
        android_v4, _ = make_synthetic_android_v4_boot()

        with tempfile.TemporaryDirectory() as td:
            tdir = Path(td)
            p_gpt = tdir / "gpt_main0.bin"
            p_s0 = tdir / "stage0.bin"
            p_uefi = tdir / "uefi.bin"
            p_and = tdir / "boot_a.img"
            p_ux = tdir / "UniXNU.efi"
            p_ext4 = tdir / "Ext4Dxe.efi"
            p_gpt.write_bytes(stock_gpt)
            p_s0.write_bytes(stage0)
            p_uefi.write_bytes(shim)
            p_and.write_bytes(android_v4)
            p_ux.write_bytes(b"MZ" + b"\x00" * 256)
            p_ext4.write_bytes(b"MZ" + b"\x00" * 256)

            bundle = tdir / "tripleboot"
            rc = elden_multiboot.main([
                "stage",
                "--preset", "android-linux-macos",
                "--gpt-main", str(p_gpt),
                "--stage0", str(p_s0),
                "--uefi", str(p_uefi),
                "--unixnu-efi", str(p_ux),
                "--ext4-dxe", str(p_ext4),
                "--android-boot", str(p_and),
                "--unsigned-avb",
                "--shared-gib", "16",
                "--out-dir", str(bundle),
            ])
            self.assertEqual(rc, 0)
            self.assertTrue((bundle / "MULTIBOOT_RUNBOOK.md").is_file())
            self.assertTrue((bundle / "linux_kit/elden-linux-boot-healthy.service").is_file())

            # Doctor passes cleanly on valid bundle
            doc = audit_multiboot_bundle(bundle)
            self.assertTrue(doc["passed"], doc)

            # Issue #17: verify_release.py --custom-gpt must accept the emitted GPT metadata and Stage 2B XMLs
            import tomllib as _tomllib
            import verify_release as _vr
            _cfg = _tomllib.loads((REPO_ROOT / "config/elden_config.toml").read_text(encoding="utf-8"))
            e_gpt, _ = _vr.check_qdl_xml(bundle / "flash_gpt0_multiboot.xml", _cfg, custom_gpt=True)
            self.assertEqual(e_gpt, [], f"verify_release --custom-gpt rejected flash_gpt0_multiboot.xml: {e_gpt}")
            e_s2b, _ = _vr.check_qdl_xml(
                bundle / "flash_stage2b_multiboot.xml", _cfg, allow_boot_a=True, custom_gpt=True
            )
            self.assertEqual(e_s2b, [], f"verify_release --custom-gpt rejected flash_stage2b_multiboot.xml: {e_s2b}")

            # Negative counterexample 1: deleting Ext4Dxe.efi breaks Linux ESP verification
            (bundle / "esp_root/EFI/UniXNU/Ext4Dxe.efi").unlink()
            doc_no_ext4 = audit_multiboot_bundle(bundle)
            self.assertFalse(doc_no_ext4["passed"])
            self.assertTrue(any("Ext4Dxe.efi" in e for e in doc_no_ext4["errors"]))
            (bundle / "esp_root/EFI/UniXNU/Ext4Dxe.efi").write_bytes(b"MZ" + b"\x00" * 256)

            # Negative counterexample 2: XML overlapping protected sda15 LBA 5,972,391 MUST fail
            evil_xml = bundle / "evil_redline.xml"
            evil_xml.write_text(
                '<?xml version="1.0" ?><data>'
                '<program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="x.bin" '
                'label="macos_esp" num_partition_sectors="10" physical_partition_number="0" start_sector="5972390"/>'
                "</data>\n",
                encoding="utf-8",
            )
            doc_evil = audit_multiboot_bundle(bundle)
            self.assertFalse(doc_evil["passed"])
            self.assertTrue(any("REDLINE VIOLATION" in e for e in doc_evil["errors"]))
            evil_xml.unlink()

            # Negative counterexample 3: boot_a with have_android=0 while unixnu.toml has android MUST fail
            build_multiboot_boot_a(
                stage0_bytes=stage0,
                bootshim_uefi_bytes=shim,
                out_path=bundle / "boot-elden-multiboot-unlocked.img",
                android_boot_path=None,
                unsigned_avb=True,
            )
            doc_no_and = audit_multiboot_bundle(bundle)
            self.assertFalse(doc_no_and["passed"])
            self.assertTrue(any("have_android=0" in e for e in doc_no_and["errors"]))

            # Negative counterexample 4: undersized EFI/UniXNU/touch.bin MUST fail doctor
            (bundle / "esp_root/EFI/UniXNU/touch.bin").write_bytes(b"\x00" * 1024)
            doc_bad_touch = audit_multiboot_bundle(bundle)
            self.assertFalse(doc_bad_touch["passed"])
            self.assertTrue(any("touch.bin" in e for e in doc_bad_touch["errors"]))

            # Valid TB322FC-sized touch.bin passes esp_touch_fw check
            (bundle / "esp_root/EFI/UniXNU/touch.bin").write_bytes(b"\xAA" * 253952)
            # Re-hook Android back so bundle passes completely
            build_multiboot_boot_a(
                stage0_bytes=stage0,
                bootshim_uefi_bytes=shim,
                out_path=bundle / "boot-elden-multiboot-unlocked.img",
                android_boot_path=p_and,
                unsigned_avb=True,
            )
            doc_touch_ok = audit_multiboot_bundle(bundle)
            self.assertTrue(doc_touch_ok["passed"], doc_touch_ok)
            self.assertTrue(any(c["check"] == "esp_touch_fw" and c["passed"] for c in doc_touch_ok["checks"]))

    def test_5os_ipados_and_windows_scaffolding_and_touch_fw_cli(self):
        stock = make_synthetic_stock_lun0_gpt()
        with tempfile.TemporaryDirectory() as td:
            tdir = Path(td)
            gpt_p = tdir / "gpt_main0.bin"
            gpt_p.write_bytes(stock)
            touch_p = tdir / "novatek_ts_csot_3k_fw.bin"
            touch_p.write_bytes(b"\x5A" * 253952)
            ext4_p = tdir / "Ext4Dxe.efi"
            ext4_p.write_bytes(b"MZ" + b"\x00" * 256)
            bundle = tdir / "lab5os"
            rc = elden_multiboot.main([
                "stage",
                "--preset", "all-5os-lab",
                "--allow-experimental",
                "--allow-research",
                "--gpt-main", str(gpt_p),
                "--ext4-dxe", str(ext4_p),
                "--touch-fw", str(touch_p),
                "--lang", "zh",
                "--out-dir", str(bundle),
            ])
            self.assertEqual(rc, 0)
            self.assertTrue((bundle / "esp_root/EFI/UniXNU/touch.bin").is_file())
            self.assertTrue((bundle / "esp_root/EFI/IPADOS/unixnu-ipados.toml.example").is_file())
            self.assertTrue((bundle / "esp_root/EFI/Microsoft/Boot/README_WOA_BLOCKERS.md").is_file())
            toml_txt = (bundle / "esp_root/EFI/UniXNU/unixnu.toml").read_text(encoding="utf-8")
            self.assertIn('theme = "picker"', toml_txt)
            self.assertIn('lang = "zh"', toml_txt)
            doc_5os = audit_multiboot_bundle(bundle)
            self.assertTrue(doc_5os["passed"], doc_5os)
            self.assertTrue(any("PITFALL #115" in w for w in doc_5os["warnings"]), doc_5os["warnings"])

    def test_pitfall115_blocks_lun0_0700_spss_conflict_and_stages_sensors_pack(self):
        stock = make_synthetic_stock_lun0_gpt()
        stage0 = make_synthetic_stage0()
        shim = make_synthetic_bootshim()
        android_v4, _ = make_synthetic_android_v4_boot()

        # Build a minimal valid SSCPACK1 sensor pack for --sensors-pack regression (Issue #31: REPO_ROOT NameError)
        import elden_sensor_pack as esp_mod  # noqa: E402

        with tempfile.TemporaryDirectory() as td:
            tdir = Path(td)
            vendor_dir = tdir / "vendor_a"
            (vendor_dir / "etc/sensors/config").mkdir(parents=True)
            (vendor_dir / "etc/sensors/sns_reg_config").write_text("version=1\n", encoding="utf-8")
            (vendor_dir / "etc/sensors/config/json.lst").write_text("test.json\n", encoding="utf-8")
            (vendor_dir / "etc/sensors/config/test.json").write_text("{}\n", encoding="utf-8")
            sensors_pack = tdir / "erhai-sensors.pack"
            esp_mod.build_elden_sensor_pack(vendor_sensors_root=vendor_dir / "etc/sensors", out_path=sensors_pack)

            p_gpt = tdir / "gpt_main0.bin"
            p_s0 = tdir / "stage0.bin"
            p_uefi = tdir / "uefi.bin"
            p_and = tdir / "boot_a.img"
            p_gpt.write_bytes(stock)
            p_s0.write_bytes(stage0)
            p_uefi.write_bytes(shim)
            p_and.write_bytes(android_v4)

            bundle = tdir / "dualboot-shared"
            rc = elden_multiboot.main([
                "stage",
                "--preset", "android-macos",
                "--gpt-main", str(p_gpt),
                "--stage0", str(p_s0),
                "--uefi", str(p_uefi),
                "--android-boot", str(p_and),
                "--unsigned-avb",
                "--android-gib", "192",
                "--shared-gib", "32",
                "--sensors-pack", str(sensors_pack),
                "--out-dir", str(bundle),
            ])
            self.assertEqual(rc, 0)
            self.assertTrue((bundle / "esp_root/EFI/DARWIN/erhai-sensors.pack").is_file())
            lay = json.loads((bundle / "layout_summary.json").read_text(encoding="utf-8"))
            self.assertEqual(lay["by_name"]["shared_data"]["type_guid"], GUID_LINUX_FS)
            doc_ok = audit_multiboot_bundle(bundle)
            self.assertTrue(doc_ok["passed"], doc_ok)
            self.assertTrue(
                any(c["check"] == "gpt_no_0700_spss_conflict" and c["passed"] for c in doc_ok["checks"]),
                doc_ok["checks"],
            )

            # Negative counterexample: mutate sda19 shared_data Type GUID in primary GPT to 0700 (EBD0A0A2-...)
            pri_path = bundle / "gpt0_multiboot_primary.bin"
            pri = bytearray(pri_path.read_bytes())
            num_entries = struct.unpack_from("<I", pri, SECTOR_SIZE + 80)[0]
            # sda19 is 0-based index 18
            entry_off = 2 * SECTOR_SIZE + 18 * GPT_ENTRY_SIZE
            pri[entry_off : entry_off + 16] = uuid.UUID(GUID_MS_BASIC_DATA).bytes_le
            ecrc = _crc32(bytes(pri[2 * SECTOR_SIZE : 2 * SECTOR_SIZE + num_entries * GPT_ENTRY_SIZE]))
            struct.pack_into("<I", pri, SECTOR_SIZE + 88, ecrc)
            struct.pack_into("<I", pri, SECTOR_SIZE + 16, 0)
            hcrc = _crc32(bytes(pri[SECTOR_SIZE : SECTOR_SIZE + GPT_HEADER_SIZE]))
            struct.pack_into("<I", pri, SECTOR_SIZE + 16, hcrc)
            pri_path.write_bytes(bytes(pri))

            doc_bad = audit_multiboot_bundle(bundle)
            self.assertFalse(doc_bad["passed"])
            self.assertTrue(
                any("gpt_no_0700_spss_conflict" in e and "PITFALL #115" in e for e in doc_bad["errors"]),
                doc_bad["errors"],
            )

    def test_pitfall151_multiboot_esp_seeds_boot_prev_bin(self):
        """Pitfall #151: multiboot ESP staging must seed EFI/DARWIN/BOOT.PREV.BIN alongside BOOT.BIN."""
        from multiboot.esp_packager import stage_multiboot_esp_and_kits

        stock = make_synthetic_stock_lun0_gpt()
        plan = carve_multiboot_gpt(stock, ["android", "macos"], sizing=MultiBootSizing(android_gib=128))
        with tempfile.TemporaryDirectory() as td:
            out_dir = Path(td)
            boot_bin = out_dir / "BOOT.BIN"
            boot_bin.write_bytes(b"ELDEN-BOOT-BIN-TEST-PAYLOAD")
            unixnu = out_dir / "UniXNU.efi"
            unixnu.write_bytes(b"MZ" + b"\x00" * 128)
            manifest = stage_multiboot_esp_and_kits(
                out_dir=out_dir / "stage",
                layout=plan["layout"],
                unixnu_efi_path=unixnu,
                boot_bin_path=boot_bin,
                build_esp_fat=False,
            )
            esp_root = Path(manifest["esp_root"])
            self.assertEqual((esp_root / "EFI/DARWIN/BOOT.BIN").read_bytes(), boot_bin.read_bytes())
            self.assertEqual((esp_root / "EFI/DARWIN/BOOT.PREV.BIN").read_bytes(), boot_bin.read_bytes())
            self.assertIn("/EFI/DARWIN/BOOT.PREV.BIN", manifest["esp_files"])

    def test_pitfall156_stage0_bootconfig_flags_and_charger_tokens(self):
        """Pitfall #156: TB322FC GKI v4 Stage 0 sets bootconfig force_normal_boot flag & charger token."""
        from multiboot.boot_hook_elden import (
            STAGE0_META_FLAG_BC_REQUIRE_FORCE_NORMAL_BOOT,
            load_elden_stage0_board,
        )

        board_def = load_elden_stage0_board(BOARD_TOML)
        self.assertEqual(board_def["stage0_flags"], STAGE0_META_FLAG_BC_REQUIRE_FORCE_NORMAL_BOOT)
        chg_str = board_def["charger_args"].rstrip(b"\x00").decode("ascii")
        self.assertIn("androidboot.mode=charger", chg_str)
        self.assertIn("ufsffu.boot_mode=charger", chg_str)

        stage0 = make_synthetic_stage0()
        shim = make_synthetic_bootshim()
        android_v4, _raw_kern = make_synthetic_android_v4_boot()
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            ab = root / "stock_boot.img"
            ab.write_bytes(android_v4)
            out_default = root / "hooked_default.img"
            build_multiboot_boot_a(
                stage0_bytes=stage0,
                bootshim_uefi_bytes=shim,
                out_path=out_default,
                android_boot_path=ab,
                board_toml=BOARD_TOML,
                unsigned_avb=True,
            )
            insp = inspect_elden_boot_image(out_default.read_bytes())
            self.assertEqual(
                insp["stage0_meta"]["stage0_flags"],
                STAGE0_META_FLAG_BC_REQUIRE_FORCE_NORMAL_BOOT,
            )
            self.assertIn("ufsffu.boot_mode=charger", insp["stage0_meta"]["charger_args"])

            # Custom recovery with its own kernel (kernel_size > 0) clears the flag cleanly.
            out_custom_rec = root / "hooked_custom_rec.img"
            build_multiboot_boot_a(
                stage0_bytes=stage0,
                bootshim_uefi_bytes=shim,
                out_path=out_custom_rec,
                android_boot_path=ab,
                board_toml=BOARD_TOML,
                unsigned_avb=True,
                bootconfig_require_force_normal_boot=False,
            )
            insp_custom = inspect_elden_boot_image(out_custom_rec.read_bytes())
            self.assertEqual(insp_custom["stage0_meta"]["stage0_flags"], 0)

    def test_stage0_lossless_upgrade_locked_unlocked_and_guards(self):
        """Lossless Stage 0 upgrade preserves original Android kernel & rollback_index and rejects legacy templates."""
        import io
        import tarfile
        import xml.etree.ElementTree as ET
        import elden_restore
        from elden_wizard.releases import ensure_prebuilt_boot_archive
        from elden_wizard.state import WizardState
        from multiboot.boot_hook_elden import (
            STAGE0_META_FLAG_BC_REQUIRE_FORCE_NORMAL_BOOT,
            inspect_stage0_recovery_status,
            recovery_header_has_no_kernel,
            stage0_supports_bootconfig,
            try_unhook_kernel,
        )
        from _gpt_fixtures import make_gpt4

        legacy_stage0 = make_synthetic_stage0(bootconfig_support=False)
        new_stage0 = make_synthetic_stage0(bootconfig_support=True)
        self.assertFalse(stage0_supports_bootconfig(legacy_stage0))
        self.assertTrue(stage0_supports_bootconfig(new_stage0))

        # Recovery header helper: zero kernel_size -> no kernel; kernel_size > 0 -> custom kernel recovery
        hdr_stock = bytearray(4096)
        struct.pack_into("<8sIIII16sI", hdr_stock, 0, b"ANDROID!", 0, 0, 0, 1584, b"\x00" * 16, 4)
        self.assertTrue(recovery_header_has_no_kernel(bytes(hdr_stock)))
        hdr_custom = bytearray(4096)
        struct.pack_into("<8sIIII16sI", hdr_custom, 0, b"ANDROID!", 65536, 0, 0, 1584, b"\x00" * 16, 4)
        self.assertFalse(recovery_header_has_no_kernel(bytes(hdr_custom)))

        shim = make_synthetic_bootshim()
        esp_shim = shim[:4096]
        esp_fd = shim[4096:]
        android_v4, raw_kern = make_synthetic_android_v4_boot()
        testkey = REPO_ROOT / "keys/aosp_testkey_rsa4096.pem"
        self.assertTrue(testkey.is_file())

        def pack_boot_tar_zst(dst: Path, st0: bytes) -> Path:
            buf = io.BytesIO()
            with tarfile.open(fileobj=buf, mode="w") as tf:
                for name, blob in (
                    ("stage0.bin", st0),
                    ("boot-inputs/esp-shim.bin", esp_shim),
                    ("erhai-esp.fd", esp_fd),
                    ("UniXNU.efi", b"MZ" + b"\x00" * 64),
                ):
                    ti = tarfile.TarInfo(name=name)
                    ti.size = len(blob)
                    tf.addfile(ti, io.BytesIO(blob))
            try:
                from compression import zstd
                dst.write_bytes(zstd.compress(buf.getvalue()))
            except ImportError:
                raw_tar = dst.with_suffix(".tar")
                raw_tar.write_bytes(buf.getvalue())
                subprocess.run(["zstd", "-q", "-f", str(raw_tar), "-o", str(dst)], check=True)
                raw_tar.unlink(missing_ok=True)
            return dst

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            ab = root / "stock_boot.img"
            ab.write_bytes(android_v4)
            gpt4 = root / "gpt_main4.bin"
            make_gpt4(gpt4, "a")

            legacy_arc = pack_boot_tar_zst(root / "legacy-boot.tar.zst", legacy_stage0)
            new_arc = pack_boot_tar_zst(root / "new-boot.tar.zst", new_stage0)

            # 1. ensure_prebuilt_boot_archive strictly rejects legacy stage0.bin when require_bootconfig_stage0=True
            st = WizardState(work_dir=str(root / "work"))
            with self.assertRaisesRegex(RuntimeError, "旧版"):
                ensure_prebuilt_boot_archive(st, boot_archive=legacy_arc, require_bootconfig_stage0=True)
            self.assertEqual(
                ensure_prebuilt_boot_archive(st, boot_archive=new_arc, require_bootconfig_stage0=True),
                new_arc.resolve(),
            )

            # 2. Build a legacy dual-boot image (signed with AOSP testkey, rb=1738713600, no bootconfig flag, no ufsffu charger)
            import importlib.util
            from multiboot.boot_hook_elden import _seal_avb_none

            ref_rb = root / "ref_rb1738713600.img"
            ref_rb.write_bytes(
                _seal_avb_none(android_v4, capacity=100_663_296, props={}, rollback_index=1738713600)
            )
            stock_signed = root / "stock_signed_rb.img"
            sign_mod = importlib.util.spec_from_file_location("sign_boot_test156", SCRIPTS_DIR / "elden-sign-boot.py")
            mod = importlib.util.module_from_spec(sign_mod)
            sign_mod.loader.exec_module(mod)
            mod.sign_boot(
                raw_path=ab,
                out_path=stock_signed,
                key_path=testkey,
                ref_path=ref_rb,
                match_reference_rollback=True,
                allow_unlocked=True,
            )

            legacy_hooked = root / "legacy_hooked_locked.img"
            build_multiboot_boot_a(
                stage0_bytes=legacy_stage0,
                bootshim_uefi_bytes=shim,
                out_path=legacy_hooked,
                android_boot_path=stock_signed,
                board_toml=BOARD_TOML,
                avb_key_path=testkey,
                reference_boot_path=stock_signed,
                match_reference_rollback=True,
                charger_bootargs=["androidboot.mode=charger"],
                bootconfig_require_force_normal_boot=False,
            )
            st_legacy = inspect_stage0_recovery_status(legacy_hooked.read_bytes(), recovery_has_no_kernel=True)
            self.assertTrue(st_legacy["legacy_recovery_stage0"])
            self.assertFalse(st_legacy["has_bootconfig_flag"])

            info_locked = elden_restore.inspect_boot_for_stage0_upgrade(legacy_hooked, recovery_has_no_kernel=True)
            self.assertEqual(info_locked["sealing_mode"], "avb_rsa4096_locked_bl")
            self.assertEqual(info_locked["rollback_index"], 1738713600)
            self.assertTrue(info_locked["legacy_recovery_stage0"])
            self.assertFalse(info_locked["already_up_to_date"])

            # Legacy template archive must be refused by stage_upgrade_stage0 too
            with self.assertRaisesRegex(ValueError, "旧版"):
                elden_restore.stage_upgrade_stage0(
                    root / "stage_bad",
                    slot="a",
                    boot_backup=legacy_hooked,
                    gpt4=gpt4,
                    prebuilt_boot_archive=legacy_arc,
                    recovery_has_no_kernel=True,
                    sealing_mode="avb_rsa4096_locked_bl",
                    avb_key_path=testkey,
                    expected_rollback_index=1738713600,
                )

            # Locked BL happy path: unhook -> repack matched new stage0+UEFI -> preserve rb=1738713600 & orig Android kernel
            stage_locked = root / "stage_locked"
            stage_locked.mkdir()
            xml_locked, meta_locked = elden_restore.stage_upgrade_stage0(
                stage_locked,
                slot="a",
                boot_backup=legacy_hooked,
                gpt4=gpt4,
                prebuilt_boot_archive=new_arc,
                recovery_has_no_kernel=True,
                sealing_mode="avb_rsa4096_locked_bl",
                avb_key_path=testkey,
                expected_rollback_index=1738713600,
            )
            self.assertEqual(meta_locked["rollback_index"], 1738713600)
            self.assertEqual(meta_locked["stage0_flags"], STAGE0_META_FLAG_BC_REQUIRE_FORCE_NORMAL_BOOT)
            progs = list(ET.parse(xml_locked).getroot())
            self.assertEqual(len(progs), 1)
            self.assertEqual(progs[0].get("label"), "boot_a")
            self.assertEqual(progs[0].get("physical_partition_number"), "4")

            upgraded_bytes = (stage_locked / "boot_a.img").read_bytes()
            upgraded_insp = inspect_stage0_recovery_status(upgraded_bytes, recovery_has_no_kernel=True)
            self.assertFalse(upgraded_insp["legacy_recovery_stage0"])
            self.assertTrue(upgraded_insp["has_bootconfig_flag"])
            self.assertTrue(upgraded_insp["has_ufsffu_charger_arg"])
            # Original Android kernel inside upgraded boot_a is 100% byte-identical to raw_kern!
            ksz = struct.unpack_from("<I", upgraded_bytes, 8)[0]
            unhooked = try_unhook_kernel(upgraded_bytes[4096 : 4096 + ksz])
            self.assertIsNotNone(unhooked)
            self.assertEqual(unhooked["orig_kernel"], raw_kern)

            # 3. Unlocked BL (AVB NONE) + custom-kernel Recovery (recovery_has_no_kernel=False)
            legacy_unlocked = root / "legacy_hooked_unlocked.img"
            build_multiboot_boot_a(
                stage0_bytes=legacy_stage0,
                bootshim_uefi_bytes=shim,
                out_path=legacy_unlocked,
                android_boot_path=ab,
                board_toml=BOARD_TOML,
                unsigned_avb=True,
                charger_bootargs=["androidboot.mode=charger"],
                bootconfig_require_force_normal_boot=False,
            )
            info_unlocked = elden_restore.inspect_boot_for_stage0_upgrade(legacy_unlocked, recovery_has_no_kernel=False)
            self.assertEqual(info_unlocked["sealing_mode"], "avb_none_unlocked_bl")
            self.assertTrue(info_unlocked["legacy_recovery_stage0"])  # missing ufsffu charger arg

            stage_unlocked = root / "stage_unlocked"
            stage_unlocked.mkdir()
            _, meta_unlocked = elden_restore.stage_upgrade_stage0(
                stage_unlocked,
                slot="a",
                boot_backup=legacy_unlocked,
                gpt4=gpt4,
                prebuilt_boot_archive=new_arc,
                recovery_has_no_kernel=False,
                sealing_mode="avb_none_unlocked_bl",
                avb_key_path=None,
                expected_rollback_index=0,
            )
            self.assertEqual(meta_unlocked["stage0_flags"], 0)
            self.assertEqual(meta_unlocked["sealing_mode"], "avb_none_unlocked_bl")

            # 4. Non-dualboot images (stock Android / single-OS macOS) must be refused cleanly
            with self.assertRaisesRegex(ValueError, "非双系统|纯原厂安卓"):
                elden_restore.inspect_boot_for_stage0_upgrade(stock_signed, recovery_has_no_kernel=True)
            single_macos = root / "single_macos.img"
            build_multiboot_boot_a(
                stage0_bytes=legacy_stage0,
                bootshim_uefi_bytes=shim,
                out_path=single_macos,
                android_boot_path=None,
                board_toml=BOARD_TOML,
                unsigned_avb=True,
            )
            with self.assertRaisesRegex(ValueError, "单系统 macOS"):
                elden_restore.inspect_boot_for_stage0_upgrade(single_macos, recovery_has_no_kernel=True)

            # 5. Online ensure_prebuilt_boot_archive fetches strictly `latest` (ONLY 2 files, never pre-release)
            fetched_urls: list[str] = []
            sums_text = (
                f"{hashlib.sha256(new_arc.read_bytes()).hexdigest()}  elden-prebuilt-boot.tar.zst\n"
                f"{'0' * 64}  prebuilt-manifest.json\n"
                f"{'1' * 64}  elden-prebuilt-kernel.tar.zst\n"
                f"{'2' * 64}  elden-prebuilt-userland.tar.zst\n"
            )

            def fake_download(url, dst, **_kwargs):
                fetched_urls.append(url)
                if url.endswith("PREBUILT-SHA256SUMS"):
                    Path(dst).write_text(sums_text, encoding="utf-8")
                elif url.endswith("elden-prebuilt-boot.tar.zst"):
                    Path(dst).write_bytes(new_arc.read_bytes())
                else:
                    raise AssertionError(f"Unexpected download: {url}")
                return Path(dst)

            st_online = WizardState(work_dir=str(root / "work-online"), mirror_mode="ghproxy_org")
            got = ensure_prebuilt_boot_archive(
                st_online,
                require_bootconfig_stage0=True,
                download=fake_download,
            )
            self.assertTrue(got.is_file())
            self.assertEqual(len(fetched_urls), 2)
            self.assertTrue(all("/releases/latest/download/" in u for u in fetched_urls))
            self.assertTrue(any(u.endswith("elden-prebuilt-boot.tar.zst") for u in fetched_urls))

    def test_privacy_and_spdx_compliance_on_multiboot_files(self):
        import re
        import check_docs_and_pitfalls as cdp

        targets = [
            REPO_ROOT / "docs/MULTI_OS_COEXISTENCE_SPEC.md",
            REPO_ROOT / "scripts/elden_multiboot.py",
            *sorted((REPO_ROOT / "scripts/multiboot").glob("*.py")),
            Path(__file__),
        ]
        for fpath in targets:
            txt = fpath.read_text(encoding="utf-8")
            self.assertIn("SPDX-License-Identifier: BSD-2-Clause-Patent", txt, f"Missing SPDX in {fpath}")
            for pat, desc in cdp.PRIVACY_GENERIC_PATTERNS:
                self.assertIsNone(pat.search(txt), f"Privacy violation ({desc}) in {fpath}")
            for tok in set(re.findall(r"[A-Za-z0-9_./:-]{3,}", txt)):
                h = hashlib.sha256(tok.encode("utf-8")).hexdigest()[:16]
                self.assertNotIn(h, cdp.PRIVACY_TOKEN_SHA256_PREFIXES, f"Redlined privacy token in {fpath}")

        # Also verify every markdown link & scripts/elden_multiboot.py CLI flag in our spec
        spec_md = REPO_ROOT / "docs/MULTI_OS_COEXISTENCE_SPEC.md"
        link_errs = cdp.check_markdown_links(spec_md, REPO_ROOT)
        self.assertEqual(link_errs, [], f"Broken markdown links: {link_errs}")
        flag_map = cdp.collect_script_cli_flags(REPO_ROOT)
        flag_errs = cdp.check_markdown_cli_flags(spec_md, REPO_ROOT, flag_map)
        self.assertEqual(flag_errs, [], f"Invalid CLI flags in spec: {flag_errs}")


if __name__ == "__main__":
    unittest.main()
