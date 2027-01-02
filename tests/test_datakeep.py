#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Regression tests for tools/DataKeep (f2fs online-shrink target calculator and helpers).

Covers the boundary cases called out in review:
- parse_dump() field extraction (including superblock layout parameters),
- segment/section alignment and slack reservation (new_block_count must fit in the partition),
- negative slack rejection (corrupt/inconsistent superblock data),
- too-small partition -> new main segment count <= 0 must FAIL,
- no-shrink requests (new_segments >= main_segments) must FAIL,
- unsupported superblock params (anything other than log_blocksize=12,
  log_blocks_per_seg=9, segs_per_sec=1) must be rejected before any target is printed,
- mismatched manual overrides / missing dump fields must be rejected,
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
LOG_BLOCKSIZE = 12
LOG_BLOCKS_PER_SEG = 9
SEGS_PER_SEC = 1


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
        "--log-blocksize", LOG_BLOCKSIZE,
        "--log-blocks-per-seg", LOG_BLOCKS_PER_SEG,
        "--segs-per-sec", SEGS_PER_SEC,
        "--part-blocks", part_blocks,
    ]


def _dump_text(
    block_count: int = BLOCK_COUNT,
    main_blkaddr: int = MAIN_BLKADDR,
    main_segments: int = MAIN_SEGMENTS,
    log_blocksize: int = LOG_BLOCKSIZE,
    log_blocks_per_seg: int = LOG_BLOCKS_PER_SEG,
    segs_per_sec: int = SEGS_PER_SEC,
) -> str:
    return (
        f"block_count        [0x 34d9e53 : {block_count}]\n"
        f"main_blkaddr       [0x 29e00 : {main_blkaddr}]\n"
        f"segment_count_main [0x 1a580 : {main_segments}]\n"
        f"log_blocksize      [0x c : {log_blocksize}]\n"
        f"log_blocks_per_seg [0x 9 : {log_blocks_per_seg}]\n"
        f"segs_per_sec       [0x 1 : {segs_per_sec}]\n"
    )


class ParseDumpTests(unittest.TestCase):
    def test_parse_dump_reads_superblock_fields(self):
        calc = _load_calc_module()
        with tempfile.TemporaryDirectory() as td:
            dump = Path(td) / "dump.txt"
            dump.write_text(_dump_text(), encoding="utf-8")
            self.assertEqual(
                calc.parse_dump(str(dump)),
                {
                    "block_count": BLOCK_COUNT,
                    "main_blkaddr": MAIN_BLKADDR,
                    "segment_count_main": MAIN_SEGMENTS,
                    "log_blocksize": LOG_BLOCKSIZE,
                    "log_blocks_per_seg": LOG_BLOCKS_PER_SEG,
                    "segs_per_sec": SEGS_PER_SEC,
                },
            )

    def test_parse_dump_missing_field_exits(self):
        calc = _load_calc_module()
        with tempfile.TemporaryDirectory() as td:
            dump = Path(td) / "dump.txt"
            dump.write_text("block_count [1234: 55418451]\n", encoding="utf-8")
            with self.assertRaises(SystemExit):
                calc.parse_dump(str(dump))

    def test_parse_dump_missing_superblock_param_exits(self):
        calc = _load_calc_module()
        with tempfile.TemporaryDirectory() as td:
            dump = Path(td) / "dump.txt"
            dump.write_text(
                _dump_text().replace("segs_per_sec       [0x 1 : 1]\n", ""),
                encoding="utf-8",
            )
            with self.assertRaises(SystemExit):
                calc.parse_dump(str(dump))

    def test_cli_accepts_dump_file(self):
        with tempfile.TemporaryDirectory() as td:
            dump = Path(td) / "dump.txt"
            dump.write_text(_dump_text(), encoding="utf-8")
            res = _run_calc("--dump-file", dump, "--part-blocks", PART_BLOCKS)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("RESULT: PASS", res.stdout)
            self.assertIn("ioctl_target       = 29361664", res.stdout)
            self.assertIn("log_blocksize      = 12", res.stdout)
            self.assertIn("log_blocks_per_seg = 9", res.stdout)
            self.assertIn("segs_per_sec       = 1", res.stdout)
            self.assertIn("blocks_per_sec     = 512", res.stdout)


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

    def test_every_ioctl_target_is_section_aligned(self):
        res = _run_calc(*_fs_fields())
        target = int(res.stdout.split("ioctl_target       = ")[1].split()[0])
        blocks_per_sec = int(res.stdout.split("blocks_per_sec     = ")[1].split()[0])
        self.assertEqual(blocks_per_sec, 512 * SEGS_PER_SEC)
        self.assertEqual(target % blocks_per_sec, 0)
        new_bc = int(res.stdout.split("new_block_count    = ")[1].split()[0])
        self.assertLessEqual(new_bc, PART_BLOCKS)


