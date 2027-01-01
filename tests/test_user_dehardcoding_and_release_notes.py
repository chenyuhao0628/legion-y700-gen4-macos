# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Regression tests for real-user de-hardcoding (multi-ZUXOS, B-slot, unlocked BL, tunable boot-args)
and plain-language user-facing release notes guards."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import re
import struct
import subprocess
import sys
import tarfile
import tempfile
import tomllib
import unittest
from unittest import mock
import uuid
import zlib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
SCRIPTS_DIR = REPO_ROOT / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, REPO_ROOT / rel)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def _make_fake_lenovo_pil_elf(size: int, seed: bytes) -> bytes:
    """Build a synthetic 32-bit LE ELF embedding Lenovo Elden Attestation + Root CA1 strings."""
    hdr = b"\x7fELF\x01\x01\x01\x00" + b"\x00" * 8
    marker = b"Elden Attestation CA1\x00Elden Root CA1\x00" + seed
    body = hdr + marker
    assert len(body) <= size
    return body + b"\x11" * (size - len(body))


def _build_synthetic_lun4_gpt(boot_a_start: int = 113318, boot_b_start: int = 200000) -> bytes:
    """Build a valid 4096-byte-sector LUN4 primary GPT (6 sectors) with boot_a and boot_b."""
    sec = 4096
    mbr = bytearray(sec)
    mbr[510:512] = b"\x55\xaa"

    entries = bytearray(4 * sec)
    for idx, (name, first_lba) in enumerate((("boot_a", boot_a_start), ("boot_b", boot_b_start))):
        last_lba = first_lba + 24576 - 1
        tguid = uuid.UUID("11111111-2222-3333-4444-555555555555").bytes_le
        uguid = uuid.uuid4().bytes_le
        raw_name = name.encode("utf-16-le").ljust(72, b"\x00")
        entries[idx * 128 : (idx + 1) * 128] = struct.pack(
            "<16s16sQQQ72s", tguid, uguid, first_lba, last_lba, 0, raw_name
        )

    num_entries = 128
    entries_crc = zlib.crc32(entries[: num_entries * 128]) & 0xFFFFFFFF
    hdr_wo_crc = struct.pack(
        "<8sIIIIQQQQ16sQIII",
        b"EFI PART",
        0x00010000,
        92,
        0,
        0,
        1,
        1_000_000,
        6,
        999_995,
        uuid.uuid4().bytes_le,
        2,
        num_entries,
        128,
        entries_crc,
    )
    hdr_crc = zlib.crc32(hdr_wo_crc) & 0xFFFFFFFF
    hdr = (hdr_wo_crc[:16] + struct.pack("<I", hdr_crc) + hdr_wo_crc[20:]).ljust(sec, b"\x00")
    return bytes(mbr) + hdr + bytes(entries)


def _build_synthetic_lun0_gpt(total_sectors: int = 123_871_232) -> bytes:
    """Build a valid 4096-byte-sector LUN0 primary GPT matching boards/elden/board.toml sda1..sda15."""
    board = tomllib.loads((REPO_ROOT / "boards/elden/board.toml").read_text(encoding="utf-8"))
    prot = board["installer"]["protected"]
    sec = 4096
    mbr = bytearray(sec)
    mbr[510:512] = b"\x55\xaa"

    entries = bytearray(4 * sec)
    for item in prot:
        idx = int(item["number"]) - 1
        tguid = uuid.UUID("0FC63DAF-8483-4772-8E79-3D69D8477DE4").bytes_le
        uguid = uuid.uuid4().bytes_le
        raw_name = item["name"].encode("utf-16-le").ljust(72, b"\x00")
        entries[idx * 128 : (idx + 1) * 128] = struct.pack(
            "<16s16sQQQ72s", tguid, uguid, int(item["first"]), int(item["last"]), 0, raw_name
        )
    # sda16 userdata
    last_usable = total_sectors - 6
    ud_idx = 15
    entries[ud_idx * 128 : (ud_idx + 1) * 128] = struct.pack(
        "<16s16sQQQ72s",
        uuid.UUID("1B81E7E6-F50D-419B-A739-2AEEF8DA3335").bytes_le,
        uuid.uuid4().bytes_le,
        5_972_392,
        last_usable,
        0,
        "userdata".encode("utf-16-le").ljust(72, b"\x00"),
    )

    num_entries = 32
    entries_crc = zlib.crc32(entries[: num_entries * 128]) & 0xFFFFFFFF
    backup_lba = last_usable + 5
    hdr_wo_crc = struct.pack(
        "<8sIIIIQQQQ16sQIII",
        b"EFI PART",
        0x00010000,
        92,
        0,
        0,
        1,
        backup_lba,
        6,
        last_usable,
        uuid.uuid4().bytes_le,
        2,
        num_entries,
        128,
        entries_crc,
    )
    hdr_crc = zlib.crc32(hdr_wo_crc) & 0xFFFFFFFF
    hdr = (hdr_wo_crc[:16] + struct.pack("<I", hdr_crc) + hdr_wo_crc[20:]).ljust(sec, b"\x00")
    return bytes(mbr) + hdr + bytes(entries)


