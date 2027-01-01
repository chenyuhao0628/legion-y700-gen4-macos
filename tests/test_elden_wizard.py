#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Offline unit & dry-run E2E tests for unified one-click wizard (elden.py)."""
from __future__ import annotations

import hashlib
import io
import json
import os
import shutil
import subprocess
import re
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock
from firehose_fixture import make_loader

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))
if str(REPO_ROOT / "scripts") not in sys.path:
    sys.path.insert(0, str(REPO_ROOT / "scripts"))

import elden as wiz  # noqa: E402
from elden_wizard import firehose, host, network, releases, toolkit, upstream  # noqa: E402


class TestEldenWizardCore(unittest.TestCase):
    def test_firehose_checks_elf_and_protocol_before_staging(self):
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / "prog_firehose_ddr.elf"
            for content, hint in (
                (b"not an ELF", "ELF"),
                (make_loader()[:60], "加载段"),
                (make_loader(elf64=True)[:-1], "加载段"),
                (make_loader(entry=0x2000), "入口"),
                (make_loader(b"unrelated ELF"), "协议"),
                (make_loader("LinuxLoader".encode("utf-16le")), "LinuxLoader"),
            ):
                with self.subTest(hint=hint):
                    path.write_bytes(content)
                    report = firehose.inspect_firehose(path)
                    self.assertFalse(report["ok"])
                    self.assertIn(hint, report["error"])
                    self.assertIn("xbl_s_devprg_ns.melf", report["error"])
                    with self.assertRaises(ValueError):
                        firehose.stage_firehose_for_qdl(path, Path(td), dry_run=True)

    def test_firehose_rechecks_replaced_file_before_qdl(self):
        import elden_restore

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            path = root / "loader"
            stage = root / "stage"
            data = make_loader(elf64=True) + b"second image"
            path.write_bytes(data)
            staged = stage / firehose.stage_firehose_for_qdl(path, stage, dry_run=False)
            path.write_bytes(make_loader(b"LinuxLoader"))
            with self.assertRaisesRegex(ValueError, "LinuxLoader"):
                firehose.stage_firehose_for_qdl(path, stage, dry_run=False)
            self.assertEqual(staged.read_bytes(), data)

            run = mock.Mock()
            with self.assertRaisesRegex(ValueError, "LinuxLoader"):
                wiz.read_9008_backup(wiz.WizardState(work_dir=td), path, slot="a", qdl="qdl",
                                     dry_run=False, run=run, progress=mock.Mock())
            run.assert_not_called()
            xml = stage / "restore.xml"
            xml.write_text("<data/>", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "LinuxLoader"):
                elden_restore.execute_plan(xml, config=wiz.DEFAULT_CONFIG, qdl="qdl", firehose=path,
                                           serial="", flash=True, run=run)
            self.assertFalse(any(call.args[0][0] == "qdl" for call in run.call_args_list))

    def test_firehose_prompt_retries_after_invalid_cached_choice(self):
        with tempfile.TemporaryDirectory() as td:
            bad = Path(td) / "bad"
            bad.write_bytes(make_loader(b"LinuxLoader"))
            good = Path(td) / "devprg"
            good.write_bytes(make_loader())
            state = wiz.WizardState(work_dir=td, firehose_path=str(bad))
            with mock.patch("builtins.input", side_effect=["", str(good)]), redirect_stdout(io.StringIO()) as log:
                selected = wiz.ask_firehose("Firehose", state, dry_run=False)
            self.assertIn("LinuxLoader", log.getvalue())
            self.assertEqual(selected, good.resolve())
            self.assertEqual(state.firehose_path, str(good.resolve()))

    def test_clean_dragged_path(self):
        self.assertIsNone(wiz.clean_dragged_path("   "))
        with tempfile.TemporaryDirectory() as td:
            spaced = Path(td) / "My Backup Dir"
            spaced.mkdir()
            escaped = str(spaced).replace(" ", r"\ ")
            self.assertEqual(wiz.clean_dragged_path(escaped), spaced.resolve())
            self.assertEqual(wiz.clean_dragged_path(f"'{spaced}'"), spaced.resolve())
            self.assertEqual(wiz.clean_dragged_path(f'"{spaced}"'), spaced.resolve())

    def test_wizard_state_persistence_and_resume(self):
        with tempfile.TemporaryDirectory() as td:
            wd = Path(td)
            st = wiz.WizardState.load(wd)
            st.slot = "b"
            st.last_os_preset = "android-linux-macos"
            st.mark_step("backup_done")
            st.mark_step("backup_done")  # idempotent
            st.mark_step("assemble_done")

            reloaded = wiz.WizardState.load(wd)
            self.assertEqual(reloaded.slot, "b")
            self.assertEqual(reloaded.last_os_preset, "android-linux-macos")
            self.assertEqual(reloaded.completed_steps, ["backup_done", "assemble_done"])

            # Corrupt JSON falls back cleanly AND emits a stderr warning instead of failing silently
            (wd / "wizard_state.json").write_text("{corrupt", encoding="utf-8")
            err_buf = io.StringIO()
            with redirect_stderr(err_buf):
                recovered = wiz.WizardState.load(wd)
            self.assertEqual(recovered.slot, "a")
            self.assertIn("wizard_state.json", err_buf.getvalue())

            # Dirty field types (null / non-str paths) must also warn & reset cleanly instead of raising TypeError
            for bad_payload in (
                {"slot": "b", "disk_img": "/tmp/x/volumes/disk.img", "root_inventory": None},
                {"slot": "b", "disk_img": 123},
                {"slot": "b", "unlocked_bl": "yes"},
                {"slot": "b", "completed_steps": ["ok", 42]},
            ):
                (wd / "wizard_state.json").write_text(json.dumps(bad_payload), encoding="utf-8")
                err_buf = io.StringIO()
                with redirect_stderr(err_buf):
                    recovered = wiz.WizardState.load(wd)
                self.assertEqual(recovered.slot, "a")
                self.assertFalse(recovered.unlocked_bl)
                self.assertIn("wizard_state.json", err_buf.getvalue())

    def test_sync_status_locates_packaged_or_local_build(self):
        with tempfile.TemporaryDirectory() as td, mock.patch.object(toolkit, "REPO_ROOT", Path(td)):
            run = mock.Mock()
            with self.assertRaises(FileNotFoundError):
                toolkit.sync_status("tablet.local", run=run, dry_run=False)
            run.assert_not_called()
            for rel in ("build/EldenStatus.app", "EldenStatus.app"):
                app = Path(td) / "tools/EldenStatus" / rel
                exe = app / "Contents/MacOS/EldenStatus"
                exe.parent.mkdir(parents=True)
                exe.touch()
                toolkit.sync_status("tablet.local", run=run, dry_run=False)
                self.assertEqual(run.call_count, 2)
                rsync_cmd, ssh_cmd = [call.args[0] for call in run.call_args_list]
                self.assertEqual(rsync_cmd[-2:], [f"{app}/", "tablet.local:/Applications/EldenStatus.app/"])
                self.assertEqual(ssh_cmd[:2], ["ssh", "tablet.local"])
                self.assertIn("Elden Local Code Signing", ssh_cmd[2])
                run.reset_mock()

    def test_full_toolkit_sync_is_independent_of_status_app(self):
        with tempfile.TemporaryDirectory() as td, mock.patch.object(wiz, "REPO_ROOT", Path(td)):
            (Path(td) / "README-TOOLKIT.md").touch()
            state = wiz.WizardState(work_dir=td)
            with (mock.patch.object(wiz, "ask_text", return_value="tablet.local"),
                  mock.patch.object(wiz, "ask_yes_no", return_value=True),
                  mock.patch.object(wiz, "run_cmd") as run, redirect_stdout(io.StringIO())):
                self.assertEqual(wiz.flow_toolkit_sync(state, {"os": "Darwin"}), 0)
            self.assertEqual(run.call_count, 2)
            transfer, menu = [call.args[0] for call in run.call_args_list]
            self.assertIn("elden.py", transfer)
            self.assertIn("tools", transfer)
            self.assertIn("--delete", transfer)
            self.assertIn("install_elden_toolkit.sh", menu[-1])

    def test_avb_route_classification(self):
        r0 = wiz.classify_boot_avb_route({"pubkey_sha1": wiz.AOSP_TESTKEY_PUB_SHA1, "rollback_index": 0, "passed": True})
        self.assertEqual(r0["route"], "route1_aosp_rb0")
        self.assertTrue(r0["locked_bl_direct"])
        self.assertFalse(r0["needs_oem_resign"])

        r73 = wiz.classify_boot_avb_route({"pubkey_sha1": wiz.AOSP_TESTKEY_PUB_SHA1, "rollback_index": 1738713600, "passed": True})
        self.assertEqual(r73["route"], "route1_aosp_nonzero_rb")
        self.assertTrue(r73["locked_bl_direct"])

        r259 = wiz.classify_boot_avb_route({"pubkey_sha1": "8fcb864f" + "0" * 32, "rollback_index": 1738713600, "passed": False})
        self.assertEqual(r259["route"], "oem_key_259_or_358")
        self.assertTrue(r259["needs_oem_resign"])

    def test_cli_tablet_installer_blocks_unsigned_corrupt_stock_boot_in_locked_bl(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            bad_boot = root / "corrupt_boot_a.img"
            bad_boot.write_bytes(b"NOT_AN_AVB_BOOT")
            st = wiz.WizardState(work_dir=td, slot="a", stock_boot=str(bad_boot))
            out_buf = io.StringIO()
            with (
                mock.patch.object(wiz, "ask_choice", return_value="a"),
                mock.patch.object(wiz, "ask_firehose", return_value=None),
                mock.patch.object(wiz, "ask_yes_no", side_effect=[True, True]),
                mock.patch.object(wiz, "ask_path", return_value=bad_boot),
                mock.patch.object(wiz, "run_cmd") as run_cmd,
                redirect_stdout(out_buf),
            ):
                rc = wiz.flow_tablet_installer(st, {"os": "Darwin", "tools": {}}, dry_run=False)
            self.assertEqual(rc, 1)
            self.assertIn("缺少可识别的 AVB 签名路线", out_buf.getvalue())
            run_cmd.assert_not_called()

            # PC first-install CLI flow must also block unsigned/corrupt stock_boot before firmware/20GB assembly
            from _gpt_fixtures import make_gpt4, make_synthetic_stock_lun0_gpt

            gpt0 = root / "gpt_main0.bin"
            gpt0.write_bytes(make_synthetic_stock_lun0_gpt())
            gpt4 = root / "gpt_main4.bin"
            make_gpt4(gpt4, "a")
            st_pc = wiz.WizardState(
                work_dir=td, slot="a", gpt_main0=str(gpt0), gpt_main4=str(gpt4), stock_boot=str(bad_boot),
            )
            out_pc = io.StringIO()
            with (
                mock.patch.object(wiz, "ask_choice", side_effect=["android-macos", "a"]),
                mock.patch.object(wiz, "ask_firehose", return_value=None),
                mock.patch.object(wiz, "ask_yes_no", side_effect=[True, True]),
                mock.patch.object(wiz, "ask_path", side_effect=[gpt0, bad_boot, gpt4]),
                mock.patch.object(wiz, "ensure_prebuilt_archives") as fetch_pb,
                mock.patch.object(wiz, "run_cmd") as run_cmd_pc,
                redirect_stdout(out_pc),
            ):
                rc_pc = wiz.flow_first_install(
                    st_pc,
                    {"os": "Darwin", "supported_host": True, "missing_pack": [], "missing_assemble": [], "tools": {}},
                    dry_run=False,
                )
            self.assertEqual(rc_pc, 1)
            self.assertIn("缺少可识别的 AVB 签名路线", out_pc.getvalue())
            fetch_pb.assert_not_called()
            run_cmd_pc.assert_not_called()

    def test_p1_a_read_9008_backup_allows_unexpanded_userdata_and_preserves_boot(self):
        """P1-A: Unexpanded 3rd-party ROM userdata (sda1..sda15 intact, sda16 last_lba > last_usable)
        must still back up LUN4 gpt_main4.bin and boot_{slot}.img while leaving state.gpt_main0 blank."""
        import struct
        import elden_gpt_carve as gpt
        from _gpt_fixtures import make_gpt4, make_synthetic_android_v4_boot, make_synthetic_stock_lun0_gpt

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            state = wiz.WizardState(work_dir=td)
            fh = root / "loader"
            fh.write_bytes(make_loader())

            # Build stock LUN0 GPT then push sda16 userdata last_lba past last_usable_lba (Issue #69)
            stock_pri = bytearray(make_synthetic_stock_lun0_gpt())
            info0 = gpt.inspect_lun0_gpt(bytes(stock_pri))
            esz = info0["num_entries"] * info0["entry_size"]
            p16_off = 2 * gpt.SECTOR_SIZE + 15 * gpt.GPT_ENTRY_SIZE
            struct.pack_into("<Q", stock_pri, p16_off + 40, info0["last_usable_lba"] + 10000)
            gpt._refresh_gpt_crc(stock_pri, 2 * gpt.SECTOR_SIZE, gpt.SECTOR_SIZE, esz)
            # Construct matching backup GPT mirror
            bak = bytearray(stock_pri[2 * gpt.SECTOR_SIZE : 6 * gpt.SECTOR_SIZE])
            hdr = bytearray(stock_pri[gpt.SECTOR_SIZE : 2 * gpt.SECTOR_SIZE])
            struct.pack_into("<QQ", hdr, 24, info0["backup_lba"], 1)
            struct.pack_into("<Q", hdr, 72, info0["last_usable_lba"] + 1)
            bak_blob = bak + hdr
            gpt._refresh_gpt_crc(bak_blob, 0, 4 * gpt.SECTOR_SIZE, esz)

            def fake_read(cmd, *, cwd, **kwargs):
                if "0/0+6" in cmd:
                    (cwd / "gpt_main0.bin").write_bytes(bytes(stock_pri))
                    make_gpt4(cwd / "gpt_main4.bin", "a")
                else:
                    (cwd / "gpt_backup0.bin").write_bytes(bytes(bak_blob))
                    (cwd / "boot_b_head.bin").write_bytes(bytes(4096))
                    with (cwd / "boot_a.img").open("wb") as stream:
                        stream.write(make_synthetic_android_v4_boot()[0])
                        stream.truncate(96 << 20)

            bdir = wiz.read_9008_backup(state, fh, slot="a", qdl="qdl", dry_run=False,
                                        run=fake_read, progress=lambda *_: None)
            meta = json.loads((bdir / "backup_meta.json").read_text(encoding="utf-8"))
            self.assertFalse(meta["partition_overlap"])
            self.assertIn("userdata 分区范围超出可用空间", meta["lun0_range_error"])
            self.assertEqual(state.gpt_main0, "")
            self.assertEqual(state.gpt_backup0, "")
            self.assertEqual(Path(state.gpt_main4), bdir / "gpt_main4.bin")
            self.assertEqual(Path(state.stock_boot), bdir / "boot_a.img")
            self.assertTrue(Path(state.stock_boot).is_file())
            self.assertEqual(state.slot, "a")

    def test_p2_b_cli_tablet_installer_boot_rescue_and_oem_resign(self):
        """P2-B: CLI flow_tablet_installer auto-rescues stock Android seed boot and supports
        .259/.358 zero-downgrade OEM testkey resign without exiting to manual Stage A instructions."""
        import struct
        from _gpt_fixtures import make_gpt4, make_synthetic_android_v4_boot

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            wd = root / "work"
            bdir = wd / "backups/20261231-000001-orig"
            bdir.mkdir(parents=True)
            # 1. Local intact stock Android boot (~36 MiB) for rescue
            stock_v4, _ = make_synthetic_android_v4_boot()
            rescue = bdir / "boot_a.img"
            with rescue.open("wb") as f:
                f.write(stock_v4)
                f.truncate(36 << 20)

            # 2. Seedless macOS single UEFI boot selected as current boot_a.img
            uefi_k = bytearray(8192)
            uefi_k[56:60] = b"ARMd"
            uefi_k[128 : 128 + len(b"UEFI SHIM armed")] = b"UEFI SHIM armed"
            hdr = bytearray(4096)
            struct.pack_into("<8sIIII", hdr, 0, b"ANDROID!", len(uefi_k), 0, 0, 1584)
            struct.pack_into("<I", hdr, 40, 4)
            single_boot = root / "single_uefi_boot_a.img"
            single_boot.write_bytes(bytes(hdr) + bytes(uefi_k))

            gpt4 = root / "gpt_main4.bin"
            make_gpt4(gpt4, "a")
            fake_inst = root / "elden-installer-gki-v4.img"
            fake_inst.write_bytes(b"INST")
            fake_key = root / "testkey.pem"
            fake_key.write_bytes(b"KEY")

            # Subtest 1: auto-rescue passes --android-seed-boot <rescue>
            st1 = wiz.WizardState(work_dir=str(wd), slot="a", stock_boot=str(single_boot), gpt_main4=str(gpt4))
            captured_cmds: list[list[str]] = []
            with (
                mock.patch.object(wiz, "ask_choice", return_value="a"),
                mock.patch.object(wiz, "ask_firehose", return_value=None),
                mock.patch.object(wiz, "ask_yes_no", side_effect=[True, True]),
                mock.patch.object(wiz, "ask_path", side_effect=[single_boot, gpt4]),
                mock.patch.object(wiz, "inspect_stock_boot", return_value={"pubkey_sha1": wiz.AOSP_TESTKEY_PUB_SHA1, "rollback_index": 0, "passed": True}),
                mock.patch.object(wiz, "ensure_on_device_installer_image", return_value=fake_inst),
                mock.patch.object(wiz, "ensure_aosp_testkey", return_value=fake_key),
                mock.patch.object(wiz, "run_cmd", side_effect=lambda cmd, **kw: captured_cmds.append(list(cmd))),
                redirect_stdout(io.StringIO()) as out1,
            ):
                rc1 = wiz.flow_tablet_installer(st1, {"os": "Darwin", "tools": {}}, dry_run=False)
            self.assertEqual(rc1, 0)
            self.assertIn("自动救援", out1.getvalue())
            prep_cmd = captured_cmds[0]
            self.assertIn("--android-seed-boot", prep_cmd)
            self.assertEqual(Path(prep_cmd[prep_cmd.index("--android-seed-boot") + 1]).resolve(), rescue.resolve())

            # Subtest 2: .259/.358 OEM boot in locked BL runs stage_oem_resign_installer_bundle directly
            vb = root / "vbmeta_a.img"
            vb.write_bytes(b"VBMETA")
            abl = root / "abl_testkey.elf"
            abl.write_bytes(b"\x7fELF" + b"\x00" * 64)
            st2 = wiz.WizardState(work_dir=str(wd), slot="a", stock_boot=str(rescue), gpt_main4=str(gpt4))
            oem_helper_res = {
                "needed": True,
                "stock_vbmeta": str(vb),
                "testkey_abl": str(abl),
                "auto_found_abl": str(abl),
                "abl_ok": True,
                "abl_msg": "ok",
            }
            with (
                mock.patch.object(wiz, "ask_choice", side_effect=["a", "oem_resign"]),
                mock.patch.object(wiz, "ask_firehose", return_value=None),
                mock.patch.object(wiz, "ask_yes_no", return_value=True),
                mock.patch.object(wiz, "ask_path", side_effect=[rescue, gpt4]),
                mock.patch.object(wiz, "inspect_stock_boot", return_value={"pubkey_sha1": "8fcb864f" + "0" * 32, "rollback_index": 1738713600, "passed": False}),
                mock.patch.object(wiz, "ensure_on_device_installer_image", return_value=fake_inst),
                mock.patch.object(wiz, "ensure_aosp_testkey", return_value=fake_key),
                mock.patch.object(wiz, "inspect_files_oem_resign_helper", return_value=oem_helper_res),
                mock.patch.object(wiz, "stage_oem_resign_installer_bundle", return_value={"qdl_xml": {"flash_xml": "flash_testkey_chain_lun4.xml"}}) as stage_oem,
                redirect_stdout(io.StringIO()) as out2,
            ):
                rc2 = wiz.flow_tablet_installer(st2, {"os": "Darwin", "tools": {}}, dry_run=False)
            self.assertEqual(rc2, 0)
            stage_oem.assert_called_once()
            self.assertIn("免降级三分区绿锁替换链", out2.getvalue())

    def test_select_prebuilt_release_assets(self):
        rel = {
            "tag_name": "v1.0.0-elden",
            "assets": [
                {"name": n, "browser_download_url": f"https://example.invalid/{n}"}
                for n in wiz.PREBUILT_REQUIRED_FILES
            ],
        }
        picked = wiz.select_prebuilt_release_assets(rel)
        self.assertEqual(set(picked.keys()), set(wiz.PREBUILT_REQUIRED_FILES))

        rel_bad = {"tag_name": "v1.0.0-elden", "assets": [{"name": "PREBUILT-SHA256SUMS", "browser_download_url": "x"}]}
        with self.assertRaises(RuntimeError):
            wiz.select_prebuilt_release_assets(rel_bad)

        # Incomplete GitHub Latest Release payload must propagate RuntimeError rather than silently falling back to "latest"
        from elden_wizard import releases as wiz_releases
        with tempfile.TemporaryDirectory() as td:
            st = wiz.WizardState(work_dir=td, mirror_mode="direct")

            class _FakeResp:
                def __enter__(self):
                    return self

                def __exit__(self, *a):
                    return False

                def read(self):
                    return json.dumps(rel_bad).encode("utf-8")

            fake_opener = mock.Mock()
            fake_opener.open.return_value = _FakeResp()
            with mock.patch.object(wiz_releases, "_build_url_opener", return_value=fake_opener):
                with self.assertRaisesRegex(RuntimeError, "缺少预编译包文件"):
                    wiz.ensure_prebuilt_archives(st, dry_run=False)

    def test_mirror_url_rewriting_proxy_env_and_sku_helper(self):
        raw_url = "https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases/download/v1.0.0-elden/PREBUILT-SHA256SUMS"
        self.assertEqual(wiz.rewrite_github_url(raw_url, "direct"), raw_url)
        self.assertEqual(wiz.rewrite_github_url(raw_url, "ghproxy_org"), "https://gh-proxy.org/" + raw_url)
        self.assertEqual(wiz.rewrite_github_url(raw_url, "wget_la"), "https://wget.la/" + raw_url)
        self.assertEqual(wiz.rewrite_github_url(raw_url, "hk_ghproxy"), "https://hk.gh-proxy.org/" + raw_url)
        self.assertEqual(
            wiz.rewrite_github_url(raw_url, "custom", "gh.example.com"),
            "https://gh.example.com/" + raw_url,
        )
        # Non-GitHub URLs are left untouched
        other = "https://updates.cdn-apple.com/test.ipsw"
        self.assertEqual(wiz.rewrite_github_url(other, "ghproxy_org"), other)

        with tempfile.TemporaryDirectory() as td:
            st = wiz.WizardState.load(Path(td))
            st.mirror_mode = "proxy"
            st.proxy_url = "http://127.0.0.1:7890"
            env = wiz.build_network_env(st)
            self.assertEqual(env["HTTPS_PROXY"], "http://127.0.0.1:7890")
            self.assertEqual(env["HTTP_PROXY"], "http://127.0.0.1:7890")

        self.assertEqual(wiz.sku_gb_from_gpt_info({"total_sectors": 123871232}), 512)
        self.assertEqual(wiz.sku_gb_from_gpt_info({"total_sectors": 61935616}), 256)
        self.assertEqual(wiz.sku_gb_from_gpt_info({"total_sectors": 247742464}), 1024)
        self.assertFalse(wiz.verify_aosp_testkey_pem(b"not a pem key"))

    def test_command_builders_match_real_cli_contracts(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            # 1. Fresh macOS assemble command
            cmd_mac = wiz.build_assemble_cmd(
                host_os="Darwin",
                prebuilt_dir=p / "pb",
                upstream_dir=p / "up",
                fw_dir=p / "fw",
                work_dir=p / "w",
                disk_size_mib=320000,
                user="y700",
                password="pw",
                gpu_ws_reserve_mib=1024,
                use_sudo=False,
            )
            self.assertIn("elden-assemble-macos.py", " ".join(cmd_mac))
            self.assertIn("--disk-size-mib", cmd_mac)
            self.assertIn("320000", cmd_mac)
            self.assertIn("--gpu-ws-reserve-mib", cmd_mac)

            # 2. Fast incremental OTA update assemble command (Linux host)
            cmd_upd = wiz.build_assemble_cmd(
                host_os="Linux",
                prebuilt_dir=p / "pb",
                upstream_dir=p / "up",
                fw_dir=p / "fw",
                work_dir=p / "w",
                existing_disk=p / "disk.img",
                existing_root_inventory=p / "root-inventory.json",
            )
            self.assertIn("elden-assemble-linux.py", " ".join(cmd_upd))
            self.assertIn("--existing-disk", cmd_upd)
            self.assertIn("--existing-root-inventory", cmd_upd)
            self.assertNotIn("--disk-size-mib", cmd_upd)

            # 3. Multiboot stage command (with 3K picker + touch.bin + B-slot)
            cmd_mb = wiz.build_multiboot_stage_cmd(
                preset="android-linux-macos",
                gpt_main0=p / "gpt0.bin",
                prebuilt_boot_archive=p / "elden-prebuilt-boot.tar.zst",
                out_dir=p / "bundle",
                android_boot=p / "boot_b.img",
                avb_key=p / "testkey.pem",
                boot_bin=p / "BOOT.BIN",
                touch_fw=p / "novatek_ts_csot_3k_fw.bin",
                android_gib=128,
                linux_gib=96,
                shared_gib=32,
                slot="b",
                gpt4=p / "gpt4.bin",
            )
            self.assertIn("--theme", cmd_mb)
            self.assertIn("picker", cmd_mb)
            self.assertIn("--touch-fw", cmd_mb)
            self.assertIn("--slot", cmd_mb)
            self.assertIn("b", cmd_mb)
            self.assertIn("--gpt4", cmd_mb)
            self.assertIn("--shared-gib", cmd_mb)

            # 4. Restore Android command with OEM flag
            cmd_res = wiz.build_restore_cmd(
                stock_boot=p / "boot_a.img",
                gpt_main0=p / "gpt0.bin",
                gpt_backup0=p / "gpt0_bak.bin",
                allow_stock_oem=True,
                dry_run=True,
            )
            self.assertIn("--allow-stock-oem", cmd_res)
            self.assertIn("--dry-run", cmd_res)
            self.assertIn("--restore-gpt", cmd_res)

    def test_dry_run_interactive_install_update_and_restore(self):
        with tempfile.TemporaryDirectory() as td:
            wd = Path(td) / "work"
            st = wiz.WizardState.load(wd)
            fake_env = {
                "os": "Darwin",
                "arch": "arm64",
                "is_wsl": False,
                "has_kvm": False,
                "python_version": "3.12.0",
                "tools": {"git": "/usr/bin/git", "zstd": "/opt/bin/zstd", "mmd": "/opt/bin/mmd", "mcopy": "/opt/bin/mcopy", "qdl": "/opt/bin/qdl", "clang": "/usr/bin/clang"},
                "missing_assemble": [],
                "missing_pack": [],
                "missing_flash": [],
                "assembler_script": str(REPO_ROOT / "scripts/elden-assemble-macos.py"),
                "install_hint": "brew install zstd mtools",
                "supported_host": True,
            }

            # 1. Dry-run dual-boot install
            install_answers = iter([
                "1",                        # preset: android-macos
                "1",                        # slot: a
                str(wd / "prog_firehose_ddr.elf"),
                "y",                        # already backed up
                str(wd / "gpt_main0.bin"),
                str(wd / "boot_a.img"),
                str(wd / "gpt_main4.bin"),
                str(wd / "fw"),
                "",                         # skip sensors_pack
                "1",                        # 16 GB RAM
                "128",                      # android_gib
                "n",                        # no shared partition
                "y700",                     # macOS user
                "123456",                   # macOS password
            ])
            buf = io.StringIO()
            with mock.patch("builtins.input", side_effect=lambda _p="": next(install_answers)), redirect_stdout(buf):
                rc = wiz.flow_first_install(st, fake_env, dry_run=True)
            self.assertEqual(rc, 0)
            out = buf.getvalue()
            self.assertIn("elden_multiboot.py", out)
            self.assertIn("--gpt4", out)
            self.assertIn("elden-assemble-macos.py", out)
            self.assertIn("prepare_stage2b.py", out)
            self.assertIn("qdl -n -s ufs", out)

            # 2. Dry-run one-click OTA update
            upd_answers = iter([
                "",                         # reuse fw_dir
                "",                         # reuse disk_img
                "",                         # reuse root_inventory
                "1",                        # Wi-Fi SSH
                "y700@tablet.local",        # host
                "y",                        # reboot after apply
            ])
            buf2 = io.StringIO()
            with mock.patch("builtins.input", side_effect=lambda _p="": next(upd_answers)), redirect_stdout(buf2):
                rc2 = wiz.flow_one_click_update(st, fake_env, dry_run=True)
            self.assertEqual(rc2, 0)
            out2 = buf2.getvalue()
            self.assertIn("--existing-disk", out2)
            self.assertIn("ota_push.sh", out2)
            self.assertIn("--reboot", out2)

            # 3. Dry-run restore Android (isolate from host ../elden-9008 to match clean CI runners)
            res_answers = iter([
                "",                         # reuse stock_boot
                "y",                        # restore GPT
                "",                         # reuse gpt_main0
                "",                         # skip backup gpt
                "",                         # reuse dry-run firehose from state
            ])
            buf3 = io.StringIO()
            with (
                mock.patch.object(wiz, "auto_discover_firehose", return_value=None),
                mock.patch("builtins.input", side_effect=lambda _p="": next(res_answers)),
                redirect_stdout(buf3),
            ):
                rc3 = wiz.flow_restore_android(st, dry_run=True)
            self.assertEqual(rc3, 0)
            self.assertIn("restore_android_boot.sh", buf3.getvalue())

    def test_check_env_cli_and_privacy_spdx(self):
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = wiz.main(["--check-env"])
        self.assertEqual(rc, 0)
        parsed = json.loads(buf.getvalue())
        self.assertIn("os", parsed)
        self.assertIn("tools", parsed)

        import check_docs_and_pitfalls as cdp

        for fpath in (
            REPO_ROOT / "elden.py",
            REPO_ROOT / "Elden一键向导.command",
            REPO_ROOT / "scripts/elden_runtime.py",
            REPO_ROOT / "tools/EldenOta/elden-self-update.py",
            Path(__file__),
        ):
            txt = fpath.read_text(encoding="utf-8")
            self.assertIn("SPDX-License-Identifier: BSD-2-Clause-Patent", txt, f"Missing SPDX in {fpath}")
            for pat, desc in cdp.PRIVACY_GENERIC_PATTERNS:
                self.assertIsNone(pat.search(txt), f"Privacy leak ({desc}) in {fpath}")
            for tok in set(re.findall(r"[A-Za-z0-9_./:-]{3,}", txt)):
                h = hashlib.sha256(tok.encode("utf-8")).hexdigest()[:16]
                self.assertNotIn(h, cdp.PRIVACY_TOKEN_SHA256_PREFIXES, f"Redlined token in {fpath}")

    def test_tablet_self_updater_firmware_collection_and_diskless_cmd(self):
        import importlib.util

        spec = importlib.util.spec_from_file_location(
            "elden_self_update", REPO_ROOT / "tools/EldenOta/elden-self-update.py"
        )
        assert spec and spec.loader
        su = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(su)

        with tempfile.TemporaryDirectory() as td:
            tdir = Path(td)
            fw_root = tdir / "Library/Firmware"
            for fname, rels in su.TABLET_FW_LAYOUT.items():
                p = fw_root / rels[0]
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(b"FW-" + fname.encode())
            out_fw = tdir / "staged"
            got = su.collect_local_tablet_firmware(fw_root, out_fw)
            self.assertEqual(len(got), 10)
            self.assertTrue((out_fw / "novatek_ts_csot_3k_fw.bin").is_file())
            self.assertTrue((out_fw / "aw882xx_acf.bin").is_file())

            scan_dir = tdir / "scan"
            scan_dir.mkdir()
            (scan_dir / "disk.json").write_text("{}\n", encoding="utf-8")
            (scan_dir / "root-inventory.json").write_text("{}\n", encoding="utf-8")
            (scan_dir / "apple.trustcache").write_bytes(b"TC")
            cmd = su.build_diskless_assemble_cmd(
                prebuilt_dir=tdir / "pb",
                upstream_dir=tdir / "up",
                fw_dir=out_fw,
                work_dir=tdir / "w",
                scan_dir=scan_dir,
                apple_cache=tdir / "ac",
            )
            self.assertIn("--existing-disk-json", cmd)
            self.assertIn("--existing-root-inventory", cmd)
            self.assertIn("--existing-apple-trustcache", cmd)
            self.assertNotIn("--existing-disk", cmd)

            # Live store-seed calibration: Linux-style disk.json (no size_mib, 142290 MiB -> d300e221)
            # auto-calibrates to 512GB live tablet (458472 MiB -> 2cf08905) and rejects mismatched root UUID.
            self.assertEqual(su.shngseed2_prefix(458472 << 20), "2cf08905")
            self.assertEqual(su.shngseed2_prefix(142290 << 20), "d300e221")
            (scan_dir / "disk.json").write_text(
                json.dumps(
                    {
                        "main": {
                            "offset": 1074790400,
                            "size": (142289 << 20) - 1074790400,
                            "volumes": [{"role": 1, "uuid": "A1F403C5-3F35-493E-9265-223E2549ECF9"}],
                        }
                    }
                ),
                encoding="utf-8",
            )
            cal_dir = su.calibrate_scan_dir_for_live_tablet(
                scan_dir,
                tdir / "scan-cal",
                {
                    "total_bytes": 458472 << 20,
                    "size_mib": 458472,
                    "root_uuid": "A1F403C5-3F35-493E-9265-223E2549ECF9",
                    "seed": "2cf08905",
                },
            )
            cal_json = json.loads((cal_dir / "disk.json").read_text(encoding="utf-8"))
            self.assertEqual(cal_json["size_mib"], 458472)
            self.assertEqual(cal_json["main"]["offset"] + cal_json["main"]["size"], 458471 << 20)
            with self.assertRaises(ValueError):
                su.calibrate_scan_dir_for_live_tablet(
                    scan_dir,
                    tdir / "scan-bad-uuid",
                    {
                        "total_bytes": 458472 << 20,
                        "size_mib": 458472,
                        "root_uuid": "00000000-0000-0000-0000-000000000000",
                        "seed": "2cf08905",
                    },
                )

    def test_pitfall120_legacy_scan_and_old_calibration_keep_backup_gpt(self):
        import runpy
        from elden_gpt_carve import scan_disk_bytes

        updater = runpy.run_path(str(REPO_ROOT / "tools/EldenOta/elden-self-update.py"))
        calibrate = updater["calibrate_scan_dir_for_live_tablet"]
        disk_bytes = 197353 << 20
        main = {"offset": 1074790400, "size": 205863780352}
        live = {"total_bytes": disk_bytes, "size_mib": 197353, "root_uuid": "", "seed": "5bb7dfa7"}
        self.assertEqual(scan_disk_bytes({"main": main}), disk_bytes)
        self.assertEqual(updater["shngseed2_prefix"](disk_bytes), live["seed"])
        expected = {"size_mib": 197353, "main": main}
        overgrown = {**main, "size": main["size"] + (1 << 20)}
        with tempfile.TemporaryDirectory() as td:
            src = Path(td) / "scan"
            out = Path(td) / "calibrated"
            src.mkdir()
            for idx, layout in enumerate(({"main": main}, {"size_mib": 197353, "main": overgrown})):
                (src / "disk.json").write_text(json.dumps(layout))
                (src / "root-inventory.json").write_text(json.dumps({"id": idx}))
                self.assertEqual(calibrate(src, out, live), out)
                self.assertEqual(json.loads((src / "disk.json").read_text()), layout)
                self.assertEqual(json.loads((out / "disk.json").read_text()), expected)
                self.assertEqual(json.loads((out / "root-inventory.json").read_text()), {"id": idx})
                self.assertEqual(calibrate(out, Path(td) / "unused", live), out)

    def test_single_os_bundle_uses_carved_disk_geometry_and_actual_payloads(self):
        from _gpt_fixtures import make_synthetic_stock_lun0_gpt
        from multiboot.gpt_planner import carve_multiboot_gpt

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            primary = make_synthetic_stock_lun0_gpt()
            (root / "gpt.bin").write_bytes(primary)
            plan = root / "plan"
            bundle = root / "bundle"
            bundle.mkdir()
            subprocess.run([sys.executable, str(wiz.SCRIPTS_DIR / "elden_gpt_carve.py"),
                            "--gpt-main", str(root / "gpt.bin"), "--out-dir", str(plan)],
                           capture_output=True, check=True)
            spec = json.loads((plan / "layout_summary.json").read_text())["macos"]
            self.assertEqual(wiz.macos_disk_geometry(plan, 256, dry_run=False),
                             (spec["disk_size_mib"], spec["num_sectors"]))
            for name in ("esp.fat", "macos_nvram.img", "disk.sparse", "disk-header.sparse", "boot-elden-esp-signed.img"):
                (bundle / name).write_bytes(b"fixture")
            xmls = wiz.stage_single_os_bundle(plan, bundle, dry_run=False, run=wiz.run_cmd)
            self.assertEqual(xmls, ["flash_gpt0_macos.xml", "flash_stage2b_full.xml"])
            self.assertTrue((bundle / "layout_summary.json").is_file())
            (plan / "gpt0_macos_backup.bin").unlink()
            with self.assertRaises(FileNotFoundError):
                wiz.stage_single_os_bundle(plan, bundle, dry_run=False, run=wiz.run_cmd)
            multi = carve_multiboot_gpt(primary, ("macos", "android"))["layout"]
            (plan / "layout_summary.json").write_text(json.dumps(multi))
            part = multi["by_name"]["macos"]
            self.assertEqual(wiz.macos_disk_geometry(plan, 512, dry_run=False),
                             (part["macos_disk_size_mib"], part["num_sectors"]))

    def test_relocated_boot_a_matches_verified_xml_and_corrupt_lun4_fails(self):
        from _gpt_fixtures import make_gpt4
        from test_on_device_installer import PREP, CFG
        import elden_gpt_carve as gpt

        with tempfile.TemporaryDirectory() as td:
            table = Path(td) / "gpt_main4.bin"
            xml = Path(td) / "install.xml"
            make_gpt4(table, "a", boot_a_start=130000)
            PREP.write_boot_a_only_xml(xml, "installer.img", CFG, slot="a", gpt4=table)
            cmd = wiz.verify_installer_xml_cmd(xml, table)
            res = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn('start_sector="130000"', xml.read_text())
            make_gpt4(table, "a")
            self.assertNotEqual(subprocess.run(cmd, capture_output=True).returncode, 0)
            for off in (4096 + 56, 8192 + 32):
                data = bytearray(table.read_bytes())
                data[off] ^= 1
                table.write_bytes(data)
                with self.assertRaisesRegex(ValueError, "CRC32"):
                    gpt.read_lun4_entries(table)
                make_gpt4(table, "a")

    def test_bootloop_backup_keeps_diagnostics_without_picking_standby(self):
        import elden_gpt_carve as gpt
        from _gpt_fixtures import make_gpt4, make_synthetic_stock_lun0_gpt

        with tempfile.TemporaryDirectory() as td:
            state = wiz.WizardState(work_dir=td)
            fh = Path(td) / "loader"
            fh.write_bytes(make_loader())
            pair = gpt.carve_lun0_gpt(make_synthetic_stock_lun0_gpt(), userdata_gib=64)

            def read(cmd, *, cwd, dry_run=False):
                self.assertNotIn("write", cmd)
                if "0/0+6" in cmd:
                    (cwd / "gpt_main0.bin").write_bytes(pair["primary_blob"])
                    make_gpt4(cwd / "gpt_main4.bin", "a", unbootable=True)
                else:
                    self.assertEqual(cmd.count("read"), 1)
                    (cwd / "gpt_backup0.bin").write_bytes(pair["backup_blob"])

            with self.assertRaisesRegex(ValueError, "unbootable"):
                wiz.read_9008_backup(state, fh, slot="b", qdl="qdl", dry_run=False,
                                     run=read, progress=lambda *_: None)
            report = next(Path(td).glob("backups/*/diagnosis.json"))
            self.assertTrue(json.loads(report.read_bytes())["slots"]["boot_a"]["unbootable"])
            self.assertTrue((report.parent / "gpt_backup0.bin").is_file())
            self.assertFalse(state.stock_boot)

    def test_slot_b_backup_and_restore_share_verified_geometry(self):
        import elden_gpt_carve as gpt
        import elden_restore
        from _gpt_fixtures import make_gpt4, make_synthetic_android_v4_boot, make_synthetic_stock_lun0_gpt

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            state = wiz.WizardState(work_dir=td)
            fh = root / "loader"
            fh.write_bytes(make_loader())
            carved = gpt.carve_lun0_gpt(make_synthetic_stock_lun0_gpt())
            backup_start = carved["layout"]["backup_gpt_start_lba"]

            def read(cmd, *, cwd, **kwargs):
                self.assertIn("-R", cmd)
                self.assertNotIn("write", cmd)
                if "0/0+6" in cmd:
                    (cwd / "gpt_main0.bin").write_bytes(carved["primary_blob"])
                    make_gpt4(cwd / "gpt_main4.bin", "b")
                else:
                    self.assertIn("4/213318+24576", cmd)
                    self.assertIn("4/113318+1", cmd)
                    self.assertIn(f"0/{backup_start}+5", cmd)
                    (cwd / "gpt_backup0.bin").write_bytes(carved["backup_blob"])
                    (cwd / "boot_a_head.bin").write_bytes(bytes(4096))
                    with (cwd / "boot_b.img").open("wb") as stream:
                        stream.write(make_synthetic_android_v4_boot()[0])
                        stream.truncate(96 << 20)

            folder = wiz.read_9008_backup(state, fh, slot="a", qdl="qdl", dry_run=False,
                                          run=read, progress=lambda *_: None)
            self.assertEqual(wiz.WizardState.load(root).slot, "b")
            stock, lun4 = Path(state.stock_boot), Path(state.gpt_main4)
            self.assertTrue(wiz.inactive_slot_is_blank(stock, lun4, "b"))
            self.assertFalse(wiz.inactive_slot_is_blank(stock, lun4, "a"))
            (folder / "boot_a_head.bin").write_bytes(b"unrecognized" + bytes(4084))
            self.assertFalse(wiz.inactive_slot_is_blank(stock, lun4, "b"))
            stage = root / "stage"
            stage.mkdir()
            primary, tail = Path(state.gpt_main0), Path(state.gpt_backup0)
            xml = elden_restore.stage_plan(stage, "b", stock, lun4, primary, tail)
            commands = []

            def run(cmd, **kwargs):
                if cmd[0] == sys.executable:
                    self.assertIn("--custom-gpt", cmd)
                    subprocess.run(cmd, check=True, capture_output=True)
                    return
                commands.append(cmd)
                if "-n" in cmd:
                    for name in ("boot_b.img", "gpt_main0.bin", "gpt_backup0.bin"):
                        (stage / f"readback_{name}").write_bytes(b"stale")
                    return
                self.assertEqual(commands[-2], [cmd[0], "-n", *cmd[1:]])
                self.assertIn("4/213318+24576", cmd)
                self.assertIn(f"0/{backup_start}+5", cmd)
                self.assertIn("0/0+6", cmd)
                for name in ("boot_b.img", "gpt_main0.bin", "gpt_backup0.bin"):
                    dst = stage / f"readback_{name}"
                    self.assertFalse(dst.exists())
                    shutil.copyfile(stage / name, dst)
                if len(commands) == 4:
                    (stage / "readback_gpt_backup0.bin").write_bytes(b"wrong")

            args = dict(config=wiz.DEFAULT_CONFIG, qdl="qdl", firehose=fh, serial="", flash=True, run=run)
            elden_restore.execute_plan(xml, **args)
            with self.assertRaisesRegex(RuntimeError, "readback_gpt_backup0"):
                elden_restore.execute_plan(xml, **args)
            for offset in (0, -4096, -4096 + 16, -4096 + 56):
                bad = bytearray(carved["backup_blob"])
                bad[offset] ^= 1
                tail.write_bytes(bad)
                with self.assertRaisesRegex(ValueError, "Backup GPT"):
                    elden_restore.stage_plan(stage, "b", stock, lun4, primary, tail)
            tail.unlink()
            with self.assertRaises(FileNotFoundError):
                elden_restore.stage_plan(stage, "b", stock, lun4, primary, tail)

    def test_assembly_cache_repairs_old_wizard_paths(self):
        with tempfile.TemporaryDirectory() as td:
            work = Path(td) / "assembly"
            state = wiz.WizardState(work_dir=td)
            state.record_assembly(work)
            self.assertEqual(Path(state.root_inventory), work / "volumes/root-inventory.json")
            for name in (state.disk_img, state.root_inventory, state.apple_trustcache, state.desktop_collection):
                Path(name).parent.mkdir(parents=True, exist_ok=True)
                Path(name).touch()
            state.root_inventory = str(work / "work/root-inventory.json")
            state.desktop_collection = str(work / "out/desktop_collection.bin")
            state.save()
            restored = wiz.WizardState.load(Path(td))
            self.assertTrue(Path(restored.root_inventory).is_file())
            self.assertTrue(Path(restored.desktop_collection).is_file())

    def test_linux_wizard_detects_missing_cpio(self):
        with mock.patch.object(host.platform, "system", return_value="Linux"), mock.patch.object(
            host.shutil, "which", side_effect=lambda tool: None if tool == "cpio" else "/usr/bin/" + tool
        ):
            env = wiz.detect_host_environment()
        self.assertEqual(env["missing_assemble"], ["cpio"])
        self.assertIn("cpio", env["install_hint"].split())

    def test_builtin_runtime_zstd_and_zero_clang_zero_git_fallbacks(self):
        import importlib.util
        import struct
        import subprocess
        import tarfile

        def _load(name: str, rel: str):
            spec = importlib.util.spec_from_file_location(name, REPO_ROOT / rel)
            assert spec and spec.loader
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            return mod

        rt = _load("elden_runtime_test", "scripts/elden_runtime.py")
        asm = _load("elden_asm_test", "scripts/elden-assemble-macos.py")
        pb = _load("elden_pb_test", "scripts/builder/elden-pack-prebuilt.py")

        # 1. Runtime mirror rewrite + pinned SHA-256 verification
        arm_url = str(rt.PBS_SPECS["arm64"]["url"])
        self.assertTrue(
            rt.rewrite_url(arm_url, "ghproxy_org").startswith("https://gh-proxy.org/https://github.com/")
        )
        self.assertEqual(rt.rewrite_url(arm_url, "direct"), arm_url)
        with tempfile.TemporaryDirectory() as td:
            bad = Path(td) / "tampered.tar.gz"
            bad.write_bytes(b"not-a-valid-python-archive")
            with self.assertRaises(ValueError):
                rt.ensure_runtime_archive(local_archive=bad, arch="arm64")

            # Safe tar extraction blocks path traversal
            evil_tar = Path(td) / "evil.tar.gz"
            with tarfile.open(evil_tar, "w:gz") as tf:
                ti = tarfile.TarInfo("../escape.txt")
                ti.size = 2
                tf.addfile(ti, io.BytesIO(b"hi"))
            with self.assertRaises(ValueError):
                rt._safe_extract_runtime_tarball(evil_tar, Path(td) / "dest")

            # 2. Pure-Python macho_inventory fallback parses minimal arm64 Mach-O cleanly
            m_dir = Path(td) / "macho_scan"
            m_dir.mkdir()
            # Minimal valid 64-bit arm64 Mach-O header with 0 load commands
            (m_dir / "tiny_bin").write_bytes(
                struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 2, 0, 0, 0, 0)
            )
            (m_dir / "readme.txt").write_text("not macho", encoding="utf-8")
            inv_out = Path(td) / "tiny.inv"
            asm.scan_macho_inventory_python(m_dir, inv_out)
            blob = inv_out.read_bytes()
            self.assertTrue(blob.startswith(b"MACHINV1"))
            plen, cpu, sub, ftype, slen = struct.unpack_from("<5I", blob, 8)
            self.assertEqual(cpu, 0x0100000C)
            self.assertEqual(ftype, 2)
            self.assertEqual(slen, 0)
            self.assertTrue(blob[28 : 28 + plen].endswith(b"/tiny_bin"))

            # 3. compile_native_macho_inventory prefers explicit prebuilt Mach-O over clang
            fake_pre = Path(td) / "prebuilt-mi"
            fake_pre.write_bytes(struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 2, 0, 0, 0, 0))
            fake_pre.chmod(0o755)
            chosen = asm.compile_native_macho_inventory(Path(td), Path(td), prebuilt_hint=fake_pre)
            self.assertEqual(chosen, fake_pre.resolve())

            data = Path(td) / "data"
            with mock.patch.object(asm, "load_module"), mock.patch.object(asm.subprocess, "run"):
                asm.stage_builtin_runtime_into_data(data, work=Path(td))
            repo = data / "opt/elden/repo"
            help_run = subprocess.run(
                [sys.executable, "-I", "-B", str(repo / "tools/EldenOta/elden-self-update.py"), "--help"],
                cwd=data, text=True, capture_output=True,
                env=dict(os.environ, ELDEN_REPO_ROOT=str(repo), ELDEN_SKIP_RUNTIME_BOOTSTRAP="1"),
            )
            self.assertEqual(help_run.returncode, 0, help_run.stderr)
            self.assertIn("--runtime-archive", help_run.stdout)

            # 4. build_assemble_cmd includes --bundle-runtime on fresh macOS installs only
            fresh_cmd = wiz.build_assemble_cmd(
                host_os="Darwin",
                prebuilt_dir=Path(td) / "pb",
                upstream_dir=Path(td) / "up",
                fw_dir=Path(td) / "fw",
                work_dir=Path(td) / "w",
                disk_size_mib=214415,
                runtime_mirror="ghproxy_org",
            )
            self.assertIn("--bundle-runtime", fresh_cmd)
            self.assertIn("--runtime-mirror", fresh_cmd)

            # 5. Zero-git fallback dry-run uses tarball URL
            st = wiz.WizardState(work_dir=str(Path(td) / "wiz"), mirror_mode="ghproxy_org")
            buf = io.StringIO()
            with mock.patch.object(upstream, "_has_working_git", return_value=False), redirect_stdout(buf):
                wiz.ensure_patched_upstream(st, dry_run=True)
            self.assertIn("免 git tarball+patch", buf.getvalue())
            self.assertIn(".tar.gz", buf.getvalue())

            # 6. Prebuilt zstd fallback helper uses stdlib/module when zstd binary is absent
            fake_zstd_mod = mock.MagicMock()
            with mock.patch.object(pb.shutil, "which", return_value=None):
                with mock.patch.object(pb, "_import_zstd_module", return_value=("stdlib", fake_zstd_mod)):
                    src_f = Path(td) / "a.tar"
                    src_f.write_bytes(b"hello-zstd")
                    dst_f = Path(td) / "a.tar.zst"
                    cm = mock.MagicMock()
                    cm.__enter__.return_value = io.BytesIO()
                    cm.__exit__.return_value = False
                    fake_zstd_mod.open.return_value = cm
                    pb._zstd_compress(src_f, dst_f)
                    fake_zstd_mod.open.assert_called_once()

            # 7. elden-sign-boot.py imports & repack-v4 work with zero third-party 'cryptography'
            res_sb = subprocess.run(
                [
                    sys.executable,
                    "-c",
                    (
                        "import sys; sys.modules['cryptography'] = None; "
                        "import importlib.util; "
                        f"s = importlib.util.spec_from_file_location('sb', {str(REPO_ROOT / 'scripts/elden-sign-boot.py')!r}); "
                        "m = importlib.util.module_from_spec(s); s.loader.exec_module(m); "
                        "assert hasattr(m, 'repack_v2_to_gki_v4') and hasattr(m, '_verify_rsa4096_sha256_pkcs1v15')"
                    ),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res_sb.returncode, 0, res_sb.stderr)

    def test_local_upstream_is_read_only_and_failed_patch_keeps_last_build(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            source = root / "developer"
            subprocess.run(["git", "init", "-q", str(source)], check=True)
            git = ["git", "-C", str(source)]
            (source / "original").write_text("original\n")
            subprocess.run([*git, "add", "original"], check=True)
            subprocess.run([*git, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                            "commit", "-qm", "pin"], check=True)
            pin = subprocess.check_output([*git, "rev-parse", "HEAD"], text=True).strip()
            (source / "original").write_text("local work\n")
            (source / "untracked").touch()
            patches = root / "series-dir"
            patches.mkdir()
            (patches / "series").write_text("first.patch\n")
            change = patches / "first.patch"
            change.write_text("--- a/original\n+++ b/original\n@@ -1 +1 @@\n-original\n+patched\n")
            state = wiz.WizardState(work_dir=td, upstream_dir=str(source), mirror_mode="offline")
            with (mock.patch.object(upstream, "PATCH_SERIES_DIR", patches),
                  mock.patch.object(upstream, "UPSTREAM_PINNED_COMMIT", pin)):
                target = wiz.ensure_patched_upstream(state)
                self.assertEqual((source / "original").read_text(), "local work\n")
                self.assertTrue((source / "untracked").exists())
                self.assertEqual(wiz.ensure_patched_upstream(state), target)
                change.write_text("invalid patch")
                with self.assertRaises(subprocess.CalledProcessError):
                    wiz.ensure_patched_upstream(state)
                self.assertEqual((target / "original").read_text(), "patched\n")
                self.assertEqual(wiz.WizardState.load(root).upstream_dir, str(target))

    def test_bundled_installer_uses_only_the_verified_companion_image(self):
        import hashlib

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            st = wiz.WizardState.load(root / "work")
            directory = root / "bundled-installer"
            directory.mkdir()
            image = directory / wiz.INSTALLER_IMG_NAME
            image.write_bytes(b"matched installer")
            digest = hashlib.sha256(image.read_bytes()).hexdigest()
            (directory / wiz.INSTALLER_SHA_NAME).write_text(f"{digest}  {image.name}\n")
            with mock.patch.object(releases, "SCRIPTS_DIR", root / "scripts"), \
                    mock.patch.object(releases, "_download_github_with_fallback") as download:
                self.assertEqual(wiz.ensure_on_device_installer_image(st), image)
                self.assertEqual(st.installer_img_path, "")
                image.write_bytes(b"stale")
                with self.assertRaisesRegex(ValueError, "SHA-256"):
                    wiz.ensure_on_device_installer_image(st)
                download.assert_not_called()

    def test_installer_image_cache_auto_refreshes_on_remote_sha256_change(self) -> None:
        """Online ensure_on_device_installer_image() must re-download a stale cached image when
        the remote .sha256 changes, reuse an up-to-date cache without re-downloading, and
        preserve offline mode + external user-supplied paths."""
        import hashlib

        with tempfile.TemporaryDirectory() as td:
            wd = Path(td) / "work"
            st = wiz.WizardState.load(wd)
            st.mirror_mode = "direct"

            old_bytes = b"OLD_INSTALLER_V1"
            new_bytes = b"NEW_INSTALLER_V2_FIXED"
            new_sha = hashlib.sha256(new_bytes).hexdigest()

            cache_dir = wd / "installer-img" / wiz.DEFAULT_RELEASE_TAG
            cache_dir.mkdir(parents=True)
            img_dst = cache_dir / wiz.INSTALLER_IMG_NAME
            img_dst.write_bytes(old_bytes)
            # Simulate a previous wizard run that saved the cached image path
            st.installer_img_path = str(img_dst.resolve())
            st.prebuilt_tag = "older-pc-release"

            downloaded: list[str] = []

            def fake_dl(url: str, dst: Path, *, state=None, progress_cb=None):
                self.assertIn("/releases/latest/download/", url)
                downloaded.append(dst.name)
                if dst.name == wiz.INSTALLER_SHA_NAME:
                    dst.write_text(f"{new_sha}  {wiz.INSTALLER_IMG_NAME}\n", encoding="utf-8")
                else:
                    dst.write_bytes(new_bytes)

            with mock.patch.object(network, "_download_with_progress", side_effect=fake_dl):
                # 1. Stale cached image must be refreshed automatically
                out1 = wiz.ensure_on_device_installer_image(st, dry_run=False)
                self.assertEqual(out1, img_dst.resolve())
                self.assertEqual(img_dst.read_bytes(), new_bytes)
                self.assertEqual(downloaded, [wiz.INSTALLER_SHA_NAME, wiz.INSTALLER_IMG_NAME])

                # 2. Second run with matching SHA-256 reuses cache without re-downloading the .img
                downloaded.clear()
                out2 = wiz.ensure_on_device_installer_image(st, dry_run=False)
                self.assertEqual(out2, img_dst.resolve())
                self.assertEqual(downloaded, [wiz.INSTALLER_SHA_NAME])

                # A bad replacement from a mirror must not destroy a verified cached image.
                st.mirror_mode = "custom"
                cached_sha = (cache_dir / wiz.INSTALLER_SHA_NAME).read_bytes()
                new_bytes = b"incomplete"
                new_sha = hashlib.sha256(b"another version").hexdigest()
                with self.assertRaisesRegex(RuntimeError, "SHA-256"):
                    wiz.ensure_on_device_installer_image(st)
                self.assertEqual(img_dst.read_bytes(), b"NEW_INSTALLER_V2_FIXED")
                self.assertEqual((cache_dir / wiz.INSTALLER_SHA_NAME).read_bytes(), cached_sha)

                # 3. Offline mode returns cached image without touching network
                downloaded.clear()
                st.mirror_mode = "offline"
                out3 = wiz.ensure_on_device_installer_image(st, dry_run=False)
                self.assertEqual(out3, img_dst.resolve())
                self.assertEqual(downloaded, [])

    def test_pitfall119_self_update_default_mirror_and_download_fallback(self) -> None:
        """Pitfall #119: fresh on-tablet elden-self-update defaults to ghproxy_org (matching
        built-in Python bootstrap), and GitHub downloads automatically fail over across mirrors
        on timeout / corrupt payload without aborting mid-update."""
        import importlib.util
        import urllib.error

        spec = importlib.util.spec_from_file_location(
            "elden_self_update_p119", REPO_ROOT / "tools/EldenOta/elden-self-update.py"
        )
        assert spec and spec.loader
        su = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(su)

        with tempfile.TemporaryDirectory() as td:
            wd = Path(td) / "self-update-cache"
            # 1. Fresh state aligns with ghproxy_org instead of direct
            st_fresh = su.init_self_update_state(wd, persist=True)
            self.assertEqual(st_fresh.mirror_mode, "ghproxy_org")
            self.assertEqual(wiz.WizardState.load(wd).mirror_mode, "ghproxy_org")

            # 2. Explicit --mirror direct is still respected and persisted
            st_direct = su.init_self_update_state(wd, mirror="direct", persist=True)
            self.assertEqual(st_direct.mirror_mode, "direct")
            self.assertEqual(su.init_self_update_state(wd, persist=True).mirror_mode, "direct")

            # 3. Reproduce exact screenshot failure: direct succeeds for small metadata files,
            #    times out on elden-prebuilt-boot.tar.zst -> auto-failover to ghproxy_org!
            payloads = {
                "prebuilt-manifest.json": b'{"profile":"test"}\n',
                "elden-prebuilt-boot.tar.zst": b"BOOT_ARCHIVE_BYTES",
                "elden-prebuilt-kernel.tar.zst": b"KERNEL_ARCHIVE_BYTES",
                "elden-prebuilt-userland.tar.zst": b"USERLAND_ARCHIVE_BYTES",
            }
            sums_lines = [
                f"{hashlib.sha256(data).hexdigest()}  {name}"
                for name, data in payloads.items()
            ]
            sums_bytes = ("\n".join(sums_lines) + "\n").encode("utf-8")

            seen_urls: list[tuple[str, str]] = []

            def fake_dl(url: str, dst: Path, *, state=None, progress_cb=None):
                seen_urls.append((dst.name, url))
                is_direct = not url.startswith("https://gh-proxy.org/") and not url.startswith("https://wget.la/")
                if dst.name == "PREBUILT-SHA256SUMS":
                    dst.write_bytes(sums_bytes)
                    return dst
                if is_direct and dst.name == "elden-prebuilt-boot.tar.zst":
                    raise urllib.error.URLError("timed out")
                # Also verify bad SHA-256 from ghproxy_org on kernel falls back to wget_la
                if url.startswith("https://gh-proxy.org/") and dst.name == "elden-prebuilt-kernel.tar.zst":
                    dst.write_bytes(b"CORRUPTED_KERNEL")
                    return dst
                dst.write_bytes(payloads[dst.name])
                return dst

            with (
                mock.patch.object(network, "_download_with_progress", side_effect=fake_dl),
                mock.patch.object(releases, "run_cmd"),
            ):
                out_dir = wiz.ensure_prebuilt_archives(st_direct, tag="v1.0.2-elden", dry_run=False)
                self.assertTrue((out_dir / "elden-prebuilt-boot.tar.zst").is_file())
                self.assertEqual(
                    (out_dir / "elden-prebuilt-kernel.tar.zst").read_bytes(),
                    payloads["elden-prebuilt-kernel.tar.zst"],
                )
                # Final mirror persisted after kernel failover should be wget_la
                self.assertEqual(st_direct.mirror_mode, "wget_la")
                self.assertEqual(wiz.WizardState.load(wd).mirror_mode, "wget_la")
                # Boot archive was retried via gh-proxy.org after direct timed out
                boot_urls = [u for n, u in seen_urls if n == "elden-prebuilt-boot.tar.zst"]
                self.assertEqual(len(boot_urls), 2)
                self.assertTrue(boot_urls[0].startswith("https://github.com/"))
                self.assertTrue(boot_urls[1].startswith("https://gh-proxy.org/https://github.com/"))

            # 4. Explicit proxy / custom modes do NOT silently bypass to public mirrors
            st_proxy = wiz.WizardState(work_dir=str(wd), mirror_mode="proxy", proxy_url="http://127.0.0.1:7890")
            self.assertEqual(wiz.candidate_mirror_modes(st_proxy), ["proxy"])
            st_custom = wiz.WizardState(work_dir=str(wd), mirror_mode="custom", custom_mirror_prefix="https://my.mirror/")
            self.assertEqual(wiz.candidate_mirror_modes(st_custom), ["custom"])

            # 5. P1-3: official mirror isolation on third-party URLs + Release fallback to elden.0v0.live
            rel_url = (
                "https://github.com/chenyuhao0628/legion-y700-gen4-macos/"
                "releases/download/v1.0.6-elden/elden-installer-gki-v4.img"
            )
            third_party_url = "https://github.com/yzddmr6/onepluspad-2pro-macos/archive/deadbeef.tar.gz"
            st_official = wiz.WizardState(work_dir=str(wd), mirror_mode="official")
            self.assertEqual(
                network.candidate_mirror_modes(st_official, third_party_url),
                ["ghproxy_org", "wget_la", "hk_ghproxy", "direct"],
            )
            self.assertEqual(
                network.candidate_mirror_modes(st_official, rel_url),
                ["official", "ghproxy_org", "wget_la", "hk_ghproxy", "direct"],
            )
            st_ghp = wiz.WizardState(work_dir=str(wd), mirror_mode="ghproxy_org")
            self.assertEqual(
                network.candidate_mirror_modes(st_ghp, rel_url)[-1],
                "official",
            )
            self.assertNotIn("official", network.candidate_mirror_modes(st_ghp, third_party_url))

            # Third-party download under mirror_mode="official" uses ghproxy_org without degenerating to direct or clobbering official
            tp_urls: list[str] = []

            def fake_tp_dl(url, dst, **kw):
                tp_urls.append(url)
                dst.write_bytes(b"TARBALL")
                return dst

            with mock.patch.object(network, "_download_with_progress", side_effect=fake_tp_dl):
                got_tp = network._download_github_with_fallback(
                    third_party_url, wd / "upstream.tar.gz", state=st_official
                )
            self.assertEqual(got_tp.read_bytes(), b"TARBALL")
            self.assertEqual(tp_urls, ["https://gh-proxy.org/" + third_party_url])
            self.assertEqual(st_official.mirror_mode, "official")

            # Desktop failover across all ghproxies + direct falls back to elden.0v0.live with User-Agent on manifest & Range
            big_img = (b"IMG12345" * (512 * 1024)) + b"END"
            big_sha = hashlib.sha256(big_img).hexdigest()
            off_path = f"/downloads/v1.0.6-elden/{big_sha}/elden-installer-gki-v4.img"
            manifest_bytes = json.dumps({
                "releases": [{
                    "tag": "v1.0.6-elden",
                    "assets": [{
                        "name": "elden-installer-gki-v4.img",
                        "size": len(big_img),
                        "sha256": big_sha,
                        "path": off_path,
                    }],
                }],
            }).encode("utf-8")
            seen_uas: list[tuple[str, str | None]] = []

            def fake_official_open(req, timeout=15.0):
                u = req.full_url if hasattr(req, "full_url") else str(req)
                ua = req.get_header("User-agent") if hasattr(req, "get_header") else None
                seen_uas.append((u, ua))
                if u == network.OFFICIAL_INDEX:
                    r = io.BytesIO(manifest_bytes)
                    r.status = 200
                    r.headers = {"Content-Length": str(len(manifest_bytes))}
                    return r
                if u == network.OFFICIAL_SITE + off_path:
                    rng = req.get_header("Range")
                    s, e = map(int, rng.split("=")[1].split("-"))
                    chunk = big_img[s : e + 1]
                    r = io.BytesIO(chunk)
                    r.status = 206
                    r.headers = {
                        "Content-Length": str(len(chunk)),
                        "Content-Range": f"bytes {s}-{e}/{len(big_img)}",
                    }
                    return r
                raise urllib.error.URLError("mirror down")

            fake_opener = mock.Mock()
            fake_opener.open.side_effect = fake_official_open
            old_cache = network._OFFICIAL_MANIFEST_CACHE
            try:
                network._OFFICIAL_MANIFEST_CACHE = None
                st_fail = wiz.WizardState(work_dir=str(wd), mirror_mode="ghproxy_org")
                with mock.patch.object(network, "_build_url_opener", return_value=fake_opener):
                    got_img = network._download_github_with_fallback(
                        rel_url, wd / "elden-installer-gki-v4.img", state=st_fail, expected_sha256=big_sha
                    )
                self.assertEqual(got_img.read_bytes(), big_img)
                self.assertEqual(st_fail.mirror_mode, "official")
                off_reqs = [pair for pair in seen_uas if pair[0].startswith(network.OFFICIAL_SITE)]
                self.assertEqual(len(off_reqs), 3)  # 1 manifest + 2 Range blocks
                self.assertTrue(all(ua == "elden-wizard/1.0" for _, ua in off_reqs), off_reqs)
            finally:
                network._OFFICIAL_MANIFEST_CACHE = old_cache

    def test_monitor_boot_diagnosis_and_ai_report_privacy_redaction(self) -> None:
        """Module C: monitor.backup_status reports boot/diagnosis/shared_data_repair_ready, and
        GET /api/ai-report emits redacted diagnostics passing check_docs_and_pitfalls privacy regexes."""
        import http.client
        import importlib.util
        import threading
        import elden_gpt_carve as gpt
        import elden_gui as gui
        from elden_wizard import backup as wiz_backup, monitor
        from multiboot.gpt_planner import MultiBootSizing, carve_multiboot_gpt
        from _gpt_fixtures import make_gpt4, make_synthetic_stock_lun0_gpt

        cdp_spec = importlib.util.spec_from_file_location(
            "check_docs_and_pitfalls_test_mod", REPO_ROOT / "scripts/check_docs_and_pitfalls.py"
        )
        assert cdp_spec and cdp_spec.loader
        cdp = importlib.util.module_from_spec(cdp_spec)
        cdp_spec.loader.exec_module(cdp)

        sample_mac_home = "/" + "Users" + "/alice"
        sample_win_home = "C:\\" + "Users" + "\\bob"
        sample_lan_ip = ".".join(("192", "168", "1", "99"))
        sample_hw_mac = ":".join(("aa", "bb", "cc", "dd", "ee", "ff"))

        with tempfile.TemporaryDirectory() as td:
            wd = Path(td)
            # 1. Diagnosis-only aborted backup run (active slot unbootable + path leak in raw diagnosis error)
            diag_run = wd / "backups/20261201-000001-diag"
            diag_run.mkdir(parents=True)
            make_gpt4(diag_run / "gpt_main4.bin", "a", unbootable=True)
            (diag_run / "diagnosis.json").write_text(
                json.dumps(
                    {
                        "slots": {
                            "boot_a": {"active": True, "unbootable": True, "successful": False, "retries": 0, "priority": 3},
                            "boot_b": {"active": False, "unbootable": False, "successful": True, "retries": 0, "priority": 2},
                        },
                        "error": f"boot_a 为当前槽位但已标记为不可启动（unbootable）：{sample_mac_home}/secret/backup",
                    },
                    ensure_ascii=False,
                ),
                encoding="utf-8",
            )
            st_diag = monitor.backup_status(wd)
            self.assertEqual(st_diag["status"], "invalid")
            self.assertEqual(st_diag["diagnosis"]["error_code"], "active_slot_unbootable")
            self.assertTrue(st_diag["diagnosis"]["slots"]["boot_a"]["unbootable"])
            self.assertNotIn(sample_mac_home, st_diag["diagnosis"]["error_summary"])
            self.assertFalse(st_diag["shared_data_repair_ready"])

            # 2. Complete backup run with legacy 0700 shared_data repair copy + OEM .259 boot_a.img
            run2 = wd / "backups/20261201-000002-full"
            run2.mkdir(parents=True)
            stock = make_synthetic_stock_lun0_gpt()
            mb = carve_multiboot_gpt(stock, ("android", "macos"), sizing=MultiBootSizing(android_gib=64, shared_gib=16))
            info_mb = gpt.inspect_lun0_gpt(mb["primary_blob"])
            shared_p = next(p for p in info_mb["partitions"] if p["name"] == "shared_data")
            off = (shared_p["number"] - 1) * gpt.GPT_ENTRY_SIZE
            esz = info_mb["num_entries"] * gpt.GPT_ENTRY_SIZE
            lpri = bytearray(mb["primary_blob"])
            lpri[2 * gpt.SECTOR_SIZE + off : 2 * gpt.SECTOR_SIZE + off + 16] = gpt.GUID_MS_BASIC_DATA.bytes_le
            gpt._refresh_gpt_crc(lpri, 2 * gpt.SECTOR_SIZE, gpt.SECTOR_SIZE, esz)
            lbak = bytearray(mb["backup_blob"])
            lbak[off : off + 16] = gpt.GUID_MS_BASIC_DATA.bytes_le
            gpt._refresh_gpt_crc(lbak, 0, gpt.BACKUP_GPT_BYTES - gpt.SECTOR_SIZE, esz)
            (run2 / "gpt_main0.bin").write_bytes(bytes(lpri))
            (run2 / "gpt_backup0.bin").write_bytes(bytes(lbak))
            make_gpt4(run2 / "gpt_main4.bin", "a")
            gpt.export_shared_data_repair(bytes(lpri), bytes(lbak), run2 / "shared-data-repair")
            boot_a = run2 / "boot_a.img"
            boot_a.write_bytes(b"ANDROID!" + b"\x00" * 4088)

            oem_inspect_rep = {
                "pubkey_sha1": "8fcb864f1234567890abcdef1234567890abcdef",
                "rollback_index": 1738713600,
                "signature_valid": True,
                "passed": False,
            }
            monitor._BOOT_SUMMARY_CACHE.clear()
            with (
                mock.patch.object(wiz_backup, "classify_boot_image_content", return_value={"kind": "stock_android", "has_android_kernel": True}),
                mock.patch.object(monitor, "_inspect_boot_avb_silent", return_value=oem_inspect_rep) as avb_spy,
            ):
                st_oem = monitor.backup_status(wd)
                # Second call on unchanged boot_a.img hits LRU cache without re-running AVB inspection
                st_oem_cached = monitor.backup_status(wd)
            self.assertEqual(avb_spy.call_count, 1)
            self.assertEqual(st_oem_cached["boot"], st_oem["boot"])
            self.assertEqual(st_oem["status"], "complete")
            self.assertTrue(st_oem["shared_data_repair_ready"])
            self.assertTrue(st_oem["layout"]["legacy_shared_data"])
            self.assertEqual(st_oem["boot"]["slot"], "a")
            self.assertEqual(st_oem["boot"]["kind"], "stock_android")
            self.assertTrue(st_oem["boot"]["has_android_kernel"])
            self.assertEqual(st_oem["boot"]["avb_route"], "oem_key_259_or_358")
            self.assertTrue(st_oem["boot"]["needs_oem_resign"])
            self.assertEqual(st_oem["boot"]["rollback_index"], 1738713600)
            self.assertTrue(st_oem["boot"]["signature_valid"])

            # 2b. Verify multiboot_with_android recognition as well
            monitor._BOOT_SUMMARY_CACHE.clear()
            with (
                mock.patch.object(
                    wiz_backup,
                    "classify_boot_image_content",
                    return_value={"kind": "multiboot_with_android", "has_android_kernel": True},
                ),
                mock.patch.object(
                    monitor,
                    "_inspect_boot_avb_silent",
                    return_value={
                        "pubkey_sha1": wiz_backup.AOSP_TESTKEY_PUB_SHA1,
                        "rollback_index": 0,
                        "signature_valid": True,
                        "passed": True,
                    },
                ),
            ):
                st_mb = monitor.backup_status(wd)
            self.assertEqual(st_mb["boot"]["kind"], "multiboot_with_android")
            self.assertEqual(st_mb["boot"]["avb_route"], "route1_aosp_rb0")
            self.assertFalse(st_mb["boot"]["needs_oem_resign"])

            # 2c. Narrow exception handling records redacted inspect_error instead of swallowing silently
            monitor._BOOT_SUMMARY_CACHE.clear()
            with mock.patch.object(
                monitor,
                "_inspect_boot_avb_silent",
                side_effect=OSError(f"cannot read {sample_mac_home}/boot_a.img"),
            ):
                st_err = monitor.backup_status(wd)
            self.assertIn("inspect_error", st_err["boot"])
            self.assertNotIn(sample_mac_home, st_err["boot"]["inspect_error"])

            # 2d. P0-1 regression: UNMOCKED real monitor.run() must emit clean JSON with zero stdout command/path leaks
            from _gpt_fixtures import make_synthetic_android_v4_boot

            monitor._BOOT_SUMMARY_CACHE.clear()
            wd_real = Path(td) / "real-unmocked"
            run_real = wd_real / "backups/20261201-000003-real"
            run_real.mkdir(parents=True)
            (run_real / "gpt_main0.bin").write_bytes(bytes(lpri))
            (run_real / "gpt_backup0.bin").write_bytes(bytes(lbak))
            make_gpt4(run_real / "gpt_main4.bin", "a")
            boot_v4, _ = make_synthetic_android_v4_boot()
            (run_real / "boot_a.img").write_bytes(boot_v4)
            stdout_buf = io.StringIO()
            with redirect_stdout(stdout_buf):
                rc = monitor.run(wd_real, watch=False)
            self.assertEqual(rc, 0)
            raw_out = stdout_buf.getvalue()
            self.assertNotIn("$ ", raw_out)
            parsed_out = json.loads(raw_out)
            self.assertEqual(parsed_out["backup"]["boot"]["slot"], "a")
            self.assertIn(parsed_out["backup"]["boot"]["kind"], ("stock_android", "invalid"))
            for pat, desc in cdp.PRIVACY_GENERIC_PATTERNS:
                self.assertIsNone(pat.search(raw_out), f"Privacy leak ({desc}) in monitor.run stdout: {raw_out}")
            self.assertNotIn(str(wd_real), raw_out)

            # 3. Live /api/ai-report endpoint: auth check + oem_resign redaction + strict privacy scan
            httpd, token, ctrl = gui.create_gui_server(work_dir=wd, port=0)
            thread = threading.Thread(target=httpd.serve_forever, daemon=True)
            thread.start()
            try:
                job = gui.JobRecord("abcdef012345", "pc_install")
                job.status = "error"
                job.error = f"找不到文件：{sample_mac_home}/Downloads/prog_firehose_ddr.elf ({sample_lan_ip})"
                job.log(f"$ qdl --secret {sample_mac_home}/private.elf")
                job.log(f"serial=FAKE99887766 mac={sample_hw_mac}")
                job.log(f"Failed reading {sample_win_home}\\Desktop\\boot_a.img")
                job.log("Sahara error 0x25")
                ctrl.jobs[job.job_id] = job
                ctrl.active_job_id = job.job_id
                ctrl.last_inspect = {
                    "gpt": {"ok": True, "sku_gb": 512, "already_carved": True, "existing_systems": ["android", "macos"], "backup_checked": True, "shared": True, "legacy_shared_data": True, "unknown_partitions": []},
                    "boot": {"ok": True, "route": {"route": "oem_key_259_or_358", "needs_oem_resign": True, "rollback_index": 1738713600}, "content": {"kind": "multiboot_with_android", "has_android_kernel": True}, "auto_found_stock_boot": f"{sample_mac_home}/secret/boot.img"},
                    "fw": {"ok": True, "sensors_pack": f"{sample_mac_home}/fw/erhai-sensors.pack"},
                    "oem_resign": {
                        "needed": True,
                        "stock_vbmeta": f"{sample_mac_home}/backups/vbmeta_a.img",
                        "testkey_abl": f"{sample_mac_home}/Downloads/prog_firehose_ddr.elf",
                        "abl_ok": False,
                        "abl_msg": f"误选了 Firehose 引导文件：{sample_mac_home}/Downloads/prog_firehose_ddr.elf",
                    },
                }

                # Unauthenticated request must be rejected with 403
                conn = http.client.HTTPConnection("127.0.0.1", httpd.server_address[1], timeout=5)
                conn.request("GET", "/api/ai-report")
                self.assertEqual(conn.getresponse().status, 403)
                conn.close()

                monitor._BOOT_SUMMARY_CACHE.clear()
                with (
                    mock.patch.object(wiz_backup, "classify_boot_image_content", return_value={"kind": "multiboot_with_android", "has_android_kernel": True}),
                    mock.patch.object(monitor, "_inspect_boot_avb_silent", return_value=oem_inspect_rep),
                ):
                    conn2 = http.client.HTTPConnection("127.0.0.1", httpd.server_address[1], timeout=5)
                    conn2.request("GET", "/api/ai-report", headers={"X-Elden-Token": token})
                    resp = conn2.getresponse()
                    self.assertEqual(resp.status, 200)
                    body = json.loads(resp.read().decode("utf-8"))
                    conn2.close()
            finally:
                httpd.shutdown()
                httpd.server_close()

            self.assertIn("report", body)
            self.assertIn("prompt_text", body)
            oem_out = body["report"]["ui_inspect"]["oem_resign"]
            self.assertTrue(oem_out["needed"])
            self.assertTrue(oem_out["has_stock_vbmeta"])
            self.assertTrue(oem_out["has_testkey_abl"])
            self.assertFalse(oem_out["abl_ok"])
            self.assertIn("误选了 Firehose", oem_out["abl_msg"])
            prompt_text = body["prompt_text"]
            serialized = json.dumps(body, ensure_ascii=False)
            for pat, desc in cdp.PRIVACY_GENERIC_PATTERNS:
                self.assertIsNone(pat.search(serialized), f"Privacy leak ({desc}) in /api/ai-report: {serialized}")
            for forbidden in (sample_mac_home, sample_win_home, sample_lan_ip, sample_hw_mac, "FAKE99887766", "private.elf"):
                self.assertNotIn(forbidden, serialized)
            self.assertIn("Sahara error 0x25", prompt_text)
            self.assertIn("Erase All", prompt_text)
            self.assertIn("sda1..sda15", prompt_text)
            self.assertIn("修复旧版共享盘", prompt_text)
            self.assertIn("boot-switch next fastboot", prompt_text)

            # 4. P1-1 regression: elden_restore.py --repair-shared-data/--reset-boot-guard --dry-run
            #    must succeed with PATH="" (no qdl) AND must never invoke qdl even when present on PATH
            from firehose_fixture import make_loader

            fh_loader = wd / "prog_firehose_ddr.elf"
            fh_loader.write_bytes(make_loader())
            no_path_env = {k: v for k, v in os.environ.items() if k != "PATH"}
            no_path_env["PATH"] = ""
            trap_bin = wd / "trap-bin"
            trap_bin.mkdir()
            trap_qdl = trap_bin / "qdl"
            trap_qdl.write_text("#!/bin/sh\necho TRAP_QDL_CALLED >&2\nexit 99\n", encoding="utf-8")
            trap_qdl.chmod(0o755)
            trap_env = dict(no_path_env, PATH=str(trap_bin))

            for flag in ("--repair-shared-data", "--reset-boot-guard"):
                for label, env_case in (("empty-PATH", no_path_env), ("trap-qdl", trap_env)):
                    res_cli = subprocess.run(
                        [
                            sys.executable,
                            str(REPO_ROOT / "scripts/elden_restore.py"),
                            flag,
                            "--dry-run",
                            "--workdir",
                            str(wd),
                            "--firehose",
                            str(fh_loader),
                        ],
                        env=env_case,
                        capture_output=True,
                        text=True,
                    )
                    self.assertEqual(res_cli.returncode, 0, f"{flag} ({label}) failed: {res_cli.stdout}\n{res_cli.stderr}")
                    self.assertIn("[DRY-RUN PASS]", res_cli.stdout)
                    self.assertNotIn("TRAP_QDL_CALLED", res_cli.stderr)


if __name__ == "__main__":
    unittest.main()
