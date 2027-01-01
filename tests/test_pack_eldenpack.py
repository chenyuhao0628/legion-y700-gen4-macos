#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
import hashlib
import json
import os
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "scripts"))
import pack_eldenpack  # noqa: E402


class TestPackEldenpack(unittest.TestCase):
    def test_pack_example_theme_and_slot_plugin(self):
        with tempfile.TemporaryDirectory() as tmp:
            out_theme = Path(tmp) / "theme.eldenpack"
            manifest, digest = pack_eldenpack.build_eldenpack(
                REPO_ROOT / "plugins/examples/theme-transparent-demo", out_theme
            )
            self.assertEqual(manifest["id"], "com.elden.example.keyboard-transparent-demo")
            self.assertEqual(manifest["kind"], "theme_pack")
            self.assertEqual(digest, hashlib.sha256(out_theme.read_bytes()).hexdigest())
            with zipfile.ZipFile(out_theme) as zf:
                names = set(zf.namelist())
                self.assertIn("manifest.json", names)
                self.assertIn("theme.json", names)

            out_slot = Path(tmp) / "slot.eldenpack"
            s_manifest, s_digest = pack_eldenpack.build_eldenpack(
                REPO_ROOT / "plugins/examples/keyboard-slot-demo", out_slot
            )
            self.assertEqual(s_manifest["slot"], "slot.keyboard")
            self.assertEqual(s_digest, hashlib.sha256(out_slot.read_bytes()).hexdigest())

            out_ime = Path(tmp) / "ime.eldenpack"
            i_manifest, i_digest = pack_eldenpack.build_eldenpack(
                REPO_ROOT / "plugins/examples/ime-shuangpin-demo", out_ime
            )
            self.assertEqual(i_manifest["slot"], "slot.keyboard.ime")
            self.assertEqual(i_digest, hashlib.sha256(out_ime.read_bytes()).hexdigest())

            out_inline = Path(tmp) / "inline.eldenpack"
            p_manifest, p_digest = pack_eldenpack.build_eldenpack(
                REPO_ROOT / "plugins/examples/inline-monitor-demo", out_inline
            )
            self.assertEqual(p_manifest["slot"], "center.page")
            self.assertEqual(p_digest, hashlib.sha256(out_inline.read_bytes()).hexdigest())

    def test_reject_symlink_traversal_spoof_and_caps_in_theme(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            # Symlink rejected
            d_sym = base / "sym"
            d_sym.mkdir()
            (d_sym / "manifest.json").write_text(json.dumps({
                "api_version": 2, "id": "com.test.sym", "name": "S", "version": "1.0.0",
                "kind": "theme_pack", "slot": "keyboard.theme", "payload": "theme.json", "capabilities": []
            }))
            (d_sym / "theme.json").write_text("{}")
            os.symlink("/etc/hosts", d_sym / "evil_link")
            with self.assertRaises(pack_eldenpack.PackValidationError):
                pack_eldenpack.validate_package_dir(d_sym)

            # Traversal rejected
            d_trav = base / "trav"
            d_trav.mkdir()
            (d_trav / "manifest.json").write_text(json.dumps({
                "api_version": 2, "id": "com.test.trav", "name": "T", "version": "1.0.0",
                "kind": "theme_pack", "slot": "keyboard.theme", "payload": "../outside.json", "capabilities": []
            }))
            with self.assertRaises(pack_eldenpack.PackValidationError):
                pack_eldenpack.validate_package_dir(d_trav)

            # Builtin namespace spoof rejected
            d_spoof = base / "spoof"
            d_spoof.mkdir()
            (d_spoof / "manifest.json").write_text(json.dumps({
                "api_version": 2, "id": "org.elden.builtin.spoof", "name": "X", "version": "1.0.0",
                "kind": "theme_pack", "slot": "keyboard.theme", "payload": "theme.json", "capabilities": []
            }))
            (d_spoof / "theme.json").write_text("{}")
            with self.assertRaises(pack_eldenpack.PackValidationError):
                pack_eldenpack.validate_package_dir(d_spoof)

            # Theme pack requesting capabilities rejected
            d_caps = base / "caps"
            d_caps.mkdir()
            (d_caps / "manifest.json").write_text(json.dumps({
                "api_version": 2, "id": "com.test.caps", "name": "C", "version": "1.0.0",
                "kind": "theme_pack", "slot": "keyboard.theme", "payload": "theme.json",
                "capabilities": ["input.key_event"]
            }))
            (d_caps / "theme.json").write_text("{}")
            with self.assertRaises(pack_eldenpack.PackValidationError):
                pack_eldenpack.validate_package_dir(d_caps)

    def test_official_registry_json_valid(self):
        reg_path = REPO_ROOT / "registry/plugins-v2.json"
        data = json.loads(reg_path.read_text(encoding="utf-8"))
        self.assertEqual(data["schema_version"], 2)
        self.assertGreaterEqual(len(data["items"]), 3)
        for item in data["items"]:
            self.assertTrue(item["download_url"].startswith("https://"))


if __name__ == "__main__":
    unittest.main()
