#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit tests for elden_config.toml, verify_release.py safety gates, and repo compliance."""
from __future__ import annotations

import importlib.util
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

    for b in extra_blobs or []:
        parts.append(b)
    return b"".join(parts)


class TestEldenSafetyGates(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = tomllib.loads(CONFIG_PATH.read_text())

    def test_profiles_contain_zero_banned_modules(self) -> None:
        banned = set(self.cfg["modules"]["banned_module_names"])
        for pname, prof in self.cfg["profiles"].items():
            overlap = banned.intersection(prof["modules"])
            self.assertEqual(overlap, set(), f"Profile {pname} contains banned modules: {overlap}")

    def test_all_sha256_pins_are_valid_64_hex(self) -> None:
        for section in ("avb_redlines", "firmware"):
            for key, val in self.cfg[section].items():
                if "sha256" in key:
                    self.assertIsInstance(val, str)
                    self.assertEqual(len(val), 64, f"{section}.{key} length {len(val)} != 64")
                    bytes.fromhex(val)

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
        for path in REPO_ROOT.rglob("*"):
            if ".git" in path.parts or not path.is_file():
                continue
            self.assertNotIn(
                path.suffix.lower(),
                forbidden_exts,
                f"Forbidden binary file present in repository: {path.relative_to(REPO_ROOT)}",
            )

    def test_p3_safe_profile_passes_gate(self) -> None:
        blob = build_synthetic_boot_bin(self.cfg, "gpu_touch_wifi_usb_p3_safe")
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, _, info = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_p3_safe")
            self.assertEqual(errs, [], f"Unexpected P3 errors: {errs}")
            self.assertIn("org.erhai.driver.ErhaiPower", info["drivers"])
            self.assertIn("org.erhai.driver.ErhaiButtons", info["drivers"])

    def test_adt_split_boot_args_merging(self) -> None:
        # Simulate boot-build-kc.py splitting boot-args > 896 B into CommandLine + ADT /chosen/erhai-boot-args
        prof = self.cfg["profiles"]["gpu_touch_wifi_usb_p3_safe"]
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
            "gpu_touch_wifi_usb_p3_safe",
            boot_args_override=head_str,
            extra_blobs=[adt_prop],
        )
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "BOOT.BIN"
            p.write_bytes(blob)
            errs, _, info = vr.check_boot_bin(p, self.cfg, "gpu_touch_wifi_usb_p3_safe")
            self.assertEqual(errs, [], f"ADT split boot-args failed: {errs}")
            self.assertIn("erhai-boot-guard=300", info["boot_args"])


class TestEldenPatchRegressionInvariants(unittest.TestCase):
    """Static regression tests encoding real-hardware pitfalls so they can never silently recur."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = tomllib.loads(CONFIG_PATH.read_text())
        cls.patch_text = (REPO_ROOT / "patches/onepluspad-2pro-macos-v0.14.0-elden.patch").read_text()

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
        """Pitfall: Hardcoded OnePlus 3392x2400 dimensions in GopShot.h cause ENXIO ('no readable scanout')."""
        w = self.cfg["device"]["display_width"]
        h = self.cfg["device"]["display_height"]
        sec = self._file_section("userland/gop-shot/GopShot.h")
        self.assertIn(f"+#define GOP_SHOT_WIDTH {w}u", sec)
        self.assertIn(f"+#define GOP_SHOT_HEIGHT {h}u", sec)
        ng = self._file_section("drivers/soc/display/NativeGopDisplay/NativeGopDisplay.cpp")
        self.assertIn("+    if (result != kIOReturnSuccess)", ng)

    def test_erhai_power_readonly_guards_present(self) -> None:
        """Pitfall: Unmodified ErhaiPower writes OPLUS charger/pump properties and crashes/risks elden PMIC."""
        pwr = self._file_section("drivers/soc/power/ErhaiPower.cpp")
        bat = self._file_section("drivers/soc/power/protocol/BatteryBattmgr.c")
        self.assertIn("ELDEN_POWER_READONLY", pwr)
        self.assertIn("ELDEN_POWER_READONLY", bat)

    def test_policy_screen_off_wakes_with_sleep_disabled(self) -> None:
        """Pitfall: Checking !in.sleepOn before in.screen == Screen::off disables power-key display wake."""
        pol = self._file_section("drivers/common/policy/Sm8750Policy/Policy.h")
        idx_off = pol.find("if (in.screen == Screen::off)")
        idx_sleep_added = pol.find("+    if (!in.sleepOn)")
        self.assertNotEqual(idx_off, -1, "Policy.h hunk missing Screen::off branch")
        self.assertNotEqual(idx_sleep_added, -1, "Policy.h must move !in.sleepOn below Screen::off")
        self.assertLess(idx_off, idx_sleep_added, "Screen::off must precede !in.sleepOn")

    def test_board_toml_adsp_size_and_swapped_buttons(self) -> None:
        """Pitfall: OnePlus ADSP 0x05080000 overflows elden adspslpi_region (0x03a80000); Vol+/Vol- are swapped."""
        bt = self._file_section("boards/erhai/board.toml")
        self.assertIn("+image_size = 0x03a80000", bt)
        self.assertIn("+pon_vol_down_bit = 0x40", bt)
        self.assertIn("+gpio_vol_up_bit = 0x01", bt)

    def test_selfcheck_dbg3_chunks_stay_under_serial_buffer_limit(self) -> None:
        """Pitfall: Single DBG3 lines > ~300 chars get truncated by USB CDC-ACM line buffer."""
        import ast
        src = (REPO_ROOT / "scripts/tablet_selfcheck.py").read_text()
        tree = ast.parse(src)
        found_chunks = False
        for node in ast.walk(tree):
            if isinstance(node, ast.Assign):
                for t in node.targets:
                    if isinstance(t, ast.Name) and t.id == "chunks" and isinstance(node.value, ast.List):
                        found_chunks = True
                        for elt in node.value.elts:
                            if isinstance(elt, ast.Tuple) and len(elt.elts) == 2:
                                cmd_node = elt.elts[1]
                                if isinstance(cmd_node, ast.Constant) and isinstance(cmd_node.value, str):
                                    self.assertLess(
                                        len(cmd_node.value),
                                        220,
                                        f"DBG3 chunk too long ({len(cmd_node.value)} chars): {cmd_node.value}",
                                    )
        self.assertTrue(found_chunks, "Expected chunked DBG3 commands in tablet_selfcheck.py")


if __name__ == "__main__":
    unittest.main()
