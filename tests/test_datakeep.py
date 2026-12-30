#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Regression tests for tools/DataKeep (f2fs online-shrink target calculator and helpers).

Covers the boundary cases called out in review:
- parse_dump() field extraction,
- segment alignment and slack reservation (new_block_count must fit in the partition),
- negative slack rejection (corrupt/inconsistent superblock data),
- too-small partition -> new main segment count <= 0 must FAIL,
- no-shrink requests (new_segments >= main_segments) must FAIL,
- tools/DataKeep/build.sh passes `bash -n`.
"""
from __future__ import annotations

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DATAKEEP = REPO_ROOT / "tools" / "DataKeep"
CALC = DATAKEEP / "f2fs_resize_calc.py"
BUILD_SH = DATAKEEP / "build.sh"

# TB322FC / Y700 Gen 4 documented values (docs/PRESERVE_DATA_COEXIST.zh.md).
BLOCK_COUNT = 55418451
MAIN_BLKADDR = 171520
MAIN_SEGMENTS = 107904
PART_BLOCKS = 29361752


def _load_calc_module():
    spec = importlib.util.spec_from_file_location("f2fs_resize_calc", CALC)
    modulo = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(modulo)
    return modulo


def _run_calc(*args: object) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(CALC), *[str(a) for a in args]],
        capture_output=True,
        text=True,
        timeout=60,
    )


def _fs_fields(part_blocks: int = PART_BLOCKS) -> list[object]:
    return [
        "--block-count", BLOCK_COUNT,
        "--main-blkaddr", MAIN_BLKADDR,
        "--main-segments", MAIN_SEGMENTS,
        "--part-blocks", part_blocks,
    ]


class ParseDumpTests(unittest.TestCase):
    def test_parse_dump_reads_superblock_fields(self):
        calc = _load_calc_module()
        with tempfile.TemporaryDirectory() as td:
            dump = Path(td) / "dump.txt"
            dump.write_text(
                "Info: Debug level = 1\n"
                "block_count      [1234: 55418451]\n"
                "- main_blkaddr       [....: 171520]\n"
                "segment_count_main   [....: 107904]\n",
                encoding="utf-8",
            )
            self.assertEqual(
                calc.parse_dump(str(dump)),
                (BLOCK_COUNT, MAIN_BLKADDR, MAIN_SEGMENTS),
            )

    def test_parse_dump_missing_field_exits(self):
        calc = _load_calc_module()
        with tempfile.TemporaryDirectory() as td:
            dump = Path(td) / "dump.txt"
            dump.write_text("block_count [1234: 55418451]\n", encoding="utf-8")
            with self.assertRaises(SystemExit):
                calc.parse_dump(str(dump))

    def test_cli_accepts_dump_file(self):
        with tempfile.TemporaryDirectory() as td:
            dump = Path(td) / "dump.txt"
            dump.write_text(
                "block_count      [1234: 55418451]\n"
                "main_blkaddr     [1234: 171520]\n"
                "segment_count_main [1234: 107904]\n",
                encoding="utf-8",
            )
            res = _run_calc("--dump-file", dump, "--part-blocks", PART_BLOCKS)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("RESULT: PASS", res.stdout)
            self.assertIn("ioctl_target       = 29361664", res.stdout)


class SegmentMathTests(unittest.TestCase):
    def test_documented_example_aligns_and_fits(self):
        res = _run_calc(*_fs_fields())
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("RESULT: PASS", res.stdout)
        self.assertIn("slack              = 83", res.stdout)
        self.assertIn("new_main_segments  = 57012", res.stdout)
        self.assertIn("ioctl_target       = 29361664", res.stdout)
        self.assertIn("new_block_count    = 29361747", res.stdout)
        self.assertNotIn("FAIL:", res.stdout)

    def test_slack_is_reserved_before_segment_rounding(self):
        # part_blocks == the documented ioctl target: naive math would produce
        # new_block_count 29361747 > 29361664 and wrongly FAIL; reserving slack
        # picks the previous segment (ioctl 29361152, block_count 29361235).
        res = _run_calc(*_fs_fields(29361664))
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("RESULT: PASS", res.stdout)
        self.assertIn("new_main_segments  = 57011", res.stdout)
        self.assertIn("ioctl_target       = 29361152", res.stdout)
        self.assertIn("new_block_count    = 29361235", res.stdout)

    def test_every_ioctl_target_is_segment_aligned(self):
        res = _run_calc(*_fs_fields())
        target = int(res.stdout.split("ioctl_target       = ")[1].split()[0])
        self.assertEqual(target % 512, 0)
        new_bc = int(res.stdout.split("new_block_count    = ")[1].split()[0])
        self.assertLessEqual(new_bc, PART_BLOCKS)


class BoundaryRejectionTests(unittest.TestCase):
    def test_negative_slack_is_rejected(self):
        res = _run_calc(
            "--block-count", 100,
            "--main-blkaddr", MAIN_BLKADDR,
            "--main-segments", MAIN_SEGMENTS,
            "--part-blocks", PART_BLOCKS,
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("slack=", res.stderr)

    def test_partition_too_small_for_any_main_segment(self):
        res = _run_calc(
            "--block-count", BLOCK_COUNT,
            "--main-blkaddr", MAIN_BLKADDR,
            "--main-segments", MAIN_SEGMENTS,
            "--part-blocks", 100000,
        )
        self.assertEqual(res.returncode, 1)
        self.assertIn("new main segment count <= 0", res.stdout)
        self.assertNotIn("RESULT: PASS", res.stdout)

    def test_no_shrink_when_partition_keeps_all_segments(self):
        res = _run_calc(*_fs_fields(60000000))
        self.assertEqual(res.returncode, 1)
        self.assertIn("没有缩小", res.stdout)
        self.assertNotIn("RESULT: PASS", res.stdout)


class HelperScriptTests(unittest.TestCase):
    def test_datakeep_build_script_syntax(self):
        res = subprocess.run(
            ["bash", "-n", str(BUILD_SH)],
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(res.returncode, 0, f"bash -n failed for {BUILD_SH}: {res.stderr}")


if __name__ == "__main__":
    unittest.main()
