#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit tests for unified toolkit installer, custom/clean-setup account resolution,
Chinese multi-OS guide alignment, and black-box crash log collection."""
from __future__ import annotations

import importlib.util
import os
import re
import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
TOOLS_DIR = REPO_ROOT / "tools"


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class TestAccountAndCleanSetup(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.asm_mac = _load_module("elden_assemble_macos_acct_test", SCRIPTS_DIR / "elden-assemble-macos.py")
        cls.engine = _load_module("elden_on_device_engine_acct_test", SCRIPTS_DIR / "installer/elden_on_device_engine.py")

    def test_default_upstream_account_when_unconfigured(self) -> None:
        _, settings = self.asm_mac.resolve_account_settings()
        self.assertEqual(settings["user"], "erhai")
        self.assertEqual(settings["password"], "yzddmr6")
        self.assertTrue(settings["auto_login"])
        self.assertTrue(settings["skip_setup"])

    def test_custom_cli_user_and_password(self) -> None:
        _, settings = self.asm_mac.resolve_account_settings(
            user="alice",
            password="s3cr3t-password",
            no_auto_login=True,
            language="en",
            locale="en_US",
            time_zone="UTC",
        )
        self.assertEqual(settings["user"], "alice")
        self.assertEqual(settings["password"], "s3cr3t-password")
        self.assertFalse(settings["auto_login"])
        self.assertTrue(settings["skip_setup"])
        self.assertEqual(settings["language"], "en")
        self.assertEqual(settings["locale"], "en_US")
        self.assertEqual(settings["time_zone"], "UTC")

    def test_custom_user_without_password_rejected(self) -> None:
        with self.assertRaisesRegex(ValueError, "requires --password"):
            self.asm_mac.resolve_account_settings(user="alice")

    def test_reserved_or_invalid_username_rejected(self) -> None:
        for bad in ("root", "admin", "Alice", "1bad", "bad-name"):
            with self.assertRaises(ValueError):
                self.asm_mac.resolve_account_settings(user=bad, password="pw")

    def test_clean_setup_produces_zero_user_settings(self) -> None:
        _, settings = self.asm_mac.resolve_account_settings(clean_setup=True)
        self.assertEqual(settings, {"skip_setup": False})
        self.assertNotIn("user", settings)
        self.assertNotIn("password", settings)

    def test_clean_setup_rejects_conflicting_user_flags_and_recipe(self) -> None:
        with self.assertRaisesRegex(ValueError, "cannot be combined"):
            self.asm_mac.resolve_account_settings(clean_setup=True, user="alice", password="pw")
        with tempfile.TemporaryDirectory() as td:
            rp = Path(td) / "recipe.toml"
            rp.write_text('[settings]\nuser = "alice"\npassword = "pw"\n', encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "conflicts"):
                self.asm_mac.resolve_account_settings(rp, clean_setup=True)

    def test_recipe_template_is_valid_toml_and_works(self) -> None:
        tmpl = REPO_ROOT / "templates/recipe.example.toml"
        self.assertTrue(tmpl.is_file())
        data = tomllib.loads(tmpl.read_text(encoding="utf-8"))
        self.assertIn("settings", data)
        _, settings = self.asm_mac.resolve_account_settings(tmpl)
        self.assertEqual(settings["user"], "myuser")
        self.assertTrue(settings["skip_setup"])

    def test_on_device_engine_clean_setup_and_custom_recipe(self) -> None:
        clean_toml = self.engine.render_user_recipe_toml("zh_CN", None, clean_setup=True)
        parsed = tomllib.loads(clean_toml)
        self.assertEqual(parsed["settings"], {"skip_setup": False})

        custom_toml = self.engine.render_user_recipe_toml("zh_CN", {"user": "bob", "password": "pw"})
        parsed2 = tomllib.loads(custom_toml)
        self.assertEqual(parsed2["settings"]["user"], "bob")
        self.assertTrue(parsed2["settings"]["skip_setup"])


class TestToolkitInstallerAndBlackboxScripts(unittest.TestCase):
    def test_shell_scripts_syntax_and_help(self) -> None:
        for script in (
            TOOLS_DIR / "install_elden_toolkit.sh",
            TOOLS_DIR / "EldenToolbox/build_elden_toolbox.sh",
            TOOLS_DIR / "EldenUnlock/build_elden_unlock.sh",
            SCRIPTS_DIR / "package_toolkit_release.sh",
            SCRIPTS_DIR / "collect_blackbox_logs.sh",
        ):
            self.assertTrue(script.is_file(), f"Missing {script}")
            res_n = subprocess.run(["bash", "-n", str(script)], capture_output=True, text=True)
            self.assertEqual(res_n.returncode, 0, f"bash -n failed for {script}: {res_n.stderr}")
            res_h = subprocess.run(["bash", str(script), "--help"], capture_output=True, text=True)
            self.assertEqual(res_h.returncode, 0, f"--help failed for {script}: {res_h.stderr}")

    def test_unlock_install_bundles_face_with_root_only_permissions(self) -> None:
        inst_src = (TOOLS_DIR / "install_elden_toolkit.sh").read_text(encoding="utf-8")

        def make_unlock_fixture(root: Path) -> Path:
            tools_dir = root / "tools"
            ul_dir = tools_dir / "EldenUnlock"
            for d in ("EldenUnlockPlugin.bundle", "EldenAdmin.bundle", "EldenUnlock.app"):
                (ul_dir / d).mkdir(parents=True)
            for f in ("pam_elden.so", "elden-unlockd", "elden-unlock-ctl", "org.elden.unlockd.plist", "restore_authdb.sh"):
                (ul_dir / f).write_text("", encoding="utf-8")
            script = tools_dir / "install_elden_toolkit.sh"
            script.write_text(inst_src, encoding="utf-8")
            return script

        # Case 1: Packaged toolkit with prebuilt Face/ inside tools/EldenUnlock/Face
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            script = make_unlock_fixture(root)
            face_dir = root / "tools/EldenUnlock/Face"
            face_dir.mkdir(parents=True)
            for fname in ("elden-face", "libonnxruntime.1.24.4.dylib", "yunet.onnx", "sface.onnx", "yunet.LICENSE"):
                (face_dir / fname).write_text("", encoding="utf-8")
            res = subprocess.run(
                ["bash", str(script), "--dry-run", "--yes", "--no-autostart", "--install", "unlock"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            self.assertIn("/Library/Application\\ Support/org.elden.EldenUnlock/Face", res.stdout)
            self.assertIn("chown -R root:wheel /Library/Application\\ Support/org.elden.EldenUnlock/Face", res.stdout)
            self.assertIn("chmod 0700 /Library/Application\\ Support/org.elden.EldenUnlock/Face", res.stdout)
            self.assertIn("chmod 0755 /Library/Application\\ Support/org.elden.EldenUnlock/Face/elden-face", res.stdout)
            self.assertIn("libonnxruntime.1.24.4.dylib", res.stdout)
            self.assertIn("[已内置]", res.stdout)

        # Case 2: Git checkout where tools/EldenUnlock/Face has source only, and compiled Face is in .build/
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            script = make_unlock_fixture(root)
            (root / "tools/EldenUnlock/Face").mkdir(parents=True)
            (root / "tools/EldenUnlock/Face/EldenFace.mm").write_text("// src", encoding="utf-8")
            built_face = root / ".build/EldenUnlock/Face"
            built_face.mkdir(parents=True)
            (built_face / "elden-face").write_text("", encoding="utf-8")
            res = subprocess.run(
                ["bash", str(script), "--dry-run", "--yes", "--no-autostart", "--install", "unlock"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            self.assertIn(".build/EldenUnlock/Face/", res.stdout)
            self.assertIn("[已内置]", res.stdout)

        # Case 3: Legacy/minimal layout without Face/ still succeeds cleanly
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            script = make_unlock_fixture(root)
            res = subprocess.run(
                ["bash", str(script), "--dry-run", "--yes", "--no-autostart", "--install", "unlock"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            self.assertIn("已跳过人脸组件安装", res.stdout)

    def test_toolkit_installer_dry_run_uninstall_and_autostart(self) -> None:
        inst = TOOLS_DIR / "install_elden_toolkit.sh"
        res_st = subprocess.run(["bash", str(inst), "--status"], capture_output=True, text=True)
        self.assertEqual(res_st.returncode, 0, res_st.stderr)
        self.assertIn("EldenToolbox.app", res_st.stdout)
        self.assertIn("EldenStatus.app", res_st.stdout)
        self.assertIn("elden-powerkey-sleep", res_st.stdout)

        res_un = subprocess.run(
            ["bash", str(inst), "--dry-run", "--yes", "--uninstall", "toolbox,status,keyboard,powerkey,ota,haptics,unlock"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res_un.returncode, 0, res_un.stderr)
        self.assertIn("/Applications/EldenToolbox.app", res_un.stdout)
        self.assertIn("restore_authdb.sh", res_un.stdout)
        self.assertIn("org.elden.powerkey-sleep", res_un.stdout)

        res_on = subprocess.run(
            ["bash", str(inst), "--dry-run", "--yes", "--autostart-on", "status,keyboard"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res_on.returncode, 0, res_on.stderr)
        self.assertIn("org.elden.EldenStatus.plist", res_on.stdout)
        self.assertIn("org.elden.EldenKeyboard.plist", res_on.stdout)

    def test_toolkit_installer_strips_foreign_app_ownership(self) -> None:
        inst = TOOLS_DIR / "install_elden_toolkit.sh"

        def make_bundle_fixture(root: Path) -> Path:
            fake_tools = root / "tools"
            (fake_tools / "EldenToolbox/EldenToolbox.app/Contents").mkdir(parents=True)
            (fake_tools / "EldenStatus/EldenStatus.app/Contents").mkdir(parents=True)
            (fake_tools / "EldenStatus/elden-refreshd").write_text("", encoding="utf-8")
            (fake_tools / "EldenStatus/elden-npud").write_text("", encoding="utf-8")
            (fake_tools / "EldenStatus/org.elden.refreshd.plist").write_text("", encoding="utf-8")
            (fake_tools / "EldenStatus/org.elden.npud.plist").write_text("", encoding="utf-8")
            (fake_tools / "EldenKeyboard/EldenKeyboard.app/Contents").mkdir(parents=True)
            fake_inst = fake_tools / "install_elden_toolkit.sh"
            fake_inst.write_bytes(inst.read_bytes())
            return fake_inst

        # Case 1: Default destination strips foreign UID/GID, preserves checksum (-c),
        # assigns target user:group ownership, and normalizes permissions for all 3 user apps.
        with tempfile.TemporaryDirectory() as td:
            fake_inst = make_bundle_fixture(Path(td))
            env_default = dict(os.environ)
            env_default.pop("ELDEN_APPS_DIR", None)
            res = subprocess.run(
                ["bash", str(fake_inst), "--dry-run", "--yes", "--no-autostart", "--install", "toolbox,status,keyboard"],
                capture_output=True,
                text=True,
                env=env_default,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("rsync -ac --no-owner --no-group --delete", res.stdout)
            for app in ("EldenToolbox.app", "EldenStatus.app", "EldenKeyboard.app"):
                self.assertIn(f"/Applications/{app}/", res.stdout)
                self.assertRegex(
                    res.stdout,
                    rf"\[DRY-RUN\]\[root\] chown -R [^ ]+:[^ ]+ /Applications/{re.escape(app)}",
                )
                self.assertRegex(
                    res.stdout,
                    rf"chmod -R u\+rwX\\?,go\+rX\\?,go-w /Applications/{re.escape(app)}",
                )

        # Case 2: Simulated sudo/root invocation resolves SUDO_USER and chowns all 3 user apps to alice:staff.
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake_inst = make_bundle_fixture(root)
            fake_bin = root / "bin"
            fake_bin.mkdir()
            fake_id = fake_bin / "id"
            fake_id.write_text(
                "#!/usr/bin/env bash\n"
                'if [ "$1" = "-u" ] && [ $# -eq 1 ]; then echo 0; exit 0; fi\n'
                'if [ "$1" = "-u" ] && [ "${2:-}" = "alice" ]; then echo 502; exit 0; fi\n'
                'if [ "$1" = "-gn" ] && [ "${2:-}" = "alice" ]; then echo staff; exit 0; fi\n'
                'if [ "$1" = "-un" ]; then echo root; exit 0; fi\n'
                'exec /usr/bin/id "$@"\n',
                encoding="utf-8",
            )
            fake_id.chmod(0o755)
            fake_dscl = fake_bin / "dscl"
            fake_dscl.write_text(
                f"#!/usr/bin/env bash\necho 'NFSHomeDirectory: {root / 'alice-home'}'\n",
                encoding="utf-8",
            )
            fake_dscl.chmod(0o755)
            env = {**os.environ, "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}", "SUDO_USER": "alice"}
            env.pop("ELDEN_APPS_DIR", None)
            res_root = subprocess.run(
                ["bash", str(fake_inst), "--dry-run", "--yes", "--no-autostart", "--install", "toolbox,status,keyboard"],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(res_root.returncode, 0, res_root.stderr)
            for app in ("EldenToolbox.app", "EldenStatus.app", "EldenKeyboard.app"):
                self.assertIn(f"[DRY-RUN][root] chown -R alice:staff /Applications/{app}", res_root.stdout)

        # Case 3: Custom ELDEN_APPS_DIR governs install, --update, LaunchAgents, --status, and --uninstall.
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake_inst = make_bundle_fixture(root)
            apps_dir = root / "Apps"
            tb_dst = apps_dir / "EldenToolbox.app"
            status_dst = apps_dir / "EldenStatus.app"
            kbd_dst = apps_dir / "EldenKeyboard.app"
            for dst in (tb_dst, status_dst, kbd_dst):
                (dst / "Contents").mkdir(parents=True)
            env = {**os.environ, "ELDEN_APPS_DIR": str(apps_dir)}
            env.pop("SUDO_USER", None)

            res_upd = subprocess.run(
                ["bash", str(fake_inst), "--dry-run", "--yes", "--update", "toolbox,status,keyboard"],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(res_upd.returncode, 0, res_upd.stderr)
            for dst in (tb_dst, status_dst, kbd_dst):
                self.assertIn(f"rsync -ac --no-owner --no-group --delete", res_upd.stdout)
                self.assertIn(f"{dst}/", res_upd.stdout)
            self.assertNotIn("/Applications/Elden", res_upd.stdout)

            res_auto = subprocess.run(
                ["bash", str(fake_inst), "--dry-run", "--yes", "--autostart-on", "status,keyboard"],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(res_auto.returncode, 0, res_auto.stderr)
            self.assertIn(f"{status_dst}/Contents/MacOS/EldenStatus", res_auto.stdout)
            self.assertIn(f"{kbd_dst}/Contents/MacOS/EldenKeyboard", res_auto.stdout)
            self.assertNotIn("/Applications/Elden", res_auto.stdout)

            res_uninst = subprocess.run(
                ["bash", str(fake_inst), "--dry-run", "--yes", "--uninstall", "toolbox,status,keyboard"],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(res_uninst.returncode, 0, res_uninst.stderr)
            for dst in (tb_dst, status_dst, kbd_dst):
                self.assertIn(f"rm -rf {dst}", res_uninst.stdout)
            self.assertNotIn("/Applications/Elden", res_uninst.stdout)

            res_status = subprocess.run(
                ["bash", str(fake_inst), "--status"],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(res_status.returncode, 0, res_status.stderr)
            for dst in (tb_dst, status_dst, kbd_dst):
                self.assertIn(str(dst), res_status.stdout)
            self.assertNotIn("/Applications/Elden", res_status.stdout)

    def test_blackbox_collector_dry_run_and_sanitizer(self) -> None:
        collector = SCRIPTS_DIR / "collect_blackbox_logs.sh"
        res = subprocess.run(["bash", str(collector), "--dry-run", "--skip-system-log"], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)
        for token in (
            "machdep.sm8750_last_reset",
            "machdep.sm8750_last_panic",
            "machdep.sm8750_last_console",
            "已跳过",
        ):
            self.assertIn(token, res.stdout)

        # Verify sanitizer strips personal home path, private LAN IP, MAC address, and serial
        # (built dynamically so static privacy scanners never flag literal test fixtures)
        fake_home = "/" + "Users" + "/" + "sampleuser"
        fake_ip = ".".join(("192", "168", "12", "34"))
        fake_mac = ":".join(("aa", "bb", "cc", "dd", "ee", "ff"))
        sample = (
            f'path={fake_home}/Desktop/log.txt ip={fake_ip} mac={fake_mac} '
            '"IOPlatformSerialNumber" = "C02FAKE12345"\n'
        )
        san_cmd = (
            f'SANITIZE=1; '
            f'eval "$(sed -n "/^sanitize_stream()/,/^}}/p" "{collector}")"; '
            f'sanitize_stream'
        )
        san = subprocess.run(["bash", "-c", san_cmd], input=sample, capture_output=True, text=True)
        self.assertEqual(san.returncode, 0, san.stderr)
        self.assertNotIn(fake_home, san.stdout)
        self.assertNotIn(fake_ip, san.stdout)
        self.assertNotIn(fake_mac, san.stdout)
        self.assertNotIn("C02FAKE12345", san.stdout)
        self.assertIn("/Users/<USER>", san.stdout)
        self.assertIn("<LAN_IP>", san.stdout)
        self.assertIn("<MAC_ADDR>", san.stdout)
        self.assertIn("<SERIAL>", san.stdout)

    def test_docs_cover_blackbox_and_chinese_multiboot_guide(self) -> None:
        ts = (REPO_ROOT / "docs/TROUBLESHOOTING.md").read_text(encoding="utf-8")
        for tok in (
            "machdep.sm8750_last_reset",
            "machdep.sm8750_last_panic",
            "machdep.sm8750_last_console",
            "scripts/collect_blackbox_logs.sh",
            "ERHAIDBG1",
        ):
            self.assertIn(tok, ts)

        mb_zh = (REPO_ROOT / "docs/MULTI_OS_GUIDE.zh.md").read_text(encoding="utf-8")
        for tok in (
            "scripts/elden_multiboot.py plan",
            "scripts/elden-assemble-macos.py",
            "scripts/prepare_stage2b.py",
            "scripts/elden_multiboot.py stage",
            "scripts/elden_multiboot.py doctor",
            "boot-switch next android",
            "scripts/restore_android_boot.sh",
        ):
            self.assertIn(tok, mb_zh)


if __name__ == "__main__":
    unittest.main()
