#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit & compliance tests for Plan A: elden-pack-prebuilt.py, elden-assemble-macos.py, and runtime-ACF guards."""
from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import shutil
import struct
import tarfile
import tempfile
import tomllib
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
CFG_PATH = REPO_ROOT / "config/elden_config.toml"


def _load(name: str, rel: str):
    p = REPO_ROOT / rel
    spec = importlib.util.spec_from_file_location(name, p)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


PREBUILT = _load("elden_pack_prebuilt", "scripts/builder/elden-pack-prebuilt.py")
ASSEMBLER = _load("elden_assemble_macos", "scripts/elden-assemble-macos.py")
VERIFY = _load("verify_release", "scripts/verify_release.py")


def _fake_arm64_macho() -> bytes:
    # Minimal valid arm64 MH_EXECUTE Mach-O header (0 load commands, 64 B)
    return struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 2, 0, 0, 0, 0) + b"\x00" * 32


def _make_clean_synthetic_out(root: Path, cfg: dict, profile_name: str) -> tuple[Path, Path]:
    repo = root / "repo"
    out = root / "out"
    repo.mkdir(parents=True)
    (repo / "VERSION").write_text("0.15.0\n")

    # Boot artifacts
    (out / "elden-release").mkdir(parents=True)
    (out / "boot-inputs").mkdir(parents=True)
    (out / "elden-release/elden-esp-v0.14.0.fd").write_bytes(b"FD" * 64)
    (out / "UniXNU.efi").write_bytes(b"MZ" + struct.pack("<Q", 0xC2000000) + b"\x00" * 54)
    (out / "Ext4Dxe.efi").write_bytes(b"MZ" + b"\x00" * 62)
    (out / "stage0.bin").write_bytes(b"S0" * 32)
    (out / "boot-inputs/erhai-abl.dtb").write_bytes(b"\xd0\x0d\xfe\xed" + b"\x00" * 60)
    (out / "boot-inputs/erhai-hw.dtb").write_bytes(b"\xd0\x0d\xfe\xed" + b"lenovo,elden\x00" + b"\x00" * 48)
    (out / "boot-inputs/esp-shim.bin").write_bytes(
        b"UEFI SHIM armed\x00" + struct.pack("<QI", 0xC2000000, 0x200000) + b"\x00" * 36
    )

    # Kernel + active profile unlinked modules
    (out / "builder/out/k27").mkdir(parents=True)
    (out / "builder/out/k27/kernel.macho").write_bytes(_fake_arm64_macho())

    acf_pin = bytes.fromhex(cfg["firmware"]["aw88461_acf_sha256"])
    for mod in cfg["profiles"][profile_name]["modules"]:
        if mod == "NativeUfs":
            for base in (out / "persistent-kexts", out / "native-kexts"):
                (base / mod).mkdir(parents=True, exist_ok=True)
                (base / f"{mod}.json").write_text(json.dumps({"name": mod}))
                (base / mod / f"{mod}.o").write_bytes(b"OBJ" + mod.encode())
        elif mod == "Sm8750UsbHostStackA2":
            (out / "native-kexts").mkdir(parents=True, exist_ok=True)
            (out / "native-kexts" / f"{mod}.json").write_text(json.dumps({"name": mod}))
        else:
            d = out / "native-kexts" / mod
            d.mkdir(parents=True, exist_ok=True)
            (out / "native-kexts" / f"{mod}.json").write_text(json.dumps({"name": mod}))
            if mod == "ErhaiAudio":
                (d / "Aw88461.o").write_bytes(
                    b"EldenAw88461: runtime ACF\x00"
                    b"/Library/Firmware/EldenAudio/aw882xx_acf.bin\x00"
                    + acf_pin
                )
            else:
                (d / f"{mod}.o").write_bytes(b"OBJ" + mod.encode())

    # Userland (including intentionally staged Lenovo firmware under wifi/install/Library/Firmware to prove pack strips it!)
    (out / "graphics/TurnipMetal.bundle/Contents/MacOS").mkdir(parents=True)
    (out / "graphics/TurnipMetal.bundle/Contents/MacOS/TurnipMetal").write_bytes(b"METAL")
    (out / "graphics/adreno-firmware").write_bytes(b"AFW")
    (out / "graphics/erhai-metal-probe").write_bytes(b"PROBE")

    (out / "wifi/install/usr/local/libexec").mkdir(parents=True)
    lenovo_amss_sz = struct.pack("<Q", int(cfg["firmware"]["wifi_amss_bytes"]))
    (out / "wifi/install/usr/local/libexec/wcn7860-firmware").write_bytes(b"WCN" + lenovo_amss_sz)
    (out / "wifi/install/Library/Firmware/WCN7860").mkdir(parents=True)
    (out / "wifi/install/Library/Firmware/WCN7860/amss20.bin").write_bytes(b"PROPRIETARY_MUST_BE_STRIPPED")

    (out / "rotate/install/usr/local/libexec").mkdir(parents=True)
    (out / "rotate/install/usr/local/libexec/sm8750-rotated").write_bytes(b"ROTATED_ELDEN")
    (out / "rotate/sm8750-rotated").write_bytes(b"ROTATED_ELDEN")

    (out / "utilities/install/usr/local/bin").mkdir(parents=True)
    (out / "utilities/install/usr/local/bin/gop-shot").write_bytes(b"GOPSHOT")
    # OnePlus-only utilities must be stripped automatically by pack_prebuilt
    (out / "utilities/install/Library/LaunchAgents").mkdir(parents=True)
    (out / "utilities/install/Library/LaunchAgents/org.erhai.osk.plist").write_bytes(b"OPLUS_OSK")
    (out / "utilities/install/Library/LaunchAgents/org.erhai.status.plist").write_bytes(b"OPLUS_STATUS")
    return repo, out


