#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit & compliance tests for Plan A: elden-pack-prebuilt.py, elden-assemble-macos.py, and runtime-ACF guards."""
from __future__ import annotations

import hashlib
import importlib.util
import io
import json
import lzma
from pathlib import Path
import shutil
import struct
import subprocess
import tarfile
import tempfile
import tomllib
import unittest
from unittest import mock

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


def _arm64_movz_w(reg: int, imm16: int) -> bytes:
    return struct.pack("<I", 0x52800000 | ((imm16 & 0xFFFF) << 5) | (reg & 0x1F))


def _fake_uefi_fd(width: int, height: int) -> bytes:
    """Build a minimal synthetic UEFI FD carrying an LZMA FV with SimpleFbDxe ARM64 MOVZ geometry."""
    stride = width * 4
    pe = b"MZ\x00\x00" + _arm64_movz_w(0, width) + _arm64_movz_w(1, height) + _arm64_movz_w(2, stride) + b"\x00" * 16 + b"SimpleFbDxe.dll\x00"
    lz = lzma.compress(pe, format=lzma.FORMAT_ALONE)
    guid = bytes.fromhex("98584eee143959429d6edc7bd79403cf")
    # 4-byte common section header + 16-byte LZMA GUID + 2-byte data offset (24) + 2-byte attr
    sec_hdr = struct.pack("<I16sHH", 0x02000000, guid, 24, 0)
    return b"_FVH" + b"\x00" * 60 + sec_hdr + lz


