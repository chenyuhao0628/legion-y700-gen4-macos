# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Booted release identity, component package contents and update entry points."""
from __future__ import annotations

import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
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
        return io.BytesIO(self.manifest if str(req).endswith(".json") else self.sums.encode())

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

    def test_official_index_is_pinned_and_uses_per_asset_paths(self):
        su = self.su
        dl = su.tablet_downloads
        tag = "v1.2.3-elden"
        state = su.WizardState(work_dir=str(self.work), mirror_mode="official")
        files = {"prebuilt-manifest.json": self.manifest}
        files.update({name: name.encode() for name in su.releases.PREBUILT_REQUIRED_FILES[2:]})
        files["PREBUILT-SHA256SUMS"] = "".join(
            f"{hashlib.sha256(data).hexdigest()}  {name}\n" for name, data in files.items()
        ).encode()
        assets = []
        for name, data in files.items():
            sha = hashlib.sha256(data).hexdigest()
            assets.append(dict(name=name, sha256=sha, path=f"/downloads/{tag}/{sha}/{name}"))
        def remote(req, **kwargs):
            url = getattr(req, "full_url", req)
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
        asset = dict(name=dest.name, sha256=sha, path=f"/downloads/{tag}/{sha}/{dest.name}")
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
        (embedded / "tools/EldenOta/elden-ota").unlink()
        with self.assertRaisesRegex(ValueError, "elden-ota"):
            pack.check_toolbox_payload(standalone)