class TestRealUserDehardcodingAndReleaseNotes(unittest.TestCase):
    def setUp(self) -> None:
        self.cfg = tomllib.loads((REPO_ROOT / "config/elden_config.toml").read_text(encoding="utf-8"))

    def test_check_firmware_pins_defaults_allow_unlisted_lenovo_pil_and_ban_oplus_size(self) -> None:
        cfp = _load("check_firmware_pins_u", "scripts/check_firmware_pins.py")
        fw_cfg = self.cfg["firmware"]

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "elden_gpu_fw").mkdir()
            (root / "elden_touch_fw").mkdir()
            (root / "elden_wifi_fw").mkdir()
            (root / "elden_video_fw").mkdir()

            # Future unlisted Lenovo ZUXOS ZAP & VPU35 (32-bit LE ELF + Attestation + Root CA1)
            (root / "elden_gpu_fw/gen80000_zap.mbn").write_bytes(_make_fake_lenovo_pil_elf(24576, b"future-zap"))
            (root / "elden_video_fw/vpu35_4v.mbn").write_bytes(_make_fake_lenovo_pil_elf(1_500_000, b"future-vpu"))
            # Synthetic Adreno microcode blobs matching a temp config override
            cfg_text = (REPO_ROOT / "config/elden_config.toml").read_text(encoding="utf-8")
            for ucode_name, cfg_key in (
                ("gen80000_gmu.bin", "gmu_bin_sha256"),
                ("gen80000_sqe.fw", "sqe_fw_sha256"),
                ("gen80000_aqe.fw", "aqe_fw_sha256"),
            ):
                blob = f"UCODE-{ucode_name}".encode() + b"\x55" * 4096
                (root / "elden_gpu_fw" / ucode_name).write_bytes(blob)
                old_sha = fw_cfg[cfg_key]
                cfg_text = cfg_text.replace(old_sha, hashlib.sha256(blob).hexdigest())
            tmp_cfg = root / "elden_config.toml"
            tmp_cfg.write_text(cfg_text, encoding="utf-8")

            # Unlisted non-banned touch (valid Novatek NT36536 header) & Wi-Fi blobs with realistic sizes
            nvt_buf = bytearray(253952)
            struct.pack_into("<8I", nvt_buf, 0x000, 0x250, 0, 0x1F0A8 - 1, 0x22000, 0x100000, 0x158C0 - 1, 0xB4FDADF3, 0x2D408D74)
            struct.pack_into("<3I", nvt_buf, 0x0F0, 0x100000 + 0x158C0, 0xFF, 0)
            nvt_buf[0x100:0x120] = nvt_buf[0x000:0x020]
            struct.pack_into("<3I", nvt_buf, 0x1F0, 0x100000 + 0x158C0 + 0x100, 0xFF, 0x100)
            (root / "elden_touch_fw/novatek_ts_csot_3k_fw.bin").write_bytes(bytes(nvt_buf))
            wifi_sizes = {
                "amss20.bin": 1_200_000,
                "phy_ucode20.elf": 8192,
                "aux_ucode20.elf": 8192,
                "bdwlan.elf": 32768,
                "regdb.bin": 4096,
                "qdss_trace_config_v2.cfg": 4096,
            }
            for name, sz in wifi_sizes.items():
                (root / "elden_wifi_fw" / name).write_bytes((b"LENOVO-WIFI-NEW-" + name.encode()).ljust(sz, b"\x33"))

            # Default mode (allow_unlisted_lenovo_mbn=True): PASS
            res_default = subprocess.run(
                [sys.executable, str(REPO_ROOT / "scripts/check_firmware_pins.py"), "--config", str(tmp_cfg), "--fw-root", str(root), "--require-video"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res_default.returncode, 0, res_default.stdout + res_default.stderr)
            self.assertIn("PASS", res_default.stdout)

            # Strict pins mode (--strict-pins): FAIL on unlisted hashes
            res_strict = subprocess.run(
                [sys.executable, str(REPO_ROOT / "scripts/check_firmware_pins.py"), "--config", str(tmp_cfg), "--fw-root", str(root), "--require-video", "--strict-pins"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res_strict.returncode, 0)

            # Banned OnePlus amss20.bin byte size (6,840,384 B) MUST be blocked even in default mode
            banned_sz = int(fw_cfg["oplus_amss_bytes_banned"])
            (root / "elden_wifi_fw/amss20.bin").write_bytes(b"\x44" * banned_sz)
            res_ban = subprocess.run(
                [sys.executable, str(REPO_ROOT / "scripts/check_firmware_pins.py"), "--config", str(tmp_cfg), "--fw-root", str(root), "--require-video"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res_ban.returncode, 0)
            self.assertIn("BANNED", res_ban.stdout + res_ban.stderr)

    def test_verify_release_boot_b_and_v017_default_profile(self) -> None:
        vr = _load("verify_release_u", "scripts/verify_release.py")

        # 1. Default profile in CLI parser should be v0.17.0 active profile
        vr_src = (REPO_ROOT / "scripts/verify_release.py").read_text(encoding="utf-8")
        self.assertIn('default="gpu_touch_wifi_usb_v017_dpuflip"', vr_src)
        help_res = subprocess.run(
            [sys.executable, str(REPO_ROOT / "scripts/verify_release.py"), "--help"],
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertIn("--allow-boot", help_res.stdout)
        self.assertIn("--match-reference", help_res.stdout)

        # 2. check_qdl_xml accepts boot_b on LUN4 with --allow-boot-a, blocks without it, blocks bad geometry
        with tempfile.TemporaryDirectory() as td:
            xml_b = Path(td) / "flash_boot_b.xml"
            xml_b.write_text(
                '<?xml version="1.0"?>\n<data>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="boot-b.img" '
                'label="boot_b" num_partition_sectors="24576" physical_partition_number="4" start_sector="200000"/>\n'
                "</data>\n",
                encoding="utf-8",
            )
            errs_no_flag, _ = vr.check_qdl_xml(xml_b, self.cfg, allow_boot_a=False)
            self.assertTrue(any("boot_b" in e for e in errs_no_flag), errs_no_flag)

            errs_ok, _ = vr.check_qdl_xml(xml_b, self.cfg, allow_boot_a=True)
            self.assertEqual(errs_ok, [], errs_ok)

            xml_b_bad = Path(td) / "flash_boot_b_bad.xml"
            xml_b_bad.write_text(
                '<?xml version="1.0"?>\n<data>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="boot-b.img" '
                'label="boot_b" num_partition_sectors="1024" physical_partition_number="4" start_sector="200000"/>\n'
                "</data>\n",
                encoding="utf-8",
            )
            errs_bad, _ = vr.check_qdl_xml(xml_b_bad, self.cfg, allow_boot_a=True)
            self.assertTrue(any("invalid geometry" in e for e in errs_bad), errs_bad)

    def test_lun4_slot_b_never_hardcoded_and_supported_across_carve_and_multiboot(self) -> None:
        carve = _load("elden_gpt_carve_u", "scripts/elden_gpt_carve.py")
        from multiboot.gpt_planner import carve_multiboot_gpt, render_multiboot_qdl_xmls

        # Slot b without --gpt4 / --rawprogram4 MUST raise ValueError (never guess boot_b LBA)
        with self.assertRaises(ValueError):
            carve.resolve_lun4_boot_geometry(slot="b")

        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            gpt4_p = td_p / "gpt_main4.bin"
            gpt4_p.write_bytes(_build_synthetic_lun4_gpt(boot_a_start=113318, boot_b_start=200000))

            geo_b = carve.resolve_lun4_boot_geometry(slot="b", gpt4_path=gpt4_p)
            self.assertEqual(geo_b, {"label": "boot_b", "lun": 4, "start_sector": 200000, "num_sectors": 24576})

            lun0 = _build_synthetic_lun0_gpt()
            carved = carve.carve_lun0_gpt(lun0, boot_target=geo_b)
            xmls = carve.render_qdl_xmls(carved["layout"])
            stage2b_xml = xmls["flash_stage2b_full.xml"]
            self.assertIn('label="boot_b"', stage2b_xml)
            self.assertIn('start_sector="200000"', stage2b_xml)

            mb_carved = carve_multiboot_gpt(lun0, ["android", "macos"], boot_slot="b", gpt4_path=gpt4_p)
            mb_xmls = render_multiboot_qdl_xmls(mb_carved["layout"])
            self.assertIn('label="boot_b"', mb_xmls["flash_multiboot_esp_boot.xml"])
            self.assertIn('start_sector="200000"', mb_xmls["flash_multiboot_esp_boot.xml"])

    def test_on_device_engine_accepts_unlisted_lenovo_pil_elf(self) -> None:
        with mock.patch.object(sys, "path", [str(REPO_ROOT / "scripts/installer"), *sys.path]):
            import elden_firmware
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            zap = td_p / "gen80000_zap.mbn"
            vpu = td_p / "vpu35_4v.mbn"
            zap.write_bytes(_make_fake_lenovo_pil_elf(24576, b"ota-zap"))
            vpu.write_bytes(_make_fake_lenovo_pil_elf(1_500_000, b"ota-vpu"))
            ok_z, _ = elden_firmware._verify_unlisted_lenovo_pil_file(zap, "gen80000_zap.mbn")
            ok_v, _ = elden_firmware._verify_unlisted_lenovo_pil_file(vpu, "vpu35_4v.mbn")
            self.assertTrue(ok_z)
            self.assertTrue(ok_v)

            # Non-ELF synthetic garbage must still be rejected
            bad = td_p / "bad_zap.mbn"
            bad.write_bytes(b"NOT_AN_ELF" * 2048)
            ok_bad, _ = elden_firmware._verify_unlisted_lenovo_pil_file(bad, "gen80000_zap.mbn")
            self.assertFalse(ok_bad)

    def test_assemble_macos_tunable_boot_args_and_audio_floor(self) -> None:
        asm = _load("elden_assemble_macos_u", "scripts/elden-assemble-macos.py")
        boot_args, _, _, _ = asm.compute_boot_args(
            self.cfg,
            "gpu_touch_wifi_usb_v017_dpuflip",
            wifi_country="US",
            gpu_ws_reserve_mib=1024,
            audio_atten=120,
        )
        self.assertIn("sm8750-wifi-country=US", boot_args)
        self.assertIn("sm8750-gpu-mem-ws-reserve-mib=1024", boot_args)
        self.assertIn("elden-audio-atten=120", boot_args)

        boot_args_58, _, allow_aw, _ = asm.compute_boot_args(
            self.cfg,
            "gpu_touch_wifi_usb_v017_dpuflip",
            audio_atten=58,
        )
        self.assertIn("elden-audio-atten=58", boot_args_58)
        self.assertTrue(allow_aw)

        with self.assertRaises(ValueError):
            asm.compute_boot_args(self.cfg, "gpu_touch_wifi_usb_v017_dpuflip", audio_atten=52)
        with self.assertRaises(ValueError):
            asm.compute_boot_args(self.cfg, "gpu_touch_wifi_usb_v017_dpuflip", audio_atten=50)

        with tempfile.TemporaryDirectory() as td:
            hyd = Path(td)
            aw_dir = hyd / "native-kexts/ErhaiAudio"
            aw_dir.mkdir(parents=True)
            # Legacy open-loop Aw88461.o (no hagc=rms) auto-clamps default 58 -> 110, rejects explicit < 107
            (aw_dir / "Aw88461.o").write_bytes(b"EldenAw88461: legacy open-loop object\x00")
            clamped = asm.reconcile_boot_args_for_hydrated_audio(boot_args_58, hyd, allow_aw=True)
            self.assertIn("elden-audio-atten=110", clamped)
            self.assertNotIn("elden-audio-atten=58", clamped)
            with self.assertRaises(ValueError):
                asm.reconcile_boot_args_for_hydrated_audio(boot_args_58, hyd, allow_aw=True, explicit_audio_atten=58)

            # Bare 'hagc=rms' without EldenAw88461 prefix does not qualify; full driver marker preserves 58
            (aw_dir / "Aw88461.o").write_bytes(b"unrelated hagc=rms string\x00")
            clamped_bare = asm.reconcile_boot_args_for_hydrated_audio(boot_args_58, hyd, allow_aw=True)
            self.assertIn("elden-audio-atten=110", clamped_bare)

            (aw_dir / "Aw88461.o").write_bytes(b"EldenAw88461: stereo running, hagc=rms\x00")
            kept = asm.reconcile_boot_args_for_hydrated_audio(boot_args_58, hyd, allow_aw=True, explicit_audio_atten=58)
            self.assertIn("elden-audio-atten=58", kept)

    def test_toolkit_wizard_entrypoints(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            out = Path(td)
            subprocess.run(["bash", str(SCRIPTS_DIR / "package_toolkit_release.sh"), "--skip-build", "--out", td],
                           check=True, capture_output=True)
            with tarfile.open(next(out.glob("*.tar.gz"))) as archive:
                archive.extractall(out, filter="data")
            root = next(out.glob("*/elden.py")).parent
            self.assertTrue((root / "scripts/ota_push.sh").is_file())
            for entry in ("elden.py", "elden_gui.py", "tools/EldenOta/elden-self-update.py"):
                with self.subTest(entry=entry):
                    result = subprocess.run(
                        [sys.executable, "-I", "-B", str(root / entry), "--help"],
                        cwd=out, env=dict(os.environ, ELDEN_SKIP_RUNTIME_BOOTSTRAP="1", ELDEN_REPO_ROOT=str(root)),
                        capture_output=True, text=True,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)

    def test_package_toolkit_release_notes_are_plain_language(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            out_dir = Path(td)
            res = subprocess.run(
                ["bash", str(REPO_ROOT / "scripts/package_toolkit_release.sh"), "--skip-build", "--out", str(out_dir)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            rn = (out_dir / "RELEASE_NOTES.md").read_text(encoding="utf-8")
            roadmap = tomllib.loads((REPO_ROOT / "config/roadmap.toml").read_text(encoding="utf-8"))
            expected_kg = roadmap["meta"]["baseline_sha8"]
            self.assertIn(expected_kg, rn)
            self.assertIn("联想拯救者 Y700 四代", rn)
            self.assertIn("Plain-Language Summary", rn)
            # Zero code filenames, internal pitfall IDs, or low-level kernel/driver symbols
            self.assertIsNone(re.search(r"\b[A-Za-z0-9_/-]+\.(?:cpp|hpp|h|py|toml|c|dts|swift)\b", rn))
            self.assertIsNone(re.search(r"\bPitfalls?\s*#\d+\b", rn))
            self.assertIsNone(
                re.search(r"\b(?:IOFence|IOSurface|surface_unmap|DBRDISK1|QSEED4|syncUsbSleepHold|s2idle|BCM MM1|V9c quarantine)\b", rn)
            )


if __name__ == "__main__":
    unittest.main()
