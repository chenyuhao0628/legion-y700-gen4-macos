#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Guard Elden Apple Music noHLS preference seeding for non-SEP tablets."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]


def _load():
    spec = importlib.util.spec_from_file_location(
        "elden_assemble_macos_music", REPO_ROOT / "scripts/elden-assemble-macos.py"
    )
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


ASM = _load()


class TestAppleMusicNoHls(unittest.TestCase):
    def test_overlay_keeps_upstream_nohls_and_adds_it_when_missing(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            upstream = root / "upstream"
            (upstream / "image").mkdir(parents=True)
            (upstream / "image/system-settings").write_text(
                "com.apple.Sharing PINPairingAirDrop bool false once\n",
                encoding="utf-8",
            )
            out = ASM.overlay_elden_system_settings(upstream, root / "work")
            text = out.read_text(encoding="utf-8")
            self.assertIn("com.apple.Music noHLS bool true once", text)
            self.assertEqual(text.count("com.apple.Music noHLS"), 1)

            (upstream / "image/system-settings").write_text(
                "com.apple.Music noHLS bool true once\n",
                encoding="utf-8",
            )
            kept = ASM.overlay_elden_system_settings(upstream, root / "work2")
            self.assertEqual(kept.read_text(encoding="utf-8").count("com.apple.Music noHLS"), 1)

    def test_legacy_project_links_without_system_settings_seeds_nohls(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            upstream = root / "upstream"
            (upstream / "image").mkdir(parents=True)
            (upstream / "image/project-links.sh").write_text(
                "#!/bin/sh\n# legacy project-links from the v1.0.0 pin\n",
                encoding="utf-8",
            )
            out = ASM.overlay_elden_project_links(upstream, root / "work")
            text = out.read_text(encoding="utf-8")
            self.assertIn("defaults write \"$_elden_pref\" noHLS -bool true", text)

            (upstream / "image/project-links.sh").write_text(
                "#!/bin/sh\nsettings=/opt/erhai/share/system-settings\n",
                encoding="utf-8",
            )
            kept = ASM.overlay_elden_project_links(upstream, root / "work2")
            self.assertNotIn("noHLS", kept.read_text(encoding="utf-8"))

    def test_recipe_and_pack_boot_stage_elden_system_settings(self) -> None:
        asm = (REPO_ROOT / "scripts/elden-assemble-macos.py").read_text(encoding="utf-8")
        pack = (REPO_ROOT / "scripts/builder/elden-pack-boot.sh").read_text(encoding="utf-8")
        self.assertIn("overlay_elden_system_settings", asm)
        self.assertIn("opt/erhai/share/system-settings", asm)
        self.assertIn("overlay_elden_system_settings", pack)
        self.assertIn("rewrite_desktop_recipe_system_settings", pack)

    def test_rewrite_recipe_adds_missing_settings_even_when_project_links_updated(self) -> None:
        import tomllib

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            recipe = root / "desktop.toml"
            recipe.write_text(
                'project_mounts = ["opt/erhai"]\n'
                'custom_top = "keep-me"\n\n'
                '[settings]\n'
                'locale = "zh_CN"\n\n'
                '[[file]]\n'
                'source = "/old/project-links.sh"\n'
                'path = "opt/erhai/libexec/erhai-project-links"\n'
                'volume = "Project"\n'
                'mode = 493\n',
                encoding="utf-8",
            )
            ASM.rewrite_desktop_recipe_system_settings(
                recipe, root / "new-settings", root / "new-links.sh"
            )
            parsed = tomllib.loads(recipe.read_text(encoding="utf-8"))
            self.assertEqual(parsed.get("custom_top"), "keep-me")
            by_path = {item["path"]: item for item in parsed["file"]}
            self.assertEqual(by_path["opt/erhai/libexec/erhai-project-links"]["source"], str(root / "new-links.sh"))
            self.assertEqual(by_path["opt/erhai/share/system-settings"]["source"], str(root / "new-settings"))


if __name__ == "__main__":
    unittest.main()
