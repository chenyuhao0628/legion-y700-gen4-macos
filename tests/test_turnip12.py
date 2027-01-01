# SPDX-License-Identifier: BSD-2-Clause-Patent
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from scripts.split_elden_patch import load_series_diffs
from tools.EldenMetalNPU.native import graphics, stage
from tools.EldenMetalNPU.runtime import driver


class Turnip12(unittest.TestCase):
    def test_lockstep(self):
        patches = Path(__file__).resolve().parents[1] / "patches/v1.1.0-elden"
        series, files = load_series_diffs(patches)
        self.assertLess(series.index("06-gpu.patch"), series.index("06-turnipmetal-1.2.patch"))
        self.assertEqual(stage.METAL, driver.PIN)
        self.assertIn(f'+commit = "{driver.PIN}"', files["pins/turnipmetal.lock.toml"])

    def test_unknown_gpu_layout_fails_before_compile(self):
        with tempfile.TemporaryDirectory() as folder:
            gpu = Path(folder)
            (gpu / "objects.json").write_text(json.dumps(["/build/other.o"]))
            with self.assertRaisesRegex(ValueError, "object order"):
                graphics.object_list(gpu)

    def test_missing_and_linked_objects_rejected(self):
        with tempfile.TemporaryDirectory() as folder:
            gpu = Path(folder)
            name = "/build/native-kexts/Sm8750Gpu/VendorFirmware.o"
            (gpu / "objects.json").write_text(json.dumps([name]))
            obj = gpu / "VendorFirmware.o"
            with patch.object(graphics, "OBJECT_LIST", graphics.sha256(name.encode()).hexdigest()):
                with self.assertRaisesRegex(ValueError, "incomplete"):
                    graphics.object_list(gpu)
                obj.symlink_to("objects.json")
                with self.assertRaisesRegex(ValueError, "incomplete"):
                    graphics.object_list(gpu)
                obj.unlink()
                obj.touch()
                self.assertEqual(graphics.object_list(gpu), [obj])

    def test_unrecognized_sdk_rejected(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "IOKit").mkdir()
            (root / "IOKit/IOUserClient.h").write_text("// unknown")
            with self.assertRaisesRegex(ValueError, "unexpected IOUserClient"):
                graphics.sdk_headers(root, root / "build")
