#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit tests for elden_config.toml, verify_release.py safety gates, and repo compliance."""
from __future__ import annotations

import copy
import importlib.util
import re
import tempfile
import tomllib
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
CONFIG_PATH = REPO_ROOT / "config/elden_config.toml"
VERIFY_PATH = REPO_ROOT / "scripts/verify_release.py"

spec = importlib.util.spec_from_file_location("verify_release", VERIFY_PATH)
assert spec and spec.loader
vr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vr)


def build_synthetic_boot_bin(
    cfg: dict,
    profile_name: str = "gpu_touch_wifi_usb_safe",
    *,
    extra_blobs: list[bytes] | None = None,
    boot_args_override: str | None = None,
) -> bytes:
    prof = cfg["profiles"][profile_name]
    fw = cfg["firmware"]
    parts: list[bytes] = [b"\x00" * 64]

    for bid in prof["required_bundle_ids"]:
        parts.append(bid.encode("ascii") + b"\x00")

    if boot_args_override is not None:
        args_str = boot_args_override
    else:
        args = (
            ["-v"]
            + list(cfg["modules"]["required_boot_args"])
            + list(prof.get("extra_boot_args", []))
            + ["erhai-boot-guard=300"]
        )
        args_str = " ".join(args)
    parts.append(args_str.encode("ascii") + b"\x00")

    if prof.get("require_lenovo_zap"):
        parts.append(bytes.fromhex(fw["zap_mbn_sha256"]))
        parts.append(fw["zap_cert_marker"].encode("ascii") + b"\x00")
    if prof.get("require_touch_fw"):
        parts.append(bytes.fromhex(fw["touch_fw_sha256"]))
        parts.append(fw["touch_fw_name"].encode("ascii") + b"\x00")
    if prof.get("require_lenovo_wifi"):
        for k in (
            "wifi_amss_sha256",
            "wifi_phy_ucode_sha256",
            "wifi_aux_ucode_sha256",
            "wifi_bdwlan_sha256",
            "wifi_regdb_sha256",
            "wifi_qdss_sha256",
        ):
            parts.append(bytes.fromhex(fw[k]))
    if prof.get("require_lenovo_video"):
        parts.append(bytes.fromhex(fw["vpu35_mbn_sha256"]))
        parts.append(fw["vpu35_mbn_name"].encode("ascii") + b"\x00")
    if prof.get("require_elden_aw88461"):
        if "v017" in profile_name:
            parts.append(b"EldenAw88461: stereo running, hagc=rms\x00")
        else:
            parts.append(b"EldenAw88461: stereo AW88461\x00")
        parts.append(bytes.fromhex(fw["aw88461_acf_sha256"]))
    if "elden-charge-ctrl=1" in args_str.split():
        parts.append(b"EldenChargeLimit: enabled\x00")
    if "elden-dp=1" in args_str.split():
        parts.append(b"EldenDpFsa4480: started\x00")
    if "elden-haptics=1" in args_str.split():
        parts.append(b"EldenHaptics: dual AW86937\x00")
    if "elden-pen=1" in args_str.split():
        parts.append(b"EldenPen: Lenovo AP501U SPI HID\x00")
    if "elden-cam-probe=1" in args_str.split():
        parts.append(b"EldenCameraC0: WL2868C @0x2f\x00")
    tokens = set(args_str.split())
    if "elden-cam=1" in tokens or "org.erhai.driver.Sm8750Camera" in prof["required_bundle_ids"]:
        parts.append(b"EldenCameraGC08A8: front GC08A8\x00")
    if "elden-cam-c2=1" in tokens:
        parts.append(b"EldenCamC2: DMA\x00")
    if "elden-cam-af=1" in tokens:
        parts.append(b"EldenCameraGT9764: VCM AF\x00")
    if "sm8750-torch=2" in tokens or "org.erhai.driver.Sm8750Torch" in prof["required_bundle_ids"]:
        parts.append(b"EldenTorch: TB322FC 2ch 0x09 500mA\x00")
    if "elden-sdhc=1" in tokens or "elden-sdhc=2" in tokens:
        parts.append(b"EldenSdhc: SDCC2\x00")
    if "native-ufs-wb=1" in tokens:
        parts.append(b"NativeUfs: wb enabled\x00UfsWbResumeChecks\x00")
    if "elden-touch-dma=1" in tokens:
        parts.append(b"geni-se4-dma\x00TouchDmaSurvey\x00")

    for b in extra_blobs or []:
        parts.append(b)
    return b"".join(parts)


class TestEldenSafetyGates(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = tomllib.loads(CONFIG_PATH.read_text())

    def test_elden_double_tap_gate(self) -> None:
        cfg = self.cfg
        profile = "gpu_touch_wifi_usb_safe"
        gate = cfg["optional_boot_args"]["elden-double-tap"]
        self.assertEqual(gate["default"], 0)
        markers = [s.encode() for s in gate["required_markers"]]
        base = ["-v", *cfg["modules"]["required_boot_args"],
                *cfg["profiles"][profile]["extra_boot_args"], "erhai-boot-guard=300"]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "BOOT.BIN"
            for arg, blobs, valid in [
                ("", [], True), ("=0", [], True), ("=1", markers, True),
                ("=1", markers[:-1], False), ("=2", markers, False),
                ("=1 elden-double-tap=0", markers, False),
            ]:
                with self.subTest(arg=arg, valid=valid):
                    args = " ".join(base + (["elden-double-tap" + arg] if arg else []))
                    path.write_bytes(build_synthetic_boot_bin(
                        cfg, profile, extra_blobs=blobs, boot_args_override=args))
                    errors, _, _ = vr.check_boot_bin(path, cfg, profile)
                    self.assertEqual(not any("elden-double-tap" in e for e in errors), valid, errors)

    def test_profiles_contain_zero_banned_modules(self) -> None:
        banned = set(self.cfg["modules"]["banned_module_names"])
        for pname, prof in self.cfg["profiles"].items():
            overlap = banned.intersection(prof["modules"])
            self.assertEqual(overlap, set(), f"Profile {pname} contains banned modules: {overlap}")

    def test_all_sha256_pins_are_valid_64_hex(self) -> None:
        for section in ("avb_redlines", "firmware"):
            for key, val in self.cfg[section].items():
                if "sha256" in key:
                    if isinstance(val, list):
                        self.assertTrue(val, f"{section}.{key} list must not be empty")
                        for idx, item in enumerate(val):
                            self.assertIsInstance(item, str)
                            self.assertEqual(len(item), 64, f"{section}.{key}[{idx}] length {len(item)} != 64")
                            bytes.fromhex(item)
                    else:
                        self.assertIsInstance(val, str)
                        self.assertEqual(len(val), 64, f"{section}.{key} length {len(val)} != 64")
                        bytes.fromhex(val)

    def test_cdsp_tensor_shell_pin(self) -> None:
        fw = self.cfg["firmware"]
        pin = bytes.fromhex(fw["cdsp_user_shell_sha256"])
        self.assertEqual(vr.check_cdsp_shell_pin(b"ordinary build", {}), [])
        for marker in (b"libelden_mix_skel.so", b"verified local V79 factory shell"):
            self.assertEqual(vr.check_cdsp_shell_pin(marker+pin, fw), [])
            self.assertEqual(vr.check_cdsp_shell_pin(marker+pin, {}), [])
            self.assertTrue(vr.check_cdsp_shell_pin(marker+pin[:-1], fw))
            wrong = dict(fw, cdsp_user_shell_sha256="00"*32)
            self.assertTrue(vr.check_cdsp_shell_pin(marker+pin, wrong))

    def test_qdl_xml_templates_pass(self) -> None:
        errs, progs = vr.check_qdl_xml(REPO_ROOT / "templates/qdl/flash_esp.xml", self.cfg, allow_boot_a=False)
        self.assertEqual(errs, [])
        self.assertEqual([p["label"] for p in progs], ["macos_esp", "macos_nvram"])

        # Full template targets boot_a -> blocked without allow_boot_a, passes with allow_boot_a
        errs_blocked, _ = vr.check_qdl_xml(REPO_ROOT / "templates/qdl/flash_stage2b_full.xml", self.cfg, allow_boot_a=False)
        self.assertTrue(any("boot_a" in e for e in errs_blocked))
        errs_ok, _ = vr.check_qdl_xml(REPO_ROOT / "templates/qdl/flash_stage2b_full.xml", self.cfg, allow_boot_a=True)
        self.assertEqual(errs_ok, [])

    def test_qdl_xml_blocks_protected_lun0_overlap(self) -> None:
        bad_xml = (
            '<?xml version="1.0" ?><data>'
            '<program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="x.img" '
            'label="macos_esp" num_partition_sectors="10" physical_partition_number="0" start_sector="100"/>'
            "</data>"
        )
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "bad.xml"
            p.write_text(bad_xml)
            errs, _ = vr.check_qdl_xml(p, self.cfg)
            self.assertTrue(any("REDLINE VIOLATION" in e for e in errs))

    def test_synthetic_boot_bin_passes_gate(self) -> None:
        blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_safe")
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, warns, info = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_safe")
            self.assertEqual(errs, [], f"Unexpected errors: {errs}")
            self.assertEqual(warns, [], f"Unexpected warnings: {warns}")
            self.assertGreater(len(info["drivers"]), 5)

    def test_dpuflip_sdhc_rw_default(self) -> None:
        for profile in ("gpu_touch_wifi_usb_s4b6b_dpuflip", "gpu_touch_wifi_usb_v017_dpuflip"):
            with self.subTest(profile=profile), tempfile.TemporaryDirectory() as td:
                blob = build_synthetic_boot_bin(
                    self.cfg, profile, extra_blobs=[b"EldenDpFsa4480:\x00sm8750-backlight\x00sm8750-touch\x00"]
                )
                p = Path(td) / "BOOT.BIN"
                p.write_bytes(blob)
                errs, _, info = vr.check_boot_bin(p, self.cfg, profile)
                self.assertEqual(errs, [])
                modes = [arg for arg in info["boot_args_tokens"] if arg.startswith("elden-sdhc=")]
                self.assertEqual(modes, ["elden-sdhc=2"])

                for mode in (b"elden-sdhc=1", b"elden-sdhc=0"):
                    p.write_bytes(blob.replace(b"elden-sdhc=2", mode))
                    self.assertEqual(vr.check_boot_bin(p, self.cfg, profile)[0], [])
                for invalid, reason in (
                    (blob.replace(b"elden-sdhc=2", b"elden-sdhc=2 elden-sdhc=1"), "duplicate elden-sdhc"),
                    (blob.replace(b"elden-sdhc=2", b"elden-sdhc=3"), "unsupported elden-sdhc=3"),
                    (blob.replace(b"EldenSdhc:", b"NoSdhc:"), "elden-sdhc=2 requires 'EldenSdhc:'"),
                ):
                    p.write_bytes(invalid)
                    errs, _, _ = vr.check_boot_bin(p, self.cfg, profile)
                    self.assertTrue(any(reason in e for e in errs), errs)

    def test_blocks_banned_hardware_hazard_module(self) -> None:
        blob = build_synthetic_boot_bin(
            self.cfg, "gpu_touch_wifi_usb_safe", extra_blobs=[b"org.erhai.driver.ErhaiPump\x00"]
        )
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_safe")
            self.assertTrue(any("BANNED module" in e for e in errs))

    def test_blocks_builtin_zero_with_touch(self) -> None:
        args = (
            "-v sheng-smp=1 pstore-console=0xc2000000 pstore-console-size=0x200000 "
            "native-ufs-root=1 native-gop-display-builtin=0 sm8750-rtc=1 sm8750-rtc-sdam-offset=0xb0 "
            "erhai-boot-guard=300 erhai-boot-guard-exec=WindowServer erhai-reset-to=normal "
            + " ".join(self.cfg["profiles"]["gpu_touch_wifi_usb_safe"]["extra_boot_args"])
        )
        blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_safe", boot_args_override=args)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_safe")
            self.assertTrue(any("native-gop-display-builtin=0" in e for e in errs))

    def test_blocks_usb_repeater_bit1(self) -> None:
        extra = [
            "sm8750-usb-cold-steps=0x17" if t.startswith("sm8750-usb-cold-steps=") else t
            for t in self.cfg["profiles"]["gpu_touch_wifi_usb_safe"]["extra_boot_args"]
        ]
        args = (
            "-v "
            + " ".join(self.cfg["modules"]["required_boot_args"])
            + " "
            + " ".join(extra)
            + " erhai-boot-guard=300"
        )
        blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_safe", boot_args_override=args)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_safe")
            self.assertTrue(any("kStepRepeater" in e for e in errs))

    def test_blocks_leaked_oneplus_firmware(self) -> None:
        oplus_amss = bytes.fromhex(self.cfg["firmware"]["oplus_amss_sha256_banned"])
        blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_safe", extra_blobs=[oplus_amss])
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_safe")
            self.assertTrue(any("BANNED OnePlus Wi-Fi" in e for e in errs))

    def test_repo_contains_no_forbidden_binaries(self) -> None:
        forbidden_exts = {".img", ".sparse", ".dmg", ".bin", ".mbn", ".elf", ".fw", ".fat", ".pem", ".key"}
        allowed_public_pem = Path("keys/aosp_testkey_rsa4096.pem")
        found_allowed_pem = False
        for path in REPO_ROOT.rglob("*"):
            if ".git" in path.parts or not path.is_file():
                continue
            rel = path.relative_to(REPO_ROOT)
            # Skip gitignored local build outputs (.build/ and tools/*/build/)
            if rel.parts and (
                rel.parts[0] == ".build"
                or (len(rel.parts) >= 3 and rel.parts[0] == "tools" and rel.parts[2] == "build")
            ):
                continue
            if rel == allowed_public_pem:
                found_allowed_pem = True
                # Cryptographically enforce that the ONLY allowed .pem is the exact public AOSP testkey
                import elden as wiz  # noqa: E402
                self.assertTrue(
                    wiz.verify_aosp_testkey_pem(path.read_bytes()),
                    f"{rel} failed public AOSP testkey RSA-4096 SHA-1 verification ({wiz.AOSP_TESTKEY_PUB_SHA1})",
                )
                continue
            self.assertNotIn(
                path.suffix.lower(),
                forbidden_exts,
                f"Forbidden binary file present in repository: {rel}",
            )
        self.assertTrue(
            found_allowed_pem,
            f"Expected bundled public AOSP testkey at {allowed_public_pem}",
        )

    def test_p3_safe_profile_passes_gate(self) -> None:
        blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, _, info = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertEqual(errs, [], f"Unexpected P3 errors: {errs}")
            self.assertIn("org.erhai.driver.ErhaiPower", info["drivers"])
            self.assertIn("org.erhai.driver.ErhaiButtons", info["drivers"])

    def test_pa_safe_and_pa_land_safe_profiles_pass_gate(self) -> None:
        for pname in ("gpu_touch_wifi_usb_s4b6b_dpuflip", "gpu_touch_wifi_usb_s4b6b_audio"):
            blob = build_synthetic_boot_bin(self.cfg, pname)
            with tempfile.TemporaryDirectory() as td:
                p = Path(td) / "BOOT.BIN"
                p.write_bytes(blob)
                errs, _, info = vr.check_boot_bin(p, self.cfg, pname)
                self.assertEqual(errs, [], f"Unexpected errors for {pname}: {errs}")
                self.assertIn("org.erhai.driver.Sm8750Bluetooth", info["drivers"])
                self.assertIn("org.erhai.driver.Backlight", info["drivers"])

    def test_blocks_unpaired_native_display_or_touch_fixed_rotate(self) -> None:
        """Pitfall #15: native-gop-display-rotate=90 and erhai-touch-fixed-rotate=90 must be paired in lockstep."""
        base_args = (
            ["-v"]
            + list(self.cfg["modules"]["required_boot_args"])
            + list(self.cfg["profiles"]["gpu_touch_wifi_usb_safe"]["extra_boot_args"])
            + ["erhai-boot-guard=300"]
        )
        for lone_arg in ("native-gop-display-rotate=90", "erhai-touch-fixed-rotate=90"):
            blob = build_synthetic_boot_bin(
                self.cfg,
                "gpu_touch_wifi_usb_safe",
                boot_args_override=" ".join(base_args + [lone_arg]),
            )
            with tempfile.TemporaryDirectory() as td:
                p = Path(td) / "BOOT.BIN"
                p.write_bytes(blob)
                errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_safe")
                self.assertTrue(
                    any("paired in lockstep" in e for e in errs),
                    f"Expected lockstep error for unpaired {lone_arg}, got: {errs}",
                )

    def test_blocks_unsupported_rotate_boot_arg_values(self) -> None:
        base_args = (
            ["-v"]
            + list(self.cfg["modules"]["required_boot_args"])
            + list(self.cfg["profiles"]["gpu_touch_wifi_usb_safe"]["extra_boot_args"])
            + ["erhai-boot-guard=300", "native-gop-display-rotate=180", "erhai-touch-fixed-rotate=180"]
        )
        blob = build_synthetic_boot_bin(
            self.cfg,
            "gpu_touch_wifi_usb_safe",
            boot_args_override=" ".join(base_args),
        )
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_safe")
            self.assertTrue(any("unsupported native-gop-display-rotate=180" in e for e in errs))
            self.assertTrue(any("unsupported erhai-touch-fixed-rotate=180" in e for e in errs))

    def test_adt_split_boot_args_merging(self) -> None:
        # Simulate boot-build-kc.py splitting boot-args > 896 B into CommandLine + ADT /chosen/erhai-boot-args
        prof = self.cfg["profiles"]["gpu_touch_wifi_usb_safe"]
        all_args = (
            ["-v"]
            + list(self.cfg["modules"]["required_boot_args"])
            + list(prof["extra_boot_args"])
            + ["erhai-boot-guard=300"]
        )
        head_str = " ".join(all_args[:-3])
        tail_str = " ".join(all_args[-3:]) + "\x00"
        adt_prop = (
            b"erhai-boot-args"
            + b"\x00" * (32 - len("erhai-boot-args"))
            + len(tail_str).to_bytes(4, "little")
            + tail_str.encode("ascii")
        )
        blob = build_synthetic_boot_bin(
            self.cfg,
            "gpu_touch_wifi_usb_safe",
            boot_args_override=head_str,
            extra_blobs=[adt_prop],
        )
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, _, info = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_safe")
            self.assertEqual(errs, [], f"ADT split boot-args failed: {errs}")
            self.assertIn("erhai-boot-guard=300", info["boot_args"])


