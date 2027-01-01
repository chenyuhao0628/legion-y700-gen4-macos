#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Replay Android shell responses without connecting to a tablet."""
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from multiboot import android_boot  # noqa: E402


class AndroidBootTests(unittest.TestCase):
    def setUp(self):
        self.shell = {
            ("cat", "/proc/cmdline"): b"ufsffu.boot_mode=normal androidboot.serialno=PRIVATE\n",
            ("cat", "/proc/bootconfig"): (
                b'androidboot.slot_suffix = "_a"\nandroidboot.bootreason = "hard_reset"\n'
                b'androidboot.serialno = "PRIVATE"\nandroidboot.mode = "PRIVATE"\n'
                b'# androidboot.force_normal_boot=0\n'
            ),
            ("getprop", "ro.boot.slot_suffix"): b"_a\n",
            ("getprop", "sys.boot.reason"): b"reboot,hard_reset,PRIVATE\n",
        }

    def run_adb(self, cmd, **kwargs):
        self.assertEqual(cmd[:4], ["adb", "-s", "PRIVATE", "shell"])
        if cmd[4] == "cat":
            self.assertIn(cmd[5], android_boot.SOURCES.values())
        else:
            self.assertEqual(cmd[4], "getprop")
            self.assertIn(cmd[5], android_boot.PROPERTIES)
        self.assertEqual(len(cmd), 6)
        output = self.shell.get(tuple(cmd[4:]))
        return subprocess.CompletedProcess(cmd, int(output is None), output or b"", b"denied: PRIVATE")

    def capture(self, *args):
        output = StringIO()
        with patch.object(subprocess, "run", self.run_adb), redirect_stdout(output):
            self.assertEqual(android_boot.main(["-s", "PRIVATE", *args]), 0)
        self.assertNotIn("PRIVATE", output.getvalue().upper())
        return json.loads(output.getvalue())

    def test_collect_direct_and_menu_boots(self):
        direct = self.capture("direct")
        readings = direct["readings"]
        self.assertIsNone(readings["chosen"])
        self.assertEqual(readings["sys.boot.reason"], "reboot,hard_reset,other")
        self.assertEqual(readings["cmdline"], {"ufsffu.boot_mode": "normal"})
        self.assertEqual(readings["bootconfig"], {
            "androidboot.slot_suffix": "_a", "androidboot.bootreason": "hard_reset",
            "androidboot.mode": "other", "androidboot.force_normal_boot": "absent",
        })
        self.shell[("cat", "/proc/bootconfig")] = b'androidboot.force_normal_boot = "0"\nandroidboot.slot_suffix=_b'
        self.shell[("getprop", "ro.boot.slot_suffix")] = b"_b"
        with tempfile.TemporaryDirectory() as td:
            prior = Path(td) / "direct.json"
            direct["readings"]["PRIVATE"] = "PRIVATE"
            prior.write_text(json.dumps(direct))
            menu = self.capture("menu", "--compare", str(prior))
        self.assertEqual(menu["changed_vs_direct"], ["bootconfig", "ro.boot.slot_suffix"])
        self.assertEqual(menu["readings"]["bootconfig"]["androidboot.force_normal_boot"], "0")

    def test_charger_and_recovery_fields_stay_separate_from_android_properties(self):
        self.shell[("cat", android_boot.SOURCES["chosen"])] = b"ufsffu.boot_mode=charger\0"
        self.shell[("cat", "/proc/bootconfig")] = b'androidboot.mode = "recovery"\nandroidboot.force_normal_boot=1'
        self.shell[("getprop", "ro.bootmode")] = b"normal"
        data = self.capture("direct")["readings"]
        self.assertEqual(data["chosen"], {"ufsffu.boot_mode": "charger"})
        self.assertEqual(data["bootconfig"], {"androidboot.mode": "recovery", "androidboot.force_normal_boot": "1"})
        self.assertEqual(data["ro.bootmode"], "normal")

    def test_restricted_proc_and_failed_adb_never_infer_missing_key(self):
        self.shell = {("getprop", "ro.boot.bootreason"): b"power_key\n"}
        data = self.capture("direct")["readings"]
        self.assertIsNone(data["bootconfig"])
        self.assertEqual(data["ro.boot.bootreason"], "power_key")
        self.shell.clear()
        err = StringIO()
        with redirect_stderr(err), self.assertRaises(SystemExit) as exc:
            self.capture("direct")
        self.assertEqual(exc.exception.code, 2)
        self.assertNotIn("PRIVATE", err.getvalue())


if __name__ == "__main__":
    unittest.main()
