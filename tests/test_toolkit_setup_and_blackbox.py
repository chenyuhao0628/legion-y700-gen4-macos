#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit tests for unified toolkit installer, custom/clean-setup account resolution,
Chinese multi-OS guide alignment, and black-box crash log collection."""
from __future__ import annotations

import importlib.util
import os
import plistlib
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
            SCRIPTS_DIR / "elden_screensharing_heal.sh",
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
        for token in (
            "kern.erhai_cpu.thermal_profile=0",
            "kern.erhai_cpu.all_clusters=0",
            "kern.erhai_cpu.min0_khz=0",
            "kern.erhai_cpu.min1_khz=0",
            "kern.erhai_cpu.down_rate_limit_us=1000",
            "machdep.sm8750_gpu_min_mhz=0",
            "machdep.sm8750_gpu_busy_target=750",
            "machdep.sm8750_gpu_max_mhz=0",
        ):
            self.assertIn(token, res_un.stdout)

        res_off = subprocess.run(
            ["bash", str(inst), "--dry-run", "--yes", "--autostart-off", "refreshd"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res_off.returncode, 0, res_off.stderr)
        for token in (
            "kern.erhai_cpu.thermal_profile=0",
            "kern.erhai_cpu.all_clusters=0",
            "kern.erhai_cpu.down_rate_limit_us=1000",
            "machdep.sm8750_gpu_busy_target=750",
            "machdep.sm8750_gpu_max_mhz=0",
        ):
            self.assertIn(token, res_off.stdout)

        res_on = subprocess.run(
            ["bash", str(inst), "--dry-run", "--yes", "--autostart-on", "status,keyboard"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res_on.returncode, 0, res_on.stderr)
        self.assertIn("org.elden.EldenStatus.plist", res_on.stdout)
        self.assertIn("org.elden.EldenKeyboard.plist", res_on.stdout)

    def test_pitfall172_status_disabled_overrides_and_nonfatal_btm_bootstrap(self) -> None:
        inst = TOOLS_DIR / "install_elden_toolkit.sh"
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake_tools = root / "tools"
            (fake_tools / "EldenUnlock/EldenUnlockPlugin.bundle").mkdir(parents=True)
            (fake_tools / "EldenUnlock/EldenAdmin.bundle").mkdir(parents=True)
            (fake_tools / "EldenUnlock/EldenUnlock.app").mkdir(parents=True)
            for fname in ("pam_elden.so", "elden-unlockd", "elden-unlock-ctl", "org.elden.unlockd.plist", "restore_authdb.sh"):
                (fake_tools / "EldenUnlock" / fname).write_text("stub\n", encoding="utf-8")
            fake_inst = fake_tools / "install_elden_toolkit.sh"
            fake_inst.write_bytes(inst.read_bytes())

            daemons_dir = root / "LaunchDaemons"
            daemons_dir.mkdir()
            (daemons_dir / "org.elden.unlockd.plist").write_text("<plist/>", encoding="utf-8")
            (daemons_dir / "org.elden.refreshd.plist").write_text("<plist/>", encoding="utf-8")

            fake_bin = root / "bin"
            fake_bin.mkdir()
            (fake_bin / "launchctl").write_text(
                "#!/usr/bin/env bash\n"
                'if [ "$1" = "print-disabled" ] && [ "$2" = "system" ]; then\n'
                '  echo \'"org.elden.unlockd" => disabled\'\n'
                '  echo \'"org.elden.refreshd" => enabled\'\n'
                "  exit 0\n"
                "fi\n"
                'if [ "$1" = "print-disabled" ]; then exit 0; fi\n'
                'if [ "$1" = "bootstrap" ]; then echo "BTM blocked" >&2; exit 5; fi\n'
                'if [ "$1" = "enable" ]; then exit 0; fi\n'
                'if [ "$1" = "kickstart" ]; then exit 5; fi\n'
                "exit 0\n",
                encoding="utf-8",
            )
            (fake_bin / "launchctl").chmod(0o755)
            (fake_bin / "sudo").write_text('#!/usr/bin/env bash\nexec "$@"\n', encoding="utf-8")
            (fake_bin / "sudo").chmod(0o755)

            env = {
                **os.environ,
                "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
                "ELDEN_LAUNCHD_DAEMONS_DIR": str(daemons_dir),
            }
            env.pop("SUDO_USER", None)

            # 1. --status must distinguish disabled plist (Pitfall #59) from enabled & absent plists.
            res_st = subprocess.run(["bash", str(fake_inst), "--status"], capture_output=True, text=True, env=env)
            self.assertEqual(res_st.returncode, 0, res_st.stderr)
            self.assertIn("Daemon:已禁用", res_st.stdout)
            self.assertIn("Daemon:开", res_st.stdout)

            for app in ("center", "status"):
                for mode in ("on", "off"):
                    result = subprocess.run(
                        ["bash", str(inst), "--yes", "--dry-run", f"--autostart-{mode}", app],
                        env=env, capture_output=True, text=True, check=True,
                    )
                    self.assertNotIn("system/org.elden.", result.stdout)
                    self.assertNotIn("sysctl -w", result.stdout)

    def test_pitfall172_toolkit_repair_preserves_services_and_finishes_batches(self) -> None:
        # Keep the actual argument parser, installer and completion path. Stub every privileged
        # operation and never dispatch a real launchctl or process-management command.
        stubs = r"""
