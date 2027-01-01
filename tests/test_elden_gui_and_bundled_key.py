#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit tests for the bundled public AOSP testkey and cross-platform GUI wizard (elden_gui.py)."""
from __future__ import annotations

import json
from pathlib import Path
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from firehose_fixture import make_loader

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

import elden as wiz  # noqa: E402
import elden_gui as gui  # noqa: E402
from elden_wizard import edl  # noqa: E402


class TestBundledPublicAospTestkey(unittest.TestCase):
    def test_bundled_key_exists_and_matches_exact_aosp_sha1(self) -> None:
        status = gui.get_bundled_aosp_key_status()
        self.assertTrue(status["present"], "keys/aosp_testkey_rsa4096.pem must be bundled")
        self.assertTrue(status["sha1_ok"], "bundled key must match AOSP public testkey SHA-1")
        self.assertEqual(status["sha1_prefix"], wiz.AOSP_TESTKEY_PUB_SHA1[:12])

    def test_ensure_aosp_testkey_uses_bundled_key_offline_without_network(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            st = wiz.WizardState(work_dir=td, mirror_mode="offline")
            resolved = wiz.ensure_aosp_testkey(st, dry_run=False)
            self.assertEqual(resolved, wiz.BUNDLED_AOSP_TESTKEY.resolve())
            self.assertEqual(st.avb_key_path, str(wiz.BUNDLED_AOSP_TESTKEY.resolve()))

    def test_verify_aosp_testkey_pem_fails_closed_on_wrong_key_corrupt_pem_or_missing_crypto(self) -> None:
        from unittest import mock
        from cryptography.hazmat.primitives import serialization
        from cryptography.hazmat.primitives.asymmetric import rsa
        from elden_wizard import keys as wiz_keys

        # 1. Valid PEM header with corrupt body must return False (never fall through to True)
        self.assertFalse(wiz_keys.verify_aosp_testkey_pem(b"-----BEGIN RSA PRIVATE KEY-----\ncorrupt\n-----END RSA PRIVATE KEY-----\n"))

        # 2. A fresh non-AOSP RSA-4096 key must return False (never bypassed by openssl DER check)
        other_key = rsa.generate_private_key(public_exponent=65537, key_size=4096)
        other_pem = other_key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
        self.assertFalse(wiz_keys.verify_aosp_testkey_pem(other_pem))

        # 3. Missing cryptography module must fail closed with RuntimeError (never return True)
        real_import = __import__

        def fake_import(name, *args, **kwargs):
            if name == "cryptography.hazmat.primitives":
                raise ImportError("simulated missing cryptography")
            return real_import(name, *args, **kwargs)

        with mock.patch("builtins.__import__", side_effect=fake_import):
            with self.assertRaisesRegex(RuntimeError, "cryptography"):
                wiz_keys.verify_aosp_testkey_pem(other_pem)

    def test_no_disliked_wording_in_wizard_sources(self) -> None:
        for rel in ("elden.py", "elden_gui.py", "scripts/gui_assets.py"):
            txt = (REPO_ROOT / rel).read_text(encoding="utf-8")
            self.assertNotIn("傻瓜式", txt, f"Disallowed wording found in {rel}")


class TestEldenGuiServerAndApi(unittest.TestCase):
    def test_sahara_error_hints_are_specific(self) -> None:
        hint = gui._sahara_hint("Sahara Fail: 0x1 (invalid command received in current state)")
        self.assertIn("重新进入 9008", hint)
        self.assertIn("音量减", hint)
        self.assertEqual(gui._sahara_hint("qdl exited with code 1"), "")
        hint = gui._sahara_hint("Sahara Fail: 0x25 (failed to find valid ELF image entry address)")
        self.assertIn("prog_firehose_ddr.elf", hint)
        self.assertEqual(gui._sahara_hint("Sahara Fail: 0x10"), "")

    def setUp(self) -> None:
        self._td = tempfile.TemporaryDirectory()
        self.work_dir = Path(self._td.name)
        self.httpd, self.token, self.ctrl = gui.create_gui_server(work_dir=self.work_dir, port=0)
        self.port = self.httpd.server_address[1]
        self.base = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self._td.cleanup()

    def _get(self, path: str) -> tuple[int, str]:
        with urllib.request.urlopen(self.base + path, timeout=5) as resp:
            return resp.status, resp.read().decode("utf-8")

    def _post(self, path: str, payload: dict, *, token: str | None = None, origin: str | None = None) -> tuple[int, dict]:
        headers = {"Content-Type": "application/json"}
        if token is not None:
            headers["X-Elden-Token"] = token
        if origin is not None:
            headers["Origin"] = origin
        req = urllib.request.Request(
            self.base + path,
            data=json.dumps(payload).encode("utf-8"),
            headers=headers,
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                return resp.status, json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            try:
                return exc.code, json.loads(exc.read().decode("utf-8"))
            finally:
                exc.close()

    def test_index_html_modern_web_standards_and_accessibility(self) -> None:
        code, html = self._get("/")
        self.assertEqual(code, 200)
        self.assertIn('<meta name="color-scheme" content="light dark">', html)
        self.assertIn("prefers-reduced-motion", html)
        self.assertIn('<dialog id="dlg-confirm"', html)
        self.assertIn('id="android-resize-note"', html)
        self.assertIn("Recovery 执行 Format data", html)
        self.assertIn('id="btn-dlg-cancel" autofocus', html)
        self.assertIn("公开 AOSP 绿锁密钥已内置", html)
        self.assertIn("eldenNative", html)
        self.assertIn('id="boot-rescue-box"', html)
        self.assertIn('id="btn-clean-cache"', html)
        self.assertIn('id="btn-import-rom-dir"', html)
        self.assertIn("updateRunGate", html)
        self.assertNotIn("step-chip", html)  # Sidebar progress timeline must NOT be clickable jump tabs
        self.assertIn('data-mode="clean_slot"', html)
        self.assertIn('data-mode="clean_gpt"', html)
        self.assertIn("preview_clean_gpt", html)
        self.assertIn('data-mode="reset_boot_guard"', html)
        self.assertIn("preview_reset_boot_guard", html)
        self.assertIn('id="boot-guard-guide"', html)
        self.assertIn('id="boot-guard-next-guide"', html)
        self.assertIn("进不去 macOS / 提示 Not Found？一键修复", html)
        self.assertIn("一键自动检测并修复", html)
        self.assertIn("startJob('reset_boot_guard', { dry_run: false, confirm_flash: true, preview_id: data.job_id })", html)
        self.assertIn("app.cleanPreview?.slot_scan", html)
        self.assertIn("if (isDirect9008Tool() && !app.cleanPreview) app.mode = 'tablet_installer'", html)
        self.assertIn("单系统 macOS 引导", html)
        self.assertNotIn("回收分区", html)
        self.assertNotIn("空间已释放", html)
        self.assertIn(self.token, html)

    def test_boot_image_classifier_and_cache_cleanup_preserves_backups(self) -> None:
        from _gpt_fixtures import make_synthetic_android_v4_boot

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            # 1. Synthetic stock Android v4 boot image
            stock, _ = make_synthetic_android_v4_boot()
            p_stock = root / "stock_boot_a.img"
            p_stock.write_bytes(stock)
            c_stock = gui.classify_boot_image_content(p_stock)
            self.assertEqual(c_stock["kind"], "stock_android")
            self.assertTrue(c_stock["has_android_kernel"])

            # 2. Synthetic on-device installer boot image
            inst = bytearray(stock)
            inst[44:62] = b"erhai.installer=1\x00"
            p_inst = root / "installer_boot.img"
            p_inst.write_bytes(inst)
            c_inst = gui.classify_boot_image_content(p_inst)
            self.assertEqual(c_inst["kind"], "elden_installer")
            self.assertFalse(c_inst["has_android_kernel"])

            # 3. Synthetic single-OS macOS UEFI boot image
            uefi = bytearray(stock)
            uefi[4224:4239] = b"UEFI SHIM armed"
            p_uefi = root / "macos_single.img"
            p_uefi.write_bytes(uefi)
            c_uefi = gui.classify_boot_image_content(p_uefi)
            self.assertEqual(c_uefi["kind"], "macos_single_uefi")
            self.assertFalse(c_uefi["has_android_kernel"])

        # 4. /api/clean-cache wipes build caches while strictly preserving backups/
        (self.work_dir / "backups/20261229").mkdir(parents=True)
        (self.work_dir / "backups/20261229/boot_a.img").write_bytes(b"precious-backup")
        (self.work_dir / "installer-img/v1.0.2-elden").mkdir(parents=True)
        (self.work_dir / "installer-img/v1.0.2-elden/old.img").write_bytes(b"0" * 1024)
        code, res = self._post("/api/clean-cache", {}, token=self.token)
        self.assertEqual(code, 200)
        self.assertIn("installer-img", res["removed"])
        self.assertIn("backups", res["preserved"])
        self.assertTrue((self.work_dir / "backups/20261229/boot_a.img").is_file())
        self.assertFalse((self.work_dir / "installer-img").exists())

    def test_native_macos_shell_sources_present_and_clean(self) -> None:
        for rel in (
            "tools/EldenWizard/EldenWizard.swift",
            "tools/EldenWizard/WizardIcon.swift",
            "tools/EldenWizard/build_elden_wizard.sh",
            "Elden一键向导.command",
        ):
            p = REPO_ROOT / rel
            self.assertTrue(p.is_file(), f"Missing native shell file: {rel}")
            txt = p.read_text(encoding="utf-8")
            self.assertNotIn("傻瓜式", txt)
        swift_txt = (REPO_ROOT / "tools/EldenWizard/EldenWizard.swift").read_text(encoding="utf-8")
        self.assertIn("NSVisualEffectView", swift_txt)
        self.assertIn("WKWebView", swift_txt)
        self.assertIn("ELDEN_GUI_READY ", swift_txt)
        # Regression guard: macOS EldenWizard.app must prioritize bundled Python 3.14 and probe `import tomllib`
        # so Apple CLT /usr/bin/python3 (3.9.6) can never crash elden_gui.py with ModuleNotFoundError: tomllib.
        self.assertIn("python/bin/python3", swift_txt)
        self.assertIn("import tomllib", swift_txt)
        self.assertIn("pythonSupportsTomllib", swift_txt)
        self.assertIn("PYTHONNOUSERSITE", swift_txt)
        self.assertIn("未找到 Python 3.11+ 运行环境", swift_txt)

        wf_txt = (REPO_ROOT / ".github/workflows/build-wizard-apps.yml").read_text(encoding="utf-8")
        self.assertIn("scripts/elden_runtime.py ensure", wf_txt)
        self.assertIn("Contents/Resources/python", wf_txt)
        self.assertIn("MAC_BUNDLE_SMOKE_OK", wf_txt)
        self.assertIn("patches/v1.1.0-elden", wf_txt)
        self.assertIn("tools/EldenOta/elden-self-update.py", wf_txt)
        self.assertIn("ensure_patched_upstream", wf_txt)
        secret = "sample password ' $"
        command = gui.macos_assembly_command(["python3", "--password", secret], {})
        self.assertIn("with administrator privileges", command[2])
        self.assertEqual(command[-1], secret)
        self.assertNotIn(secret, wiz.display_command(command))
        job = gui.JobRecord("test", "pc_install")
        job.run_subproc(command, dry_run=True)
        self.assertNotIn(secret, "".join(job.lines))
        self.assertIn("codesign --verify --deep --strict", wf_txt)

        cmd_txt = (REPO_ROOT / "Elden一键向导.command").read_text(encoding="utf-8")
        self.assertIn("resolve_python311", cmd_txt)
        self.assertIn("import tomllib", cmd_txt)
        self.assertIn("scripts/elden_runtime.py", cmd_txt)

    def test_windows_webview2_shell_icon_and_pure_python_restore_xml(self) -> None:
        for rel in (
            "tools/EldenWizardWin/EldenWizardWin.csproj",
            "tools/EldenWizardWin/Program.cs",
            "tools/EldenWizardWin/gen_win_icon.py",
            ".github/workflows/build-wizard-apps.yml",
        ):
            p = REPO_ROOT / rel
            self.assertTrue(p.is_file(), f"Missing Windows/CI file: {rel}")
            self.assertNotIn("傻瓜式", p.read_text(encoding="utf-8"))

        # Verify pure-Python .ico generator produces valid PNG-in-ICO
        import importlib.util
        spec = importlib.util.spec_from_file_location("gen_win_icon", REPO_ROOT / "tools/EldenWizardWin/gen_win_icon.py")
        assert spec and spec.loader
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        with tempfile.TemporaryDirectory() as td:
            ico = Path(td) / "EldenWizard.ico"
            mod.write_ico(ico)
            raw = ico.read_bytes()
            self.assertEqual(raw[:6], b"\x00\x00\x01\x00\x01\x00")
            self.assertEqual(raw[22:30], b"\x89PNG\r\n\x1a\n")

            # Verify pure-Python Windows restore boot XML passes verify_release.py redline gate
            import elden_restore
            stock = Path(td) / "stock.img"
            with stock.open("wb") as stream:
                stream.truncate(96 << 20)
            xml_p = elden_restore.stage_plan(Path(td), "a", stock, None, None, None)
            import subprocess
            res = subprocess.run(
                [
                    sys.executable,
                    str(REPO_ROOT / "scripts/verify_release.py"),
                    "--config", str(REPO_ROOT / "config/elden_config.toml"),
                    "--xml", str(xml_p),
                    "--allow-boot-a",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, f"Pure-Python restore XML failed gate: {res.stdout}\n{res.stderr}")

    def test_scan_rom_directory_auto_imports_9008_and_guides_third_party_ports(self) -> None:
        from _gpt_fixtures import make_synthetic_android_v4_boot

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            # Case A: Extracted 9008 ROM folder (nested under images/)
            rom_dir = root / "lenovo_9008_rom"
            (rom_dir / "images").mkdir(parents=True)
            (rom_dir / "prog_firehose_ddr.elf").write_bytes(make_loader())
            stock, _ = make_synthetic_android_v4_boot()
            (rom_dir / "images/boot.img").write_bytes(stock)
            (rom_dir / "images/gpt_main0.bin").write_bytes(b"\x00" * 24576)
            (rom_dir / "images/gpt_backup0.bin").write_bytes(b"\x00" * 20480)
            (rom_dir / "images/gpt_main4.bin").write_bytes(b"\x00" * 24576)

            code, res = self._post("/api/scan-rom-dir", {"path": str(rom_dir), "slot": "a"}, token=self.token)
            self.assertEqual(code, 200)
            self.assertFalse(res["is_third_party_or_fastboot_rom"])
            self.assertEqual(res["found_count"], 5)
            self.assertTrue(res["found"]["firehose_path"].endswith("prog_firehose_ddr.elf"))
            self.assertTrue(res["found"]["stock_boot"].endswith("boot.img"))
            self.assertTrue(res["found"]["gpt_main0"].endswith("gpt_main0.bin"))

            # Case B: Third-party OriginOS / ColorOS Fastboot/Recovery port package
            port_dir = root / "originos_port"
            port_dir.mkdir()
            (port_dir / "payload.bin").write_bytes(b"CrAU")
            (port_dir / "flash_all.bat").write_text("fastboot flash super super.img\n", encoding="utf-8")
            code2, res2 = self._post("/api/scan-rom-dir", {"path": str(port_dir), "slot": "a"}, token=self.token)
            self.assertEqual(code2, 200)
            self.assertTrue(res2["is_third_party_or_fastboot_rom"])
            self.assertIn("橘子 / ColorOS", res2["note"])

    def test_layout_inspection_reports_broken_slot_and_mismatched_tail(self):
        from _gpt_fixtures import make_gpt4, make_synthetic_stock_lun0_gpt
        import elden_gpt_carve as gpt
        from elden_wizard import backup

        paths = {key: self.work_dir / f"{key}.bin" for key in ("gpt_main0", "gpt_backup0", "gpt_main4")}
        payload = {key: str(path) for key, path in paths.items()}
        pair = gpt.carve_lun0_gpt(make_synthetic_stock_lun0_gpt())
        paths["gpt_main0"].write_bytes(pair["primary_blob"])
        paths["gpt_backup0"].write_bytes(pair["backup_blob"])
        table = paths["gpt_main4"]
        make_gpt4(table, "a", unbootable=True)
        code, result = self._post("/api/inspect", {**payload, "slot": "a"}, token=self.token)
        self.assertEqual(code, 200)
        self.assertTrue(result["gpt"]["backup_checked"])
        self.assertEqual(result["gpt"]["existing_systems"], ["macos"])
        self.assertFalse(result["lun4"]["ok"])
        self.assertTrue(result["lun4"]["slots"]["boot_a"]["unbootable"])
        self.assertEqual(result["lun4"]["slots"]["boot_a"]["retries"], 6)
        with self.assertRaisesRegex(ValueError, "unbootable"):
            backup.check_install_backups("a", table)
        make_gpt4(table, "b")
        with self.assertRaisesRegex(ValueError, "B 槽"):
            backup.check_install_backups("a", table)
        paths["gpt_backup0"].write_bytes(bytes(gpt.BACKUP_GPT_BYTES))
        code, result = self._post("/api/inspect", {**payload, "slot": "b"}, token=self.token)
        self.assertFalse(result["gpt"]["ok"])
        self.assertTrue(result["lun4"]["ok"])

    def test_bootstrap_reports_bundled_key_and_mirrors(self) -> None:
        code, body = self._get("/api/bootstrap")
        self.assertEqual(code, 200)
        data = json.loads(body)
        self.assertTrue(data["bundled_key"]["sha1_ok"])
        self.assertIn("ghproxy_org", data["mirrors"])
        self.assertIn("env", data)

    def test_csrf_and_origin_enforcement(self) -> None:
        code1, _ = self._post("/api/layout-preview", {"sku_gb": 512, "preset": "android-macos"})
        self.assertEqual(code1, 403)
        code2, _ = self._post(
            "/api/layout-preview",
            {"sku_gb": 512, "preset": "android-macos"},
            token=self.token,
            origin="https://evil.example",
        )
        self.assertEqual(code2, 403)

    def test_layout_preview_clamps_and_sums_to_100_percent(self) -> None:
        for sku in (256, 512, 1024):
            for preset in ("macos-only", "android-macos", "android-linux-macos"):
                code, res = self._post(
                    "/api/layout-preview",
                    {"sku_gb": sku, "preset": preset, "android_gib": 9999, "linux_gib": 9999, "shared_gib": 500},
                    token=self.token,
                )
                self.assertEqual(code, 200)
                self.assertGreaterEqual(res["macos_gib"], 64)
                self.assertEqual(
                    res["android_gib"] + res["linux_gib"] + res["shared_gib"] + res["macos_gib"],
                    res["usable_gib"],
                )
                self.assertEqual(sum(res["pct"].values()), 100)

    def test_monitor_incremental_logs_redaction_and_job_change(self):
        from elden_wizard import monitor

        with monitor.advertise(self.work_dir, self.httpd.server_address[1]):
            self.assertEqual(monitor.wizard_status(self.work_dir)["status"], "idle")
            job = gui.JobRecord("0123456789ab", "backup_9008")
            self.ctrl.jobs[job.job_id] = job
            self.ctrl.active_job_id = job.job_id
            job.log("$ qdl private-command")
            job.log("wifi_ssid=private-network")
            job.log("File /home/private-user/setup.elf")
            job.log("serial number: private-id")
            job.log("Sahara error 0x25")
            first = monitor.wizard_status(self.work_dir)
            self.assertNotIn("private-", json.dumps(first))
            self.assertEqual(first["lines"][-1], "Sahara error 0x25")
            for i in range(4100):
                job.log(str(i))
            tail = monitor.wizard_status(self.work_dir, job.job_id, first["next"])
            self.assertTrue(tail["truncated"])
            self.assertEqual(tail["next"], 4105)
            job.log("after rollover")
            self.assertEqual(monitor.wizard_status(self.work_dir, job.job_id, tail["next"])["lines"],
                             ["after rollover"])
            job.status = "done"
            result = self._run_job_to_completion("backup_9008", {"dry_run": True})
            current = monitor.wizard_status(self.work_dir, job.job_id, tail["next"])
            self.assertEqual(current["job_id"], result["job_id"])
            self.assertTrue(current["dry_run"])
            self.assertEqual(current["first"], 0)
            self.assertNotIn("qdl", str(current["lines"]))
        self.assertEqual(monitor.wizard_status(self.work_dir)["status"], "offline")

    def test_monitor_backup_is_local_and_does_not_mix_runs(self):
        from elden_wizard import monitor
        from _gpt_fixtures import make_gpt4, make_synthetic_stock_lun0_gpt
        import elden_gpt_carve as gpt

        old = self.work_dir / "backups/20261201-000001-old"
        old.mkdir(parents=True)
        data = gpt.carve_lun0_gpt(make_synthetic_stock_lun0_gpt(), userdata_gib=64)
        (old / "gpt_main0.bin").write_bytes(data["primary_blob"])
        (old / "gpt_backup0.bin").write_bytes(data["backup_blob"])
        make_gpt4(old / "gpt_main4.bin", "b")
        snapshot = monitor.backup_status(self.work_dir)
        self.assertFalse(snapshot["live"])
        self.assertEqual(snapshot["status"], "complete")
        self.assertEqual(snapshot["active_slot"], "b")
        self.assertTrue(snapshot["layout"]["backup_checked"])
        fresh = old.with_name("20261201-000002-new")
        fresh.mkdir()
        self.assertEqual(monitor.backup_status(self.work_dir)["status"], "partial")
        make_gpt4(fresh / "gpt_main4.bin", "a", unbootable=True)
        failed = monitor.backup_status(self.work_dir)
        self.assertEqual(failed["status"], "invalid")
        self.assertTrue(failed["slots"]["boot_a"]["unbootable"])
        self.assertNotIn("layout", failed)
        self.assertNotIn("active_slot", failed)

    def test_dry_run_jobs_complete_cleanly(self) -> None:
        for action, extra in (
            ("backup_9008", {"slot": "a"}),
            ("preview_clean_slot", {}),
            ("clean_slot", {}),
            ("preview_clean_gpt", {}),
            ("clean_gpt", {"confirm_flash": True, "confirm_erase": True}),
            ("preview_reset_boot_guard", {}),
            ("reset_boot_guard", {"confirm_flash": True}),
            ("preview_repair_shared_data", {}),
            ("repair_shared_data", {"confirm_flash": True}),
            ("preview_upgrade_stage0", {}),
            ("upgrade_stage0", {"confirm_flash": True}),
            ("update_macos", {"ota_channel": "dbg3", "ssh_host": "user@tablet.local"}),
            ("tablet_installer", {"slot": "a", "unlocked_bl": False}),
            ("pc_install", {"preset": "android-linux-macos", "android_gib": 128, "linux_gib": 96, "include_linux_rootfs": True}),
            ("restore_android", {"slot": "a", "restore_gpt": True}),
        ):
            code, started = self._post(
                "/api/job/start",
                {"action": action, "config": dict(extra, dry_run=True)},
                token=self.token,
            )
            self.assertEqual(code, 200, f"failed to start {action}: {started}")
            jid = started["job_id"]
            deadline = time.time() + 10.0
            final = None
            while time.time() < deadline:
                sc, body = self._get(f"/api/job/status?id={jid}&since=0")
                self.assertEqual(sc, 200)
                st = json.loads(body)
                if st["status"] != "running":
                    final = st
                    break
                time.sleep(0.05)
            self.assertIsNotNone(final, f"job {action} timed out")
            self.assertEqual(final["status"], "done", f"job {action} failed: {final}")
            self.assertEqual(final["percent"], 100)
            self.assertTrue(len(final["lines"]) >= 1, f"job {action} produced no log lines")
            if action == "update_macos":
                push, = [line for line in final["lines"] if "ota_push.sh" in line]
                self.assertIn("--host user@tablet.local --dbg3 --reboot", push)
            if action == "backup_9008":
                # Every read-only backup qdl call MUST pass -R (--skip-reset) so tablet stays in 9008!
                qdl_lines = [ln for ln in final["lines"] if "qdl" in ln]
                self.assertEqual(len(qdl_lines), 2)
                for ln in qdl_lines:
                    self.assertIn(" -R ", ln, f"Backup qdl command missing -R (--skip-reset): {ln}")

    def _run_job_to_completion(self, action: str, config: dict) -> dict:
        code, started = self._post("/api/job/start", {"action": action, "config": config}, token=self.token)
        self.assertEqual(code, 200, f"failed to start {action}: {started}")
        jid = started["job_id"]
        deadline = time.time() + 10.0
        while time.time() < deadline:
            sc, body = self._get(f"/api/job/status?id={jid}&since=0")
            self.assertEqual(sc, 200)
            st = json.loads(body)
            if st["status"] != "running":
                return st
            time.sleep(0.05)
        self.fail(f"job {action} timed out")

    def test_single_slot_cleanup_rechecks_both_boot_images_and_preserves_userdata(self):
        import shutil
        import struct
        import subprocess
        import xml.etree.ElementTree as ET
        from unittest import mock
        import elden_gpt_carve as gpt
        from elden_boot_image import BOOT_PARTITION_BYTES
        from _gpt_fixtures import make_gpt4, make_synthetic_android_v4_boot, make_synthetic_stock_lun0_gpt, overlapping_pair

        carved = gpt.carve_lun0_gpt(make_synthetic_stock_lun0_gpt(), userdata_gib=64)
        parts = gpt.inspect_lun0_gpt(carved["primary_blob"])["partitions"]

        def custom_layout(entries):
            offset = 18 * gpt.GPT_ENTRY_SIZE
            entries[offset:offset + 16] = gpt.GUID_LINUX_FS.bytes_le
            struct.pack_into("<72s", entries, offset + 56, "custom_system".encode("utf-16-le"))

        source = overlapping_pair(carved, extend_to=parts[15]["last_lba"], edit=custom_layout)
        loader = self.work_dir / "prog_firehose_ddr.elf"
        loader.write_bytes(make_loader())
        cfg = {"firehose_path": str(loader)}
        gpt4 = self.work_dir / "table.bin"
        gpt4_bak = self.work_dir / "table_bak.bin"
        make_gpt4(gpt4, "a", backup_path=gpt4_bak)
        boot, _ = make_synthetic_android_v4_boot()
        commands = {"a": b"", "b": b"root=PARTLABEL=custom_system"}
        events = []
        writes = []
        corrupt = False

        def qdl(job, cmd, *, cwd=None):
            if cmd[0] == sys.executable:
                self.assertIn("--gpt4", cmd)
                subprocess.run(cmd, check=True, capture_output=True)
                events.append("verify")
                return
            self.assertIn("-R", cmd)
            if cmd[-1] == "read_lun0.xml":
                for entry, data in zip(ET.parse(cwd / cmd[-1]).getroot(), source):
                    (cwd / entry.get("filename")).write_bytes(data)
            elif cmd[-1] == "read_lun4.xml":
                for entry, data in zip(ET.parse(cwd / cmd[-1]).getroot(), (gpt4.read_bytes(), gpt4_bak.read_bytes())):
                    (cwd / entry.get("filename")).write_bytes(data)
            elif "write" not in cmd:
                self.assertEqual(cmd[-6:], ["read", "4/113318+24576", "boot_a.img",
                                            "read", "4/213318+24576", "boot_b.img"])
                for slot, args in commands.items():
                    with (cwd / f"boot_{slot}.img").open("wb") as stream:
                        if args is not None:
                            stream.write(boot)
                            stream.seek(44)
                            stream.write(args)
                        stream.truncate(BOOT_PARTITION_BYTES)
                events.append("scan")
            elif "-n" in cmd:
                events.append("dry")
            else:
                self.assertEqual(events[-3:], ["verify", "dry", "scan"])
                targets = []
                for i in range(cmd.index("write"), len(cmd), 6):
                    _, address, name, _, _, readback = cmd[i:i+6]
                    targets.append((address, name))
                    shutil.copyfile(cwd / name, cwd / readback)
                    if name.startswith("boot"):
                        with (cwd / name).open("rb") as image:
                            self.assertTrue(all(block == bytes(len(block)) for block in iter(lambda: image.read(1 << 20), b"")))
                    if corrupt:
                        (cwd / readback).write_bytes(b"bad")
                writes.append(targets)
                if any(name == "gpt_main4_unbootable.bin" for _, name in targets):
                    p4 = (cwd / "gpt_main4_unbootable.bin").read_bytes()
                    b4 = (cwd / "gpt_backup4_unbootable.bin").read_bytes()
                    info4 = gpt.validate_lun4_backup_gpt(p4, b4)
                    st4 = gpt.boot_slot_status(info4["entries"])
                    cleared = next(name[5] for _, name in targets if name.startswith("boot_"))
                    self.assertTrue(st4[f"boot_{cleared}"]["unbootable"])
                    self.assertFalse(st4[f"boot_{cleared}"]["active"])
                    self.assertFalse(st4[f"boot_{cleared}"]["successful"])
                if any(name == "gpt_main0.bin" for _, name in targets):
                    main = (cwd / "gpt_main0.bin").read_bytes()
                    tail = (cwd / "gpt_backup0.bin").read_bytes()
                    info = gpt.inspect_lun0_gpt(main)
                    gpt.validate_backup_gpt(main, tail, info)
                    self.assertEqual(info["partitions"], parts[:18])
                    self.assertEqual(main[8192:8192 + 18 * 128], source[0][8192:8192 + 18 * 128])

        with mock.patch.object(gui.JobRecord, "run_subproc", qdl):
            def scan():
                result = self._run_job_to_completion("preview_clean_slot", cfg)
                self.assertEqual(result["status"], "done", result)
                return result

            preview = scan()
            self.assertEqual(events, ["scan"])
            self.assertEqual(preview["slot_scan"]["extras"][-1]["candidate"], "b")
            request = dict(cfg, preview_id=preview["job_id"], target_slot="b", confirm_flash=True, confirm_erase=True)
            for changed in (dict(target_slot="a"), dict(confirm_erase=False), dict(partition_numbers=[19]),
                            dict(partition_numbers=[16], confirm_root=True),
                            dict(partition_numbers=[17], confirm_root=True)):
                denied = self._run_job_to_completion("clean_slot", request | changed)
                self.assertEqual(denied["status"], "error", denied)
            # Legacy root_number parameter is removed and must not trigger partition deletion.
            legacy_ignored = self._run_job_to_completion(
                "clean_slot", dict(cfg, preview_id=preview["job_id"], confirm_flash=True, confirm_erase=True,
                                   confirm_root=True, root_number=19),
            )
            self.assertEqual(legacy_ignored["status"], "error", legacy_ignored)
            commands["a"] = b"root=PARTLABEL=custom_system"
            stale = self._run_job_to_completion("clean_slot", request)
            self.assertIn("已变化", stale["error"])
            self.assertFalse(writes)
            self.assertIsNone(scan()["slot_scan"]["extras"][-1]["candidate"])
            commands["a"] = b""
            # Bootable inactive slot B must update LUN4 BackupGPT4 + PrimaryGPT4 to unbootable BEFORE zeroing boot_b.
            result = self._run_job_to_completion("clean_slot", request)
            self.assertEqual(result["status"], "done", result)
            self.assertIn("标记为不可启动", result["summary"])
            self.assertEqual(writes[-1], [
                ("4/999996", "gpt_backup4_unbootable.bin"),
                ("4/0", "gpt_main4_unbootable.bin"),
                ("4/213318", "boot_b.img"),
            ])
            result = self._run_job_to_completion("clean_slot", dict(request, partition_numbers=[19], confirm_root=True))
            self.assertEqual(result["status"], "done", result)
            self.assertIn("未分配空闲区", result["summary"])
            self.assertNotIn("空间已释放", result["summary"])
            tail = carved["layout"]["backup_gpt_start_lba"]
            self.assertEqual(writes[-1], [
                ("4/999996", "gpt_backup4_unbootable.bin"),
                ("4/0", "gpt_main4_unbootable.bin"),
                ("4/213318", "boot_b.img"),
                (f"0/{tail}", "gpt_backup0.bin"),
                ("0/0", "gpt_main0.bin"),
            ])
            self.assertEqual((Path(preview["out_dir"]) / "gpt_main0.bin").read_bytes(), source[0])
            # Already-unbootable inactive slot B skips rewriting LUN4 GPT and only zeroes boot_b.
            make_gpt4(gpt4, "a", inactive_flags=0x80, backup_path=gpt4_bak)
            already_unbootable = scan()
            res_unb = self._run_job_to_completion("clean_slot", dict(request, preview_id=already_unbootable["job_id"]))
            self.assertEqual(res_unb["status"], "done", res_unb)
            self.assertEqual(writes[-1], [("4/213318", "boot_b.img")])

            make_gpt4(gpt4, "ambiguous", backup_path=gpt4_bak)
            self.assertTrue(all(s["blocked"] for s in scan()["slot_scan"]["slots"]))
            make_gpt4(gpt4, "b", backup_path=gpt4_bak)
            commands["a"] = None
            self.assertEqual(scan()["slot_scan"]["slots"][0]["label"], "空槽")
            commands["a"] = b"root=PARTUUID=" + parts[18]["unique_guid"].encode()
            commands["b"] = b""
            inverse = scan()
            self.assertEqual(inverse["slot_scan"]["extras"][-1]["candidate"], "a")
            corrupt = True
            failed = self._run_job_to_completion("clean_slot", dict(request, target_slot="a", preview_id=inverse["job_id"]))
            self.assertIn("回读 SHA-256", failed["error"])
            self.assertEqual(writes[-1], [
                ("4/999996", "gpt_backup4_unbootable.bin"),
                ("4/0", "gpt_main4_unbootable.bin"),
                ("4/113318", "boot_a.img"),
            ])

    def test_triple_boot_cleanup_without_erasing_a_slot(self):
        import shutil
        import subprocess
        import xml.etree.ElementTree as ET
        from unittest import mock
        import elden_gpt_carve as gpt
        from elden_boot_image import BOOT_PARTITION_BYTES
        from elden_wizard import slot_cleanup
        from multiboot.boot_hook_elden import build_multiboot_boot_a
        from multiboot.gpt_planner import carve_multiboot_gpt, MultiBootSizing
        from _gpt_fixtures import (
            make_gpt4, make_synthetic_android_v4_boot, make_synthetic_bootshim,
            make_synthetic_stage0, make_synthetic_stock_lun0_gpt,
        )

        disk = carve_multiboot_gpt(
            make_synthetic_stock_lun0_gpt(), ["android", "linux", "macos"],
            sizing=MultiBootSizing(linux_gib=96, linux_split_data=True, shared_gib=16),
        )
        device = self.work_dir / "mock-device"
        device.mkdir()
        (device / "gpt_main0.bin").write_bytes(disk["primary_blob"])
        (device / "gpt_backup0.bin").write_bytes(disk["backup_blob"])
        make_gpt4(device / "gpt_main4.bin", "a", backup_path=device / "gpt_backup4.bin")
        android = device / "android.img"
        android.write_bytes(make_synthetic_android_v4_boot()[0])
        build_multiboot_boot_a(
            stage0_bytes=make_synthetic_stage0(), bootshim_uefi_bytes=make_synthetic_bootshim(),
            out_path=device / "boot_a.img", android_boot_path=android, unsigned_avb=True,
        )
        with (device / "boot_b.img").open("wb") as stream:
            stream.truncate(BOOT_PARTITION_BYTES)
        loader = self.work_dir / "prog_firehose_ddr.elf"
        loader.write_bytes(make_loader())
        cfg = {"firehose_path": str(loader)}
        original = gpt.inspect_lun0_gpt(disk["primary_blob"])["partitions"]
        writes = []

        def read_device(folder, firehose, qdl, run):
            for path in device.glob("*"):
                shutil.copyfile(path, folder / path.name)

        def qdl(job, cmd, *, cwd=None):
            if cmd[0] == sys.executable:
                self.assertNotIn("--allow-boot-a", cmd)
                xml = Path(cmd[cmd.index("--xml") + 1])
                self.assertEqual([p.get("label") for p in ET.parse(xml).getroot()], ["BackupGPT", "PrimaryGPT"])
                subprocess.run(cmd, check=True, capture_output=True)
                return
            self.assertIn("-R", cmd)
            if "-n" in cmd:
                return
            self.assertEqual(cmd.count("write"), 2)
            for i in range(cmd.index("write"), len(cmd), 6):
                _, address, name, _, _, readback = cmd[i:i + 6]
                self.assertTrue(address.startswith("0/"))
                shutil.copyfile(cwd / name, cwd / readback)
            main = (cwd / "gpt_main0.bin").read_bytes()
            info = gpt.inspect_lun0_gpt(main)
            gpt.validate_backup_gpt(main, (cwd / "gpt_backup0.bin").read_bytes(), info)
            gpt.installed_partitions(info)
            writes.append(info["partitions"])

        with mock.patch.object(slot_cleanup, "read_device", read_device), mock.patch.object(gui.JobRecord, "run_subproc", qdl):
            preview = self._run_job_to_completion("preview_clean_slot", cfg)
            self.assertEqual(preview["status"], "done", preview)
            scan = preview["slot_scan"]
            self.assertIn("多系统", scan["slots"][0]["label"])
            self.assertTrue(all(s["blocked"] for s in scan["slots"]))
            extras_by_name = {p["name"]: p for p in scan["extras"]}
            self.assertTrue(extras_by_name["macos"]["blocked"])
            parts = {p["name"]: p["number"] for p in scan["extras"]}
            request = dict(cfg, preview_id=preview["job_id"], confirm_flash=True, confirm_erase=True, confirm_root=True)
            root = parts["linux_rootfs"]
            for selection in ([], [root, parts["shared_data"]], [parts["macos_esp"]], [parts["macos"]], [root, 16]):
                result = self._run_job_to_completion("clean_slot", dict(request, partition_numbers=selection))
                self.assertEqual(result["status"], "error", result)
            self.assertFalse(writes)
            for selection in ([root], [root, parts["linux_data"]]):
                result = self._run_job_to_completion("clean_slot", dict(request, partition_numbers=selection))
                self.assertEqual(result["status"], "done", result)
                self.assertEqual(writes[-1], [p for p in original if p["number"] not in selection])

    def test_slot_cleanup_protects_macos_detects_dtb_bootargs_and_fails_fast_on_overlap(self):
        import gzip
        import struct
        import xml.etree.ElementTree as ET
        import elden_gpt_carve as gpt
        from elden_boot_image import BOOT_PARTITION_BYTES
        from elden_wizard import slot_cleanup
        from multiboot.boot_hook_elden import build_multiboot_boot_a
        from multiboot.gpt_planner import MultiBootSizing, carve_multiboot_gpt
        from _gpt_fixtures import (
            make_gpt4, make_synthetic_android_v4_boot, make_synthetic_bootshim,
            make_synthetic_stage0, make_synthetic_stock_lun0_gpt, overlapping_pair,
        )

        def make_fdt(bootargs: str) -> bytes:
            strings = b"bootargs\x00"
            val = bootargs.encode("ascii") + b"\x00"
            val_pad = val + b"\x00" * ((4 - len(val) % 4) % 4)
            dt_struct = (
                struct.pack(">I", 1) + b"\x00\x00\x00\x00"
                + struct.pack(">I", 1) + b"chosen\x00\x00"
                + struct.pack(">III", 3, len(val), 0) + val_pad
                + struct.pack(">I", 2)
                + struct.pack(">I", 2)
                + struct.pack(">I", 9)
            )
            off_rsv = 40
            rsv = b"\x00" * 16
            off_struct = off_rsv + len(rsv)
            off_strings = off_struct + len(dt_struct)
            total = off_strings + len(strings)
            hdr = struct.pack(">10I", 0xD00DFEED, total, off_struct, off_strings, off_rsv,
                              17, 16, 0, len(strings), len(dt_struct))
            return hdr + rsv + dt_struct + strings

        # 1. Single-OS macOS boot MUST protect macos APFS partition; stock_android with esp+nvram MUST also protect macos.
        carved = gpt.carve_lun0_gpt(make_synthetic_stock_lun0_gpt(), userdata_gib=64)
        folder = self.work_dir / "single-macos"
        folder.mkdir()
        (folder / "gpt_main0.bin").write_bytes(carved["primary_blob"])
        (folder / "gpt_backup0.bin").write_bytes(carved["backup_blob"])
        make_gpt4(folder / "gpt_main4.bin", "a", backup_path=folder / "gpt_backup4.bin")
        build_multiboot_boot_a(
            stage0_bytes=make_synthetic_stage0(), bootshim_uefi_bytes=make_synthetic_bootshim(),
            out_path=folder / "boot_a.img", android_boot_path=None, unsigned_avb=True,
        )
        with (folder / "boot_b.img").open("wb") as stream:
            stream.truncate(BOOT_PARTITION_BYTES)
        scan_single = slot_cleanup.inspect_backup(folder)
        mac_single = next(p for p in scan_single["extras"] if p["name"] == "macos")
        self.assertIn("单系统 macOS", mac_single["blocked"])

        # Stock Android with macos_esp + macos_nvram present must still block standalone macos deletion (no 18-part lock).
        stock_boot, _ = make_synthetic_android_v4_boot()
        with (folder / "boot_a.img").open("wb") as stream:
            stream.write(stock_boot)
            stream.truncate(BOOT_PARTITION_BYTES)
        scan_stock = slot_cleanup.inspect_backup(folder)
        mac_stock = next(p for p in scan_stock["extras"] if p["name"] == "macos")
        self.assertIn("macos_esp", mac_stock["blocked"])

        # 2. Appended DTB /chosen/bootargs (after gzipped kernel) & verified #BOOTCONFIG protect active Linux root.
        tri = carve_multiboot_gpt(
            make_synthetic_stock_lun0_gpt(), ["android", "linux", "macos"],
            sizing=MultiBootSizing(linux_gib=96),
        )
        dtb_dir = self.work_dir / "dtb-linux"
        dtb_dir.mkdir()
        (dtb_dir / "gpt_main0.bin").write_bytes(tri["primary_blob"])
        (dtb_dir / "gpt_backup0.bin").write_bytes(tri["backup_blob"])
        make_gpt4(dtb_dir / "gpt_main4.bin", "a", backup_path=dtb_dir / "gpt_backup4.bin")
        fdt_blob = make_fdt("console=ttyMSM0 root=PARTLABEL=linux_rootfs rw")
        gz_kernel = gzip.compress(b"FAKE_LINUX_IMAGE" * 64)
        kernel_with_dtb = gz_kernel + b"\x00" * ((4 - len(gz_kernel) % 4) % 4) + fdt_blob
        hdr = bytearray(4096)
        struct.pack_into("<8sIIII16sI", hdr, 0, b"ANDROID!", len(kernel_with_dtb), 0, 0, 1584, b"\x00" * 16, 4)
        with (dtb_dir / "boot_a.img").open("wb") as stream:
            stream.write(hdr + kernel_with_dtb)
            stream.truncate(BOOT_PARTITION_BYTES)
        # Put bootconfig trailer on boot_b pointing to linux_rootfs as well to verify bootconfig parsing too.
        bc_payload = b'kernel.root = "PARTLABEL=linux_rootfs"\n'
        bc_trailer = struct.pack("<II", len(bc_payload), sum(bc_payload) & 0xFFFFFFFF) + b"#BOOTCONFIG\n"
        ramdisk = b"INITRD" + bc_payload + bc_trailer
        hdr_b = bytearray(4096)
        struct.pack_into("<8sIIII16sI", hdr_b, 0, b"ANDROID!", 16, len(ramdisk), 0, 1584, b"\x00" * 16, 4)
        with (dtb_dir / "boot_b.img").open("wb") as stream:
            stream.write(hdr_b + b"K" * 16 + b"\x00" * (4096 - 16) + ramdisk)
            stream.truncate(BOOT_PARTITION_BYTES)
        scan_dtb = slot_cleanup.inspect_backup(dtb_dir)
        linux_entry = next(p for p in scan_dtb["extras"] if p["name"] == "linux_rootfs")
        self.assertEqual(linux_entry["blocked"], "两槽共用")
        # Clear boot_b -> now only active slot A (via appended DTB) owns linux_rootfs -> still protected as 当前槽使用!
        with (dtb_dir / "boot_b.img").open("wb") as stream:
            stream.truncate(BOOT_PARTITION_BYTES)
        scan_dtb_a = slot_cleanup.inspect_backup(dtb_dir)
        linux_entry_a = next(p for p in scan_dtb_a["extras"] if p["name"] == "linux_rootfs")
        self.assertEqual(linux_entry_a["blocked"], "当前槽使用")

        # 3. Overlapping LUN0 GPT must fail fast right after read_lun0.xml without reading LUN4 or 192 MiB boot images.
        ov_main, ov_tail = overlapping_pair(carved)
        ov_dir = self.work_dir / "overlap-fast-fail"
        ov_dir.mkdir()
        loader = self.work_dir / "prog_firehose_ddr.elf"
        loader.write_bytes(make_loader())
        calls = []

        def fake_run(cmd, *, cwd=None):
            calls.append(cmd)
            if cmd[-1] == "read_lun0.xml":
                for entry, data in zip(ET.parse(cwd / cmd[-1]).getroot(), (ov_main, ov_tail)):
                    (cwd / entry.get("filename")).write_bytes(data)

        with self.assertRaisesRegex(gpt.PartitionOverlap, "清理脏分区表"):
            slot_cleanup.read_device(ov_dir, loader, "qdl", fake_run)
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][-1], "read_lun0.xml")

    def test_clean_gpt_preview_confirmation_and_verified_metadata_only(self):
        import shutil
        import struct
        import subprocess
        import xml.etree.ElementTree as ET
        from unittest import mock
        import elden_gpt_carve as gpt
        from _gpt_fixtures import make_synthetic_stock_lun0_gpt, overlapping_pair

        stock = make_synthetic_stock_lun0_gpt()
        carved = gpt.carve_lun0_gpt(stock, userdata_gib=64)
        source = overlapping_pair(carved, edit=lambda buf: struct.pack_into(
            "<72s", buf, 18 * 128 + 56, "other".encode("utf-16-le")))
        loader = self.work_dir / "prog_firehose_ddr.elf"
        loader.write_bytes(make_loader())
        cfg = {"firehose_path": str(loader)}
        live = source
        events = []
        bad_readback = False

        def qdl(job, cmd, *, cwd=None, dry_run=False):
            self.assertFalse(dry_run)
            if cmd[0] == sys.executable:
                self.assertIn("--custom-gpt", cmd)
                self.assertNotIn("--allow-boot-a", cmd)
                xml = Path(cmd[cmd.index("--xml") + 1])
                self.assertEqual([p.get("label") for p in ET.parse(xml).getroot()], ["BackupGPT", "PrimaryGPT"])
                subprocess.run(cmd, check=True, capture_output=True)
                events.append("verify")
                return
            self.assertIn("-R", cmd)
            if cmd[-1] == "read_lun0.xml":
                items = ET.parse(cwd / cmd[-1]).getroot()
                self.assertEqual([(i.tag, i.get("physical_partition_number"), i.get("start_sector"),
                                   i.get("num_partition_sectors")) for i in items],
                                 [("read", "0", "0", "6"), ("read", "0", "NUM_DISK_SECTORS-5.", "5")])
                for item, blob in zip(items, live):
                    (cwd / item.get("filename")).write_bytes(blob)
                events.append("read")
                return
            tail_lba = carved["layout"]["backup_gpt_start_lba"]
            self.assertEqual(cmd[cmd.index("write"):], [
                "write", f"0/{tail_lba}", "gpt_backup0.bin", "read", f"0/{tail_lba}+5", "readback_gpt_backup0.bin",
                "write", "0/0", "gpt_main0.bin", "read", "0/0+6", "readback_gpt_main0.bin",
            ])
            self.assertEqual((cwd / "gpt_main0.bin").read_bytes(), stock)
            gpt.validate_backup_gpt(stock, (cwd / "gpt_backup0.bin").read_bytes(), gpt.inspect_lun0_gpt(stock))
            if "-n" in cmd:
                events.append("dry")
            else:
                self.assertEqual(events[-3:], ["verify", "dry", "read"])
                events.append("write")
            for name in ("gpt_main0.bin", "gpt_backup0.bin"):
                path = cwd / ("readback_" + name)
                self.assertFalse(path.exists())
                shutil.copyfile(cwd / name, path)
            if bad_readback and "-n" not in cmd:
                (cwd / "readback_gpt_main0.bin").write_bytes(b"bad")

        with mock.patch.object(gui.JobRecord, "run_subproc", qdl):
            preview = self._run_job_to_completion("preview_clean_gpt", cfg)
            self.assertEqual(preview["status"], "done", preview)
            self.assertEqual(events, ["read"])
            folder = Path(preview["out_dir"])
            self.assertEqual((folder / "gpt_main0.bin").read_bytes(), source[0])
            self.assertEqual((folder / "gpt_backup0.bin").read_bytes(), source[1])
            self.assertFalse((folder / "prog_firehose_staged.elf").exists())
            request = dict(cfg, preview_id=preview["job_id"], confirm_flash=True)
            denied = self._run_job_to_completion("clean_gpt", request)
            self.assertIn("确认清空", denied["error"])
            self.assertEqual(events, ["read"])
            request["confirm_erase"] = True
            live = (carved["primary_blob"], carved["backup_blob"])
            stale = self._run_job_to_completion("clean_gpt", request)
            self.assertIn("确认页不符", stale["error"])
            self.assertNotIn("write", events)
            live = source
            bad_readback = True
            failed = self._run_job_to_completion("clean_gpt", request)
            self.assertIn("回读 SHA-256", failed["error"])
            bad_readback = False
            result = self._run_job_to_completion("clean_gpt", request)
            self.assertEqual(result["status"], "done", result)
            self.assertEqual(events[-4:], ["verify", "dry", "read", "write"])
            self.assertEqual((folder / "gpt_main0.bin").read_bytes(), source[0])
            self.assertEqual((folder / "gpt_backup0.bin").read_bytes(), source[1])
            self.assertEqual(self.ctrl.state.gpt_main0, "")
            (folder / "gpt_backup0.bin").write_bytes(bytes(len(source[1])))
            result = self._run_job_to_completion("clean_gpt", request)
            self.assertIn("备份已变化", result["error"])
            live = (source[0], bytes(len(source[1])))
            result = self._run_job_to_completion("preview_clean_gpt", cfg)
            self.assertIn("Backup GPT", result["error"])
            self.assertEqual(events.count("write"), 2)

    def test_pitfall151_reset_boot_guard_preview_confirmation_and_nvram_only(self):
        import shutil
        import subprocess
        import xml.etree.ElementTree as ET
        from unittest import mock
        import elden_gpt_carve as gpt
        import elden_restore
        from _gpt_fixtures import make_synthetic_stock_lun0_gpt

        # Test on a carved dual-boot GPT (works across 256/512/1TB and custom layouts)
        stock = make_synthetic_stock_lun0_gpt()
        carved = gpt.carve_lun0_gpt(stock, userdata_gib=64)
        source = (carved["primary_blob"], carved["backup_blob"])
        nvram_start = carved["layout"]["macos_nvram"]["start_sector"]
        self.assertEqual(carved["layout"]["macos_nvram"]["num_sectors"], 2048)

        # Negative counterexamples: stock GPT without macos_nvram must be rejected
        stock_primary, stock_backup = gpt.clean_stock_gpt_pair(carved["primary_blob"], carved["backup_blob"])
        with self.assertRaisesRegex(ValueError, "macos_nvram"):
            elden_restore.inspect_nvram_for_boot_guard_reset(stock_primary, stock_backup)

        loader = self.work_dir / "prog_firehose_ddr.elf"
        loader.write_bytes(make_loader())
        cfg = {"firehose_path": str(loader)}
        live = source
        nvram_head = b"\x42" * 64 + bytes(8192 - 64)
        events = []
        bad_readback = False

        def qdl(job, cmd, *, cwd=None, dry_run=False):
            self.assertFalse(dry_run)
            if cmd[0] == sys.executable:
                self.assertIn("--custom-gpt", cmd)
                self.assertNotIn("--allow-boot-a", cmd)
                xml = Path(cmd[cmd.index("--xml") + 1])
                progs = list(ET.parse(xml).getroot())
                self.assertEqual([p.get("label") for p in progs], ["macos_nvram"])
                self.assertEqual(progs[0].get("start_sector"), str(nvram_start))
                self.assertEqual(progs[0].get("num_partition_sectors"), "2048")
                subprocess.run(cmd, check=True, capture_output=True)
                events.append("verify")
                return
            if cmd[-1] == "read_lun0.xml":
                self.assertIn("-R", cmd)
                items = ET.parse(cwd / cmd[-1]).getroot()
                for item, blob in zip(items, live):
                    (cwd / item.get("filename")).write_bytes(blob)
                events.append("read_gpt")
                return
            if "read" in cmd and "write" not in cmd:
                self.assertIn("-R", cmd)
                self.assertEqual(cmd[cmd.index("read"):], ["read", f"0/{nvram_start}+2", "macos_nvram_head.bin"])
                (cwd / "macos_nvram_head.bin").write_bytes(nvram_head)
                events.append("read_nvram")
                return
            # Final write MUST NOT pass -R (auto-reboots straight into UniXNU -> macOS)
            self.assertNotIn("-R", cmd)
            self.assertEqual(cmd[cmd.index("write"):], [
                "write", f"0/{nvram_start}", "macos_nvram.img",
                "read", f"0/{nvram_start}+2048", "readback_macos_nvram.img",
            ])
            nvram_bytes = (cwd / "macos_nvram.img").read_bytes()
            self.assertEqual(len(nvram_bytes), 8 * 1024 * 1024)
            self.assertEqual(nvram_bytes, bytes(8 * 1024 * 1024))
            if "-n" in cmd:
                events.append("dry")
            else:
                self.assertEqual(events[-3:], ["verify", "dry", "read_gpt"])
                events.append("write")
            rb = cwd / "readback_macos_nvram.img"
            self.assertFalse(rb.exists())
            shutil.copyfile(cwd / "macos_nvram.img", rb)
            if bad_readback and "-n" not in cmd:
                rb.write_bytes(b"corrupt")

        with mock.patch.object(gui.JobRecord, "run_subproc", qdl):
            preview = self._run_job_to_completion("preview_reset_boot_guard", cfg)
            self.assertEqual(preview["status"], "done", preview)
            self.assertEqual(events, ["read_gpt", "read_nvram"])
            self.assertIn("检测到启动保护状态记录", preview["summary"])
            folder = Path(preview["out_dir"])
            self.assertEqual((folder / "macos_nvram_head.bin").read_bytes(), nvram_head)
            self.assertFalse((folder / "prog_firehose_staged.elf").exists())

            # Missing confirm_flash must be refused
            denied = self._run_job_to_completion("reset_boot_guard", dict(cfg, preview_id=preview["job_id"]))
            self.assertEqual(denied["status"], "error")
            self.assertNotIn("write", events)

            # Live GPT drift between preview and flash must be refused
            carved_other = gpt.carve_lun0_gpt(stock, userdata_gib=96)
            live = (carved_other["primary_blob"], carved_other["backup_blob"])
            request = dict(cfg, preview_id=preview["job_id"], confirm_flash=True)
            stale = self._run_job_to_completion("reset_boot_guard", request)
            self.assertIn("确认页不符", stale["error"])
            self.assertNotIn("write", events)

            # Bad SHA-256 readback must fail
            live = source
            bad_readback = True
            failed = self._run_job_to_completion("reset_boot_guard", request)
            self.assertIn("回读 SHA-256", failed["error"])

            # Happy path: exact 8 MiB zero write + SHA-256 readback + auto-reboot
            bad_readback = False
            ok = self._run_job_to_completion("reset_boot_guard", request)
            self.assertEqual(ok["status"], "done", ok)
            self.assertEqual(events[-4:], ["verify", "dry", "read_gpt", "write"])
            self.assertIn("自动重启", ok["summary"])

            # Tampered backup GPT between preview and flash must be refused
            (folder / "gpt_backup0.bin").write_bytes(bytes(len(source[1])))
            tampered = self._run_job_to_completion("reset_boot_guard", request)
            self.assertIn("备份已变化", tampered["error"])

    def test_repair_shared_data_preview_confirmation_and_gpt_only(self):
        import shutil
        import subprocess
        import xml.etree.ElementTree as ET
        from unittest import mock
        import elden_gpt_carve as gpt
        from elden_wizard import slot_cleanup
        from multiboot.gpt_planner import MultiBootSizing, carve_multiboot_gpt
        from _gpt_fixtures import make_gpt4, make_synthetic_stock_lun0_gpt

        stock = make_synthetic_stock_lun0_gpt()
        # 1. Normal 19-partition carved GPT (no shared_data / no 0700) must be politely rejected
        carved_19 = gpt.carve_lun0_gpt(stock, userdata_gib=64)
        clean_pair = (carved_19["primary_blob"], carved_19["backup_blob"])

        # 2. Construct a dual-boot GPT with legacy 0700 (GUID_MS_BASIC_DATA) shared_data
        mb = carve_multiboot_gpt(
            stock,
            ("android", "macos"),
            sizing=MultiBootSizing(android_gib=64, shared_gib=16),
        )
        info_mb = gpt.inspect_lun0_gpt(mb["primary_blob"])
        shared_part = next(p for p in info_mb["partitions"] if p["name"] == "shared_data")
        offset = (shared_part["number"] - 1) * gpt.GPT_ENTRY_SIZE
        ent_size = info_mb["num_entries"] * gpt.GPT_ENTRY_SIZE

        legacy_pri = bytearray(mb["primary_blob"])
        legacy_pri[2 * gpt.SECTOR_SIZE + offset : 2 * gpt.SECTOR_SIZE + offset + 16] = gpt.GUID_MS_BASIC_DATA.bytes_le
        gpt._refresh_gpt_crc(legacy_pri, 2 * gpt.SECTOR_SIZE, gpt.SECTOR_SIZE, ent_size)

        legacy_bak = bytearray(mb["backup_blob"])
        legacy_bak[offset : offset + 16] = gpt.GUID_MS_BASIC_DATA.bytes_le
        gpt._refresh_gpt_crc(legacy_bak, 0, gpt.BACKUP_GPT_BYTES - gpt.SECTOR_SIZE, ent_size)
        legacy_pair = (bytes(legacy_pri), bytes(legacy_bak))

        # Sanity: legacy pair is detected as legacy_shared_data and rejected by strict installed_partitions()
        with self.assertRaisesRegex(ValueError, "shared_data"):
            gpt.installed_partitions(gpt.inspect_lun0_gpt(legacy_pair[0]))

        loader = self.work_dir / "prog_firehose_ddr.elf"
        loader.write_bytes(make_loader())
        cfg = {"firehose_path": str(loader)}
        live = clean_pair
        events: list[str] = []
        written_blobs: dict[str, bytes] = {}

        def qdl(job, cmd, *, cwd=None, dry_run=False):
            self.assertFalse(dry_run)
            if cmd[0] == sys.executable:
                self.assertIn("--custom-gpt", cmd)
                self.assertNotIn("--allow-boot-a", cmd)
                xml = Path(cmd[cmd.index("--xml") + 1])
                progs = list(ET.parse(xml).getroot())
                self.assertEqual([p.get("label") for p in progs], ["BackupGPT", "PrimaryGPT"])
                subprocess.run(cmd, check=True, capture_output=True)
                events.append("verify")
                return
            if cmd[-1] == "read_lun0.xml":
                self.assertIn("-R", cmd)
                items = ET.parse(cwd / cmd[-1]).getroot()
                for item, blob in zip(items, live):
                    (cwd / item.get("filename")).write_bytes(blob)
                events.append("read_gpt")
                return
            # Final write MUST NOT pass -R so the tablet auto-reboots after readback!
            self.assertNotIn("-R", cmd)
            if "-n" in cmd:
                events.append("dry")
            else:
                self.assertEqual(events[-3:], ["verify", "dry", "read_gpt"])
                events.append("write")
                written_blobs["primary"] = (cwd / "gpt_main0.bin").read_bytes()
                written_blobs["backup"] = (cwd / "gpt_backup0.bin").read_bytes()
            for fname in ("gpt_backup0.bin", "gpt_main0.bin"):
                rb = cwd / f"readback_{fname}"
                self.assertFalse(rb.exists())
                shutil.copyfile(cwd / fname, rb)

        with mock.patch.object(gui.JobRecord, "run_subproc", qdl):
            # Case 1: Normal 19-partition layout without 0700 -> refused cleanly
            rejected = self._run_job_to_completion("preview_repair_shared_data", cfg)
            self.assertEqual(rejected["status"], "error")
            self.assertIn("未发现旧版 shared_data 类型冲突", rejected["error"])
            self.assertNotIn("write", events)

            # Case 2: Legacy 0700 shared_data -> preview succeeds
            live = legacy_pair
            preview = self._run_job_to_completion("preview_repair_shared_data", cfg)
            self.assertEqual(preview["status"], "done", preview)
            self.assertIn("shared_data", preview["summary"])

            # Missing confirm_flash must be refused
            denied = self._run_job_to_completion("repair_shared_data", dict(cfg, preview_id=preview["job_id"]))
            self.assertEqual(denied["status"], "error")
            self.assertNotIn("write", events)

            # Case 3: Live GPT drift between preview and write must be blocked
            live = clean_pair
            request = dict(cfg, preview_id=preview["job_id"], confirm_flash=True)
            stale = self._run_job_to_completion("repair_shared_data", request)
            self.assertEqual(stale["status"], "error")
            self.assertIn("确认页不符", stale["error"])
            self.assertNotIn("write", events)

            # Case 4: Happy path -> only BackupGPT+PrimaryGPT written, sda1..sda15 & macos/userdata byte-identical, auto-reboot
            live = legacy_pair
            ok = self._run_job_to_completion("repair_shared_data", request)
            self.assertEqual(ok["status"], "done", ok)
            self.assertEqual(events[-4:], ["verify", "dry", "read_gpt", "write"])
            self.assertIn("自动重启", ok["summary"])

        repaired_pri = written_blobs["primary"]
        repaired_bak = written_blobs["backup"]
        self.assertEqual(len(repaired_pri), gpt.PRIMARY_GPT_BYTES)
        self.assertEqual(len(repaired_bak), gpt.BACKUP_GPT_BYTES)
        # sda1..sda15 verbatim byte-identical
        prot_slice = slice(2 * gpt.SECTOR_SIZE, 2 * gpt.SECTOR_SIZE + 15 * gpt.GPT_ENTRY_SIZE)
        self.assertEqual(repaired_pri[prot_slice], legacy_pair[0][prot_slice])
        old_parts = {p["name"]: p for p in gpt.inspect_lun0_gpt(legacy_pair[0])["partitions"]}
        new_info = gpt.inspect_lun0_gpt(repaired_pri)
        gpt.validate_backup_gpt(repaired_pri, repaired_bak, new_info)
        new_parts = gpt.installed_partitions(new_info)
        for keep_name in ("userdata", "macos_esp", "macos_nvram", "macos"):
            self.assertEqual(new_parts[keep_name]["first_lba"], old_parts[keep_name]["first_lba"])
            self.assertEqual(new_parts[keep_name]["last_lba"], old_parts[keep_name]["last_lba"])
            self.assertEqual(new_parts[keep_name]["type_guid"], old_parts[keep_name]["type_guid"])
        self.assertEqual(new_parts["shared_data"]["first_lba"], old_parts["shared_data"]["first_lba"])
        self.assertEqual(new_parts["shared_data"]["last_lba"], old_parts["shared_data"]["last_lba"])
        self.assertEqual(new_parts["shared_data"]["type_guid"], str(gpt.GUID_LINUX_FS))

        # Case 5: slot_cleanup messaging disambiguation for legacy 0700 shared_data & non-successful active slot
        import struct
        from _gpt_fixtures import make_lun4_backup_from_primary

        scan_dir = self.work_dir / "slot-scan-legacy"
        scan_dir.mkdir()
        (scan_dir / "gpt_main0.bin").write_bytes(legacy_pair[0])
        (scan_dir / "gpt_backup0.bin").write_bytes(legacy_pair[1])
        make_gpt4(scan_dir / "gpt_main4.bin", "a", backup_path=scan_dir / "gpt_backup4.bin")
        # Clear active slot A's successful bit (0x7F -> 0x3F) while keeping active=True, unbootable=False
        g4_buf = bytearray((scan_dir / "gpt_main4.bin").read_bytes())
        struct.pack_into("<Q", g4_buf, 2 * gpt.SECTOR_SIZE + 48, 0x3F << 48)
        gpt._refresh_gpt_crc(g4_buf, 2 * gpt.SECTOR_SIZE, gpt.SECTOR_SIZE, 128 * gpt.GPT_ENTRY_SIZE)
        (scan_dir / "gpt_main4.bin").write_bytes(bytes(g4_buf))
        (scan_dir / "gpt_backup4.bin").write_bytes(make_lun4_backup_from_primary(bytes(g4_buf)))
        for s in ("a", "b"):
            with (scan_dir / f"boot_{s}.img").open("wb") as f:
                f.write(b"ANDROID!" + b"\x00" * 4088)
                f.truncate(96 << 20)
        scan = slot_cleanup.inspect_backup(scan_dir)
        shared_extra = next(p for p in scan["extras"] if p["name"] == "shared_data")
        self.assertIn("旧版 0700 共享分区", shared_extra["blocked"])
        self.assertIn("修复旧版共享盘", shared_extra["blocked"])
        slot_b = next(s for s in scan["slots"] if s["slot"] == "b")
        self.assertIn("尚未记录安卓启动成功", slot_b["blocked"])

        # Case 6: Frontend HTML renders repair_shared_data entry, AI diagnostic copy buttons, and Recovery guide
        html = gui.render_gui_html(session_token="tok-test", release_tag="v1.0.6-elden")
        self.assertIn('data-mode="repair_shared_data"', html)
        self.assertIn('data-mode="upgrade_stage0"', html)
        self.assertIn("stage0-upgrade-guide", html)
        self.assertIn("btn-sidebar-ai-report", html)
        self.assertIn("btn-tool-ai-report", html)
        self.assertIn("boot-switch next fastboot", html)

    def test_upgrade_stage0_preview_confirmation_and_boot_only(self):
        import io
        import shutil
        import subprocess
        import tarfile
        import xml.etree.ElementTree as ET
        from unittest import mock
        from elden_wizard import releases
        from multiboot.boot_hook_elden import (
            STAGE0_META_FLAG_BC_REQUIRE_FORCE_NORMAL_BOOT,
            _seal_avb_none,
            build_multiboot_boot_a,
            inspect_stage0_recovery_status,
        )
        from _gpt_fixtures import (
            BOARD_TOML,
            make_gpt4,
            make_synthetic_android_v4_boot,
            make_synthetic_bootshim,
            make_synthetic_stage0,
        )

        loader = self.work_dir / "prog_firehose_ddr.elf"
        loader.write_bytes(make_loader())
        shim = make_synthetic_bootshim()
        android_v4, _ = make_synthetic_android_v4_boot()
        legacy_stage0 = make_synthetic_stage0(bootconfig_support=False)
        new_stage0 = make_synthetic_stage0(bootconfig_support=True)
        testkey = REPO_ROOT / "keys/aosp_testkey_rsa4096.pem"

        import importlib.util

        raw_ab = self.work_dir / "stock_v4_raw.img"
        raw_ab.write_bytes(android_v4)
        ab = self.work_dir / "stock_v4.img"
        sign_spec = importlib.util.spec_from_file_location("sign_boot_gui_test", REPO_ROOT / "scripts/elden-sign-boot.py")
        sign_mod = importlib.util.module_from_spec(sign_spec)
        sign_spec.loader.exec_module(sign_mod)
        sign_mod.sign_boot(
            raw_path=raw_ab,
            out_path=ab,
            key_path=testkey,
            ref_path=None,
            match_reference_rollback=False,
            allow_unlocked=True,
        )
        legacy_boot = self.work_dir / "legacy_boot_a.img"
        build_multiboot_boot_a(
            stage0_bytes=legacy_stage0,
            bootshim_uefi_bytes=shim,
            out_path=legacy_boot,
            android_boot_path=ab,
            board_toml=BOARD_TOML,
            avb_key_path=testkey,
            reference_boot_path=ab,
            match_reference_rollback=True,
            charger_bootargs=["androidboot.mode=charger"],
            bootconfig_require_force_normal_boot=False,
        )
        # /api/inspect detects legacy dual-boot stage0 immediately
        code, insp_resp = self._post("/api/inspect", {"stock_boot": str(legacy_boot)}, token=self.token)
        self.assertEqual(code, 200)
        self.assertTrue(insp_resp["boot"]["ok"])
        self.assertTrue(insp_resp["boot"]["content"]["stage0_legacy_recovery"])

        # Pack new prebuilt boot archive (.tar.zst)
        new_arc = self.work_dir / "elden-prebuilt-boot.tar.zst"
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w") as tf:
            for name, blob in (
                ("stage0.bin", new_stage0),
                ("boot-inputs/esp-shim.bin", shim[:4096]),
                ("erhai-esp.fd", shim[4096:]),
                ("UniXNU.efi", b"MZ" + b"\x00" * 64),
            ):
                ti = tarfile.TarInfo(name=name)
                ti.size = len(blob)
                tf.addfile(ti, io.BytesIO(blob))
        try:
            from compression import zstd
            new_arc.write_bytes(zstd.compress(buf.getvalue()))
        except ImportError:
            raw_tar = new_arc.with_suffix(".tar")
            raw_tar.write_bytes(buf.getvalue())
            subprocess.run(["zstd", "-q", "-f", str(raw_tar), "-o", str(new_arc)], check=True)
            raw_tar.unlink(missing_ok=True)

        gpt4_a = self.work_dir / "gpt4_a.bin"
        gpt4_a_bak = self.work_dir / "gpt4_a_bak.bin"
        make_gpt4(gpt4_a, "a", backup_path=gpt4_a_bak)
        gpt4_b = self.work_dir / "gpt4_b.bin"
        gpt4_b_bak = self.work_dir / "gpt4_b_bak.bin"
        make_gpt4(gpt4_b, "b", backup_path=gpt4_b_bak)

        live_lun4 = (gpt4_a.read_bytes(), gpt4_a_bak.read_bytes())
        live_boot = legacy_boot.read_bytes()
        events: list[str] = []
        written_boot: list[bytes] = []

        def fake_qdl(job, cmd, *, cwd=None, dry_run=False):
            self.assertFalse(dry_run)
            if cmd[0] == sys.executable:
                self.assertIn("--allow-boot-a", cmd)
                self.assertIn("--gpt4", cmd)
                xml = Path(cmd[cmd.index("--xml") + 1])
                progs = list(ET.parse(xml).getroot())
                self.assertEqual([p.get("label") for p in progs], ["boot_a"])
                subprocess.run(cmd, check=True, capture_output=True)
                events.append("verify")
                return
            if cmd[-1] == "read_lun4.xml":
                self.assertIn("-R", cmd)
                items = ET.parse(cwd / cmd[-1]).getroot()
                for item, blob in zip(items, live_lun4):
                    (cwd / item.get("filename")).write_bytes(blob)
                events.append("read_lun4")
                return
            if "read" in cmd and "write" not in cmd:
                self.assertIn("-R", cmd)
                for idx, tok in enumerate(cmd):
                    if tok == "read" and idx + 2 < len(cmd):
                        out_name = cmd[idx + 2]
                        if out_name.startswith("boot_"):
                            (cwd / out_name).write_bytes(live_boot)
                        elif out_name.startswith("recovery_"):
                            (cwd / out_name).write_bytes(b"ANDROID!" + b"\x00" * 4088)
                events.append("read_boot")
                return
            # Final write MUST NOT pass -R so tablet auto-reboots
            self.assertNotIn("-R", cmd)
            if "-n" in cmd:
                events.append("dry")
            else:
                self.assertEqual(events[-3:], ["verify", "dry", "read_lun4"])
                events.append("write")
                written_boot.append((cwd / "boot_a.img").read_bytes())
            rb = cwd / "readback_boot_a.img"
            self.assertFalse(rb.exists())
            shutil.copyfile(cwd / "boot_a.img", rb)

        cfg = {"firehose_path": str(loader)}
        with (
            mock.patch.object(gui.JobRecord, "run_subproc", fake_qdl),
            mock.patch.object(releases, "ensure_prebuilt_boot_archive", return_value=new_arc),
        ):
            preview = self._run_job_to_completion("preview_upgrade_stage0", cfg)
            self.assertEqual(preview["status"], "done", preview)
            self.assertIn("旧版双系统引导", preview["summary"])

            # Missing confirm_flash must be refused
            denied = self._run_job_to_completion("upgrade_stage0", dict(cfg, preview_id=preview["job_id"]))
            self.assertEqual(denied["status"], "error")
            self.assertNotIn("write", events)

            # Live LUN4 drift must abort before write
            live_lun4 = (gpt4_b.read_bytes(), gpt4_b_bak.read_bytes())
            req = dict(cfg, preview_id=preview["job_id"], confirm_flash=True)
            stale = self._run_job_to_completion("upgrade_stage0", req)
            self.assertEqual(stale["status"], "error")
            self.assertIn("预检快照不符", stale["error"])
            self.assertNotIn("write", events)

            # Happy path: writes ONLY upgraded boot_a with Pitfall #156 flag and auto-reboots
            live_lun4 = (gpt4_a.read_bytes(), gpt4_a_bak.read_bytes())
            ok = self._run_job_to_completion("upgrade_stage0", req)
            self.assertEqual(ok["status"], "done", ok)
            self.assertEqual(events[-4:], ["verify", "dry", "read_lun4", "write"])
            self.assertEqual(len(written_boot), 1)
            insp_new = inspect_stage0_recovery_status(written_boot[0], recovery_has_no_kernel=True)
            self.assertFalse(insp_new["legacy_recovery_stage0"])
            self.assertEqual(insp_new["stage0_flags"], STAGE0_META_FLAG_BC_REQUIRE_FORCE_NORMAL_BOOT)

    def test_firehose_selection_and_job_start_reject_renamed_abl(self) -> None:
        from test_avb_downgrade_diag import _build_synthetic_abl_pe

        loader = self.work_dir / "prog_firehose_ddr.elf"
        cfg = {"firehose_path": str(loader)}
        loader.write_bytes(make_loader())
        code, result = self._post("/api/inspect", cfg, token=self.token)
        self.assertEqual(code, 200)
        self.assertEqual(result["firehose"], {"ok": True, "size": loader.stat().st_size, "pinned": False})

        compressed, _ = _build_synthetic_abl_pe(False, False)
        loader.write_bytes(make_loader(b"_FVH" + compressed))
        code, result = self._post("/api/inspect", cfg, token=self.token)
        self.assertEqual(code, 200)
        self.assertFalse(result["firehose"]["ok"])
        self.assertIn("LinuxLoader", result["firehose"]["error"])
        before = self.ctrl.state.firehose_path
        for action in ("backup_9008", "pc_install", "tablet_installer", "restore_android",
                       "preview_clean_gpt", "clean_gpt", "preview_reset_boot_guard", "reset_boot_guard"):
            with self.subTest(action=action):
                code, result = self._post("/api/job/start", {"action": action, "config": cfg}, token=self.token)
                self.assertEqual(code, 400, result)
                self.assertIn("prog_firehose_ddr.elf", result["error"])
                self.assertEqual(self.ctrl.jobs, {})
                self.assertEqual(self.ctrl.state.firehose_path, before)

        job = self._run_job_to_completion("update_macos", dict(cfg, dry_run=True, ota_channel="local_only"))
        self.assertEqual(job["status"], "done", job)
        self.assertEqual(self.ctrl.state.firehose_path, before)

    def test_firehose_discovery_skips_invalid_first_candidate(self) -> None:
        bad = self.work_dir / "prog_firehose_ddr.elf"
        bad.write_bytes(make_loader(b"LinuxLoader"))
        self.assertNotIn("firehose_path", gui.scan_rom_directory(self.work_dir)["found"])
        good = self.work_dir / "xbl_s_devprg_ns.melf"
        good.write_bytes(make_loader(elf64=True))
        self.assertEqual(wiz.auto_discover_firehose([self.work_dir]), good.resolve())
        code, result = self._post("/api/scan-rom-dir", {"path": str(self.work_dir)}, token=self.token)
        self.assertEqual(code, 200)
        self.assertEqual(result["found"]["firehose_path"], str(good.resolve()))

    def test_unlocked_bl_tablet_installer_with_and_without_firehose(self) -> None:
        # 1. Unlocked BL + Firehose provided -> MUST use --unlocked-9008 and proceed to qdl dry-run/flash!
        fake_fh = self.work_dir / "prog_firehose_ddr.elf"
        fake_fh.write_bytes(make_loader())
        st_9008 = self._run_job_to_completion(
            "tablet_installer",
            {"slot": "a", "unlocked_bl": True, "firehose_path": str(fake_fh), "dry_run": True},
        )
        self.assertEqual(st_9008["status"], "done", st_9008)
        joined_9008 = "\n".join(st_9008["lines"])
        self.assertIn("--unlocked-9008", joined_9008)
        self.assertNotIn("--inspect-only", joined_9008)
        # Ensure qdl dry-run / flash commands are emitted (not early-returned!)
        if self.ctrl.env["tools"].get("qdl") or Path(gui._resolve_qdl_executable()).is_file():
            self.assertIn("flash_installer_boot_a.xml", joined_9008)

        # 2. Unlocked BL WITHOUT Firehose and WITHOUT stock_boot -> still emits AVB-signed 96 MiB image for Fastboot
        st_fb = self._run_job_to_completion(
            "tablet_installer",
            {"slot": "a", "unlocked_bl": True, "firehose_path": "", "stock_boot": "", "dry_run": True},
        )
        self.assertEqual(st_fb["status"], "done", st_fb)
        joined_fb = "\n".join(st_fb["lines"])
        self.assertIn("--unlocked-9008", joined_fb)
        self.assertIn("--image-only", joined_fb)
        self.assertIn("未选取高通 9008 引导文件", st_fb["summary"])
        self.assertIn("fastboot boot", st_fb["summary"])
        self.assertIn("elden-installer-unlocked.img", st_fb["summary"])

    def test_unlocked_9008_prep_emits_exact_96mib_avb_signed_gki_v4_and_lun4_only_xml(self) -> None:
        import importlib.util
        import struct
        import tomllib
        import xml.etree.ElementTree as ET

        prep_spec = importlib.util.spec_from_file_location("elden_installer_prep_t", REPO_ROOT / "scripts/elden-installer-prep.py")
        prep = importlib.util.module_from_spec(prep_spec)
        sys.modules["elden_installer_prep_t"] = prep
        prep_spec.loader.exec_module(prep)

        sign_spec = importlib.util.spec_from_file_location("elden_sign_boot_t", REPO_ROOT / "scripts/elden-sign-boot.py")
        sign_mod = importlib.util.module_from_spec(sign_spec)
        sys.modules["elden_sign_boot_t"] = sign_mod
        sign_spec.loader.exec_module(sign_mod)

        # Build a minimal valid GKI v4 installer image (header_version=4, header_size=1584, ARMd @ +0x38)
        kernel = bytearray(8192)
        kernel[56:60] = b"ARMd"
        hdr = bytearray(4096)
        struct.pack_into("<8sIIII16sI", hdr, 0, b"ANDROID!", len(kernel), 0, 0, 1584, b"\x00" * 16, 4)
        inst_path = self.work_dir / "elden-installer-gki-v4.img"
        inst_path.write_bytes(bytes(hdr) + bytes(kernel))

        cfg = tomllib.loads((REPO_ROOT / "config/elden_config.toml").read_text(encoding="utf-8"))
        out_dir = self.work_dir / "prep-unlocked-a"
        fastboot = prep.prepare_unlocked_bl_installer(inst_path, out_dir, cfg=cfg, slot="b", image_only=True)
        self.assertIsNone(fastboot["qdl_xml"])
        self.assertEqual(Path(fastboot["signed_image"]).stat().st_size, 96 << 20)
        res = prep.prepare_unlocked_bl_installer(inst_path, out_dir, cfg=cfg, slot="a")
        self.assertEqual(res["route"], "unlocked_bl_9008")
        self.assertTrue(res["avb_signed"])
        out_img = Path(res["signed_image"])
        self.assertEqual(out_img.stat().st_size, 100_663_296)
        # MUST carry a valid AVB0/AVBf footer so TB322FC unlocked ABL does not fail with Load Error
        avb_rep = sign_mod.inspect_avb_boot(out_img, expected_rollback_index=0)
        self.assertTrue(avb_rep["passed"], avb_rep)
        self.assertTrue(avb_rep["pubkey_matches_aosp_testkey"])

        # Also verify inheriting a custom ROM rollback_index (e.g. y700-hyper 1769904000) even if ref fails key check
        ref_boot = self.work_dir / "ref_y700_hyper_boot.img"
        raw_ref = bytearray(out_img.read_bytes())
        vb_off = avb_rep["vbmeta_offset"]
        struct.pack_into(">Q", raw_ref, vb_off + 112, 1769904000)
        ref_boot.write_bytes(bytes(raw_ref))
        out_dir_ref = self.work_dir / "prep-unlocked-ref"
        res_ref = prep.prepare_unlocked_bl_installer(inst_path, out_dir_ref, cfg=cfg, stock_boot=ref_boot, slot="a")
        self.assertEqual(res_ref["rollback_index"], 1769904000)
        self.assertTrue(sign_mod.inspect_avb_boot(Path(res_ref["signed_image"]), expected_rollback_index=1769904000)["passed"])

        # XML must strictly target LUN4 boot_a ONLY (zero LUN0 writes)
        root = ET.parse(res["qdl_xml"]).getroot()
        progs = list(root.iter("program"))
        self.assertEqual(len(progs), 1)
        self.assertEqual(progs[0].attrib["physical_partition_number"], "4")
        self.assertEqual(progs[0].attrib["label"], "boot_a")
        self.assertEqual(progs[0].attrib["filename"], "elden-installer-unlocked.img")

        # Also verify build_installer_prep_cmd preserves --gpt4 on Slot A when seeding inactive boot_b
        cmd_a_seed = wiz.build_installer_prep_cmd(
            installer_img=inst_path,
            out_dir=out_dir,
            stock_boot=self.work_dir / "boot_a.img",
            unlocked_bl=True,
            flash_via_9008=True,
            slot="a",
            gpt4=self.work_dir / "gpt_main4.bin",
            seed_inactive_boot=True,
        )
        self.assertIn("--unlocked-9008", cmd_a_seed)
        self.assertIn("--gpt4", cmd_a_seed)
        self.assertIn("--seed-inactive-boot", cmd_a_seed)
        self.assertIn("--stock-boot", cmd_a_seed)

    def test_subproc_decodes_gbk_chinese_output_and_stages_ascii_firehose(self) -> None:
        # 1. Regression for Chinese Windows GBK path output ('刷机匣高通资源包-2025.11.9' has 0xbb in '机')
        gbk_line = "qdl: open C:\\Users\\Administrator\\Downloads\\Y700\\刷机匣高通资源包-2025.11.9\\devprg\n".encode("gbk")
        decoded = gui._decode_subproc_line(gbk_line)
        self.assertIn("刷机匣高通资源包-2025.11.9", decoded)
        self.assertEqual(gui._decode_subproc_line(b"\xff\xfe\xbb"), "\ufffd\ufffd\ufffd")

        # 2. Live subprocess emitting raw GBK bytes must NEVER crash run_subproc with UnicodeDecodeError
        job = gui.JobRecord("gbk-test", "tablet_installer")
        py_code = (
            "import sys; "
            "sys.stdout.buffer.write(b'WARN: qdl: unable to open USB device\\n'); "
            "sys.stdout.buffer.write('path=刷机匣高通资源包-2025.11.9\\n'.encode('gbk')); "
            "sys.stdout.buffer.flush()"
        )
        job.run_subproc([sys.executable, "-c", py_code])
        joined = "\n".join(job.lines)
        self.assertIn("unable to open USB device", joined)
        self.assertIn("刷机匣高通资源包-2025.11.9", joined)

        # 3. Firehose loader inside a Chinese directory must be staged to an ASCII relative name
        cn_dir = self.work_dir / "刷机匣高通资源包-2025.11.9"
        cn_dir.mkdir(parents=True, exist_ok=True)
        cn_fh = cn_dir / "Legion_Y700-4_devprg"
        cn_fh.write_bytes(make_loader())
        stage_dir = self.work_dir / "qdl-stage"
        rel_name = gui._stage_firehose_for_qdl(cn_fh, stage_dir, dry_run=False)
        self.assertTrue(rel_name.isascii())
        self.assertEqual((stage_dir / rel_name).read_bytes(), make_loader())

        # 4. One-click WinUSB switch script must prefer direct WHQL qcserlib.inf via pnputil (NO /force!)
        #    and invoke official newdev.dll UpdateDriverForPlugAndPlayDevicesW
        staged_inf = self.work_dir / "qcserlib" / "qcserlib.inf"
        ps1 = edl._build_windows_winusb_switch_ps1(
            self.work_dir / "qcom_usb_userspace_drivers_x64.exe",
            self.work_dir / "switch.log",
            staged_inf_path=staged_inf,
        )
        self.assertIn("newdev.dll", ps1)
        self.assertIn("UpdateDriverForPlugAndPlayDevicesW", ps1)
        self.assertIn("USB\\VID_05C6&PID_9008", ps1)
        self.assertIn("qcserlib.inf", ps1)
        self.assertIn("DEVPKEY_Device_HardwareIds", ps1)
        self.assertIn('pnputil.exe /add-driver "$stagedInf" /install', ps1)
        self.assertNotIn("/add-driver \"$stagedInf\" /install /force", ps1)
        self.assertIn("pnputil.exe /scan-devices", ps1)

        # 5. One-click COM revert script must be locale-independent (no hardcoded oemXX.inf) & handle offline tablet
        rev_ps1 = edl._build_windows_com_revert_ps1(self.work_dir / "revert.log")
        self.assertIn("qcwdfser.inf_*", rev_ps1)
        self.assertIn("qcusbser.inf_*", rev_ps1)
        self.assertIn("pnputil.exe /enum-drivers", rev_ps1)
        self.assertIn("pnputil.exe /delete-driver", rev_ps1)
        self.assertIn("pnputil.exe /scan-devices", rev_ps1)
        self.assertIn("UpdateDriverForPlugAndPlayDevicesW", rev_ps1)
        self.assertNotIn("Published Name", rev_ps1)  # Must NOT rely on English-only pnputil labels

        # 6. Windows WebView2 shell must prompt to revert COM driver on exit ONLY when switchedFromCom is true
        win_cs = (REPO_ROOT / "tools/EldenWizardWin/Program.cs").read_text(encoding="utf-8")
        self.assertIn("winDriverState", win_cs)
        self.assertIn("/api/revert-win-driver", win_cs)
        self.assertIn("OnWizardFormClosing", win_cs)

    def test_pitfall131_windows_whql_qcserlib_direct_extract_qusb_bulk_and_uac_quoting(self) -> None:
        import io
        import zipfile

        # 1. Direct extraction of WHQL qcserlib.inf + qcserlib.cat from a signed self-extracting .exe payload
        #    (even with PE prefix + trailing Authenticode signature bytes after ZIP EOCD)
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr(
                "drivers\\qcserlib.inf",
                "[Version]\nCatalogFile = qcserlib.cat\n[libusb_Install]\nInclude = winusb.inf\n"
                "%QcomDevice90080% = libusb_Install, USB\\VID_05C6&PID_9008\n",
            )
            zf.writestr("drivers\\qcserlib.cat", b"FAKE_WHQL_CATALOG_DER_BYTES")
            zf.writestr("drivers\\qcfilter.inf", "[Version]\n; must NOT be extracted\n")
        fake_exe = self.work_dir / "qcom_usb_userspace_drivers_x64.exe"
        fake_exe.write_bytes(b"MZ" + b"\x00" * 128 + buf.getvalue() + b"AUTHENTICODE_SIG_TAIL" * 8)

        out_dir = self.work_dir / "extracted_qcserlib"
        extracted_inf = edl._extract_qcserlib_from_qcom_exe(fake_exe, out_dir)
        self.assertEqual(extracted_inf, out_dir / "qcserlib.inf")
        self.assertTrue((out_dir / "qcserlib.cat").is_file())
        self.assertFalse((out_dir / "qcfilter.inf").exists())

        # 2. Driverless QUSB_BULK 9008 device (SPDRP_SERVICE == "") MUST require WinUSB and NEVER turn green
        self.assertEqual(edl._classify_windows_9008_driver("QUSB_BULK_CID:045A_SN:BD22DCAA", ""), (True, True))
        self.assertEqual(edl._classify_windows_9008_driver("Qualcomm HS-USB QDLoader 9008 (COM3)", "qcusbser"), (True, False))
        self.assertEqual(edl._classify_windows_9008_driver("Qualcomm HS-USB QDLoader 9008 (COM3)", ""), (True, False))
        self.assertEqual(edl._classify_windows_9008_driver("Qualcomm HS-USB QDLoader 9008", "WinUSB"), (False, False))
        self.assertEqual(edl._classify_windows_9008_driver("Qualcomm HS-USB QDLoader 9008", "libusbK"), (False, False))

        parsed_bulk = edl._parse_windows_usb_enum_text(
            "Instance ID: USB\\VID_05C6&PID_9008\\5&1234\nDevice Description: QUSB_BULK_CID:045A_SN:BD22DCAA\n"
        )
        self.assertTrue(parsed_bulk["connected"])
        self.assertTrue(parsed_bulk["needs_winusb"])
        self.assertTrue(parsed_bulk["driver_missing"])

        parsed_com = edl._parse_windows_usb_enum_text(
            "Instance ID: USB\\VID_05C6&PID_9008\\5&1234\nDevice Description: Qualcomm HS-USB QDLoader 9008 (COM6)\n"
        )
        self.assertTrue(parsed_com["connected"])
        self.assertTrue(parsed_com["needs_winusb"])
        self.assertFalse(parsed_com["driver_missing"])

        # 3. Elevated Start-Process wrapper must double-quote paths with spaces and map zh-CN/en-US UAC cancel to 1223
        spaced_ps1 = Path(r"C:\Users\My Name\AppData\Local\Temp\elden-win-drv\switch_9008_winusb.ps1")
        runas_cmd = edl._build_elevated_ps1_runas_cmd(spaced_ps1)
        self.assertIn(f'\'"{spaced_ps1}"\'', runas_cmd)
        self.assertIn("NativeErrorCode", runas_cmd)
        self.assertIn("exit 1223", runas_cmd)
        self.assertTrue(edl._is_windows_uac_cancelled(1223, ""))
        self.assertTrue(edl._is_windows_uac_cancelled(1, "Start-Process : 操作已被用户取消。"))
        self.assertTrue(edl._is_windows_uac_cancelled(1, "The operation was canceled by the user"))
        self.assertFalse(edl._is_windows_uac_cancelled(1, "Access denied"))

    def test_locked_bl_corrupt_stock_boot_blocks_install_instead_of_silently_skipping_oem_resign(self) -> None:
        from unittest import mock
        from _gpt_fixtures import make_gpt4
        from elden_wizard import releases as wiz_releases

        fh = self.work_dir / "prog_firehose_ddr.elf"
        fh.write_bytes(make_loader())
        gpt4 = self.work_dir / "gpt_main4.bin"
        make_gpt4(gpt4, "a")
        bad_boot = self.work_dir / "corrupt_boot_a.img"
        bad_boot.write_bytes(b"NOT_A_VALID_AVB_BOOT_IMAGE")
        fake_inst = self.work_dir / "elden-installer-gki-v4.img"
        fake_inst.write_bytes(b"fake-inst")

        with mock.patch.object(wiz_releases, "ensure_on_device_installer_image", return_value=fake_inst):
            # Case 1: Truncated/unrecognized boot image (inspect returns unsigned_or_unknown)
            st = self._run_job_to_completion(
                "tablet_installer",
                {
                    "slot": "a",
                    "unlocked_bl": False,
                    "firehose_path": str(fh),
                    "stock_boot": str(bad_boot),
                    "gpt_main4": str(gpt4),
                    "dry_run": False,
                },
            )
            self.assertEqual(st["status"], "error", st)
            self.assertIn("AVB 签名路线", st["error"])

            # Case 2: inspect_stock_boot raises directly -> must fail closed instead of defaulting needs_oem_resign=False
            with mock.patch.object(gui.backup, "inspect_stock_boot", side_effect=RuntimeError("inspect crashed")):
                st2 = self._run_job_to_completion(
                    "tablet_installer",
                    {
                        "slot": "a",
                        "unlocked_bl": False,
                        "firehose_path": str(fh),
                        "stock_boot": str(bad_boot),
                        "gpt_main4": str(gpt4),
                        "dry_run": False,
                    },
                )
            self.assertEqual(st2["status"], "error", st2)
            self.assertIn("AVB 签名路线", st2["error"])
            self.assertIn("inspect crashed", st2["error"])

        # Case 3: PC full install (_exec_pc_install) must fail early BEFORE downloading prebuilts or assembling 20 GB macOS
        from _gpt_fixtures import make_synthetic_stock_lun0_gpt

        gpt0 = self.work_dir / "gpt_main0.bin"
        gpt0.write_bytes(make_synthetic_stock_lun0_gpt())
        fw_dir = self.work_dir / "fw"
        fw_dir.mkdir()
        pc_cfg = {
            "preset": "android-macos",
            "slot": "a",
            "unlocked_bl": False,
            "gpt_main0": str(gpt0),
            "gpt_main4": str(gpt4),
            "stock_boot": str(bad_boot),
            "fw_dir": str(fw_dir),
            "dry_run": False,
        }
        with (
            mock.patch.dict(self.ctrl.env, {"supported_host": True, "missing_pack": [], "missing_assemble": []}),
            mock.patch.object(wiz_releases, "ensure_prebuilt_archives") as fetch_pb,
        ):
            st_pc_bad = self._run_job_to_completion("pc_install", pc_cfg)
            self.assertEqual(st_pc_bad["status"], "error", st_pc_bad)
            self.assertIn("AVB 签名路线", st_pc_bad["error"])
            fetch_pb.assert_not_called()

            # OEM-signed .259/.358 boot in locked-BL PC install must also fail early before assembly
            with mock.patch.object(
                gui.backup,
                "inspect_stock_boot",
                return_value={"pubkey_sha1": "8fcb864f" + "0" * 32, "rollback_index": 1738713600, "passed": False},
            ):
                st_pc_oem = self._run_job_to_completion("pc_install", pc_cfg)
            self.assertEqual(st_pc_oem["status"], "error", st_pc_oem)
            self.assertIn(".259/.358 OEM", st_pc_oem["error"])
            fetch_pb.assert_not_called()

    def test_isolated_python_subprocess_cli_imports_for_windows_embed(self) -> None:
        """Regression guard (Pitfall #148): Windows python-embed ._pth omits script dir from sys.path."""
        import ast
        import os
        import subprocess
        from _gpt_fixtures import make_gpt4, make_synthetic_stock_lun0_gpt
        import elden_restore

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            gpt4 = root / "gpt_main4.bin"
            make_gpt4(gpt4, "a")
            stock = root / "stock.img"
            with stock.open("wb") as stream:
                stream.truncate(96 << 20)
            xml_p = elden_restore.stage_plan(root, "a", stock, gpt4, None, None)

            # 1. verify_release.py --xml --gpt4 must import elden_gpt_carve under python -I (isolated sys.path)
            res = subprocess.run(
                [
                    sys.executable,
                    "-I",
                    str(REPO_ROOT / "scripts/verify_release.py"),
                    "--config",
                    str(REPO_ROOT / "config/elden_config.toml"),
                    "--xml",
                    str(xml_p),
                    "--allow-boot-a",
                    "--gpt4",
                    str(gpt4),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, f"Isolated verify_release.py failed:\n{res.stdout}\n{res.stderr}")

            # 1b. verify_release.py must not crash with UnicodeEncodeError under legacy cp1252 stdio
            cp_env = dict(os.environ, PYTHONIOENCODING="cp1252")
            cp_env.pop("PYTHONUTF8", None)
            res_cp = subprocess.run(
                [
                    sys.executable,
                    str(REPO_ROOT / "scripts/verify_release.py"),
                    "--config",
                    str(REPO_ROOT / "config/elden_config.toml"),
                    "--xml",
                    str(xml_p),
                    "--allow-boot-a",
                    "--gpt4",
                    str(gpt4),
                ],
                env=cp_env,
                capture_output=True,
            )
            self.assertEqual(res_cp.returncode, 0, f"cp1252 verify_release.py failed:\n{res_cp.stderr.decode('utf-8', 'replace')}")
            self.assertIn("PASS ✅", res_cp.stdout.decode("utf-8"))

            # 2. elden_gpt_carve.py must import multiboot.os_catalog under python -I (isolated sys.path)
            prim = make_synthetic_stock_lun0_gpt()
            gpt0_p = root / "gpt_main0.bin"
            gpt0_b = root / "gpt_backup0.bin"
            gpt0_p.write_bytes(prim)
            # Construct matching backup GPT via elden_gpt_carve
            import elden_gpt_carve as gpt
            info = gpt.inspect_lun0_gpt(prim)
            bak = bytearray(prim[2 * gpt.SECTOR_SIZE : 6 * gpt.SECTOR_SIZE])
            hdr = bytearray(prim[gpt.SECTOR_SIZE : 2 * gpt.SECTOR_SIZE])
            import struct
            struct.pack_into("<QQ", hdr, 24, info["backup_lba"], 1)
            struct.pack_into("<Q", hdr, 72, info["backup_lba"] - 4)
            bak_blob = bak + hdr
            gpt._refresh_gpt_crc(bak_blob, 0, 4 * gpt.SECTOR_SIZE, info["num_entries"] * gpt.GPT_ENTRY_SIZE)
            gpt0_b.write_bytes(bytes(bak_blob))

            carve_probe = (
                "import pathlib, runpy, sys\n"
                "ns = runpy.run_path(sys.argv[1])\n"
                "p, b = ns['clean_stock_gpt_pair'](pathlib.Path(sys.argv[2]).read_bytes(), pathlib.Path(sys.argv[3]).read_bytes())\n"
                "assert len(p) == 24576 and len(b) == 20480\n"
            )
            res2 = subprocess.run(
                [sys.executable, "-I", "-c", carve_probe, str(REPO_ROOT / "scripts/elden_gpt_carve.py"), str(gpt0_p), str(gpt0_b)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res2.returncode, 0, f"Isolated elden_gpt_carve.py failed:\n{res2.stdout}\n{res2.stderr}")

        # 3. Every standalone CLI script in scripts/ importing sibling modules must configure sys.path
        scripts_dir = REPO_ROOT / "scripts"
        sibling_names = {
            p.stem if p.is_file() else p.name
            for p in scripts_dir.iterdir()
            if (p.suffix == ".py" or (p.is_dir() and any(p.glob("*.py")))) and p.name != "__pycache__"
        }
        missing_sys_path: list[str] = []
        for py in sorted(scripts_dir.glob("*.py")):
            src = py.read_text(encoding="utf-8")
            if '__name__ == "__main__"' not in src and "__name__ == '__main__'" not in src:
                continue
            tree = ast.parse(src, filename=str(py))
            imports_sibling = False
            for node in ast.walk(tree):
                if isinstance(node, ast.Import):
                    if any(a.name.split(".")[0] in sibling_names for a in node.names):
                        imports_sibling = True
                elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module:
                    if node.module.split(".")[0] in sibling_names:
                        imports_sibling = True
            if imports_sibling and "sys.path" not in src:
                missing_sys_path.append(py.name)
        self.assertEqual(missing_sys_path, [], f"Standalone scripts importing siblings without sys.path: {missing_sys_path}")

        # 4. Windows embeddable ._pth, UTF-8 sitecustomize & CI smoke check must guard bundled script paths
        wf_txt = (REPO_ROOT / ".github/workflows/build-wizard-apps.yml").read_text(encoding="utf-8")
        self.assertIn(r"..\app\scripts", wf_txt)
        self.assertIn("sitecustomize.py", wf_txt)
        self.assertIn("scripts/verify_release.py", wf_txt)
        self.assertIn("--gpt4", wf_txt)

    def test_p1_2_and_p2_2_gui_oem_step2_gate_and_recovery_fastboot_hint(self) -> None:
        """P1-2 & P2-2: Step 2 must block false-green on .259/.358 missing abl.elf, offer pc_install switch,
        guard abl.elf vs Firehose collision, and show Android 17 fastboot -w recovery fallback."""
        import gui_assets

        html = gui_assets.render_gui_html(session_token="test-token", release_tag="v1.0.6-elden")
        # Step 2 gate caches oemResign and blocks false green when needed && !abl_ok
        self.assertIn("oemResign: null", html)
        self.assertIn("app.oemResign && app.oemResign.needed && !app.oemResign.abl_ok", html)
        # pc_install on .259/.358 offers 1-click switch to tablet_installer right at Step 2
        self.assertIn("switch_tablet_installer", html)
        self.assertIn("btn-switch-tablet-installer", html)
        # Client-side abl.elf vs Firehose foolproofing
        self.assertIn("pickedFirehose", html)
        # P2-2 Android 17 / ZUXOS Recovery fastboot -w fallback guidance
        self.assertIn("fastboot -w", html)
        self.assertIn("2.5.10.038", html)


if __name__ == "__main__":
    unittest.main()
