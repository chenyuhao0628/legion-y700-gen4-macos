#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit tests for zero-FW Linux prebuilt packing, shared firmware injection, custom-ratio Plan B UI/engine, and Plan A wizard."""
from __future__ import annotations

import hashlib
import importlib.util
import io
import json
from pathlib import Path
import struct
import sys
import tempfile
import tomllib
import unittest
from contextlib import redirect_stdout
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))
if str(REPO_ROOT / "scripts") not in sys.path:
    sys.path.insert(0, str(REPO_ROOT / "scripts"))
if str(REPO_ROOT / "scripts/installer") not in sys.path:
    sys.path.insert(0, str(REPO_ROOT / "scripts/installer"))

import elden as wiz  # noqa: E402
from multiboot import doctor as mb_doctor  # noqa: E402
from multiboot import gpt_planner as mb_gpt  # noqa: E402
from multiboot import linux_packager as lp  # noqa: E402
import elden_fw_extract as fw_ext  # noqa: E402
import elden_setup_server as setup_srv  # noqa: E402


def _load(name: str, rel: str):
    p = REPO_ROOT / rel
    spec = importlib.util.spec_from_file_location(name, p)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


PACK_LIN = _load("elden_pack_linux_prebuilt_test", "scripts/builder/elden-pack-linux-prebuilt.py")
CFG = tomllib.loads((REPO_ROOT / "config/elden_config.toml").read_text(encoding="utf-8"))


def _fake_aarch64_elf() -> bytes:
    # Minimal 64-bit LE ELF header with e_machine = 183 (EM_AARCH64)
    hdr = bytearray(64)
    hdr[0:4] = b"\x7fELF"
    hdr[4] = 2  # ELFCLASS64
    hdr[5] = 1  # ELFDATA2LSB
    struct.pack_into("<H", hdr, 18, 183)
    return bytes(hdr)


def _make_minimal_linux_rootfs(root: Path, *, include_boot_guard: bool = True) -> None:
    (root / "usr/lib/firmware/awinic").mkdir(parents=True, exist_ok=True)
    (root / "usr/lib/firmware/qcom/sm8750").mkdir(parents=True, exist_ok=True)
    (root / "lib").symlink_to("usr/lib")
    (root / "boot/elden").mkdir(parents=True, exist_ok=True)
    (root / "boot/elden/vmlinuz").write_bytes(b"MZ" + b"\x00" * 126)
    (root / "boot/elden/initrd.img").write_bytes(b"initrd-data")
    (root / "boot/elden/dtb").write_bytes(b"\xd0\x0d\xfe\xed" + b"\x00" * 60)
    (root / "boot/elden/cmdline").write_text(
        "root=PARTLABEL=linux_rootfs rootwait rw earlycon=efifb keep_bootcon clk_ignore_unused pd_ignore_unused\n",
        encoding="utf-8",
    )
    # Allowed open-source files
    (root / "usr/lib/firmware/awinic/y700-gen4-haptic.bin").write_bytes(b"haptic-oss")
    (root / "usr/lib/firmware/qcom/sm8750/Lenovo-Y700-Gen4-tplg.bin").write_bytes(b"tplg-oss")
    if include_boot_guard:
        bs = root / "tmp-bs"
        bs.write_bytes(_fake_aarch64_elf())
        PACK_LIN.install_boot_guard_into_rootfs(root, bs)
        bs.unlink()