USER_AGENTS_DIR="$fixture/LaunchAgents"
sleep() { :; }
refresh_tcc_csreqs_after_install() { :; }
plutil() {
  local label="$(basename "$4" .plist)"
  if [ "$2" = Label ]; then
    echo "$label"
  elif [ "$label" = org.elden.powerkey-sleep ]; then
    echo /usr/local/libexec/elden-powerkey-sleep
  else
    echo "/usr/local/bin/elden-${label##*.}"
  fi
}
run_as_user() {
  echo "USER $*" >> "$fixture/log"
  case "$1" in
    pgrep) [[ "$*" == *"Helpers/EldenCenter("* ]] ;;
    launchctl) "$@" ;;
    tee) cat >/dev/null ;;
    *) return 0 ;;
  esac
}
run_root() {
  echo "ROOT $*" >> "$fixture/log"
  local dest="${!#}"
  case "$1" in
    launchctl) "$@" ;;
    touch) [[ "$dest" == "$RECEIPTS/"* ]] && touch "$dest" ;;
    install)
      if [[ "$dest" == "$SYSTEM_DAEMONS_DIR/"* || "$dest" == "$RECEIPTS/"* || "$dest" == "$AGENTS_DIR/"* ]]; then
        local src_index=$(($# - 1))
        cp "${!src_index}" "$dest"
      fi ;;
    *) return 0 ;;
  esac
}
launchctl() {
  case "$1" in
    print-disabled)
      if [ "$scenario" = sibling ]; then echo '"org.elden.refreshd" => disabled'; fi
      return 0 ;;
    print)
      local label="${2#system/}"
      [ -f "$fixture/$label" ] || return 113
      cat "$fixture/$label"
      return 0 ;;
    bootstrap)
      if [ "$scenario" = blocked ]; then echo "BTM blocked" >&2; return 5; fi
      local label="$(basename "$3" .plist)"
      local program="$(plutil -extract ProgramArguments.0 raw "$3")"
      local state=running
      if [ "$scenario" = stopped ]; then state=waiting; fi
      echo "state = $state" > "$fixture/$label"
      echo "program = $program" >> "$fixture/$label"
      echo "state = running" >> "$fixture/$label"
      if [ "$scenario" = race ]; then return 5; fi
      return 0 ;;
    enable) [ "$scenario" != denied ] ;;
    kickstart) [ "$scenario" != restart_failed ] ;;
    disable|bootout) return 0 ;;
    *) return 97 ;;
  esac
}
"""
        with tempfile.TemporaryDirectory() as td:
            fixture = Path(td)
            tools = fixture / "Source/EldenCenter.app/Contents/Resources/Toolkit/tools"
            for rel in ("EldenStatus/elden-refreshd", "EldenStatus/elden-npud",
                        "EldenPowerKeySleep/elden-powerkey-sleep", "EldenHaptics/elden-haptic",
                        "EldenOta/elden-ota", "components.json"):
                (tools / rel).parent.mkdir(parents=True, exist_ok=True)
                (tools / rel).touch()
            (tools.parent / "scripts").mkdir()
            (tools.parent / "scripts/elden-ota-files.txt").touch()
            for rel in ("EldenStatus/org.elden.refreshd.plist", "EldenStatus/org.elden.npud.plist",
                        "EldenPowerKeySleep/org.elden.powerkey-sleep.plist", "EldenOta/org.elden.boot-healthy.plist"):
                (tools / rel).write_bytes((TOOLS_DIR / rel).read_bytes())
            installer = tools / "install_elden_toolkit.sh"
            source = (TOOLS_DIR / installer.name).read_text()
            marker = 'if [ -z "$ACTION" ]; then\n  interactive_menu'
            self.assertIn(marker, source)
            installer.write_text(source.replace(marker, stubs + "\n" + marker))
            receipts = fixture / "Receipts"
            daemons = fixture / "LaunchDaemons"
            agents = fixture / "Agents"
            apps = fixture / "Apps"
            for directory in (receipts, daemons, agents, apps):
                directory.mkdir()
            env = dict(os.environ, fixture=td, ELDEN_RECEIPTS_DIR=str(receipts), ELDEN_APPS_DIR=str(apps),
                       ELDEN_LAUNCHD_DAEMONS_DIR=str(daemons), ELDEN_LAUNCHD_AGENTS_DIR=str(agents),
                       ELDEN_SYSTEM_AGENTS_DIR=str(fixture / "SystemAgents"))
            env.pop("SUDO_USER", None)

            def run(scenario, *args, status=0):
                (fixture / "log").touch()
                (fixture / "log").write_text("")
                result = subprocess.run(
                    ["bash", str(installer), "--yes", *args],
                    capture_output=True, text=True, env=dict(env, scenario=scenario),
                )
                self.assertEqual(result.returncode, status, result.stderr + result.stdout)
                if status:
                    self.assertIn("登录项与扩展", result.stderr)
                    self.assertNotIn("操作完成", result.stdout)
                return (fixture / "log").read_text()

            for scenario in ("blocked", "denied", "stopped"):
                (fixture / "org.elden.powerkey-sleep").unlink(missing_ok=True)
                log = run(scenario, "--install", "powerkey", "--update", "haptics", status=3)
                self.assertIn("/usr/local/bin/elden-haptic", log)
                self.assertTrue((receipts / "haptics.json").is_file())
            (fixture / "org.elden.powerkey-sleep").unlink(missing_ok=True)
            log = run("race", "--repair", "powerkey")
            self.assertIn("launchctl bootstrap system", log)
            log = run("restart_failed", "--update", "powerkey", status=3)
            self.assertIn("launchctl kickstart -k system/org.elden.powerkey-sleep", log)

            (receipts / "center.json").touch()
            refresh = daemons / "org.elden.refreshd.plist"
            refresh.write_bytes((tools / "EldenStatus" / refresh.name).read_bytes())
            for action in ("--repair", "--install"):
                (daemons / "org.elden.npud.plist").unlink(missing_ok=True)
                (fixture / "org.elden.npud").unlink(missing_ok=True)
                log = run("sibling", action, "center")
                self.assertIn("launchctl bootstrap system", log)
                self.assertTrue((daemons / "org.elden.npud.plist").is_file())
                self.assertNotIn("system/org.elden.refreshd", log)
                self.assertNotIn("org.elden.EldenCenter", log)
                self.assertNotIn("pkill", log)
                if action == "--repair":
                    self.assertNotIn("launchctl enable", log)
            log = run("healthy", "--repair", "ota")
            self.assertTrue((agents / "org.elden.boot-healthy.plist").is_file())
            self.assertNotIn("launchctl enable", log)

            for plist in (*daemons.glob("*.plist"), *agents.glob("*.plist")):
                plist.unlink()
            run("healthy", "--install", "powerkey,ota,center", "--no-autostart")
            for label in ("powerkey-sleep", "npud", "refreshd", "boot-healthy"):
                self.assertTrue((receipts / f"org.elden.{label}.no-autostart").is_file())
            log = run("healthy", "--repair", "powerkey,ota,center")
            self.assertNotIn("launchctl enable", log)
            self.assertNotIn("launchctl bootstrap", log)
            self.assertFalse(any(daemons.iterdir()))
            self.assertFalse(any(agents.iterdir()))

            # A factory image uses its own one-shot agent, including after a manual re-enable.
            built_in = fixture / "SystemAgents/org.erhai.boot-healthy.plist"
            built_in.parent.mkdir()
            built_in.touch()
            log = run("healthy", "--repair", "ota")
            self.assertNotIn("launchctl enable", log)
            log = run("healthy", "--autostart-on", "ota")
            self.assertIn("launchctl enable gui/", log)
            self.assertIn("/org.erhai.boot-healthy", log)
            self.assertFalse(any(agents.iterdir()))

    def test_pitfall172_unlock_page_routes_through_host(self) -> None:
        settings = (TOOLS_DIR / "EldenUnlock/Settings/EldenUnlock.swift").read_text()
        button = settings.split('Button("打开 EldenCenter 组件页")')[1].split(".buttonStyle")[0]
        self.assertIn('org.elden.EldenCenter.openCenterUI', button)
        self.assertNotIn('org.elden.EldenCenter.activateUI', button)
        self.assertIn('object: "tools"', button)
        self.assertIn('config.arguments = ["--section", "tools"]', button)
        host = (TOOLS_DIR / "EldenStatus/EldenStatus.swift").read_text()
        self.assertIn("openCenterUI(section: EldenStatusMain.initialSection)", host)
        self.assertIn("openCenterUI(section: note.object as? String)", host)
        self.assertIn('args.append(contentsOf: ["--section", section])', host)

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

    def test_toolkit_installer_tcc_csreq_renewal(self) -> None:
        import contextlib
        import platform
        import shutil
        import sqlite3

        inst = TOOLS_DIR / "install_elden_toolkit.sh"
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake_tools = root / "tools"
            kbd_src = fake_tools / "EldenKeyboard/EldenKeyboard.app"
            (kbd_src / "Contents/MacOS").mkdir(parents=True)
            (kbd_src / "Contents/Info.plist").write_text(
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
                '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
                '<plist version="1.0"><dict>'
                '<key>CFBundleExecutable</key><string>EldenKeyboard</string>'
                '<key>CFBundleIdentifier</key><string>org.elden.EldenKeyboard</string>'
                '<key>CFBundlePackageType</key><string>APPL</string>'
                '</dict></plist>\n',
                encoding="utf-8",
            )
            fake_inst = fake_tools / "install_elden_toolkit.sh"
            fake_inst.write_bytes(inst.read_bytes())

            apps_dir = root / "Apps"
            env_dry = {**os.environ, "ELDEN_APPS_DIR": str(apps_dir)}
            env_dry.pop("SUDO_USER", None)
            res_dry = subprocess.run(
                ["bash", str(fake_inst), "--dry-run", "--yes", "--update", "keyboard"],
                capture_output=True,
                text=True,
                env=env_dry,
            )
            self.assertEqual(res_dry.returncode, 0, res_dry.stderr)
            if platform.system() == "Darwin":
                self.assertIn("refresh existing TCC grants (auth_value=2 only)", res_dry.stdout)
                self.assertIn(f"{apps_dir}/EldenKeyboard.app", res_dry.stdout)

                # Live host SQLite + codesign/csreq check: updates ONLY pre-authorized auth_value=2 rows.
                kbd_bin = kbd_src / "Contents/MacOS/EldenKeyboard"
                shutil.copyfile("/usr/bin/true", kbd_bin)
                kbd_bin.chmod(0o755)
                subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(kbd_src)], check=True)

                tcc_db = root / "TCC.db"
                old_blob = bytes.fromhex("FADE0C0000000028000000010000000800000014" + "11" * 20)
                other_blob = bytes.fromhex("FADE0C0000000028000000010000000800000014" + "22" * 20)
                with contextlib.closing(sqlite3.connect(tcc_db)) as con:
                    with con:
                        con.execute(
                            "CREATE TABLE access ("
                            "service TEXT NOT NULL, client TEXT NOT NULL, client_type INTEGER NOT NULL, "
                            "auth_value INTEGER NOT NULL, auth_reason INTEGER NOT NULL, auth_version INTEGER NOT NULL, "
                            "csreq BLOB, indirect_object_identifier TEXT NOT NULL DEFAULT 'UNUSED', "
                            "last_modified INTEGER NOT NULL DEFAULT 0, "
                            "PRIMARY KEY (service, client, client_type, indirect_object_identifier))"
                        )
                        con.executemany(
                            "INSERT INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq) "
                            "VALUES (?, ?, 0, ?, 4, 1, ?)",
                            [
                                ("kTCCServiceAccessibility", "org.elden.EldenKeyboard", 2, old_blob),
                                ("kTCCServiceListenEvent", "org.elden.EldenKeyboard", 0, old_blob),
                                ("kTCCServiceAccessibility", "com.example.Other", 2, other_blob),
                            ],
                        )

                fake_bin = root / "bin"
                fake_bin.mkdir()
                for shim_name, body in (
                    ("sudo", '#!/usr/bin/env bash\nexec "$@"\n'),
                    ("chown", '#!/usr/bin/env bash\nexit 0\n'),
                ):
                    p = fake_bin / shim_name
                    p.write_text(body, encoding="utf-8")
                    p.chmod(0o755)

                env_live = {
                    **os.environ,
                    "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
                    "ELDEN_APPS_DIR": str(apps_dir),
                    "ELDEN_TCC_DBS": str(tcc_db),
                }
                env_live.pop("SUDO_USER", None)
                res_live = subprocess.run(
                    ["bash", str(fake_inst), "--yes", "--update", "keyboard"],
                    capture_output=True,
                    text=True,
                    env=env_live,
                )
                self.assertEqual(res_live.returncode, 0, res_live.stderr + res_live.stdout)
                self.assertIn("已同步 1 条既有 TCC 授权签名", res_live.stdout)

                with contextlib.closing(sqlite3.connect(tcc_db)) as con:
                    rows = {
                        (svc, cli): (val, blob)
                        for svc, cli, val, blob in con.execute(
                            "SELECT service, client, auth_value, csreq FROM access"
                        )
                    }
                self.assertEqual(len(rows), 3)
                # Granted row refreshed to new valid CSMAGIC_REQUIREMENT blob
                val_ax, blob_ax = rows[("kTCCServiceAccessibility", "org.elden.EldenKeyboard")]
                self.assertEqual(val_ax, 2)
                self.assertNotEqual(blob_ax, old_blob)
                self.assertTrue(blob_ax.startswith(bytes.fromhex("FADE0C00")))
                # Denied row untouched (never escalates or alters non-granted rows)
                self.assertEqual(rows[("kTCCServiceListenEvent", "org.elden.EldenKeyboard")], (0, old_blob))
                # Unrelated app untouched
                self.assertEqual(rows[("kTCCServiceAccessibility", "com.example.Other")], (2, other_blob))

                # Re-running with identical binary is a no-op (0 rows updated)
                res_again = subprocess.run(
                    ["bash", str(fake_inst), "--yes", "--update", "keyboard"],
                    capture_output=True,
                    text=True,
                    env=env_live,
                )
                self.assertEqual(res_again.returncode, 0, res_again.stderr + res_again.stdout)
                self.assertNotIn("已同步", res_again.stdout)

    def test_blackbox_collector_dry_run_and_sanitizer(self) -> None:
        collector = SCRIPTS_DIR / "collect_blackbox_logs.sh"
        private_dir = "/" + "Users/" + "sampleuser/example-host.local"
        res = subprocess.run(
            ["bash", str(collector), "--dry-run", "--skip-system-log", "--out", private_dir],
            capture_output=True, encoding="utf-8",
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertNotIn("sampleuser", res.stdout)
        self.assertNotIn("example-host", res.stdout)
        for token in (
            "machdep.sm8750_last_reset",
            "machdep.sm8750_last_panic",
            "machdep.sm8750_last_console",
            "powerkey-lock-sleep.txt",
            "screen-sharing.txt",
            "Screen Sharing",
            "ScreensharingAgent",
            "autoLoginUser",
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

    def test_blackbox_wake_handoff_log_window(self) -> None:
        collector = SCRIPTS_DIR / "collect_blackbox_logs.sh"
        def preview(*args):
            return subprocess.check_output(["bash", str(collector), "--dry-run", *args], text=True)

        default = preview()
        self.assertIn("log show --last 10m", default)
        self.assertIn("最近 60 分钟电源键", default)
        explicit = preview("--minutes", "7")
        self.assertIn("log show --last 7m", explicit)
        self.assertIn("最近 7 分钟电源键", explicit)
        self.assertNotIn("分钟电源键", preview("--skip-system-log"))

    def test_blackbox_collector_flags_third_party_loginwindow_agents(self) -> None:
        collector = SCRIPTS_DIR / "collect_blackbox_logs.sh"
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            # UTF-8 XML plist declaring LoginWindow
            (d / "com.example.remote.agent.plist").write_text(
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                '<plist version="1.0"><dict>'
                "<key>LimitLoadToSessionType</key><array>"
                "<string>Aqua</string><string>LoginWindow</string>"
                "</array></dict></plist>\n",
                encoding="utf-8",
            )
            # UTF-16LE (with BOM) XML plist declaring LoginWindow
            utf16_xml = (
                '<?xml version="1.0" encoding="UTF-16"?>\n'
                '<plist version="1.0"><dict><key>LimitLoadToSessionType</key><array>'
                "<string>Aqua</string><string>LoginWindow</string></array></dict></plist>\n"
            )
            (d / "com.example.utf16le.agent.plist").write_bytes(utf16_xml.encode("utf-16"))
            # UTF-16BE (with BOM) XML plist declaring LoginWindow
            (d / "com.example.utf16be.agent.plist").write_bytes(b"\xfe\xff" + utf16_xml.encode("utf-16-be"))
            # Binary plist declaring LoginWindow
            (d / "com.example.bplist.agent.plist").write_bytes(
                plistlib.dumps({"LimitLoadToSessionType": ["Aqua", "LoginWindow"]}, fmt=plistlib.FMT_BINARY)
            )
            # UTF-16LE Aqua-only plist must NOT be flagged
            utf16_aqua = (
                '<?xml version="1.0" encoding="UTF-16"?>\n'
                '<plist version="1.0"><dict><key>LimitLoadToSessionType</key>'
                "<string>Aqua</string></dict></plist>\n"
            )
            (d / "com.example.utf16aqua.plist").write_bytes(utf16_aqua.encode("utf-16"))
            # UTF-8 Aqua-only plist whose Label contains "LoginWindow" must NOT be flagged
            (d / "com.example.aquaonly.plist").write_text(
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                '<plist version="1.0"><dict>'
                "<key>Label</key><string>com.example.LoginWindow.helper</string>"
                "<key>LimitLoadToSessionType</key><string>Aqua</string>"
                "</dict></plist>\n",
                encoding="utf-8",
            )
            # Large LoginWindow plist (>128 KiB payload after session key) must still be caught under pipefail
            big_arg = "A" * 200000
            (d / "com.example.large.loginwindow.plist").write_text(
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                '<plist version="1.0"><dict>'
                "<key>LimitLoadToSessionType</key><string>LoginWindow</string>"
                f"<key>ProgramArguments</key><array><string>{big_arg}</string></array>"
                "</dict></plist>\n",
                encoding="utf-8",
            )
            # First-party org.elden.* agent must NOT be flagged
            (d / "org.elden.boot-healthy.plist").write_text(
                "<plist><dict><key>LimitLoadToSessionType</key><string>LoginWindow</string></dict></plist>\n",
                encoding="utf-8",
            )
            audit_cmd = (
                f'set -euo pipefail; '
                f'eval "$(sed -n "/^audit_loginwindow_agents()/,/^}}/p" "{collector.as_posix()}")"; '
                f'audit_loginwindow_agents "{d.as_posix()}"'
            )
            res = subprocess.run(["bash", "-c", audit_cmd], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr)
            for fname in (
                "com.example.remote.agent.plist",
                "com.example.utf16le.agent.plist",
                "com.example.utf16be.agent.plist",
                "com.example.bplist.agent.plist",
                "com.example.large.loginwindow.plist",
            ):
                self.assertIn(
                    f"[WARN] Third-party LoginWindow LaunchAgent (Pitfall #157): {fname}",
                    res.stdout,
                )
            self.assertNotIn("[SKIP]", res.stdout)
            self.assertNotIn("com.example.utf16aqua.plist", res.stdout)
            self.assertNotIn("com.example.aquaonly.plist", res.stdout)
            self.assertNotIn("org.elden.boot-healthy.plist", res.stdout)

        # Unparseable/corrupt plist must emit [SKIP] and suppress [OK]
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            (d / "com.example.corrupt.utf16.plist").write_bytes(b"\xff\xfe<\x00p\x00l\x00i\x00s\x00t\x00")
            audit_cmd = (
                f'set -euo pipefail; '
                f'eval "$(sed -n "/^audit_loginwindow_agents()/,/^}}/p" "{collector.as_posix()}")"; '
                f'audit_loginwindow_agents "{d.as_posix()}"'
            )
            res = subprocess.run(["bash", "-c", audit_cmd], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("[SKIP]", res.stdout)
            self.assertIn("com.example.corrupt.utf16.plist", res.stdout)
            self.assertNotIn("[OK]", res.stdout)

        # When plutil is available (macOS primary path), python3 MUST NOT be invoked at all,
        # preventing /usr/bin/python3 CLT stub prompts on tablets without Xcode CLT.
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            d = root / "agents"
            fake_bin = root / "bin"
            py_log = root / "py_called.log"
            d.mkdir()
            fake_bin.mkdir()
            (d / "com.example.plutilfirst.loginwindow.plist").write_bytes(
                plistlib.dumps({"LimitLoadToSessionType": ["Aqua", "LoginWindow"]}, fmt=plistlib.FMT_BINARY)
            )
            (d / "com.example.plutilfirst.aqua.plist").write_bytes(
                plistlib.dumps({"LimitLoadToSessionType": "Aqua"}, fmt=plistlib.FMT_XML)
            )
            (d / "com.example.plutilfirst.nosession.plist").write_bytes(
                plistlib.dumps({"Label": "com.example.LoginWindow.helper"}, fmt=plistlib.FMT_XML)
            )
            stub_py = fake_bin / "python3"
            stub_py.write_text(
                f"#!/bin/sh\necho invoked >> \"{py_log.as_posix()}\"\n"
                "echo 'xcrun: error: invalid active developer path' >&2\nexit 1\n",
                encoding="utf-8",
            )
            stub_py.chmod(0o755)
            fake_plutil = fake_bin / "plutil"
            fake_plutil.write_text(
                "#!/bin/sh\n"
                'exec "$REAL_PY" - "$@" <<\'PY\'\n'
                "import plistlib, sys\n"
                "args = sys.argv[1:]\n"
                "if args[:2] == ['-lint', '-s']:\n"
                "    plistlib.loads(open(args[2], 'rb').read())\n"
                "    sys.exit(0)\n"
                "if args[:3] == ['-convert', 'xml1', '-o'] and args[3] == '-':\n"
                "    sys.stdout.buffer.write(plistlib.dumps(plistlib.loads(open(args[4], 'rb').read()), fmt=plistlib.FMT_XML))\n"
                "    sys.exit(0)\n"
                "if args[:1] == ['-extract'] and args[2:4] == ['xml1', '-o'] and args[4] == '-':\n"
                "    doc = plistlib.loads(open(args[5], 'rb').read())\n"
                "    key = args[1]\n"
                "    if key not in doc:\n"
                "        sys.exit(1)\n"
                "    sys.stdout.buffer.write(plistlib.dumps(doc[key], fmt=plistlib.FMT_XML))\n"
                "    sys.exit(0)\n"
                "sys.exit(2)\n"
                "PY\n",
                encoding="utf-8",
            )
            fake_plutil.chmod(0o755)
            env = os.environ.copy()
            env["REAL_PY"] = sys.executable
            env["PATH"] = f"{fake_bin.as_posix()}:{env.get('PATH', '')}"
            audit_cmd = (
                f'set -euo pipefail; '
                f'eval "$(sed -n "/^audit_loginwindow_agents()/,/^}}/p" "{collector.as_posix()}")"; '
                f'audit_loginwindow_agents "{d.as_posix()}"'
            )
            res = subprocess.run(["bash", "-c", audit_cmd], capture_output=True, text=True, env=env)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn(
                "[WARN] Third-party LoginWindow LaunchAgent (Pitfall #157): com.example.plutilfirst.loginwindow.plist",
                res.stdout,
            )
            self.assertNotIn("com.example.plutilfirst.aqua.plist", res.stdout)
            self.assertNotIn("com.example.plutilfirst.nosession.plist", res.stdout)
            self.assertNotIn("[SKIP]", res.stdout)
            self.assertFalse(py_log.exists(), "python3 must not be invoked when plutil succeeds")

        status_src = (TOOLS_DIR / "EldenStatus/EldenStatus.swift").read_text(encoding="utf-8")
        daemon_src = (TOOLS_DIR / "EldenStatus/elden-refreshd.swift").read_text(encoding="utf-8")
        self.assertIn("wifiLowLatencyChanged", status_src)
        self.assertIn("wifi_low_latency_dispatched", status_src)
        self.assertIn("已下发", status_src)
        self.assertIn("wifi_low_latency_dispatched", daemon_src)
        self.assertIn("WifiLowLatencyController", daemon_src)
        self.assertIn("machdep.sm8750_wifi_ps", daemon_src)

    def test_docs_cover_blackbox_and_chinese_multiboot_guide(self) -> None:
        ts = (REPO_ROOT / "docs/TROUBLESHOOTING.md").read_text(encoding="utf-8")
        for tok in (
            "machdep.sm8750_last_reset",
            "machdep.sm8750_last_panic",
            "machdep.sm8750_last_console",
            "scripts/collect_blackbox_logs.sh",
            "scripts/elden_screensharing_heal.sh --check",
            "scripts/elden_screensharing_heal.sh --heal",
            "notifyutil -p com.apple.screensharing.agent.launchd",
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


class TestScreenSharing(unittest.TestCase):
    # Shell functions replace only the OS probes. Exercise the actual parsers and
    # record every launchctl write, including unexpected targets and ordering.
    MOCKS = r"""