class TestEldenPatchRegressionInvariants(unittest.TestCase):
    """Static regression tests encoding real-hardware pitfalls so they can never silently recur."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = tomllib.loads(CONFIG_PATH.read_text())
        cls.patch_text = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")

    def _file_section(self, rel_path: str) -> str:
        marker = f"diff --git a/{rel_path} b/{rel_path}\n"
        idx = self.patch_text.find(marker)
        self.assertNotEqual(idx, -1, f"Missing expected patch section for {rel_path}")
        nxt = self.patch_text.find("\ndiff --git ", idx + len(marker))
        return self.patch_text[idx:] if nxt == -1 else self.patch_text[idx:nxt]

    def test_nt36536_never_double_rotates_finger_touch(self) -> None:
        """Pitfall: macOS BackBoard already rotates native direct-touch via displayUUID.
        Calling pat_rotate() in ErhaiTouchHID::processContacts() causes a 180-deg double rotation!"""
        sec = self._file_section("drivers/board/erhai/touch/Nt36536.cpp")
        added_lines = [l[1:] for l in sec.splitlines() if l.startswith("+") and not l.startswith("+++")]
        code_added = [l for l in added_lines if not l.lstrip().startswith("//")]
        for bad in ("pat_rotate(", "pat_latch("):
            offending = [l for l in code_added if bad in l]
            self.assertEqual(
                offending,
                [],
                f"Nt36536.cpp must NOT call {bad} on finger contacts (BackBoard rotates via displayUUID): {offending}",
            )
        self.assertTrue(
            any("nativeUpdate(nativeRouter, nc, outCount, width, height, no)" in l for l in code_added),
            "Nt36536.cpp must pass (width, height) directly to nativeUpdate() for elden portrait panel",
        )

    def test_gop_shot_dimensions_match_elden_panel(self) -> None:
        """Pitfall #10: Hardcoded OnePlus 3392x2400 dimensions in GopShot.h / gop.toml cause ENXIO ('no readable scanout')."""
        w = self.cfg["device"]["display_width"]
        h = self.cfg["device"]["display_height"]
        gop_toml = tomllib.loads((REPO_ROOT / "boards/elden/gop.toml").read_text())
        u32 = gop_toml["arm-io"]["gop-display"]["u32"]
        self.assertEqual((u32["framebuffer-width"], u32["framebuffer-height"]), (w, h))
        sec = self._file_section("userland/gop-shot/GopShot.h")
        self.assertIn(f"+#define GOP_SHOT_WIDTH {w}u", sec)
        self.assertIn(f"+#define GOP_SHOT_HEIGHT {h}u", sec)
        self._assert_host_suites_wired("gop_shot_host")

    def test_erhai_power_readonly_guards_present(self) -> None:
        """Pitfall: Unmodified ErhaiPower writes OPLUS charger/pump properties and crashes/risks elden PMIC."""
        pwr = self._file_section("drivers/soc/power/ErhaiPower.cpp")
        bat = self._file_section("drivers/soc/power/protocol/BatteryBattmgr.c")
        self.assertIn("ELDEN_POWER_READONLY", pwr)
        self.assertIn("ELDEN_POWER_READONLY", bat)

    def test_policy_screen_off_wakes_with_sleep_disabled(self) -> None:
        """Pitfall #11: Policy.h Screen::off wake vs !in.sleepOn matrix is behaviorally enforced by policy_host."""
        self._assert_host_suites_wired("policy_host")

    def test_board_toml_adsp_size_and_swapped_buttons(self) -> None:
        """Pitfall: OnePlus ADSP 0x05080000 overflows elden adspslpi_region (0x03a80000); Vol+/Vol- are swapped."""
        bt = (REPO_ROOT / "boards/elden/board.toml").read_text()
        self.assertIn("image_size = 0x03a80000", bt)
        self.assertIn("pon_vol_down_bit = 0x40", bt)
        self.assertIn("gpio_vol_up_bit = 0x01", bt)

    def test_selfcheck_dbg3_chunks_stay_under_serial_buffer_limit(self) -> None:
        """Pitfall: Single DBG3 wrapped wire lines >= 220 chars risk USB CDC-ACM truncation; never invoke python3 on tablet."""
        import ast
        src = (REPO_ROOT / "scripts/tablet_selfcheck.py").read_text()
        tree = ast.parse(src)
        found_chunks = False
        seen_keys: set[str] = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Assign):
                for t in node.targets:
                    if isinstance(t, ast.Name) and t.id == "chunks" and isinstance(node.value, ast.List):
                        found_chunks = True
                        for elt in node.value.elts:
                            if isinstance(elt, ast.Tuple) and len(elt.elts) == 2:
                                key_node, cmd_node = elt.elts
                                key_str = key_node.value if isinstance(key_node, ast.Constant) and isinstance(key_node.value, str) else ""
                                if key_str:
                                    seen_keys.add(key_str)
                                if isinstance(cmd_node, ast.Constant) and isinstance(cmd_node.value, str):
                                    cmd_eval = cmd_node.value
                                elif isinstance(cmd_node, ast.JoinedStr):
                                    parts = [
                                        v.value if isinstance(v, ast.Constant) and isinstance(v.value, str) else "255.255.255.255"
                                        for v in cmd_node.values
                                    ]
                                    cmd_eval = "".join(parts)
                                else:
                                    continue
                                self.assertNotIn(
                                    "python3",
                                    cmd_eval,
                                    f"DBG3 chunk '{key_str}' violates AGENTS.md redline by invoking python3 on tablet: {cmd_eval}",
                                )
                                wire_line = f"echo '@@{key_str}@@'; {cmd_eval}; printf 'SC_%s_END\\n' 99999\r"
                                self.assertLess(
                                    len(wire_line),
                                    220,
                                    f"DBG3 wrapped wire line for '{key_str}' too long ({len(wire_line)} >= 220 chars): {wire_line}",
                                )
        self.assertTrue(found_chunks, "Expected chunked DBG3 commands in tablet_selfcheck.py")
        for req_key in ("THERM", "BT", "BL", "LOCK", "TOUCH_BB", "RESET", "VKBD", "VPU", "ISC", "SIP", "REFRESHD", "UNLOCK"):
            self.assertIn(req_key, seen_keys, f"tablet_selfcheck.py missing live check chunk {req_key}")

    def test_sqe_aqe_pins_match_stock_firmware_header(self) -> None:
        """Catch: elden_config.toml sqe/aqe runtime pins must stay aligned with StockFirmware.h."""
        import re
        sec = self._file_section("drivers/board/erhai/gpu/StockFirmware.h")
        for fname, key in (("gen80000_sqe.fw", "sqe_fw_sha256"), ("gen80000_aqe.fw", "aqe_fw_sha256")):
            m = re.search(rf'"{fname}",\s*\d+,\s*\{{([^}}]+)\}}', sec)
            self.assertIsNotNone(m, f"Missing {fname} entry in StockFirmware.h hunk")
            hex_str = "".join(f"{int(tok.strip(), 16):02x}" for tok in m.group(1).split(",") if tok.strip())
            self.assertEqual(
                self.cfg["firmware"][key],
                hex_str,
                f"firmware.{key} ({self.cfg['firmware'][key]}) conflicts with StockFirmware.h ({hex_str})",
            )

    def test_esp_fat_gate_matches_and_blocks_stale_boot_bin(self) -> None:
        """Catch: flash_esp.sh must verify esp.fat ::/EFI/DARWIN/BOOT.BIN matches the gated BOOT.BIN."""
        import hashlib, struct

        def make_tiny_fat32(payload: bytes) -> bytes:
            bps = 512
            spc = 1
            rsvd = 1
            nfats = 1
            fat_sz = 1
            # Layout: sector 0 = BPB, sector 1 = FAT, sector 2.. = data (cluster 2=root, 3=EFI, 4=DARWIN, 5..=BOOT.BIN)
            file_clusters = max(1, (len(payload) + bps - 1) // bps)
            total_sectors = rsvd + nfats * fat_sz + 3 + file_clusters
            img = bytearray(total_sectors * bps)
            # BPB
            img[11:17] = struct.pack("<HBHB", bps, spc, rsvd, nfats)
            img[36:40] = struct.pack("<I", fat_sz)
            img[44:48] = struct.pack("<I", 2)  # root cluster = 2
            img[510:512] = b"\x55\xaa"
            # FAT entries
            fat_off = rsvd * bps
            def set_fat(c: int, val: int) -> None:
                img[fat_off + c * 4 : fat_off + c * 4 + 4] = struct.pack("<I", val)
            set_fat(0, 0x0FFFFFF8)
            set_fat(1, 0x0FFFFFFF)
            set_fat(2, 0x0FFFFFFF)
            set_fat(3, 0x0FFFFFFF)
            set_fat(4, 0x0FFFFFFF)
            for i in range(file_clusters):
                c = 5 + i
                set_fat(c, c + 1 if i + 1 < file_clusters else 0x0FFFFFFF)
            # Data area helper
            data_off = (rsvd + nfats * fat_sz) * bps
            def put_dir(clus: int, name83: bytes, attr: int, target_clus: int, size: int) -> None:
                off = data_off + (clus - 2) * bps
                ent = bytearray(32)
                ent[0:11] = name83
                ent[11] = attr
                ent[20:22] = struct.pack("<H", (target_clus >> 16) & 0xFFFF)
                ent[26:28] = struct.pack("<H", target_clus & 0xFFFF)
                ent[28:32] = struct.pack("<I", size)
                img[off : off + 32] = ent
            put_dir(2, b"EFI        ", 0x10, 3, 0)
            put_dir(3, b"DARWIN     ", 0x10, 4, 0)
            put_dir(4, b"BOOT    BIN", 0x20, 5, len(payload))
            img[data_off + (5 - 2) * bps : data_off + (5 - 2) * bps + len(payload)] = payload
            return bytes(img)

        good_payload = b"ELDEN_BOOT_BIN_PAYLOAD_V1" * 40
        stale_payload = b"STALE_BOOT_BIN_PAYLOAD_V0" * 40
        with tempfile.TemporaryDirectory() as td:
            boot_p = Path(td) / "BOOT.BIN"
            esp_p = Path(td) / "esp.fat"
            boot_p.write_bytes(good_payload)
            good_sha = hashlib.sha256(good_payload).hexdigest()

            esp_p.write_bytes(make_tiny_fat32(good_payload))
            errs, meta = vr.check_esp_fat_boot_bin(esp_p, boot_p, good_sha)
            self.assertEqual(errs, [], f"Valid esp.fat failed: {errs}")
            self.assertTrue(meta["matches_boot_bin"])

            esp_p.write_bytes(make_tiny_fat32(stale_payload))
            errs_bad, meta_bad = vr.check_esp_fat_boot_bin(esp_p, boot_p, good_sha)
            self.assertTrue(any("STALE ESP FAT MISMATCH" in e for e in errs_bad))
            self.assertFalse(meta_bad["matches_boot_bin"])

    def test_flash_and_restore_scripts_enforce_esp_fat_and_gpt_support(self) -> None:
        flash_src = (REPO_ROOT / "scripts/flash_esp.sh").read_text()
        self.assertIn("--esp-fat", flash_src, "flash_esp.sh must pass --esp-fat to verify_release.py")
        restore_src = (REPO_ROOT / "scripts/restore_android_boot.sh").read_text()
        self.assertIn("--restore-gpt", restore_src, "restore_android_boot.sh must support --restore-gpt")
        self.assertIn("elden_restore.py", restore_src)
        restore = (REPO_ROOT / "scripts/elden_restore.py").read_text()
        self.assertIn("gpt.inspect_lun0_gpt", restore)
        self.assertIn("gpt.validate_backup_gpt", restore)

    def test_thermal_guard_blocks_erhai_118c_and_accepts_elden_85c(self) -> None:
        """Pitfall #13: 8.8-inch elden inheriting 13.2-inch erhai cpuPassive=118C triggers silent HW over-temp reset."""
        erhai_bad = (
            "constexpr Trip tsensHot{120000, 5000}, cpuPassive{118000, 8000}, gpuPassive{105000, 5000};\n"
            "constexpr Trip xoPassive0{88000, 8000}, xoPassive1{90000, 10000}, xoHot{100000, 0};\n"
        )
        errs_bad = vr.check_thermal_board_source(erhai_bad)
        self.assertTrue(any("cpuPassive=118000" in e for e in errs_bad), f"Must reject 118C cpuPassive: {errs_bad}")
        self.assertTrue(any("xoPassive0=88000" in e for e in errs_bad), f"Must reject 88C xoPassive0: {errs_bad}")

        elden_good_diff = (
            "-constexpr Trip tsensHot{120000, 5000}, cpuPassive{118000, 8000}, gpuPassive{105000, 5000};\n"
            "-constexpr Trip xoPassive0{88000, 8000}, xoPassive1{90000, 10000}, xoHot{100000, 0};\n"
            "+constexpr Trip tsensHot{120000, 5000}, cpuPassive{85000, 5000}, gpuPassive{85000, 5000};\n"
            "+constexpr Trip xoPassive0{52000, 4000}, xoPassive1{56000, 4000}, xoHot{100000, 0};\n"
        )
        self.assertEqual(vr.check_thermal_board_source(elden_good_diff), [])

    def test_compose_band_zero_alloc_guard_blocks_per_frame_194kb_iomalloc(self) -> None:
        """Pitfall #14: Per-frame IOMalloc(lineBytes * 16 / lineAlloc) triggers kernel_map lock & TLB shootdowns."""
        bad_diff = (
            "+    const uint64_t lineAlloc = fRotate90 ? (lineBytes * 16) : lineBytes;\n"
            "+    uint32_t *line = static_cast<uint32_t *>(IOMalloc(lineAlloc));\n"
        )
        errs_bad = vr.check_compose_band_zero_alloc(bad_diff)
        self.assertTrue(any("DISPLAY ALLOC REDLINE" in e for e in errs_bad), f"Must catch per-frame IOMalloc(lineAlloc): {errs_bad}")

        good_diff = (
            "-    const uint64_t lineAlloc = fRotate90 ? (lineBytes * 16) : lineBytes;\n"
            "-    uint32_t *line = static_cast<uint32_t *>(IOMalloc(lineAlloc));\n"
            "+    uint32_t *line = fWorkerRotateScratch[workerIndex];\n"
        )
        self.assertEqual(vr.check_compose_band_zero_alloc(good_diff), [])

    def test_bt_vsc_and_ibs_guard_enforces_all_6_vscs_and_capture_peri(self) -> None:
        """Pitfall #18: WCN7861 needs all 6 _BCM_ByteStreamEventParser VSCs and live capturePeri=true."""
        good_patch = (
            "diff --git a/drivers/soc/bluetooth/ErhaiBtHciShim.h b/drivers/soc/bluetooth/ErhaiBtHciShim.h\n"
            "+    case 0xfce2u:\n+    case 0xfc4du:\n+    case 0xfd1bu:\n"
            "+    case 0xfd21u:\n+    case 0xfe07u:\n+    case 0xfe64u:\n"
            "\ndiff --git a/drivers/soc/bluetooth/Sm8750Bluetooth.cpp b/drivers/soc/bluetooth/Sm8750Bluetooth.cpp\n"
            "+    gB.port.capturePeri = true;\n"
        )
        self.assertEqual(vr.check_bt_vsc_and_ibs_patch(good_patch), [])

        missing_vsc_patch = good_patch.replace("0xfce2u", "0x0000u")
        self.assertTrue(any("0xfce2" in e for e in vr.check_bt_vsc_and_ibs_patch(missing_vsc_patch)))

        missing_ibs_patch = good_patch.replace("capturePeri = true", "capturePeri = false")
        self.assertTrue(any("capturePeri = true" in e for e in vr.check_bt_vsc_and_ibs_patch(missing_ibs_patch)))

    def test_aw99706_backlight_guard_enforces_whitelist_clamp_and_inspect(self) -> None:
        """Pitfall #17: AW99706 must enforce writable register whitelist, awake min clamp, and clear-on-read inspect."""
        good_patch = (
            "diff --git a/drivers/board/erhai/backlight/Backlight.cpp b/drivers/board/erhai/backlight/Backlight.cpp\n"
            "+        if (!erhaibacklight::aw99706WritableReg(reg)) return false;\n"
            "+    else if (value == 0) code = kPanel[kMinLevel].code;\n"
            "\ndiff --git a/drivers/board/erhai/backlight/BacklightLogic.h b/drivers/board/erhai/backlight/BacklightLogic.h\n"
            "+inline bool inspectAw99706(Io &io, Aw99706State &s)\n"
        )
        self.assertEqual(vr.check_aw99706_patch(good_patch), [])

        bad_patch = good_patch.replace("kPanel[kMinLevel].code", "0")
        self.assertTrue(any("minimum clamp" in e for e in vr.check_aw99706_patch(bad_patch)))

    def test_wifi_link_cookie_guard_blocks_raw_cookie_pointer_math(self) -> None:
        """Pitfall #22: WCN7861 paged link cookies (>= 0x80000) must go through decodeLinkCookie(), never raw dp.linkVa + cookie*128."""
        bad_wifi = (
            "+  const uint32_t page = cookie >> 9;\n"
            "+  if (page < 0x400u) return false;\n"
            "   return dp.linkVa + uint64_t(cookieOf(p)) * kDpLinkDescBytes + kDpLinkNextAt;\n"
            "   const uint32_t index = curHi >> 12;\n"
        )
        errs = vr.check_wifi_link_cookie_patch(bad_wifi)
        self.assertTrue(any("countOwnedLinkChain" in e for e in errs), f"Must block raw cookieOf() linkVa math: {errs}")
        self.assertTrue(any("curHi >> 12" in e for e in errs), f"Must block raw curHi >> 12 linkVa math: {errs}")

        good_wifi = (
            "+inline bool decodeLinkCookie(uint32_t cookie, uint32_t linkDescs, uint32_t &indexOut)\n"
            "+  if (page < 0x400u) return false;\n"
            "-  return dp.linkVa + uint64_t(cookieOf(p)) * kDpLinkDescBytes + kDpLinkNextAt;\n"
            "+  if (!decodeLinkCookie(cookieOf(p), dp.linkDescs, index)) return nullptr;\n"
            "+  return dp.linkVa + uint64_t(index) * kDpLinkDescBytes + kDpLinkNextAt;\n"
            "-  const uint32_t index = curHi >> 12;\n"
            "+  if (!decodeLinkCookie(curHi >> 12, dp.linkDescs, index)) break;\n"
        )
        self.assertEqual(vr.check_wifi_link_cookie_patch(good_wifi), [])

    def test_blocks_dpu_flip_combined_with_rotate90_and_wcd9390_port_events(self) -> None:
        """Stage 4 N3 & N5 negative tests: block flip+rotate90 garbled scanout and WCD9390 port-events."""
        req = " ".join(["-v"] + list(self.cfg["modules"]["required_boot_args"]) + list(self.cfg["profiles"]["gpu_touch_wifi_usb_safe"]["extra_boot_args"]) + ["erhai-boot-guard=300"])
        # N3: flip=1 + rotate=90 MUST be rejected
        args_bad_flip = req + " native-gop-display-rotate=90 erhai-touch-fixed-rotate=90 native-gop-display-flip=1"
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "bad_flip.bin"
            p.write_bytes(build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_safe", boot_args_override=args_bad_flip))
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_safe")
            self.assertTrue(any("native-gop-display-flip=1" in e for e in errs), f"Must block flip+rotate90: {errs}")

            # N5: erhai-port-events=1 MUST be rejected (no WCD9390 on elden)
            args_bad_pe = req + " erhai-port-events=1"
            p2 = Path(td) / "bad_pe.bin"
            p2.write_bytes(build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_safe", boot_args_override=args_bad_pe))
            errs2, _, _ = vr.check_boot_bin(p2, self.cfg, "gpu_touch_wifi_usb_safe")
            self.assertTrue(any("erhai-port-events=1" in e for e in errs2), f"Must block erhai-port-events=1: {errs2}")

    def test_blocks_sm8750_video_firmware_load_without_lenovo_vpu35_pin(self) -> None:
        """Stage 4 N4 negative test: allow read-only sm8750-video=1, block sm8750-video>=3 without vpu35 pin."""
        base = " ".join(["-v"] + list(self.cfg["modules"]["required_boot_args"]) + list(self.cfg["profiles"]["gpu_touch_wifi_usb_safe"]["extra_boot_args"]) + ["erhai-boot-guard=300"])
        with tempfile.TemporaryDirectory() as td:
            p_ro = Path(td) / "video_ro.bin"
            p_ro.write_bytes(build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_safe", boot_args_override=base + " sm8750-video=1 sm8750-dpu=1"))
            errs_ro, _, _ = vr.check_boot_bin(p_ro, self.cfg, "gpu_touch_wifi_usb_safe")
            self.assertEqual(errs_ro, [], f"Read-only sm8750-video=1 sm8750-dpu=1 must pass: {errs_ro}")

            # Missing pin in config must block sm8750-video>=3
            cfg_no_pin = copy.deepcopy(self.cfg)
            cfg_no_pin["firmware"].pop("vpu35_mbn_sha256", None)
            p_fw = Path(td) / "video_fw.bin"
            p_fw.write_bytes(build_synthetic_boot_bin(cfg_no_pin, "gpu_touch_wifi_usb_safe", boot_args_override=base + " sm8750-video=3"))
            errs_fw, _, _ = vr.check_boot_bin(p_fw, cfg_no_pin, "gpu_touch_wifi_usb_safe")
            self.assertTrue(any("vpu35_mbn_sha256" in e for e in errs_fw), f"Must block sm8750-video=3 without pin: {errs_fw}")

            # With Lenovo pin configured: leaked OnePlus vpu35 digest must be blocked; Lenovo digest+path passes
            cfg_pin = copy.deepcopy(self.cfg)
            lenovo_vpu = "a4ffc2ce4d35e0a7d3af8a5047a240ea2e00631dc933decc92037df14ecd1d3e"
            oplus_vpu = "4fbe0a9709449bbb714a20acad9503b5e4e8feff51e0b76988370d1e753f9c65"
            cfg_pin["firmware"]["vpu35_mbn_sha256"] = lenovo_vpu
            cfg_pin["firmware"]["vpu35_mbn_name"] = "Sm8750Video-elden/vpu35_4v.mbn"
            cfg_pin["firmware"]["oplus_vpu35_sha256_banned"] = oplus_vpu
            raw_v6 = build_synthetic_boot_bin(cfg_pin, "gpu_touch_wifi_usb_safe", boot_args_override=base + " sm8750-video=6 sm8750-video-vt=1")

            p_oplus = Path(td) / "video_oplus.bin"
            p_oplus.write_bytes(raw_v6 + bytes.fromhex(oplus_vpu))
            errs_oplus, _, _ = vr.check_boot_bin(p_oplus, cfg_pin, "gpu_touch_wifi_usb_safe")
            self.assertTrue(any("BANNED OnePlus vpu35_4v.mbn" in e for e in errs_oplus), f"Must block OnePlus vpu35: {errs_oplus}")

            p_lenovo = Path(td) / "video_lenovo.bin"
            p_lenovo.write_bytes(raw_v6 + bytes.fromhex(lenovo_vpu) + b"\x00Sm8750Video-elden/vpu35_4v.mbn\x00")
            errs_lenovo, _, _ = vr.check_boot_bin(p_lenovo, cfg_pin, "gpu_touch_wifi_usb_safe")
            self.assertEqual(errs_lenovo, [], f"Valid Lenovo vpu35 pin+path must pass: {errs_lenovo}")

    def test_strict_compose_band_zero_alloc_catches_scratch_and_overlay_iomalloc(self) -> None:
        """Stage 4 N2 negative test: catch 24 KB scratchBytes and 12 KB overlayScratch per-frame IOMalloc."""
        bad_src = (
            "void NativeGopDisplay::composeBand(int a) {\n"
            "    uint8_t *scratch = static_cast<uint8_t *>(IOMalloc(scratchBytes));\n"
            "    uint32_t *overlayScratch = static_cast<uint32_t *>(IOMalloc(uint64_t(fVideo.v_width) * 4));\n"
            "}\n"
        )
        errs = vr.check_compose_band_strict_zero_alloc(bad_src)
        self.assertEqual(len(errs), 2, f"Must catch BOTH scratchBytes and overlayScratch IOMalloc: {errs}")

        good_src = (
            "void NativeGopDisplay::composeBand(int a) {\n"
            "    uint8_t *scratch = preallocScratch;\n"
            "    uint32_t *overlayScratch = preallocOverlay;\n"
            "}\n"
        )
        self.assertEqual(vr.check_compose_band_strict_zero_alloc(good_src), [])

    def test_aw99706_apply_clear_on_read_enforces_reread_and_persistent_fault_abort(self) -> None:
        """Pitfall #17 behavioral guard: AW99706 clear-on-read wake latch & persistent -5 zero-write abort in backlight C++ suite."""
        self._assert_host_suites_wired("backlight")
        bl_test = self._file_section("drivers/board/erhai/backlight/tests/backlight.cpp")
        self.assertIn("testAw99706WakeLatchClearOnRead", bl_test)
        self.assertIn("lastError == -5 && st.observedShort", bl_test)

    def test_patch_contains_no_binary_diff_placeholders(self) -> None:
        """Catch: Binary diff placeholder stanzas ('Binary files ... differ') break plain `git apply`."""
        bad_lines = [
            line
            for line in self.patch_text.splitlines()
            if line.startswith("Binary files ") or line.startswith("GIT binary patch")
        ]
        self.assertEqual(
            bad_lines,
            [],
            f"Source patch must be 100% pure text without binary placeholders: {bad_lines}",
        )

    def test_readme_reflects_current_profile_and_has_no_stale_counts(self) -> None:
        """Catch: Keep README reproduction commands and counts aligned with the latest KNOWN_GOOD."""
        reg = tomllib.loads((REPO_ROOT / "config/pitfall_registry.toml").read_text())
        active_profile = reg["meta"]["active_profile"]
        readme = (REPO_ROOT / "README.md").read_text()
        self.assertIn(f"--profile {active_profile}", readme)
        for stale in ("18 轮试验台账", "12 个真机踩坑复盘", "21 项门禁"):
            self.assertNotIn(stale, readme, f"README.md still contains stale count marker: {stale}")

    def test_builder_layout_and_version_guard(self) -> None:
        import os
        import runpy
        import subprocess
        from unittest.mock import patch

        builder = REPO_ROOT / "scripts/builder"
        resolve = runpy.run_path(str(builder / "elden_build.py"))["build_settings"]
        hosts = self.cfg["hosts"]
        version = hosts["upstream_version"]
        upstream = (REPO_ROOT / "scripts/elden_wizard/upstream.py").read_text()
        self.assertIn(hosts["upstream_revision"], upstream)
        self.assertIn(f"patches/v{version}-elden", upstream)
        self.assertIn(hosts["default_profile"], self.cfg["profiles"])
        with tempfile.TemporaryDirectory(prefix="builder test ") as td:
            root = Path(td)
            env = {"ELDEN_BUILD_ROOT": td, "PATH": os.environ["PATH"]}
            with patch.dict(os.environ, env, clear=True):
                settings = resolve(CONFIG_PATH)
                self.assertEqual(Path(settings["REPO"]), root / f"onepluspad-2pro-macos-v{version}")
                self.assertEqual(Path(settings["OUT"]), root / f"out-v{version}")
                self.assertEqual(Path(settings["REL"]), root / f"elden-v{version}-release")
                os.environ["ELDEN_REL"] = str(root / "custom release")
                self.assertEqual(resolve(CONFIG_PATH)["REL"], os.environ["ELDEN_REL"])
            repo = Path(settings["REPO"])
            out = Path(settings["OUT"])
            repo.mkdir()
            out.mkdir()
            (repo / "VERSION").write_text(version)
            (out / "prebuilt-manifest.json").write_text('{"upstream_version":"0.0.0"}')
            for name, args in (("elden-compile-driver.sh", ["ErhaiTouch", "test.cpp", "test.json"]),
                               ("elden-pack-boot.sh", [])):
                proc = subprocess.run(["bash", str(builder / name), *args], env=env, text=True, capture_output=True)
                self.assertNotEqual(proc.returncode, 0)
                self.assertIn("prebuilt-manifest.json: expected upstream", proc.stderr)
            (repo / "VERSION").write_text("0.0.0")
            proc = subprocess.run(["bash", str(builder / "elden-pack-boot.sh")], env=env, text=True, capture_output=True)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("VERSION: expected upstream", proc.stderr)

    def test_builder_source_and_policy_provenance(self) -> None:
        import json
        import runpy
        import shutil

        builder = runpy.run_path(str(REPO_ROOT / "scripts/builder/elden_build.py"))
        settings = builder["build_settings"](CONFIG_PATH)
        version = settings["BUILD_VERSION"]
        pin = settings["UPSTREAM_COMMIT"]
        series = builder["patch_series"](settings)
        stamp = builder["upstream"]._source_stamp(REPO_ROOT / "boards/elden", series)
        check = builder["check_version"]
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td) / "source"
            out = Path(td) / "out"
            settings.update(REPO=str(repo), OUT=str(out))
            shutil.copytree(REPO_ROOT / "boards/elden", repo / "boards/elden")
            (repo / "VERSION").write_text(version)
            wizard = repo / ".elden-wizard-stamp"
            wizard.write_text(stamp)
            src = repo / "drivers/common/policy/Sm8750Policy/Sm8750Policy.cpp"
            src.parent.mkdir(parents=True)
            obj = out / "native-kexts/Sm8750Policy/Sm8750Policy.o"
            obj.parent.mkdir(parents=True)
            manifest = out / "prebuilt-manifest.json"
            prebuilt = {"upstream_version": version, "upstream_commit": pin[:12]}
            manifest.write_text(json.dumps(prebuilt))
            old = b"sm8750_policy_sleep_cancel"
            current = old + b"\0sm8750_policy_sleep_protocol\0sm8750-policy-display-sleep-request\0"
            src.write_bytes(old)
            obj.write_bytes(old)
            with self.assertRaisesRegex(SystemExit, "Sm8750Policy.cpp.*sleep protocol v2"):
                check(settings, source_only=True)
            src.write_bytes(current + b"int sysctlSleepProtocol(void) { int version = 1; }")
            with self.assertRaisesRegex(SystemExit, "version 2"):
                check(settings, source_only=True)
            src.write_bytes(current + b"int sysctlSleepProtocol(void) { int version = 2; }")
            check(settings, source_only=True)
            with self.assertRaisesRegex(SystemExit, "Sm8750Policy.o.*sleep protocol v2"):
                check(settings)
            obj.write_bytes(current)
            check(settings)
            self.assertEqual(settings["SOURCE_STAMP"], stamp)
            self.assertEqual(settings["BUILD_REVISION"], pin)
            for key, wrong in (("upstream_commit", "f" * 40), ("source_stamp", "0" * 64)):
                manifest.write_text(json.dumps({**prebuilt, key: wrong}))
                with self.assertRaisesRegex(SystemExit, key):
                    check(settings)
            manifest.unlink()
            check(settings)
            wizard.write_text("stale")
            with self.assertRaisesRegex(SystemExit, "stale upstream"):
                check(settings)
            wizard.write_text(stamp)
            (repo / "boards/elden/board.toml").write_text("stale board")
            with self.assertRaisesRegex(SystemExit, "boards/elden"):
                check(settings)

    def test_builder_local_manifest_guard(self) -> None:
        import hashlib
        import json
        import os
        import runpy
        import subprocess

        builder = runpy.run_path(str(REPO_ROOT / "scripts/builder/elden_build.py"))
        settings = builder["build_settings"](CONFIG_PATH)
        profile = settings["DEFAULT_PROFILE"]
        check = builder["check_boot_manifest"]
        with tempfile.TemporaryDirectory(prefix="stage test ") as td:
            root = Path(td)
            original = root / "original"
            original.write_bytes(b"sm8750_policy_sleep_cancel")
            boot = root / "BOOT.BIN"
            boot.symlink_to(original)
            sidecar = root / "BOOT.BIN.manifest.json"
            sidecar.write_text('{"sha256":"wrong"}')
            proc = subprocess.run(
                ["bash", REPO_ROOT / "scripts/stage_esp.sh", "--from-local", boot, "--archive-only", "--workdir", root],
                capture_output=True, text=True, env={"PATH": os.environ["PATH"]},
            )
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("manifest mismatch: sha256", proc.stderr)
            self.assertEqual(list((root / "stage2b/releases").iterdir()), [])
            digest = hashlib.sha256(boot.read_bytes()).hexdigest()
            legacy = {"sha256": digest, "profile": profile, "size_bytes": boot.stat().st_size}
            sidecar.write_text(json.dumps(legacy))
            self.assertEqual(check(settings, boot, profile, local=True), digest)
            with self.assertRaisesRegex(SystemExit, "upstream_version"):
                check(settings, boot, profile, local=False)
            current = dict(legacy, upstream_version=settings["BUILD_VERSION"], upstream_commit=settings["UPSTREAM_COMMIT"],
                           source_revision=settings["UPSTREAM_COMMIT"], config_sha256=hashlib.sha256(CONFIG_PATH.read_bytes()).hexdigest(),
                           source_stamp=builder["upstream"]._source_stamp(REPO_ROOT / "boards/elden", builder["patch_series"](settings)))
            sidecar.write_text(json.dumps(current))
            with self.assertRaisesRegex(SystemExit, "BOOT.BIN.*sleep protocol v2"):
                check(settings, boot, profile, local=True)
            for key in ("profile", "size_bytes", "config_sha256", "upstream_commit", "source_stamp"):
                sidecar.write_text(json.dumps({**current, key: "wrong"}))
                with self.assertRaisesRegex(SystemExit, key):
                    check(settings, boot, profile, local=True)

    def test_quiet_graphics_boot_args_pass_gate_and_pack_script_defaults_quiet(self) -> None:
        """Catch: Desktop profiles must default to graphics console (no -v) to avoid 22.1 MiB WC FB scroll stall."""
        quiet_args = (
            " ".join(self.cfg["modules"]["required_boot_args"])
            + " "
            + " ".join(self.cfg["profiles"]["gpu_touch_wifi_usb_safe"]["extra_boot_args"])
            + " erhai-boot-guard=300"
        )
        self.assertNotIn("-v", quiet_args.split())
        blob = build_synthetic_boot_bin(
            self.cfg, "gpu_touch_wifi_usb_safe", boot_args_override=quiet_args
        )
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, _, info = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_safe")
            self.assertEqual(errs, [], f"Quiet boot-args must pass verify_release: {errs}")
            self.assertNotIn("-v", info["boot_args_tokens"])

        pack_script = (REPO_ROOT / "scripts/builder/elden-pack-boot.sh").read_text()
        self.assertIn("VERBOSE_BOOT=0", pack_script)
        self.assertIn('assembly["compute_boot_args"]', pack_script)
        import runpy
        compute = runpy.run_path(str(REPO_ROOT / "scripts/elden-assemble-macos.py"))["compute_boot_args"]
        profile = self.cfg["hosts"]["default_profile"]
        self.assertNotIn("-v", compute(self.cfg, profile)[0].split())
        self.assertIn("-v", compute(self.cfg, profile, True)[0].split())

    def test_virtual_kbd_hid_and_wls_rx_whitelist_in_patch(self) -> None:
        """Pitfalls #15/#24: enforce Kernel Virtual HID keyboard, short-edge WLS 0x34 RX whitelist & Policy sleep-cancel guard."""
        self.assertEqual(vr.check_virtual_kbd_hid_patch(self.patch_text), [])
        self.assertEqual(vr.check_wls_rx_whitelist_patch(self.patch_text), [])
        self.assertEqual(vr.check_policy_sleep_transition_guard(self.patch_text), [])

        # Negative assertions: dropping WLS 0x34 or VirtualKbdHid MUST fail loudly
        self.assertTrue(vr.check_wls_rx_whitelist_patch(self.patch_text.replace("PBM_OP_WLS_GET", "PBM_OP_REMOVED")))
        self.assertTrue(vr.check_virtual_kbd_hid_patch(self.patch_text.replace("EldenVirtualKbdHID", "RemovedHID")))

    def test_batch3a_and_3b_patch_invariants_present(self) -> None:
        """Pitfalls #23/#24: enforce 84 FPS WC readback skip, 1ms touch reloadOnWake, dual-port UCSI DrainOther & kStepRepeater guard."""
        ng_sec = self._file_section("drivers/soc/display/NativeGopDisplay/NativeGopDisplay.cpp")
        self.assertIn("const bool sample = full && (!fFirstLitLogged || thumb);", ng_sec)
        wake_sec = self._file_section("drivers/common/touch/TouchWake.h")
        self.assertIn("if (reloadOnWake) forceReload = true;", wake_sec)
        drv_sec = self._file_section("tools/build-support/drivers.py")
        self.assertIn("BOARD['DIR'].name == 'elden'", drv_sec)
        bh_sec = self._file_section("drivers/soc/usb/host/board-header.py")
        self.assertIn("usbssIsFsa4480", bh_sec)
        self.assertIn("hsMuxGpio", bh_sec)
        dwc_sec = self._file_section("drivers/soc/usb/Sm8750Dwc3/Sm8750Dwc3.cpp")
        self.assertIn("cold::kStepRepeater", dwc_sec)
        cc_sec = self._file_section("drivers/soc/power/Sm8750Power/ChargeContract.h")
        self.assertIn("Sm8750ContractDrainOther", cc_sec)
        ep_sec = self._file_section("drivers/soc/power/ErhaiPower.cpp")
        self.assertIn("erhai-ucsi-observe", ep_sec)

    def test_blocks_s2idle_ss3_or_zero_gpu_rails_without_dpu_panel(self) -> None:
        """Pitfall #26 (Batch 4B): block ss3 CXSD/DDR collapse & rails=0 without Sm8750Dpu cold=3, allow with verified cold=3, and block hall/kbd wake bits."""
        cfg_ss = copy.deepcopy(self.cfg)
        base_prof = copy.deepcopy(cfg_ss["profiles"]["gpu_touch_wifi_usb_safe"])
        base_prof["extra_boot_args"] = list(base_prof["extra_boot_args"]) + [
            "sm8750-sleep=1",
            "sm8750-sleep-state=2",
            "sm8750-sleep-wake=0x1",
            "sm8750-policy-lid=0",
            "sm8750-gpu-suspend=1",
            "sm8750-gpu-suspend-rails=0x140",
            "sm8750-dpu=1",
        ]
        cfg_ss["profiles"]["_s2idle_no_dpu"] = base_prof
        base_prefix = " ".join(cfg_ss["modules"]["required_boot_args"]) + " "
        good_blob = build_synthetic_boot_bin(cfg_ss, "_s2idle_no_dpu")
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(good_blob)
            errs, _, _ = vr.check_boot_bin(p, cfg_ss, "_s2idle_no_dpu")
            self.assertEqual(errs, [], f"Valid _s2idle_no_dpu must pass: {errs}")

            # 2. state=3 (ss3) without Sm8750Dpu cold depth=3 MUST fail
            bad_ss3 = build_synthetic_boot_bin(
                cfg_ss,
                "_s2idle_no_dpu",
                boot_args_override=base_prefix
                + " ".join(base_prof["extra_boot_args"]).replace("sm8750-sleep-state=2", "sm8750-sleep-state=3")
                + " erhai-boot-guard=300",
            )
            p.write_bytes(bad_ss3)
            errs, _, _ = vr.check_boot_bin(p, cfg_ss, "_s2idle_no_dpu")
            self.assertTrue(any("sm8750-sleep-state=3" in e for e in errs), f"Expected ss3 block, got: {errs}")

            # 3. sm8750-gpu-suspend=1 with missing/zero gpu-suspend-rails without cold depth=3 MUST fail
            bad_rails = build_synthetic_boot_bin(
                cfg_ss,
                "_s2idle_no_dpu",
                boot_args_override=base_prefix
                + " ".join(
                    t
                    for t in base_prof["extra_boot_args"]
                    if not t.startswith("sm8750-gpu-suspend-rails=")
                )
                + " erhai-boot-guard=300",
            )
            p.write_bytes(bad_rails)
            errs, _, _ = vr.check_boot_bin(p, cfg_ss, "_s2idle_no_dpu")
            self.assertTrue(any("sm8750-gpu-suspend-rails=0" in e for e in errs), f"Expected rails=0 block, got: {errs}")

            # 4. Hall lid wake bit 0x2 with sm8750-policy-lid=0 MUST fail
            bad_wake = build_synthetic_boot_bin(
                cfg_ss,
                "_s2idle_no_dpu",
                boot_args_override=base_prefix
                + " ".join(base_prof["extra_boot_args"]).replace("sm8750-sleep-wake=0x1", "sm8750-sleep-wake=0x3")
                + " erhai-boot-guard=300",
            )
            p.write_bytes(bad_wake)
            errs, _, _ = vr.check_boot_bin(p, cfg_ss, "_s2idle_no_dpu")
            self.assertTrue(any("lid wake" in e for e in errs), f"Expected lid wake block, got: {errs}")

            # 5. state=3 + rails=0 WITH Sm8750Dpu bundle + sm8750-dpu=2 + sm8750-dpu-cold=3 MUST be allowed by the ss3 guard
            ss3_args = (
                base_prefix
                + " ".join(base_prof["extra_boot_args"])
                .replace("sm8750-sleep-state=2", "sm8750-sleep-state=3")
                .replace("sm8750-gpu-suspend-rails=0x140", "sm8750-gpu-suspend-rails=0")
                .replace("sm8750-dpu=1", "sm8750-dpu=2 sm8750-dpu-cold=3")
                + " erhai-boot-guard=300"
            )
            ok_ss3 = build_synthetic_boot_bin(
                cfg_ss,
                "_s2idle_no_dpu",
                extra_blobs=[b"org.erhai.driver.Sm8750Dpu\x00"],
                boot_args_override=ss3_args,
            )
            p.write_bytes(ok_ss3)
            errs, _, _ = vr.check_boot_bin(p, cfg_ss, "_s2idle_no_dpu")
            self.assertFalse(
                any("FORBIDDEN:" in e for e in errs),
                f"Expected ss3 + rails=0 allowed with Sm8750Dpu + dpu=2 + dpu-cold=3, got: {errs}",
            )

            # 6. Same args WITHOUT org.erhai.driver.Sm8750Dpu bundle MUST still fail
            no_dpu_ss3 = build_synthetic_boot_bin(
                cfg_ss,
                "_s2idle_no_dpu",
                boot_args_override=ss3_args,
            )
            p.write_bytes(no_dpu_ss3)
            errs, _, _ = vr.check_boot_bin(p, cfg_ss, "_s2idle_no_dpu")
            self.assertTrue(any("sm8750-sleep-state=3" in e for e in errs), f"Expected ss3 block without Sm8750Dpu bundle, got: {errs}")

    def test_dpu_cold_path_and_touch_cold_wake_reload_invariants(self) -> None:
        """Pitfall #27: elden panel board contract + C++ behavioral suites for DPU cold path/link & touch cold-wake reload."""
        board_toml = (REPO_ROOT / "boards/elden/board.toml").read_text()
        self.assertIn('model = "CSOT PP8807HB1-1"', board_toml)
        self.assertIn('vddio = "ldob12"', board_toml)
        self.assertIn("vsp_gpio = 72", board_toml)
        self.assertIn("vsn_gpio = 73", board_toml)
        self.assertIn("reset_gpio = 98", board_toml)

        self._assert_host_suites_wired("display_cold_path", "display_cold_link", "touch_wake")
        runner = (REPO_ROOT / "scripts/run_upstream_host_tests.sh").read_text()
        self.assertIn("drivers/soc/display/dpu/board-header.py boards/elden/board.toml", runner)

    def test_night_shift_and_165hz_mode_switch_invariants(self) -> None:
        """Batch 5A/5B: 165 Hz mode switch & 4-DSPP Night Shift enforced by C++ behavioral DPU host suites."""
        self._assert_host_suites_wired("dpu_pcc_host", "dpu_refresh_host", "dpu_panel_host")

    def test_batch5g_elden_localization_and_power_readonly_invariants(self) -> None:
        """Pitfall #30 (Batch 5G): enforce 16:10 HiDPI, dual USB-C thermistors, ELDEN_POWER_READONLY in compile.py, and Lenovo identity."""
        board_toml = (REPO_ROOT / "boards/elden/board.toml").read_text()
        self.assertIn("native_active = [3040, 1904]", board_toml)
        self.assertIn("usb1-connector", board_toml)
        self.assertIn("usb2-connector", board_toml)
        self.assertIn("reg = 0x747", board_toml)
        self.assertIn("reg = 0x147", board_toml)

        desk_sec = self._file_section("tools/build-support/desktop.py")
        self.assertIn("os.environ.get('ERHAI_BOARD') == 'elden'", desk_sec)
        self.assertIn("org.erhai.osk.plist", desk_sec)
        self.assertIn("org.erhai.status.plist", desk_sec)

        pwr_compile = self._file_section("drivers/soc/power/compile.py")
        self.assertIn("ELDEN_POWER_READONLY=1", pwr_compile)
        self.assertIn("lenovo-elden", pwr_compile)

        gop_sec = self._file_section("drivers/soc/display/NativeGopDisplay/NativeGopDisplay.cpp")
        self.assertIn("sm8750dpu::kProductName", gop_sec)
        self.assertIn("sm8750dpu::kManufacturerId", gop_sec)
        self.assertIn('"Lenovo Legion Y700 Gen 4"', board_toml)
        self.assertIn('"LEN"', board_toml)

        touch_sec = self._file_section("drivers/board/erhai/touch/Nt36536.cpp")
        self.assertIn('"EldenTouchScreen"', touch_sec)

        pv_sec = self._file_section("drivers/soc/power/PowerValues.h")
        self.assertIn('"ELDEN-BATTERY-INTERNAL"', pv_sec)
        self.assertIn("capacity_mah = 7600", board_toml)
        self.assertIn(".capacityMah =", pwr_compile)

        prof = self.cfg["profiles"]["gpu_touch_wifi_usb_s4b6b_audio"]
        self.assertNotIn("Sm8750Camera", prof["modules"])
        self.assertNotIn("Sm8750Torch", prof["modules"])

    def test_sensors_elden_json_lst_and_landscape_mount_matrix_invariants(self) -> None:
        """Pitfall #28: enforce ERHAI_BOARD in drivers.py, Lenovo json.lst support, and landscape mount_matrix."""
        board_toml = (REPO_ROOT / "boards/elden/board.toml").read_text()
        self.assertIn("mount_matrix = [[0, -1, 0], [1, 0, 0], [0, 0, -1]]", board_toml)
        drv_sec = self._file_section("tools/build-support/drivers.py")
        self.assertIn("BOARD['DIR'].name == 'elden'", drv_sec)
        sl_sec = self._file_section("drivers/soc/sensors/Sm8750Sensors/SensorsLoad.c")
        self.assertIn("/vendor/etc/sensors/config/json.lst", sl_sec)

    def test_adaptive_refresh_vsync_sync_and_shared_config_invariants(self) -> None:
        """Pitfall #29: enforce non-atomic sticky /Users/Shared config write and v0.17.0 DPU timing bridge."""
        status_swift = (REPO_ROOT / "tools/EldenStatus/EldenStatus.swift").read_text()
        sleep_policy_swift = (REPO_ROOT / "tools/EldenStatus/SleepPolicy.swift").read_text()
        self.assertIn("/Users/Shared/elden-refresh.json", status_swift)
        self.assertNotIn('write(to: url, options: .atomic)', status_swift)
        self.assertIn("/Users/Shared/elden-sleep.json", sleep_policy_swift)
        self.assertNotIn('options: .atomic', sleep_policy_swift)
        dpu_cpp = self._file_section("drivers/soc/display/Sm8750Dpu/DpuFlip.cpp")
        self.assertIn("sm8750_dpu_mode", dpu_cpp)

    def test_active_patch_ownership(self) -> None:
        import sys
        from unittest.mock import patch

        with patch.object(sys, "path", [str(REPO_ROOT / "scripts"), *sys.path]):
            from split_elden_patch import SUBSYSTEM_RULES, classify_path, load_series_diffs, parse_file_diffs

        folder = REPO_ROOT / "patches/v1.0.0-elden"
        series, _ = load_series_diffs(folder)
        self.assertEqual(series, [name for name, _ in SUBSYSTEM_RULES])
        for name in series:
            sections = parse_file_diffs((folder / name).read_text(encoding="utf-8"))
            for path in sections:
                self.assertEqual(classify_path(path), name, path)

    def test_v0150_rebased_patch_invariants_and_zero_binaries(self) -> None:
        """Verify split v0.17.0 subsystem patch series is pure-text, non-overlapping, and preserves all elden invariants."""
        pdir = REPO_ROOT / "patches/v0.17.0-elden"
        self.assertTrue(pdir.is_dir(), "Missing split v0.17.0 subsystem patch dir")
        self.assertFalse(
            (REPO_ROOT / "patches/onepluspad-2pro-macos-v0.17.0-elden.patch").exists(),
            "Legacy monolithic patch should not coexist with split patches/v0.17.0-elden/",
        )
        txt = vr.load_elden_patch_text(pdir)
        self.assertNotIn("Binary files ", txt)
        self.assertNotIn("GIT binary patch", txt)
        import importlib.util
        _sp_spec = importlib.util.spec_from_file_location("split_elden_patch", REPO_ROOT / "scripts/split_elden_patch.py")
        assert _sp_spec and _sp_spec.loader
        _sp = importlib.util.module_from_spec(_sp_spec)
        _sp_spec.loader.exec_module(_sp)
        series, combined = _sp.load_series_diffs(pdir)
        self.assertEqual(len(series), 8, f"Expected 8 subsystem patches, got {series}")
        self.assertGreaterEqual(len(combined), 100, "Subsystem series unexpectedly lost files")
        self.assertEqual(vr.check_bt_vsc_and_ibs_patch(txt), [])
        self.assertEqual(vr.check_aw99706_patch(txt), [])
        self.assertEqual(vr.check_aw88461_audio_patch(txt), [])
        self.assertEqual(vr.check_virtual_kbd_hid_patch(txt), [])
        self.assertEqual(vr.check_wls_rx_whitelist_patch(txt), [])
        self.assertEqual(vr.check_policy_sleep_transition_guard(txt), [])
        self.assertEqual(vr.check_thermal_board_source(vr._extract_patch_section(txt, "drivers/soc/thermal/ErhaiThermalBoard.h")), [])
        self.assertEqual(vr.check_wifi_link_cookie_patch(vr._extract_patch_section(txt, "drivers/soc/wifi/Sm8750Wifi/WifiDp.h")), [])
        ng = vr._extract_patch_section(txt, "drivers/soc/display/NativeGopDisplay/NativeGopDisplay.cpp")
        self.assertEqual(vr.check_compose_band_zero_alloc(ng), [])
        self.assertEqual(vr.check_compose_band_strict_zero_alloc(ng), [])

    def test_elden_unlock_suite_localization_and_safety(self) -> None:
        """Verify EldenUnlock uses TB322FC 1904x3040 geometry, erhai defaults, zero Goodix HID leaks, and ships 1s AuthDB recovery."""
        u_dir = REPO_ROOT / "tools/EldenUnlock"
        for req in (
            "EldenUnlockCore.h",
            "EldenAudioSpinGuard.h",
            "EldenLoginWindowReaper.h",
            "EldenUnlockSystem.h",
            "elden-unlockd.mm",
            "elden-unlock-ctl.mm",
            "org.elden.unlockd.plist",
            "restore_authdb.sh",
            "build_elden_unlock.sh",
            "Plugin/EldenUnlockBridge.h",
            "Plugin/EldenUnlockMechanism.mm",
            "Plugin/EldenPatternGridView.swift",
            "Plugin/EldenPinPadView.swift",
            "Preview/EldenUnlockPreview.mm",
            "tests/test_elden_unlock_core.cpp",
        ):
            self.assertTrue((u_dir / req).is_file(), f"Missing EldenUnlock file: {req}")
        core = (u_dir / "EldenUnlockCore.h").read_text()
        self.assertIn("kEldenPanelShortPx       = 1904u", core)
        self.assertIn("kEldenPanelLongPx        = 3040u", core)
        self.assertIn('kDefaultUser          = "erhai"', core)
        sys_h = (u_dir / "EldenUnlockSystem.h").read_text()
        self.assertNotIn("0x27c6", sys_h)
        self.assertNotIn("0x9969", sys_h)
        self.assertIn("EldenUnlockPlugin:pin", sys_h)
        self.assertIn("suppressLoginWindowAssistiveKeyboard", sys_h)
        self.assertIn("org.elden.unlock.authdb.changed", sys_h)
        self.assertIn("autoLoginUserScreenLocked", sys_h)

        daemon_mm = (u_dir / "elden-unlockd.mm").read_text(encoding="utf-8")
        for marker in (
            "authdbConfigure",
            '"authdb_enable"',
            '"authdb_disable"',
            '\\"authdbAutoEnabled\\"',
            "suppressLoginWindowAssistiveKeyboard()",
            '"EldenLoginWindowReaper.h"',
            "gLoginWindowReaper",
        ):
            self.assertIn(marker, daemon_mm, f"elden-unlockd.mm missing Pitfall #123 guard: {marker}")

        ui_swift = (u_dir / "Settings/EldenUnlock.swift").read_text(encoding="utf-8")
        self.assertIn("LockScreenSettings", ui_swift)
        self.assertIn('"authdb_enable"', ui_swift)
        self.assertIn('"authdb_disable"', ui_swift)
        self.assertNotIn("保存设置不会自动启用或替换系统登录窗口", ui_swift)

        es_swift = (REPO_ROOT / "tools/EldenStatus/EldenStatus.swift").read_text(encoding="utf-8")
        self.assertIn('"org.elden.unlock.authdb.changed"', es_swift)

    def test_aw88461_audio_binary_safety_gates(self) -> None:
        """Pitfall #31: Dual AW88461 source + binary gate: blocks AW88261/atten<107, enforces MI2S SD1 & Lenovo ACF."""
        # 0. Source patch carries clean Aw88461 + MI2S SD1 + ELDEN_SAFETY_GUARD_V2 invariants
        self.assertEqual(vr.check_aw88461_audio_patch(self.patch_text), [])

        # 1. Non-AW88461 profile still strictly bans ErhaiAudio
        leaked_audio = build_synthetic_boot_bin(
            self.cfg, "gpu_touch_wifi_usb_safe", extra_blobs=[b"org.erhai.driver.ErhaiAudio\x00"]
        )
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(leaked_audio)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_safe")
            self.assertTrue(any("BANNED module" in e for e in errs))

        # 2. Clean Stage-2 AW88461 profile passes
        clean = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(clean)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertEqual(errs, [], f"Unexpected AW88461 gate errors: {errs}")

        # 3. AW88461 profile blocks leaked OnePlus AW88261 string
        bad_amp = build_synthetic_boot_bin(
            self.cfg, "gpu_touch_wifi_usb_s4b6b_audio", extra_blobs=[b"all six AW88261 identified\x00"]
        )
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(bad_amp)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("AW88261" in e for e in errs))

        # 4. AW88461 profile blocks dangerous hardware attenuation < 107
        extra = [
            "elden-audio-atten=50" if t.startswith("elden-audio-atten=") else t
            for t in self.cfg["profiles"]["gpu_touch_wifi_usb_s4b6b_audio"]["extra_boot_args"]
        ]
        bad_args = " ".join(self.cfg["modules"]["required_boot_args"] + extra + ["erhai-boot-guard=300"])
        bad_atten = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_s4b6b_audio", boot_args_override=bad_args)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(bad_atten)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("elden-audio-atten=50 < 107" in e for e in errs))

        # 5. v1.1.0-elden patch carries Hardware RMS AGC (kMinHardwareAtten=53u, kHagcRmsMask, hagc=rms)
        v11_patch = vr.load_elden_patch_text(REPO_ROOT / "patches/v1.1.0-elden")
        self.assertEqual(vr.check_aw88461_audio_patch(v11_patch), [])
        self.assertTrue(
            any("hagc=rms" in e for e in vr.check_aw88461_audio_patch(v11_patch.replace("hagc=rms", "hagc=off"))),
            "Stripping hagc=rms marker from Aw88461.cpp must fail check_aw88461_audio_patch",
        )

        # 6. Dual-mode binary gate: hagc=rms accepts atten=53/58 and blocks 52; open-loop blocks atten=53 (< 107)
        v17_clean = build_synthetic_boot_bin(
            self.cfg,
            "gpu_touch_wifi_usb_v017_dpuflip",
            extra_blobs=[
                b"EldenDpFsa4480: started\x00",
                b"sm8750-backlight\x00",
                b"sm8750-touch\x00",
                b"UCSI: power-only PD charger\x00",
                b"long-edge device (power-only PD charger)\x00",
            ],
        )
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            p_ok = td_p / "BOOT_HAGC_OK.BIN"
            p_ok.write_bytes(v17_clean)
            errs_ok, _, _ = vr.check_boot_bin(p_ok, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip")
            self.assertEqual(errs_ok, [], errs_ok)

            p_58 = td_p / "BOOT_HAGC_58.BIN"
            p_58.write_bytes(v17_clean.replace(b"elden-audio-atten=53", b"elden-audio-atten=58"))
            errs_58, _, _ = vr.check_boot_bin(p_58, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip")
            self.assertEqual(errs_58, [], errs_58)

            p_52 = td_p / "BOOT_HAGC_52.BIN"
            p_52.write_bytes(v17_clean.replace(b"elden-audio-atten=53", b"elden-audio-atten=52"))
            errs_52, _, _ = vr.check_boot_bin(p_52, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip")
            self.assertTrue(any("elden-audio-atten=52 < 53" in e for e in errs_52), errs_52)

            p_no_hagc = td_p / "BOOT_NO_HAGC_53.BIN"
            p_no_hagc.write_bytes(v17_clean.replace(b"hagc=rms", b"hagc=off"))
            errs_no_hagc, _, _ = vr.check_boot_bin(p_no_hagc, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip")
            self.assertTrue(any("elden-audio-atten=53 < 107" in e for e in errs_no_hagc), errs_no_hagc)

            # Spoofing bare 'hagc=rms' in boot-args must NOT downgrade the open-loop floor
            p_spoof = td_p / "BOOT_SPOOF_HAGC.BIN"
            p_spoof.write_bytes(
                v17_clean
                .replace(b"EldenAw88461: stereo running, hagc=rms", b"EldenAw88461: stereo running, hagc=off")
                .replace(b"elden-audio-atten=53", b"elden-audio-atten=53 hagc=rms")
            )
            errs_spoof, _, _ = vr.check_boot_bin(p_spoof, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip")
            self.assertTrue(any("elden-audio-atten=53 < 107" in e for e in errs_spoof), errs_spoof)

            # Duplicate elden-audio-atten tokens must be blocked even if the first one looks safe
            p_dup = td_p / "BOOT_DUP_ATTEN.BIN"
            p_dup.write_bytes(v17_clean.replace(b"elden-audio-atten=53", b"elden-audio-atten=110 elden-audio-atten=10"))
            errs_dup, _, _ = vr.check_boot_bin(p_dup, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip")
            self.assertTrue(any("duplicate elden-audio-atten" in e for e in errs_dup), errs_dup)

    def test_powerkey_prelock_defer_and_offconsole_invariants(self) -> None:
        """Pitfall #32: Plan A lock-first power-key defer/ack + OFFCONSOLE sync + mid-sleep screenIsLocked guard."""
        for label, ptext in (
            ("v0.14.1", self.patch_text),
        ):
            for marker in (
                "sm8750_policy_sleep_defer",
                "sm8750_policy_sleep_ack",
                "Kind::deferSleep",
                "ackDeferredSleep",
                "kSleepDeferMaxMs",
                "sm8750-policy-power-sleep-pending",
            ):
                self.assertIn(marker, ptext, f"{label} patch missing Sm8750Policy defer marker: {marker}")

        pk = (REPO_ROOT / "scripts/elden_powerkey_sleep.c").read_text()
        for marker in (
            "machdep.sm8750_policy_sleep_defer",
            "machdep.sm8750_policy_sleep_ack",
            "st->havePowerSeq = true;",
            'ack_matches("OFFCONSOLE"',
            "set_kernel_defer_ms(0);",
        ):
            self.assertIn(marker, pk, f"elden_powerkey_sleep.c missing Plan A guard: {marker}")

        es = (REPO_ROOT / "tools/EldenStatus/EldenStatus.swift").read_text()
        for marker in (
            "OFFCONSOLE ",
            "PRELOCK ",
            "sessionDidResignActiveNotification",
            "willSleepNotification",
            "didWakeNotification",
            "wakeCheckPending: !wakeCheckWorks.isEmpty",
            "showLockingHud()",
        ):
            self.assertIn(marker, es, f"EldenStatus.swift missing Plan A / Pitfall #32 guard: {marker}")
        # Ensure handleScreenIsUnlocked never calls resetAllStateOnSessionReturn / clears pendingLockAfterSleep
        unlock_idx = es.index("func handleScreenIsUnlocked(")
        unlock_body = es[unlock_idx : unlock_idx + 400]
        self.assertNotIn("pendingLockAfterSleep = false", unlock_body)
        self.assertNotIn("resetAllStateOnSessionReturn", unlock_body)

    def test_native_screenlock_wake_rescue_hardening(self) -> None:
        """Pitfall #32 hardening: dark-wake separation, CGSSessionScreenIsLocked rescue, root wake fallback & installer linkage."""
        import subprocess
        es = (REPO_ROOT / "tools/EldenStatus/EldenStatus.swift").read_text(encoding="utf-8")
        state = (REPO_ROOT / "tools/EldenStatus/LockWakeState.swift").read_text(encoding="utf-8")
        self.assertIn("struct EldenLockWakeState", state)
        for marker in (
            "onSystemWakeCompleted(displayAsleep:",
            "shouldRescueAwakeNativeLock(",
            "onSwitchVerifyTimeout(",
            "onPowerKeyCancelOrTimeout(",
            'dict["CGSSessionScreenIsLocked"]',
            "CGDisplayIsAsleep(CGMainDisplayID())",
            "primeCacheAsync(rescueIfNativeLocked: true)",
        ):
            self.assertIn(marker, es, f"EldenStatus.swift missing lock-wake hardening marker: {marker}")

        ctl = (REPO_ROOT / "tools/EldenUnlock/elden-unlock-ctl.mm").read_text(encoding="utf-8")
        for marker in (
            '"rescue-native-lock"',
            'sess[@"CGSSessionScreenIsLocked"]',
            "CGDisplayIsAsleep(CGMainDisplayID())",
        ):
            self.assertIn(marker, ctl, f"elden-unlock-ctl.mm missing rescue-native-lock guard: {marker}")

        pk = (REPO_ROOT / "scripts/elden_powerkey_sleep.c").read_text(encoding="utf-8")
        for marker in (
            "IORegisterForSystemPower",
            "IOAllowPowerChange",
            "kIOMessageCanSystemSleep",
            "kIOMessageSystemWillSleep",
            "kIOMessageSystemHasPoweredOn",
            "kIOMessageDeviceHasPoweredOn",
            '"rescue-native-lock"',
            "cancel_pending_wake_rescue",
        ):
            self.assertIn(marker, pk, f"elden_powerkey_sleep.c missing system-level wake rescue guard: {marker}")

        # Verify install_elden_toolkit.sh links EldenStatus autostart when installing status+unlock,
        # while honoring --no-autostart.
        inst_sh = REPO_ROOT / "tools/install_elden_toolkit.sh"
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            # Create dummy prebuilt paths inside a temporary copy of tools/ so find_artifact succeeds in --dry-run.
            tools_copy = td_p / "tools"
            (tools_copy / "EldenStatus/EldenStatus.app").mkdir(parents=True)
            (tools_copy / "EldenStatus/elden-npud").write_text("", encoding="utf-8")
            (tools_copy / "EldenStatus/org.elden.npud.plist").write_text("", encoding="utf-8")
            (tools_copy / "EldenStatus/elden-refreshd").write_text("", encoding="utf-8")
            (tools_copy / "EldenStatus/org.elden.refreshd.plist").write_text("", encoding="utf-8")
            for name in (
                "EldenUnlockPlugin.bundle",
                "EldenAdmin.bundle",
                "EldenUnlock.app",
            ):
                (tools_copy / "EldenUnlock" / name).mkdir(parents=True)
            for name in (
                "pam_elden.so",
                "elden-unlockd",
                "elden-unlock-ctl",
                "org.elden.unlockd.plist",
                "restore_authdb.sh",
            ):
                (tools_copy / "EldenUnlock" / name).write_text("", encoding="utf-8")
            script_copy = tools_copy / "install_elden_toolkit.sh"
            script_copy.write_text(inst_sh.read_text(encoding="utf-8"), encoding="utf-8")

            for order in ("status,unlock", "unlock,status"):
                for flags, expected in (([], 1), (["--autostart"], 1), (["--no-autostart"], 0)):
                    with self.subTest(order=order, flags=flags):
                        result = subprocess.run(
                            ["bash", str(script_copy), "--dry-run", "--yes", *flags, "--install", order],
                            capture_output=True,
                            text=True,
                        )
                        self.assertEqual(result.returncode, 0, msg=result.stderr + result.stdout)
                        self.assertEqual(result.stdout.count("org.elden.EldenStatus.plist"), expected)
                        self.assertIn("/usr/local/bin/elden-npud", result.stdout)
                        self.assertEqual("launchctl enable system/org.elden.npud" in result.stdout, bool(expected))
                        self.assertNotIn("--npu-on", result.stdout)

    def test_elden_charge_limit_gate(self) -> None:
        """Track pd_pps_battery_limit: verify elden-charge-ctrl=1 binary gate & safety invariants."""
        # 1. Valid profile with EldenChargeLimit marker passes
        blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertEqual(errs, [], f"Unexpected charge-limit gate errors: {errs}")

        # 2. Missing EldenChargeLimit marker when elden-charge-ctrl=1 is BLOCKED
        stripped = blob.replace(b"EldenChargeLimit: enabled\x00", b"\x00" * 26)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(stripped)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("EldenChargeLimit:" in e for e in errs), f"Expected missing marker error, got: {errs}")

        # 3. Invalid elden-charge-ctrl=2 is BLOCKED
        extra = [
            "elden-charge-ctrl=2" if t == "elden-charge-ctrl=1" else t
            for t in self.cfg["profiles"]["gpu_touch_wifi_usb_s4b6b_audio"]["extra_boot_args"]
        ]
        bad_args = " ".join(self.cfg["modules"]["required_boot_args"] + extra + ["erhai-boot-guard=300"])
        bad_blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_s4b6b_audio", boot_args_override=bad_args)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(bad_blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("unsupported elden-charge-ctrl=2" in e for e in errs), f"Expected bad value error, got: {errs}")

    def test_elden_wcd939x_mic_board_contract(self) -> None:
        """Track aw88461_speakers_dmic: verify TB322FC WCD939x AMIC1+AMIC4 board contract (no OnePlus ldoi2/AMIC5)."""
        board = tomllib.loads((REPO_ROOT / "boards/elden/board.toml").read_text())
        cap = board["audio"]["capture"]
        self.assertEqual(cap["reset_pin"], 101)
        self.assertEqual(cap["paths"], [[1, 1, 1, 0], [4, 3, 4, 1]])
        self.assertEqual(cap["micbias_mv"], 2000)
        self.assertIn("bobb1", cap["supply_names"])
        self.assertIn("ldob15", cap["supply_names"])
        self.assertNotIn("ldoi2", cap["supply_names"])

    def test_elden_dp0_fsa4480_gate(self) -> None:
        """Track dp_alt_mode_external_display (DP-0): verify erhai-port-events=1 requires elden-dp=1 + EldenDpFsa4480 marker."""
        blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertEqual(errs, [], f"Unexpected DP-0 gate errors: {errs}")

        # Missing EldenDpFsa4480: marker MUST block both elden-dp=1 and erhai-port-events=1
        stripped = blob.replace(b"EldenDpFsa4480: started\x00", b"\x00" * 24)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(stripped)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("EldenDpFsa4480:" in e for e in errs), f"Expected missing DP-0 marker error, got: {errs}")

        # Unsupported elden-dp=2 (write mode not yet verified) MUST be blocked
        extra = [
            "elden-dp=2" if t == "elden-dp=1" else t
            for t in self.cfg["profiles"]["gpu_touch_wifi_usb_s4b6b_audio"]["extra_boot_args"]
        ]
        bad_args = " ".join(self.cfg["modules"]["required_boot_args"] + extra + ["erhai-boot-guard=300"])
        bad_blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_s4b6b_audio", boot_args_override=bad_args)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(bad_blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("unsupported elden-dp=2" in e for e in errs), f"Expected unsupported elden-dp error, got: {errs}")

    def test_elden_haptics_aw86937_gate(self) -> None:
        """Track haptics_aw86937: verify elden-haptics=1 requires EldenHaptics marker & rejects invalid values."""
        blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertEqual(errs, [], f"Unexpected haptics gate errors: {errs}")

        stripped = blob.replace(b"EldenHaptics: dual AW86937\x00", b"\x00" * 27)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(stripped)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("EldenHaptics:" in e for e in errs), f"Expected missing EldenHaptics marker error, got: {errs}")

        extra = [
            "elden-haptics=2" if t == "elden-haptics=1" else t
            for t in self.cfg["profiles"]["gpu_touch_wifi_usb_s4b6b_audio"]["extra_boot_args"]
        ]
        bad_args = " ".join(self.cfg["modules"]["required_boot_args"] + extra + ["erhai-boot-guard=300"])
        bad_blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_s4b6b_audio", boot_args_override=bad_args)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(bad_blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("unsupported elden-haptics=2" in e for e in errs), f"Expected unsupported elden-haptics error, got: {errs}")

    def test_elden_pen_ap501u_gate(self) -> None:
        """Track active_stylus_ap501u: verify elden-pen=1 requires EldenPen marker & rejects invalid values."""
        blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertEqual(errs, [], f"Unexpected pen gate errors: {errs}")

        stripped = blob.replace(b"EldenPen: Lenovo AP501U SPI HID\x00", b"\x00" * 32)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(stripped)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("EldenPen:" in e for e in errs), f"Expected missing EldenPen marker error, got: {errs}")

        extra = [
            "elden-pen=2" if t == "elden-pen=1" else t
            for t in self.cfg["profiles"]["gpu_touch_wifi_usb_s4b6b_audio"]["extra_boot_args"]
        ]
        bad_args = " ".join(self.cfg["modules"]["required_boot_args"] + extra + ["erhai-boot-guard=300"])
        bad_blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_s4b6b_audio", boot_args_override=bad_args)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(bad_blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("unsupported elden-pen=2" in e for e in errs), f"Expected unsupported elden-pen error, got: {errs}")

    def test_elden_camera_c0_wl2868c_gate(self) -> None:
        """Track camera_front_gc08a8 Phase C0: verify elden-cam-probe=1 requires EldenCameraC0 RO marker."""
        blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertEqual(errs, [], f"Unexpected camera C0 gate errors: {errs}")

        stripped = blob.replace(b"EldenCameraC0: WL2868C @0x2f\x00", b"\x00" * 29)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(stripped)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("EldenCameraC0:" in e for e in errs), f"Expected missing EldenCameraC0 marker error, got: {errs}")

        extra = [
            "elden-cam-probe=2" if t == "elden-cam-probe=1" else t
            for t in self.cfg["profiles"]["gpu_touch_wifi_usb_s4b6b_audio"]["extra_boot_args"]
        ]
        bad_args = " ".join(self.cfg["modules"]["required_boot_args"] + extra + ["erhai-boot-guard=300"])
        bad_blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_s4b6b_audio", boot_args_override=bad_args)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(bad_blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("unsupported elden-cam-probe=2" in e for e in errs), f"Expected unsupported elden-cam-probe error, got: {errs}")

    def test_elden_camera_gc08a8_board_contract_and_pin_isolation(self) -> None:
        """Pitfall #33 (CAMERA_GC08A8_SPEC.md): verify TB322FC WL2868C + front GC08A8 board contract & zero pin collision."""
        board = tomllib.loads((REPO_ROOT / "boards/elden/board.toml").read_text())
        cam = board["camera"]
        wl = cam["wl2868c"]
        front = cam["front"]

        # Positive hardware truth checks
        self.assertEqual(cam["shared_i2c_owner"], "ErhaiBacklight")
        self.assertEqual(wl["address"], 0x2F)
        self.assertEqual(wl["chip_id_reg"], 0x00)
        self.assertEqual(wl["chip_id"], 0x82)
        self.assertEqual(wl["ldo_enable_reg"], 0x0E)
        self.assertEqual(wl["sys_enable_bit"], 7)
        self.assertEqual(wl["writable_regs"], [0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0E])
        self.assertEqual(wl["front_dovdd"], [7, 0x09, 37, 1800])
        self.assertEqual(wl["front_dvdd"], [2, 0x04, 99, 1200])
        self.assertEqual(wl["front_avdd"], [3, 0x05, 164, 2800])

        self.assertEqual(front["sensor"], "GC08A8")
        self.assertEqual(front["cci_bus"], 1)
        self.assertEqual(front["cci_master"], 1)
        self.assertEqual(front["cci_gpios"], [117, 118])
        self.assertEqual(front["address"], 0x31)
        self.assertEqual(front["chip_id_reg"], 0x03F0)
        self.assertEqual(front["chip_id"], 0x08A8)
        self.assertEqual(front["reset_gpio"], 7)
        self.assertEqual(front["mclk"], 4)
        self.assertEqual(front["mclk_gpio"], 93)
        self.assertEqual(front["mclk_hz"], 19200000)
        self.assertEqual(front["phy"], 4)
        self.assertEqual(front["lanes"], 4)
        self.assertEqual(front["link_hz"], 336000000)
        self.assertEqual(front["bayer"], "RGGB")
        self.assertEqual(front["rotation_deg"], 270)

        # C-NEG-5: Forbidden OnePlus PMIC sensor rails must stay explicitly listed & never used
        for forbidden_rail in ("ldob4", "ldoi1", "ldob11", "ldob16"):
            self.assertIn(forbidden_rail, cam["forbidden_oplus_rails"])

        # C-NEG-6: Zero GPIO overlap with audio, touch SPI, DP FSA4480, haptics, LCD bias/reset, backlight HWEN
        cam_gpios = set(cam["dedicated_gpios"])
        self.assertTrue({front["reset_gpio"], front["mclk_gpio"], *front["cci_gpios"]}.issubset(cam_gpios))
        other_subsystem_gpios = {
            4, 5, 101,                 # AW88461 SE9 I2C + WCD9395 reset
            48, 49, 50, 51, 162,       # NT36536 touch SPI + IRQ
            52, 53,                    # FSA4480 DP-0 I2C
            56, 57, 95, 99, 119, 127,  # Dual AW86937 haptics I2C + IRQ + reset
            72, 73, 98,                # LCD VSP/VSN bias + panel reset
            88,                        # AW99706 backlight HWEN
        }
        self.assertEqual(cam_gpios.intersection(other_subsystem_gpios), set())

    def test_elden_camera_gc08a8_binary_gates_and_counterexamples(self) -> None:
        """Pitfall #33 negative counterexamples C-NEG-1..4, 7, 8: binary safety gates & WL2868C zero-leak invariants."""
        base_args = (
            ["-v"]
            + list(self.cfg["modules"]["required_boot_args"])
            + list(self.cfg["profiles"]["gpu_touch_wifi_usb_s4b6b_audio"]["extra_boot_args"])
            + ["erhai-boot-guard=300"]
        )

        # Positive case: Sm8750Camera + elden-cam=1 + EldenCameraGC08A8: marker (zero SmartSens) PASSES
        ok_blob = build_synthetic_boot_bin(
            self.cfg,
            "gpu_touch_wifi_usb_s4b6b_audio",
            boot_args_override=" ".join(base_args + ["elden-cam=1"]),
            extra_blobs=[b"org.erhai.driver.Sm8750Camera\x00", b"EldenCameraGC08A8: front csiphy4\x00"],
        )
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(ok_blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertEqual(errs, [], f"Valid GC08A8 camera boot bin failed gate: {errs}")

        # C-NEG-1: Linking Sm8750Camera WITHOUT EldenCameraGC08A8: marker MUST BE BLOCKED
        neg1 = build_synthetic_boot_bin(
            self.cfg,
            "gpu_touch_wifi_usb_s4b6b_audio",
            extra_blobs=[b"org.erhai.driver.Sm8750Camera\x00"],
        )
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(neg1)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("EldenCameraGC08A8:" in e for e in errs), f"C-NEG-1 not blocked: {errs}")

        # C-NEG-2: Leaked OnePlus SmartSens / SC820CS / SC1300CS marker alongside Sm8750Camera MUST BE BLOCKED
        for bad_tok in (b"SC820CS\x00", b"sc1300cs\x00", b"SmartSens\x00"):
            neg2 = build_synthetic_boot_bin(
                self.cfg,
                "gpu_touch_wifi_usb_s4b6b_audio",
                boot_args_override=" ".join(base_args + ["elden-cam=1"]),
                extra_blobs=[b"org.erhai.driver.Sm8750Camera\x00", b"EldenCameraGC08A8: front\x00", bad_tok],
            )
            with tempfile.TemporaryDirectory() as td:
                p = Path(td) / "BOOT.BIN"
                p.write_bytes(neg2)
                errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
                self.assertTrue(any("BANNED OnePlus camera sensor marker" in e for e in errs), f"C-NEG-2 ({bad_tok!r}) not blocked: {errs}")

        # C-NEG-3: elden-cam=1 WITHOUT Sm8750Camera driver MUST BE BLOCKED
        neg3 = build_synthetic_boot_bin(
            self.cfg,
            "gpu_touch_wifi_usb_s4b6b_audio",
            boot_args_override=" ".join(base_args + ["elden-cam=1"]),
        )
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(neg3)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("elden-cam=1 requires org.erhai.driver.Sm8750Camera" in e for e in errs), f"C-NEG-3 not blocked: {errs}")

        # C-NEG-4: Unsupported elden-cam=2 (unverified rear/dual-cam) MUST BE BLOCKED
        neg4 = build_synthetic_boot_bin(
            self.cfg,
            "gpu_touch_wifi_usb_s4b6b_audio",
            boot_args_override=" ".join(base_args + ["elden-cam=2"]),
            extra_blobs=[b"org.erhai.driver.Sm8750Camera\x00", b"EldenCameraGC08A8: front\x00"],
        )
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(neg4)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("unsupported elden-cam=2" in e for e in errs), f"C-NEG-4 not blocked: {errs}")

        # C-NEG-7 & C-NEG-8: WL2868C zero-leak & register-allowlist protocol invariants
        board = tomllib.loads((REPO_ROOT / "boards/elden/board.toml").read_text())
        allowed_wregs = set(board["camera"]["wl2868c"]["writable_regs"])

        def wl2868c_idle_valid(ldo_en: int) -> bool:
            return (ldo_en & 0x7F) == 0

        def wl2868c_state_legal(ldo_en: int) -> bool:
            return not ((ldo_en & 0x7F) != 0 and (ldo_en & 0x80) == 0)

        self.assertTrue(wl2868c_idle_valid(0x80))   # Verified live baseline on c7af8daa
        self.assertTrue(wl2868c_idle_valid(0x00))
        self.assertFalse(wl2868c_idle_valid(0xC6))  # C-NEG-7a: front LDO7/2/3 still on at sleep/idle!
        self.assertFalse(wl2868c_state_legal(0x46)) # C-NEG-7b: SYS_ENABLE=0 with LDO bits active!
        self.assertTrue(wl2868c_state_legal(0xC6))  # Active front stream (SYS_ENABLE=1 + LDO7/2/3)
        self.assertNotIn(0x00, allowed_wregs)       # C-NEG-8: Chip ID reg read-only
        self.assertNotIn(0x01, allowed_wregs)       # C-NEG-8: OCP/discharge reg forbidden
        self.assertNotIn(0x02, allowed_wregs)       # C-NEG-8: Discharge reg forbidden
        self.assertIn(0x0E, allowed_wregs)

    def test_dpu_portrait_hidpi_pack_and_axes_redline(self) -> None:
        """Pitfall #34 guard: builder pack script must derive ELDEN_HIDPI_PORTRAIT and verify_release must block rotate=0 + a+x-y-z."""
        pack_sh = (REPO_ROOT / "scripts/builder/elden-pack-boot.sh").read_text()
        self.assertIn("ELDEN_HIDPI_PORTRAIT", pack_sh)
        self.assertIn('assembly["compute_boot_args"]', pack_sh)
        self.assertIn('ELDEN_HIDPI_PORTRAIT={int(portrait)}', pack_sh)
        self.assertIn('ELDEN_HIDPI_PORTRAIT="$ELDEN_HIDPI_PORTRAIT"', pack_sh)

        base_args = (
            ["-v"]
            + list(self.cfg["modules"]["required_boot_args"])
            + list(self.cfg["profiles"]["gpu_touch_wifi_usb_s4b6b_dpuflip"]["extra_boot_args"])
            + ["erhai-boot-guard=300"]
        )
        inverted_args = [
            "sm8750-sensors-axes=a+x-y-z" if a.startswith("sm8750-sensors-axes=") else a
            for a in base_args
        ]
        bad_blob = build_synthetic_boot_bin(
            self.cfg,
            "gpu_touch_wifi_usb_s4b6b_dpuflip",
            boot_args_override=" ".join(inverted_args),
            extra_blobs=[b"EldenCameraGC08A8: front\x00"],
        )
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(bad_blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_dpuflip")
            self.assertTrue(any("sm8750-sensors-axes=a+x-y-z" in e for e in errs), f"Inverted a+x-y-z not blocked: {errs}")

    def test_charge_limit_comment_only_boot_arg_is_blocked(self) -> None:
        """Pitfall #36 guard: comment-only elden-charge-ctrl mention or missing 45C thermal hold must fail check_elden_charge_limit_patch."""
        patch_text = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        self.assertEqual(vr.check_elden_charge_limit_patch(patch_text), [])

        # Counterexample 1: comment mentions elden-charge-ctrl, but active PE_parse_boot_argn call is stripped
        broken_parse = patch_text.replace(
            'PE_parse_boot_argn("elden-charge-ctrl"',
            '// removed parse for elden-charge-ctrl',
        )
        errs1 = vr.check_elden_charge_limit_patch(broken_parse)
        self.assertTrue(
            any('PE_parse_boot_argn("elden-charge-ctrl"' in e for e in errs1),
            f"Comment-only elden-charge-ctrl must be rejected: {errs1}",
        )

        # Counterexample 2: thermal hold hysteresis removed from EldenChargeLimit.h
        broken_therm = patch_text.replace("evaluateThermalHold(", "disabledThermalHold(")
        errs2 = vr.check_elden_charge_limit_patch(broken_therm)
        self.assertTrue(
            any("evaluateThermalHold(" in e for e in errs2),
            f"Missing evaluateThermalHold must be rejected: {errs2}",
        )

        # Counterexample 3: Option 2A prop=24 value!=0 refusal stripped from BatteryBattmgr.c
        broken_val = patch_text.replace(
            "PbmPropBattChgCtrlEn && value != 0u) return -2",
            "PbmPropBattChgCtrlEn && value != 99u) return -2",
        )
        errs3 = vr.check_elden_charge_limit_patch(broken_val)
        self.assertTrue(
            any("value != 0u refusal" in e for e in errs3),
            f"Stripped prop=24 value!=0 refusal must be rejected: {errs3}",
        )

        # Counterexample 4: Lenovo OEM 0x61 SET smuggled into BatteryWire.h
        broken_61 = patch_text.replace(
            "op == PBM_OP_LENOVO_GET)",
            "op == PBM_OP_LENOVO_GET || op == 0x61)",
        )
        errs4 = vr.check_elden_charge_limit_patch(broken_61)
        self.assertTrue(
            any("0x61 SET" in e for e in errs4),
            f"Lenovo 0x61 SET in BatteryWire.h must be rejected: {errs4}",
        )

        # Counterexample 5: auto-clearing BATT_CHG_CTRL_EN unconditionally on boot
        broken_boot = patch_text.replace(
            "static bool eldenFwCtrlClearReq;",
            "static bool eldenFwCtrlClearReq = true;",
        )
        errs5 = vr.check_elden_charge_limit_patch(broken_boot)
        self.assertTrue(
            any("never auto-write on boot" in e for e in errs5),
            f"Auto-write on boot must be rejected: {errs5}",
        )

    def test_elden_wcd9395_mic_binary_gate_and_patch_invariants(self) -> None:
        """Pitfall #37 guard: elden-audio-mic binary gate + GPIO-101 reset retry + raw PCM peak telemetry."""
        base_args = (
            ["-v"]
            + list(self.cfg["modules"]["required_boot_args"])
            + list(self.cfg["profiles"]["gpu_touch_wifi_usb_s4b6b_audio"]["extra_boot_args"])
            + ["erhai-boot-guard=300"]
        )
        bad_mode_args = [
            "elden-audio-mic=2" if a.startswith("elden-audio-mic=") else a
            for a in base_args
        ]
        if "elden-audio-mic=2" not in bad_mode_args:
            bad_mode_args.append("elden-audio-mic=2")
        bad_mode_blob = build_synthetic_boot_bin(
            self.cfg,
            "gpu_touch_wifi_usb_s4b6b_audio",
            boot_args_override=" ".join(bad_mode_args),
        )
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(bad_mode_blob)
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(any("unsupported elden-audio-mic=2" in e for e in errs), f"elden-audio-mic=2 not blocked: {errs}")

        patch_text = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        ch_sec = vr._extract_patch_section(patch_text, "drivers/soc/audio-input/CaptureHardware.cpp")
        self.assertIsNotNone(ch_sec, "Patch missing CaptureHardware.cpp")
        self.assertIn("pulseReset", ch_sec or "")
        self.assertGreaterEqual((ch_sec or "").count("pulseReset();"), 2, "CaptureHardware.cpp must retry GPIO-101 reset on latch")

        cp_sec = vr._extract_patch_section(patch_text, "drivers/soc/audio/CapturePipeline.cpp")
        self.assertIsNotNone(cp_sec, "Patch missing CapturePipeline.cpp")
        for tok in ("CaptureRawPeakCh0", "CaptureRawPeakCh1", "CaptureRawNonZeroFrames"):
            self.assertIn(tok, cp_sec or "", f"CapturePipeline.cpp missing TCC-independent raw PCM telemetry {tok}")

    def test_elden_camera_c1_mclk4_and_egpio_invariants(self) -> None:
        """Pitfall #38 guard: lock SM8750 GC08A8 C1 EGPIO_ENABLE, MXC/MMCX votes, HW_CLK_CTRL bit 20 clear, and SLEEP_CLK."""
        patch_text = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        ec_sec = vr._extract_patch_section(patch_text, "drivers/soc/camera/EldenCamera.cpp")
        self.assertIsNotNone(ec_sec, "Patch missing drivers/soc/camera/EldenCamera.cpp")
        for tok in (
            "sm8750_mm_votes_update",
            "SM8750_MM_MXC",
            "SM8750_MM_MMCX",
            "if (origCfg & (1u << 11)) c |= (1u << 12);",
            "(1u << 20)",
            "kMclkSleep = 0x40f8u",
        ):
            self.assertIn(tok, ec_sec or "", f"EldenCamera.cpp missing Camera C1 hardware contract: {tok}")

    def test_v0141_opd2415_variant_removed_and_profile_module_closure(self) -> None:
        """Pitfall #39 guard: keep pure Lenovo tb322fc Wi-Fi pins free of opd2415 and enforce profile dependency closure."""
        elden_bt = (REPO_ROOT / "boards/elden/board.toml").read_text()
        elden_pins = (REPO_ROOT / "boards/elden/pins/vendor-firmware.lock.toml").read_text()
        self.assertNotIn("opd2415/bdwlan.elf", elden_bt)
        self.assertNotIn("opd2415/bdwlan.elf", elden_pins)

        for pname, prof in self.cfg["profiles"].items():
            mods = set(prof.get("modules", []))
            extra = set(prof.get("extra_boot_args", []))
            if "Sm8750Wifi" in mods:
                self.assertIn("Sm8750WifiEthernet", mods, f"Profile '{pname}' has Sm8750Wifi without Sm8750WifiEthernet")
                self.assertIn("SoftwareAES", mods, f"Profile '{pname}' has Sm8750Wifi without SoftwareAES")
            if "native-gop-display-flip=1" in extra:
                self.assertNotIn("native-gop-display-rotate=90", extra, f"Profile '{pname}' mixes flip=1 with rotate=90")
                self.assertNotIn("sm8750-sensors-axes=a+x-y-z", extra, f"Profile '{pname}' uses inverted portrait axes a+x-y-z")

    def _assert_host_suites_wired(self, *suites: str) -> None:
        runner = (REPO_ROOT / "scripts/run_upstream_host_tests.sh").read_text()
        for suite in suites:
            self.assertRegex(
                runner,
                rf"(?m)^\s*run_(?:cxx|cxx_noleak|c)\s+{re.escape(suite)}\b",
                f"Expected C/C++ ASan+UBSan behavioral suite '{suite}' wired in scripts/run_upstream_host_tests.sh",
            )

    def test_touch_fasttx_crc_fallback_and_pen_haptics_invariants(self) -> None:
        """Pitfall #40 guard: behavioral C++ host suites + binary BOOT.BIN gates for Touch CRC fallback, AP501U pen, and AW86937 haptics."""
        self._assert_host_suites_wired("elden_pen_host", "elden_haptics_host", "touch_wake", "touch_spi_timing")
        base_args = " ".join(self.cfg["modules"]["required_boot_args"] + ["erhai-boot-guard=300"])
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            raw_missing = build_synthetic_boot_bin(self.cfg, "minimal_9", boot_args_override=base_args + " elden-pen=1 elden-haptics=1")
            p.write_bytes(raw_missing.replace(b"EldenPen: Lenovo AP501U SPI HID", b"NoPen").replace(b"EldenHaptics: dual AW86937", b"NoHap"))
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "minimal_9")
            self.assertTrue(any("EldenPen:" in e for e in errs), f"Missing EldenPen marker not blocked: {errs}")
            self.assertTrue(any("EldenHaptics:" in e for e in errs), f"Missing EldenHaptics marker not blocked: {errs}")

    def test_elden_torch_and_sdhc_invariants(self) -> None:
        """Verify TB322FC 2-ch 0x09 500mA rear torch & SDCC2 microSD via board contract, C++ behavioral suites, and BOOT.BIN binary gates."""
        bt = tomllib.loads((REPO_ROOT / "boards/elden/board.toml").read_text())
        torch_cfg = bt["adt"]["chosen"]["erhai-torch"]["u64"]
        self.assertEqual(torch_cfg["channel-mask"], 0x09, "TB322FC rear_flash must use led-sources <1 4> mask 0x09")
        self.assertEqual(torch_cfg["max-milliamps"], 500, "TB322FC torch hard cap must stay at 500 mA (250 mA/ch)")

        self._assert_host_suites_wired("torch_core", "elden_sdhc_host")

        # Binary BOOT.BIN gate: enforce EldenTorch: and EldenSdhc: markers when boot-args/kexts are active
        base_args = " ".join(self.cfg["modules"]["required_boot_args"] + ["erhai-boot-guard=300", "sm8750-torch=2", "elden-sdhc=1"])
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            ok_blob = build_synthetic_boot_bin(
                self.cfg, "minimal_9", boot_args_override=base_args, extra_blobs=[b"org.erhai.driver.Sm8750Torch\x00"]
            )
            p.write_bytes(ok_blob)
            self.assertEqual(vr.check_boot_bin(p, self.cfg, "minimal_9")[0], [])

            p.write_bytes(ok_blob.replace(b"EldenTorch:", b"NoTorch:").replace(b"EldenSdhc:", b"NoSdhc:"))
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "minimal_9")
            self.assertTrue(any("EldenTorch:" in e for e in errs), f"Missing EldenTorch marker not blocked: {errs}")
            self.assertTrue(any("EldenSdhc:" in e for e in errs), f"Missing EldenSdhc marker not blocked: {errs}")

    def test_keystore_empty_password_host_suite_wired(self) -> None:
        """Verify platform_keystore C++ ASan+UBSan suite (incl. empty-password ShadowHash unlock) is wired in run_upstream_host_tests.sh."""
        self._assert_host_suites_wired("platform_keystore")
        ks_test = self._file_section("drivers/common/platform/tests/keystore.cpp")
        self.assertIn('sample("Empty")', ks_test, "keystore.cpp missing Empty password behavioral regression case")

    def test_elden_camera_c2_invariants(self) -> None:
        """Verify GC08A8 Phase C2 CAMSS/SMMU/zero-SmartSens invariants in modular patches."""
        patch_text = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        cam_cpp = vr._extract_patch_section(patch_text, "drivers/soc/camera/EldenCamera.cpp") or ""
        cam_c2 = vr._extract_patch_section(patch_text, "drivers/soc/camera/EldenCamssC2.h") or ""
        cam_regs = vr._extract_patch_section(patch_text, "drivers/soc/camera/Gc08a8Regs.h") or ""
        for tok in ("EldenCameraGC08A8:", "EldenCamC2:", "elden-cam-c2", "elden-cam-c2-thumb", "voteCsiphyRailsOn", "ldoi3", "ldog3"):
            self.assertIn(tok, cam_cpp, f"EldenCamera.cpp missing C2 invariant: {tok}")
        for tok in ("kCsiphy4Base", "kCsidLite0Base", "kTfeLite0Base", "0x113acu", "csiphySettle", "quarantineDma", "releaseRoute"):
            self.assertIn(tok, cam_c2, f"EldenCamssC2.h missing C2 invariant: {tok}")
        for tok in ("kGc08a8InitRegs", "kGc08a8Mode3264x2448Regs", "kRaw10FrameBytes"):
            self.assertIn(tok, cam_regs, f"Gc08a8Regs.h missing register table invariant: {tok}")
        for bad in ("SC820CS", "sc820cs", "SC1300CS", "sc1300cs", "SmartSens"):
            self.assertNotIn(bad, cam_cpp, f"EldenCamera.cpp must not reference {bad}")
            self.assertNotIn(bad, cam_c2, f"EldenCamssC2.h must not reference {bad}")
            self.assertNotIn(bad, cam_regs, f"Gc08a8Regs.h must not reference {bad}")

    def test_elden_camera_c3_cmio_invariants(self) -> None:
        """Verify Front GC08A8 + Rear S5KJNS ABI v2 live streaming, ISP highlight recovery & Lenovo CMIO invariants."""
        patch_text = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        cam_cpp = vr._extract_patch_section(patch_text, "drivers/soc/camera/EldenCamera.cpp") or ""
        cam_c2 = vr._extract_patch_section(patch_text, "drivers/soc/camera/EldenCamssC2.h") or ""
        s5k_h = vr._extract_patch_section(patch_text, "drivers/soc/camera/S5kjns.h") or ""
        s5k_regs = vr._extract_patch_section(patch_text, "drivers/soc/camera/S5kjnsRegs.h") or ""
        isp_h = vr._extract_patch_section(patch_text, "drivers/soc/camera/ErhaiCameraIsp.h") or ""
        wl_h = vr._extract_patch_section(patch_text, "drivers/board/erhai/backlight/EldenWl2868c.h") or ""
        ext_m = vr._extract_patch_section(patch_text, "userland/camera-extension/ErhaiCameraExtension.m") or ""
        ext_build = vr._extract_patch_section(patch_text, "userland/camera-extension/build.py") or ""
        for tok in (
            "Sm8750CameraUserClient",
            "kSm8750CameraRGGB",
            "kSm8750CameraGRBG",
            "org.erhai.camera.client",
            "EldenCamLiveReady",
            "EldenCamLive:",
            "EldenCameraS5KJNS:",
            "kSm8750CameraFront",
            "kSm8750CameraRear",
            "ldof1",
            "gSequenceLock",
        ):
            self.assertIn(tok, cam_cpp, f"EldenCamera.cpp missing dual-cam live ABI v2 invariant: {tok}")
        for tok in ("runLiveC2", "runLiveSensor", "rearSpec", "aeComputeNext", "aeBandLines", "ops.msleep(1u)", "kMaxArenaBytes  = 36u << 20", "kCsiphy3Base"):
            self.assertIn(tok, cam_c2, f"EldenCamssC2.h missing dual-cam live/AE invariant: {tok}")
        for tok in ("kExpectedChipId = 0x38eeu", "kI2cAddr        = 0x56u", "kRaw10Stride    = 5104u", "probeRear"):
            self.assertIn(tok, s5k_h, f"S5kjns.h missing rear sensor invariant: {tok}")
        for tok in ("kS5kjnsResetRegs", "kS5kjnsInitRegs", "kS5kjnsMode4080x3072Regs"):
            self.assertIn(tok, s5k_regs, f"S5kjnsRegs.h missing register table: {tok}")
        self.assertIn("erhaiIspShadePixelCcmFull", isp_h, "ErhaiCameraIsp.h missing highlight-clip recovery")
        self.assertIn("powerOnRear", wl_h, "EldenWl2868c.h missing rear rail sequencer")
        for tok in ("ERHAI_BOARD_ELDEN", "Lenovo Legion Y700 Gen 4", "Legion Y700 Camera", '"Lenovo"'):
            self.assertIn(tok, ext_m, f"ErhaiCameraExtension.m missing dual-cam Lenovo branding: {tok}")
        self.assertIn("ERHAI_BOARD_ELDEN=1", ext_build)
        self.assertIn("Lenovo Legion Y700 Gen 4", ext_build)
        for bad in ("SC820CS", "sc820cs", "SC1300CS", "sc1300cs", "SmartSens"):
            self.assertNotIn(bad, s5k_h)
            self.assertNotIn(bad, s5k_regs)

    def test_camera_wake_interlocks(self) -> None:
        """Pitfall #114. A rejected calibration read never powered the sensor."""
        for series in ("v0.17.0-elden", "v1.0.0-elden", "v1.1.0-elden"):
            with self.subTest(series=series):
                patch = vr.load_elden_patch_text(REPO_ROOT / "patches" / series)
                camera = vr._extract_patch_section(patch, "drivers/soc/camera/EldenCamera.cpp") or ""
                read = camera.split("Sm8750CameraUserClient::readEepromMethod(", 1)[1]
                busy = read.split("if (busy2)", 1)[1].split("if (gBacklightService)", 1)[0]
                self.assertIn("IOLockUnlock(gSequenceLock)", busy)
                self.assertIn("IOFreeData(buf, wantBytes)", busy)
                self.assertIn("return kIOReturnBusy", busy)
                self.assertNotIn("markCameraUnsafe", busy)
                self.assertEqual(read.count("markCameraUnsafe("), 1)
                self.assertLess(read.index("dumpReadOnly("), read.index("if (!dr.zeroLeak) markCameraUnsafe("))
                self.assertIn("gLiveStop || gSuspended || gHardwareUnsafe", camera)
                self.assertIn('setProperty("EldenCamHardwareUnsafe", kOSBooleanTrue)', camera)
                self.assertIn('setProperty("EldenCamLiveReady", kOSBooleanFalse)', camera)

    def test_board_asmb_sip_parity_with_csrutil_disabled(self) -> None:
        """Pitfall #41 guard: top-level boards/elden/board.toml must set lp-sip1/2/3 + lp-smb1 for csrutil parity (and not be duplicated in patch)."""
        bt = tomllib.loads((REPO_ROOT / "boards/elden/board.toml").read_text())
        asmb = bt["adt"]["chosen"]["asmb"]
        self.assertEqual(asmb["u64"]["lp-sip0"], 0x6F)
        for key in ("lp-sip1", "lp-sip2", "lp-sip3", "lp-smb1"):
            self.assertEqual(asmb["u32"].get(key), 1, f"boards/elden/board.toml [adt.chosen.asmb.u32] missing {key} = 1")
        patch_text = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        self.assertIsNone(
            vr._extract_patch_section(patch_text, "boards/elden/board.toml"),
            "boards/elden/board.toml must live only at repo top level (Single Source of Truth), not duplicated in patch",
        )

    def test_refreshd_dynamic_lockscreen_display_config_sync_invariants(self) -> None:
        """Pitfall #42 guard: elden-refreshd dynamically mirrors DisplayAnyUserSets to DisplaySets & root ByHost with periodic cfprefsd convergence and zero hardcoded resolutions."""
        src = (REPO_ROOT / "tools/EldenStatus/elden-refreshd.swift").read_text()
        for tok in (
            'kWsDisplayDomain   = "com.apple.windowserver.displays"',
            'gGopService.property("IOMFBUUID" as CFString)',
            'func syncLockscreenDisplayConfigIfNeeded()',
            '"DisplayAnyUserSets" as CFString',
            '"DisplaySets" as CFString',
            "kCFPreferencesAnyUser",
            "kCFPreferencesCurrentUser",
            "kCFPreferencesCurrentHost",
            "CFPreferencesSetValue(",
            "CFPreferencesSynchronize(",
            'entry["UnmirrorInfo"] = targetInfo',
            "lastWsSyncCheck",
            "(now - lastWsSyncCheck) >= 2.0",
        ):
            self.assertIn(tok, src, f"elden-refreshd.swift missing dynamic display-sync invariant: {tok}")
        sync_start = src.index("func panelDisplayUUID()")
        sync_end = src.index("// MARK: - Main Loop")
        sync_block = src[sync_start:sync_end]
        for hardcoded in ("952", "1520", "1904", "3040"):
            self.assertNotIn(hardcoded, sync_block, f"Lockscreen display sync must not hardcode panel dimension {hardcoded}")

    def test_blocks_gpu_llcc_without_island_cohtest_or_power_delay(self) -> None:
        """Pitfall #43 guard: sm8750-gpu-llcc=1 requires llcc-island-live=1, gpu-cohtest=1, and power-delay>=20."""
        base_args = (
            "sheng-smp=1 pstore-console=0xc2000000 pstore-console-size=0x200000 "
            "native-ufs-root=1 native-gop-display-builtin=1 sm8750-rtc=1 "
            "sm8750-rtc-sdam-offset=0xb0 erhai-boot-guard=600 "
            "erhai-boot-guard-exec=WindowServer erhai-reset-to=normal "
            "sm8750-gpu=2 sm8750-gpu-user-vm=1 sm8750-gpu-mem=paged "
            "sm8750-gpu-mem-ws-reserve-mib=1536 sm8750-gpu-idle=1 "
            "sm8750-gpu-llcc=1 sm8750-power=2"
        )
        cfg = tomllib.loads((REPO_ROOT / "config/elden_config.toml").read_text())
        cfg["profiles"]["_llcc_gpu_touch"] = {
            "builtin_display": True,
            "modules": [
                "ARMPlatformStandIn",
                "NativeUfs",
                "NativeRamBlock",
                "NativeGopDisplay",
                "Sm8750Gpu",
                "Sm8750Thermal",
                "ErhaiTouch",
            ],
            "required_bundle_ids": [
                "org.erhai.driver.ARMPlatformStandIn",
                "org.erhai.driver.NativeUfs",
                "org.erhai.driver.NativeRamBlock",
                "org.erhai.driver.NativeGopDisplay",
                "org.erhai.driver.Sm8750Gpu",
                "org.erhai.driver.Sm8750Thermal",
                "org.erhai.driver.ErhaiTouch",
            ],
            "require_lenovo_zap": True,
            "require_touch_fw": True,
            "extra_boot_args": [],
        }
        fw = cfg["firmware"]
        req_blobs = (
            b"org.erhai.driver.ARMPlatformStandIn\x00"
            b"org.erhai.driver.NativeUfs\x00"
            b"org.erhai.driver.NativeRamBlock\x00"
            b"org.erhai.driver.NativeGopDisplay\x00"
            b"org.erhai.driver.Sm8750Gpu\x00"
            b"org.erhai.driver.Sm8750Thermal\x00"
            b"org.erhai.driver.ErhaiTouch\x00"
            + bytes.fromhex(fw["zap_mbn_sha256"])
            + fw["zap_cert_marker"].encode("ascii")
            + bytes.fromhex(fw["touch_fw_sha256"])
            + fw["touch_fw_name"].encode("ascii")
        )
        with tempfile.TemporaryDirectory() as td:
            good_p = Path(td) / "good.bin"
            good_args = base_args + " sm8750-llcc-island-live=1 sm8750-gpu-cohtest=1 sm8750-power-delay=20"
            good_p.write_bytes(good_args.encode("ascii") + b"\x00" + req_blobs)
            errs, _, _ = vr.check_boot_bin(good_p, cfg, "_llcc_gpu_touch")
            self.assertEqual(errs, [], f"Valid GPU LLCC config should pass, got: {errs}")

            for label, bad_tail, expect_substr in (
                ("missing_island", " sm8750-gpu-cohtest=1 sm8750-power-delay=20", "sm8750-llcc-island-live=1"),
                ("missing_cohtest", " sm8750-llcc-island-live=1 sm8750-power-delay=20", "sm8750-gpu-cohtest=1"),
                ("short_power_delay", " sm8750-llcc-island-live=1 sm8750-gpu-cohtest=1 sm8750-power-delay=5", "sm8750-power-delay=5 < 20"),
                ("missing_power_delay", " sm8750-llcc-island-live=1 sm8750-gpu-cohtest=1", "sm8750-power-delay>=20"),
            ):
                bad_p = Path(td) / f"{label}.bin"
                bad_p.write_bytes((base_args + bad_tail).encode("ascii") + b"\x00" + req_blobs)
                errs, _, _ = vr.check_boot_bin(bad_p, cfg, "_llcc_gpu_touch")
                self.assertTrue(
                    any(expect_substr in e for e in errs),
                    f"Case {label} expected error containing '{expect_substr}', got: {errs}",
                )

    def test_touch_geni_se4_ifdis_fastskip_and_fast_spi_fallback_invariants(self) -> None:
        """Pitfall #44 guard: GENI SE4 ifdis=1 fast-skip and SE-DMA/FastSpiOps fallback covered by C++ behavioral host suites + BOOT.BIN gate."""
        self._assert_host_suites_wired("geni_spi_host", "touch_dma_host", "touch_spi_timing")
        base_args = " ".join(self.cfg["modules"]["required_boot_args"] + ["erhai-boot-guard=300", "elden-touch-dma=1"])
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            ok_blob = build_synthetic_boot_bin(
                self.cfg, "minimal_9", boot_args_override=base_args, extra_blobs=[b"org.erhai.driver.ErhaiTouch\x00"]
            )
            p.write_bytes(ok_blob)
            self.assertEqual(vr.check_boot_bin(p, self.cfg, "minimal_9")[0], [])
            p.write_bytes(ok_blob.replace(b"geni-se4-dma", b"no-se4-dma"))
            errs, _, _ = vr.check_boot_bin(p, self.cfg, "minimal_9")
            self.assertTrue(any("geni-se4-dma" in e for e in errs), f"Missing GENI SE4 DMA marker not blocked: {errs}")

    def test_perf_wifi_adapt_isp_neon_and_sdhc_no_1v8_invariants(self) -> None:
        """Pitfall #45 guard: WifiPollAdapt, ErhaiCameraIsp NEON, and EldenSdhc 3.3V-only verified via C++ behavioral host suites + 1.8V redline."""
        self._assert_host_suites_wired("wifi_poll_adapt_host", "camera_extension_isp", "elden_sdhc_host")
        sdhc = vr._extract_patch_section(self.patch_text, "drivers/common/ramblock/EldenSdhc.h") or ""
        for forbidden_1v8 in ("SIGNAL_VOLTAGE_180", "UHS_SDR104", "kHostCtrl2_1v8"):
            self.assertNotIn(forbidden_1v8, sdhc, f"EldenSdhc.h must not switch TB322FC SDCC2 to 1.8V ({forbidden_1v8})")

    def test_v0150_prebuilt_userland_board_guards_and_gop_toml(self) -> None:
        """Pitfall #46 & #47 guards: v0.15.0 boards/elden/gop.toml geometry, pre-pack wcn7860-firmware/sm8750-rotated checks, NativeUfs OTA symbol, and WifiDp WCN7851 order."""
        gop_path = REPO_ROOT / "boards/elden/gop.toml"
        self.assertTrue(gop_path.is_file(), "Missing v0.15.0 boards/elden/gop.toml")
        gop = tomllib.loads(gop_path.read_text())
        u32 = gop["arm-io"]["gop-display"]["u32"]
        u64 = gop["arm-io"]["gop-display"]["u64"]
        self.assertEqual(u32["framebuffer-width"], 1904)
        self.assertEqual(u32["framebuffer-height"], 3040)
        self.assertEqual(u32["framebuffer-stride"], 7616)
        self.assertEqual(u32["panel-width-mm"], 118)
        self.assertEqual(u32["panel-height-mm"], 189)
        self.assertEqual(u64["framebuffer-base"], 0xFC800000)
        self.assertEqual(u64["framebuffer-size"], 0x2B00000)

        fw = self.cfg["firmware"]
        self.assertEqual(fw["wifi_amss_bytes"], 6959168)
        self.assertEqual(fw["oplus_amss_bytes_banned"], 6840384)

        pack_sh = (REPO_ROOT / "scripts/builder/elden-pack-boot.sh").read_text()
        for tok in (
            "boards/elden/gop.toml",
            "wcn7860-firmware",
            "wifi_amss_bytes",
            "oplus_amss_bytes_banned",
            "sm8750-rotated",
            "ErhaiSensorsBoard.h",
        ):
            self.assertIn(tok, pack_sh, f"elden-pack-boot.sh missing Pitfall #46/#47 guard token: {tok}")

        patch_text = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        self.assertIsNone(
            vr._extract_patch_section(patch_text, "boards/elden/gop.toml"),
            "boards/elden/gop.toml must live only at repo top level, not duplicated in patch",
        )
        wf_sec = vr._extract_patch_section(patch_text, "drivers/soc/wifi/Sm8750Wifi/WifiDp.h") or ""
        for tok in ("kDpBlockIdle", "kDpBlockTcl", "decodeLinkCookie"):
            self.assertIn(tok, wf_sec, f"v0.15.0 WifiDp.h missing WCN7851 invariant: {tok}")
        ufs_sec = vr._extract_patch_section(patch_text, "drivers/soc/ufs/NativeUfs.cpp") or ""
        self.assertIn("native_ufs_esp_rw_active", ufs_sec, "v0.15.0 NativeUfs.cpp missing OTA lease export")

    def test_display_input_routing(self) -> None:
        self._assert_host_suites_wired("usb_host_mux", "touch_display_sync")
        patch = vr.load_elden_patch_text(REPO_ROOT / "patches/v1.0.0-elden")
        usb = vr._extract_patch_section(patch, "drivers/soc/usb/host/Sm8750UsbHost/Sm8750UsbHost.cpp")
        self.assertIn("decideMuxTarget(policy, true, snap1, snap2, shown.lanes != 0, allowShortDev)", usb)
        self.assertIn("handoffNeedsReclaimRecovery(st)", usb)
        self.assertIn("shouldRetryDeviceReclaim(gDeviceReclaimPending", usb)
        self.assertIn("snap1.usbEnumerated = usbDevices(&vidPid) != 0", usb)
        self.assertIn("muxDec.deadline(session, session2)", usb)
        self.assertIn("testDisplayPortAndMouse();", patch)
        self.assertIn("testExternalDisplayPublishesFirst();", patch)
        pwr = vr._extract_patch_section(patch, "drivers/soc/power/ErhaiPower.cpp") or ""
        self.assertIn("UsbcPresence::mapPhysical", pwr)
        check = (REPO_ROOT / "scripts/tablet_selfcheck.py").read_text()
        self.assertIn("ioreg -rk sm8750-display-power-messages", check)
        self.assertNotIn("grep IOMFBUUID | head", check)

    def test_dpu_ext_vig_and_nv12_invariants(self) -> None:
        self._assert_host_suites_wired("dpu_external_host", "dpu_yuv_host")
        patch = vr.load_elden_patch_text(REPO_ROOT / "patches/v1.0.0-elden")
        dpu = vr._extract_patch_section(patch, "drivers/soc/display/Sm8750Dpu/DpuFlip.cpp") or ""
        dpu_h = vr._extract_patch_section(patch, "drivers/soc/display/Sm8750Dpu/DpuFlip.h") or ""
        ngd = vr._extract_patch_section(patch, "drivers/soc/display/NativeGopDisplay/NativeGopDisplay.cpp") or ""
        ext_h = vr._extract_patch_section(patch, "drivers/soc/display/NativeGopDisplay/GopExternal.h") or ""
        self.assertIn("kSm8750DpuCapsResource", dpu)
        self.assertIn("kSm8750DpuCapExtScaleReady", ngd)
        self.assertIn("needRestoreOutRect", dpu_h)
        self.assertIn("permanentRefusal", ext_h)

    def test_dp_alt_mode_dual_display_ubwc_hotplug_and_dock_sleep_invariants(self) -> None:
        """Pitfall #49 & #50 guards: DP Alt-Mode external display, FSA4480 guard, AltMode notify, and Sm8750Policy docked kIOPMSleepNow guard."""
        patch_text = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        ngd = vr._extract_patch_section(patch_text, "drivers/soc/display/NativeGopDisplay/NativeGopDisplay.cpp") or ""
        dp = vr._extract_patch_section(patch_text, "drivers/soc/dp/Sm8750Dp.cpp") or ""
        usbss = vr._extract_patch_section(patch_text, "drivers/soc/usb/host/Sm8750UsbHost/Usbss.cpp") or ""
        pol = vr._extract_patch_section(patch_text, "drivers/common/policy/Sm8750Policy/Sm8750Policy.cpp") or ""

        self.assertNotIn("NativeDpOutNub", ngd, "NativeGopDisplay.cpp must attach external display directly under AppleParavirtGPU")
        self.assertIn("EldenDpFsa4480", usbss, "Usbss.cpp missing TB322FC FSA4480 SBU mux invariant")
        self.assertIn('messageClients(kIOMessageServicePropertyChange, const_cast<char *>("AltMode"))', dp)

        for tok in ("usbHostOrDpDockActive", "sm8750-usbhost-role", "downgraded kIOPMSleepNow"):
            self.assertIn(tok, pol, f"Sm8750Policy.cpp missing Pitfall #50 docked sleep guard: {tok}")

    def test_dpu_vsync_irq_off_no_iolog_invariant(self) -> None:
        """Pitfall #51 guard: Sm8750Dpu irqLive() must run irqLiveLocked() inside withIntrLock (interrupts disabled) without calling note()/vlog()/IOLog()."""
        patch_text = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        dpu = vr._extract_patch_section(patch_text, "drivers/soc/display/Sm8750Dpu/DpuFlip.cpp") or ""
        # Extract active (added/context) lines of DpuFlip.cpp
        active_lines = [
            l[1:] if l.startswith("+") and not l.startswith("+++") else (l[1:] if l.startswith(" ") else l)
            for l in dpu.splitlines()
            if not (l.startswith("-") and not l.startswith("---"))
        ]
        active = "\n".join(active_lines)
        self.assertIn("irqLiveLocked(", active, "DpuFlip.cpp missing Pitfall #51 irqLiveLocked() helper")
        self.assertIn("withIntrLock([&] { live = irqLiveLocked(", active, "irqLive() must call irqLiveLocked() under withIntrLock")
        self.assertNotIn("&& gHw.irqLive();", active, "vsyncFunction() must NOT call logging irqLive() under withIntrLock")

        # Verify irqLiveLocked() itself never calls note()/vlog()/IOLog()
        m_locked = re.search(r"bool irqLiveLocked\([^)]*\)\s*\{(.*?)\n  \}", active, re.S)
        self.assertIsNotNone(m_locked, "Could not locate irqLiveLocked() body in DpuFlip.cpp")
        locked_body = m_locked.group(1)
        for bad in ("note(", "vlog(", "IOLog("):
            self.assertNotIn(bad, locked_body, f"irqLiveLocked() must NEVER call {bad} while interrupts are disabled")

    def test_ufs_write_booster_runtime_only_and_resume_invariants(self) -> None:
        """Pitfall #52 guard: NativeUfs WriteBooster behavioral C++ suite (runtime flags 0x0e/0x0f/0x10,
        Hibern8 resume restore, EOL refusal) + BOOT.BIN binary gate checks."""
        self._assert_host_suites_wired("ufs_write_booster")
        # Binary gate checks for native-ufs-wb=1/2/3.
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            base_args = " ".join(
                self.cfg["modules"]["required_boot_args"]
                + ["erhai-boot-guard=300", "native-ufs-suspend=1", "native-ufs-wb=1"]
            )
            p.write_bytes(
                b"org.erhai.driver.ARMPlatformStandIn\0org.erhai.driver.NativeUfs\0"
                b"org.erhai.driver.NativeRamBlock\0org.erhai.driver.NativeGopDisplay\0"
                b"org.erhai.driver.Sm8750Gpu\0"
                + base_args.encode("ascii")
                + b"\0"
            )
            berrs, _, _ = vr.check_boot_bin(p, self.cfg, "minimal_9")
            self.assertTrue(any("NativeUfs: wb" in e for e in berrs), f"Missing WB marker not blocked: {berrs}")
            self.assertTrue(any("UfsWbResumeChecks" in e for e in berrs), f"Missing resume check not blocked: {berrs}")
            p.write_bytes(p.read_bytes() + b"NativeUfs: wb\0UfsWbResumeChecks\0")
            berrs2, _, _ = vr.check_boot_bin(p, self.cfg, "minimal_9")
            self.assertEqual(berrs2, [], f"Valid WB BOOT.BIN rejected: {berrs2}")
            bad_p = Path(td) / "BOOT_BAD.BIN"
            bad_p.write_bytes(p.read_bytes().replace(b"native-ufs-wb=1", b"native-ufs-wb=3"))
            berrs3, _, _ = vr.check_boot_bin(bad_p, self.cfg, "minimal_9")
            self.assertTrue(any("unsupported native-ufs-wb=3" in e for e in berrs3), f"Bad wb mode not blocked: {berrs3}")

    def test_elden_camera_gt9764_af_and_ro_eeprom_invariants(self) -> None:
        """Pitfall #53 guard: Rear GT9764 VCM AF + compile-time RO EEPROM + Chromatix/Cal behavioral C++ suites & BOOT.BIN gate."""
        self._assert_host_suites_wired(
            "elden_camera_af_host",
            "elden_camera_eeprom_cal_host",
            "elden_camera_chromatix_host",
        )
        # Binary gate checks for elden-cam-af=1 / 2.
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            base_args = " ".join(
                self.cfg["modules"]["required_boot_args"]
                + ["erhai-boot-guard=300", "elden-cam=1", "elden-cam-c2=1", "elden-cam-af=1"]
            )
            base_blob = (
                b"org.erhai.driver.ARMPlatformStandIn\0org.erhai.driver.NativeUfs\0"
                b"org.erhai.driver.NativeRamBlock\0org.erhai.driver.NativeGopDisplay\0"
                b"org.erhai.driver.Sm8750Gpu\0org.erhai.driver.Sm8750Camera\0"
                b"EldenCameraGC08A8:\0EldenCamC2:\0"
                + base_args.encode("ascii")
                + b"\0"
            )
            p.write_bytes(base_blob)
            berrs, _, _ = vr.check_boot_bin(p, self.cfg, "minimal_9")
            self.assertTrue(any("EldenCameraGT9764:" in e for e in berrs), f"Missing GT9764 marker not blocked: {berrs}")
            p.write_bytes(base_blob + b"EldenCameraGT9764:\0")
            berrs2, _, _ = vr.check_boot_bin(p, self.cfg, "minimal_9")
            self.assertEqual(berrs2, [], f"Valid cam-af BOOT.BIN rejected: {berrs2}")
            bad_p = Path(td) / "BOOT_BAD.BIN"
            bad_p.write_bytes(p.read_bytes().replace(b"elden-cam-af=1", b"elden-cam-af=2"))
            berrs3, _, _ = vr.check_boot_bin(bad_p, self.cfg, "minimal_9")
            self.assertTrue(any("unsupported elden-cam-af=2" in e for e in berrs3), f"Bad cam-af mode not blocked: {berrs3}")

    def test_touch_se4_dma_smmu_safety_and_fallback_invariants(self) -> None:
        """Pitfall #54 guard: ErhaiTouch QUPv3_1 GENI SE4 SE-DMA must use Sm8750AppsSmmuGuard + dynamic Stage-1 CB
        (never CB0), never write S2CR (0x0300006e panic) on detach, and gate elden-touch-dma in verify_release.py."""
        patch_text = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        self.assertEqual(vr.check_touch_se4_dma_patch(patch_text), [])
        # Counterexample: writing S2CR inside detach() must be blocked.
        sm_sec = vr._extract_patch_section(patch_text, "drivers/board/erhai/touch/TouchDmaSmmu.h") or ""
        bad_sm = sm_sec.replace("inline bool detach(", "inline bool detach(/*s2crOffset(p.slot)*/", 1)
        errs = vr.check_touch_se4_dma_patch(patch_text.replace(sm_sec, bad_sm, 1))
        self.assertTrue(any("S2CR" in e for e in errs), f"Expected S2CR detach block, got: {errs}")
        # Binary gate checks for elden-touch-dma=1 / 4.
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            base_args = " ".join(
                self.cfg["modules"]["required_boot_args"]
                + ["erhai-boot-guard=300", "elden-touch-dma=1"]
            )
            base_blob = (
                b"org.erhai.driver.ARMPlatformStandIn\0org.erhai.driver.NativeUfs\0"
                b"org.erhai.driver.NativeRamBlock\0org.erhai.driver.NativeGopDisplay\0"
                b"org.erhai.driver.Sm8750Gpu\0org.erhai.driver.ErhaiTouch\0"
                + base_args.encode("ascii")
                + b"\0"
            )
            p.write_bytes(base_blob)
            berrs, _, _ = vr.check_boot_bin(p, self.cfg, "minimal_9")
            self.assertTrue(any("geni-se4-dma" in e for e in berrs), f"Missing SE-DMA marker not blocked: {berrs}")
            p.write_bytes(base_blob + b"geni-se4-dma\0TouchDmaSurvey\0")
            berrs2, _, _ = vr.check_boot_bin(p, self.cfg, "minimal_9")
            self.assertEqual(berrs2, [], f"Valid touch-dma BOOT.BIN rejected: {berrs2}")
            bad_p = Path(td) / "BOOT_BAD.BIN"
            bad_p.write_bytes(p.read_bytes().replace(b"elden-touch-dma=1", b"elden-touch-dma=4"))
            berrs3, _, _ = vr.check_boot_bin(bad_p, self.cfg, "minimal_9")
            self.assertTrue(any("unsupported elden-touch-dma=4" in e for e in berrs3), f"Bad touch-dma mode not blocked: {berrs3}")

    def test_sleep_max_bootarg_typo_and_ufs_deliver_mode_invariants(self) -> None:
        """Pitfall #55 guard: reject 'sm8750-sleep-max-s=' typo and out-of-range 'native-ufs-deliver='."""
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            base_args = " ".join(
                self.cfg["modules"]["required_boot_args"]
                + ["erhai-boot-guard=300", "sm8750-sleep-max=20", "native-ufs-deliver=1"]
            )
            base_blob = (
                b"org.erhai.driver.ARMPlatformStandIn\0org.erhai.driver.NativeUfs\0"
                b"org.erhai.driver.NativeRamBlock\0org.erhai.driver.NativeGopDisplay\0"
                b"org.erhai.driver.Sm8750Gpu\0org.erhai.driver.ErhaiTouch\0"
                + base_args.encode("ascii")
                + b"\0"
            )
            p.write_bytes(base_blob)
            berrs, _, _ = vr.check_boot_bin(p, self.cfg, "minimal_9")
            self.assertEqual(berrs, [], f"Valid sleep-max + ufs-deliver BOOT.BIN rejected: {berrs}")
            typo_p = Path(td) / "BOOT_TYPO.BIN"
            typo_p.write_bytes(base_blob.replace(b"sm8750-sleep-max=20", b"sm8750-sleep-max-s=20"))
            berrs_typo, _, _ = vr.check_boot_bin(typo_p, self.cfg, "minimal_9")
            self.assertTrue(any("sm8750-sleep-max-s=" in e for e in berrs_typo), f"sleep-max-s typo not blocked: {berrs_typo}")
            bad_dlv = Path(td) / "BOOT_DLV.BIN"
            bad_dlv.write_bytes(base_blob.replace(b"native-ufs-deliver=1", b"native-ufs-deliver=3"))
            berrs_dlv, _, _ = vr.check_boot_bin(bad_dlv, self.cfg, "minimal_9")
            self.assertTrue(any("unsupported native-ufs-deliver=3" in e for e in berrs_dlv), f"Bad native-ufs-deliver=3 not blocked: {berrs_dlv}")

    def test_boot_arg_allowlist_blocks_near_miss_typos_and_presleep_safety_helper(self) -> None:
        """Pitfall #56 guard: enforce allowlist + edit-distance typo detection across ALL boot-arg prefixes and pre-sleep safety check."""
        # 1. Every profile in config/elden_config.toml must pass with zero false positives.
        all_cfg_tokens = list(self.cfg["modules"].get("required_boot_args", []))
        for pname, prof in self.cfg["profiles"].items():
            toks = list(self.cfg["modules"].get("required_boot_args", [])) + list(prof.get("extra_boot_args", []))
            self.assertEqual(vr.check_boot_arg_keys(toks), [], f"Profile '{pname}' failed boot-arg allowlist")
            all_cfg_tokens.extend(prof.get("extra_boot_args", []))
        self.assertEqual(vr.check_boot_arg_keys(all_cfg_tokens), [])

        # 2. Negative tests: misspelled keys across sm8750-*/elden-*/erhai-*/native-ufs-*/native-gop-*/ml-* MUST FAIL in check_boot_bin.
        typo_cases = (
            ("sm8750-sleep-max-s=20", "sm8750-sleep-max"),
            ("sm8750-gpu-llc=1", "sm8750-gpu-llcc"),
            ("elden-touch-dma-mhz=16000000", "elden-touch-dma-hz"),
            ("native-ufs-delver=1", "native-ufs-deliver"),
            ("native-gop-display-builitin=1", "native-gop-display-builtin"),
            ("ml-timeout-debug-acks=0", "ml-timeout-debug-ack"),
            ("erhai-boot-gaurd=300", "erhai-boot-guard"),
        )
        base_args = " ".join(self.cfg["modules"]["required_boot_args"] + ["erhai-boot-guard=300"])
        base_drivers = (
            b"org.erhai.driver.ARMPlatformStandIn\0org.erhai.driver.NativeUfs\0"
            b"org.erhai.driver.NativeRamBlock\0org.erhai.driver.NativeGopDisplay\0"
            b"org.erhai.driver.Sm8750Gpu\0"
        )
        with tempfile.TemporaryDirectory() as td:
            for bad_tok, expected_hint in typo_cases:
                with self.subTest(typo=bad_tok):
                    p = Path(td) / "BOOT.BIN"
                    p.write_bytes(base_drivers + f"{base_args} {bad_tok}\0".encode("ascii"))
                    errs, _, _ = vr.check_boot_bin(p, self.cfg, "minimal_9")
                    self.assertTrue(
                        any(bad_tok.split("=")[0] in e and expected_hint in e for e in errs),
                        f"Typo '{bad_tok}' not caught with hint '{expected_hint}': {errs}",
                    )

        # 3. Pre-sleep safety check helper in both verify_release.py and scripts/tablet_selfcheck.py
        sc_spec = importlib.util.spec_from_file_location("pub_tablet_selfcheck", REPO_ROOT / "scripts/tablet_selfcheck.py")
        assert sc_spec and sc_spec.loader
        sc = importlib.util.module_from_spec(sc_spec)
        sc_spec.loader.exec_module(sc)

        ok, msg = sc.parse_and_assert_pre_sleep_safety(
            "sheng-smp=1 sm8750-sleep=1 sm8750-sleep-state=3 sm8750-sleep-max=20",
            "on; state 3, poll 250 ms, wake mask 0x1, max 20 s; suspends 0",
        )
        self.assertTrue(ok, f"Valid pre-sleep state rejected: {msg}")

        # Real #130 failure mode: typo sm8750-sleep-max-s=20 leaving live max 0 s
        for label, bargs, sysctl_str, expect_sub in (
            (
                "real_130_typo_max_0",
                "sheng-smp=1 sm8750-sleep=1 sm8750-sleep-max-s=20",
                "on; state 3, poll 250 ms, wake mask 0x1, max 0 s;",
                "sm8750-sleep-max-s",
            ),
            (
                "missing_sleep_max",
                "sheng-smp=1 sm8750-sleep=1 sm8750-sleep-state=3",
                "on; state 3, poll 250 ms, wake mask 0x1, max 0 s;",
                "missing from boot-args",
            ),
            (
                "zero_sleep_max",
                "sheng-smp=1 sm8750-sleep=1 sm8750-sleep-max=0",
                "on; state 3, poll 250 ms, wake mask 0x1, max 0 s;",
                "must be > 0",
            ),
            (
                "live_sysctl_zero",
                "sheng-smp=1 sm8750-sleep=1 sm8750-sleep-max=20",
                "on; state 3, poll 250 ms, wake mask 0x1, max 0 s;",
                "max 0 s",
            ),
            (
                "sleep_disabled",
                "sheng-smp=1 sm8750-sleep=1 sm8750-sleep-max=20",
                "off; state 3, poll 250 ms, wake mask 0x1, max 20 s;",
                "not 'on;'",
            ),
        ):
            with self.subTest(case=label):
                ok_bad, msg_bad = sc.parse_and_assert_pre_sleep_safety(bargs, sysctl_str)
                self.assertFalse(ok_bad, f"Pre-sleep safety case '{label}' should have FAILED")
                self.assertIn(expect_sub, msg_bad)

    def test_cross_doc_drift_gate_blocks_stale_counts_sha_and_cli_syntax(self) -> None:
        """Pitfall #57 guard: cross-doc consistency gate catches stale SHA-8, pitfall/patch counts, CLI syntax, and DEVELOPERS.zh bloat without locking fragile unit-test/experiment counts."""
        import shutil
        checker_path = REPO_ROOT / "scripts/check_docs_and_pitfalls.py"
        cspec = importlib.util.spec_from_file_location("check_docs_drift", checker_path)
        assert cspec and cspec.loader
        checker = importlib.util.module_from_spec(cspec)
        cspec.loader.exec_module(checker)

        _, latest_kg, exp_errs = checker.parse_experiments_jsonl(REPO_ROOT / "config/experiments.jsonl")
        self.assertEqual(exp_errs, [])
        reg = tomllib.loads((REPO_ROOT / "config/pitfall_registry.toml").read_text())
        pitfall_count = len(reg["pitfalls"])
        patch_file_count = checker.count_patch_files(REPO_ROOT)

        # Clean repo MUST pass (including bloat caps)
        self.assertEqual(checker.check_doc_bloat_caps(REPO_ROOT), [])
        self.assertEqual(
            checker.check_cross_doc_consistency(
                REPO_ROOT,
                latest_kg=latest_kg,
                pitfall_count=pitfall_count,
                patch_file_count=patch_file_count,
            ),
            [],
        )

        # Inject high-value drift bugs into an isolated temp doc mirror and prove each one FAILS
        doc_rels = (
            "README.md",
            "README.en.md",
            "docs/DEVELOPERS.md",
            "docs/DEVELOPERS.zh.md",
            "docs/PERFORMANCE_OPTIMIZATION_SPEC.md",
            "docs/CAMERA_GC08A8_SPEC.md",
            "NOTICE",
            "CONTRIBUTING.md",
            "scripts/package_toolkit_release.sh",
        )
        mutations = (
            ("stale_readme_sha", "README.md", f"-elden / {latest_kg}", "-elden / 636d5575", "KNOWN_GOOD"),
            ("stale_readme_en_sha", "README.en.md", f"-elden / {latest_kg}", "-elden / 636d5575", "KNOWN_GOOD"),
            ("stale_dev_zh_pitfalls", "docs/DEVELOPERS.zh.md", f"全部 {pitfall_count} 条实机踩坑", "全部 54 条实机踩坑", "pitfall count"),
            ("stale_perf_spec_sha", "docs/PERFORMANCE_OPTIMIZATION_SPEC.md", f"Current Promoted `KNOWN_GOOD`**: `{latest_kg}`", "Current Promoted `KNOWN_GOOD`**: `636d5575`", "header sha8"),
            ("stale_perf_spec_sec4_sha", "docs/PERFORMANCE_OPTIMIZATION_SPEC.md", f"Empirical Verification Ledger (Live `{latest_kg}`)", "Empirical Verification Ledger (Live `636d5575`)", "Section 4 sha8"),
            ("stale_cam_spec_sha", "docs/CAMERA_GC08A8_SPEC.md", f"current `KNOWN_GOOD` `{latest_kg}`", "current `KNOWN_GOOD` `636d5575`", "CAMERA_GC08A8_SPEC.md"),
            ("stale_notice_patches", "NOTICE", f"8 patches, {patch_file_count} files", "8 patches, 193 files", "NOTICE"),
            ("stale_contrib_sha", "CONTRIBUTING.md", f"(`{latest_kg}`", "(`636d5575`", "CONTRIBUTING.md"),
            ("stale_pkg_release_sha", "scripts/package_toolkit_release.sh", latest_kg, "636d5575", "package_toolkit_release.sh"),
            ("bad_cli_dump_eeprom_cam", "docs/CAMERA_GC08A8_SPEC.md", "erhai-camera --dump-eeprom rear|front [OUT.bin]", "[--dump-eeprom OUT]", "CLI SYNTAX DRIFT"),
            ("bad_cli_dump_eeprom_dev", "docs/DEVELOPERS.md", "erhai-camera --dump-eeprom rear|front [OUT.bin]", "[--dump-eeprom OUT]", "CLI SYNTAX DRIFT"),
        )
        with tempfile.TemporaryDirectory() as td:
            troot = Path(td)
            for rel in doc_rels:
                dst = troot / rel
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(REPO_ROOT / rel, dst)
            for name, rel, old, new, expect in mutations:
                with self.subTest(drift=name):
                    p = troot / rel
                    orig = p.read_text()
                    self.assertIn(old, orig, f"Mutation precondition failed for {name}: {old!r} not in {rel}")
                    p.write_text(orig.replace(old, new, 1))
                    try:
                        errs = checker.check_cross_doc_consistency(
                            troot,
                            latest_kg=latest_kg,
                            pitfall_count=pitfall_count,
                            patch_file_count=patch_file_count,
                        )
                        self.assertTrue(
                            any(expect in e for e in errs),
                            f"Drift '{name}' was not blocked (expected '{expect}'), got: {errs}",
                        )
                    finally:
                        p.write_text(orig)

            # Negative bloat-cap test on docs/DEVELOPERS.zh.md (> 6,000 B MUST FAIL)
            with self.subTest(drift="bloat_cap_dev_zh"):
                dz_p = troot / "docs/DEVELOPERS.zh.md"
                orig_dz = dz_p.read_text()
                dz_p.write_text(orig_dz + ("\n" + "x" * 7000))
                try:
                    berrs = checker.check_doc_bloat_caps(troot)
                    self.assertTrue(
                        any("BLOAT CAP: docs/DEVELOPERS.zh.md" in e for e in berrs),
                        f"Oversized docs/DEVELOPERS.zh.md was not blocked: {berrs}",
                    )
                finally:
                    dz_p.write_text(orig_dz)

    def test_static_patch_license_redlines_and_xnu_macro_collision_guards(self) -> None:
        """Pitfall #58 guard: statically block GPL/MPL/AGPL contamination, BATTMGR 0x61/boot-auto-clear, touch 0x0300006e/CB0, Aw88261/ErhaiPump, and XNU CacheClean macro collisions."""
        notice_txt = (REPO_ROOT / "NOTICE").read_text()
        self.assertEqual(
            vr.check_patch_license_and_redlines(self.patch_text, tools_dir=REPO_ROOT / "tools", notice_text=notice_txt),
            [],
        )
        self.assertEqual(vr.check_xnu_macro_collisions_patch(self.patch_text), [])

        # (a1) GPL-2.0 added to a non-allowlisted patch file MUST FAIL
        bad_gpl = self.patch_text + "\ndiff --git a/drivers/soc/ufs/Bad.h b/drivers/soc/ufs/Bad.h\n+// SPDX-License-Identifier: GPL-2.0-only\n"
        self.assertTrue(any("LICENSE REDLINE" in e and "Bad.h" in e for e in vr.check_patch_license_and_redlines(bad_gpl)))

        # (a2) MPL-2.0, GPL-2.0-or-later, or GPLv2 even inside an allowlisted GPL-2.0-only header MUST FAIL
        for lic_bad in ("MPL-2.0", "GPL-2.0-or-later", "GPLv2"):
            with self.subTest(allowlist_bad_lic=lic_bad):
                bad_hdr = self.patch_text.replace(
                    "drivers/soc/camera/Gc08a8Regs.h\n",
                    f"drivers/soc/camera/Gc08a8Regs.h\n+// SPDX-License-Identifier: {lic_bad}\n",
                    1,
                )
                self.assertTrue(
                    any(lic_bad in e for e in vr.check_patch_license_and_redlines(bad_hdr)),
                    f"Failed to block {lic_bad} inside allowlisted Gc08a8Regs.h",
                )

        # (a3) AGPL/GPL contamination in tools/ MUST FAIL
        with tempfile.TemporaryDirectory() as td:
            tdir = Path(td)
            (tdir / "bad_tool.swift").write_text("// SPDX-License-Identifier: AGPL-3.0\n")
            errs_tools = vr.check_patch_license_and_redlines(self.patch_text, tools_dir=tdir)
            self.assertTrue(any("LICENSE REDLINE in tools/bad_tool.swift" in e for e in errs_tools))

        # (b1) Lenovo OEM 0x61 (including 0x61U / 0x0061) write smuggled into EldenChargeLimit.h MUST FAIL
        for lit61 in ("0x61u", "0x61U", "0x0061"):
            with self.subTest(oem61=lit61):
                bad_61 = self.patch_text.replace(
                    "kEldenBattChgCtrlDisable = 0u",
                    f"kEldenBattChgCtrlDisable = 0u; static constexpr uint32_t kBadOp = {lit61}",
                    1,
                )
                self.assertTrue(
                    any("0x61" in e for e in vr.check_patch_license_and_redlines(bad_61)),
                    f"Failed to block OEM literal {lit61}",
                )

        # (b2) Boot-time auto-clear eldenFwCtrlClearReq = true (in static init, start(), or reset()) MUST FAIL
        m_start_hunk = re.search(r"@@ -\d+,\d+ \+\d+,\d+ @@ static bool start\(IOService \*service\) \{\n", self.patch_text)
        self.assertIsNotNone(m_start_hunk, "Expected ErhaiPower start() hunk in patch")
        start_hunk_hdr = m_start_hunk.group(0)
        for label, old_tok, new_tok in (
            ("static_init", "static bool eldenFwCtrlClearReq;", "static bool eldenFwCtrlClearReq = true;"),
            (
                "start_fn",
                start_hunk_hdr,
                start_hunk_hdr + "+    __atomic_store_n(&eldenFwCtrlClearReq, true, __ATOMIC_RELEASE);\n",
            ),
            (
                "reset_fn",
                "__atomic_store_n(&eldenFwCtrlClearReq, false, __ATOMIC_RELEASE);",
                "__atomic_store_n(&eldenFwCtrlClearReq, true, __ATOMIC_RELEASE);",
            ),
        ):
            with self.subTest(boot_clear=label):
                self.assertTrue(old_tok in self.patch_text, f"Precondition failed for {label}")
                bad_boot_clr = self.patch_text.replace(old_tok, new_tok, 1)
                self.assertTrue(
                    any("eldenFwCtrlClearReq" in e for e in vr.check_patch_license_and_redlines(bad_boot_clr)),
                    f"Failed to block non-setProperties eldenFwCtrlClearReq=true in {label}",
                )

        # (c) Hardcoded apps-smmu 0x0300006e or CB0 reuse in touch SE-DMA code MUST FAIL
        sm_sec = vr._extract_patch_section(self.patch_text, "drivers/board/erhai/touch/TouchDmaSmmu.h") or ""
        self.assertTrue(sm_sec)
        for label, inject, expect in (
            ("hardcoded_0300006e", "\n+    wr(0x100u, 0x0300006eu);\n", "0x0300006e"),
            ("hardcoded_cb0", "\n+    const uint32_t off = cbOffset(0u);\n", "CB0"),
            ("hardcoded_slot7", "\n+    wr(s2crOffset(7u), 0u);\n", "slot 7"),
        ):
            with self.subTest(touch_redline=label):
                bad_sm = self.patch_text.replace(sm_sec, sm_sec + inject, 1)
                errs_sm = vr.check_patch_license_and_redlines(bad_sm)
                self.assertTrue(any(expect in e for e in errs_sm), f"Failed to catch {label}: {errs_sm}")

        # (d) Re-introducing Aw88261.cpp, dropping ErhaiPump ban, or dropping compile.py/collection.py sections MUST FAIL
        bad_aud_py = self.patch_text.replace("local / 'audio/Aw88461.cpp'", "local / 'audio/Aw88461.cpp', local / 'audio/Aw88261.cpp'", 1)
        self.assertNotEqual(bad_aud_py, self.patch_text, "Precondition: Aw88461.cpp line must exist in compile.py patch")
        self.assertTrue(any("Aw88261" in e for e in vr.check_patch_license_and_redlines(bad_aud_py)))
        bad_col_py = self.patch_text.replace("'ErhaiPump'", "'RemovedGuard'", 1)
        self.assertTrue(any("ErhaiPump" in e for e in vr.check_patch_license_and_redlines(bad_col_py)))
        for missing_rel, expect_msg in (
            ("drivers/soc/audio/compile.py", "missing drivers/soc/audio/compile.py"),
            ("tools/build-support/collection.py", "missing tools/build-support/collection.py"),
        ):
            with self.subTest(missing_sec=missing_rel):
                sec_rm = vr._extract_patch_section(self.patch_text, missing_rel) or ""
                self.assertTrue(sec_rm)
                errs_rm = vr.check_patch_license_and_redlines(self.patch_text.replace(sec_rm, "", 1))
                self.assertTrue(any(expect_msg in e for e in errs_rm), f"Missing {missing_rel} not caught: {errs_rm}")

        # (e) XNU osfmk/arm/machine_routines.h macro collisions (all 10 macros + by-value params) MUST FAIL
        for macro_decl in (
            "template <typename CacheClean>",
            "template <typename CacheInval>",
            "template <typename CacheControlEnable>",
            "struct CacheConfigCCSIDR {};",
            "struct CacheCleanFlush {};",
            "void foo(CacheClean fn);",
            "void bar(int x, CacheConfigSize sz);",
        ):
            with self.subTest(macro=macro_decl):
                bad_macro = self.patch_text + f"\ndiff --git a/drivers/board/erhai/touch/GeniBad.h b/drivers/board/erhai/touch/GeniBad.h\n+{macro_decl}\n"
                errs_m = vr.check_xnu_macro_collisions_patch(bad_macro)
                self.assertTrue(any("XNU MACRO COLLISION REDLINE" in e for e in errs_m), f"Failed to catch {macro_decl}: {errs_m}")

    def test_build_script_arg_validation_multikext_reminders_and_launchd_btm_safety(self) -> None:
        """Pitfall #59 guard: elden-compile-driver.sh arg-3 .json validation, ERHAI_BOARD forwarding, multi-kext guards, and zero plist rm."""
        import subprocess
        script = REPO_ROOT / "scripts/builder/elden-compile-driver.sh"
        r_syntax = subprocess.run(["bash", "-n", str(script)], capture_output=True, text=True)
        self.assertEqual(r_syntax.returncode, 0, r_syntax.stderr)
        stxt = script.read_text()
        self.assertIn("ERHAI_BOARD=", stxt)
        self.assertIn("*.json", stxt)

        # Positive --validate-only on clean single-kext invocation passes
        r_ok = subprocess.run(
            ["bash", str(script), "--validate-only", "ErhaiTouch", "drivers/board/erhai/touch/Nt36536.cpp", "drivers/board/erhai/touch/ErhaiTouch.json"],
            capture_output=True, text=True,
        )
        self.assertEqual(r_ok.returncode, 0, r_ok.stderr)

        # Negative #132: swapped arg 3 (.cpp instead of .json) MUST FAIL with exit 2
        r_bad_arg3 = subprocess.run(
            ["bash", str(script), "--validate-only", "Sm8750Wifi", "drivers/soc/wifi/Sm8750Wifi/Sm8750Wifi.cpp", "drivers/soc/wifi/Sm8750Wifi/WifiFirmware.cpp", "drivers/soc/wifi/Sm8750Wifi.json"],
            capture_output=True, text=True,
        )
        self.assertEqual(r_bad_arg3.returncode, 2)
        self.assertIn("must end in '.json'", r_bad_arg3.stderr)

        # Negative: multi-kext / board-flag drivers refuse accidental single-object compile without override
        for drv, cpp, desc, expect in (
            ("NativeUfs", "drivers/soc/ufs/NativeUfs.cpp", "drivers/soc/ufs/NativeUfs.json", "persistent=False"),
            ("Sm8750Dpu", "drivers/soc/display/Sm8750Dpu/Sm8750Dpu.cpp", "drivers/soc/display/Sm8750Dpu.json", "SM8750_DPU_IOSURFACE_CACHE_MODE=1"),
            ("ErhaiAudio", "drivers/soc/audio/ErhaiAudio.cpp", "drivers/soc/audio/ErhaiAudio.json", "Aw88461.o"),
            ("Sm8750Bluetooth", "drivers/soc/bluetooth/Sm8750Bluetooth.cpp", "drivers/soc/bluetooth/Sm8750Bluetooth.json", "ELDEN_BT_WCN7861=1"),
            ("Sm8750WifiEthernet", "drivers/soc/wifi/Sm8750WifiEthernet/Sm8750WifiEthernet.cpp", "drivers/soc/wifi/Sm8750WifiEthernet.json", "wifi-kexts.py"),
        ):
            with self.subTest(multi_kext=drv):
                r_mk = subprocess.run(["bash", str(script), "--validate-only", drv, cpp, desc], capture_output=True, text=True)
                self.assertEqual(r_mk.returncode, 2, f"{drv} should refuse unsafe single-object compile")
                self.assertIn(expect, r_mk.stderr)

        # LaunchAgents / LaunchDaemons BTM-safe in-place update guard
        self.assertEqual(vr.check_launchd_inplace_update_safety([REPO_ROOT / "scripts", REPO_ROOT / "tools"]), [])
        with tempfile.TemporaryDirectory() as td:
            bad_sh = Path(td) / "bad_deploy.sh"
            bad_sh.write_text("#!/usr/bin/env bash\nrm -f /Library/LaunchAgents/org.elden.boot-healthy.plist\n")
            errs_l = vr.check_launchd_inplace_update_safety([bad_sh])
            self.assertTrue(any("LAUNCHD BTM REDLINE" in e for e in errs_l), f"Failed to block plist rm: {errs_l}")

    def test_upstream_host_tests_ci_wiring_and_cli_contract(self) -> None:
        """Pitfall #60 behavioral guard: verify ci.yml wires upstream-host-tests and run_upstream_host_tests.sh syntax/CLI/suite wiring."""
        import subprocess
        ci_txt = (REPO_ROOT / ".github/workflows/ci.yml").read_text()
        self.assertIn("upstream-host-tests:", ci_txt)
        self.assertIn("runs-on: ubuntu-latest", ci_txt)
        self.assertIn("bash scripts/run_upstream_host_tests.sh", ci_txt)

        runner = REPO_ROOT / "scripts/run_upstream_host_tests.sh"
        self.assertTrue(runner.is_file(), "Missing scripts/run_upstream_host_tests.sh")
        rtxt = runner.read_text()
        self.assertIn("SPDX-License-Identifier: BSD-2-Clause-Patent", rtxt)
        self.assertIn("7e6ee045c7da64aacc8f24fb7ec8e6a7ea2e34e0", rtxt)
        self.assertIn("patches/v1.1.0-elden", rtxt)
        self.assertIn("pins/turnipmetal.lock.toml", rtxt)
        for req_test in (
            "write_booster.cpp",
            "deliver_pool.cpp",
            "touch_dma_host.cpp",
            "elden_charge_limit.cpp",
            "thermal_tuning.cpp",
            "wifi_perf_host.cpp",
            "dpu_refresh_host.cpp",
        ):
            self.assertIn(req_test, rtxt, f"run_upstream_host_tests.sh missing Wave regression suite {req_test}")

        r_syntax = subprocess.run(["bash", "-n", str(runner)], capture_output=True, text=True)
        self.assertEqual(r_syntax.returncode, 0, r_syntax.stderr)

        r_help = subprocess.run(["bash", str(runner), "--help"], capture_output=True, text=True)
        self.assertEqual(r_help.returncode, 0, r_help.stderr)
        for flag in ("--upstream-dir", "--repo-root", "--keep-workdir", "--no-sanitizers"):
            self.assertIn(flag, r_help.stdout)

        r_bad = subprocess.run(["bash", str(runner), "--nonexistent-flag"], capture_output=True, text=True)
        self.assertEqual(r_bad.returncode, 2)
        self.assertIn("unknown option", r_bad.stderr)

        r_missing = subprocess.run(
            ["bash", str(runner), "--upstream-dir", "/nonexistent/elden-upstream-dir"],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(r_missing.returncode, 0)

    def test_selfcheck_unlock_hygiene_and_presleep_cli_flags(self) -> None:
        """Pitfalls #56/#60 guard: verify tablet_selfcheck.py exposes --assert-sleep-max and UNLOCK hygiene evaluator."""
        sc_path = REPO_ROOT / "scripts/tablet_selfcheck.py"
        sc_txt = sc_path.read_text()
        self.assertIn("--assert-sleep-max", sc_txt)
        sc_spec = importlib.util.spec_from_file_location("pub_sc_unlock", sc_path)
        assert sc_spec and sc_spec.loader
        sc = importlib.util.module_from_spec(sc_spec)
        sc_spec.loader.exec_module(sc)

        self.assertEqual(sc.evaluate_unlock_hygiene("NO_UNLOCK")[0], "skip")
        self.assertEqual(sc.evaluate_unlock_hygiene('  "vaultPresent": false\n')[0], "ok")
        self.assertEqual(
            sc.evaluate_unlock_hygiene(
                '  "authdbEnabled": true,\n  "autoLoginEnabled": false,\n  "vaultPresent": true,\n  "vaultCorrupt": false,\nlock=1'
            )[0],
            "ok",
        )
        self.assertEqual(
            sc.evaluate_unlock_hygiene(
                '  "authdbEnabled": true,\n  "autoLoginEnabled": true,\n  "vaultPresent": true,\nlock=1'
            ),
            ("warn", "EldenUnlock active with autoLoginEnabled=true"),
        )
        # Left paused after unattended testing -> MUST WARN
        self.assertEqual(
            sc.evaluate_unlock_hygiene(
                '  "authdbEnabled": false,\n  "autoLoginEnabled": true,\n  "vaultPresent": true,\n  "vaultCorrupt": false,\nlock=0'
            )[0],
            "warn",
        )

    def test_tablet_ping_requires_zero_packet_loss(self) -> None:
        spec = importlib.util.spec_from_file_location("pub_sc_ping", REPO_ROOT / "scripts/tablet_selfcheck.py")
        assert spec and spec.loader
        sc = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(sc)
        for loss in ("0", "0.0", "0.00", "10.0", "50.0", "100.0", "0.01"):
            with self.subTest(loss=loss):
                self.assertEqual(sc.ping_no_loss(f"ping statistics, {loss}% packet loss\n"), float(loss) == 0)
        self.assertFalse(sc.ping_no_loss("No route to host"))

    def test_dual_usbc_hs_mux_short_port_host_invariants(self) -> None:
        """Issue #2 (Wave 17): enforce dual-port UCSI observation, TLMM GPIO 29 HS mux, and safe DWC3 reclaim invariants."""
        board_toml = (REPO_ROOT / "boards/elden/board.toml").read_text()
        self.assertIn("hs_mux_gpio = 29", board_toml)

        bh_sec = self._file_section("drivers/soc/usb/host/board-header.py")
        self.assertIn("hsMuxGpio", bh_sec)

        cc_sec = self._file_section("drivers/soc/power/Sm8750Power/ChargeContract.h")
        self.assertIn("Sm8750ContractDrainOther", cc_sec)
        self.assertIn("other_status_raw", cc_sec)
        self.assertIn("sm8750_contract_other_fresh", cc_sec)

        ep_sec = self._file_section("drivers/soc/power/ErhaiPower.cpp")
        self.assertIn("sm8750_usbc_observation_other", ep_sec)
        self.assertIn("sm8750_usbc_other_presence", ep_sec)

        mux_sec = self._file_section("drivers/soc/usb/host/Sm8750UsbHost/EldenUsbMux.h")
        self.assertIn("setHsMuxLevel", mux_sec)
        self.assertIn("decideMuxTarget", mux_sec)
        self.assertIn("MuxPortLatch", mux_sec)

        uh_sec = self._file_section("drivers/soc/usb/host/Sm8750UsbHost/Sm8750UsbHost.cpp")
        self.assertIn("sm8750-usbhost-mux-set", uh_sec)
        self.assertIn("sm8750_usbhost_mux", uh_sec)
        self.assertIn("restored -> low/long before reclaim", uh_sec)

        status_swift = (REPO_ROOT / "tools/EldenStatus/EldenStatus.swift").read_text()
        self.assertIn("sm8750-usbhost-mux-set", status_swift)
        self.assertIn("sm8750-usbhost-mux-policy-code", status_swift)

    def test_turnip_metal_texture_usage_unknown_resolution_guard(self) -> None:
        """Wave 18 (Pitfall #61): AdrenoTexture -usage must resolve MTLTextureUsageUnknown (0) to 0x17 without mutating _shape.usage."""
        patch_all = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        self.assertEqual(vr.check_turnip_metal_texture_usage_patch(patch_all), [])
        # Counterexample 1: missing Texture.mm patch
        self.assertTrue(vr.check_turnip_metal_texture_usage_patch(""))
        # Counterexample 2: returning raw _shape.usage (0x0) breaks CoreImage CIRenderDestination
        bad_raw = (
            "diff --git a/userland/metal/driver/Texture.mm b/userland/metal/driver/Texture.mm\n"
            "+- (MTLTextureUsage)usage { return _shape.usage; }\n"
        )
        self.assertTrue(vr.check_turnip_metal_texture_usage_patch(bad_raw))
        # Counterexample 3: mutating shapeOf() descriptor.usage breaks UBWC anyView & coded YCbCr/XR surfaces
        bad_shape = (
            "diff --git a/userland/metal/driver/Texture.mm b/userland/metal/driver/Texture.mm\n"
            "+        .usage = descriptor.usage ?: (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite |\n"
            "+                                      MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView),\n"
            "+- (MTLTextureUsage)usage { return _shape.usage ?: (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView); }\n"
        )
        self.assertTrue(vr.check_turnip_metal_texture_usage_patch(bad_shape))

    def test_camera_cmio_auto_rotate_90_270_parity_guard(self) -> None:
        """Wave 19 (Pitfall #62): ErhaiCameraExtension.m must follow live 90/270 display rotation via cfprefsd for both sensors."""
        patch_all = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        self.assertEqual(vr.check_camera_auto_rotate_patch(patch_all), [])
        self.assertTrue(vr.check_camera_auto_rotate_patch(""))
        ext_sec = self._file_section("userland/camera-extension/ErhaiCameraExtension.m")
        self.assertIn("deg == 90u || deg == 180u", ext_sec)

    def test_tools_build_board_forwarding_and_dpu_leak_guard(self) -> None:
        """Pitfall #63: boards/elden/elden.dts + tools/build ERHAI_BOARD Docker forwarding + OnePlus panel/backlight binary leak guards."""
        patch_all = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        self.assertEqual(vr.check_build_board_forwarding_patch(patch_all), [])
        self.assertTrue(vr.check_build_board_forwarding_patch(""))
        self.assertTrue((REPO_ROOT / "boards/elden/elden.dts").is_file())

        # Binary BOOT.BIN guard must reject leaked OnePlus panel 'Tianma NT36532' or backlight 'ktz8866'
        dpu_bl = [b"org.erhai.driver.Sm8750Dpu\x00", b"org.erhai.driver.Backlight\x00"]
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            clean_bin = td_p / "BOOT_OK.BIN"
            clean_bin.write_bytes(build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_safe", extra_blobs=dpu_bl))
            errs_ok, _, _ = vr.check_boot_bin(clean_bin, self.cfg, "gpu_touch_wifi_usb_safe")
            self.assertEqual(errs_ok, [])

            bad_dpu = td_p / "BOOT.BIN"
            bad_dpu.write_bytes(
                build_synthetic_boot_bin(
                    self.cfg, "gpu_touch_wifi_usb_safe", extra_blobs=dpu_bl + [b"Tianma NT36532\x00"]
                )
            )
            errs_dpu, _, _ = vr.check_boot_bin(bad_dpu, self.cfg, "gpu_touch_wifi_usb_safe")
            self.assertTrue(any("DISPLAY BOARD-LEAK REDLINE" in e for e in errs_dpu), errs_dpu)

            bad_bl = td_p / "BOOT_BL.BIN"
            bad_bl.write_bytes(
                build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_safe", extra_blobs=dpu_bl + [b"ktz8866\x00"])
            )
            errs_bl, _, _ = vr.check_boot_bin(bad_bl, self.cfg, "gpu_touch_wifi_usb_safe")
            self.assertTrue(any("BACKLIGHT BOARD-LEAK REDLINE" in e for e in errs_bl), errs_bl)

    def test_usb_auto_sleep_hold_bt_park_sysctl_and_powerkey_tool_guards(self) -> None:
        """Pitfall #64 (Issue #3): Sm8750Policy USB/DP auto-sleep hold, WCN7861 BT park sysctl/boot-arg, and EldenPowerKeySleep tool."""
        patch_all = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        self.assertEqual(vr.check_usb_sleep_hold_and_bt_park_patch(patch_all), [])
        self.assertTrue(vr.check_usb_sleep_hold_and_bt_park_patch(""))
        self.assertEqual(vr.check_boot_arg_keys(["sm8750-bt-park=0", "sm8750-bt-park=1"]), [])
        self.assertTrue((REPO_ROOT / "tools/EldenPowerKeySleep/build_elden_powerkey_sleep.sh").is_file())
        self.assertTrue((REPO_ROOT / "tools/EldenPowerKeySleep/org.elden.powerkey-sleep.plist").is_file())
        self.assertTrue((REPO_ROOT / "tools/EldenPowerKeySleep/install_powerkey_sleep.sh").is_file())

    def test_pitfall66_video_project_image_and_pre_pas_teardown_guards(self) -> None:
        """Pitfall #66 (Issue #3): strict Sm8750Video-elden DBRDISK1 Project mount, OnePlus VPU 4K ban, and pre-PAS V9c teardown."""
        import hashlib
        import struct

        patch_all = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        self.assertEqual(vr.check_video_pre_pas_powerdown_and_project_mount_patch(patch_all), [])
        self.assertTrue(vr.check_video_pre_pas_powerdown_and_project_mount_patch(""))
        self.assertEqual(
            vr.OPLUS_VPU35_HEAD4K_SHA256,
            "9231e54078454ae02725b54268ef421ab6669c88d5f922d0085304c00be18b15",
        )

        # Counterexample 1: silent fallback to boards/erhai/board.toml reintroduced in desktop.py
        desk_sec = vr._extract_patch_section(patch_all, "tools/build-support/desktop.py") or ""
        self.assertTrue(desk_sec)
        bad_fallback = patch_all.replace(desk_sec, desk_sec + "\n+    board_toml = 'boards/erhai/board.toml'\n", 1)
        self.assertTrue(vr.check_video_pre_pas_powerdown_and_project_mount_patch(bad_fallback))

        # Counterexample 2: prePasFwFail stripped from VideoBringup.h
        bad_vb = patch_all.replace("prePasFwFail", "brokenLatchBeforeTeardown")
        self.assertTrue(vr.check_video_pre_pas_powerdown_and_project_mount_patch(bad_vb))

        def make_dbrdisk(pages: list[bytes]) -> bytes:
            if not pages:
                return struct.pack("<8sIIQQ", b"DBRDISK1", 1, 4096, 67108864, 0)
            payload = b"".join(p.ljust(4096, b"\x00")[:4096] for p in pages)
            return (
                struct.pack("<8sIIQQ", b"DBRDISK1", 1, 4096, 67108864, 1)
                + struct.pack("<QQ", 0, len(payload))
                + payload
            )

        def wrap_esp_bundle(kc_blob: bytes, seed_proj: bytes) -> bytes:
            adt = b"ADT0" * 16
            trust = b"TRST" * 8
            hdr = struct.pack("<4I1024s", len(kc_blob), len(adt), len(seed_proj), len(trust), b"")
            return hdr + kc_blob + adt + seed_proj + trust

        dpu_bl_cam = [
            b"org.erhai.driver.Sm8750Dpu\x00",
            b"org.erhai.driver.Backlight\x00",
        ]
        audio_args = (
            ["-v"]
            + list(self.cfg["modules"]["required_boot_args"])
            + list(self.cfg["profiles"]["gpu_touch_wifi_usb_s4b6b_audio"]["extra_boot_args"])
            + ["project-image=1", "erhai-boot-guard=300"]
        )
        kc_clean = build_synthetic_boot_bin(
            self.cfg,
            "gpu_touch_wifi_usb_s4b6b_audio",
            boot_args_override=" ".join(audio_args),
            extra_blobs=dpu_bl_cam,
        )
        empty_seed = make_dbrdisk([])
        good_proj = make_dbrdisk([b"APFS drec Library/Firmware/Sm8750Video-elden\x00", b"\x7fELFlenovo-vpu35"])
        stale_proj_no_mount = make_dbrdisk([b"APFS drec Library/Firmware/Sm8750Video\x00", b"\x7fELFstale"])
        fake_oplus_page = b"\x7fELFOPLUS_BANNED_VPU35_TEST_PAGE".ljust(4096, b"\xa5")
        cfg_with_test_pin = copy.deepcopy(self.cfg)
        cfg_with_test_pin["firmware"]["oplus_vpu35_head4k_sha256_banned"] = hashlib.sha256(fake_oplus_page).hexdigest()
        leaked_oplus_proj = make_dbrdisk([b"Library/Firmware/Sm8750Video-elden\x00", fake_oplus_page])

        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            ok_boot = td_p / "BOOT_GOOD.BIN"
            ok_boot.write_bytes(wrap_esp_bundle(kc_clean, empty_seed + good_proj))
            errs_ok, warns_ok, _ = vr.check_boot_bin(ok_boot, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertEqual(errs_ok, [])
            self.assertFalse(any("PROJECT IMAGE" in w for w in warns_ok), warns_ok)

            bad_missing = td_p / "BOOT_MISSING_MOUNT.BIN"
            bad_missing.write_bytes(wrap_esp_bundle(kc_clean, empty_seed + stale_proj_no_mount))
            errs_miss, _, _ = vr.check_boot_bin(bad_missing, self.cfg, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(
                any("PROJECT IMAGE REDLINE" in e and "Sm8750Video-elden" in e for e in errs_miss),
                f"Stale scratch-project.img without Sm8750Video-elden must be blocked: {errs_miss}",
            )

            bad_oplus = td_p / "BOOT_OPLUS_VPU.BIN"
            bad_oplus.write_bytes(wrap_esp_bundle(kc_clean, empty_seed + leaked_oplus_proj))
            errs_op, _, _ = vr.check_boot_bin(bad_oplus, cfg_with_test_pin, "gpu_touch_wifi_usb_s4b6b_audio")
            self.assertTrue(
                any("BANNED OnePlus Sm8750Video/vpu35_4v.mbn 4 KiB header payload" in e for e in errs_op),
                f"Leaked OnePlus VPU 4 KiB block inside scratch-project.img must be blocked: {errs_op}",
            )

    def test_pitfall67_cursor_superseded_retire_and_show_dirty_guards(self) -> None:
        """Pitfall #67 (Issue #5): kernel-only IOFence/surface drop guard + behavioral gop_host/dpu_flip_host suites."""
        self._assert_host_suites_wired("gop_host", "dpu_flip_host")
        patch_all = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        self.assertEqual(vr.check_cursor_superseded_retire_and_show_dirty_patch(patch_all), [])
        self.assertTrue(vr.check_cursor_superseded_retire_and_show_dirty_patch(""))

        # Counterexample 1: calling iomfbSwapCompleteGated(this, false) without releaseSwapSurfacesForDrop(oldSwap)
        bad_unmap = patch_all.replace("releaseSwapSurfacesForDrop(oldSwap);", "// missing unmap guard")
        self.assertTrue(vr.check_cursor_superseded_retire_and_show_dirty_patch(bad_unmap))

        # Counterexample 2: omitting kSm8750DpuCursorShowDirty from checkCursor() (only 1 occurrence left in DpuFlip.h)
        bad_dpu = patch_all.replace(
            "if (c.op != kSm8750DpuCursorShow && c.op != kSm8750DpuCursorShowDirty) {",
            "if (c.op != kSm8750DpuCursorShow) {",
            1,
        )
        self.assertTrue(vr.check_cursor_superseded_retire_and_show_dirty_patch(bad_dpu))

        # Counterexample 3: removing takeSupersededCursor retirement hook
        bad_queue = patch_all.replace("takeSupersededCursor(fTakenSerial, superseded", "noop(0, superseded")
        self.assertTrue(vr.check_cursor_superseded_retire_and_show_dirty_patch(bad_queue))

    def test_pitfall68_dpu_2lm_qseed4_scaling_guards(self) -> None:
        """Pitfall #68 (Issue #6): 2-LM VIG0+VIG1 QSEED4 hardware scaling enforced behaviorally by dpu_flip_host."""
        self._assert_host_suites_wired("dpu_flip_host")
        dpu_test = self._file_section("drivers/soc/display/Sm8750Dpu/tests/dpu_flip_host.cpp")
        self.assertIn("r2.f.cursorReady && r2.f.plane.sides == 1", dpu_test)

    def test_multi_version_063_zap_and_vpu35_whitelist_and_host_suite(self) -> None:
        """Issue #9: verify_release, check_firmware_pins, and vendor_firmware_host support .096 + .063 ZAP/VPU35."""
        import hashlib
        self._assert_host_suites_wired("vendor_firmware_host")
        fw = self.cfg["firmware"]
        zap063 = "176c7933a93de47a5bd9ddac620ebfaa9747a9f460eba907cf1c5385d8a3a4dc"
        vpu063 = "65ef76383b70fbd6b6965660b6fb736b68317222523e40b93f7fb2b38a659fde"
        self.assertIn(zap063, fw.get("zap_mbn_alt_sha256", []))
        self.assertIn(vpu063, fw.get("vpu35_mbn_alt_sha256", []))

        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            # BOOT.BIN carrying only the .063 ZAP & VPU35 digests (without .096 primary) must pass verify_release
            blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_s4b6b_dpuflip")
            blob = blob.replace(bytes.fromhex(fw["zap_mbn_sha256"]), bytes.fromhex(zap063))
            blob = blob.replace(bytes.fromhex(fw["vpu35_mbn_sha256"]), bytes.fromhex(vpu063))
            p063 = td_p / "BOOT_063.BIN"
            p063.write_bytes(blob)
            errs, _, _ = vr.check_boot_bin(p063, self.cfg, "gpu_touch_wifi_usb_s4b6b_dpuflip")
            self.assertEqual(errs, [], f".063 alt ZAP/VPU35 BOOT.BIN should pass: {errs}")

            # Replacing with an unlisted unknown digest must still fail
            pbad = td_p / "BOOT_UNKNOWN.BIN"
            pbad.write_bytes(blob.replace(bytes.fromhex(zap063), b"\xab" * 32))
            errs_bad, _, _ = vr.check_boot_bin(pbad, self.cfg, "gpu_touch_wifi_usb_s4b6b_dpuflip")
            self.assertTrue(any("gen80000_zap.mbn SHA-256" in e for e in errs_bad), errs_bad)

            # check_firmware_pins accepts registered alternate hashes while still banning OnePlus
            cfp_spec = importlib.util.spec_from_file_location("check_fw_pins_mod", REPO_ROOT / "scripts/check_firmware_pins.py")
            assert cfp_spec and cfp_spec.loader
            cfp = importlib.util.module_from_spec(cfp_spec)
            cfp_spec.loader.exec_module(cfp)
            fw_root = td_p / "fw"
            cfg_alt = {"firmware": dict(fw)}
            rel_keys = [
                ("elden_gpu_fw/gen80000_zap.mbn", "zap_mbn_alt_sha256", True),
                ("elden_gpu_fw/gen80000_gmu.bin", "gmu_bin_sha256", False),
                ("elden_gpu_fw/gen80000_sqe.fw", "sqe_fw_sha256", False),
                ("elden_gpu_fw/gen80000_aqe.fw", "aqe_fw_sha256", False),
                ("elden_touch_fw/novatek_ts_csot_3k_fw.bin", "touch_fw_sha256", False),
                ("elden_wifi_fw/amss20.bin", "wifi_amss_sha256", False),
                ("elden_wifi_fw/phy_ucode20.elf", "wifi_phy_ucode_sha256", False),
                ("elden_wifi_fw/aux_ucode20.elf", "wifi_aux_ucode_sha256", False),
                ("elden_wifi_fw/bdwlan.elf", "wifi_bdwlan_sha256", False),
                ("elden_wifi_fw/regdb.bin", "wifi_regdb_sha256", False),
                ("elden_wifi_fw/qdss_trace_config_v2.cfg", "wifi_qdss_sha256", False),
                ("elden_video_fw/vpu35_4v.mbn", "vpu35_mbn_alt_sha256", True),
                ("elden_audio_fw/aw882xx_acf.bin", "aw88461_acf_sha256", False),
            ]
            for rel, key, is_alt in rel_keys:
                fp = fw_root / rel
                fp.parent.mkdir(parents=True, exist_ok=True)
                data = f"063-{rel}".encode()
                fp.write_bytes(data)
                h = hashlib.sha256(data).hexdigest()
                if is_alt:
                    cfg_alt["firmware"][key] = [h]
                else:
                    cfg_alt["firmware"][key] = h
            lines, _hints, passed, failed = cfp.check_firmware_dir(fw_root, cfg_alt, require_video=True, require_audio=True)
            self.assertEqual(failed, 0, lines)
            self.assertEqual(passed, 13)
            self.assertTrue(any("registered TB322FC alternate ZUXOS batch" in l for l in lines), lines)

    def test_pitfall72_v017_gpu_ifpc_two_ring_conflict_guard(self) -> None:
        """Pitfall #72: block sm8750-gpu-ifpc=1 on v0.17.0+ 2-ring GPU builds while keeping v0.15.0 baseline green."""
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            # 1. v0.17.0 profile without sm8750-gpu-ifpc passes cleanly
            v17_ok = td_p / "BOOT_V17_OK.BIN"
            v17_blob = build_synthetic_boot_bin(
                self.cfg,
                "gpu_touch_wifi_usb_v017_dpuflip",
                extra_blobs=[
                    b"onepluspad-2pro-macos-0.17.0\x00",
                    b"EldenDpFsa4480:\x00",
                    b"sm8750-backlight\x00",
                    b"sm8750-touch\x00",
                ],
            )
            v17_ok.write_bytes(v17_blob)
            errs_ok, _, _ = vr.check_boot_bin(v17_ok, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip")
            self.assertEqual(errs_ok, [], f"Clean v0.17.0 BOOT.BIN should pass: {errs_ok}")

            # 2. v0.17.0 with sm8750-gpu-ifpc=1 MUST FAIL (Pitfall #72)
            v17_bad = td_p / "BOOT_V17_IFPC.BIN"
            v17_bad.write_bytes(v17_blob.replace(b"sm8750-gpu=2", b"sm8750-gpu=2 sm8750-gpu-ifpc=1", 1))
            errs_bad, _, _ = vr.check_boot_bin(v17_bad, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip")
            self.assertTrue(any("Pitfall #72" in e and "sm8750-gpu-ifpc=1" in e for e in errs_bad), errs_bad)

            # 3. v0.15.0 baseline profile WITH sm8750-gpu-ifpc=1 STILL passes (1-ring GPU)
            v15_ok = td_p / "BOOT_V15_OK.BIN"
            v15_ok.write_bytes(build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_s4b6b_dpuflip"))
            errs_15, _, _ = vr.check_boot_bin(v15_ok, self.cfg, "gpu_touch_wifi_usb_s4b6b_dpuflip")
            self.assertEqual(errs_15, [], f"v0.15.0 1-ring baseline with IFPC must remain green: {errs_15}")

    def test_pitfall73_v017_canonical_board_service_names_guard(self) -> None:
        """Pitfall #73: v0.17.0+ Backlight/ErhaiTouch must publish canonical sm8750-backlight / sm8750-touch names (commit 78081e9e)."""
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            base_v17 = build_synthetic_boot_bin(
                self.cfg,
                "gpu_touch_wifi_usb_v017_dpuflip",
                extra_blobs=[
                    b"onepluspad-2pro-macos-0.17.0\x00",
                    b"EldenDpFsa4480:\x00",
                    b"sm8750-backlight\x00",
                    b"sm8750-touch\x00",
                ],
            )
            p_ok = td_p / "BOOT_OK.BIN"
            p_ok.write_bytes(base_v17)
            errs_ok, _, _ = vr.check_boot_bin(p_ok, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip")
            self.assertEqual(errs_ok, [], errs_ok)

            # Missing sm8750-backlight MUST FAIL
            p_nobl = td_p / "BOOT_NOBL.BIN"
            p_nobl.write_bytes(base_v17.replace(b"sm8750-backlight", b"missing-backligh"))
            errs_nobl, _, _ = vr.check_boot_bin(p_nobl, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip")
            self.assertTrue(any("Pitfall #73" in e and "sm8750-backlight" in e for e in errs_nobl), errs_nobl)

            # Missing sm8750-touch MUST FAIL
            p_notch = td_p / "BOOT_NOTCH.BIN"
            p_notch.write_bytes(base_v17.replace(b"sm8750-touch", b"missing-touc"))
            errs_notch, _, _ = vr.check_boot_bin(p_notch, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip")
            self.assertTrue(any("Pitfall #73" in e and "sm8750-touch" in e for e in errs_notch), errs_notch)

        # tablet_selfcheck.py must query ErhaiTouchHID by class (-rc), never by name (-rn)
        sc_txt = (REPO_ROOT / "scripts/tablet_selfcheck.py").read_text()
        self.assertIn("ioreg -rc ErhaiTouchHID", sc_txt)
        self.assertNotIn("ioreg -rn ErhaiTouchHID", sc_txt)

    def test_real_user_dehardcoding_issue10_custom_gpt_unlocked_bl_tunable_args(self) -> None:
        """Verify Issue #10 hashes, unlisted Lenovo PIL opt-in, multi-RB/unlocked-BL AVB, custom GPT, tunable boot-args, and pack-script hygiene."""
        import hashlib
        import struct
        from cryptography.hazmat.primitives.asymmetric import rsa
        diag_spec = importlib.util.spec_from_file_location("test_diag_helper", REPO_ROOT / "tests/test_diagnostics.py")
        assert diag_spec and diag_spec.loader
        diag_mod = importlib.util.module_from_spec(diag_spec)
        diag_spec.loader.exec_module(diag_mod)
        _build_avb_image, esb = diag_mod._build_avb_image, diag_mod.esb

        fw = self.cfg["firmware"]
        zap10 = "3ee30cc124903c930f87b0d003710c59cdd6ab09beb48e5a7847424d3aff3378"
        vpu10 = "10ead4eae61ec6e499b957aee8c79376bffbcd5ce80c12430a39a29e43f6eedb"
        self.assertIn(zap10, fw.get("zap_mbn_alt_sha256", []))
        self.assertIn(vpu10, fw.get("vpu35_mbn_alt_sha256", []))
        self.assertIn(1738713600, self.cfg["avb_redlines"].get("allowed_rollback_indices", []))

        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)

            # 1. Issue #10 ZAP/VPU35 hashes + tunable boot-args pass check_boot_bin
            v17_blob = build_synthetic_boot_bin(
                self.cfg,
                "gpu_touch_wifi_usb_v017_dpuflip",
                extra_blobs=[
                    b"onepluspad-2pro-macos-0.17.0\x00",
                    b"EldenDpFsa4480:\x00",
                    b"sm8750-backlight\x00",
                    b"sm8750-touch\x00",
                ],
            )
            blob10 = v17_blob.replace(bytes.fromhex(fw["zap_mbn_sha256"]), bytes.fromhex(zap10))
            blob10 = blob10.replace(bytes.fromhex(fw["vpu35_mbn_sha256"]), bytes.fromhex(vpu10))
            blob_tuned = (
                blob10
                .replace(b"sm8750-wifi-country=CN", b"sm8750-wifi-country=US")
                .replace(b"elden-audio-atten=53", b"elden-audio-atten=115")
                .replace(b"sm8750-gpu-mem-ws-reserve-mib=1536", b"sm8750-gpu-mem-ws-reserve-mib=1024")
                .replace(b"sm8750-dp=1", b"sm8750-dp=2")
                .replace(b"elden-sdhc=2", b"elden-sdhc=1")
                .replace(b"sm8750-dpu-mode=1", b"sm8750-dpu-mode=0")
                .replace(b"sm8750-dpu-still=0", b"sm8750-dpu-still=1")
            )
            p_tuned = td_p / "BOOT_TUNED.BIN"
            p_tuned.write_bytes(blob_tuned)
            errs, _, _ = vr.check_boot_bin(p_tuned, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip")
            self.assertEqual(errs, [], f"Issue #10 + tunable args should pass: {errs}")

            # Invalid tunable values must still fail
            for bad_old, bad_new, needle in (
                (b"sm8750-wifi-country=US", b"sm8750-wifi-country=123", "sm8750-wifi-country"),
                (b"elden-audio-atten=115", b"elden-audio-atten=50", "AUDIO SAFETY REDLINE"),
                (b"sm8750-gpu-mem-ws-reserve-mib=1024", b"sm8750-gpu-mem-ws-reserve-mib=9999", "ws-reserve-mib"),
                (b"sm8750-dpu-mode=0", b"sm8750-dpu-mode=9", "sm8750-dpu-mode"),
                (b"sm8750-dpu-still=1", b"sm8750-dpu-still=2", "sm8750-dpu-still"),
            ):
                p_bad = td_p / "BOOT_BAD_TUNE.BIN"
                p_bad.write_bytes(blob_tuned.replace(bad_old, bad_new, 1))
                e_bad, _, _ = vr.check_boot_bin(p_bad, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip")
                self.assertTrue(any(needle in x for x in e_bad), f"{bad_new!r}: {e_bad}")

            # 2. --allow-unlisted-lenovo-mbn in verify_release & check_firmware_pins (OnePlus stays hard-banned)
            blob_unlisted = (
                blob10
                .replace(bytes.fromhex(zap10), b"\xcd" * 32)
                .replace(bytes.fromhex(vpu10), b"\xef" * 32)
            )
            p_un = td_p / "BOOT_UNLISTED.BIN"
            p_un.write_bytes(blob_unlisted)
            e_strict, _, _ = vr.check_boot_bin(p_un, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip")
            self.assertGreaterEqual(len(e_strict), 2)
            e_opt, w_opt, _ = vr.check_boot_bin(
                p_un, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip", allow_unlisted_lenovo_mbn=True
            )
            self.assertEqual(e_opt, [], f"--allow-unlisted-lenovo-mbn should allow unlisted Lenovo PIL: {e_opt}")
            self.assertTrue(any("Unlisted ZUXOS gen80000_zap.mbn" in w for w in w_opt), w_opt)
            self.assertTrue(any("Unlisted ZUXOS vpu35_4v.mbn" in w for w in w_opt), w_opt)

            # Even with allow_unlisted_lenovo_mbn=True, OnePlus ZAP/VPU35 remains hard-banned
            p_op = td_p / "BOOT_OPLUS.BIN"
            p_op.write_bytes(blob_unlisted + bytes.fromhex(fw["oplus_zap_sha256_banned"]))
            e_op, _, _ = vr.check_boot_bin(
                p_op, self.cfg, "gpu_touch_wifi_usb_v017_dpuflip", allow_unlisted_lenovo_mbn=True
            )
            self.assertTrue(any("BANNED OPLUS" in x for x in e_op), e_op)

            cfp_spec = importlib.util.spec_from_file_location("cfp_unlisted", REPO_ROOT / "scripts/check_firmware_pins.py")
            assert cfp_spec and cfp_spec.loader
            cfp = importlib.util.module_from_spec(cfp_spec)
            cfp_spec.loader.exec_module(cfp)
            fw_root = td_p / "fw_unlisted"
            cfg_fw = {"firmware": dict(fw)}
            for rel, key in (
                ("elden_gpu_fw/gen80000_gmu.bin", "gmu_bin_sha256"),
                ("elden_gpu_fw/gen80000_sqe.fw", "sqe_fw_sha256"),
                ("elden_gpu_fw/gen80000_aqe.fw", "aqe_fw_sha256"),
                ("elden_touch_fw/novatek_ts_csot_3k_fw.bin", "touch_fw_sha256"),
                ("elden_wifi_fw/amss20.bin", "wifi_amss_sha256"),
                ("elden_wifi_fw/phy_ucode20.elf", "wifi_phy_ucode_sha256"),
                ("elden_wifi_fw/aux_ucode20.elf", "wifi_aux_ucode_sha256"),
                ("elden_wifi_fw/bdwlan.elf", "wifi_bdwlan_sha256"),
                ("elden_wifi_fw/regdb.bin", "wifi_regdb_sha256"),
                ("elden_wifi_fw/qdss_trace_config_v2.cfg", "wifi_qdss_sha256"),
                ("elden_audio_fw/aw882xx_acf.bin", "aw88461_acf_sha256"),
            ):
                fp = fw_root / rel
                fp.parent.mkdir(parents=True, exist_ok=True)
                raw_b = f"u-{rel}".encode()
                fp.write_bytes(raw_b)
                cfg_fw["firmware"][key] = hashlib.sha256(raw_b).hexdigest()
            elf_hdr = b"\x7fELF\x01\x01\x01" + b"\x00" * 9
            cert_tail = b"Elden Attestation CA1" + b"\x00" * 16 + b"Elden Root CA1"
            zap_pil = elf_hdr + b"\x55" * (12088 - len(elf_hdr) - len(cert_tail)) + cert_tail
            vpu_pil = elf_hdr + b"\x66" * (1200000 - len(elf_hdr) - len(cert_tail)) + cert_tail
            (fw_root / "elden_gpu_fw/gen80000_zap.mbn").write_bytes(zap_pil)
            (fw_root / "elden_video_fw").mkdir(parents=True, exist_ok=True)
            (fw_root / "elden_video_fw/vpu35_4v.mbn").write_bytes(vpu_pil)
            lines_u, _, passed_u, failed_u = cfp.check_firmware_dir(
                fw_root, cfg_fw, require_video=True, require_audio=True, allow_unlisted_lenovo_mbn=True
            )
            self.assertEqual(failed_u, 0, lines_u)
            self.assertEqual(passed_u, 13)
            # Missing Elden Root CA1 must fail even with allow_unlisted_lenovo_mbn=True
            (fw_root / "elden_gpu_fw/gen80000_zap.mbn").write_bytes(zap_pil.replace(b"Elden Root CA1", b"Other Root CA1"))
            _, _, _, failed_nocert = cfp.check_firmware_dir(
                fw_root, cfg_fw, require_video=True, require_audio=True, allow_unlisted_lenovo_mbn=True
            )
            self.assertEqual(failed_nocert, 1)

            # 3. check_boot_a_avb: multi-rollback (0 & 1738713600), --expected-rollback-index, --unlocked-bl
            priv = rsa.generate_private_key(public_exponent=65537, key_size=4096)
            pk_sha1 = hashlib.sha1(esb.encode_avb_pubkey(priv.public_key())).hexdigest()
            part_bytes = 65536
            cfg_avb = {"avb_redlines": dict(self.cfg["avb_redlines"])}
            cfg_avb["avb_redlines"]["boot_partition_bytes"] = part_bytes
            cfg_avb["avb_redlines"]["required_pubkey_sha1"] = pk_sha1

            def _v4_payload(console_base: int = 0xC2000000) -> bytes:
                shim = b"\x10\x00\x00\x14" + b"\x00" * 52 + b"ARMdUEFI SHIM armed\x00" + struct.pack("<QI", console_base, 0x200000) + b"\x00" * 64
                kern = shim + b"\x00" * 40 + b"_FVH" + b"\x00" * 128
                hdr = bytearray(4096)
                struct.pack_into("<8sIIII16sI", hdr, 0, b"ANDROID!", len(kern), 0, 0, 1584, b"\x00" * 16, 4)
                return bytes(hdr) + kern + b"\x00" * ((-len(kern)) % 4096)

            for rb_ok in (0, 1738713600):
                img_p = td_p / f"boot_rb_{rb_ok}.img"
                img_p.write_bytes(_build_avb_image(priv, part_bytes, rollback_index=rb_ok, payload=_v4_payload()))
                e_rb, _ = vr.check_boot_a_avb(img_p, cfg_avb)
                self.assertEqual(e_rb, [], f"rb={rb_ok} should pass default allowed_rollback_indices: {e_rb}")

            img_42 = td_p / "boot_rb_42.img"
            img_42.write_bytes(_build_avb_image(priv, part_bytes, rollback_index=42, payload=_v4_payload()))
            e_42, _ = vr.check_boot_a_avb(img_42, cfg_avb)
            self.assertTrue(any("rollback_index=42" in x for x in e_42), e_42)
            e_42_ok, _ = vr.check_boot_a_avb(img_42, cfg_avb, expected_rollback_index=42)
            self.assertEqual(e_42_ok, [], e_42_ok)

            # Route 2 unlocked BL accepts unsigned GKI v4 with valid elden shim, still blocks Pitfall #71
            img_un = td_p / "boot_unlocked.img"
            img_un.write_bytes(_v4_payload(0xC2000000).ljust(part_bytes, b"\x00"))
            e_un_ok, meta_un = vr.check_boot_a_avb(img_un, cfg_avb, unlocked_bl=True)
            self.assertEqual(e_un_ok, [], e_un_ok)
            self.assertTrue(meta_un["unlocked_bl"])

            img_un_bad = td_p / "boot_unlocked_erhai.img"
            img_un_bad.write_bytes(_v4_payload(0xAFFFA0000).ljust(part_bytes, b"\x00"))
            e_un_bad, _ = vr.check_boot_a_avb(img_un_bad, cfg_avb, unlocked_bl=True)
            self.assertTrue(any("Pitfall #71" in x for x in e_un_bad), e_un_bad)

            # 4. check_qdl_xml --custom-gpt (256 GB layout passes, sda1..15 / bad boot_a / overlap still blocked)
            xml_256 = td_p / "custom_256.xml"
            xml_256.write_text(
                '<?xml version="1.0"?>\n<data>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="esp.fat" label="macos_esp" num_partition_sectors="262144" physical_partition_number="0" start_sector="25000000"/>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="nvram.img" label="macos_nvram" num_partition_sectors="2048" physical_partition_number="0" start_sector="25262144"/>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="boot_a.img" label="boot_a" num_partition_sectors="24576" physical_partition_number="4" start_sector="113318"/>\n'
                '</data>\n'
            )
            e_256, _ = vr.check_qdl_xml(xml_256, self.cfg, allow_boot_a=True, custom_gpt=True)
            self.assertEqual(e_256, [], e_256)

            xml_bad_prot = td_p / "custom_prot.xml"
            xml_bad_prot.write_text(
                '<?xml version="1.0"?>\n<data>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="esp.fat" label="macos_esp" num_partition_sectors="262144" physical_partition_number="0" start_sector="5000000"/>\n'
                '</data>\n'
            )
            e_prot, _ = vr.check_qdl_xml(xml_bad_prot, self.cfg, custom_gpt=True)
            self.assertTrue(any("protected sda1..sda15" in x for x in e_prot), e_prot)

            xml_bad_boota = td_p / "custom_bad_boota.xml"
            xml_bad_boota.write_text(
                '<?xml version="1.0"?>\n<data>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="boot_a.img" label="boot_a" num_partition_sectors="24576" physical_partition_number="4" start_sector="999999"/>\n'
                '</data>\n'
            )
            e_ba, _ = vr.check_qdl_xml(xml_bad_boota, self.cfg, allow_boot_a=True, custom_gpt=True)
            self.assertTrue(any("mismatch" in x for x in e_ba), e_ba)

        # 5. elden-pack-boot.sh has zero hardcoded personal UUID fallback and orders Sm8750Thermal before NativeUfs
        pack_src = (REPO_ROOT / "scripts/builder/elden-pack-boot.sh").read_text()
        self.assertNotIn("A1F403C5-3F35-493E-9265-223E2549ECF9", pack_src)
        self.assertIn("Sm8750Thermal", pack_src)
        self.assertIn("DTB_ARGS", pack_src)

    def test_pitfall79_board_toml_has_no_effaceable_storage(self) -> None:
        """Pitfall #79 (Issue #13): boards/elden/board.toml MUST set [adt.defaults.u32] no-effaceable-storage = 1."""
        import tomllib
        board_cfg = tomllib.loads((REPO_ROOT / "boards/elden/board.toml").read_text())
        self.assertEqual(
            board_cfg.get("adt", {}).get("defaults", {}).get("u32", {}).get("no-effaceable-storage"),
            1,
            "boards/elden/board.toml [adt.defaults.u32] must set no-effaceable-storage = 1 for APFS SecureToken/password changes",
        )

    def test_pitfall85_board_toml_sdam2_and_unixnu_efi_gate(self) -> None:
        """Pitfall #85 (Issue #16): boards/elden/board.toml must set SDAM2 stage0 pins and check_unixnu_efi must block DCE'd Android action."""
        import struct as _struct
        import tomllib
        board_cfg = tomllib.loads((REPO_ROOT / "boards/elden/board.toml").read_text())
        st0 = board_cfg.get("boot", {}).get("stage0", {})
        self.assertEqual(st0.get("sdam_ppid"), 0x71)
        self.assertEqual(st0.get("sdam_offset"), 0x50)
        self.assertEqual(st0.get("sdam_stage_offset"), 0x70)
        with tempfile.TemporaryDirectory() as td:
            bad = Path(td) / "UniXNU_stale.efi"
            bad.write_bytes(
                b"MZ\x00\x00"
                + _struct.pack("<Q", 0xC2000000)
                + _struct.pack("<II", 0x52800000 | (1904 << 5), 0x52800001 | (3040 << 5))
                + b"Menu android unavailable: no SDAM2\x00"
                + b"\x00" * 64
            )
            errs, meta = vr.check_unixnu_efi(bad)
            self.assertFalse(meta["passed"])
            self.assertTrue(any("Pitfall #85" in e for e in errs), errs)

    def test_pitfall80_aw86937_haptics_bitfields_guard(self) -> None:
        """Pitfall #80 (PR #12): AW86937 PLAYCFG3 AUTO_BST must be bit 4 (0x10), never bit 2 (0x04 = BRK_BST_MD)."""
        patch_text = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        self.assertEqual(vr.check_aw86937_haptics_bitfields_patch(patch_text), [])
        bad_bit2 = re.sub(
            r"updateBits\(addr, kRegPlayCfg3,\n\+ +kPlayCfg3PlayModeMask \| kPlayCfg3BrkBstMdMask \| kPlayCfg3AutoBstMask,\n\+ +kPlayCfg3AutoBstMask\)",
            "updateBits(addr, kRegPlayCfg3, 0x07u, 0x04u)",
            patch_text,
        )
        self.assertNotEqual(bad_bit2, patch_text)
        errs = vr.check_aw86937_haptics_bitfields_patch(bad_bit2)
        self.assertTrue(any("BRK_BST_MD" in e for e in errs), errs)
        bad_brk = patch_text.replace("kRegContCfg10, kContBrkTimeDefault", "kRegContCfg10, 0x08u")
        errs2 = vr.check_aw86937_haptics_bitfields_patch(bad_brk)
        self.assertTrue(any("CONTCFG10" in e for e in errs2), errs2)

    def test_pitfall81_ap501u_f1_acf_crc_and_sc8541_ibus_guard(self) -> None:
        """Pitfall #81 (PR #12): enforce AP501U 0xF1 decoding, AW88461 ACF CRC-8/byte-sum, NT36536 encoders, and SC8541 0x60/0x30."""
        patch_text = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        self.assertEqual(vr.check_elden_pen_f1_and_sc8541_ibus_patch(patch_text), [])
        bad_pen = patch_text.replace("kind == 0xf1u || kind == 0xf2u", "kind == 0xf2u")
        errs1 = vr.check_elden_pen_f1_and_sc8541_ibus_patch(bad_pen)
        self.assertTrue(any("0xF1" in e for e in errs1), errs1)
        bad_pen_batt = patch_text.replace("lastPenType", "lastInfoBattery")
        errs1b = vr.check_elden_pen_f1_and_sc8541_ibus_patch(bad_pen_batt)
        self.assertTrue(any("pen_type" in e or "lastPenType" in e for e in errs1b), errs1b)
        bad_acf = patch_text.replace("crc8Maxim(", "stubCrc(")
        errs2 = vr.check_elden_pen_f1_and_sc8541_ibus_patch(bad_acf)
        self.assertTrue(any("crc8Maxim" in e for e in errs2), errs2)
        bad_ibus = patch_text.replace("[PbmLenovoIbusTotal] = {PBM_OP_LENOVO_GET, 0x30u, 0x30u, F_OPTIONAL}", "[PbmLenovoIbusTotal] = {PBM_OP_LENOVO_GET, NA, NA, F_OPTIONAL}")
        errs3 = vr.check_elden_pen_f1_and_sc8541_ibus_patch(bad_ibus)
        self.assertTrue(any("PbmLenovoIbusTotal" in e for e in errs3), errs3)

    def test_issue17_custom_gpt_metadata_and_stage2b_sparse_header_pair(self) -> None:
        """Issue #17: verify_release.py --custom-gpt accepts exact PrimaryGPT/BackupGPT + disk.sparse->disk-header.sparse pair and blocks all invalid variants."""
        import json as _json
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            layout = {
                "sector_size": 4096,
                "backup_gpt_start_lba": 123871227,
                "backup_gpt_num_sectors": 5,
                "backup_header_lba": 123871231,
                "last_usable_lba": 123871226,
            }
            (td_p / "layout_summary.json").write_text(_json.dumps(layout), encoding="utf-8")

            # 1. Exact PrimaryGPT (LUN0 0+6) + BackupGPT (LUN0 123871227+5) passes in --custom-gpt mode
            gpt_xml = td_p / "flash_gpt0_multiboot.xml"
            gpt_xml.write_text(
                '<?xml version="1.0" ?>\n<data>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="gpt0_multiboot_primary.bin" label="PrimaryGPT" num_partition_sectors="6" physical_partition_number="0" start_sector="0"/>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="gpt0_multiboot_backup.bin" label="BackupGPT" num_partition_sectors="5" physical_partition_number="0" start_sector="123871227"/>\n'
                '</data>\n',
                encoding="utf-8",
            )
            e_gpt_ok, _ = vr.check_qdl_xml(gpt_xml, self.cfg, custom_gpt=True)
            self.assertEqual(e_gpt_ok, [], e_gpt_ok)

            # 1b. Without --custom-gpt, PrimaryGPT/BackupGPT remain rejected
            e_gpt_noflag, _ = vr.check_qdl_xml(gpt_xml, self.cfg, custom_gpt=False)
            self.assertTrue(any("requires --custom-gpt" in e for e in e_gpt_noflag), e_gpt_noflag)

            # 2. Wrong GPT start/count and sda1..sda15 overlap still fail
            gpt_bad_cnt = td_p / "bad_gpt_cnt.xml"
            gpt_bad_cnt.write_text(
                '<?xml version="1.0" ?>\n<data>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="gpt0_primary.bin" label="PrimaryGPT" num_partition_sectors="7" physical_partition_number="0" start_sector="0"/>\n'
                '</data>\n',
                encoding="utf-8",
            )
            e_bad_cnt, _ = vr.check_qdl_xml(gpt_bad_cnt, self.cfg, custom_gpt=True)
            self.assertTrue(any("REDLINE VIOLATION" in e for e in e_bad_cnt), e_bad_cnt)
            self.assertTrue(any("PrimaryGPT" in e and "mismatch" in e for e in e_bad_cnt), e_bad_cnt)

            gpt_bad_bak = td_p / "bad_gpt_bak.xml"
            gpt_bad_bak.write_text(
                '<?xml version="1.0" ?>\n<data>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="gpt0_backup.bin" label="BackupGPT" num_partition_sectors="5" physical_partition_number="0" start_sector="123871220"/>\n'
                '</data>\n',
                encoding="utf-8",
            )
            e_bad_bak, _ = vr.check_qdl_xml(gpt_bad_bak, self.cfg, custom_gpt=True)
            self.assertTrue(any("BackupGPT" in e and "mismatch" in e for e in e_bad_bak), e_bad_bak)

            # 2b. Missing or inconsistent layout_summary.json fails
            no_layout_dir = td_p / "no_layout"
            no_layout_dir.mkdir()
            gpt_no_layout = no_layout_dir / "flash_gpt0_multiboot.xml"
            gpt_no_layout.write_text(gpt_xml.read_text(encoding="utf-8"), encoding="utf-8")
            e_no_layout, _ = vr.check_qdl_xml(gpt_no_layout, self.cfg, custom_gpt=True)
            self.assertTrue(any("layout_summary.json" in e for e in e_no_layout), e_no_layout)

            bad_layout_dir = td_p / "bad_layout"
            bad_layout_dir.mkdir()
            (bad_layout_dir / "layout_summary.json").write_text(
                _json.dumps({**layout, "last_usable_lba": 123871200}), encoding="utf-8"
            )
            gpt_bad_layout = bad_layout_dir / "flash_gpt0_multiboot.xml"
            gpt_bad_layout.write_text(gpt_xml.read_text(encoding="utf-8"), encoding="utf-8")
            e_bad_layout, _ = vr.check_qdl_xml(gpt_bad_layout, self.cfg, custom_gpt=True)
            self.assertTrue(any("inconsistent" in e for e in e_bad_layout), e_bad_layout)

            # 3. Exact Stage 2B sparse/header pair on identical macos range passes in --custom-gpt mode
            s2b_xml = td_p / "flash_stage2b_multiboot.xml"
            s2b_xml.write_text(
                '<?xml version="1.0" ?>\n<data>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="esp.fat" label="macos_esp" num_partition_sectors="262144" physical_partition_number="0" sparse="false" start_sector="64432128"/>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="macos_nvram.img" label="macos_nvram" num_partition_sectors="2048" physical_partition_number="0" sparse="false" start_sector="64694272"/>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="disk.sparse" label="macos" num_partition_sectors="59174907" physical_partition_number="0" sparse="true" start_sector="64696320"/>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="disk-header.sparse" label="macos" num_partition_sectors="59174907" physical_partition_number="0" sparse="true" start_sector="64696320"/>\n'
                '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="boot-elden-multiboot-signed.img" label="boot_a" num_partition_sectors="24576" physical_partition_number="4" sparse="false" start_sector="113318"/>\n'
                '</data>\n',
                encoding="utf-8",
            )
            e_s2b_ok, _ = vr.check_qdl_xml(s2b_xml, self.cfg, allow_boot_a=True, custom_gpt=True)
            self.assertEqual(e_s2b_ok, [], e_s2b_ok)

            # 4. Third duplicate, wrong order, non-header same-range file, or mismatched count still fail
            for name, body in (
                (
                    "third_dup.xml",
                    '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="disk.sparse" label="macos" num_partition_sectors="59174907" physical_partition_number="0" start_sector="64696320"/>\n'
                    '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="disk-header.sparse" label="macos" num_partition_sectors="59174907" physical_partition_number="0" start_sector="64696320"/>\n'
                    '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="disk-header.sparse" label="macos" num_partition_sectors="59174907" physical_partition_number="0" start_sector="64696320"/>\n',
                ),
                (
                    "reversed_order.xml",
                    '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="disk-header.sparse" label="macos" num_partition_sectors="59174907" physical_partition_number="0" start_sector="64696320"/>\n'
                    '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="disk.sparse" label="macos" num_partition_sectors="59174907" physical_partition_number="0" start_sector="64696320"/>\n',
                ),
                (
                    "non_header_dup.xml",
                    '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="disk.sparse" label="macos" num_partition_sectors="59174907" physical_partition_number="0" start_sector="64696320"/>\n'
                    '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="other.sparse" label="macos" num_partition_sectors="59174907" physical_partition_number="0" start_sector="64696320"/>\n',
                ),
                (
                    "count_mismatch.xml",
                    '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="disk.sparse" label="macos" num_partition_sectors="59174907" physical_partition_number="0" start_sector="64696320"/>\n'
                    '  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" filename="disk-header.sparse" label="macos" num_partition_sectors="59174900" physical_partition_number="0" start_sector="64696320"/>\n',
                ),
            ):
                p_bad = td_p / name
                p_bad.write_text(f'<?xml version="1.0" ?>\n<data>\n{body}</data>\n', encoding="utf-8")
                errs_bad, _ = vr.check_qdl_xml(p_bad, self.cfg, custom_gpt=True)
                self.assertTrue(any("overlaps earlier" in e for e in errs_bad), f"{name} should fail overlap: {errs_bad}")

    def test_pitfall87_ubwc_hidpi_refresh_sync_and_warmup_guard(self) -> None:
        """Pitfall #87: every TB322FC HiDPI scale must fit SM8750 UBWC 5.0 inside macOS AGX '&BGA',
        desktop.py/dpu_flip_host.cpp must guard it, and EldenStatus must sync internal Hz."""
        import struct
        import tomllib

        patch_text = vr.load_elden_patch_text(REPO_ROOT / "patches/v0.17.0-elden")
        self.assertEqual(vr.check_hidpi_ubwc_override_patch(patch_text), [])

        bad_dp = patch_text.replace("_ubwc_safe_hidpi_backing", "_plain_hidpi_backing")
        errs = vr.check_hidpi_ubwc_override_patch(bad_dp)
        self.assertTrue(any("_ubwc_safe_hidpi_backing" in e for e in errs), errs)

        asm_spec = importlib.util.spec_from_file_location(
            "elden_assemble_macos_p87", REPO_ROOT / "scripts/elden-assemble-macos.py"
        )
        assert asm_spec and asm_spec.loader
        asm = importlib.util.module_from_spec(asm_spec)
        asm_spec.loader.exec_module(asm)

        # Extract and execute desktop.py's _ubwc_safe_hidpi_backing from both v0.17.0-elden and
        # v1.0.0-elden patch 08 to verify exact behavioral parity with elden-assemble-macos.py.
        def _extract_desktop_fn(patch_rel: str, sig: str, *, include_context: bool = False) -> str:
            patch_text = (REPO_ROOT / patch_rel).read_text(encoding="utf-8")
            lines_out: list[str] = []
            in_fn = False
            for line in patch_text.splitlines():
                if not in_fn:
                    if line == f"+{sig}" or (include_context and line == f" {sig}"):
                        in_fn = True
                        lines_out.append(line[1:])
                else:
                    if line.startswith(("@@", "diff --git ")):
                        break
                    if include_context and line.startswith("-"):
                        continue
                    if not line:
                        break
                    prefix, rest = line[0], line[1:]
                    if prefix == "+" or (include_context and prefix == " "):
                        if rest == "" or (not rest.startswith(" ") and not rest.startswith("\t")):
                            if rest.startswith("def ") or rest.startswith("class "):
                                break
                            if rest == "":
                                lines_out.append("")
                                continue
                        lines_out.append(rest)
                    else:
                        break
            return "\n".join(lines_out).rstrip() + "\n"

        desktop_ubwc_fns = {}
        for series in ("v0.17.0-elden", "v1.0.0-elden", "v1.1.0-elden"):
            src = _extract_desktop_fn(
                f"patches/{series}/08-build-tools-and-signing.patch",
                "def _ubwc_safe_hidpi_backing(width, height):",
            )
            self.assertIn("def _ubwc_safe_hidpi_backing", src, f"Failed to extract from {series}")
            ns: dict[str, object] = {}
            exec(src, ns)
            desktop_ubwc_fns[series] = ns["_ubwc_safe_hidpi_backing"]
        desktop_ubwc_safe = desktop_ubwc_fns["v1.0.0-elden"]

        # Overflowing TB322FC scales must adjust identically across all implementations.
        self.assertEqual(asm.ubwc_required_bytes(1524, 2432) - asm.agx_min_alloc_bytes(1524, 2432), 12288)
        for raw_dim, expected_dim in (
            ((1524, 2432), (1524, 2434)),
            ((3474, 2176), (3474, 2178)),
            ((2432, 1524), (2432, 1538)),
        ):
            self.assertEqual(asm.ubwc_safe_hidpi_backing(*raw_dim), expected_dim)
            for fn in desktop_ubwc_fns.values():
                self.assertEqual(fn(*raw_dim), expected_dim)

        # Already-safe TB322FC dimensions must remain completely unchanged in all implementations.
        for safe_dim in (
            (1524, 2434),
            (1692, 2702),
            (1904, 3040),
            (2176, 3474),
            (2538, 4054),
            (2702, 1692),
            (3040, 1904),
            (4054, 2538),
        ):
            self.assertEqual(asm.ubwc_safe_hidpi_backing(*safe_dim), safe_dim)
            for fn in desktop_ubwc_fns.values():
                self.assertEqual(fn(*safe_dim), safe_dim)

        board_cfg = tomllib.loads((REPO_ROOT / "boards/elden/board.toml").read_text())
        display = board_cfg["display"]
        scales = display["hidpi"]["scales_percent"]
        for orientation_name, (w, h) in (
            ("portrait", display["panel"]["active"]),
            ("landscape", display["hidpi"]["native_active"]),
        ):
            packed = asm.build_hidpi_scale_resolutions(w, h, scales)
            self.assertEqual(len(packed), len(scales))
            for pct, blob in zip(scales, packed):
                bw, bh = struct.unpack(">II", blob)
                raw_w = 2 * ((w * 100 + pct // 2) // pct)
                raw_h = 2 * ((h * 100 + pct // 2) // pct)
                self.assertEqual(
                    desktop_ubwc_safe(raw_w, raw_h),
                    asm.ubwc_safe_hidpi_backing(raw_w, raw_h),
                    f"{orientation_name} {pct}% desktop.py vs elden-assemble-macos.py mismatch",
                )
                self.assertEqual((bw, bh), desktop_ubwc_safe(raw_w, raw_h))
                self.assertEqual(bw % 2, 0, f"{orientation_name} {pct}% width {bw} must be even")
                self.assertEqual(bh % 2, 0, f"{orientation_name} {pct}% height {bh} must be even")
                self.assertLessEqual(
                    asm.ubwc_required_bytes(bw, bh),
                    asm.agx_min_alloc_bytes(bw, bh),
                    f"{orientation_name} {pct}% ({bw}x{bh}) overflows macOS AGX '&BGA' UBWC 5.0 budget",
                )

        # Every explicit HiDPI logical_sizes (2x backing) and 1x low_res_sizes entry in
        # boards/elden/board.toml must stay even, <= 4096 px, and UBWC 5.0-safe WITHOUT
        # adjustment in BOTH portrait and landscape orientations.
        for w_land, h_land in display["hidpi"]["logical_sizes"]:
            self.assertEqual(w_land % 2, 0, f"HiDPI logical width {w_land} must be even")
            self.assertEqual(h_land % 2, 0, f"HiDPI logical height {h_land} must be even")
            for orient, (bw, bh) in (("portrait", (2 * h_land, 2 * w_land)), ("landscape", (2 * w_land, 2 * h_land))):
                self.assertLessEqual(max(bw, bh), 4096, f"HiDPI {orient} {w_land}x{h_land} backing {bw}x{bh} > 4096")
                self.assertEqual(
                    asm.ubwc_safe_hidpi_backing(bw, bh),
                    (bw, bh),
                    f"HiDPI {orient} {w_land}x{h_land} ({bw}x{bh}) unexpectedly triggers UBWC adjustment",
                )
                self.assertEqual(desktop_ubwc_safe(bw, bh), (bw, bh))
                self.assertLessEqual(asm.ubwc_required_bytes(bw, bh), asm.agx_min_alloc_bytes(bw, bh))
        for w_land, h_land in display["hidpi"].get("low_res_sizes", []):
            self.assertEqual(w_land % 2, 0, f"1x width {w_land} must be even")
            self.assertEqual(h_land % 2, 0, f"1x height {h_land} must be even")
            for orient, (bw, bh) in (("portrait", (h_land, w_land)), ("landscape", (w_land, h_land))):
                self.assertLessEqual(max(bw, bh), 4096)
                self.assertEqual(
                    asm.ubwc_safe_hidpi_backing(bw, bh),
                    (bw, bh),
                    f"1x {orient} {w_land}x{h_land} ({bw}x{bh}) unexpectedly triggers UBWC adjustment",
                )
                self.assertEqual(desktop_ubwc_safe(bw, bh), (bw, bh))
                self.assertLessEqual(asm.ubwc_required_bytes(bw, bh), asm.agx_min_alloc_bytes(bw, bh))

        # Verify v1.0.0-elden desktop.py::display_override and scripts/elden-assemble-macos.py produce
        # identical display-override.plist (including scale-resolutions) in BOTH portrait and landscape modes.
        import os, plistlib
        desktop_override_src = (
            _extract_desktop_fn("patches/v1.0.0-elden/08-build-tools-and-signing.patch", "def _ubwc_safe_hidpi_backing(width, height):")
            + "\n"
            + _extract_desktop_fn("patches/v1.0.0-elden/08-build-tools-and-signing.patch", "def display_override(work):", include_context=True)
        )
        self.assertIn("def display_override", desktop_override_src)
        override_ns: dict[str, object] = {
            "os": os,
            "plistlib": plistlib,
            "struct": struct,
            "PROJECT": REPO_ROOT,
            "runpy": type("_MockRunpy", (), {"run_path": staticmethod(lambda _p: {"CONFIG": board_cfg})})(),
        }
        exec(desktop_override_src, override_ns)
        desktop_display_override = override_ns["display_override"]
        prev_env = os.environ.get("ELDEN_HIDPI_PORTRAIT")
        try:
            with tempfile.TemporaryDirectory() as td:
                td_path = Path(td)
                for portrait_flag in (True, False):
                    os.environ["ELDEN_HIDPI_PORTRAIT"] = "1" if portrait_flag else "0"
                    plist_file, _rel_dest = desktop_display_override(td_path)
                    got_desktop = plistlib.loads(Path(plist_file).read_bytes())
                    got_macos = asm.build_display_override_dict(board_cfg, hidpi_portrait=portrait_flag)
                    self.assertEqual(
                        got_desktop,
                        got_macos,
                        f"v1.0.0 desktop.py vs elden-assemble-macos.py display-override.plist mismatch (portrait={portrait_flag})",
                    )
                    expected_hidpi = [
                        struct.pack(">II", 2 * (h if portrait_flag else w), 2 * (w if portrait_flag else h))
                        for w, h in display["hidpi"]["logical_sizes"]
                    ]
                    expected_1x = [
                        struct.pack(">III", (h if portrait_flag else w), (w if portrait_flag else h), 1)
                        for w, h in display["hidpi"].get("low_res_sizes", [])
                    ]
                    self.assertEqual(got_desktop["scale-resolutions"], expected_hidpi + expected_1x)
                    self.assertEqual(got_desktop["DisplayProductName"], "Legion Y700 Gen 4")
        finally:
            if prev_env is None:
                os.environ.pop("ELDEN_HIDPI_PORTRAIT", None)
            else:
                os.environ["ELDEN_HIDPI_PORTRAIT"] = prev_env

        # Verify tablet_selfcheck.py evaluate_refreshd_state handles dynamic 90/120/60 Hz and multi-display order.
        sc_spec = importlib.util.spec_from_file_location("tablet_selfcheck_p87", REPO_ROOT / "scripts/tablet_selfcheck.py")
        assert sc_spec and sc_spec.loader
        sc_mod = importlib.util.module_from_spec(sc_spec)
        sc_spec.loader.exec_module(sc_mod)
        self.assertEqual(sc_mod.evaluate_refreshd_state('REFRESHD_UP\n  "Hz" => 120', '{"mode":"auto"}')[0], "ok")
        self.assertEqual(sc_mod.evaluate_refreshd_state('REFRESHD_UP\n  "Hz" => 90', '{"mode":"auto","daily_hz":90}')[0], "ok")
        self.assertEqual(sc_mod.evaluate_refreshd_state('REFRESHD_UP\n  "Hz" => 120', '{"mode":"120"}')[0], "ok")
        self.assertEqual(sc_mod.evaluate_refreshd_state('REFRESHD_UP\n  "Hz" => 165', '{"mode":"auto"}')[0], "ok")
        # Fixed mode strictly enforces the selected Hz (165 Hz must FAIL when fixed 120 Hz is configured).
        self.assertEqual(sc_mod.evaluate_refreshd_state('REFRESHD_UP\n  "Hz" => 165', '{"mode":"120"}')[0], "fail")
        self.assertEqual(sc_mod.evaluate_refreshd_state('REFRESHD_UP\n  "Hz" => 90', '{"mode":"120"}')[0], "fail")
        self.assertEqual(sc_mod.evaluate_refreshd_state('REFRESHD_UP\n  "Hz" => 60', '{"mode":"120"}')[0], "fail")
        self.assertEqual(sc_mod.evaluate_refreshd_state('REFRESHD_UP\n  "Hz" => 165', '{"mode":"165"}')[0], "ok")
        self.assertEqual(sc_mod.evaluate_refreshd_state('REFRESHD_UP\n  "Hz" => 60', '{"mode":"60"}')[0], "ok")
        # External-only DisplaySets (missing internal panel UUID) must WARN rather than false-passing.
        ext_only = (
            'REFRESHD_UP\n'
            '  "CurrentInfo" => {\n    "Hz" => 60\n'
            '  "UnmirrorInfo" => {\n    "Hz" => 60\n'
            '  "UUID" => "A1B2C3D4-0000-0000-0000-000000001234"\n'
        )
        self.assertEqual(sc_mod.evaluate_refreshd_state(ext_only, '{"mode":"120"}')[0], "warn")
        self.assertEqual(sc_mod.evaluate_refreshd_state('REFRESHD_UP\n', '{"mode":"auto"}')[0], "warn")
        # Multi-display topology in real macOS plutil -p case-insensitive key order ("CurrentInfo" -> "UnmirrorInfo" -> "UUID")
        dual_plutil_ok = (
            'REFRESHD_UP\n'
            '  "CurrentInfo" => {\n    "Hz" => 120\n'
            '  "UnmirrorInfo" => {\n    "Hz" => 120\n'
            '  "UUID" => "4E474F50-4449-5350-0000-000000008750"\n'
            '  "CurrentInfo" => {\n    "Hz" => 60\n'
            '  "UnmirrorInfo" => {\n    "Hz" => 60\n'
            '  "UUID" => "A1B2C3D4-0000-0000-0000-000000001234"\n'
        )
        self.assertEqual(sc_mod.evaluate_refreshd_state(dual_plutil_ok, '{"mode":"auto","daily_hz":120}')[0], "ok")
        # Also verify ASCII-sorted order ("CurrentInfo" -> "UUID" -> "UnmirrorInfo")
        dual_ok = (
            'REFRESHD_UP\n'
            '  "CurrentInfo" => {\n    "Hz" => 120\n'
            '  "UUID" => "4E474F50-4449-5350-0000-000000008750"\n'
            '  "UnmirrorInfo" => {\n    "Hz" => 120\n'
            '  "CurrentInfo" => {\n    "Hz" => 60\n'
            '  "UUID" => "A1B2C3D4-0000-0000-0000-000000001234"\n'
            '  "UnmirrorInfo" => {\n    "Hz" => 60\n'
        )
        self.assertEqual(sc_mod.evaluate_refreshd_state(dual_ok, '{"mode":"auto","daily_hz":120}')[0], "ok")
        # Stale internal UnmirrorInfo (60 Hz) must STILL fail in both key orders
        for sample in (dual_plutil_ok, dual_ok):
            stale_internal = sample.replace('  "UnmirrorInfo" => {\n    "Hz" => 120', '  "UnmirrorInfo" => {\n    "Hz" => 60', 1)
            self.assertEqual(sc_mod.evaluate_refreshd_state(stale_internal, '{"mode":"auto","daily_hz":120}')[0], "fail")

        # Verify DisplayRefreshSync, EldenPad QoS, and EldenShaderWarmup presence.
        status_src = (REPO_ROOT / "tools/EldenStatus/EldenStatus.swift").read_text()
        self.assertIn("enum DisplayRefreshSync", status_src)
        self.assertIn("daemonTargetWsHz", status_src)
        self.assertNotIn("active.count == 1 ? active.first : nil", status_src)
        self.assertIn("sm8750-dpu-compressed-flips", status_src)
        pad_src = (REPO_ROOT / "tools/EldenStatus/EldenPad.swift").read_text()
        self.assertIn("QOS_CLASS_USER_INTERACTIVE", pad_src)
        warmup_src = (REPO_ROOT / "tools/EldenStatus/EldenShaderWarmup.swift").read_text()
        for tok in ("compiler.identity", "attempted_key", "recoverCrashMarker", "QOS_CLASS_BACKGROUND", "setpriority(PRIO_PROCESS, 0, 10)"):
            self.assertIn(tok, warmup_src)

    def test_pitfall112_dp_external_mode_switch_rollback_and_size_guard(self) -> None:
        """Pitfall #112: external DP mode-switch rollback, plug_gated reconciliation, vsync handoff & bounded size-mismatch retries."""
        p02 = (REPO_ROOT / "patches/v1.0.0-elden/02-display-dpu-backlight.patch").read_text(encoding="utf-8")
        p06 = (REPO_ROOT / "patches/v1.0.0-elden/06-dp.patch").read_text(encoding="utf-8")
        for tok in (
            "enum class PlugSync",
            "gopexternal::plugSync(fPlugged, fExternal, display)",
            "PlugSync::ReconcileMode",
            "struct FlipRetryGuard",
            "fExternalFlipGuard.settled(",
            "fHwVsyncLive = false;",
            "if (externalSwitch)\n+        swap_begin_gated();",
        ):
            self.assertIn(tok, p02, f"02-display-dpu-backlight.patch missing Pitfall #112 guard: {tok}")
        for tok in (
            "previous = dpuTiming(modes_.modes[mode_])",
            "chosen_ = previous;",
            "lastDemandMode_",
            "testModeSwitchRollbackAndFallback",
        ):
            self.assertIn(tok, p06, f"06-dp.patch missing Pitfall #112 guard: {tok}")

    def test_pitfall152_policy_no_kernel_dw_force_idle_guard(self) -> None:
        """Pitfall #152: Sm8750Policy.cpp must never write IODisplayWrangler IORequestIdle from kernel_task."""
        patch_all = vr.load_elden_patch_text(REPO_ROOT / "patches/v1.1.0-elden")
        self.assertEqual(vr.check_policy_no_kernel_dw_force_idle_patch(patch_all), [])
        self.assertTrue(vr.check_policy_no_kernel_dw_force_idle_patch(""))

        pol_sec = vr._extract_patch_section(patch_all, "drivers/common/policy/Sm8750Policy/Sm8750Policy.cpp") or ""
        self.assertTrue(pol_sec)
        bad_wrangler = patch_all.replace(
            pol_sec,
            pol_sec + '\n+        dict->setObject("IORequestIdle", kOSBooleanTrue);\n',
            1,
        )
        errs = vr.check_policy_no_kernel_dw_force_idle_patch(bad_wrangler)
        self.assertTrue(any("IORequestIdle" in e for e in errs), errs)

        bad_no_seq = patch_all.replace("sm8750-policy-display-sleep-seq", "sm8750-policy-removed")
        errs_seq = vr.check_policy_no_kernel_dw_force_idle_patch(bad_no_seq)
        self.assertTrue(any("sm8750-policy-display-sleep-seq" in e for e in errs_seq), errs_seq)

        bad_no_darkwake = patch_all.replace("iopmRootDomainReportUserInput(root)", "// removed")
        errs_dw = vr.check_policy_no_kernel_dw_force_idle_patch(bad_no_darkwake)
        self.assertTrue(any("iopmRootDomainReportUserInput(root)" in e for e in errs_dw), errs_dw)

    def test_thermal_warning_no_emergency_sleep_guard(self) -> None:
        """Pitfall #164: Sm8750Thermal iopmThermalWarningLevel() must always return 0u to avoid powerd emergency sleep lockout."""
        v11_patch = vr.load_elden_patch_text(REPO_ROOT / "patches/v1.1.0-elden")
        self.assertEqual(vr.check_thermal_warning_no_emergency_sleep_patch(v11_patch), [])
        self.assertTrue(vr.check_thermal_warning_no_emergency_sleep_patch(""))

        te_sec = vr._extract_patch_section(v11_patch, "drivers/soc/thermal/ThermalEnvelope.h") or ""
        self.assertTrue(te_sec)
        for bad_val in ("5u", "10u"):
            bad_te = te_sec.replace("+        return 0u;", f"+        return {bad_val};", 1)
            self.assertNotEqual(bad_te, te_sec)
            errs = vr.check_thermal_warning_no_emergency_sleep_patch(v11_patch.replace(te_sec, bad_te, 1))
            self.assertTrue(any("emergency sleep" in e and bad_val in e for e in errs), (bad_val, errs))

        pf_sec = vr._extract_patch_section(v11_patch, "drivers/soc/thermal/tests/pressure_filter.cpp") or ""
        self.assertTrue(pf_sec)
        bad_pf = pf_sec.replace("iopmThermalWarningLevel", "removedCheck")
        errs_pf = vr.check_thermal_warning_no_emergency_sleep_patch(v11_patch.replace(pf_sec, bad_pf, 1))
        self.assertTrue(any("pressure_filter.cpp" in e for e in errs_pf), errs_pf)

    def test_pitfall171_powerkey_fus_transition_fence_and_safe_cancel_guard(self) -> None:
        """Pitfall #171 (#110/#130): FUS/unlock transition fence, 10s defer + safe cancel sysctl, and os_log telemetry."""
        for series in ("v1.0.0-elden", "v1.1.0-elden"):
            ptext = vr.load_elden_patch_text(REPO_ROOT / "patches" / series)
            for tok in (
                "kSleepDeferMaxMs = 10000",
                "sm8750_policy_sleep_cancel",
                "sysctlSleepCancel",
                "sm8750_policy_sleep_protocol",
                "sm8750-policy-display-sleep-request",
                "if (nowMs >= deferDeadlineMs_)",
                "if (seq != deferPendingSeq_) return",
                "cancelled by userspace (safe abort)",
            ):
                self.assertIn(tok, ptext, f"{series} missing Pitfall #171 policy guard: {tok}")
            self.assertNotIn("power key (defer watchdog timeout)", ptext)

        pk = (REPO_ROOT / "scripts/elden_powerkey_sleep.c").read_text(encoding="utf-8")
        for tok in (
            "#define kDeferWatchdogMs         10000",
            "machdep.sm8750_policy_sleep_cancel",
            "cancel_kernel_sleep(",
            "is_transition_busy(",
            "machdep.sm8750_policy_sleep_protocol",
            "sm8750-policy-display-sleep-request",
            "eldenLockShown(",
            "ack.seq == powerSeq",
            "lock_still_ready(&ack)",
            "waitpid(pid, &status, WNOHANG)",
            "org.elden.powerkey-sleep",
            "unlocked_during_wait",
        ):
            self.assertIn(tok, pk, f"elden_powerkey_sleep.c missing Pitfall #171 guard: {tok}")
        self.assertNotIn("gLastPowerCancelAtMs", pk)

        sw = (REPO_ROOT / "tools/EldenLockSwitch.h").read_text(encoding="utf-8")
        for tok in ("eldenWriteFusHandoff", "eldenIsTransitionActiveAt", "/Users/Shared/elden-fus-handoff", "/var/run/elden-unlock-phase"):
            self.assertIn(tok, sw, f"EldenLockSwitch.h missing Pitfall #171 guard: {tok}")

        ss = (REPO_ROOT / "tools/EldenStatus/SleepService.swift").read_text(encoding="utf-8")
        self.assertIn("isFusOrUnlockTransitionActive", ss)
        rd = (REPO_ROOT / "tools/EldenStatus/elden-refreshd.swift").read_text(encoding="utf-8")
        self.assertIn("SleepService.isFusOrUnlockTransitionActive()", rd)

        es = (REPO_ROOT / "tools/EldenStatus/EldenStatus.swift").read_text(encoding="utf-8")
        self.assertIn("deadline: .now() + 10.2, execute: timeout", es)
        self.assertIn("schedulePostUnlockShieldAudit()", es)

        ud = (REPO_ROOT / "tools/EldenUnlock/elden-unlockd.mm").read_text(encoding="utf-8")
        for tok in ("writeUnlockPhase(", 'cmd == "ui_shown"', 'writeUnlockPhase("INVOKE")', 'writeUnlockPhase("UNLOCKING")'):
            self.assertIn(tok, ud, f"elden-unlockd.mm missing Pitfall #171 guard: {tok}")

        mech = (REPO_ROOT / "tools/EldenUnlock/Plugin/EldenUnlockMechanism.mm").read_text(encoding="utf-8")
        self.assertIn('\\"cmd\\":\\"ui_shown\\"', mech)
        self.assertIn("!visibleWindow.isVisible || !visibleWindow.contentView", mech)
        self.assertIn("peer.pid != gTouchOwner || epoch != gTouchEpoch", ud)
        self.assertNotIn('consoleIsUid0_ ? "SHOWN"', ud)
        self.assertTrue((REPO_ROOT / "tools/EldenPowerKeySleep/test_powerkey_bridge.sh").is_file())


if __name__ == "__main__":
    unittest.main()
