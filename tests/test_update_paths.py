# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Booted release identity, component package contents and update entry points."""
from __future__ import annotations

import contextlib
from functools import partial
import hashlib
import http.client
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zipfile
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]


def load(name, rel):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    mod = importlib.util.module_from_spec(spec)
    with mock.patch.dict(os.environ, ELDEN_SKIP_RUNTIME_BOOTSTRAP="1"):
        spec.loader.exec_module(mod)
    return mod


class UpdatePaths(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.su = load("self_update_paths", "tools/EldenOta/elden-self-update.py")
        self.su.DEFAULT_CACHE_ROOT = self.root / "cache"
        self.su.RUNNING_SUMS = self.root / "boot/PREBUILT-SHA256SUMS"
        self.su.RUNNING_SUMS.parent.mkdir()
        self.su.boot_session = lambda: "boot-1"
        self.manifest = b'{"board":"elden"}'
        self.sums = "".join(f"{i:064x}  {name}\n" for i, name in enumerate(self.su.releases.PREBUILT_REQUIRED_FILES[1:]))
        self.sums = self.sums.replace("0" * 64, hashlib.sha256(self.manifest).hexdigest())
        self.work = self.root / "work"

    def remote(self, req, **kwargs):
        url = getattr(req, "full_url", str(req))
        if hasattr(req, "get_header"):
            self.assertTrue(req.get_header("User-agent"), f"Missing User-Agent for {url}")
        return io.BytesIO(self.manifest if url.endswith(".json") else self.sums.encode())

    def test_running_release_ignores_cache_stage_and_rollback(self):
        su = self.su
        cache = self.root / "prebuilt"
        cache.mkdir()
        (cache / "PREBUILT-SHA256SUMS").write_text(self.sums)
        st = su.WizardState(work_dir=str(self.work), mirror_mode="custom",
                            prebuilt_tag="new", prebuilt_dir=str(cache))
        opener = mock.Mock()
        opener.open.side_effect = self.remote
        with mock.patch.object(su.network, "_build_url_opener", return_value=opener):
            info = su.check_remote_release(st, tag="new")
            self.assertTrue(info["update_available"])
            self.assertIsNone(info["installed_tag"])
            su.RUNNING_SUMS.write_text(self.sums)
            self.assertFalse(su.check_remote_release(st, tag="new")["update_available"])
            su.RUNNING_SUMS.write_text(self.sums.replace(f"{1:064x}", "f" * 64, 1))
            self.assertTrue(su.check_remote_release(st, tag="new")["update_available"])
            self.work.mkdir()
            (self.work / "pending-restart").write_text("boot-1")
            self.assertTrue(su.check_remote_release(st)["pending_restart"])
            su.boot_session = lambda: "boot-2"
            self.assertTrue(su.check_remote_release(st)["update_available"])

    def test_check_only_read_only_and_invalid_sources(self):
        su = self.su
        opener = mock.Mock()
        opener.open.side_effect = self.remote
        output = io.StringIO()
        with (mock.patch.object(su.network, "_build_url_opener", return_value=opener),
              mock.patch.object(su.console, "run_cmd") as run, contextlib.redirect_stdout(output)):
            self.assertEqual(su.main(["--work-dir", str(self.work), "--check-only", "--mirror", "ghproxy_org"]), 0)
            self.assertTrue(json.loads(output.getvalue())["update_available"])
            run.assert_not_called()
            self.assertFalse(self.work.exists())
            self.manifest = b'{"board":"wrong"}'
            with self.assertRaisesRegex(ValueError, "清单"):
                su.check_remote_release(su.WizardState(work_dir=str(self.work), mirror_mode="ghproxy_org"))
            st = su.WizardState(work_dir=str(self.work), mirror_mode="offline")
            opener.reset_mock()
            with self.assertRaises(RuntimeError):
                su.check_remote_release(st)
            opener.open.assert_not_called()
            st.mirror_mode = "direct"
            with self.assertRaises(FileNotFoundError):
                su.releases.ensure_prebuilt_archives(st, local_dir=self.root)
            opener.open.assert_not_called()
        for bad in (self.sums.splitlines()[1], self.sums + self.sums, "<html>elden-prebuilt-boot.tar.zst</html>"):
            with self.assertRaises(ValueError):
                su.releases.parse_prebuilt_sums(bad)

    def prebuilt_files(self):
        files = {"prebuilt-manifest.json": self.manifest}
        files.update({name: name.encode() for name in self.su.releases.PREBUILT_REQUIRED_FILES[2:]})
        files["PREBUILT-SHA256SUMS"] = "".join(
            f"{hashlib.sha256(data).hexdigest()}  {name}\n" for name, data in files.items()
        ).encode()
        return files

    @staticmethod
    def official_row(tag, preview, files):
        assets = []
        for name, data in files.items():
            sha = hashlib.sha256(data).hexdigest()
            assets.append(dict(name=name, size=len(data), sha256=sha, path=f"/downloads/{tag}/{sha}/{name}"))
        return dict(tag=tag, prerelease=preview, assets=assets)

    def test_official_index_is_pinned_and_uses_per_asset_paths(self):
        su = self.su
        dl = su.tablet_downloads
        tag = "v1.2.3-elden"
        state = su.WizardState(work_dir=str(self.work), mirror_mode="official")
        files = self.prebuilt_files()
        assets = self.official_row(tag, False, files)["assets"]
        def remote(req, **kwargs):
            url = getattr(req, "full_url", req)
            if hasattr(req, "get_header"):
                self.assertTrue(req.get_header("User-agent"), f"Missing User-Agent for {url}")
            if url == su.network.OFFICIAL_INDEX:
                return io.BytesIO(json.dumps({"releases": [{"tag": tag, "assets": assets}]}).encode())
            return io.BytesIO(next(files[a["name"]] for a in assets if a["path"] and url == su.network.OFFICIAL_SITE + a["path"]))
        opener = mock.Mock()
        opener.open.side_effect = remote
        def download(url, dst, **kwargs):
            dst.write_bytes(remote(url).read())
        with (mock.patch.object(su.network, "_build_url_opener", return_value=opener),
              mock.patch.object(su.network, "_download_with_progress", side_effect=download),
              mock.patch.object(su.releases, "run_cmd"), contextlib.redirect_stdout(io.StringIO())):
            info = su.check_remote_release(state)
            self.assertEqual(info["mirror_mode"], "official")
            dist = su.releases.ensure_prebuilt_archives(
                state, tag=tag, expected_sums_sha256=info["sums_sha256"], download=dl.TabletDownloads(tag).download)
            self.assertEqual({p.name: p.read_bytes() for p in dist.iterdir()}, files)
            with self.assertRaises(ValueError):
                dl.TabletDownloads("v1.0.0-elden").resolve(state, assets[0]["name"])
            with self.assertRaises(ValueError):
                dl.TabletDownloads(tag).resolve(state, assets[0]["name"], "0" * 64)
            for path in (None, "https://example.org/file", "/downloads/other"):
                assets[0]["path"] = path
                with self.assertRaises(ValueError):
                    su.check_remote_release(state)

    def test_cross_channel_release_mirror_and_companion_files(self):
        su = self.su
        net, dl = su.network, su.tablet_downloads
        stable, preview = "v1.0.6-elden", "v1.1.0-elden"
        state = su.WizardState(work_dir=str(self.work), mirror_mode="official")
        archive = f"legion-y700-gen4-macos-toolkit-{preview}-macos-arm64.tar.gz"
        digest = hashlib.sha256(b"toolkit").hexdigest()
        files = {
            **self.prebuilt_files(),
            "SHA256SUMS.txt": f"{digest}  {archive}\n".encode(),
            archive: b"toolkit",
            "future-component.pkg": b"new",
        }
        releases = [self.official_row(stable, False, files), self.official_row(preview, True, files)]
        index = {"releases": releases}
        def remote(req, **kwargs):
            if req.full_url == net.OFFICIAL_INDEX:
                return io.BytesIO(json.dumps(index).encode())
            if req.full_url.startswith(net.OFFICIAL_SITE + "/downloads/" + preview + "/"):
                body = files[req.full_url.rsplit("/", 1)[1]]
                response = io.BytesIO(body)
                response.headers = {"Content-Length": str(len(body))}
                return response
            raise OSError("direct and other mirrors unavailable")

        opener = mock.Mock()
        opener.open.side_effect = remote
        with (mock.patch.object(net, "_build_url_opener", return_value=opener),
              mock.patch.object(net, "_OFFICIAL_MANIFEST_CACHE", None),
              mock.patch.dict(os.environ, ELDEN_OTA_AUTO_MIRROR="1")):
            info = su.check_remote_release(state, include_prerelease=True)
            self.assertTrue(info["is_prerelease"])
            self.assertEqual(info["release_tag"], preview)
            self.assertEqual(info["mirror_mode"], "official")
            client = dl.TabletDownloads(preview)
            for name in ("SHA256SUMS.txt", archive, "future-component.pkg"):
                dst = self.root / name
                client.download(net._release_download_url(preview, name), dst, state=state,
                                expected_sha256=digest if name == archive else None)
                self.assertEqual(dst.read_bytes(), files[name])
            with self.assertRaises(ValueError):
                client.download(net._release_download_url(stable, archive), self.root / archive, state=state)
            with self.assertRaises(ValueError):
                client.download("https://example.org/" + archive, self.root / archive, state=state)
            releases.reverse()
            for requested, selected in (("latest", stable), (preview, preview), ("latest", stable)):
                url, _, _ = net._resolve_official_release_asset(
                    net._release_download_url(requested, "SHA256SUMS.txt"), state=state)
                self.assertIn("/downloads/" + selected + "/", url)
            # Incomplete mirrors must not win the race on index latency alone.
            releases[0]["assets"][0]["path"] = None
            state.mirror_mode = "direct"
            self.assertEqual(dl.probe_fastest_mirror(state, tag=preview), ("direct", None))
            with self.assertRaises(ValueError):
                net.official_release({"releases": [releases[0]]}, "latest")
            self.assertIsNone(su.select_toolkit_archive_entry({archive: digest}, tag=stable))

    def test_release_selection_during_hotfix_promotion_and_old_mirror_fallback(self):
        su = self.su
        hotfix = dict(tag_name="v1.0.7-elden", prerelease=False)
        beta = dict(tag_name="v1.1.0-elden", prerelease=True)
        old = dict(tag_name="v1.0.3-elden", prerelease=True)
        draft = dict(tag_name="v3.0.0-elden", prerelease=True, draft=True)
        self.assertEqual(su.newest_channel_release([draft, hotfix, beta]), (beta["tag_name"], True))
        promoted = {**beta, "prerelease": False}
        self.assertEqual(su.newest_channel_release([old, promoted, hotfix]), (beta["tag_name"], False))
        state = su.WizardState(work_dir=str(self.work), mirror_mode="official")
        opener = mock.Mock()
        opener.open.side_effect = [
            io.BytesIO(json.dumps({"releases": [{"tag": hotfix["tag_name"]}]}).encode()),
            io.BytesIO(json.dumps([hotfix, beta]).encode()),
        ]
        with mock.patch.object(su.network, "_build_url_opener", return_value=opener):
            self.assertEqual(su.resolve_latest_prerelease_tag(state), (beta["tag_name"], True))

    def test_stable_only_index_preserves_stable_if_no_newer_preview_is_available(self):
        su = self.su
        stable = "v1.0.6-elden"
        index = json.dumps({"releases": [self.official_row(stable, False, self.prebuilt_files())]}).encode()
        for candidate in (None, "v1.0.5-elden", "v1.0.6.0-elden", "v1.1.0-elden"):
            state = su.WizardState(work_dir=str(self.work), mirror_mode="official")
            api = json.dumps([dict(tag_name=candidate, prerelease=True)]).encode()
            opener = mock.Mock()
            opener.open.side_effect = [
                io.BytesIO(index), io.BytesIO(api) if candidate else http.client.IncompleteRead(b""),
                io.BytesIO(json.dumps(dict(tag_name=stable, prerelease=False)).encode()),
            ]
            with (self.subTest(candidate=candidate), mock.patch.dict(os.environ, ELDEN_OTA_AUTO_MIRROR="0"),
                  mock.patch.object(su.network, "_build_url_opener", return_value=opener)):
                result = su.resolve_latest_prerelease_tag(state)
                if candidate == "v1.1.0-elden":
                    self.assertEqual(result, (candidate, True))
                    self.assertEqual(state.mirror_mode, "direct")
                else:
                    self.assertEqual(result, (stable, False))
                    self.assertEqual(state.mirror_mode, "official")

    def test_mirror_only_preview_requires_a_public_release_when_github_answers(self):
        su = self.su
        stable, preview = "v1.0.6-elden", "v1.1.0-elden"
        listed = [dict(tag_name=stable, prerelease=False)]
        public = dict(tag_name=preview, draft=False, prerelease=True)
        for detail, expected in (
            (None, (stable, False)),
            (dict(public, draft=True), (stable, False)),
            (dict(public, tag_name="v1.2.0-elden"), (stable, False)),
            (public, (preview, True)),
            (dict(public, prerelease=False), (preview, False)),
        ):
            with (self.subTest(detail=detail),
                  mock.patch.object(su, "read_release_index", side_effect=[listed, detail]) as read):
                self.assertEqual(su.public_channel_release(None, (preview, True)), expected)
                self.assertTrue(read.call_args.args[1].endswith("/releases/tags/" + preview))

        # A failed request allows mirror fallback. A successful empty list does not.
        with mock.patch.object(su, "read_release_index", return_value=None):
            self.assertEqual(su.public_channel_release(None, (preview, True)), (preview, True))
        with mock.patch.object(su, "read_release_index", side_effect=[[], None]):
            with self.assertRaisesRegex(RuntimeError, "公开发布"):
                su.public_channel_release(None, (preview, True))

    def test_partial_mirror_and_promoted_releases(self):
        su = self.su
        tag = "v1.1.0-elden"
        files = self.prebuilt_files()
        for mirrored, missing, preview, source in (
            (tag, "prebuilt-manifest.json", True, "direct"),
            (tag, "elden-prebuilt-kernel.tar.zst", True, "direct"),
            ("v1.0.6-elden", None, False, "direct"),
            (tag, None, False, "official"),  # GitHub already promoted the indexed preview.
        ):
            row = self.official_row(mirrored, mirrored == tag, files)
            for asset in row["assets"]:
                if asset["name"] == missing:
                    asset["path"] = None

            def fetch(req, **kwargs):
                if req.full_url == su.network.OFFICIAL_INDEX:
                    return io.BytesIO(json.dumps({"releases": [row]}).encode())
                if req.full_url.startswith("https://api.github.com/"):
                    return io.BytesIO(json.dumps([dict(tag_name=tag, prerelease=preview)]).encode())
                self.assertIn(f"/{tag}/", req.full_url)
                return io.BytesIO(files[req.full_url.rsplit("/", 1)[1]])

            state = su.WizardState(work_dir=str(self.work), mirror_mode="official")
            opener = mock.Mock()
            opener.open.side_effect = fetch
            with (self.subTest(mirrored=mirrored, missing=missing), mock.patch.dict(os.environ, ELDEN_OTA_AUTO_MIRROR="0"),
                  mock.patch.object(su.network, "_build_url_opener", return_value=opener),
                  mock.patch.object(su, "probe_live_tablet_root_disk", return_value=None)):
                info = su.check_remote_release(state, include_prerelease=True)
                self.assertEqual((info["release_tag"], info["is_prerelease"], info["mirror_mode"]), (tag, preview, source))

    def test_failover_pins_latest_tag_and_first_verified_sums(self):
        su = self.su
        dl = su.tablet_downloads
        tag = "v1.0.6-elden"
        files = self.prebuilt_files()
        index = {"releases": [self.official_row(tag, False, files)]}
        sums = files["PREBUILT-SHA256SUMS"]
        for failure, changed in (
            ("manifest", False), ("manifest", True),
            ("timeout", False), ("timeout", True),
            ("corrupt", False), ("corrupt", True),
        ):
            state = su.WizardState(work_dir=str(self.work), mirror_mode="official")
            opener = mock.Mock()
            first = {
                "manifest": [io.BytesIO(sums), TimeoutError("manifest")],
                "timeout": [TimeoutError("sums")],
                "corrupt": [io.BytesIO(self.sums.encode())],
            }[failure]
            opener.open.side_effect = [
                io.BytesIO(json.dumps(index).encode()), *first,
                io.BytesIO(self.sums.encode() if changed else sums), io.BytesIO(self.manifest),
            ]
            with (self.subTest(failure=failure, changed=changed), mock.patch.dict(os.environ, ELDEN_OTA_AUTO_MIRROR="1"),
                  mock.patch.object(su.network, "_build_url_opener", return_value=opener),
                  mock.patch.object(dl, "probe_fastest_mirror"),
                  mock.patch.object(su, "probe_live_tablet_root_disk", return_value=None)):
                if changed:
                    with self.assertRaisesRegex(dl.DownloadFailure, "重新检查") as conflict:
                        su.check_remote_release(state)
                    self.assertFalse(conflict.exception.retryable)
                    self.assertEqual(opener.open.call_count, len(first) + 2)
                else:
                    info = su.check_remote_release(state)
                    self.assertEqual(info["release_tag"], tag)
                    self.assertEqual(info["sums_sha256"], hashlib.sha256(sums).hexdigest())
                retry = opener.open.call_args_list[len(first) + 1].args[0]
                self.assertIn(f"/download/{tag}/PREBUILT-SHA256SUMS", retry.full_url)

    def test_preview_check_keeps_one_json_document_after_failover(self):
        su = self.su
        tag = "v1.1.0-elden"
        files = self.prebuilt_files()
        row = self.official_row(tag, True, files)

        for legacy in (True, False):
            with self.subTest(legacy=legacy):
                index = [{"tag": "v1.0.6-elden"}] if legacy else [row]
                def fetch(req, **kwargs):
                    if req.full_url == su.network.OFFICIAL_INDEX:
                        return io.BytesIO(json.dumps({"releases": index}).encode())
                    if req.full_url.startswith("https://api.github.com/"):
                        return io.BytesIO(json.dumps([dict(tag_name=tag, prerelease=True)]).encode())
                    if req.full_url.startswith(su.network.OFFICIAL_SITE):
                        raise TimeoutError("mirror file timeout")
                    self.assertIn(f"/download/{tag}/", req.full_url)
                    return io.BytesIO(files[req.full_url.rsplit("/", 1)[1]])

                opener = mock.Mock()
                opener.open.side_effect = fetch
                pipe = io.StringIO()
                args = ["--work-dir", str(self.work), "--check-only", "--mirror", "official", "--include-prerelease"]
                if not legacy:
                    args.append("--auto-mirror")
                with (mock.patch.dict(os.environ, ELDEN_OTA_AUTO_MIRROR="0", ELDEN_OTA_GUI_PROGRESS="1"),
                      mock.patch.object(su.network, "_build_url_opener", return_value=opener),
                      mock.patch.object(su.tablet_downloads, "probe_fastest_mirror", return_value=("official", 1)),
                      mock.patch.object(su, "probe_live_tablet_root_disk", return_value=None),
                      mock.patch("sys.stdin", io.StringIO()), contextlib.redirect_stdout(pipe),
                      contextlib.redirect_stderr(pipe)):
                    self.assertEqual(su.main(args), 0, pipe.getvalue())
                result = json.loads(pipe.getvalue())
                self.assertEqual(result["release_tag"], tag)
                self.assertTrue(result["is_prerelease"])
                self.assertEqual(result["mirror_mode"], "direct" if legacy else "ghproxy_org")
                self.assertFalse(self.work.exists())

    def test_preview_discovery_recovers_from_interrupted_response(self):
        su = self.su
        state = su.WizardState(work_dir=str(self.work), mirror_mode="direct")
        partial = mock.MagicMock()
        partial.__enter__.return_value.read.side_effect = http.client.IncompleteRead(b'{"')
        opener = mock.Mock()
        opener.open.side_effect = [partial, io.BytesIO(b'<a href="/releases/tag/v1.1.0-elden">')]
        with (mock.patch.dict(os.environ, ELDEN_OTA_AUTO_MIRROR="0"),
              mock.patch.object(su.network, "_build_url_opener", return_value=opener)):
            self.assertEqual(su.resolve_latest_prerelease_tag(state), ("v1.1.0-elden", True))
        self.assertEqual(opener.open.call_count, 2)

    def test_local_prebuilt_replaces_cached_tag_but_respects_explicit_pin(self):
        su = self.su
        stable, preview = "v1.0.6-elden", "v1.1.0-elden"
        state = su.WizardState(work_dir=str(self.work), mirror_mode="offline", prebuilt_tag=stable)
        local = self.root / "local"
        local.mkdir()
        for name in su.releases.PREBUILT_REQUIRED_FILES:
            (local / name).touch()
        manifest = local / "prebuilt-manifest.json"
        manifest.write_text(json.dumps({"release_tag": preview}))
        archive = f"legion-y700-gen4-macos-toolkit-{preview}-macos-arm64.tar.gz"
        (local / archive).write_bytes(b"toolkit")
        (local / "SHA256SUMS.txt").write_text(f"{hashlib.sha256(b'toolkit').hexdigest()}  {archive}\n")
        args = mock.Mock(skip_toolkit=False, toolkit_archive=None)
        with (mock.patch.object(su.releases, "run_cmd"), contextlib.redirect_stdout(io.StringIO()),
              mock.patch.object(su.tablet_downloads, "TabletDownloads") as transfers):
            with self.assertRaisesRegex(RuntimeError, "检查后发生变化"):
                su.releases.ensure_prebuilt_archives(state, local_dir=local, expected_sums_sha256="0" * 64)
            with self.assertRaisesRegex(ValueError, "版本不符"):
                su.releases.ensure_prebuilt_archives(state, local_dir=local, tag=stable)
            self.assertEqual(state.prebuilt_tag, stable)
            self.assertFalse(self.work.exists())
            directory = su.releases.ensure_prebuilt_archives(state, local_dir=local)
            self.assertEqual(su.WizardState.load(self.work).prebuilt_tag, preview)
            self.assertTrue(su.sync_release_toolkit(state, args, prebuilt_dir=directory,
                                                   resolved_tag=state.prebuilt_tag, dry_run=True))
            manifest.write_text("{}")
            su.releases.ensure_prebuilt_archives(state)
            self.assertEqual(su.WizardState.load(self.work).prebuilt_tag, "")
            self.assertFalse(su.sync_release_toolkit(state, args, prebuilt_dir=directory,
                                                    resolved_tag=state.prebuilt_tag, dry_run=True))
            transfers.assert_not_called()

    def test_companion_uses_the_verified_system_version_across_staging(self):
        su = self.su
        stable, preview = "v1.0.6-elden", "v1.1.0-elden"
        cache = self.work / "prebuilt/latest"
        cache.mkdir(parents=True)
        manifest = cache / "prebuilt-manifest.json"
        manifest.write_text(json.dumps({"release_tag": stable, "toolbox_components_sha256": "c" * 64}))
        boot = self.work / "assemble/release/BOOT.BIN"
        boot.parent.mkdir(parents=True)
        boot.write_bytes(b"boot-1.0.6")
        args = ["--work-dir", str(self.work), "--mirror", "official", "--upstream-dir", str(self.root)]
        with (mock.patch.object(su, "collect_local_tablet_firmware", return_value={}),
              mock.patch.object(su, "resolve_scan_anchor_dir", return_value=self.root),
              mock.patch.object(su, "probe_live_tablet_root_disk", return_value=None),
              mock.patch.object(su, "ota_supports_ensure_identity", return_value=False),
              mock.patch.object(su.releases, "ensure_prebuilt_archives", return_value=cache),
              mock.patch.object(su.console, "run_cmd") as run,
              mock.patch.object(su.tablet_downloads, "TabletDownloads") as transfers,
              contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO())):
            self.assertEqual(su.main(args + ["--stage-only", "--release-tag", preview]), 1)
            run.assert_not_called()
            self.assertEqual(su.main(args + ["--stage-only"]), 0)
            staged = json.loads((self.work / su.STAGED_APPLY_NAME).read_text())
            self.assertEqual(staged["release_tag"], stable)
            self.assertEqual(staged["toolbox_components_sha256"], "c" * 64)
            self.assertEqual(staged["boot_sha256"], su.sha256_file(boot))
            manifest.write_text(json.dumps({"release_tag": preview}))
            (cache / "SHA256SUMS.txt").write_text("0" * 64 + f"  legion-y700-gen4-macos-toolkit-{preview}-macos-arm64.tar.gz\n")
            state = su.WizardState.load(self.work)
            state.prebuilt_tag = preview
            state.save()
            run.reset_mock()
            transfers.reset_mock()
            transfers.return_value.download.side_effect = TimeoutError("stop before installation")
            self.assertEqual(su.main(args + ["--apply-staged", "--release-tag", preview]), 1)
            run.assert_not_called()
            self.assertEqual(su.main(args + ["--apply-staged"]), 0)
            run.assert_called_once()
            self.assertIn("apply", run.call_args.args[0])
            transfers.assert_called_once_with(stable)
            transfers.return_value.download.assert_called_once()
            self.assertIn(f"/download/{stable}/SHA256SUMS.txt", transfers.return_value.download.call_args.args[0])

    def test_renamed_toolkit_must_match_staged_catalog_before_installer_runs(self):
        su = self.su
        tag = "v1.0.6-elden"
        package = self.root / "package"
        (package / "tools").mkdir(parents=True)
        (package / "tools/install_elden_toolkit.sh").touch()
        archive = self.root / "offline.tar.gz"
        state = su.WizardState(work_dir=str(self.work), mirror_mode="offline")
        args = mock.Mock(skip_toolkit=False, toolkit_archive=archive)
        def sync():
            with tarfile.open(archive, "w:gz") as tar:
                tar.add(package, arcname="renamed")
            return su.sync_release_toolkit(state, args, prebuilt_dir=self.root, resolved_tag=tag,
                                           expected_catalog_sha256=digest)

        catalog = package / "tools/components.json"
        good = json.dumps({"tag": tag}).encode()
        digest = hashlib.sha256(good).hexdigest()
        # An installed EldenStatus on the build Mac would request a service repair
        # from the intentionally empty installer in this catalog-only fixture.
        plan = partial(su.build_toolkit_sync_command, apps_dir=self.root / "Applications",
                       unlock_plugin_dir=self.root / "UnlockPlugin.bundle")
        with (mock.patch.object(su, "build_toolkit_sync_command", plan),
              mock.patch.object(su.subprocess, "run", return_value=mock.Mock(returncode=0)) as installer,
              contextlib.redirect_stdout(io.StringIO())):
            with self.assertRaisesRegex(ValueError, "缺少"):
                sync()
            catalog.write_bytes(good + b" ")
            with self.assertRaisesRegex(ValueError, "摘要"):
                sync()
            catalog.write_bytes(json.dumps({"tag": "v1.1.0-elden"}).encode())
            digest = su.sha256_file(catalog)
            with self.assertRaisesRegex(ValueError, "版本不符"):
                sync()
            installer.assert_not_called()
            catalog.write_bytes(good)
            digest = su.sha256_file(catalog)
            self.assertTrue(sync())
            installer.assert_called_once()

    def test_official_mirror_rejects_invalid_assets(self):
        net = self.su.network
        tag, name, sha = "v1.2.3-elden", "future.pkg", "1" * 64
        good = dict(size=10, sha256=sha, name=name, path=f"/downloads/{tag}/{sha}/{name}")
        for invalid in (dict(path=None), dict(size=True), dict(size=0), dict(size=2**31+1),
                        dict(sha256="bogus"), dict(path="https://example.org/payload")):
            with self.assertRaises(ValueError):
                net.official_asset(tag, {name: {**good, **invalid}}, name)
        with self.assertRaises(ValueError):
            net.official_release({"releases": [dict(tag=tag, assets=[good, good])]}, tag)

    def test_tablet_download_only_switches_with_consent_and_preserves_digest(self):
        su = self.su
        dl = su.tablet_downloads
        state = su.WizardState(work_dir=str(self.work), mirror_mode="official")
        dest = self.root / "elden-prebuilt-boot.tar.zst"
        dest.write_bytes(b"old")
        url = su.network._release_download_url("v1.0.0-elden", dest.name)
        data = b"verified"
        sha = hashlib.sha256(data).hexdigest()
        def transfer(target, dst, **kwargs):
            dst.write_bytes(data if target == url else b"broken")
        client = dl.TabletDownloads("v1.0.0-elden")
        with (mock.patch.object(client, "resolve", return_value=(su.network.OFFICIAL_SITE + "/fixture", sha)),
              mock.patch.object(su.network, "_download_with_progress", side_effect=transfer) as get,
              mock.patch.object(dl, "confirm_switch", return_value=False) as ask):
            with self.assertRaises(dl.DownloadFailure):
                client.download(url, dest, state=state, expected_sha256=sha)
            self.assertEqual(get.call_count, 1)
            self.assertEqual(dest.read_bytes(), b"old")
            self.assertEqual(state.mirror_mode, "official")
            ask.return_value = True
            client.download(url, dest, state=state, expected_sha256=sha)
            self.assertEqual(get.call_count, 3)
            self.assertEqual(dest.read_bytes(), data)
            self.assertEqual(state.mirror_mode, "direct")
            self.assertEqual(ask.call_count, 2)

    def test_direct_retry_keeps_official_checksum_digest(self):
        su = self.su
        dl = su.tablet_downloads
        state = su.WizardState(work_dir=str(self.work), mirror_mode="official")
        dest = self.root / "PREBUILT-SHA256SUMS"
        dest.write_bytes(b"old")
        url = su.network._release_download_url("latest", dest.name)
        digest = hashlib.sha256(self.sums.encode()).hexdigest()
        client = dl.TabletDownloads(None)

        def transfer(target, dst, **kwargs):
            if target != url:
                raise TimeoutError()
            dst.write_text(self.sums + "\n")  # Valid list, different bytes.

        with (mock.patch.object(client, "resolve", return_value=("https://example.org/file", digest)),
              mock.patch.object(su.network, "_download_with_progress", side_effect=transfer),
              mock.patch.object(dl, "confirm_switch", return_value=True)):
            with self.assertRaisesRegex(dl.DownloadFailure, "SHA-256"):
                client.download(url, dest, state=state)
        self.assertEqual(dest.read_bytes(), b"old")

    def test_api_selected_tag_survives_switch_to_official(self):
        su = self.su
        dl = su.tablet_downloads
        dest = self.root / "PREBUILT-SHA256SUMS"
        tag = "v1.2.3-elden"
        sha = hashlib.sha256(self.sums.encode()).hexdigest()
        asset = dict(name=dest.name, size=len(self.sums.encode()), sha256=sha, path=f"/downloads/{tag}/{sha}/{dest.name}")
        index = json.dumps({"releases": [{"tag": tag, "assets": [asset]}]}).encode()
        opener = mock.Mock()
        opener.open.side_effect = lambda *a, **kw: io.BytesIO(index)

        def transfer(url, dst, **kwargs):
            if url.startswith("https://github.com/"):
                raise TimeoutError()
            dst.write_text(self.sums)

        with (mock.patch.object(su.network, "_build_url_opener", return_value=opener),
              mock.patch.object(su.network, "_download_with_progress", side_effect=transfer),
              mock.patch.object(dl, "confirm_switch", return_value=True)):
            for target in ("v1.0.0-elden", "latest", tag):
                state = su.WizardState(work_dir=str(self.work), mirror_mode="direct")
                url = su.network._release_download_url(target, dest.name)
                client = dl.TabletDownloads(None)
                if target == "v1.0.0-elden":
                    with self.assertRaisesRegex(dl.DownloadFailure, "指定版本"):
                        client.download(url, dest, state=state)
                    self.assertFalse(dest.exists())
                else:
                    client.download(url, dest, state=state)
                    self.assertEqual(client.tag, tag)
                    self.assertEqual(dest.read_text(), self.sums)

    def test_gui_mirror_override_survives_saves_without_changing_default(self):
        su = self.su
        dist = self.root / "dist"
        dist.mkdir()
        for name in su.releases.PREBUILT_REQUIRED_FILES:
            (dist / name).touch()
        (dist / "prebuilt-manifest.json").write_bytes(self.manifest)
        args = ["--work-dir", str(self.work), "--mirror", "official", "--no-save-mirror", "--repair-menu"]
        for previous in (None, "wget_la"):
            if previous:
                su.init_self_update_state(self.work, mirror=previous)
            saved = previous or su.DEFAULT_SELF_UPDATE_MIRROR
            with mock.patch.object(su, "repair_menu", return_value=0) as repair:
                self.assertEqual(su.main(args), 0)
            state = repair.call_args.args[0]
            self.assertEqual(state.mirror_mode, "official")
            self.assertEqual(su.WizardState.load(self.work).mirror_mode, saved)
            with mock.patch.object(su.releases, "run_cmd"), contextlib.redirect_stdout(io.StringIO()):
                su.releases.ensure_prebuilt_archives(state, local_dir=dist)
            self.assertEqual(su.WizardState.load(self.work).mirror_mode, saved)
            state.mirror_mode = "direct"  # An accepted switch in the same run.
            state.mark_step("verified")
            restored = su.init_self_update_state(self.work)
            self.assertEqual(restored.mirror_mode, saved)
            self.assertEqual(restored.prebuilt_dir, str(dist.resolve()))
            self.assertIn("verified", restored.completed_steps)

    def test_serial_ranges_reject_wrong_offsets_before_replacing_cache(self):
        net = self.su.network
        block = 4 << 20
        body = b"x" * block + b"end"
        dest = self.root / "package.zip"
        dest.write_bytes(b"previous")
        ranges = []
        def get(req, **kwargs):
            self.assertTrue(req.get_header("User-agent"), "Range request missing User-Agent")
            ranges.append(req.get_header("Range"))
            start, end = map(int, ranges[-1].split("=")[1].split("-"))
            response = io.BytesIO(body[start:end + 1])
            response.status = 206
            response.headers = {"Content-Range": f"bytes {start}-{end}/{len(body)}"}
            if len(ranges) == 2:
                response.headers["Content-Range"] = "bytes 0-2/3"
            return response
        opener = mock.Mock()
        opener.open.side_effect = get
        with mock.patch.object(net, "_build_url_opener", return_value=opener):
            def run():
                net.download_verified("https://example.org/package", dest, state=self.su.WizardState(),
                                      expected_sha256=hashlib.sha256(body).hexdigest(), mirrored_size=len(body))
            with self.assertRaises(ValueError):
                run()
            self.assertEqual(dest.read_bytes(), b"previous")
            run()
        self.assertEqual(dest.read_bytes(), body)
        self.assertEqual(ranges, ["bytes=0-4194303", "bytes=4194304-4194306"] * 2)

    def test_check_busy_or_unattended_never_silently_falls_back(self):
        import fcntl
        su = self.su
        su.DEFAULT_CACHE_ROOT.mkdir()
        args = ["--work-dir", str(self.work), "--check-only", "--mirror", "official"]
        opener = mock.Mock()
        opener.open.side_effect = TimeoutError("timeout")
        errors = io.StringIO()
        with (mock.patch.object(su.network, "_build_url_opener", return_value=opener),
              mock.patch("sys.stdin", io.StringIO()), contextlib.redirect_stderr(errors)):
            with (su.DEFAULT_CACHE_ROOT / ".download.lock").open("a") as slot:
                fcntl.flock(slot, fcntl.LOCK_EX | fcntl.LOCK_NB)
                self.assertEqual(su.main(args), 1)
                opener.open.assert_not_called()
            self.assertEqual(su.main(args), 69)
            opener.open.assert_called_once()
            self.assertIn("official: timeout", errors.getvalue())
            self.assertFalse(self.work.exists())

    def test_only_successful_apply_marks_pending(self):
        su = self.su
        pb = self.root / "pb"
        pb.mkdir()
        (pb / "PREBUILT-SHA256SUMS").write_text(self.sums)
        (pb / "prebuilt-manifest.json").write_bytes(self.manifest)
        output = self.work / "assemble/release/BOOT.BIN"
        output.parent.mkdir(parents=True)
        output.write_bytes(b"test")
        args = ["--work-dir", str(self.work), "--upstream-dir", str(self.root)]
        pending = self.work / "pending-restart"
        with (mock.patch.object(su, "collect_local_tablet_firmware", return_value={}),
              mock.patch.object(su, "resolve_scan_anchor_dir", return_value=self.root),
              mock.patch.object(su, "probe_live_tablet_root_disk", return_value={"root_uuid": "A", "seed": "1", "total_bytes": 1, "size_mib": 1}),
              mock.patch.object(su, "calibrate_scan_dir_for_live_tablet", return_value=self.root),
              mock.patch.object(su, "extract_boot_bin_data_seed_bytes", return_value=1),
              mock.patch.object(su, "migration_blocker", return_value=None),
              mock.patch.object(su.releases, "ensure_prebuilt_archives", return_value=pb),
              mock.patch.object(su.console, "run_cmd") as run,
              contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO())):
            self.assertEqual(su.main(args + ["--expected-sums-sha256", "0" * 64]), 1)
            run.assert_not_called()
            self.assertEqual(su.main(args + ["--stage-only"]), 0)
            self.assertEqual(run.call_count, 1)
            self.assertFalse(pending.exists())
            run.side_effect = [None, RuntimeError("write failed")]
            self.assertEqual(su.main(args), 1)
            self.assertFalse(pending.exists())
            run.side_effect = None
            self.assertEqual(su.main(args), 0)
            self.assertEqual(pending.read_text(), "boot-1")
            self.assertIn("apply", run.call_args.args[0])
            self.assertNotIn("--reboot", run.call_args.args[0])
            run.reset_mock()
            self.assertEqual(su.main(args), 1)
            run.assert_not_called()

    def test_self_update_runs_ensure_identity_before_apply_when_supported(self):
        su = self.su
        pb = self.root / "pb"
        pb.mkdir()
        (pb / "PREBUILT-SHA256SUMS").write_text(self.sums)
        (pb / "prebuilt-manifest.json").write_bytes(self.manifest)
        output = self.work / "assemble/release/BOOT.BIN"
        output.parent.mkdir(parents=True)
        output.write_bytes(b"test")
        args = ["--work-dir", str(self.work), "--upstream-dir", str(self.root), "--force-battery"]
        with (
            mock.patch.object(su, "collect_local_tablet_firmware", return_value={}),
            mock.patch.object(su, "resolve_scan_anchor_dir", return_value=self.root),
            mock.patch.object(su, "probe_live_tablet_root_disk", return_value={"root_uuid": "A", "seed": "1", "total_bytes": 1, "size_mib": 1}),
            mock.patch.object(su, "calibrate_scan_dir_for_live_tablet", return_value=self.root),
            mock.patch.object(su, "extract_boot_bin_data_seed_bytes", return_value=1),
            mock.patch.object(su, "migration_blocker", return_value=None),
            mock.patch.object(su, "ota_supports_ensure_identity", return_value=True),
            mock.patch.object(su.releases, "ensure_prebuilt_archives", return_value=pb),
            mock.patch.object(su.console, "run_cmd") as run,
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            self.assertEqual(su.main(args), 0)
            cmds = [c.args[0] for c in run.call_args_list]
            id_idx = next(i for i, c in enumerate(cmds) if "ensure-identity" in c)
            apply_idx = next(i for i, c in enumerate(cmds) if "apply" in c)
            self.assertLess(id_idx, apply_idx)
            self.assertIn("--force-battery", cmds[id_idx])
            self.assertIn("--for-update", cmds[id_idx])

    def test_computer_update_uses_verified_repair_tool_on_legacy_tablet(self):
        from elden_wizard import updates

        state = self.su.WizardState(work_dir=str(self.work))
        out = self.work / "out"
        tools = out / "center/EldenCenter.app/Contents/Resources/Toolkit/tools"
        ota = tools / "EldenOta/elden-ota"
        ota.parent.mkdir(parents=True)
        ota.write_bytes(b"fixture --repair-identity")
        digest = hashlib.sha256(ota.read_bytes()).hexdigest()
        catalog = json.dumps({"executables": {"ota": digest}}).encode()
        (tools / "components.json").write_bytes(catalog)
        (out / "prebuilt-manifest.json").write_text(json.dumps({
            "toolbox_components_sha256": hashlib.sha256(catalog).hexdigest(),
        }))
        boot = self.work / "release/BOOT.BIN"
        boot.parent.mkdir()
        boot.write_bytes(b"fixture")
        run = mock.Mock()
        for channel in ("ssh", "dbg3"):
            updates.push_update(state, boot, channel=channel, host="tablet", reboot=True, run=run, dry_run=False)
            cmd = run.call_args.args[0]
            self.assertIn(str(ota), cmd)
            self.assertIn(digest, cmd)
            self.assertEqual("--dbg3" in cmd, channel == "dbg3")
        run.reset_mock()
        ota.write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "OTA"):
            updates.push_update(state, boot, channel="ssh", host="tablet", reboot=True, run=run, dry_run=False)
        run.assert_not_called()

    def test_menu_repair_matches_running_release_and_only_applies_uefi(self):
        su = self.su
        dist = self.root / "dist"
        dist.mkdir()
        (dist / "PREBUILT-SHA256SUMS").write_text(self.sums)
        (dist / "prebuilt-manifest.json").write_bytes(self.manifest)
        args = ["--work-dir", str(self.work), "--repair-menu",
                "--expected-sums-sha256", hashlib.sha256(self.sums.encode()).hexdigest()]
        with (
            mock.patch.object(su.releases, "ensure_prebuilt_archives", return_value=dist),
            mock.patch.object(su, "migration_blocker", return_value=None),
            mock.patch.object(su, "probe_live_tablet_root_disk", return_value={}),
            mock.patch.object(su, "resolve_scan_anchor_dir", side_effect=AssertionError("system assembly")),
            mock.patch("multiboot.boot_hook_elden.load_prebuilt_boot_archive", return_value={"UniXNU.efi": b"menu"}),
            mock.patch("verify_release.check_unixnu_efi", return_value=([], {})) as verify,
            mock.patch.object(su.console, "run_cmd") as run,
            contextlib.redirect_stderr(io.StringIO()),
        ):
            self.assertEqual(su.main(args), 1)
            run.assert_not_called()
            su.RUNNING_SUMS.write_text(self.sums)
            self.assertEqual(su.main(args + ["--stage-only"]), 0)
            run.assert_not_called()
            self.assertEqual(su.main(args), 0)
            run.assert_called_once()
            cmd = run.call_args.args[0]
            self.assertIn("apply-uefi", cmd)
            self.assertNotIn("apply", cmd)
            self.assertNotIn("--touch-fw", cmd)
            self.assertEqual(cmd[-1], hashlib.sha256(b"menu").hexdigest())
            self.assertFalse((self.work / "pending-restart").exists())
            run.reset_mock()
            verify.return_value = (["missing SDAM2"], {})
            self.assertEqual(su.main(args), 1)
            run.assert_not_called()

    def test_toolbox_only_repack_is_not_system_update(self):
        pb = load("pack_updates", "scripts/builder/elden-pack-prebuilt.py")
        su = self.su
        system = self.root / "system"
        component = self.root / "tool"
        system.write_bytes(b"userland")
        component.write_bytes(b"toolbox")
        items = [("wifi/service", system, 0o755), ("toolbox/app", component, None)]
        before = pb.project_userland_sha256(items)
        component.write_bytes(b"rebuilt toolbox")
        self.assertEqual(before, pb.project_userland_sha256(items))
        manifest = json.dumps({"project_userland_sha256": before}).encode()
        su.RUNNING_SUMS.with_name("prebuilt-manifest.json").write_bytes(manifest)
        su.RUNNING_SUMS.write_text(self.sums)
        remote = su.releases.parse_prebuilt_sums(self.sums)
        remote["elden-prebuilt-userland.tar.zst"] = "a" * 64
        for change in (False, True):
            if change:
                system.write_bytes(b"changed")
            data = json.dumps({"project_userland_sha256": pb.project_userland_sha256(items)}).encode()
            remote["prebuilt-manifest.json"] = hashlib.sha256(data).hexdigest()
            self.assertEqual(su.same_system_payload(remote, json.loads(data)), not change)

    def test_alignment_requires_matching_updater_system_and_firmware(self):
        su = self.su
        su.OTA_RECEIPT = self.root / "ota.json"
        su.TABLET_FIRMWARE_ROOT = self.root / "firmware"
        manifest = {"release_tag": "v1.0.3-elden", "macos_build": "fixture", "ota_revision": "new"}
        self.assertIn("版本信息", su.migration_blocker({}, None))
        self.assertIn("OTA", su.migration_blocker(manifest, None))
        su.OTA_RECEIPT.write_text('{"revisions":{"ota":"new"}}')
        self.assertIn("系统盘", su.migration_blocker(manifest, None))
        with (mock.patch.object(su.subprocess, "check_output", return_value="other") as build,
              mock.patch.object(su.subprocess, "run") as registry):
            live = {"root_uuid": "fixture"}
            self.assertIn("macOS", su.migration_blocker(manifest, live))
            build.return_value = "fixture"
            registry.return_value.stdout = ""
            self.assertIn("内核", su.migration_blocker(manifest, live))
            registry.return_value.stdout = "EldenEspDisk"
            self.assertIn("固件", su.migration_blocker(manifest, live))
            su.TABLET_FIRMWARE_ROOT.mkdir()
            for name in su.TABLET_FW_LAYOUT:
                (su.TABLET_FIRMWARE_ROOT / name).write_bytes(b"fixture")
            self.assertIsNone(su.migration_blocker(manifest, live))
            su.RUNNING_SUMS.with_name("prebuilt-manifest.json").write_text('{"release_tag":"v1.0.10-elden"}')
            self.assertIn("本机系统", su.migration_blocker(manifest, live))

    def test_pitfall168_gui_scan_authorization(self):
        su = self.su
        ota = self.root / "elden-ota"
        ota.touch()
        args = ["--work-dir", str(self.work), "--stage-only", "--gui-progress", "--mirror", "direct"]
        resolve = partial(su.resolve_scan_anchor_dir, ota_bin=ota)
        with (mock.patch.dict(os.environ, ELDEN_OTA_AUTO_MIRROR="0"),
              mock.patch.object(su, "resolve_scan_anchor_dir", resolve),
              mock.patch.object(su, "collect_local_tablet_firmware", return_value={}),
              mock.patch.object(su, "probe_live_tablet_root_disk", return_value={"root_uuid": "A"}),
              mock.patch.object(su, "verified_prebuilt") as download,
              mock.patch.object(su.console, "run_cmd") as run,
              mock.patch.object(os, "geteuid", return_value=501),
              mock.patch.object(subprocess, "run") as auth,
              contextlib.redirect_stderr(io.StringIO())):
            for error, expected in [("User canceled. (-128)", "用户已取消"), ("diskutil failed", "diskutil failed")]:
                auth.return_value = subprocess.CompletedProcess([], 1, stderr=error)
                with contextlib.redirect_stdout(io.StringIO()) as out:
                    self.assertEqual(su.main(args), 1)
                events = [json.loads(line.removeprefix(su.GUI_PROGRESS_PREFIX))
                          for line in out.getvalue().splitlines() if line.startswith(su.GUI_PROGRESS_PREFIX)]
                self.assertEqual(events[-2]["step"], 2)
                self.assertIn("授权", events[-2]["title"])
                self.assertEqual(events[-1]["kind"], "error")
                self.assertIn(expected, events[-1]["message"])
                self.assertFalse((self.work / su.STAGED_APPLY_NAME).exists())
            command = auth.call_args.args[0]
            self.assertEqual(command[:2], ["/usr/bin/osascript", "-e"])
            self.assertIn("with administrator privileges", command[2])
            self.assertIn("export-scan", command[3])
            self.assertNotIn(str(self.work), command[3])
            self.assertNotIn("apply", command[3])
            run.assert_not_called()
            download.assert_not_called()

            auth.reset_mock()
            options = dict(explicit_scan_dir=None, cache_scan_dir=self.work / "scan")
            resolve(gui=True, dry_run=True, **options)
            self.assertTrue(run.call_args.kwargs["dry_run"])
            with self.assertRaises(FileNotFoundError):
                resolve(**options)
            self.assertEqual(run.call_args.args[0][:-1], ["sudo", str(ota), "export-scan"])
            with mock.patch.object(os, "geteuid", return_value=0), self.assertRaises(FileNotFoundError):
                resolve(gui=True, **options)
            self.assertEqual(run.call_args.args[0][:-1], [str(ota), "export-scan"])
            auth.assert_not_called()

    @unittest.skipUnless(sys.platform == "darwin" and os.geteuid() != 0, "macOS user session")
    def test_gui_scan_export_handoff_and_cache_hit(self):
        su = self.su
        ota = self.root / "ota ' fixture"
        ota.write_text("""#!/bin/sh
test "$1" = export-scan || exit 1
echo '{"main":{"volumes":[{"role":1,"uuid":"A"}]}}' > "$2/disk.json"
echo '{"records":[{}]}' > "$2/root-inventory.json"
echo fixture > "$2/apple.trustcache"
""")
        ota.chmod(0o755)
        run = subprocess.run

        def without_admin(command, **kwargs):
            # Run the real AppleScript handoff as the test user, with no password dialog.
            tool, flag, script, shell = command
            script = script.split(" with prompt")[0] + "\nend run"
            self.assertNotIn("administrator privileges", script)
            return run([tool, flag, script, shell], **kwargs)

        cache = self.work / "scan"
        with (mock.patch.object(subprocess, "run", side_effect=without_admin) as auth,
              mock.patch.object(su.console, "run_cmd", side_effect=AssertionError("interactive sudo"))):
            for _ in range(2):
                result = su.resolve_scan_anchor_dir(explicit_scan_dir=None, cache_scan_dir=cache,
                                                    ota_bin=ota, root_uuid="A", gui=True)
                self.assertEqual(result, cache.resolve())
                self.assertEqual((cache / "apple.trustcache").read_text(), "fixture\n")
            auth.assert_called_once()

    def test_legacy_scan_export_cannot_mix_previous_install(self):
        su = self.su
        cache = self.root / "scan"
        cache.mkdir()
        (cache / "root-inventory.json").write_text("stale")
        (cache / "apple.trustcache").write_bytes(b"stale")
        (cache / "disk.json").write_text('{"main":{"volumes":[{"role":1,"uuid":"old"}]}}')
        ota = self.root / "ota"
        ota.touch()
        args = dict(cache_scan_dir=cache, root_uuid="NEW", ota_bin=ota)
        with self.assertRaisesRegex(ValueError, "扫描目录"):
            su.resolve_scan_anchor_dir(explicit_scan_dir=cache, **args)

        def export(command):
            out = Path(command[-1])
            (out / "disk.json").write_text('{"main":{"volumes":[{"role":1,"uuid":"new"}]}}')
            if complete:
                (out / "root-inventory.json").write_text('{"records":[{}]}')

        with mock.patch.object(su.console, "run_cmd", side_effect=export) as run:
            complete = False
            with self.assertRaisesRegex(FileNotFoundError, "save-scan"):
                su.resolve_scan_anchor_dir(explicit_scan_dir=None, **args)
            complete = True
            for _ in range(2):
                result = su.resolve_scan_anchor_dir(explicit_scan_dir=None, **args)
                self.assertEqual(result, cache.resolve())
                self.assertFalse((cache / "apple.trustcache").exists())
            self.assertEqual(run.call_count, 2)

    def test_release_alignment_rejects_mixed_archives(self):
        pack = load("pack_check", "scripts/builder/elden-pack-prebuilt.py")
        catalog = b'{"tag":"fixture","revisions":{"ota":"rev"}}\n'
        manifest = {"release_tag": "fixture", "toolbox_components_sha256": hashlib.sha256(catalog).hexdigest(),
                    "ota_revision": "rev"}
        name = "legion-y700-gen4-macos-toolkit-fixture-macos-arm64"
        app = "EldenToolbox.app/Contents/MacOS/EldenToolbox"
        kit = self.root / (name + ".tar.gz")
        standalone = self.root / "EldenToolbox-fixture-macos-arm64.zip"
        factory = self.root / "userland.tar"
        binary = self.root / "tool"
        binary.write_bytes(b"current")
        receipt = self.root / "components.json"
        receipt.write_bytes(catalog)
        with tarfile.open(factory, "w") as tar:
            tar.add(binary, "toolbox/" + app)
        with tarfile.open(kit, "w:gz") as tar:
            tar.add(receipt, name + "/tools/components.json")
            tar.add(binary, name + "/tools/EldenToolbox/" + app)
        for content in (b"current", b"legacy"):
            with zipfile.ZipFile(standalone, "w") as zf:
                zf.writestr(app, content)
            sums = "".join(f"{pack.sha256_file(p)}  {p.name}\n" for p in (standalone, kit))
            (self.root / "SHA256SUMS.txt").write_bytes(sums.encode() + b"# elden-components-v1 " + catalog)
            with tarfile.open(factory) as tar:
                if content == b"current":
                    pack.verify_toolkit_release(self.root, manifest, tar)
                else:
                    with self.assertRaisesRegex(ValueError, "standalone"):
                        pack.verify_toolkit_release(self.root, manifest, tar)

    def test_staged_face_runtime_preserves_offsets_and_rechecks_models(self):
        builder = load("pack_face", "scripts/builder/elden_toolkit.py")
        lib = self.root / "libonnxruntime.1.24.4.dylib"
        build_dir = Path("/Users") / "ci-runner" / "vss"
        fixture = b"abc\0" + os.fsencode(build_dir) + b"/_work/example.cc\0end"
        lib.write_bytes(fixture)
        with mock.patch.object(builder.subprocess, "run") as run:
            builder.prepare_face(self.root)
        self.assertEqual(len(lib.read_bytes()), len(fixture))
        self.assertNotIn(b"/Users/", lib.read_bytes())
        self.assertEqual([call.args[0][1] for call in run.call_args_list], ["--force", "--verify", "--self-test"])

    def test_packaged_toolbox_installs_seven_and_preserves_autostart(self):
        builder = load("pack_toolkit", "scripts/builder/elden_toolkit.py")
        pack = load("pack_prebuilt", "scripts/builder/elden-pack-prebuilt.py")
        stage = self.root / "kit's folder"
        tools = stage / "tools"
        app = tools / "EldenToolbox/EldenToolbox.app"
        app.mkdir(parents=True)
        shutil.copy2(ROOT / "tools/install_elden_toolkit.sh", tools)
        for directory, *files in builder.PAYLOADS.values():
            for name in files:
                dest = tools / directory / name
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes(b"fixture")
        (tools / "EldenOta/runtime.tar.gz").write_bytes(b"fixture")
        (tools / "EldenOta/runtime.sha256").write_bytes(b"fixture")
        for path in ("scripts/elden-ota-files.txt", "scripts/elden-self-update.sh", "scripts/elden-install-runtime.sh"):
            (stage / path).parent.mkdir(exist_ok=True)
            shutil.copy2(ROOT / path, stage / path)
        for path in (stage / "scripts/elden-ota-files.txt").read_text().splitlines():
            dest = stage / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            if (ROOT / path).is_dir():
                shutil.copytree(ROOT / path, dest, ignore=shutil.ignore_patterns("__pycache__"))
            else:
                shutil.copy2(ROOT / path, dest)
        builder.embed(stage, "v1.0.2-elden")
        standalone = self.root / "moved/EldenToolbox.app"
        standalone.parent.mkdir()
        shutil.move(app, standalone)
        shutil.rmtree(stage)
        pack.check_toolbox_payload(standalone)
        embedded = standalone / "Contents/Resources/Toolkit"
        catalog = json.loads((embedded / "tools/components.json").read_text())
        self.assertEqual(set(catalog["revisions"]), {"toolbox", *builder.PAYLOADS})
        self.assertIn("usr/local/bin/elden-refreshd", catalog["helpers"]["status"])
        self.assertIn("opt/elden/repo/scripts/elden_wizard/releases.py", catalog["helpers"]["ota"])
        ota_entries = [
            line.strip()
            for line in (ROOT / "scripts/elden-ota-files.txt").read_text().splitlines()
            if line.strip() and not line.strip().startswith("#")
        ]
        for rel in ota_entries:
            self.assertTrue((embedded / rel).exists(), f"missing embedded OTA entry: {rel}")
        self.assertIn("opt/elden/repo/tools/elden-airplay-fix.sh", catalog["helpers"]["ota"])
        self.assertFalse((embedded / "tools/EldenToolbox").exists())
        for choices, expected in (("3\nkeyboard\nn\n", "install: keyboard"), ("7\nstatus\n", "update: status")):
            result = subprocess.run(["bash", str(embedded / "tools/install_elden_toolkit.sh"), "--dry-run"],
                                    text=True, input=choices, capture_output=True, check=True)
            self.assertIn(expected, result.stdout)
        for action in ("--install", "--update", "--uninstall"):
            result = subprocess.run(["bash", str(embedded / "tools/install_elden_toolkit.sh"), "--dry-run", action, "all"],
                                    text=True, capture_output=True, check=True)
            self.assertIn("/usr/local/bin/elden-self-update", result.stdout)
            self.assertIn("/opt/elden/repo", result.stdout)
            self.assertNotIn("rm -f /Library/LaunchAgents/", result.stdout)
            if action == "--update":
                self.assertIn("elden-install-runtime.sh", result.stdout)
                for command in ("launchctl enable", "launchctl disable", "launchctl bootstrap", "write LaunchAgent"):
                    self.assertNotIn(command, result.stdout)
        airplay_tool = embedded / "tools/elden-airplay-fix.sh"
        saved_airplay = airplay_tool.read_bytes()
        airplay_tool.unlink()
        with self.assertRaisesRegex(ValueError, "elden-airplay-fix.sh"):
            pack.check_toolbox_payload(standalone)
        missing_res = subprocess.run(
            ["bash", str(embedded / "tools/install_elden_toolkit.sh"), "--dry-run", "--yes", "--update", "ota"],
            text=True, capture_output=True,
        )
        self.assertNotEqual(missing_res.returncode, 0)
        self.assertIn("elden-airplay-fix.sh", missing_res.stderr)
        airplay_tool.write_bytes(saved_airplay)
        (embedded / "tools/EldenOta/elden-ota").unlink()
        with self.assertRaisesRegex(ValueError, "elden-ota"):
            pack.check_toolbox_payload(standalone)

    def test_ota_linked_toolkit_sync_parse_extract_and_command(self):
        su = self.su
        body = (
            "# comment\n"
            f"{'a' * 64}  legion-y700-gen4-macos-toolkit-v1.0.6-elden-macos-arm64.tar.gz\n"
            f"{'b' * 64}  EldenCenter-v1.0.6-elden-macos-arm64.zip\n"
            "# elden-components-v1 {\"tag\":\"v1.0.6-elden\"}\n"
        )
        entries = su.parse_toolkit_sha256sums(body)
        self.assertEqual(len(entries), 2)
        picked = su.select_toolkit_archive_entry(entries, tag="v1.0.6-elden")
        self.assertEqual(picked, ("legion-y700-gen4-macos-toolkit-v1.0.6-elden-macos-arm64.tar.gz", "a" * 64))

        # Build a valid synthetic toolkit archive with EldenCenter.app
        pkg = self.root / "pkg/legion-y700-gen4-macos-toolkit-v1.0.6-elden-macos-arm64"
        (pkg / "tools/EldenCenter/EldenCenter.app/Contents/MacOS").mkdir(parents=True)
        (pkg / "tools/EldenCenter/EldenCenter.app/Contents/MacOS/EldenCenter").write_bytes(b"CENTER")
        shutil.copy2(ROOT / "tools/install_elden_toolkit.sh", pkg / "tools")
        archive = self.root / "legion-y700-gen4-macos-toolkit-v1.0.6-elden-macos-arm64.tar.gz"
        with tarfile.open(archive, "w:gz") as tf:
            tf.add(pkg, arcname=pkg.name)

        extracted = su.safe_extract_tar_gz(archive, self.root / "out-ok")
        self.assertTrue((extracted / "tools/install_elden_toolkit.sh").is_file())

        apps_dir = self.root / "Apps"
        apps_dir.mkdir()
        unlock_dir = self.root / "UnlockPlugin.bundle"
        receipts_dir = self.root / "Receipts"
        daemons_dir = self.root / "LaunchDaemons"
        receipts_dir.mkdir()
        daemons_dir.mkdir()

        def plan():
            cmd = su.build_toolkit_sync_command(
                extracted, apps_dir=apps_dir, unlock_plugin_dir=unlock_dir,
                receipts_dir=receipts_dir, daemons_dir=daemons_dir,
            )
            return cmd[cmd.index("--yes") + 1:]

        self.assertEqual(plan(), ["--install", "powerkey,ota,haptics,center"])

        # Pitfall #172: a factory image contains the host and OTA receipt only.
        (apps_dir / "EldenCenter.app").mkdir()
        (receipts_dir / "ota.json").write_text("{}")
        self.assertEqual(plan(), ["--install", "powerkey,ota,haptics,unlock,center"])

        # Once initialized, uninstalled components stay absent even with leftover BTM plists.
        (receipts_dir / "center.json").write_text("{}")
        (daemons_dir / "org.elden.refreshd.plist").touch()
        (daemons_dir / "org.elden.powerkey-sleep.plist").touch()
        self.assertEqual(plan(), ["--repair", "ota,center"])
        unlock_dir.mkdir()
        (receipts_dir / "powerkey.json").touch()
        (receipts_dir / "haptics.json").touch()
        self.assertEqual(plan(), ["--update", "powerkey,haptics", "--repair", "ota,unlock,center"])
        (daemons_dir / "org.elden.npud.plist").touch()
        self.assertEqual(plan(), ["--repair", "ota,unlock", "--update", "powerkey,haptics,center"])
        (daemons_dir / "org.elden.unlockd.plist").touch()
        for rel in ("Library/LaunchAgents/org.elden.boot-healthy.plist",
                    "Library/LaunchAgents/org.erhai.boot-healthy.plist",
                    "System/Library/LaunchAgents/org.erhai.boot-healthy.plist"):
            agent = self.root / rel
            agent.parent.mkdir(parents=True, exist_ok=True)
            agent.touch()
            self.assertEqual(plan(), ["--update", "powerkey,ota,haptics,unlock,center"])
            agent.unlink()
        (receipts_dir / "org.elden.boot-healthy.no-autostart").touch()
        (daemons_dir / "org.elden.npud.plist").unlink()
        (receipts_dir / "org.elden.npud.no-autostart").touch()
        self.assertEqual(plan(), ["--update", "powerkey,ota,haptics,unlock,center"])
        (receipts_dir / "org.elden.npud.no-autostart").unlink()
        self.assertEqual(plan(), ["--update", "powerkey,ota,haptics,unlock", "--repair", "center"])
        (extracted / "tools/install_elden_toolkit.sh").write_text("--repair-services)\n")
        with self.assertRaisesRegex(RuntimeError, "新版 EldenCenter"):
            plan()

        # Reject path-traversal archive
        bad_tar = self.root / "bad.tar.gz"
        with tarfile.open(bad_tar, "w:gz") as tf:
            info = tarfile.TarInfo("../evil.txt")
            info.size = 4
            tf.addfile(info, io.BytesIO(b"evil"))
        with self.assertRaisesRegex(ValueError, "Unsafe tar member"):
            su.safe_extract_tar_gz(bad_tar, self.root / "out-bad")

        # Verify sync_release_toolkit honors SHA256SUMS.txt & --skip-toolkit
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        (self.root / "SHA256SUMS.txt").write_text(f"{digest}  {archive.name}\n")
        state = su.WizardState.load(self.work)
        args = mock.MagicMock(skip_toolkit=False, toolkit_archive=archive)
        with mock.patch.object(su.subprocess, "run", return_value=mock.MagicMock(returncode=0)) as srun, \
             contextlib.redirect_stdout(io.StringIO()):
            self.assertTrue(su.sync_release_toolkit(state, args, prebuilt_dir=self.root, resolved_tag="v1.0.6-elden"))
            srun.assert_called_once()
        with (mock.patch.object(su.subprocess, "run", return_value=mock.Mock(returncode=3)),
              mock.patch.object(su, "emit_gui_event") as events,
              contextlib.redirect_stderr(io.StringIO())):
            self.assertFalse(su.sync_release_toolkit(state, args, prebuilt_dir=self.root, resolved_tag="v1.0.6-elden"))
            self.assertEqual(events.call_args.args, ("warn",))
            self.assertIn("系统已写入，组件文件已安装", events.call_args.kwargs["message"])
        args_skip = mock.MagicMock(skip_toolkit=True, toolkit_archive=archive)
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertFalse(su.sync_release_toolkit(state, args_skip, prebuilt_dir=self.root, resolved_tag="v1.0.6-elden"))
        (self.root / "SHA256SUMS.txt").write_text(f"{'0' * 64}  {archive.name}\n")
        with self.assertRaisesRegex(RuntimeError, "SHA-256"):
            su.sync_release_toolkit(state, args, prebuilt_dir=self.root, resolved_tag="v1.0.6-elden")

    def test_factory_center_app_recipe_and_embed(self):
        asm = load("elden_assemble_center_test", "scripts/elden-assemble-macos.py")
        center = self.root / "EldenCenter.app"
        (center / "Contents/MacOS").mkdir(parents=True)
        (center / "Contents/MacOS/EldenCenter").write_bytes(b"CENTER")
        (center / "Contents/Helpers").mkdir(parents=True)
        (center / "Contents/Helpers/elden-kbd-worker").write_bytes(b"KBD")
        self.assertEqual(asm.resolve_factory_center_app(center), center.resolve())
        files: list[dict] = []
        added = asm.append_center_to_recipe_files(files, center)
        self.assertEqual(added, 2)
        paths = {f["path"] for f in files}
        self.assertIn("Applications/EldenCenter.app/Contents/MacOS/EldenCenter", paths)
        self.assertIn("Applications/EldenCenter.app/Contents/Helpers/elden-kbd-worker", paths)
        self.assertTrue(all(f["volume"] == "Data" and f["uid"] == 0 and f["gid"] == 0 for f in files))

    def test_offline_toolbox_embeds_center_and_prebuilt_verifies_center_release(self):
        builder = load("pack_toolkit_center", "scripts/builder/elden_toolkit.py")
        pack = load("pack_prebuilt_center", "scripts/builder/elden-pack-prebuilt.py")
        stage = self.root / "kit-center"
        tools = stage / "tools"
        app = tools / "EldenToolbox/EldenToolbox.app"
        app.mkdir(parents=True)
        center = tools / "EldenCenter/EldenCenter.app"
        (center / "Contents/MacOS").mkdir(parents=True)
        (center / "Contents/MacOS/EldenCenter").write_bytes(b"CENTER_BIN")
        shutil.copy2(ROOT / "tools/install_elden_toolkit.sh", tools)
        for directory, *files in builder.PAYLOADS.values():
            for name in files:
                dest = tools / directory / name
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes(b"fixture")
        (tools / "EldenOta/runtime.tar.gz").write_bytes(b"fixture")
        (tools / "EldenOta/runtime.sha256").write_bytes(b"fixture")
        for path in ("scripts/elden-ota-files.txt", "scripts/elden-self-update.sh", "scripts/elden-install-runtime.sh"):
            (stage / path).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / path, stage / path)
        for path in (stage / "scripts/elden-ota-files.txt").read_text().splitlines():
            dest = stage / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            if (ROOT / path).is_dir():
                shutil.copytree(ROOT / path, dest, ignore=shutil.ignore_patterns("__pycache__"))
            else:
                shutil.copy2(ROOT / path, dest)
        builder.embed(stage, "v1.1.0-elden")

        # Legacy EldenToolbox.app carries a clean EldenCenter.app for offline migration;
        # EldenCenter.app itself carries Toolkit without recursively nesting tools/EldenCenter.
        tb_center = app / "Contents/Resources/Toolkit/tools/EldenCenter/EldenCenter.app"
        self.assertTrue((tb_center / "Contents/MacOS/EldenCenter").is_file())
        self.assertFalse((tb_center / "Contents/Resources/Toolkit").exists())
        self.assertFalse((center / "Contents/Resources/Toolkit/tools/EldenCenter").exists())
        pack.check_toolbox_payload(center)
        center_kit = center / "Contents/Resources/Toolkit"
        ota_entries = [
            line.strip()
            for line in (ROOT / "scripts/elden-ota-files.txt").read_text().splitlines()
            if line.strip() and not line.strip().startswith("#")
        ]
        for rel in ota_entries:
            self.assertTrue((center_kit / rel).exists(), f"missing embedded center OTA entry: {rel}")
        catalog = json.loads((center_kit / "tools/components.json").read_text())
        self.assertIn("center", catalog["revisions"])
        self.assertIn("center", catalog["executables"])
        self.assertIn("opt/elden/repo/tools/elden-airplay-fix.sh", catalog["helpers"]["ota"])
        saved_center_airplay = (center_kit / "tools/elden-airplay-fix.sh").read_bytes()
        (center_kit / "tools/elden-airplay-fix.sh").unlink()
        with self.assertRaisesRegex(ValueError, "elden-airplay-fix.sh"):
            pack.check_toolbox_payload(center)
        (center_kit / "tools/elden-airplay-fix.sh").write_bytes(saved_center_airplay)

        # Dry-run installing center-all from embedded EldenCenter.app succeeds
        res = subprocess.run(
            ["bash", str(center / "Contents/Resources/Toolkit/tools/install_elden_toolkit.sh"),
             "--dry-run", "--yes", "--install", "center-all"],
            text=True, capture_output=True, check=True,
        )
        self.assertIn("EldenCenter.app", res.stdout)

        # verify_toolkit_release validates center_bundled=True against EldenCenter-*.zip & toolkit tarball
        raw_cat = (tools / "components.json").read_bytes()
        manifest = {
            "center_bundled": True,
            "release_tag": "v1.1.0-elden",
            "toolbox_components_sha256": hashlib.sha256(raw_cat).hexdigest(),
            "ota_revision": catalog["revisions"]["ota"],
        }
        kit_name = "legion-y700-gen4-macos-toolkit-v1.1.0-elden-macos-arm64"
        kit_tar = self.root / f"{kit_name}.tar.gz"
        center_zip = self.root / "EldenCenter-v1.1.0-elden-macos-arm64.zip"
        userland_tar = self.root / "userland-center.tar"
        with tarfile.open(userland_tar, "w") as tf:
            tf.add(center, "center/EldenCenter.app")
        with tarfile.open(kit_tar, "w:gz") as tf:
            tf.add(tools / "components.json", f"{kit_name}/tools/components.json")
            tf.add(center, f"{kit_name}/tools/EldenCenter/EldenCenter.app")
        with zipfile.ZipFile(center_zip, "w") as zf:
            for p in sorted(center.rglob("*")):
                if p.is_file():
                    zf.write(p, f"EldenCenter.app/{p.relative_to(center).as_posix()}")
        sums = "".join(f"{pack.sha256_file(p)}  {p.name}\n" for p in (center_zip, kit_tar))
        (self.root / "SHA256SUMS.txt").write_bytes(sums.encode() + b"# elden-components-v1 " + raw_cat)
        with tarfile.open(userland_tar) as tf:
            pack.verify_toolkit_release(self.root, manifest, tf)

    def test_gui_ota_progress_events_and_apply_staged_integrity(self):
        su = self.su
        status_file = self.root / "ota-status.jsonl"
        old_gui = os.environ.get("ELDEN_OTA_GUI_PROGRESS")
        old_sf = os.environ.get("ELDEN_OTA_STATUS_FILE")
        try:
            os.environ["ELDEN_OTA_GUI_PROGRESS"] = "1"
            os.environ["ELDEN_OTA_STATUS_FILE"] = str(status_file)
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                su.emit_gui_event("step", step=3, total=5, stage="download", title="下载系统预编译包", percent=22)
            self.assertIn("@@ELDEN_OTA_JSON@@ ", buf.getvalue())
            written = status_file.read_text(encoding="utf-8").strip()
            self.assertTrue(written.startswith("@@ELDEN_OTA_JSON@@ "))
            parsed = json.loads(written[len("@@ELDEN_OTA_JSON@@ "):])
            self.assertEqual(parsed["kind"], "step")
            self.assertEqual(parsed["step"], 3)

            # Verify --apply-staged rejects tampered BOOT.BIN and succeeds on matching SHA-256
            self.work.mkdir(parents=True, exist_ok=True)
            boot_bin = self.work / "BOOT.BIN"
            boot_bin.write_bytes(b"VALID_BOOT_BIN_PAYLOAD")
            good_sha = hashlib.sha256(boot_bin.read_bytes()).hexdigest()
            su.write_staged_apply_manifest(
                self.work,
                {
                    "mode": "system",
                    "boot_bin": str(boot_bin),
                    "boot_sha256": good_sha,
                    "release_tag": "v1.1.0-elden",
                    "prebuilt_dir": str(self.work),
                    "update_uefi": False,
                    "skip_toolkit": True,
                    "force_battery": False,
                },
            )
            state = su.WizardState.load(self.work)
            args = mock.MagicMock(
                work_dir=self.work,
                dry_run=False,
                force_battery=False,
                update_uefi=False,
                skip_toolkit=True,
                reboot=False,
                release_tag=None,
                toolkit_archive=None,
            )
            boot_bin.write_bytes(b"TAMPERED_BOOT_BIN_PAYLOAD")
            with self.assertRaisesRegex(RuntimeError, "校验失败"):
                su.run_apply_staged(state, args)

            boot_bin.write_bytes(b"VALID_BOOT_BIN_PAYLOAD")
            with mock.patch.object(su, "ota_supports_ensure_identity", return_value=False), \
                 mock.patch.object(su, "boot_session", return_value="test-session-1"), \
                 mock.patch.object(su.console, "run_cmd") as run_cmd, \
                 contextlib.redirect_stdout(io.StringIO()):
                rc = su.run_apply_staged(state, args)
            self.assertEqual(rc, 0)
            run_cmd.assert_called_once()
            self.assertEqual((self.work / "pending-restart").read_text(), "test-session-1")

            # Background service failure after the system write must reach the success screen.
            package = self.root / "toolkit"
            (package / "tools").mkdir(parents=True)
            shutil.copy2(ROOT / "tools/install_elden_toolkit.sh", package / "tools")
            args.toolkit_archive = self.root / "toolkit.tar.gz"
            with tarfile.open(args.toolkit_archive, "w:gz") as archive:
                archive.add(package, arcname="toolkit")
            args.skip_toolkit = False
            su.write_staged_apply_manifest(self.work, {
                "mode": "system", "boot_bin": str(boot_bin), "boot_sha256": good_sha,
                "release_tag": "v1.1.0-elden", "prebuilt_dir": str(self.work),
                "skip_toolkit": False, "update_uefi": False, "force_battery": False,
            })
            status_file.write_text("")
            with (mock.patch.object(su, "ota_supports_ensure_identity", return_value=True),
                  mock.patch.object(su, "boot_session", return_value="test-session-2"),
                  mock.patch.object(su.console, "run_cmd") as write_boot,
                  mock.patch.object(su.subprocess, "run", return_value=mock.Mock(returncode=3)) as installer,
                  contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO())):
                self.assertEqual(su.run_apply_staged(state, args), 0)
            installer.assert_called_once()
            commands = [call.args[0] for call in write_boot.call_args_list]
            self.assertEqual(len(commands), 2)
            self.assertEqual(commands[0][-2:], ["ensure-identity", "--for-update"])
            self.assertIn("apply", commands[1])
            events = [json.loads(line.split(" ", 1)[1]) for line in status_file.read_text().splitlines()]
            self.assertEqual([event["kind"] for event in events[-2:]], ["warn", "done"])
            self.assertIn("系统已写入，组件文件已安装", events[-2]["message"])
            self.assertEqual((self.work / "pending-restart").read_text(), "test-session-2")

            # Verify Pre-release discovery via GitHub API and mirrored HTML fallback
            api_payload = json.dumps([
                {"tag_name": "v1.1.0-elden-draft", "draft": True, "prerelease": True},
                {"tag_name": "v1.1.0-elden", "draft": False, "prerelease": True},
                {"tag_name": "v1.0.6-elden", "draft": False, "prerelease": False},
            ]).encode("utf-8")

            class _FakeResp(io.BytesIO):
                def __enter__(self): return self
                def __exit__(self, *a): return False

            class _FakeOpener:
                def open(self, req, timeout=10):
                    return _FakeResp(api_payload)

            with mock.patch.object(su.network, "_build_url_opener", return_value=_FakeOpener()):
                tag, is_pre = su.resolve_latest_prerelease_tag(state)
            self.assertEqual((tag, is_pre), ("v1.1.0-elden", True))

            # Verify --auto-mirror rotates across official -> ghproxy_org -> wget_la -> hk_ghproxy -> direct
            os.environ["ELDEN_OTA_AUTO_MIRROR"] = "1"
            try:
                seen_modes: list[str] = []
                rot_state = su.WizardState(work_dir=str(self.work), mirror_mode="official")

                def flaky_op():
                    seen_modes.append(rot_state.mirror_mode)
                    if rot_state.mirror_mode != "wget_la":
                        raise TimeoutError(f"{rot_state.mirror_mode} timeout")
                    return "OK"

                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    res = su.tablet_downloads.with_consent(rot_state, flaky_op)
                self.assertEqual(res, "OK")
                self.assertEqual(seen_modes, ["official", "ghproxy_org", "wget_la"])
                self.assertEqual(rot_state.mirror_mode, "wget_la")
            finally:
                os.environ.pop("ELDEN_OTA_AUTO_MIRROR", None)
        finally:
            if old_gui is None:
                os.environ.pop("ELDEN_OTA_GUI_PROGRESS", None)
            else:
                os.environ["ELDEN_OTA_GUI_PROGRESS"] = old_gui
            if old_sf is None:
                os.environ.pop("ELDEN_OTA_STATUS_FILE", None)
            else:
                os.environ["ELDEN_OTA_STATUS_FILE"] = old_sf

    def test_verify_prebuilt_dist_checks_ota_manifest_and_self_update_guards(self):
        import tomllib

        inst_path = ROOT / "tools/install_elden_toolkit.sh"
        subprocess.run(["bash", "-n", str(inst_path)], check=True)
        inst_text = inst_path.read_text(encoding="utf-8")
        self.assertIn('stage_dst="${dst}.stage.$$"', inst_text)
        self.assertIn('old_dst="${dst}.old.$$"', inst_text)
        self.assertIn('CENTER_SELF_UPDATE_UI=1', inst_text)
        self.assertIn('if [ "$CENTER_SELF_UPDATE_UI" -eq 0 ] && [ -n "$EXTERNAL_CENTER_SRC" ]', inst_text)
        self.assertIn("工具箱内置 OTA 清单缺少文件", inst_text)

        builder = load("pack_toolkit_missing_guard", "scripts/builder/elden_toolkit.py")
        pack = load("pack_prebuilt_ota_guard", "scripts/builder/elden-pack-prebuilt.py")

        stage = self.root / "missing-stage"
        tools = stage / "tools"
        (tools / "EldenToolbox/EldenToolbox.app").mkdir(parents=True)
        shutil.copy2(inst_path, tools)
        for directory, *files in builder.PAYLOADS.values():
            for name in files:
                dest = tools / directory / name
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes(b"fixture")
        (stage / "scripts").mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / "scripts/elden-ota-files.txt", stage / "scripts/elden-ota-files.txt")
        shutil.copy2(ROOT / "scripts/elden-self-update.sh", stage / "scripts/elden-self-update.sh")
        shutil.copy2(ROOT / "scripts/elden-install-runtime.sh", stage / "scripts/elden-install-runtime.sh")
        with self.assertRaisesRegex(FileNotFoundError, "ota manifest entry missing in stage"):
            builder.embed(stage, "v1.1.1-elden")

        if not shutil.which("zstd") and pack._import_zstd_module() is None:
            return

        helper_mod = load("prebuilt_assembly_fixture", "tests/test_prebuilt_and_macos_assembly.py")
        cfg = tomllib.loads((ROOT / "config/elden_config.toml").read_text(encoding="utf-8"))
        profile = "gpu_touch_wifi_usb_v017_dpuflip"
        fixture_root = self.root / "prebuilt-ota-fixture"
        repo, out = helper_mod._make_clean_synthetic_out(fixture_root, cfg, profile)

        cstage = fixture_root / "cstage"
        ctools = cstage / "tools"
        (ctools / "EldenToolbox/EldenToolbox.app").mkdir(parents=True)
        center = ctools / "EldenCenter/EldenCenter.app"
        (center / "Contents/MacOS").mkdir(parents=True)
        (center / "Contents/MacOS/EldenCenter").write_bytes(b"CENTER_BIN")
        shutil.copy2(inst_path, ctools)
        for directory, *files in builder.PAYLOADS.values():
            for name in files:
                dest = ctools / directory / name
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes(b"fixture")
        (ctools / "EldenOta/runtime.tar.gz").write_bytes(b"fixture")
        (ctools / "EldenOta/runtime.sha256").write_bytes(b"fixture")
        for path in ("scripts/elden-ota-files.txt", "scripts/elden-self-update.sh", "scripts/elden-install-runtime.sh"):
            (cstage / path).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / path, cstage / path)
        for path in (cstage / "scripts/elden-ota-files.txt").read_text().splitlines():
            rel = path.strip()
            if not rel or rel.startswith("#"):
                continue
            dest = cstage / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            if (ROOT / rel).is_dir():
                shutil.copytree(ROOT / rel, dest, ignore=shutil.ignore_patterns("__pycache__"))
            else:
                shutil.copy2(ROOT / rel, dest)
        builder.embed(cstage, "v1.1.1-elden")

        dist = fixture_root / "dist"
        airplay_tool = center / "Contents/Resources/Toolkit/tools/elden-airplay-fix.sh"
        saved_airplay = airplay_tool.read_bytes()
        airplay_tool.unlink()
        with self.assertRaisesRegex(ValueError, "elden-airplay-fix.sh"):
            pack.check_toolbox_payload(center)
        # Simulate a historically published archive packed before the OTA-manifest gate existed.
        saved_meta = pack.toolbox_metadata
        with mock.patch.object(
            pack,
            "toolbox_metadata",
            lambda app, c, is_center=False: {
                "center_bundled": True,
                "toolbox_components_sha256": pack.sha256_file(app / pack.TOOLBOX_KIT / "tools/components.json"),
                "release_tag": "v1.1.1-elden",
                "ota_revision": json.loads((app / pack.TOOLBOX_KIT / "tools/components.json").read_text())["revisions"]["ota"],
                "macos_build": c["device"]["macos_build"],
            },
        ), mock.patch.object(pack, "verify_prebuilt_dist", return_value=[]):
            pack.pack_prebuilt(repo=repo, out=out, dist=dist, cfg=cfg, profile_name=profile, center_app=center)
        assert pack.toolbox_metadata is saved_meta
        violations = pack.verify_prebuilt_dist(dist, cfg, for_install=False)
        self.assertTrue(
            any("Incomplete toolbox OTA payload" in v and "tools/elden-airplay-fix.sh" in v for v in violations),
            violations,
        )
        self.assertEqual(pack.verify_prebuilt_dist(dist, cfg, for_install=True), [])

        airplay_tool.write_bytes(saved_airplay)
        upgraded = fixture_root / "dist-upgraded"
        pack.inject_toolbox_prebuilt(base_dist=dist, center_app=center, dist=upgraded, cfg=cfg)
        self.assertEqual(pack.verify_prebuilt_dist(upgraded, cfg, for_install=False), [])