exec 3>&1
stat() { [ "$*" = "-f %u /dev/console" ] && [ "$FAIL" != stat ] && echo "$CONSOLE"; }
ps() {
  [ "$*" = "$PS_ARGS" ] && [ "$FAIL" != ps ] && echo "$PROCESSES"
}
launchctl() {
  case "$1" in
    print-disabled)
      [ "$2" = "gui/$CONSOLE" ] || return 2
      echo '"com.apple.screensharing.agent.other" => disabled'
      echo "\"com.apple.screensharing.agent\" => $DISABLED"
      ;;
    print)
      echo "PROBE $*" >&3
      [ "$LOADED" = yes ] || return 1
      echo "$JOB"
      ;;
    *) echo "WRITE $*" >&3 ;;
  esac
  [ "$1" != "$FAIL" ]
}
"""
    DAEMON = "0 00:08 /usr/libexec/screensharingd"
    TARGET = "gui/501/com.apple.screensharing.agent"

    def run_helper(self, *args, processes=DAEMON, uid="501", disabled="enabled",
                   code=0, writes=(), fail="", loaded=True, plist=""):
        res = subprocess.run(
            ["bash", "-c", self.MOCKS + 'source "$0" "$@"',
             (SCRIPTS_DIR / "elden_screensharing_heal.sh").as_posix(), *args],
            env=dict(os.environ, PROCESSES=processes, CONSOLE=uid, DISABLED=disabled, FAIL=fail,
                     PS_ARGS="-Aww -o uid=,etime=,comm=", JOB="", LOADED="yes" if loaded else "no",
                     ELDEN_SCREENSHARING_AGENT_PLIST=plist),
            capture_output=True, encoding="utf-8",
        )
        self.assertEqual(res.returncode, code, res.stdout + res.stderr)
        actual = [line[6:] for line in res.stdout.splitlines() if line.startswith("WRITE ")]
        self.assertEqual(actual, [
            f"bootstrap gui/{uid} {plist}" if cmd == "bootstrap" else f"{cmd} gui/{uid}/com.apple.screensharing.agent"
            for cmd in writes
        ])
        return res.stdout + res.stderr

    def test_skips_login_window_system_accounts_and_idle(self):
        for uid in ("0", "root", "499"):
            with self.subTest(uid=uid):
                self.assertIn("skip", self.run_helper("--heal", uid=uid, fail="print-disabled"))
        self.assertIn("idle", self.run_helper("--heal", processes="501 05:00 ScreensharingAgent",
                                              disabled="disabled"))

    def test_healthy_or_same_second_preserves_agent_even_if_disabled(self):
        for elapsed in ("00:00", "00:08"):
            procs = self.DAEMON + f"\n501 {elapsed} /System/Library/CoreServices/ScreensharingAgent"
            with self.subTest(elapsed=elapsed):
                self.assertIn("正常", self.run_helper("--heal", processes=procs))
                self.assertIn("disabled=yes", self.run_helper("--heal", processes=procs,
                                                            disabled="true", code=1))

    def test_missing_agent_ignores_other_sessions(self):
        procs = self.DAEMON + "\n0 00:01 ScreensharingAgent\n502 00:01 ScreensharingAgent"
        self.assertIn("missing", self.run_helper("--check", processes=procs, code=1))
        self.assertIn("missing", self.run_helper("--heal", processes=procs, writes=["kickstart -k"]))
        self.run_helper("--heal", uid="500", disabled="disabled", writes=["enable", "kickstart -k"])

    def test_requires_root_daemon_and_exact_executable_name(self):
        for procs in ("501 00:01 screensharingd", "  0  00:01 /Applications/Fake screensharingd"):
            with self.subTest(processes=procs):
                self.assertIn("idle", self.run_helper("--heal", processes=procs))
        procs = self.DAEMON + "\n  501  00:01 /Applications/Fake ScreensharingAgent"
        self.assertIn("missing", self.run_helper("--check", processes=procs, code=1))

    def test_newest_instances_win_in_either_order(self):
        daemon = "    0   00:08 /System/Remote Management/screensharingd"
        old_daemon = "    0   01-02:03:04 screensharingd"
        agent = "  501   00:04 /System/Remote Management/ScreensharingAgent"
        old_agent = "  501   00:10 ScreensharingAgent"
        for reverse in (False, True):
            with self.subTest(reverse=reverse):
                rows = [daemon, old_daemon, old_agent]
                if reverse:
                    rows.reverse()
                self.assertIn("stale", self.run_helper("--heal", processes="\n".join(rows),
                                                      writes=["kickstart -k"]))
                agents = [old_agent, agent] if reverse else [agent, old_agent]
                rows = [daemon, "502 00:01 screensharingd", *agents]
                self.assertIn("正常", self.run_helper("--heal", processes="\n".join(rows)))

    def test_stale_agent_and_disabled_repair_order(self):
        self.run_helper("--heal", processes=self.DAEMON + "\n501 00:09 ScreensharingAgent",
                        writes=["kickstart -k"])
        for elapsed in ("00:09", "01:00:00", "1-00:00:00"):
            with self.subTest(elapsed=elapsed):
                procs = self.DAEMON + f"\n501 {elapsed} ScreensharingAgent"
                self.assertIn("stale", self.run_helper("--heal", processes=procs, disabled="disabled",
                                                      writes=["enable", "kickstart -k"]))

    def test_check_and_dry_run_are_read_only(self):
        self.assertEqual(self.run_helper(code=1), self.run_helper("--check", code=1))
        for args in (("--check", "--dry-run"), ("--dry-run", "--check")):
            self.assertNotIn("[DRY-RUN]", self.run_helper(*args, code=2))
        self.assertIn("disabled=yes", self.run_helper("--check", disabled="disabled", code=1))
        for args in (("--dry-run",), ("--heal", "--dry-run")):
            with self.subTest(args=args):
                out = self.run_helper(*args, disabled="disabled", code=1)
                self.assertIn(f"[DRY-RUN] launchctl enable {self.TARGET}", out)
                self.assertIn(f"[DRY-RUN] launchctl kickstart -k {self.TARGET}", out)

    def test_disabled_unloaded_agent_bootstrap_and_preview(self):
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / "Screen Sharing.plist"
            path.touch()
            plist = path.as_posix()
            options = dict(disabled="disabled", loaded=False, plist=plist)
            out = self.run_helper("--heal", **options, writes=["enable", "bootstrap", "kickstart -k"])
            preview = self.run_helper("--heal", "--dry-run", **options, code=1)
            for output, prefix in ((out, "WRITE"), (preview, "[DRY-RUN] launchctl")):
                calls = [line for line in output.splitlines() if line.startswith((prefix, "PROBE"))]
                self.assertEqual(calls, [
                    f"{prefix} enable {self.TARGET}",
                    f"PROBE print {self.TARGET}",
                    f"{prefix} bootstrap gui/501 {plist}",
                    f"{prefix} kickstart -k {self.TARGET}",
                ])
            out = self.run_helper("--heal", **options, fail="bootstrap", code=2, writes=["enable", "bootstrap"])
            self.assertIn("注销", out)
            out = self.run_helper("--heal", loaded=False, plist=(Path(td) / "absent.plist").as_posix(), code=2)
            self.assertIn("找不到系统 plist", out)

    def test_probe_and_launchctl_failures(self):
        self.run_helper("--check", "--heal", code=2)
        self.run_helper("--heal", fail="stat", code=2)
        self.run_helper("--heal", uid="unknown", code=2)
        self.run_helper("--heal", fail="print-disabled", code=2)
        self.run_helper("--heal", fail="ps", code=2)
        self.run_helper("--heal", processes=self.DAEMON + "\n501 ? ScreensharingAgent", code=2)
        self.run_helper("--heal", fail="enable", disabled="disabled", code=2, writes=["enable"])
        self.run_helper("--heal", fail="kickstart", code=2, writes=["kickstart -k"])

    def run_collector(self, job, uid="501", login="", raw="", processes=""):
        mocks = self.MOCKS + r"""
