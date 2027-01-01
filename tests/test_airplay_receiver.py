#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Guard Elden AirPlay receiverSupports444 seeding and the MacBook sender helper."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]


def _load():
    spec = importlib.util.spec_from_file_location(
        "elden_assemble_macos_airplay", REPO_ROOT / "scripts/elden-assemble-macos.py"
    )
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


ASM = _load()


class TestAirplayReceiver(unittest.TestCase):
    def test_overlay_seeds_receiver_supports_444_false_once(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            upstream = root / "upstream"
            (upstream / "image").mkdir(parents=True)
            (upstream / "image/system-settings").write_text(
                "com.apple.airplay AVConferenceBasedScreenMirroring int 0 always\n",
                encoding="utf-8",
            )
            text = ASM.overlay_elden_system_settings(upstream, root / "work").read_text(encoding="utf-8")
            self.assertIn("com.apple.airplay receiverSupports444 bool false once", text)
            self.assertNotIn("com.apple.airplay AVConfBasedMirroringReceiverAllowAllDevices", text)

            (upstream / "image/system-settings").write_text(text, encoding="utf-8")
            kept = ASM.overlay_elden_system_settings(upstream, root / "work2").read_text(encoding="utf-8")
            self.assertEqual(kept.count("com.apple.airplay receiverSupports444 bool false once"), 1)

    def test_legacy_project_links_seeds_receiver_supports_444_false(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            upstream = root / "upstream"
            (upstream / "image").mkdir(parents=True)
            (upstream / "image/project-links.sh").write_text("#!/bin/sh\n", encoding="utf-8")
            text = ASM.overlay_elden_project_links(upstream, root / "work").read_text(encoding="utf-8")
            self.assertIn('defaults write "$_elden_pref" receiverSupports444 -bool false', text)

    def test_airplay_fix_tool_keeps_udp_visible_and_documents_sender_fallback(self) -> None:
        tool = (REPO_ROOT / "tools/elden-airplay-fix.sh").read_text(encoding="utf-8")
        self.assertIn("receiverSupports444 -bool false", tool)
        self.assertIn("AVConferenceBasedScreenMirroring -int 0", tool)
        self.assertIn("defaults delete \"$PLIST\" AVConfBasedMirroringReceiverAllowAllDevices", tool)
        self.assertNotIn("defaults write \"$PLIST\" AVConfBasedMirroringReceiverAllowAllDevices", tool)
        self.assertNotIn("/usr/bin/python3", tool)
        self.assertIn("/usr/bin/plutil", tool)
        docs = (REPO_ROOT / "docs/TROUBLESHOOTING.md").read_text(encoding="utf-8")
        self.assertIn("airplay-extend-display", docs)
        pack = (REPO_ROOT / "scripts/builder/elden-pack-boot.sh").read_text(encoding="utf-8")
        self.assertIn("overlay_elden_system_settings", pack)


if __name__ == "__main__":
    unittest.main()