class SectionParamRejectionTests(unittest.TestCase):
    """Review: only the verified layout (12 / 9 / 1) may be calculated."""

    def _run_dump(self, **overrides: int) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory() as td:
            dump = Path(td) / "dump.txt"
            dump.write_text(_dump_text(**overrides), encoding="utf-8")
            return _run_calc("--dump-file", dump, "--part-blocks", PART_BLOCKS)

    def _assert_rejected(self, res: subprocess.CompletedProcess[str], needle: str) -> None:
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        self.assertIn("FAIL:", res.stdout)
        self.assertIn(needle, res.stdout)
        self.assertNotIn("ioctl_target", res.stdout)
        self.assertNotIn("RESULT: PASS", res.stdout)

    def test_dump_rejects_unsupported_segs_per_sec(self):
        self._assert_rejected(self._run_dump(segs_per_sec=2), "segs_per_sec=2")

    def test_dump_rejects_unsupported_log_blocksize(self):
        self._assert_rejected(self._run_dump(log_blocksize=11), "log_blocksize=11")

    def test_dump_rejects_unsupported_log_blocks_per_seg(self):
        self._assert_rejected(self._run_dump(log_blocks_per_seg=10), "log_blocks_per_seg=10")

    def test_manual_rejects_unsupported_segs_per_sec(self):
        self._assert_rejected(_run_calc(*_fs_fields(), "--segs-per-sec", 2), "segs_per_sec=2")

    def test_manual_rejects_unsupported_log_blocksize(self):
        self._assert_rejected(_run_calc(*_fs_fields(), "--log-blocksize", 11), "log_blocksize=11")

    def test_manual_rejects_unsupported_log_blocks_per_seg(self):
        self._assert_rejected(_run_calc(*_fs_fields(), "--log-blocks-per-seg", 10), "log_blocks_per_seg=10")

    def test_manual_rejects_mismatched_blocks_per_seg(self):
        res = _run_calc(*_fs_fields(), "--blocks-per-seg", 256)
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        self.assertIn("不一致", res.stdout)
        self.assertNotIn("ioctl_target", res.stdout)

    def test_dump_manual_override_mismatch_rejected(self):
        with tempfile.TemporaryDirectory() as td:
            dump = Path(td) / "dump.txt"
            dump.write_text(_dump_text(), encoding="utf-8")
            res = _run_calc("--dump-file", dump, "--part-blocks", PART_BLOCKS, "--segs-per-sec", 2)
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        self.assertIn("不一致", res.stdout)
        self.assertNotIn("ioctl_target", res.stdout)

    def test_dump_manual_override_match_accepted(self):
        with tempfile.TemporaryDirectory() as td:
            dump = Path(td) / "dump.txt"
            dump.write_text(_dump_text(), encoding="utf-8")
            res = _run_calc(
                "--dump-file", dump, "--part-blocks", PART_BLOCKS,
                "--log-blocksize", LOG_BLOCKSIZE,
                "--log-blocks-per-seg", LOG_BLOCKS_PER_SEG,
                "--segs-per-sec", SEGS_PER_SEC,
            )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("RESULT: PASS", res.stdout)