defaults() { [ -n "$LOGIN" ] && echo "$LOGIN"; }
pgrep() {
  [ -n "$RAW" ] || return 1
  echo "42 $RAW"
  echo "43 screensharingd"
  echo "44 Fake screensharingd"
  echo "45 Fake ScreensharingAgent"
}
sysctl() { :; }
dmesg() { :; }
nvram() { :; }
sw_vers() { :; }
ioreg() { :; }
pmset() { :; }
ls() { :; }
tar() { :; }
source "$0" --out report --skip-system-log --no-sanitize
"""
        with tempfile.TemporaryDirectory() as td:
            res = subprocess.run(
                ["bash", "-c", mocks, (SCRIPTS_DIR / "collect_blackbox_logs.sh").as_posix()],
                cwd=td, capture_output=True, encoding="utf-8",
                env=dict(os.environ, SUDO_USER="root", CONSOLE=uid, LOGIN=login, JOB=job,
                         DISABLED="disabled", FAIL="", RAW=raw, PROCESSES=processes, LOADED="yes",
                         PS_ARGS="-ww -p 42,43,44,45 -o pid=,uid=,etime=,comm="),
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertNotIn("WRITE ", res.stdout)
            if uid == "0":
                self.assertNotIn("PROBE print gui/", res.stdout)
            return (Path(td) / "report/screen-sharing.txt").read_text(encoding="utf-8")

    def test_blackbox_sharing_report_only_emits_safe_fields(self):
        secret = "sampleuser"
        host = "example-host.local"
        ip = ".".join(("192", "168", "12", "34"))
        home = "/" + "Users/" + secret
        job = ("state = running\nruns = 7\nlast exit code = 0\n"
               f"com.apple.notifyd.matching = {host}\nthrottle interval = 10 seconds\n"
               f"program = {home}/ScreensharingAgent --address {ip}\n")
        processes = (f"   42   501   01:23 {home}/Remote Management/ScreensharingAgent\n"
                     "43 0 00:08 screensharingd\n44 0 00:05 Fake screensharingd\n"
                     "45 501 00:02 /Applications/Fake ScreensharingAgent")
        report = self.run_collector(job, login=secret, raw=f"{home}/ScreensharingAgent {host} {ip}",
                                    processes=processes)
        for value in (secret, host, ip, "agent.other", "44 0", "45 501"):
            self.assertNotIn(value, report)
        for value in ("system/com.apple.screensharing", self.TARGET, "state = running", "runs = 7",
                      "last exit code = 0", "com.apple.notifyd.matching", "throttle interval = 10",
                      '"com.apple.screensharing.agent" => disabled', "autoLoginUser = true",
                      "42 501 01:23 ScreensharingAgent", "43 0 00:08 screensharingd"):
            self.assertIn(value, report)

    def test_blackbox_launchd_backoff_without_login_or_processes(self):
        job = ("state = spawn scheduled\nlast exit code = 78: EX_CONFIG example-host.local\n"
               "minimum runtime = 10 seconds\nsuccessive crashes = 3\n"
               "minimum runtime = sampleuser\nsuccessive crashes = example-host.local\n")
        report = self.run_collector(job, uid="0")
        for line in ("autoLoginUser = false", "state = spawn scheduled", "last exit code = 78",
                     "minimum runtime = 10", "successive crashes = 3", "console user unavailable"):
            self.assertIn(line, report.splitlines())
        for value in ("gui/", "EX_CONFIG", "example-host", "sampleuser"):
            self.assertNotIn(value, report)
        self.assertTrue(report.rstrip().endswith("=== PID UID ELAPSED COMMAND ==="))

    def test_no_unbraced_var_before_non_ascii_for_macos_bash32(self):
        # macOS stock /bin/bash 3.2 treats high UTF-8 bytes immediately after $var as part of
        # the variable name, causing `unbound variable` under `set -u` (e.g. `$target，`).
        for rel in ("elden_screensharing_heal.sh", "collect_blackbox_logs.sh"):
            text = (SCRIPTS_DIR / rel).read_text(encoding="utf-8")
            bad = re.findall(r"\$[A-Za-z_][A-Za-z0-9_]*[^\x00-\x7f]", text)
            self.assertEqual(bad, [], f"{rel}: unbraced $var before non-ASCII breaks macOS Bash 3.2: {bad}")


if __name__ == "__main__":
    unittest.main()
