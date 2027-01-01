#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit tests for config/contributors.toml, scripts/update_contributors.py, and /credit workflow."""
from __future__ import annotations

import copy
import json
import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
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

        user_entry = next(c for c in data["contributors"] if c.get("github") == "TestUser-1")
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
            self.assertIn('src="https://github.com/TestUser-1.png?size=112"', rendered)
            self.assertNotIn("contrib.rocks", rendered)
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
                return next(c for c in current['contributors'] if c.get('github') == 'AutoTestUser')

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
        self.assertIn('push:\n    branches: [main, dev]', wf)
        self.assertIn('workflow_dispatch:', wf)
        self.assertIn("github.event_name == 'issue_comment'", wf)
        job = wf.split('  credit-merged-pr:', 1)[1]
        self.assertIn("github.event_name == 'push'", job)
        self.assertIn("github.actor != 'github-actions[bot]'", job)
        self.assertIn("[skip ci]", job)
        self.assertIn('listPullRequestsAssociatedWithCommit', job)
        self.assertIn('PUSH_MERGED_LOOKBACK_MS', job)
        self.assertIn('seenCommitPrNumbers', job)
        self.assertIn('repos.getContent', job)
        self.assertLess(job.index('repos.getContent'), job.index('pulls.listFiles'))
        self.assertIn('ref: ${{ github.ref_name }}', job)
        self.assertIn('TARGET_BRANCH: ${{ github.ref_name }}', job)
        self.assertIn('credit-contributors-${{ github.ref_name }}', job)
        self.assertNotIn('github.event.pull_request.head', job)
        run = job.split('        run: |', 1)[1]
        self.assertNotIn('$' + '{{', run)

    def test_merged_pr_discover_script_reconciles_recent_and_prefilters(self) -> None:
        node = os.environ.get("NODE_BIN") or shutil.which("node")
        if not node:
            if os.environ.get("GITHUB_ACTIONS") == "true":
                self.fail("node is required in GitHub Actions CI")
            self.skipTest("node is not installed")
        probe = subprocess.run([node, "--version"], capture_output=True, text=True)
        if probe.returncode != 0:
            if os.environ.get("GITHUB_ACTIONS") == "true":
                self.fail(f"node failed to execute in CI: {probe.stderr}")
            self.skipTest(f"local node binary is not runnable: {probe.stderr.strip()}")

        wf = (REPO_ROOT / ".github/workflows/credit-contributor.yml").read_text(encoding="utf-8")
        job = wf.split("  credit-merged-pr:", 1)[1]
        script_block = job.split("          script: |\n", 1)[1].split("\n      - name: Checkout trusted pushed branch", 1)[0]
        discover_js = textwrap.dedent(script_block)

        sample_toml = textwrap.dedent(
            """\
            [meta]
            schema_version = 1
            repo = "chenyuhao0628/legion-y700-gen4-macos"

            [[contributors]]
            github = "znc15"
            roles = ["code"]
            highlights = [
              { summary = "Already credited", ref = "#81" },
            ]

            [[contributors]]
            github = "reviewer-only"
            roles = ["hw-test"]
            highlights = [
              { summary = "Tested PR #82 before merge", ref = "#82" },
            ]
            """
        )

        harness = textwrap.dedent(
            """\
            const assert = require('assert');
            const fs = require('fs');
            const path = require('path');

            const discoverSource = fs.readFileSync(process.env.DISCOVER_JS_PATH, 'utf8');
            const sampleTomlB64 = Buffer.from(fs.readFileSync(process.env.SAMPLE_TOML_PATH, 'utf8'), 'utf8').toString('base64');
            const runDiscover = new Function('require', 'process', 'Buffer', 'github', 'context', 'core', 'setTimeout',
              `return (async () => {\\n${discoverSource}\\n})();`
            );

            const now = Date.now();
            const isoAgo = (ms) => new Date(now - ms).toISOString();
            const mkPr = (number, login, mergedAgoMs, mergeSha = `sha-${number}`, title = `PR #${number}`) => ({
              number,
              title,
              merged_at: mergedAgoMs === null ? null : isoAgo(mergedAgoMs),
              merge_commit_sha: mergeSha,
              changed_files: 1,
              base: { ref: 'main' },
              user: { login, type: 'User' },
            });

            async function execCase(name, { eventName, sha, branchRef, containedOn, commits, headMsg, assocBySha, recentPrs, prByNum, tomlB64 }) {
              const outputs = {};
              const calls = { getPr: [], listFiles: [], getContent: 0, getContentRefs: [], compare: [], assoc: [] };
              const core = {
                info: () => {},
                warning: () => {},
                setFailed: (m) => { throw new Error(`setFailed: ${m}`); },
                setOutput: (k, v) => { outputs[k] = v; },
              };
              const github = {
                rest: {
                  repos: {
                    listPullRequestsAssociatedWithCommit: async ({ commit_sha }) => {
                      calls.assoc.push(commit_sha);
                      const list = assocBySha[commit_sha];
                      return { data: typeof list === 'function' ? list() : (list || []) };
                    },
                    getContent: async ({ ref }) => {
                      calls.getContent += 1;
                      calls.getContentRefs.push(ref);
                      return { data: { content: tomlB64 } };
                    },
                    compareCommitsWithBasehead: async ({ basehead }) => {
                      calls.compare.push(basehead);
                      const [mergeSha, branch] = basehead.split('...');
                      const allowed = containedOn ? containedOn[branch] : null;
                      if (allowed && !allowed.includes(mergeSha)) return { data: { status: 'diverged' } };
                      return { data: { status: 'ahead' } };
                    },
                  },
                  pulls: {
                    list: async () => ({ data: recentPrs }),
                    get: async ({ pull_number }) => {
                      calls.getPr.push(pull_number);
                      if (!prByNum[pull_number]) throw new Error(`missing PR ${pull_number}`);
                      return { data: prByNum[pull_number] };
                    },
                    listFiles: 'listFiles',
                  },
                },
                paginate: async (fn, params) => {
                  assert.strictEqual(fn, 'listFiles');
                  calls.listFiles.push(params.pull_number);
                  return [{ filename: 'scripts/demo.py' }];
                },
              };
              const context = {
                eventName,
                sha,
                ref: branchRef || 'refs/heads/main',
                repo: { owner: 'chenyuhao0628', repo: 'legion-y700-gen4-macos' },
                payload: {
                  inputs: {},
                  commits: commits || [],
                  head_commit: { message: headMsg || '' },
                },
              };
              const outFile = path.join(process.env.RUNNER_TEMP, 'credit-merged-prs.json');
              if (fs.existsSync(outFile)) fs.unlinkSync(outFile);
              const fastTimeout = (fn) => { fn(); return 0; };
              await runDiscover(require, process, Buffer, github, context, core, fastTimeout);
              const records = fs.existsSync(outFile) ? JSON.parse(fs.readFileSync(outFile, 'utf8')) : [];
              return { name, outputs, calls, records };
            }

            (async () => {
              const pr81 = mkPr(81, 'znc15', 30_000);
              const pr82 = mkPr(82, 'znc15', 20_000);
              const pr94 = mkPr(94, 'znc15', 10_000, 'sha-94');
              const pr57 = mkPr(57, 'znc15', 5_000, 'sha-57');
              const prOld = mkPr(10, 'alice', 30 * 24 * 60 * 60 * 1000);
              const prOwner = mkPr(90, 'chenyuhao0628', 15_000);
              const prUnmerged = mkPr(99, 'bob', null);
              const prByNum = { 81: pr81, 82: pr82, 94: pr94, 57: pr57, 10: prOld, 90: prOwner };

              // 1) Burst push: #81 already credited, #82 evicted from queue, #57 merged AFTER #94;
              //    #82 also exists under reviewer-only (must NOT suppress author znc15);
              //    #10 is 30d old (must be skipped on push); #90 is owner (must be skipped).
              const r1 = await execCase('burst-reconcile', {
                eventName: 'push',
                sha: 'sha-57',
                commits: [{ id: 'sha-57' }],
                headMsg: 'Merge pull request #57 from znc15/feat',
                assocBySha: { 'sha-57': [pr57] },
                recentPrs: [prUnmerged, prOld, pr57, pr94, prOwner, pr82, pr81],
                prByNum,
                tomlB64: sampleTomlB64,
              });
              assert.strictEqual(r1.outputs.has_candidates, 'true');
              assert.deepStrictEqual(r1.records.map((r) => r.number), [82, 94, 57]);
              assert.deepStrictEqual(r1.calls.getPr, [82, 94, 57]);
              assert.deepStrictEqual(r1.calls.listFiles, [82, 94, 57]);

              // 2) Indexing lag on head PR #94 while #82 is also in recentPrs: fallback must still catch #94.
              const r2 = await execCase('lag-fallback-not-masked', {
                eventName: 'push',
                sha: 'sha-94',
                commits: [{ id: 'sha-94' }],
                headMsg: 'Merge pull request #94 from znc15/feat',
                assocBySha: { 'sha-94': [] },
                recentPrs: [pr82, pr81],
                prByNum,
                tomlB64: sampleTomlB64,
              });
              assert.strictEqual(r2.outputs.has_candidates, 'true');
              assert.deepStrictEqual(r2.records.map((r) => r.number), [82, 94]);

              // 3) No-op push: all recent eligible PRs already credited -> 0 pulls.get / listFiles calls.
              const r3 = await execCase('noop-prefilter', {
                eventName: 'push',
                sha: 'sha-direct',
                commits: [{ id: 'sha-direct' }],
                headMsg: 'docs: fix typo',
                assocBySha: { 'sha-direct': [] },
                recentPrs: [pr81, prOwner, prOld],
                prByNum,
                tomlB64: sampleTomlB64,
              });
              assert.strictEqual(r3.outputs.has_candidates, 'false');
              assert.deepStrictEqual(r3.calls.getPr, []);
              assert.deepStrictEqual(r3.calls.listFiles, []);

              // 4) workflow_dispatch without pr_number still backfills older merged PRs (#10).
              const r4 = await execCase('dispatch-backfill-old', {
                eventName: 'workflow_dispatch',
                sha: 'sha-main',
                assocBySha: {},
                recentPrs: [pr81, prOld],
                prByNum,
                tomlB64: sampleTomlB64,
              });
              assert.strictEqual(r4.outputs.has_candidates, 'true');
              assert.deepStrictEqual(r4.records.map((r) => r.number), [10]);

              // 5) dev push: a PR merged into dev is credited, and the pre-filter reads dev's contributors.toml.
              const prDev = { ...mkPr(120, 'carol', 8_000, 'sha-120'), base: { ref: 'dev' } };
              const prFeature = { ...mkPr(121, 'dave', 7_000, 'sha-121'), base: { ref: 'feat/plugin-architecture' } };
              const r5 = await execCase('dev-push-credits-dev-base', {
                eventName: 'push',
                sha: 'sha-120',
                branchRef: 'refs/heads/dev',
                commits: [{ id: 'sha-120' }],
                headMsg: 'Merge pull request #120 from carol/feat',
                assocBySha: { 'sha-120': [prDev] },
                recentPrs: [prDev, prFeature],
                prByNum: { 120: prDev, 121: prFeature },
                tomlB64: sampleTomlB64,
              });
              assert.strictEqual(r5.outputs.has_candidates, 'true');
              assert.deepStrictEqual(r5.records.map((r) => r.number), [120]);
              assert.deepStrictEqual(r5.calls.getContentRefs, ['dev']);

              // 6) Promotion dev -> main: #120 is now on main but already credited on dev, which the merge carried.
              const creditedDevToml = Buffer.from(
                Buffer.from(sampleTomlB64, 'base64').toString('utf8') +
                '\\n[[contributors]]\\ngithub = "carol"\\nroles = ["code"]\\nhighlights = [\\n  { summary = "PR #120", ref = "#120" },\\n]\\n',
                'utf8').toString('base64');
              const r6 = await execCase('promotion-no-double-credit', {
                eventName: 'push',
                sha: 'sha-promote',
                branchRef: 'refs/heads/main',
                commits: [{ id: 'sha-120' }],
                headMsg: "Merge branch 'dev'",
                assocBySha: { 'sha-120': [prDev] },
                recentPrs: [prDev],
                prByNum: { 120: prDev },
                tomlB64: creditedDevToml,
              });
              assert.strictEqual(r6.outputs.has_candidates, 'false');
              assert.deepStrictEqual(r6.calls.getPr, []);

              // 7) Push to main while #120 is merged into dev but not yet promoted: must not credit it on main.
              const r7 = await execCase('main-push-skips-unpromoted-dev-pr', {
                eventName: 'push',
                sha: 'sha-main-2',
                branchRef: 'refs/heads/main',
                commits: [{ id: 'sha-main-2' }],
                headMsg: 'docs: fix typo',
                assocBySha: {},
                recentPrs: [prDev],
                prByNum: { 120: prDev },
                containedOn: { main: [] },
                tomlB64: sampleTomlB64,
              });
              assert.strictEqual(r7.outputs.has_candidates, 'false');
              assert.deepStrictEqual(r7.calls.compare, ['sha-120...main']);
            })().catch((err) => {
              console.error(err);
              process.exit(1);
            });
            """
        )

        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            discover_p = td_path / "discover.js"
            toml_p = td_path / "contributors.toml"
            harness_p = td_path / "harness.js"
            discover_p.write_text(discover_js, encoding="utf-8")
            toml_p.write_text(sample_toml, encoding="utf-8")
            harness_p.write_text(harness, encoding="utf-8")

            env = dict(os.environ)
            env["DISCOVER_JS_PATH"] = str(discover_p)
            env["SAMPLE_TOML_PATH"] = str(toml_p)
            env["RUNNER_TEMP"] = str(td_path)
            proc = subprocess.run([node, str(harness_p)], env=env, capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, msg=f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}")

    def test_community_name_only_contributor_roundtrip(self) -> None:
        base = tomllib.loads((REPO_ROOT / "config/contributors.toml").read_text(encoding="utf-8"))
        data = copy.deepcopy(base)
        data["contributors"].append({
            "name": "community.tester@example.com",
            "roles": ["hw-test"],
            "highlights": [{"summary": "Verified hardware matrix", "ref": ""}],
        })
        self.assertEqual(update_contributors.validate_data(data), [])
        with tempfile.TemporaryDirectory() as td:
            toml_p = Path(td) / "contributors.toml"
            md_p = Path(td) / "CONTRIBUTORS.md"
            toml_p.write_text(update_contributors.serialize_toml(data), encoding="utf-8")
            self.assertEqual(update_contributors.main(["--toml", str(toml_p), "--md", str(md_p)]), 0)
            rendered = md_p.read_text(encoding="utf-8")
            self.assertIn("| 👤 | `community.tester@example.com` |", rendered)
            self.assertNotIn("https://github.com/community.tester@example.com", rendered)
            self.assertEqual(update_contributors.main(["--toml", str(toml_p), "--md", str(md_p), "--check"]), 0)


if __name__ == "__main__":
    unittest.main()