class BoundaryRejectionTests(unittest.TestCase):
    def test_negative_slack_is_rejected(self):
        res = _run_calc(
            "--block-count", 100,
            "--main-blkaddr", MAIN_BLKADDR,
            "--main-segments", MAIN_SEGMENTS,
            "--log-blocksize", LOG_BLOCKSIZE,
            "--log-blocks-per-seg", LOG_BLOCKS_PER_SEG,
            "--segs-per-sec", SEGS_PER_SEC,
            "--part-blocks", PART_BLOCKS,
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("slack=", res.stderr)

    def test_partition_too_small_for_any_main_segment(self):
        res = _run_calc(
            "--block-count", BLOCK_COUNT,
            "--main-blkaddr", MAIN_BLKADDR,
            "--main-segments", MAIN_SEGMENTS,
            "--log-blocksize", LOG_BLOCKSIZE,
            "--log-blocks-per-seg", LOG_BLOCKS_PER_SEG,
            "--segs-per-sec", SEGS_PER_SEC,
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


class ManualModeHardeningTests(unittest.TestCase):
    """2027-01-02 review: manual mode needs explicit superblock params, anchored dump regex,
    no mixed dump/manual inputs, and nonpositive / oversized slack rejection."""

    def test_manual_requires_explicit_superblock_params(self):
        res = _run_calc(
            "--block-count", BLOCK_COUNT,
            "--main-blkaddr", MAIN_BLKADDR,
            "--main-segments", MAIN_SEGMENTS,
            "--part-blocks", PART_BLOCKS,
        )
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        self.assertIn("--log-blocksize", res.stderr)
        self.assertNotIn("ioctl_target", res.stdout)

    def test_dump_with_manual_block_count_is_rejected(self):
        with tempfile.TemporaryDirectory() as td:
            dump = Path(td) / "dump.txt"
            dump.write_text(_dump_text(), encoding="utf-8")
            res = _run_calc("--dump-file", dump, "--part-blocks", PART_BLOCKS, "--block-count", BLOCK_COUNT)
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        self.assertIn("FAIL:", res.stdout)
        self.assertNotIn("ioctl_target", res.stdout)

    def test_parse_dump_does_not_match_suffix_field(self):
        calc = _load_calc_module()
        with tempfile.TemporaryDirectory() as td:
            dump = Path(td) / "dump.txt"
            text = _dump_text().replace(
                "block_count        [0x 34d9e53 : 55418451]\n",
                "user_block_count   [0x 34d9e53 : 55418451]\n",
            )
            dump.write_text(text, encoding="utf-8")
            with self.assertRaises(SystemExit):
                calc.parse_dump(str(dump))

    def test_nonpositive_part_blocks_is_rejected(self):
        res = _run_calc(*_fs_fields(), "--part-blocks", "0")
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        self.assertIn("FAIL:", res.stdout)
        self.assertNotIn("ioctl_target", res.stdout)

    def test_slack_not_smaller_than_blocks_per_sec_is_rejected(self):
        res = _run_calc(
            "--block-count", MAIN_BLKADDR + MAIN_SEGMENTS * 512 + 512,
            "--main-blkaddr", MAIN_BLKADDR,
            "--main-segments", MAIN_SEGMENTS,
            "--log-blocksize", LOG_BLOCKSIZE,
            "--log-blocks-per-seg", LOG_BLOCKS_PER_SEG,
            "--segs-per-sec", SEGS_PER_SEC,
            "--part-blocks", PART_BLOCKS,
        )
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        self.assertIn("slack=", res.stdout)
        self.assertIn("FAIL:", res.stdout)
        self.assertNotIn("ioctl_target", res.stdout)


if __name__ == "__main__":
    unittest.main()
