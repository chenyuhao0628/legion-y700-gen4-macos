# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Run the actual freestanding gesture recognizer from the stable board patch."""
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

TESTS = Path(__file__).resolve().parent
PATCHES = (
    TESTS.parent / "patches/v1.0.0-elden/03-touch-pen-vkbd.patch",
    TESTS.parent / "patches/v1.1.0-elden/03-touch-pen-vkbd.patch",
)
TOUCH = "drivers/board/erhai/touch"


class DoubleTapTest(unittest.TestCase):
    @unittest.skipUnless(shutil.which("c++") and shutil.which("git"), "needs git and c++")
    def test_gesture_frames(self):
        for patch in PATCHES:
            with self.subTest(patch=patch.parent.name), tempfile.TemporaryDirectory() as tmp:
                subprocess.run(["git", "apply", "--include=" + TOUCH + "/DoubleTap.h", patch],
                               cwd=tmp, check=True)
                exe = Path(tmp) / "double-tap"
                subprocess.run(["c++", "-std=c++17", "-I", Path(tmp) / TOUCH,
                                TESTS / "elden_double_tap.cpp", "-o", exe], check=True)
                subprocess.run([exe], check=True)
