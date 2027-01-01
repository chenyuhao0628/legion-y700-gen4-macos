#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit tests for scripts/elden_kb.py (zero-dependency troubleshooting index, search, and log diagnosis)."""
from __future__ import annotations

import importlib.util
import io
import json
from contextlib import redirect_stdout
from pathlib import Path
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parent.parent
KB_SCRIPT = REPO_ROOT / "scripts/elden_kb.py"

spec = importlib.util.spec_from_file_location("elden_kb", KB_SCRIPT)
assert spec and spec.loader
kb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(kb)


class TestEldenKb(unittest.TestCase):
    def test_index_and_troubleshooting_toc_are_in_sync(self) -> None:
        self.assertEqual(kb.check_sync(REPO_ROOT), [])
        idx = json.loads((REPO_ROOT / "docs/troubleshoot_index.json").read_text(encoding="utf-8"))
        self.assertEqual(idx["schema_version"], 1)
        self.assertGreaterEqual(idx["counts"]["troubleshooting"], 20)
        self.assertGreaterEqual(idx["counts"]["pitfalls"], 158)
        self.assertGreaterEqual(idx["counts"]["playbook"], 10)

        # Ensure every table line in TROUBLESHOOTING AUTO-INDEX has balanced backticks
        ts_txt = (REPO_ROOT / "docs/TROUBLESHOOTING.md").read_text(encoding="utf-8")
        s_idx = ts_txt.index(kb.AUTO_INDEX_START)
        e_idx = ts_txt.index(kb.AUTO_INDEX_END)
        for line in ts_txt[s_idx:e_idx].splitlines():
            if line.startswith("|"):
                self.assertEqual(line.count("`") % 2, 0, f"Unbalanced backticks in TOC row: {line}")

    def test_pitfall_extractor_excludes_issue_numbers(self) -> None:
        self.assertEqual(kb._extract_pitfall_ids("屏幕共享（Issue #27）"), [])
        self.assertEqual(kb._extract_pitfall_ids("CrashDump（Issue #31 / Pitfall #115）"), [115])
        self.assertEqual(kb._extract_pitfall_ids("Pitfall #129 / #149 / #150 / #153"), [129, 149, 150, 153])

    def test_hybrid_search_precision_on_real_symptoms_and_codes(self) -> None:
        cases = [
            ("Apple ID 验证失败 6001", "troubleshooting:apple-id-missing-identity"),
            ("IDSPseudonymErrorDomain Code=400 仅联系人", "troubleshooting:apple-id-missing-identity"),
            ("188101c.remoteproc-spss", "troubleshooting:multiboot-spss-0700"),
            ("自动旋转 没反应", "troubleshooting:fresh-install-sensors-pack"),
            ("锁屏黑屏 VirtualDisplay LimitLoadToSessionType", "troubleshooting:loginwindow-virtualdisplay-and-wifi-latency"),
            ("macOS returned: Not Found automatic boot paused", "troubleshooting:boot-guard-not-found"),
        ]
        for query, expected_id in cases:
            with self.subTest(query=query):
                res = kb.search_kb(query, repo_root=REPO_ROOT, top=3)
                self.assertTrue(res, f"Empty results for {query!r}")
                self.assertEqual(res[0]["id"], expected_id, f"Query {query!r} top hit was {res[0]['id']} ({res[0]['title']})")

        # Explicit Pitfall #ID query surfaces both the pitfall record and its troubleshooting section in Top-2
        p151 = kb.search_kb("Pitfall #151", repo_root=REPO_ROOT, top=3)
        p151_ids = {r["id"] for r in p151[:2]}
        self.assertEqual(p151_ids, {"pitfall:151", "troubleshooting:boot-guard-not-found"})

    def test_diagnose_log_file_and_json_cli(self) -> None:
        sample_log = (
            "2026-12-31 10:18:01 system_profiler: Serial Number (system): Unavailable\n"
            "2026-12-31 10:18:05 identityservicesd: IDSBAASignerErrorDomain Code=4\n"
            "2026-12-31 10:18:09 sharingd: IDSPseudonymErrorDomain Code=400\n"
        )
        with tempfile.TemporaryDirectory() as td:
            log_p = Path(td) / "sample.txt"
            log_p.write_text(sample_log, encoding="utf-8")
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = kb.main(["diagnose", str(log_p), "--top", "3", "--json"])
            self.assertEqual(rc, 0)
            payload = json.loads(buf.getvalue())
            self.assertGreaterEqual(payload["direct_signature_matches"], 1)
            top_ids = [m["id"] for m in payload["matches"]]
            self.assertIn("troubleshooting:apple-id-missing-identity", top_ids[:2])

    def test_search_json_with_full_body(self) -> None:
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = kb.main(["search", "sm8750-sensors-pack", "--top", "1", "--json", "--full"])
        self.assertEqual(rc, 0)
        payload = json.loads(buf.getvalue())
        self.assertEqual(len(payload["results"]), 1)
        self.assertIn("erhai-sensors.pack", payload["results"][0]["body"])


if __name__ == "__main__":
    unittest.main()