class TestZeroFwLinuxPackerAndInjector(unittest.TestCase):
    def test_linux_mirror_failover_and_custom_isolation(self):
        from elden_wizard import network

        archive = b"fixture linux"
        digest = hashlib.sha256(archive).hexdigest()
        manifest = json.dumps({"zero_proprietary_firmware": True, "archive": {"sha256": digest}}).encode()
        sums = (f"{hashlib.sha256(manifest).hexdigest()}  {lp.LINUX_MANIFEST_NAME}\n"
                f"{digest}  {lp.LINUX_ARCHIVE_NAME}\n").encode()
        calls = []

        def download(url, dest, *, state, progress_cb):
            calls.append(state.mirror_mode)
            if state.mirror_mode == "custom":
                raise TimeoutError("custom unavailable")
            if dest.name == lp.LINUX_SUMS_NAME:
                data = b"<html>" if state.mirror_mode == "ghproxy_org" else sums
            elif dest.name == lp.LINUX_MANIFEST_NAME:
                data = manifest
            else:
                data = b"truncated" if state.mirror_mode == "wget_la" else archive
                progress_cb(len(data), len(data))
            dest.write_bytes(data)

        with tempfile.TemporaryDirectory() as td, mock.patch.object(network, "_download_with_progress", download):
            state = wiz.WizardState(work_dir=td, mirror_mode="ghproxy_org")
            saved = wiz.ensure_linux_prebuilt_archive(state)
            self.assertEqual(saved.read_bytes(), archive)
            self.assertEqual(calls[:3], ["ghproxy_org", "wget_la", "wget_la"])
            self.assertEqual(wiz.WizardState.load(Path(td)).mirror_mode, calls[-1])
            calls.clear()
            state.mirror_mode = "custom"
            state.custom_mirror_prefix = "https://mirror.example/"
            with self.assertRaises(TimeoutError):
                wiz.ensure_linux_prebuilt_archive(state)
            self.assertEqual(calls, ["custom"])
            self.assertEqual(saved.read_bytes(), archive)
            state.mirror_mode = "offline"
            self.assertEqual(wiz.ensure_linux_prebuilt_archive(state), saved)
            self.assertEqual(calls, ["custom"])

    def test_strip_compliance_audit_and_pack_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td) / "rootfs"
            _make_minimal_linux_rootfs(root, include_boot_guard=False)
            # Plant proprietary firmware + hidden /usr/share/qcom copy + personal SSH key
            (root / "usr/lib/firmware/qcom/sm8750/gen80000_zap.mbn").write_bytes(b"zap")
            (root / "usr/lib/firmware/qcom/sm8750/adsp.mdt").write_bytes(b"adsp")
            (root / "usr/lib/firmware/novatek_ts_csot_3k_fw.bin").write_bytes(b"touch")
            (root / "usr/share/qcom/qca").mkdir(parents=True, exist_ok=True)
            (root / "usr/share/qcom/qca/tmel_peach_20.elf").write_bytes(b"tmel")
            (root / "root/.ssh").mkdir(parents=True, exist_ok=True)
            (root / "root/.ssh/authorized_keys").write_text("ssh-ed25519 AAAA test@host\n", encoding="utf-8")

            # Before stripping, verify_rootfs_tree must fail closed on all violations
            pre_errs = PACK_LIN.verify_rootfs_tree(root)
            self.assertTrue(any("gen80000_zap" in e for e in pre_errs), pre_errs)
            self.assertTrue(any("tmel_peach" in e for e in pre_errs), pre_errs)
            self.assertTrue(any("authorized_keys" in e for e in pre_errs), pre_errs)
            self.assertTrue(any("boot-switch" in e for e in pre_errs), pre_errs)

            bs = Path(td) / "boot-switch-aarch64"
            bs.write_bytes(_fake_aarch64_elf())
            dist = Path(td) / "dist"
            manifest = PACK_LIN.pack_linux_prebuilt(
                rootfs_dir=root,
                boot_switch_bin=bs,
                dist_dir=dist,
                kernel_uts="7.3.6-test",
                version_tag="v1.0.2-elden",
                zstd_level=1,
                threads=1,
                in_place=True,
            )
            self.assertTrue(manifest["zero_proprietary_firmware"])
            self.assertGreaterEqual(manifest["strip_stats"]["removed_fw"], 4)
            self.assertGreaterEqual(manifest["strip_stats"]["removed_secrets"], 1)
            # Open-source selfmade files preserved
            self.assertTrue((root / "usr/lib/firmware/awinic/y700-gen4-haptic.bin").is_file())
            self.assertTrue((root / "usr/lib/firmware/qcom/sm8750/Lenovo-Y700-Gen4-tplg.bin").is_file())
            # Full dist verification passes with 0 errors
            self.assertEqual(PACK_LIN.verify_linux_prebuilt_dist(dist), [])

            # Download & verify helper roundtrips cleanly and rejects tampering
            dl_dir = Path(td) / "dl"
            got = lp.download_and_verify_linux_prebuilt(dist, dl_dir)
            self.assertTrue(got[lp.LINUX_ARCHIVE_NAME].is_file())
            # Tamper archive -> must raise ValueError
            (dist / lp.LINUX_ARCHIVE_NAME).write_bytes(b"corrupted")
            with self.assertRaises(ValueError):
                lp.download_and_verify_linux_prebuilt(dist, Path(td) / "dl2")

    def test_firmware_injector_maps_all_sources_and_blocks_oneplus(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            rootfs = base / "rootfs"
            _make_minimal_linux_rootfs(rootfs)

            fw_dir = base / "fw"
            fw_dir.mkdir()
            for fn in (
                "gen80000_zap.mbn",
                "vpu35_4v.mbn",
                "aw882xx_acf.bin",
                "novatek_ts_csot_3k_fw.bin",
                "amss20.bin",
                "phy_ucode20.elf",
                "aux_ucode20.elf",
                "bdwlan.elf",
                "regdb.bin",
                "qdss_trace_config_v2.cfg",
            ):
                (fw_dir / fn).write_bytes(b"tb322fc-" + fn.encode())

            modem_dir = base / "modem"
            (modem_dir / "image").mkdir(parents=True)
            (modem_dir / "image/adsp.mdt").write_bytes(b"adsp-mdt")
            (modem_dir / "image/cdsp.mdt").write_bytes(b"cdsp-mdt")
            (modem_dir / "image/cdspr.jsn").write_bytes(b"{}")
            (modem_dir / "image/tmel_peach_20.elf").write_bytes(b"tmel")

            bt_dir = base / "bt"
            bt_dir.mkdir()
            (bt_dir / "brhbtfw20.tlv").write_bytes(b"bt-fw")
            (bt_dir / "brhbtnv20.bin").write_bytes(b"bt-nv")

            vendor_dir = base / "vendor"
            (vendor_dir / "etc/sensors/config").mkdir(parents=True)
            (vendor_dir / "etc/sensors/config/json.lst").write_text("test.json\n", encoding="utf-8")

            res = lp.inject_tb322fc_linux_firmware(
                rootfs,
                fw_dir=fw_dir,
                modem_dir=modem_dir,
                vendor_dir=vendor_dir,
                bluetooth_dir=bt_dir,
                allow_public_fallback=False,
            )
            fw_root = rootfs / "usr/lib/firmware"
            self.assertTrue((fw_root / "qcom/vpu/vpu35_p4.mbn").is_file())
            self.assertTrue((fw_root / "awinic/y700-gen4-speakers.bin").is_file())
            self.assertTrue((fw_root / "ath12k/PEACH/hw2.0/amss.bin").is_file())
            self.assertTrue((fw_root / "ath12k/PEACH/hw2.0/tmel.bin").is_file())
            self.assertTrue((fw_root / "qca/tmel_peach_20.elf").is_file())
            self.assertTrue((fw_root / "qca/brhbtfw20.tlv").is_file())
            self.assertTrue((fw_root / "qcom/sm8750/cdsp.mdt").is_file())
            self.assertTrue((fw_root / "sm8750/LENOVO/TB322FC/sensors/config/json.lst").is_file())
            self.assertGreaterEqual(res["installed_count"], 16)
            self.assertTrue(lp.verify_linux_rootfs_boot_ready(rootfs)["ok"])

            # Hard ban: OnePlus firmware hash must raise ValueError
            bad_cfg = base / "bad.toml"
            bad_sha = lp.sha256_file(fw_dir / "gen80000_zap.mbn")
            bad_cfg.write_text(f'[firmware]\noplus_zap_sha256_banned = "{bad_sha}"\n', encoding="utf-8")
            with self.assertRaises(ValueError):
                lp.inject_tb322fc_linux_firmware(
                    rootfs, fw_dir=fw_dir, config_path=bad_cfg, allow_public_fallback=False
                )

    def test_android_sparse_encoder_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            raw = Path(td) / "test.raw"
            sp = Path(td) / "test.sparse"
            # 16 blocks (64 KiB): block 0 data, blocks 1..4 zeros, blocks 5..6 data, blocks 7..15 zeros
            blk0 = b"A" * 4096
            blk5 = b"B" * 4096
            blk6 = b"C" * 4096
            orig = blk0 + b"\x00" * (4 * 4096) + blk5 + blk6 + b"\x00" * (9 * 4096)
            raw.write_bytes(orig)

            info = lp.encode_raw_to_android_sparse(raw, sp, block_size=4096)
            self.assertEqual(info["total_blocks"], 16)
            self.assertEqual(info["raw_blocks"], 3)
            self.assertLess(info["sparse_bytes"], len(orig))

            # Decode Android sparse and confirm bit-for-bit equality with orig
            blob = sp.read_bytes()
            magic, maj, minv, fhs, chs, bsz, tblks, nchunks, _crc = struct.unpack_from("<IHHHHIIII", blob, 0)
            self.assertEqual((magic, maj, minv, fhs, chs, bsz, tblks), (lp.SPARSE_MAGIC, 1, 0, 28, 12, 4096, 16))
            pos = fhs
            decoded = bytearray()
            for _ in range(nchunks):
                ctype, _res, cblks, tot_sz = struct.unpack_from("<HHII", blob, pos)
                pos += chs
                if ctype == lp.CHUNK_TYPE_RAW:
                    dlen = tot_sz - chs
                    self.assertEqual(dlen, cblks * bsz)
                    decoded.extend(blob[pos : pos + dlen])
                    pos += dlen
                elif ctype == lp.CHUNK_TYPE_DONT_CARE:
                    decoded.extend(b"\x00" * (cblks * bsz))
                else:
                    self.fail(f"Unexpected chunk type {ctype:#x}")
            self.assertEqual(bytes(decoded), orig)

    def test_pitfall118_linux_sparse_splits_large_dont_care_chunks(self) -> None:
        """Pitfall #118: encode_raw_to_android_sparse must cap DONT_CARE chunks <= 1 GiB (262,144 blocks)."""
        self.assertEqual(lp.MAX_DONT_CARE_CHUNK_BLOCKS, 262144)
        self.assertLess(lp.MAX_DONT_CARE_CHUNK_BLOCKS * 4096, 1 << 31)

        with tempfile.TemporaryDirectory() as td:
            raw = Path(td) / "sparse_holes.raw"
            sp = Path(td) / "sparse_holes.sparse"
            # 24 blocks: blk 0 data, blks 1..10 zeros (10 blocks > cap 4), blk 11 data, blks 12..23 sparse/zero tail (12 blocks > cap 4)
            blk0 = b"X" * 4096
            blk11 = b"Y" * 4096
            with raw.open("wb") as f:
                f.write(blk0)
                f.seek(11 * 4096)
                f.write(blk11)
                f.truncate(24 * 4096)
            expected = blk0 + b"\x00" * (10 * 4096) + blk11 + b"\x00" * (12 * 4096)

            info = lp.encode_raw_to_android_sparse(raw, sp, block_size=4096, max_dont_care_blocks=4)
            self.assertEqual(info["total_blocks"], 24)
            self.assertEqual(info["raw_blocks"], 2)
            self.assertEqual(info["max_dont_care_blocks"], 4)

            blob = sp.read_bytes()
            magic, maj, minv, fhs, chs, bsz, tblks, nchunks, _crc = struct.unpack_from("<IHHHHIIII", blob, 0)
            self.assertEqual((magic, maj, minv, fhs, chs, bsz, tblks), (lp.SPARSE_MAGIC, 1, 0, 28, 12, 4096, 24))
            pos = fhs
            decoded = bytearray()
            dc_chunks = 0
            for _ in range(nchunks):
                ctype, _res, cblks, tot_sz = struct.unpack_from("<HHII", blob, pos)
                pos += chs
                if ctype == lp.CHUNK_TYPE_RAW:
                    dlen = tot_sz - chs
                    decoded.extend(blob[pos : pos + dlen])
                    pos += dlen
                elif ctype == lp.CHUNK_TYPE_DONT_CARE:
                    self.assertEqual(tot_sz, chs)
                    self.assertLessEqual(cblks, 4)
                    decoded.extend(b"\x00" * (cblks * bsz))
                    dc_chunks += 1
                else:
                    self.fail(f"Unexpected chunk type {ctype:#x}")
            self.assertGreaterEqual(dc_chunks, 6)  # ceil(10/4)=3 + ceil(12/4)=3
            self.assertEqual(bytes(decoded), expected)

    def test_fw_extract_stages_linux_cdsp_vpu_speakers_bt_and_sensors(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            vdir, mdir, bdir = root / "v", root / "m", root / "b"
            (vdir / "firmware").mkdir(parents=True)
            (vdir / "etc/sensors/config").mkdir(parents=True)
            (vdir / "etc/sensors/config/json.lst").write_text("sns_test.json\n", encoding="utf-8")
            (vdir / "etc/sensors/config/sns_test.json").write_text("{}\n", encoding="utf-8")
            (vdir / "etc/sensors/sns_reg_config").write_text("test\n", encoding="utf-8")
            (mdir / "image/peach").mkdir(parents=True)
            bdir.mkdir(parents=True)
            for name in ("gen80000_zap.mbn", "vpu35_4v.mbn", "aw882xx_acf.bin", "novatek_ts_csot_3k_fw.bin"):
                (vdir / "firmware" / name).write_bytes(b"v-" + name.encode())
            for name in ("amss20.bin", "phy_ucode20.elf", "aux_ucode20.elf", "bdwlan.elf", "regdb.bin", "qdss_trace_config_v2.cfg"):
                (mdir / "image/peach" / name).write_bytes(b"m-" + name.encode())
            (mdir / "image/tmel_peach_20.elf").write_bytes(b"tmel")
            (mdir / "image/adsp.mdt").write_bytes(b"adsp")
            (mdir / "image/cdsp.mdt").write_bytes(b"cdsp")
            (mdir / "image/cdspr.jsn").write_bytes(b"{}")
            (bdir / "brhbtfw20.tlv").write_bytes(b"btfw")

            lin_out = root / "linux-fw"
            rep = fw_ext.extract_from_roots(
                vdir, mdir, macos_out=root / "mac-fw", linux_fw_out=lin_out, cfg=CFG, bluetooth_dir=bdir
            )
            self.assertTrue(rep["ok"], rep)
            self.assertEqual(rep["linux_cdsp_copied"], 2)
            self.assertEqual(rep["linux_bt_copied"], 1)
            self.assertTrue((lin_out / "qcom/vpu/vpu35_p4.mbn").is_file())
            self.assertTrue((lin_out / "awinic/y700-gen4-speakers.bin").is_file())
            self.assertTrue((lin_out / "qcom/sm8750/cdsp.mdt").is_file())
            self.assertTrue((lin_out / "qca/tmel_peach_20.elf").is_file())
            self.assertTrue((lin_out / "qca/brhbtfw20.tlv").is_file())
            self.assertTrue((lin_out / "sm8750/LENOVO/TB322FC/sensors/config/json.lst").is_file())


class TestPlanBCustomRatioAndPlanAWizard(unittest.TestCase):
    def test_setup_server_3os_custom_ratio_and_clamping(self) -> None:
        # 256 GB, 512 GB, 1 TB layout options all expose 3 presets
        for sku in (256, 512, 1024):
            opts = setup_srv.tb322fc_layout_options(sku)
            self.assertEqual([o["id"] for o in opts], ["android-macos", "android-linux-macos", "macos"])

        # Safe clamping prevents shrinking macOS < 64 GiB, Linux < 32 GiB, or Android < 16 GiB
        a, l, parts = setup_srv.clamp_custom_layout_sizes("android-linux-macos", 256, android_gib=999, linux_gib=999)
        self.assertEqual(a, 210 - 64 - 32)
        self.assertEqual(l, 32)
        self.assertEqual(dict(parts)["macos"], 64)

        a2, l2, parts2 = setup_srv.clamp_custom_layout_sizes("android-linux-macos", 512, android_gib=160, linux_gib=80)
        self.assertEqual((a2, l2), (160, 80))
        self.assertEqual(dict(parts2)["macos"], 448 - 160 - 80)

        # Full state machine interaction with custom triple-boot ratio
        msgs: list[dict] = []
        srv = setup_srv.EldenSetupServer(
            lambda line: msgs.append(json.loads(line)),
            mark_bin="/nonexistent",
            net_bin="/nonexistent",
            async_net=False,
            device_probe_fn=lambda: {
                "model": "TB322FC",
                "ram_gb": 16,
                "disk_gb": 512,
                "systems": ["android"],
                "battery": 90,
                "charging": True,
                "unlocked": False,
                "fw_ok": True,
                "fw_count": 14,
                "installed": None,
            },
        )
        srv.wifi_ssid = "TestWiFi"
        srv.wifi_ip = "10.0.0.9"
        srv.start()
        srv.handle({"action": "mode", "value": "install"})
        self.assertEqual(msgs[-1]["screen"], "layouts")
        self.assertEqual(msgs[-1]["usable_gb"], 448)
        self.assertEqual(len(msgs[-1]["options"]), 3)
        srv.handle({"action": "layout", "id": "android-linux-macos", "region": "zh_CN", "android_gib": 160, "linux_gib": 80})
        self.assertEqual(msgs[-1]["screen"], "account")
        srv.handle({"action": "default_account"})
        self.assertEqual(msgs[-1]["screen"], "confirm")
        self.assertEqual(msgs[-1]["sizes"], [["android", 160], ["linux", 80], ["macos", 208]])
        self.assertIn("linux_data", msgs[-1]["erase"])

    def test_wizard_triple_boot_linux_sparse_and_windows_tablet_installer_dry_run(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            wd = Path(td) / "work"
            st = wiz.WizardState.load(wd)
            mac_env = {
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

            # 1. Plan A dry-run triple-boot with custom ratio + Linux sparse auto-pack
            ans = iter([
                "3",                        # preset: android-linux-macos
                "1",                        # slot: a
                str(wd / "prog_firehose_ddr.elf"),
                "y",                        # already backed up
                str(wd / "gpt_main0.bin"),
                str(wd / "boot_a.img"),
                "",                         # optional LUN4 backup
                str(wd / "fw"),
                "",                         # skip sensors_pack
                "1",                        # 16 GB RAM
                "144",                      # custom android_gib
                "80",                       # custom linux_gib
                "y",                        # auto-download & pack Linux rootfs sparse
                "n",                        # no shared partition
                "y700",                     # macOS user
                "123456",                   # macOS password
            ])
            buf = io.StringIO()
            with mock.patch("builtins.input", side_effect=lambda _p="": next(ans)), redirect_stdout(buf):
                rc = wiz.flow_first_install(st, mac_env, dry_run=True)
            self.assertEqual(rc, 0)
            out = buf.getvalue()
            self.assertIn("flash_linux_rootfs.xml", out)
            self.assertIn("linux_rootfs.sparse", out)
            self.assertIn("--android-gib 144", out)
            self.assertIn("--linux-gib 80", out)

            # 2. Windows host auto-routes into 6-second Plan B tablet touch installer
            win_env = dict(mac_env, os="Windows", supported_host=False, assembler_script=None)
            win_ans = iter([
                "y",                        # switch to Plan B tablet touch installer
                "1",                        # slot a
                str(wd / "prog_firehose_ddr.elf"),
                "y",                        # already backed up
                str(wd / "boot_a.img"),
                str(wd / "gpt_main4.bin"),
            ])
            buf2 = io.StringIO()
            with mock.patch("builtins.input", side_effect=lambda _p="": next(win_ans)), redirect_stdout(buf2):
                rc2 = wiz.flow_first_install(st, win_env, dry_run=True)
            self.assertEqual(rc2, 0)
            out2 = buf2.getvalue()
            self.assertIn("elden-installer-prep.py", out2)
            self.assertIn("--installer", out2)
            self.assertIn("--stock-boot", out2)
            self.assertIn("--gpt4", out2)
            self.assertIn("flash_installer_boot_a.xml", out2)


if __name__ == "__main__":
    unittest.main()
