# SPDX-License-Identifier: BSD-2-Clause-Patent
import os
from pathlib import Path
import shutil
import subprocess
import unittest


class TestDesktopExtras(unittest.TestCase):
    def test_desktop_display_and_gestures(self) -> None:
        node = os.environ.get("NODE_BIN") or shutil.which("node")
        if not node or subprocess.run([node, "--version"], capture_output=True).returncode:
            if os.environ.get("GITHUB_ACTIONS") == "true":
                self.fail("Node.js is required in CI")
            self.skipTest("Set NODE_BIN to a working Node.js executable")
        directory = Path(__file__).resolve().parents[1] / "tools/EldenDesktopExtras/tests"
        result = subprocess.run(
            [node, "--test", "display.test.cjs", "gestures.test.cjs"],
            cwd=directory, text=True, capture_output=True, timeout=30,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
