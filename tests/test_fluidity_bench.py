#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Regression tests for tools/EldenBench/elden_fluidity_bench.sh Python discovery and dry-run."""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
BENCH_SCRIPT = REPO_ROOT / "tools/EldenBench/elden_fluidity_bench.sh"


def _extract_python_selector_snippet() -> str:
    text = BENCH_SCRIPT.read_text(encoding="utf-8")
    start = text.index("is_macos_python_stub()")
    end = text.index("\npy=", start)
    return text[start:end]


class TestFluidityBench(unittest.TestCase):
    def test_syntax_help_and_bash32_utf8_safety(self) -> None:
        self.assertTrue(BENCH_SCRIPT.is_file())
        res_n = subprocess.run(["bash", "-n", str(BENCH_SCRIPT)], capture_output=True, text=True)
        self.assertEqual(res_n.returncode, 0, res_n.stderr)

        res_h = subprocess.run(["bash", str(BENCH_SCRIPT), "--help"], capture_output=True, text=True)
        self.assertEqual(res_h.returncode, 0, res_h.stderr)
        self.assertIn("elden_fluidity_bench.sh", res_h.stdout)

        text = BENCH_SCRIPT.read_text(encoding="utf-8")
        bad = re.findall(r"\$[A-Za-z_][A-Za-z0-9_]*[^\x00-\x7f]", text)
        self.assertEqual(bad, [], f"Unbraced $var before non-ASCII breaks macOS Bash 3.2: {bad}")

    def test_dry_run_json_and_unset_home(self) -> None:
        env = dict(os.environ)
        env.pop("HOME", None)
        for flag in ("--quick", "--full"):
            with self.subTest(flag=flag):
                res = subprocess.run(
                    ["bash", str(BENCH_SCRIPT), flag, "--dry-run", "--json"],
                    capture_output=True,
                    text=True,
                    env=env,
                )
                self.assertEqual(res.returncode, 0, res.stderr)
                payload = json.loads(res.stdout)
                self.assertTrue(payload["synthetic"])
                self.assertEqual(payload["mode"], flag.lstrip("-"))

    def test_macos_python3_stub_guard(self) -> None:
        snippet = _extract_python_selector_snippet()
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            spy_log = root / "stub_invoked.log"
            fake_stub = root / "fake_usr_bin_python3"
            fake_stub.write_text(
                f'#!/usr/bin/env bash\necho INVOKED >> "{spy_log.as_posix()}"\nexit 0\n',
                encoding="utf-8",
            )
            fake_stub.chmod(0o755)

            fake_py = root / "real_python3"
            fake_py.write_text(
                f'#!/usr/bin/env bash\nexec "{Path(sys.executable).as_posix()}" "$@"\n',
                encoding="utf-8",
            )
            fake_py.chmod(0o755)

            empty_dev = root / "empty_dev"
            empty_dev.mkdir()

            # Case 0: Real unmodified is_macos_python_stub classifies system paths accurately.
            res0 = subprocess.run(
                [
                    "bash",
                    "-c",
                    "set -eu\n"
                    + snippet
                    + "\n"
                    "is_macos_python_stub /usr/bin/python3\n"
                    "is_macos_python_stub /usr/bin/python\n"
                    "! is_macos_python_stub /opt/elden/python/bin/python3\n"
                    "! is_macos_python_stub /opt/homebrew/bin/python3\n"
                    "echo OK\n",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res0.returncode, 0, res0.stderr)
            self.assertEqual(res0.stdout.strip(), "OK")

            # Case 1: Darwin without CLT/Xcode -> executable stub MUST NOT be invoked, select_python fails cleanly.
            res1 = subprocess.run(
                [
                    "bash",
                    "-c",
                    "set -eu\n"
                    + snippet
                    + "\n"
                    "uname() { echo Darwin; }\n"
                    "xcode-select() { return 2; }\n"
                    f"is_macos_python_stub() {{ [ \"$1\" = \"{fake_stub.as_posix()}\" ] || [ \"$1\" = /usr/bin/python3 ]; }}\n"
                    "macos_clt_python_ready() { return 1; }\n"
                    "command() {\n"
                    "  if [ \"$1\" = -v ]; then\n"
                    "    case \"$2\" in\n"
                    f"      python3|python) echo \"{fake_stub.as_posix()}\"; return 0 ;;\n"
                    "      *) return 1 ;;\n"
                    "    esac\n"
                    "  fi\n"
                    "  builtin command \"$@\"\n"
                    "}\n"
                    "select_python\n",
                ],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res1.returncode, 0, f"Expected failure without CLT, got: {res1.stdout!r}")
            self.assertEqual(res1.stdout.strip(), "")
            self.assertFalse(spy_log.exists(), "Stub python3 must never be executed when CLT is absent")

            # Case 2: Darwin without CLT, but a non-stub Python (e.g. Homebrew/Toolkit) exists -> selects it without touching stub.
            res2 = subprocess.run(
                [
                    "bash",
                    "-c",
                    "set -eu\n"
                    + snippet
                    + "\n"
                    "uname() { echo Darwin; }\n"
                    "xcode-select() { return 2; }\n"
                    f"is_macos_python_stub() {{ [ \"$1\" = \"{fake_stub.as_posix()}\" ] || [ \"$1\" = /usr/bin/python3 ]; }}\n"
                    "macos_clt_python_ready() { return 1; }\n"
                    "command() {\n"
                    "  if [ \"$1\" = -v ]; then\n"
                    "    case \"$2\" in\n"
                    f"      /opt/homebrew/bin/python3) echo \"{fake_py.as_posix()}\"; return 0 ;;\n"
                    f"      python3|python) echo \"{fake_stub.as_posix()}\"; return 0 ;;\n"
                    "      *) return 1 ;;\n"
                    "    esac\n"
                    "  fi\n"
                    "  builtin command \"$@\"\n"
                    "}\n"
                    "select_python\n",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res2.returncode, 0, res2.stderr)
            self.assertEqual(res2.stdout.strip(), fake_py.as_posix())
            self.assertFalse(spy_log.exists())

            # Case 3: Darwin with valid xcode-select -p containing executable usr/bin/python3 -> ready!
            valid_dev = root / "XcodeDev"
            (valid_dev / "usr/bin").mkdir(parents=True)
            dev_py = valid_dev / "usr/bin/python3"
            dev_py.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            dev_py.chmod(0o755)
            res3 = subprocess.run(
                [
                    "bash",
                    "-c",
                    "set -eu\n"
                    + snippet
                    + "\n"
                    f"xcode-select() {{ echo \"{valid_dev.as_posix()}\"; }}\n"
                    "macos_clt_python_ready && echo READY\n",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res3.returncode, 0, res3.stderr)
            self.assertEqual(res3.stdout.strip(), "READY")

            # Case 4: Darwin with xcode-select -p pointing to broken/empty dev dir -> NOT ready!
            res4 = subprocess.run(
                [
                    "bash",
                    "-c",
                    "set -eu\n"
                    + snippet
                    + "\n"
                    f"xcode-select() {{ echo \"{empty_dev.as_posix()}\"; }}\n"
                    "if macos_clt_python_ready; then echo READY; else echo SKIP; fi\n",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res4.returncode, 0, res4.stderr)
            self.assertEqual(res4.stdout.strip(), "SKIP")


if __name__ == "__main__":
    unittest.main()