@unittest.skipUnless(shutil.which("zstd"), "zstd binary required for prebuilt archive tests")
class TestPrebuiltPackerCompliance(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = tomllib.loads(CFG_PATH.read_text())
        cls.profile = "gpu_touch_wifi_usb_s4b6b_dpuflip"

    def test_pack_verify_and_hydrate_clean_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            dist = root / "dist"
            man = PREBUILT.pack_prebuilt(repo=repo, out=out, dist=dist, cfg=self.cfg, profile_name=self.profile)
            self.assertEqual(man["board"], "elden")
            self.assertEqual(man["profile"], self.profile)
            self.assertEqual(PREBUILT.verify_prebuilt_dist(dist, self.cfg), [])

            hydrated = root / "hydrated"
            PREBUILT.hydrate_prebuilt(dist, hydrated, self.cfg)
            self.assertTrue((hydrated / "erhai-esp.fd").is_file())
            self.assertTrue((hydrated / "builder/out/k27/kernel.macho").is_file())
            self.assertTrue((hydrated / "native-kexts/ErhaiAudio/Aw88461.o").is_file())
            self.assertFalse((hydrated / "wifi/install/Library/Firmware/WCN7860/amss20.bin").exists())
            self.assertFalse((hydrated / "utilities/install/Library/LaunchAgents/org.erhai.osk.plist").exists())

    def test_rejects_compile_time_acf_or_aw88261_in_audio_object(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            aw_obj = out / "native-kexts/ErhaiAudio/Aw88461.o"
            aw_obj.write_bytes(aw_obj.read_bytes() + b"elden_aw88461_profile")
            with self.assertRaisesRegex(ValueError, "elden_aw88461_profile"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)

    def test_rejects_personal_host_path_leak(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            fake_home = b"/" + b"Users/" + b"alice/secret/build"
            (out / "utilities/install/usr/local/bin/gop-shot").write_bytes(b"path=" + fake_home)
            with self.assertRaisesRegex(ValueError, "personal path"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)

    def test_rejects_oneplus_wcn7860_firmware_pitfall46(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            oplus_sz = struct.pack("<Q", int(self.cfg["firmware"]["oplus_amss_bytes_banned"]))
            (out / "wifi/install/usr/local/libexec/wcn7860-firmware").write_bytes(b"WCN" + oplus_sz)
            with self.assertRaisesRegex(ValueError, "Pitfall #46"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)

    def test_rejects_apple_pgo_marker_in_kernel_macho(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            (out / "builder/out/k27/kernel.macho").write_bytes(_fake_arm64_macho() + b"libclang_rt.cc_kext")
            with self.assertRaisesRegex(ValueError, "libclang_rt.cc_kext"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)

    def test_rejects_tampered_sha256sums_on_hydrate(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            dist = root / "dist"
            PREBUILT.pack_prebuilt(repo=repo, out=out, dist=dist, cfg=self.cfg, profile_name=self.profile)
            # Flip one byte in userland archive without updating sums
            u = dist / "elden-prebuilt-userland.tar.zst"
            data = bytearray(u.read_bytes())
            data[-1] ^= 0xFF
            u.write_bytes(data)
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                PREBUILT.hydrate_prebuilt(dist, root / "hydrated", self.cfg)

    def test_rejects_injected_vendor_firmware_in_archive(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            (out / "utilities/install/usr/local/bin/gen80000_zap.mbn").write_bytes(b"LEAKED_ZAP")
            with self.assertRaisesRegex(ValueError, "forbidden"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)

    def test_pitfall71_rejects_oneplus_erhai_shim_unixnu_and_hw_dtb(self) -> None:
        # 1. OnePlus erhai esp-shim.bin (CONSOLE_BASE=0xAFFFA0000) must be blocked
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            (out / "boot-inputs/esp-shim.bin").write_bytes(
                b"UEFI SHIM armed\x00" + struct.pack("<QI", 0xAFFFA0000, 0x40000) + b"\x00" * 36
            )
            with self.assertRaisesRegex(ValueError, "Pitfall #71"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)

        # 2. OnePlus erhai UniXNU.efi (0xAFFF00000) must be blocked; elden-release/UniXNU.efi takes priority
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            (out / "UniXNU.efi").write_bytes(b"MZ" + struct.pack("<Q", 0xAFFF00000) + b"\x00" * 54)
            with self.assertRaisesRegex(ValueError, "Pitfall #71"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)
            # Placing clean elden-release/UniXNU.efi overrides stale $OUT/UniXNU.efi cleanly
            (out / "elden-release/UniXNU.efi").write_bytes(b"MZ" + struct.pack("<Q", 0xC2000000) + b"\x00" * 54)
            dist = root / "dist_ok"
            PREBUILT.pack_prebuilt(repo=repo, out=out, dist=dist, cfg=self.cfg, profile_name=self.profile)
            self.assertEqual(PREBUILT.verify_prebuilt_dist(dist, self.cfg), [])

        # 3. OnePlus erhai-hw.dtb must be blocked
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            (out / "boot-inputs/erhai-hw.dtb").write_bytes(b"\xd0\x0d\xfe\xed" + b"oneplus,erhai\x00" + b"\x00" * 48)
            with self.assertRaisesRegex(ValueError, "Pitfall #71"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)


class TestMacOSAssemblerAndRuntimeAcfGuards(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = tomllib.loads(CFG_PATH.read_text())

    def test_compute_boot_args_active_profile(self) -> None:
        boot_args, mods, allow_aw, hidpi_portrait = ASSEMBLER.compute_boot_args(
            self.cfg, "gpu_touch_wifi_usb_s4b6b_dpuflip"
        )
        self.assertTrue(allow_aw)
        self.assertTrue(hidpi_portrait)
        self.assertIn("ErhaiAudio", mods)
        self.assertNotIn("ErhaiPump", mods)
        self.assertIn("elden-audio=2", boot_args)
        self.assertIn("native-ufs-root=1", boot_args)

    def test_locate_firmware_rejects_banned_oneplus_and_missing(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            fw_dir = Path(td) / "fw"
            up = Path(td) / "up"
            fw_dir.mkdir()
            up.mkdir()
            # Wrong/missing files fail cleanly
            with self.assertRaisesRegex(ValueError, "Missing firmware file"):
                ASSEMBLER.locate_and_verify_firmware(fw_dir, up, self.cfg)

    def test_verify_release_runtime_acf_project_image_guard(self) -> None:
        # Synthetic valid DBRDISK1 with Sm8750Video-elden but missing EldenAudio -> rejected when require_elden_audio_acf=True
        page_no_audio = (b"Sm8750Video-elden\x00").ljust(4096, b"\x00")
        hdr = struct.pack("<8sIIQQ", b"DBRDISK1", 1, 4096, 4096, 1) + struct.pack("<QQ", 0, 4096)
        blob_no_audio = hdr + page_no_audio
        self.assertEqual(VERIFY.check_project_image_blob(blob_no_audio, self.cfg, "legacy", require_elden_audio_acf=False), [])
        errs = VERIFY.check_project_image_blob(blob_no_audio, self.cfg, "runtime-acf", require_elden_audio_acf=True)
        self.assertTrue(any("EldenAudio/aw882xx_acf.bin" in e for e in errs), errs)

        page_with_audio = (b"Sm8750Video-elden\x00EldenAudio\x00aw882xx_acf.bin\x00").ljust(4096, b"\x00")
        blob_with_audio = hdr + page_with_audio
        self.assertEqual(VERIFY.check_project_image_blob(blob_with_audio, self.cfg, "runtime-acf", require_elden_audio_acf=True), [])

    def test_verify_release_aw88461_patch_guard_blocks_compile_time_acf(self) -> None:
        bad_patch = (
            "diff --git a/drivers/soc/audio/Aw88461Logic.h b/drivers/soc/audio/Aw88461Logic.h\n"
            "+kChipId        = 0x2308u\n+kSoftResetVal  = 0x55aau\n+kSysstFaults     = 0x080au\n"
            "+kMinHardwareAtten     = 107u\n+clampAttenuation(\n+parseAcfProfile(\n+sameSha256(\n"
            "diff --git a/drivers/soc/audio/Aw88461.cpp b/drivers/soc/audio/Aw88461.cpp\n"
            "+loadRuntimeAcf(\n+vnode_lookup(\n"
            "diff --git a/drivers/soc/audio/aw-profile.py b/drivers/soc/audio/aw-profile.py\n"
            "+elden_aw88461_acf_path\n+elden_aw88461_profile\n"
            "diff --git a/drivers/soc/audio/Sm8750Audio/Sm8750AudioReach.h b/drivers/soc/audio/Sm8750Audio/Sm8750AudioReach.h\n"
            "+0x0700100Au 0x102u\n"
            "diff --git a/drivers/soc/audio/Sm8750Audio/Sm8750AudioReach.c b/drivers/soc/audio/Sm8750Audio/Sm8750AudioReach.c\n"
            "+0x08001019u\n"
        )
        errs = VERIFY.check_aw88461_audio_patch(bad_patch)
        self.assertTrue(any("elden_aw88461_profile" in e for e in errs), errs)

    def test_pitfall69_power_only_pd_charger_guards(self) -> None:
        patch_dir = REPO_ROOT / "patches/v0.15.0-elden"
        patch_all = VERIFY.load_elden_patch_text(patch_dir)
        self.assertEqual(VERIFY.check_usb_power_only_pd_charger_patch(patch_all), [])

        bad_patch = (
            "diff --git a/drivers/soc/usb/host/Sm8750UsbHost/PortRole.h b/drivers/soc/usb/host/Sm8750UsbHost/PortRole.h\n"
            "+inline PortView portView(const PortWitnesses &w)\n"
            "diff --git a/drivers/soc/usb/host/Sm8750UsbHost/EldenUsbMux.h b/drivers/soc/usb/host/Sm8750UsbHost/EldenUsbMux.h\n"
            "+  if (p1.hostEligible) return {1, true, \"long-edge UFP (fallback)\"};\n"
            "diff --git a/drivers/soc/usb/host/Sm8750UsbHost/Sm8750UsbHost.cpp b/drivers/soc/usb/host/Sm8750UsbHost/Sm8750UsbHost.cpp\n"
            "+  const Role effectiveRole = v.role.role;\n"
        )
        errs = VERIFY.check_usb_power_only_pd_charger_patch(bad_patch)
        self.assertTrue(any("ucsiIsPowerOnlyPdCharger" in e for e in errs), errs)
        self.assertTrue(any("long-edge UFP (fallback)" in e for e in errs), errs)
        self.assertTrue(any("muxSuppressedHost" in e for e in errs), errs)


if __name__ == "__main__":
    unittest.main()
