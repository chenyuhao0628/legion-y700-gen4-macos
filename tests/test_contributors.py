#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit tests for config/contributors.toml, scripts/update_contributors.py, and /credit workflow."""
from __future__ import annotations

import copy
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "scripts"))
import update_contributors  # noqa: E402


class ContributorsTests(unittest.TestCase):
    def test_repo_contributors_md_in_sync(self) -> None:
        rc = update_contributors.main(["--check"])
        self.assertEqual(rc, 0)

    def test_add_credit_idempotent_and_merges_roles(self) -> None:
        base = tomllib.loads((REPO_ROOT / "config/contributors.toml").read_text(encoding="utf-8"))
        data = copy.deepcopy(base)

        self.assertTrue(update_contributors.add_credit(data, "@TestUser-1", "hw-test", "Verified microSD soak", "#34"))
        self.assertFalse(update_contributors.add_credit(data, "testuser-1", "hw-test", "Verified microSD soak", "#34"))
        self.assertTrue(update_contributors.add_credit(data, "TestUser-1", "docs", "Added troubleshooting guide", "#40"))

        user_entry = next(c for c in data["contributors"] if c["github"] == "TestUser-1")
        self.assertEqual(user_entry["roles"], ["hw-test", "docs"])
        self.assertEqual(len(user_entry["highlights"]), 2)
        self.assertEqual(update_contributors.validate_data(data), [])

        # Round-trip through TOML serialization and Markdown render
        with tempfile.TemporaryDirectory() as td:
            toml_p = Path(td) / "contributors.toml"
            md_p = Path(td) / "CONTRIBUTORS.md"
            toml_p.write_text(update_contributors.serialize_toml(data), encoding="utf-8")
            rc = update_contributors.main(["--toml", str(toml_p), "--md", str(md_p)])
            self.assertEqual(rc, 0)
            rendered = md_p.read_text(encoding="utf-8")
            self.assertIn("[@TestUser-1](https://github.com/TestUser-1)", rendered)
            self.assertIn("Verified microSD soak ([#34](", rendered)
            self.assertEqual(update_contributors.main(["--toml", str(toml_p), "--md", str(md_p), "--check"]), 0)

    def test_add_credit_rejects_invalid_inputs(self) -> None:
        data = tomllib.loads((REPO_ROOT / "config/contributors.toml").read_text(encoding="utf-8"))
        with self.assertRaises(ValueError):
            update_contributors.add_credit(copy.deepcopy(data), "bad user!", "hw-test", "x", "#1")
        with self.assertRaises(ValueError):
            update_contributors.add_credit(copy.deepcopy(data), "alice", "invalid-role", "x", "#1")
        with self.assertRaises(ValueError):
            update_contributors.add_credit(copy.deepcopy(data), "alice", "hw-test", "", "#1")
        with self.assertRaises(ValueError):
            update_contributors.add_credit(copy.deepcopy(data), "alice", "hw-test", "ok", "badref")

    def test_credit_workflow_enforces_maintainer_gate_and_no_shell_interpolation(self) -> None:
        wf = (REPO_ROOT / ".github/workflows/credit-contributor.yml").read_text(encoding="utf-8")
        self.assertIn("OWNER", wf)
        self.assertIn("COLLABORATOR", wf)
        self.assertIn("scripts/update_contributors.py --add", wf)
        self.assertNotIn("${{ github.event.comment.body", wf)
        self.assertNotIn("${{ github.event.issue.body", wf)

    def test_merged_pr_credit_roles_and_ref_idempotency(self) -> None:
        import json
        with tempfile.TemporaryDirectory() as td:
            toml_p = Path(td) / 'contributors.toml'
            md_p = Path(td) / 'CONTRIBUTORS.md'
            files_p = Path(td) / 'files.json'
            toml_p.write_text((REPO_ROOT / 'config/contributors.toml').read_text(encoding='utf-8'), encoding='utf-8')

            def run(ref, title, files, count=None):
                files_p.write_text(json.dumps(files), encoding='utf-8')
                count = len(files) if count is None else count
                rc = update_contributors.main([
                    '--toml', str(toml_p), '--md', str(md_p), '--merged-pr',
                    '--github=AutoTestUser', f'--summary={title}', f'--ref={ref}',
                    f'--changed-files={files_p}', f'--changed-files-count={count}',
                ])
                self.assertEqual(rc, 0)
                current = tomllib.loads(toml_p.read_text(encoding='utf-8'))
                self.assertEqual(update_contributors.validate_data(current), [])
                return next(c for c in current['contributors'] if c['github'] == 'AutoTestUser')

            entry = run('9001', '--docs title', [{'filename': 'docs/a.txt'}, {'filename': 'README.md'}])
            self.assertEqual(entry['roles'], ['docs'])
            self.assertEqual(entry['highlights'], [{'summary': '--docs title', 'ref': '#9001'}])
            before = toml_p.read_text(encoding='utf-8')
            run('9001', 'Different title', [{'filename': 'src/a.c'}])
            self.assertEqual(toml_p.read_text(encoding='utf-8'), before)
            entry = run('9002', 'x' * 256, [{'filename': 'src/a.c'}])
            self.assertEqual(entry['roles'], ['code', 'docs'])
            self.assertEqual(len(entry['highlights'][-1]['summary']), 240)
            title = 'quote " and control ' + chr(1) + ' end'
            entry = run('9003', title, [{'filename': 'src/a.c'}])
            self.assertEqual(entry['highlights'][-1]['summary'], 'quote " and control end')

        self.assertEqual(update_contributors.role_for_changed_files([]), 'code')
        self.assertEqual(update_contributors.role_for_changed_files([{'filename': 'README.md'}], 2), 'code')
        self.assertEqual(update_contributors.role_for_changed_files(
            [{'filename': 'README.md', 'previous_filename': 'a.py'}]), 'code')

    def test_merged_pr_workflow_uses_trusted_checkout(self) -> None:
        wf = (REPO_ROOT / '.github/workflows/credit-contributor.yml').read_text(encoding='utf-8')
        self.assertNotIn('pull_request_target:', wf)
        self.assertIn('push:\n    branches: [main]', wf)
        self.assertIn('workflow_dispatch:', wf)
        self.assertIn("github.event_name == 'issue_comment'", wf)
        job = wf.split('  credit-merged-pr:', 1)[1]
        self.assertIn("github.event_name == 'push'", job)
        self.assertIn("github.actor != 'github-actions[bot]'", job)
        self.assertIn("[skip ci]", job)
        self.assertIn('listPullRequestsAssociatedWithCommit', job)
        self.assertIn('ref: main', job)
        self.assertNotIn('github.event.pull_request.head', job)
        run = job.split('        run: |', 1)[1]
        self.assertNotIn('$' + '{{', run)


if __name__ == "__main__":
    unittest.main()