def _fake_unixnu_efi(
    ramoops_base: int,
    width: int,
    height: int,
    *,
    with_android_sdam: bool = True,
    reset_type: int = 0,
) -> bytes:
    stride = width * 4
    parts = [
        b"MZ\x00\x00",
        struct.pack("<Q", ramoops_base),
        _arm64_movz_w(0, width),
        _arm64_movz_w(1, height),
        _arm64_movz_w(2, stride),
    ]
    if with_android_sdam:
        # SM8750 SPMI core (0x0C400000), channels (0x0C500000), SDAM2 PPID<<8 (0x7100),
        # plus ResetSystem(reset_type) via gRT+0x68 (ldr x8,[x8,#0x68]; blr x8).
        rst_arg = 0x2A1F03E0 if reset_type == 0 else (0x52800000 | ((reset_type & 0xFFFF) << 5))
        parts.append(
            struct.pack(
                "<6I",
                0x52A18800,  # mov w0, #0x0c40, lsl #16
                0x52A18A17,  # mov w23, #0x0c50, lsl #16
                0x528E2017,  # mov w23, #0x7100
                rst_arg,     # mov w0, wzr (EfiResetCold=0) or #reset_type
                0xF9403508,  # ldr x8, [x8, #0x68]
                0xD63F0100,  # blr x8
            )
        )
        parts.append(b"Menu android request written\x00Menu android failed: SDAM2 read-back\x00")
    parts.append(b"remember_last\0Menu last-os write failed\n\0")
    parts.append(b"\x00" * 32)
    return b"".join(parts)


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
    fake_fd = _fake_uefi_fd(1904, 3040).ljust(1 << 20, b"\x00")
    (out / "elden-release/elden-esp-v0.14.0.fd").write_bytes(fake_fd)
    (out / "UniXNU.efi").write_bytes(_fake_unixnu_efi(0xC2000000, 1904, 3040))
    (out / "Ext4Dxe.efi").write_bytes(b"MZ" + b"\x00" * 62)
    (out / "stage0.bin").write_bytes(b"S0" * 32)
    (out / "boot-inputs/erhai-abl.dtb").write_bytes(b"\xd0\x0d\xfe\xed" + b"\x00" * 60)
    (out / "boot-inputs/erhai-hw.dtb").write_bytes(b"\xd0\x0d\xfe\xed" + b"lenovo,elden\x00" + b"\x00" * 48)
    fake_shim = bytearray(128)
    struct.pack_into("<I", fake_shim, 0, 0x14000010)
    struct.pack_into("<Q", fake_shim, 16, len(fake_shim) + len(fake_fd))
    struct.pack_into("<Q", fake_shim, 24, 8)
    fake_shim[56:60] = b"ARM\x64"
    fake_shim[64:80] = b"UEFI SHIM armed\x00"
    struct.pack_into("<QI", fake_shim, 80, 0xC2000000, 0x200000)
    (out / "boot-inputs/esp-shim.bin").write_bytes(bytes(fake_shim))

    # Kernel + active profile unlinked modules
    (out / "builder/out/k27").mkdir(parents=True)
    (out / "builder/out/k27/kernel.macho").write_bytes(_fake_arm64_macho())

    acf_pin = bytes.fromhex(cfg["firmware"]["aw88461_acf_sha256"])
    zap_pins = b"".join(
        bytes.fromhex(h)
        for h in [cfg["firmware"]["zap_mbn_sha256"], *cfg["firmware"].get("zap_mbn_alt_sha256", ())]
    )
    vpu_pins = b"".join(
        bytes.fromhex(h)
        for h in [cfg["firmware"]["vpu35_mbn_sha256"], *cfg["firmware"].get("vpu35_mbn_alt_sha256", ())]
    )
    touch_pins = b"".join(
        bytes.fromhex(h)
        for h in [cfg["firmware"]["touch_fw_sha256"], *cfg["firmware"].get("touch_fw_alt_sha256", ())]
    )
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
            elif mod == "Sm8750Gpu":
                (d / "Sm8750Gpu.o").write_bytes(b"OBJSm8750Gpu")
                (d / "VendorFirmware.o").write_bytes(b"VENDORFW" + zap_pins)
                (d / "coalesced").mkdir(parents=True, exist_ok=True)
                (d / "coalesced/VendorFirmware.o").write_bytes(b"VENDORFW" + zap_pins)
            elif mod == "Sm8750Video":
                (d / "Sm8750Video.o").write_bytes(b"SM8750VIDEO" + vpu_pins)
            elif mod == "ErhaiTouch":
                (d / "Nt36536.o").write_bytes(
                    b"NT36536\x00ErhaiTouch: fw header ilm=\x00"
                    b"ErhaiTouch: accepting unlisted Lenovo ZUXOS touch FW\x00"
                    + touch_pins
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
        cls.profile = "gpu_touch_wifi_usb_v017_dpuflip"

    def test_pack_verify_and_hydrate_clean_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            oneplus_files = (
                "Library/LaunchAgents/org.erhai.pen.plist",
                "Library/LaunchAgents/org.erhai.cover.plist",
                "Library/LaunchAgents/org.erhai.touchkeyboard.plist",
                "Applications/ErhaiPen.app/Contents/MacOS/ErhaiPen",
                "Library/Input Methods/ErhaiTouchKeyboard.app/Contents/MacOS/ErhaiTouchKeyboard",
                "usr/local/bin/erhai-pen",
                "usr/local/libexec/erhai-cover",
            )
            for rel in oneplus_files:
                path = out / "utilities/install" / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"ONEPLUS")
            dist = root / "dist"
            man = PREBUILT.pack_prebuilt(repo=repo, out=out, dist=dist, cfg=self.cfg, profile_name=self.profile)
            self.assertEqual(man["board"], "elden")
            self.assertEqual(man["profile"], self.profile)
            self.assertEqual(PREBUILT.verify_prebuilt_dist(dist, self.cfg), [])

            hydrated = root / "hydrated"
            previous = hydrated / "toolbox/EldenToolbox.app"
            previous.mkdir(parents=True)
            (previous / "removed").write_text("stale")
            PREBUILT.hydrate_prebuilt(dist, hydrated, self.cfg)
            self.assertFalse(previous.exists())
            for name in ("PREBUILT-SHA256SUMS", "prebuilt-manifest.json"):
                self.assertEqual((hydrated / name).read_bytes(), (dist / name).read_bytes())
            self.assertTrue((hydrated / "erhai-esp.fd").is_file())
            self.assertTrue((hydrated / "builder/out/k27/kernel.macho").is_file())
            self.assertTrue((hydrated / "native-kexts/ErhaiAudio/Aw88461.o").is_file())
            self.assertFalse((hydrated / "wifi/install/Library/Firmware/WCN7860/amss20.bin").exists())
            utilities = hydrated / "utilities/install"
            self.assertTrue((utilities / "usr/local/bin/gop-shot").is_file())
            for rel in (*oneplus_files, "Library/LaunchAgents/org.erhai.osk.plist"):
                self.assertFalse((utilities / rel).exists(), rel)

    def test_install_drops_retired_userland_without_relaxing_release_audit(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            app = "Library/Input Methods/ErhaiTouchKeyboard.app/Contents/MacOS/ErhaiTouchKeyboard"
            agent = "Library/LaunchAgents/org.erhai.touchkeyboard.plist"
            for rel in (app, agent):
                path = out / "utilities/install" / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"retired")
            # Recreate an old packer's output, leaving today's release gate intact.
            old = tuple(p for p in PREBUILT.ELDEN_SKIP_UTILITIES if "touchkeyboard" not in p.lower())
            dist = root / "dist"
            with mock.patch.object(PREBUILT, "ELDEN_SKIP_UTILITIES", old), self.assertRaisesRegex(
                ValueError, "erhaitouchkeyboard.app"
            ):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=dist, cfg=self.cfg, profile_name=self.profile)
            before = {p.name: PREBUILT.sha256_file(p) for p in dist.iterdir()}
            self.assertEqual(len(PREBUILT.verify_prebuilt_dist(dist, self.cfg)), 2)
            self.assertEqual(PREBUILT.verify_prebuilt_dist(dist, self.cfg, for_install=True), [])
            hydrated = root / "hydrated"
            PREBUILT.hydrate_prebuilt(dist, hydrated, self.cfg)
            self.assertEqual(before, {p.name: PREBUILT.sha256_file(p) for p in dist.iterdir()})
            utilities = hydrated / "utilities/install"
            self.assertFalse((utilities / app).exists())
            self.assertFalse((utilities / agent).exists())
            self.assertTrue((utilities / "usr/local/bin/gop-shot").is_file())
            (dist / PREBUILT.ARCHIVE_NAMES["userland"]).write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                PREBUILT.hydrate_prebuilt(dist, hydrated, self.cfg)

    def test_retired_utility_filter_preserves_other_redlines(self) -> None:
        app = "utilities/install/Library/Input Methods/ErhaiTouchKeyboard.app"
        for role, name in (("boot", app + "/file"), ("userland", "other/" + app + "/file"),
                           ("userland", app + ".copy/file"), ("userland", app + "/identity.bin"),
                           ("userland", app + "/image.dmg")):
            with self.subTest(role=role, path=name):
                errors = []
                PREBUILT._check_forbidden_path(PREBUILT.ARCHIVE_NAMES[role], name, errors, for_install=True)
                self.assertTrue(errors)

    def test_docker_menu_is_checked_separately_from_the_stock_loader(self) -> None:
        docker = PREBUILT.elden_docker
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            (repo / "VERSION").write_text("1.1.0\n")
            for module, name, marker, _ in PREBUILT.DRIVER_MARKERS:
                with (out / "native-kexts" / module / name).open("ab") as obj:
                    obj.write(marker + b"\0")
            bundle = root / "factory-docker"
            bundle.mkdir()
            efi = bundle / "UniXNU.efi"
            header = bytearray(160)
            header[:2] = b"MZ"
            struct.pack_into("<I", header, 60, 64)
            struct.pack_into("<6s14xH2xH", header, 64, b"PE\0\0\x64\xaa", 72, 0x20B)
            struct.pack_into("<H", header, 64 + 24 + 68, 10)
            abi = self.cfg["gunyah_experiment"]["factory_abi"].encode()
            current = bytes(header) + (out / efi.name).read_bytes() + abi + b"\0elden-gunyah-abi\0gunyah-resource-manager\0"
            dist = root / "dist"
            args = dict(repo=repo, out=out, dist=dist, cfg=self.cfg, profile_name=self.profile, docker_dir=bundle)
            # Only the EFI is under test. Keep the real ABI, archive and digest checks.
            with (mock.patch.dict(docker.FILES, {efi.name: "boot"}, clear=True),
                  mock.patch.object(docker, "check_seed")):
                efi.write_bytes(current.replace(b"remember_last\0", b"legacy_reader\0"))
                PREBUILT.pack_prebuilt(**args, reuse_verified_base=True)
                problems = PREBUILT.verify_prebuilt_dist(dist, self.cfg, require_current_drivers=True)
                self.assertTrue(any("factory-docker/UniXNU.efi" in p and "remember_last" in p for p in problems), problems)
                before = {p.name: PREBUILT.sha256_file(p) for p in dist.iterdir()}
                efi.write_bytes(current.replace(b"Menu last-os write failed", b"old writer"))
                with self.assertRaisesRegex(ValueError, "remember_last"):
                    PREBUILT.pack_prebuilt(**args)
                self.assertEqual({p.name: PREBUILT.sha256_file(p) for p in dist.iterdir()}, before)
                efi.write_bytes(current)
                PREBUILT.pack_prebuilt(**args)
                self.assertEqual(PREBUILT.verify_prebuilt_dist(dist, self.cfg, require_current_drivers=True), [])

    def test_docker_validates_the_selected_center_updater_before_packing(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            (repo / "VERSION").write_text("1.1.0\n")
            center = out / "center/EldenCenter.app"
            exe = center / "Contents/MacOS/EldenCenter"
            exe.parent.mkdir(parents=True)
            exe.write_bytes(b"center")
            ota = center / PREBUILT.TOOLBOX_KIT / "tools/EldenOta/elden-ota"
            ota.parent.mkdir(parents=True)
            ota.write_bytes(b"legacy")
            with mock.patch.object(PREBUILT, "check_driver_objects", return_value=[]), \
                    mock.patch.object(PREBUILT, "toolbox_metadata", return_value={"center_bundled": True}):
                with self.assertRaisesRegex(ValueError, "elden-ota"):
                    PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg,
                                           profile_name=self.profile, docker_dir=root / "factory-docker")

    def test_verify_rejects_incomplete_factory_toolbox(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            dist = root / "dist"
            manifest = PREBUILT.pack_prebuilt(repo=repo, out=out, dist=dist, cfg=self.cfg, profile_name=self.profile)
            manifest["toolbox_components_sha256"] = "0" * 64
            (dist / PREBUILT.MANIFEST_NAME).write_text(json.dumps(manifest))
            names = [PREBUILT.MANIFEST_NAME, *PREBUILT.ARCHIVE_NAMES.values()]
            (dist / PREBUILT.SUMS_NAME).write_text("".join(
                f"{PREBUILT.sha256_file(dist / name)}  {name}\n" for name in names
            ))
            violations = PREBUILT.verify_prebuilt_dist(dist, self.cfg)
            self.assertTrue(any("Incomplete toolbox component payload" in problem for problem in violations), violations)

    def test_driver_check_distinguishes_current_build_from_legacy_archive(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            dist = root / "dist"
            args = dict(repo=repo, out=out, dist=dist, cfg=self.cfg, profile_name=self.profile)
            PREBUILT.pack_prebuilt(**args)
            self.assertEqual(PREBUILT.verify_prebuilt_dist(dist, self.cfg), [])
            issues = PREBUILT.verify_prebuilt_dist(dist, self.cfg, require_current_drivers=True)
            self.assertEqual(len(issues), 10, issues)
            for feature in ("#46", "#48", "#50", "Wi-Fi TX recovery", "Wi-Fi HE peer negotiation",
                            "AWDL packet preparation", "hidden AWDL service", "sleep protocol v2",
                            "safe sleep cancellation", "display sleep request sequence"):
                self.assertIn(feature, " ".join(issues))

            (repo / "VERSION").write_text("1.0.0\n")
            audio = out / "native-kexts/ErhaiAudioOutput/Sm8750AudioDevice.o"
            audio.write_bytes(b"__ZNK17Sm8750AudioDevice8controlsEv")
            previous = (dist / "prebuilt-manifest.json").read_bytes()
            with self.assertRaisesRegex(ValueError, "Stale kernel drivers"):
                PREBUILT.pack_prebuilt(**args)
            self.assertEqual((dist / "prebuilt-manifest.json").read_bytes(), previous)

            audio.write_bytes(b"__ZNK17Sm8750AudioDevice8controlsEjb")
            (out / "native-kexts/Sm8750Dp/Sm8750Dp.o").write_bytes(b"elden-dp-1080p120")
            (out / "native-kexts/Sm8750Bluetooth/Sm8750Bluetooth.o").write_bytes(b"sm8750-bt-le-reconnect")
            wifi = out / "native-kexts/Sm8750Wifi/Sm8750Wifi.o"
            wifi.write_bytes(b"Sm8750WifiTxRecoveryV1")
            airlink = out / "native-kexts/Sm8750AirLink"
            (airlink / "Sm8750SkywalkQueues.o").write_bytes(b"Sm8750SkywalkPacketPool")
            (airlink / "Sm8750AirLinkInterface.o").write_bytes(b"HiddenInterface")
            with self.assertRaisesRegex(ValueError, "Wi-Fi TX recovery"):
                PREBUILT.pack_prebuilt(**args)
            wifi.write_bytes(b"Sm8750WifiTxRecoveryV2")
            with self.assertRaisesRegex(ValueError, "Wi-Fi HE peer negotiation"):
                PREBUILT.pack_prebuilt(**args)
            wifi.write_bytes(b"Sm8750WifiTxRecoveryV2\0Sm8750WifiHePeerV1")
            policy = out / "native-kexts/Sm8750Policy/Sm8750Policy.o"
            policy.write_bytes(b"sm8750_policy_sleep_cancel\0")
            with self.assertRaisesRegex(ValueError, "sleep protocol v2"):
                PREBUILT.pack_prebuilt(**args)
            PREBUILT.pack_prebuilt(**args, reuse_verified_base=True)
            self.assertEqual(PREBUILT.verify_prebuilt_dist(dist, self.cfg, for_install=True), [])
            policy.write_bytes(b"sm8750_policy_sleep_protocol\0sm8750_policy_sleep_cancel\0sm8750-policy-display-sleep-request\0")
            PREBUILT.pack_prebuilt(**args)
            self.assertEqual(PREBUILT.verify_prebuilt_dist(dist, self.cfg, require_current_drivers=True), [])

    def test_current_boot_menu_prefers_capable_efi_and_keeps_legacy_install(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            for module, name, marker, _ in PREBUILT.DRIVER_MARKERS:
                with (out / "native-kexts" / module / name).open("ab") as obj:
                    obj.write(marker + b"\0")
            dist = root / "dist"
            args = dict(repo=repo, out=out, dist=dist, cfg=self.cfg, profile_name=self.profile)
            built = out / "UniXNU.efi"
            cached = out / "elden-release/UniXNU.efi"
            current = built.read_bytes()
            cached.write_bytes(current.replace(b"remember_last\0", b"old_menu\0"))
            built.write_bytes(current.replace(b"Menu last-os write failed", b"old writer"))

            # A kernel-only rebuild reuses a verified boot archive. A new menu must pass the release check.
            (repo / "VERSION").write_text("1.1.0\n")
            PREBUILT.pack_prebuilt(**args, reuse_verified_base=True)
            legacy = root / "legacy"
            PREBUILT.hydrate_prebuilt(dist, legacy, self.cfg)
            self.assertEqual((legacy / built.name).read_bytes(), cached.read_bytes())
            issues = PREBUILT.verify_prebuilt_dist(dist, self.cfg, require_current_drivers=True)
            self.assertEqual(len(issues), 1, issues)
            self.assertIn("remember_last", issues[0])

            previous = {p.name: PREBUILT.sha256_file(p) for p in dist.iterdir()}
            with self.assertRaisesRegex(ValueError, "remember_last"):
                PREBUILT.pack_prebuilt(**args)
            self.assertEqual({p.name: PREBUILT.sha256_file(p) for p in dist.iterdir()}, previous)
            built.write_bytes(current)
            PREBUILT.pack_prebuilt(**args)
            PREBUILT.hydrate_prebuilt(dist, root / "new", self.cfg)
            self.assertEqual((root / "new" / built.name).read_bytes(), current)
            self.assertEqual(PREBUILT.verify_prebuilt_dist(dist, self.cfg, require_current_drivers=True), [])

    @unittest.skipUnless(shutil.which("clang"), "clang required for EFI header checks")
    def test_last_os_helpers_compile_unused_in_loader(self) -> None:
        # DarwinLoader includes the same guard header as the menu, but never calls the last-OS functions.
        loader = """
            #include <stddef.h>
            #include <string.h>
            #define STATIC static
            #define VOID void
            #define BOOT_LAST_OS_SLOT 2
            #define BOOT_GUARD_SLOT_BYTES 4096
            #define EFI_ERROR(status) ((status) != 0)
            #define ZeroMem(p, n) memset(p, 0, n)
            enum { FALSE, EFI_SUCCESS = 0, EFI_UNSUPPORTED, EFI_INVALID_PARAMETER };
            typedef unsigned char UINT8, boot_guard_u8, BOOLEAN;
            typedef unsigned int boot_guard_u32, EFI_STATUS;
            typedef unsigned long long EFI_LBA;
            struct boot_guard_io { void *ctx; };
            typedef struct {
                struct { unsigned BlockSize, MediaId; EFI_LBA LastBlock; } *Media;
                EFI_STATUS (*ReadBlocks)(void *, unsigned, EFI_LBA, size_t, void *);
                EFI_STATUS (*WriteBlocks)(void *, unsigned, EFI_LBA, size_t, void *);
            } EFI_BLOCK_IO_PROTOCOL;
            EFI_STATUS ErhaiGuardInit(struct boot_guard_io *);
            int boot_last_os_is_valid_id(boot_guard_u8);
            int boot_last_os_decode(UINT8 *, boot_guard_u8 *, boot_guard_u32 *);
            int boot_last_os_encode(boot_guard_u8, boot_guard_u32, UINT8 *);
            #include "ErhaiGuardStore.h"
        """
        with tempfile.TemporaryDirectory() as td:
            for version in ("v1.0.0-elden", "v1.1.0-elden"):
                with self.subTest(version=version):
                    patch = (REPO_ROOT / "patches" / version / "08-build-tools-and-signing.patch").read_text()
                    section = patch.split("+++ b/firmware/boot-manager/ErhaiGuardStore.h\n", 1)[1].split("diff --git", 1)[0]
                    additions = "\n".join(line[1:] for line in section.splitlines() if line.startswith("+"))
                    self.assertIn("ErhaiLastOsRead(", additions)
                    self.assertIn("ErhaiLastOsWrite(", additions)
                    (Path(td) / "ErhaiGuardStore.h").write_text(additions + "\n")
                    result = subprocess.run(
                        ["clang", "-x", "c", "-std=c11", "-Wall", "-Werror", "-fsyntax-only", "-"],
                        input=loader, cwd=td, text=True, capture_output=True,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)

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

    def test_factory_debug_paths_are_blocked_across_read_boundaries(self) -> None:
        home = b"/" + b"Users/" + b"sample-build-account/"
        for executable, tail in (("EldenKeyboard", b"libtinyasr.a(std.o)"),
                                 ("elden-kbd-worker", b"libtinyasr.a(std.o)"),
                                 ("elden-voice-input", b"libtinyasr.a(std.o)"),
                                 ("elden-init", b"provision/main.go")):
            with self.subTest(executable=executable):
                data = b"\x00" * ((1 << 20) - 4) + home + tail + b"\x00"
                issues = []
                PREBUILT._scan_stream_for_host_paths("userland", executable, io.BytesIO(data), issues)
                self.assertEqual(len(issues), 1)
                self.assertIn(executable, issues[0])
                self.assertNotIn("sample-build-account", issues[0])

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
            (out / "elden-release/UniXNU.efi").write_bytes(_fake_unixnu_efi(0xC2000000, 1904, 3040))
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

    def test_pitfall75_rejects_oneplus_3392x2400_uefi_fd_and_unixnu(self) -> None:
        # 1. OnePlus erhai 3392x2400 SimpleFbDxe inside erhai-esp.fd must be blocked
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            (out / "elden-release/elden-esp-v0.14.0.fd").write_bytes(_fake_uefi_fd(3392, 2400))
            with self.assertRaisesRegex(ValueError, "Pitfall #75"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)

        # 2. OnePlus erhai 3392x2400 DarwinLoader inside UniXNU.efi must be blocked
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            (out / "UniXNU.efi").write_bytes(_fake_unixnu_efi(0xC2000000, 3392, 2400))
            with self.assertRaisesRegex(ValueError, "Pitfall #75"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)

    def test_pitfall85_rejects_unixnu_without_android_sdam2_action(self) -> None:
        """Pitfall #85 (Issue #16): UniXNU.efi missing Android SDAM2 write/read-back or EfiResetCold(0) must be blocked."""
        # 1. Prebuilt pack gate rejects UniXNU.efi with DCE'd Android SDAM2 path (e.g. ERHAI_SDAM_PPID=0)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            (out / "UniXNU.efi").write_bytes(_fake_unixnu_efi(0xC2000000, 1904, 3040, with_android_sdam=False))
            with self.assertRaisesRegex(ValueError, "Pitfall #85"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)

        # 2. Prebuilt pack gate & verify_release.py reject EfiResetShutdown(2) instead of EfiResetCold(0)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            bad_rst = _fake_unixnu_efi(0xC2000000, 1904, 3040, with_android_sdam=True, reset_type=2)
            (out / "UniXNU.efi").write_bytes(bad_rst)
            with self.assertRaisesRegex(ValueError, "EfiResetCold"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)
            v_errs, _ = VERIFY.check_unixnu_efi(out / "UniXNU.efi")
            self.assertTrue(any("EfiResetCold" in e for e in v_errs), v_errs)

        # 3. Clean UniXNU.efi with SDAM2 + EfiResetCold(0) passes both gates
        with tempfile.TemporaryDirectory() as td:
            p_ok = Path(td) / "UniXNU.efi"
            p_ok.write_bytes(_fake_unixnu_efi(0xC2000000, 1904, 3040, with_android_sdam=True, reset_type=0))
            v_ok, meta = VERIFY.check_unixnu_efi(p_ok)
            self.assertEqual(v_ok, [], v_ok)
            self.assertTrue(meta["passed"])
            self.assertTrue(meta["has_cold_reset"])

        # 3. boot_a carrying a 3392x2400 UEFI FD must be blocked by BOTH elden-sign-boot.py and verify_release.py
        sign_mod = _load("elden_sign_boot_p75", "scripts/elden-sign-boot.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            shim = b"UEFI SHIM armed\x00" + struct.pack("<QI", 0xC2000000, 0x200000) + b"\x00" * 36
            bad_kernel = shim + _fake_uefi_fd(3392, 2400)
            hdr = bytearray(4096)
            struct.pack_into("<8sIIII16sI", hdr, 0, b"ANDROID!", len(bad_kernel), 0, 0, 1584, b"\x00" * 16, 4)
            bad_boot_p = root / "bad_boot_a.img"
            bad_boot_p.write_bytes((bytes(hdr) + bad_kernel).ljust(100_663_296, b"\x00"))
            sign_issues = sign_mod.check_elden_boot_shim_payload(bad_boot_p.read_bytes())
            self.assertTrue(any(i["code"] == "erhai_uefi_framebuffer_3392x2400" for i in sign_issues), sign_issues)
            vr_errs, _ = VERIFY.check_boot_a_avb(bad_boot_p, self.cfg, unlocked_bl=True)
            self.assertTrue(any("Pitfall #75" in e for e in vr_errs), vr_errs)

            good_kernel = shim + _fake_uefi_fd(1904, 3040)
            hdr2 = bytearray(4096)
            struct.pack_into("<8sIIII16sI", hdr2, 0, b"ANDROID!", len(good_kernel), 0, 0, 1584, b"\x00" * 16, 4)
            good_boot_p = root / "good_boot_a.img"
            good_boot_p.write_bytes((bytes(hdr2) + good_kernel).ljust(100_663_296, b"\x00"))
            self.assertEqual(sign_mod.check_elden_boot_shim_payload(good_boot_p.read_bytes()), [])
            vr_ok, _ = VERIFY.check_boot_a_avb(good_boot_p, self.cfg, unlocked_bl=True)
            self.assertEqual(vr_ok, [], vr_ok)

    def test_multi_version_zap_and_vpu_prebuilt_gate_rejects_stale_and_oneplus(self) -> None:
        # 1. Stale VendorFirmware.o carrying only .096 ZAP (missing .063 alt) must be blocked
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            only_096_zap = b"VENDORFW" + bytes.fromhex(self.cfg["firmware"]["zap_mbn_sha256"])
            (out / "native-kexts/Sm8750Gpu/VendorFirmware.o").write_bytes(only_096_zap)
            (out / "native-kexts/Sm8750Gpu/coalesced/VendorFirmware.o").write_bytes(only_096_zap)
            with self.assertRaisesRegex(ValueError, "gen80000_zap.mbn SHA-256"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)

        # 2. Stale Sm8750Video.o carrying only .096 VPU35 (missing .063 alt) must be blocked
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            only_096_vpu = b"SM8750VIDEO" + bytes.fromhex(self.cfg["firmware"]["vpu35_mbn_sha256"])
            (out / "native-kexts/Sm8750Video/Sm8750Video.o").write_bytes(only_096_vpu)
            with self.assertRaisesRegex(ValueError, "vpu35_4v.mbn SHA-256"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)

        # 3. Banned OnePlus ZAP digest in VendorFirmware.o must be blocked
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            vf = out / "native-kexts/Sm8750Gpu/VendorFirmware.o"
            vf.write_bytes(vf.read_bytes() + bytes.fromhex(self.cfg["firmware"]["oplus_zap_sha256_banned"]))
            with self.assertRaisesRegex(ValueError, "BANNED OnePlus gen80000_zap.mbn"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)

    def test_pitfall76_nt36536_dynamic_header_and_multi_zuxos_touch_guards(self) -> None:
        # 1. Stale Nt36536.o missing .073 alt digest or embedding hardcoded .096 ILM CRC 0xc9bbe411 must be blocked
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            (out / "native-kexts/ErhaiTouch/Nt36536.o").write_bytes(
                b"NT36536" + bytes.fromhex(self.cfg["firmware"]["touch_fw_sha256"]) + struct.pack("<I", 0xC9BBE411)
            )
            with self.assertRaisesRegex(ValueError, "Pitfall #76"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)

        # 2. Raw banned OnePlus touch SHA-256 in Nt36536.o must be blocked
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo, out = _make_clean_synthetic_out(root, self.cfg, self.profile)
            nt = out / "native-kexts/ErhaiTouch/Nt36536.o"
            nt.write_bytes(nt.read_bytes() + bytes.fromhex(self.cfg["firmware"]["oplus_touch_fw_sha256_banned"]))
            with self.assertRaisesRegex(ValueError, "BANNED OnePlus touch"):
                PREBUILT.pack_prebuilt(repo=repo, out=out, dist=root / "dist", cfg=self.cfg, profile_name=self.profile)

        # 3. Patch invariant check passes on real patches/v0.17.0-elden and rejects hardcoded 0xc9bbe411 regression
        patch_all = VERIFY.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        self.assertEqual(VERIFY.check_touch_dynamic_fw_header_patch(patch_all), [])
        bad_nt = patch_all.replace("nt36536_parse_fw_parts(", "hardcoded_0xc9bbe411(")
        self.assertTrue(VERIFY.check_touch_dynamic_fw_header_patch(bad_nt))

        # 4. Unlisted Lenovo ZUXOS touch FW with valid NT36536 header passes check_firmware_pins & assembler,
        #    while truncated/corrupt Novatek header is rejected
        def _synth_nt36536_fw(ilm_sz: int, ilm_crc: int, dlm_sz: int, dlm_crc: int, total: int = 253952) -> bytes:
            buf = bytearray(total)
            struct.pack_into("<8I", buf, 0x000, 0x250, 0, ilm_sz - 1, 0x22000, 0x100000, dlm_sz - 1, ilm_crc, dlm_crc)
            info1 = 0x100000 + dlm_sz
            struct.pack_into("<3I", buf, 0x0F0, info1, 0xFF, 0)
            buf[0x100:0x120] = buf[0x000:0x020]
            struct.pack_into("<3I", buf, 0x1F0, info1 + 0x100, 0xFF, 0x100)
            return bytes(buf)

        cfp = _load("check_fw_pins_p76", "scripts/check_firmware_pins.py")
        with tempfile.TemporaryDirectory() as td:
            p_ok = Path(td) / "good_future_zuxos.bin"
            p_ok.write_bytes(_synth_nt36536_fw(0x1F0A8, 0xB4FDADF3, 0x158C0, 0x2D408D74))
            ok, msg = cfp._verify_unlisted_novatek_touch_fw(p_ok)
            self.assertTrue(ok, msg)
            ok2, msg2 = ASSEMBLER._verify_novatek_touch_fw_header(p_ok)
            self.assertTrue(ok2, msg2)

            p_bad = Path(td) / "corrupt_touch.bin"
            bad_bytes = bytearray(_synth_nt36536_fw(0x1F0A8, 0xB4FDADF3, 0x158C0, 0x2D408D74))
            bad_bytes[0x118] ^= 0x01  # break redundant backup header copy
            p_bad.write_bytes(bytes(bad_bytes))
            ok_b, _ = cfp._verify_unlisted_novatek_touch_fw(p_bad)
            self.assertFalse(ok_b)
            ok_b2, _ = ASSEMBLER._verify_novatek_touch_fw_header(p_bad)
            self.assertFalse(ok_b2)


class TestMacOSAssemblerAndRuntimeAcfGuards(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = tomllib.loads(CFG_PATH.read_text())

    def test_compute_boot_args_active_profile(self) -> None:
        boot_args, mods, allow_aw, hidpi_portrait = ASSEMBLER.compute_boot_args(
            self.cfg, "gpu_touch_wifi_usb_v017_dpuflip"
        )
        self.assertTrue(allow_aw)
        self.assertTrue(hidpi_portrait)
        self.assertIn("ErhaiAudio", mods)
        self.assertNotIn("ErhaiPump", mods)
        self.assertIn("elden-audio=2", boot_args)
        self.assertIn("native-ufs-root=1", boot_args)
        for option in ("sm8750-bt=1", "bt_pcie_srs=2", "bt-transport-override=3"):
            key = option.split("=")[0]
            self.assertEqual([arg for arg in boot_args.split() if arg.startswith(key + "=")], [option])

    def test_locate_firmware_rejects_banned_oneplus_and_missing(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            fw_dir = Path(td) / "fw"
            up = Path(td) / "up"
            fw_dir.mkdir()
            up.mkdir()
            # Wrong/missing files fail cleanly
            with self.assertRaisesRegex(ValueError, "Missing firmware file"):
                ASSEMBLER.locate_and_verify_firmware(fw_dir, up, self.cfg)

    def test_locate_firmware_accepts_registered_alt_zap_and_vpu(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            fw_dir = Path(td) / "fw"
            up = Path(td) / "up"
            fw_dir.mkdir()
            up.mkdir()
            cfg = {"firmware": dict(self.cfg["firmware"])}
            # Synthesize all 13 firmware files with exact matching hashes, placing ZAP & VPU35 in *_alt_sha256
            for sha_key, fname, _proj_rel, size_key, alt_key in ASSEMBLER.TEN_FIRMWARE_SPECS:
                payload = f"synth-{fname}".encode()
                p = fw_dir / fname
                p.write_bytes(payload)
                h = hashlib.sha256(payload).hexdigest()
                if size_key:
                    cfg["firmware"][size_key] = len(payload)
                if alt_key:
                    cfg["firmware"][sha_key] = "0" * 64
                    cfg["firmware"][alt_key] = [h]
                else:
                    cfg["firmware"][sha_key] = h
            for fname, key in (
                ("gen80000_sqe.fw", "sqe_fw_sha256"),
                ("gen80000_aqe.fw", "aqe_fw_sha256"),
                ("gen80000_gmu.bin", "gmu_bin_sha256"),
            ):
                payload = f"synth-{fname}".encode()
                (fw_dir / fname).write_bytes(payload)
                cfg["firmware"][key] = hashlib.sha256(payload).hexdigest()

            verified = ASSEMBLER.locate_and_verify_firmware(fw_dir, up, cfg)
            self.assertEqual(len(verified), 13)
            self.assertIn("Library/Firmware/Adreno830/gen80000_zap.mbn", verified)
            self.assertIn("Library/Firmware/Sm8750Video-elden/vpu35_4v.mbn", verified)

            # Replacing ZAP with a banned OnePlus hash must be rejected
            cfg["firmware"]["oplus_zap_sha256_banned"] = cfg["firmware"]["zap_mbn_alt_sha256"][0]
            with self.assertRaisesRegex(ValueError, "BANNED OnePlus firmware"):
                ASSEMBLER.locate_and_verify_firmware(fw_dir, up, cfg)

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
        patch_dir = REPO_ROOT / "patches/v0.17.0-elden"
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

    def test_pitfall77_rejects_truncated_fd_bytes_esp_shim_and_boot_a(self) -> None:
        """Pitfall #77: reject esp-shim.bin / boot_a compiled with FD_BYTES=4096 (0x3420 -> Stage 2A CrashDump)."""
        sign_mod = _load("elden_sign_boot_p77", "scripts/elden-sign-boot.py")

        def _make_shim(image_bytes: int, shim_len: int = 9264) -> bytes:
            buf = bytearray(shim_len)
            struct.pack_into("<I", buf, 0, 0x14000010)
            struct.pack_into("<Q", buf, 16, image_bytes)
            struct.pack_into("<Q", buf, 24, 8)
            buf[56:60] = b"ARM\x64"
            buf[952:960] = struct.pack("<Q", 0xC2000000)
            buf[960:964] = struct.pack("<I", 0x200000)
            buf[1024 : 1024 + len(b"UEFI SHIM armed")] = b"UEFI SHIM armed"
            return bytes(buf)

        fd_len = 2_785_280
        bad_shim = _make_shim(9248 + 4096, shim_len=9248)
        good_shim = _make_shim(9264 + fd_len, shim_len=9264)

        # 1. elden-pack-prebuilt._verify_elden_esp_shim blocks truncated FD_BYTES=4096 both standalone and with fd_bytes
        v_bad_standalone: list[str] = []
        PREBUILT._verify_elden_esp_shim(bad_shim, v_bad_standalone)
        self.assertTrue(any("Pitfall #77" in v and "4096" in v for v in v_bad_standalone), v_bad_standalone)

        v_bad_pair: list[str] = []
        PREBUILT._verify_elden_esp_shim(bad_shim, v_bad_pair, fd_bytes=fd_len)
        self.assertTrue(any("Pitfall #77" in v for v in v_bad_pair), v_bad_pair)

        v_good: list[str] = []
        PREBUILT._verify_elden_esp_shim(good_shim, v_good, fd_bytes=fd_len)
        self.assertEqual(v_good, [])

        # Mismatch against a different FD size is also caught
        v_mismatch: list[str] = []
        PREBUILT._verify_elden_esp_shim(good_shim, v_mismatch, fd_bytes=fd_len + 4096)
        self.assertTrue(any("Pitfall #77" in v for v in v_mismatch), v_mismatch)

        # 2. elden-sign-boot.check_elden_boot_shim_payload and verify_release.check_boot_a_avb block truncated boot_a
        fake_fd = bytearray(fd_len)
        fake_fd[40:44] = b"_FVH"

        def _make_v4_boot(shim_blob: bytes) -> bytes:
            kernel = shim_blob + bytes(fake_fd)
            hdr = bytearray(4096)
            struct.pack_into("<8s4I", hdr, 0, b"ANDROID!", len(kernel), 0, 0, 1584)
            struct.pack_into("<I", hdr, 40, 4)
            return bytes(hdr) + kernel

        bad_boot = _make_v4_boot(bad_shim)
        good_boot = _make_v4_boot(good_shim)

        bad_issues = sign_mod.check_elden_boot_shim_payload(bad_boot)
        self.assertTrue(any(i.get("code") == "shim_fd_bytes_truncated" for i in bad_issues), bad_issues)
        good_issues = sign_mod.check_elden_boot_shim_payload(good_boot)
        self.assertFalse(any(i.get("code") == "shim_fd_bytes_truncated" for i in good_issues), good_issues)

        with tempfile.TemporaryDirectory() as td:
            bad_p = Path(td) / "bad_boot_a.img"
            good_p = Path(td) / "good_boot_a.img"
            bad_p.write_bytes(bad_boot)
            good_p.write_bytes(good_boot)
            errs_bad, _ = VERIFY.check_boot_a_avb(bad_p, self.cfg, unlocked_bl=True)
            self.assertTrue(any("Pitfall #77" in e for e in errs_bad), errs_bad)
            errs_good, _ = VERIFY.check_boot_a_avb(good_p, self.cfg, unlocked_bl=True)
            self.assertFalse(any("Pitfall #77" in e for e in errs_good), errs_good)

    def test_collect_seed_originals_matches_upstream_seed_settings(self) -> None:
        """Regression: collect_seed_originals must not reference nonexistent seed_mod.SETUP and must walk USERS/."""
        from types import SimpleNamespace

        fake_seed = SimpleNamespace(
            USERS="private/var/db/dslocal/nodes/Default/users",
            STAFF="private/var/db/dslocal/nodes/Default/groups/staff.plist",
            ADMIN="private/var/db/dslocal/nodes/Default/groups/admin.plist",
            LOGIN="Library/Preferences/com.apple.loginwindow.plist",
            DISABLED="private/var/db/com.apple.xpc.launchd/disabled.plist",
            GLOBAL="Library/Preferences/.GlobalPreferences.plist",
            TEMPLATE="Library/User Template",
        )
        with tempfile.TemporaryDirectory() as td:
            tmpl_root = Path(td)
            files = {
                f"{fake_seed.USERS}/root.plist": b"root-plist",
                f"{fake_seed.USERS}/_windowserver.plist": b"ws-plist",
                fake_seed.STAFF: b"staff-plist",
                fake_seed.ADMIN: b"admin-plist",
                fake_seed.LOGIN: b"login-plist",
                fake_seed.DISABLED: b"disabled-plist",
                fake_seed.GLOBAL: b"global-plist",
                f"{fake_seed.TEMPLATE}/English.lproj/{fake_seed.GLOBAL}": b"en-global",
                f"{fake_seed.TEMPLATE}/zh_CN.lproj/{fake_seed.GLOBAL}": b"zh-global",
            }
            for rel, blob in files.items():
                p = tmpl_root / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(blob)

            got = ASSEMBLER.collect_seed_originals(tmpl_root, fake_seed)
            self.assertEqual(got, files)

            fake_seed.SETUP = "Library/Preferences/com.apple.SetupAssistant.plist"
            files[fake_seed.SETUP] = b"setup-plist"
            (tmpl_root / fake_seed.SETUP).write_bytes(files[fake_seed.SETUP])
            self.assertEqual(ASSEMBLER.collect_seed_originals(tmpl_root, fake_seed), files)


if __name__ == "__main__":
    unittest.main()
