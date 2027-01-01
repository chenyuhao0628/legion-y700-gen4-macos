#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Regression tests for tools/EldenOta (elden-ota.swift) & companion tool build scripts."""
from __future__ import annotations

import hashlib
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
OTA_SWIFT = REPO_ROOT / "tools/EldenOta/elden-ota.swift"
OTA_BUILD = REPO_ROOT / "tools/EldenOta/build_elden_ota.sh"
HAPTIC_C = REPO_ROOT / "tools/EldenHaptics/elden-haptic.c"
HAPTIC_BUILD = REPO_ROOT / "tools/EldenHaptics/build_elden_haptic.sh"


def _make_sparse_boot_bin(
    path: Path,
    *,
    boot_args_head: str,
    boot_args_adt: str = "",
    markers: tuple[str, ...] = (),
    size: int = 80 * 1024 * 1024,
) -> Path:
    """Create a fast sparse 80 MiB synthetic BOOT.BIN fixture with markers and optional ADT-split boot-args."""
    blob = bytearray()
    blob.extend(boot_args_head.encode("ascii"))
    blob.append(0)
    if boot_args_adt:
        adt_val = boot_args_adt.encode("ascii") + b"\x00"
        blob.extend(b"erhai-boot-args".ljust(32, b"\x00"))
        blob.extend(struct.pack("<I", len(adt_val)))
        blob.extend(adt_val)
    for m in markers:
        blob.extend(b"\x00")
        blob.extend(m.encode("ascii"))
        blob.extend(b"\x00")
    with path.open("wb") as f:
        f.write(blob)
        f.truncate(size)
    return path


class TestEldenOtaStaticInvariants(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.src = OTA_SWIFT.read_text()

    def test_build_scripts_exist_and_pass_bash_syntax(self) -> None:
        for script in (OTA_BUILD, HAPTIC_BUILD):
            self.assertTrue(script.is_file(), f"Missing build script: {script}")
            r = subprocess.run(["bash", "-n", str(script)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"bash -n failed for {script}: {r.stderr}")

    def test_atomic_rename_and_zero_delete_before_move(self) -> None:
        self.assertIn("Darwin.rename(src.path, dst.path)", self.src)
        self.assertIn("atomicReplaceFile(from: tmp, to: boot)", self.src)
        self.assertIn('"BOOT.PREV.BIN"', self.src, "Backup filename must match UEFI DarwinLoader DARWIN_PREV_BUNDLE_PATH")
        self.assertIn('"ErhaiBootMailbox"', self.src, "Must clear macos_nvram boot-guard attempts via ErhaiBootMailbox")
        self.assertIn('"clear-attempts"', self.src)
        self.assertNotIn("removeItem(at: boot)", self.src, "Never delete BOOT.BIN before replacing it!")
        self.assertNotIn("moveItem(at: tmp, to: boot)", self.src, "Use POSIX rename(2), not FileManager.moveItem")

        plist = REPO_ROOT / "tools/EldenOta/org.elden.boot-healthy.plist"
        self.assertTrue(plist.is_file(), "Missing org.elden.boot-healthy.plist LaunchAgent template")
        import plistlib
        parsed = plistlib.loads(plist.read_bytes())
        self.assertEqual(parsed.get("Label"), "org.elden.boot-healthy")
        self.assertEqual(parsed.get("ProgramArguments"), ["/usr/local/bin/elden-ota", "clear-attempts"])
        self.assertTrue(parsed.get("RunAtLoad"))

    def test_full_fsync_and_nocache_readback_invariants(self) -> None:
        self.assertIn("O_RDWR", self.src)
        self.assertIn("fcntl(fd, F_FULLFSYNC)", self.src)
        self.assertIn("fcntl(fd, F_NOCACHE, 1)", self.src)
        self.assertIn("fullSyncFile(tmp)", self.src)
        self.assertIn("sha256Hex(file: tmp, noCache: true)", self.src)
        self.assertIn("renewEspRwLease(", self.src)
        self.assertIn("checkBatterySafe(", self.src)
        self.assertIn("cmdEnsureIdentity", self.src)
        self.assertIn("validateDridV2Identity", self.src)
        self.assertIn("IDENTITY MISMATCH", self.src)
        self.assertIn("IDENTITY.BIN : MISSING", self.src)

    def test_dbg3_applies_before_reboot(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            boot = root / "BOOT.BIN"
            boot.write_bytes(b"fixture")
            script = root / "ota_push.sh"
            shutil.copyfile(REPO_ROOT / "scripts/ota_push.sh", script)
            (root / "verify_release.py").touch()
            (root / "scp").write_text("#!/bin/sh\nexit 0\n")
            (root / "scp").chmod(0o755)
            (root / "tablet_selfcheck.py").write_text("""
import errno, os
def usb_shell_exec(dev, cmd, timeout):
    assert len(cmd) + 32 < 220
    print(cmd)
    if "shasum" in cmd and os.environ.get("CORRUPT"):
        return "OTA_RC=1"
    if cmd == '/sbin/reboot':
        print('REBOOT REQUESTED')
        raise OSError(errno.ENXIO, 'disconnected')
    if os.environ['REPLY'] == 'missing':
        raise FileNotFoundError(dev)
    return os.environ['REPLY']
""")
            for reply in ("missing", "timeout", "OTA_RC=1", "OTA_RC=0"):
                with self.subTest(reply=reply):
                    env = dict(os.environ, PATH=td + os.pathsep + os.environ["PATH"],
                               ELDEN_PYTHON=sys.executable, REPLY=reply)
                    result = subprocess.run(
                        ["bash", str(script), "--boot-bin", str(boot), "--dbg3", "--reboot"],
                        cwd=root, env=env, capture_output=True, text=True,
                    )
                    success = reply == "OTA_RC=0"
                    self.assertEqual(result.returncode == 0, success, result.stderr)
                    self.assertEqual("REBOOT REQUESTED" in result.stdout, success)

            ota = root / "elden-ota"
            ota.write_bytes(b"new CLI")
            digest = hashlib.sha256(ota.read_bytes()).hexdigest()
            (root / "ssh").write_text('#!/bin/sh\necho "$3"\n')
            (root / "ssh").chmod(0o755)
            args = ["bash", script, "--boot-bin", boot, "--ota-bin", ota, "--ota-sha256", digest, "--reboot"]
            env = dict(os.environ, PATH=td + os.pathsep + os.environ["PATH"], ELDEN_PYTHON=sys.executable, REPLY="OTA_RC=0")
            for channel in ([], ["--dbg3"]):
                result = subprocess.run(args + channel, env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(digest, result.stdout)
                self.assertIn("--repair-identity", result.stdout)
                self.assertLess(result.stdout.index("install -m 700"), result.stdout.index("shasum"))
                self.assertLess(result.stdout.index("shasum"), result.stdout.index(" apply /tmp/"))
            failed = subprocess.run(args + ["--dbg3"], env=dict(env, CORRUPT="1"), capture_output=True, text=True)
            self.assertNotEqual(failed.returncode, 0)
            self.assertNotIn(" apply /tmp/", failed.stdout)
            self.assertNotIn("/sbin/reboot", failed.stdout)
            self.assertIn("rm -f", failed.stdout)


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "macOS swiftc required for live binary tests")
class TestEldenOtaVerifyCli(unittest.TestCase):
    _tmpdir: tempfile.TemporaryDirectory[str]
    _bin: Path

    @classmethod
    def setUpClass(cls) -> None:
        cls._tmpdir = tempfile.TemporaryDirectory(prefix="elden-ota-test-")
        out = Path(cls._tmpdir.name)
        r = subprocess.run(
            ["bash", str(OTA_BUILD), "--out", str(out)],
            capture_output=True,
            text=True,
            check=False,
        )
        if r.returncode != 0:
            raise RuntimeError(f"build_elden_ota.sh failed:\n{r.stdout}\n{r.stderr}")
        cls._bin = out / "elden-ota"

    @classmethod
    def tearDownClass(cls) -> None:
        cls._tmpdir.cleanup()

    def _run_verify(self, boot_path: Path, *extra: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [str(self._bin), "verify", str(boot_path), *extra],
            capture_output=True,
            text=True,
        )

    def test_valid_adt_split_image_passes_and_redlines_block(self) -> None:
        base_head = (
            "-v sheng-smp=1 erhai-boot-guard=360 sm8750-usb=2 sm8750-usb-cold-steps=0x15 "
            "native-gop-display-builtin=1 native-gop-display-rotate=0 erhai-touch-fixed-rotate=0 "
            "elden-audio=2 elden-audio-atten=110"
        )
        base_adt = "erhai-port-events=1 elden-dp=1 elden-charge-ctrl=1 elden-haptics=1 elden-pen=1 elden-cam-probe=1 elden-sdhc=2"
        base_markers = (
            "org.erhai.driver.ErhaiTouch",
            "org.erhai.driver.ErhaiAudio",
            "EldenAw88461:",
            "EldenDpFsa4480:",
            "EldenChargeLimit:",
            "EldenHaptics:",
            "EldenPen:",
            "EldenCameraC0:",
            "EldenSdhc:",
        )

        with tempfile.TemporaryDirectory(prefix="elden-ota-cases-") as td:
            tdir = Path(td)
            ok_img = _make_sparse_boot_bin(
                tdir / "ok.bin",
                boot_args_head=base_head,
                boot_args_adt=base_adt,
                markers=base_markers,
            )
            r = self._run_verify(ok_img)
            self.assertEqual(r.returncode, 0, f"Expected valid BOOT.BIN to pass: {r.stdout}\n{r.stderr}")
            self.assertIn("PASS:", r.stdout)

            hagc_ok_img = _make_sparse_boot_bin(
                tdir / "ok_hagc.bin",
                boot_args_head=base_head.replace("elden-audio-atten=110", "elden-audio-atten=58"),
                boot_args_adt=base_adt,
                markers=base_markers + ("EldenAw88461: stereo running, hagc=rms",),
            )
            r_hagc = self._run_verify(hagc_ok_img)
            self.assertEqual(r_hagc.returncode, 0, f"Expected hagc=rms atten=58 BOOT.BIN to pass: {r_hagc.stdout}\n{r_hagc.stderr}")
            self.assertIn("PASS:", r_hagc.stdout)

            # Symlink to valid BOOT.BIN must also pass (not fail with symlink length)
            sym = tdir / "KNOWN_GOOD.BOOT.BIN"
            sym.symlink_to(ok_img)
            r_sym = self._run_verify(sym)
            self.assertEqual(r_sym.returncode, 0, f"Symlink verification failed: {r_sym.stderr}")

            # Expected SHA mismatch must fail
            r_sha = self._run_verify(ok_img, "--expected-sha256", "0" * 64)
            self.assertNotEqual(r_sha.returncode, 0)
            self.assertIn("SHA-256 mismatch", r_sha.stderr)

            bad_cases = [
                # Either marker alone requires a paired EFI and BOOT.BIN update (Pitfall #178).
                ("gunyah_driver", base_head, base_adt, base_markers + ("org.erhai.driver.Sm8750Gunyah",),
                 "Gunyah requires a matched UniXNU.efi and BOOT.BIN"),
                ("gunyah_abi", base_head, base_adt, base_markers + ("elden-gh-abi-v1-" + "a" * 24,),
                 "Gunyah requires a matched UniXNU.efi and BOOT.BIN"),
                ("duplicate_sdhc", base_head + " elden-sdhc=1", base_adt, base_markers, "duplicate elden-sdhc"),
                ("missing_sdhc", base_head, base_adt, tuple(m for m in base_markers if m != "EldenSdhc:"), "EldenSdhc:"),
                ("low_atten", base_head.replace("elden-audio-atten=110", "elden-audio-atten=50"), base_adt, base_markers, "elden-audio-atten=50 < 107"),
                ("open_loop_58", base_head.replace("elden-audio-atten=110", "elden-audio-atten=58"), base_adt, base_markers, "elden-audio-atten=58 < 107"),
                ("spoof_bootarg_hagc", base_head.replace("elden-audio-atten=110", "elden-audio-atten=58 hagc=rms"), base_adt, base_markers, "elden-audio-atten=58 < 107"),
                ("dup_atten", base_head + " elden-audio-atten=10", base_adt, base_markers, "duplicate elden-audio-atten"),
                ("hagc_low_52", base_head.replace("elden-audio-atten=110", "elden-audio-atten=52"), base_adt, base_markers + ("EldenAw88461: stereo running, hagc=rms",), "elden-audio-atten=52 < 53"),
                ("usb_bit1", base_head.replace("sm8750-usb-cold-steps=0x15", "sm8750-usb-cold-steps=0x17"), base_adt, base_markers, "kStepRepeater"),
                ("short_guard", base_head.replace("erhai-boot-guard=360", "erhai-boot-guard=60"), base_adt, base_markers, "too short"),
                ("missing_haptics", base_head, base_adt, tuple(m for m in base_markers if m != "EldenHaptics:"), "EldenHaptics:"),
                ("missing_pen", base_head, base_adt, tuple(m for m in base_markers if m != "EldenPen:"), "EldenPen:"),
                ("missing_charge", base_head, base_adt, tuple(m for m in base_markers if m != "EldenChargeLimit:"), "EldenChargeLimit:"),
                ("missing_cam_c0", base_head, base_adt, tuple(m for m in base_markers if m != "EldenCameraC0:"), "EldenCameraC0:"),
                ("flip_rot90", base_head.replace("native-gop-display-rotate=0 erhai-touch-fixed-rotate=0", "native-gop-display-flip=1 native-gop-display-rotate=90 erhai-touch-fixed-rotate=90"), base_adt, base_markers, "native-gop-display-flip=1"),
                ("banned_aw88261", base_head, base_adt, base_markers + ("all six AW88261",), "all six AW88261"),
                ("smartsens_cam", base_head, base_adt + " elden-cam=1", base_markers + ("org.erhai.driver.Sm8750Camera", "EldenCameraGC08A8:", "SmartSens"), "SmartSens"),
            ]
            for name, head, adt, marks, expected_err in bad_cases:
                with self.subTest(case=name):
                    p = _make_sparse_boot_bin(tdir / f"{name}.bin", boot_args_head=head, boot_args_adt=adt, markers=marks)
                    res = self._run_verify(p)
                    self.assertNotEqual(res.returncode, 0, f"Case {name} should have been blocked!")
                    self.assertIn(expected_err, res.stderr, f"Case {name} stderr={res.stderr!r}")

    def test_mh_fileset_slicing_ignores_project_img_notice_and_blocks_kc_smartsens(self) -> None:
        base_head = (
            "-v sheng-smp=1 erhai-boot-guard=360 sm8750-usb=2 sm8750-usb-cold-steps=0x15 "
            "native-gop-display-builtin=1 native-gop-display-rotate=0 erhai-touch-fixed-rotate=0 "
            "elden-audio=2 elden-audio-atten=110 elden-cam=1"
        )
        base_markers = (
            "org.erhai.driver.ErhaiTouch",
            "org.erhai.driver.ErhaiAudio",
            "EldenAw88461:",
            "org.erhai.driver.Sm8750Camera",
            "EldenCameraGC08A8:",
        )

        def make_mh_boot(path: Path, kc_extra: bytes, trailing_notice: bytes) -> Path:
            # Place a minimal Mach-O 64-bit MH_FILESET header at offset 0x410 covering 0x0..0x20000
            mh_off = 0x410
            kc_size = 0x20000
            buf = bytearray(mh_off + kc_size + 0x4000)
            # mach_header_64: magic, cputype, cpusubtype, filetype=12(MH_FILESET), ncmds=1, sizeofcmds=72, flags=0, reserved=0
            struct.pack_into("<IIIIIIII", buf, mh_off, 0xFEEDFACF, 0x0100000C, 0, 12, 1, 72, 0, 0)
            # LC_SEGMENT_64 (0x19), cmdsize=72, segname[16], vmaddr(Q), vmsize(Q), fileoff(Q)=0, filesize(Q)=kc_size
            struct.pack_into("<II", buf, mh_off + 32, 0x19, 72)
            struct.pack_into("<QQ", buf, mh_off + 32 + 40, 0, kc_size)
            # Write boot-args and required markers inside the MH_FILESET payload
            payload = bytearray(base_head.encode("ascii") + b"\x00")
            for m in base_markers:
                payload.extend(m.encode("ascii") + b"\x00")
            payload.extend(kc_extra)
            buf[mh_off + 0x200 : mh_off + 0x200 + len(payload)] = payload
            # Write trailing NOTICE.md prose AFTER mh_off + kc_size (simulating appended project.img)
            trail_off = mh_off + kc_size + 0x100
            buf[trail_off : trail_off + len(trailing_notice)] = trailing_notice
            with path.open("wb") as f:
                f.write(buf)
                f.truncate(80 * 1024 * 1024)
            return path

        with tempfile.TemporaryDirectory(prefix="elden-ota-mh-") as td:
            tdir = Path(td)
            # Case A: Clean MH_FILESET + trailing project.img NOTICE mentioning sc820cs/SmartSens -> MUST PASS
            ok_mh = make_mh_boot(tdir / "ok_mh.bin", b"", b"Upstream NOTICE.md: sc820cs.c SmartSensTables.h\x00")
            r_ok = self._run_verify(ok_mh)
            self.assertEqual(r_ok.returncode, 0, f"Trailing project.img prose should be ignored: {r_ok.stdout}\n{r_ok.stderr}")

            # Case B: Banned sc820cs leaked INSIDE MH_FILESET -> MUST FAIL
            bad_mh = make_mh_boot(tdir / "bad_mh.bin", b"sc820cs_init\x00", b"")
            r_bad = self._run_verify(bad_mh)
            self.assertNotEqual(r_bad.returncode, 0, "SmartSens inside MH_FILESET must be blocked!")
            self.assertIn("sc820cs", r_bad.stderr)

    def test_pitfalls_63_69_72_73_v017_parity_guards(self) -> None:
        v17_head = (
            "sheng-smp=1 erhai-boot-guard=300 sm8750-usb=2 sm8750-usb-cold-steps=0x15 "
            "native-gop-display-builtin=1 native-gop-display-rotate=0 erhai-touch-fixed-rotate=0 "
            "elden-audio=2 elden-audio-atten=115 sm8750-wifi-country=US "
            "sm8750-dp=1 erhai-port-events=1 sm8750-usbhost=1 sm8750-dpu-still=0"
        )
        v17_markers = (
            "onepluspad-2pro-macos-0.17.0",
            "org.erhai.driver.Sm8750Dpu",
            "org.erhai.driver.Backlight",
            "org.erhai.driver.ErhaiTouch",
            "org.erhai.driver.ErhaiAudio",
            "EldenAw88461:",
            "EldenDpFsa4480:",
            "sm8750-backlight",
            "sm8750-touch",
            "sm8750-usbhost-mux-why",
            "UCSI: power-only PD charger",
            "long-edge device (power-only PD charger)",
        )
        with tempfile.TemporaryDirectory(prefix="elden-ota-v17-") as td:
            tdir = Path(td)
            ok_v17 = _make_sparse_boot_bin(tdir / "ok_v17.bin", boot_args_head=v17_head, markers=v17_markers)
            r_ok = self._run_verify(ok_v17)
            self.assertEqual(r_ok.returncode, 0, f"Clean v0.17.0 BOOT.BIN should pass: {r_ok.stdout}\n{r_ok.stderr}")

            bad_cases = [
                ("tianma_leak", v17_head, v17_markers + ("Tianma NT36532",), "Tianma NT36532"),
                ("ktz8866_leak", v17_head, v17_markers + ("KTZ8866_BL",), "ktz8866"),
                ("usb_ufp_fallback", v17_head, v17_markers + ("long-edge UFP (fallback)",), "PITFALL #69"),
                ("v17_ifpc", v17_head + " sm8750-gpu-ifpc=1", v17_markers, "Pitfall #72"),
                ("v17_no_bl_name", v17_head, tuple(m for m in v17_markers if m != "sm8750-backlight"), "Pitfall #73"),
                ("v17_no_touch_name", v17_head, tuple(m for m in v17_markers if m != "sm8750-touch"), "Pitfall #73"),
            ]
            for name, head, marks, expect in bad_cases:
                with self.subTest(v17_case=name):
                    p = _make_sparse_boot_bin(tdir / f"{name}.bin", boot_args_head=head, markers=marks)
                    res = self._run_verify(p)
                    self.assertNotEqual(res.returncode, 0, f"Case {name} should have been blocked!")
                    self.assertIn(expect, res.stderr, f"Case {name} stderr={res.stderr!r}")

    def test_pitfall158_verify_identity_interop_with_python_drid_v2(self) -> None:
        """Pitfall #158: Swift elden-ota DRID v2 validator/CRC-32 matches Python elden_identity.py."""
        import importlib.util

        spec = importlib.util.spec_from_file_location("elden_identity_ota_test", REPO_ROOT / "scripts/elden_identity.py")
        assert spec and spec.loader
        ei = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(ei)

        with tempfile.TemporaryDirectory(prefix="elden-ota-id-") as td:
            tdir = Path(td)
            raw = ei.generate_identity()
            ecid, mac, serial, mlb = ei.unpack_identity(raw)
            valid_p = tdir / "IDENTITY.BIN"
            valid_p.write_bytes(raw)

            r_ok = subprocess.run([str(self._bin), "verify-identity", str(valid_p)], capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, f"Valid DRID v2 failed verify-identity: {r_ok.stderr}")
            self.assertIn(ei.fingerprint(raw), r_ok.stdout)
            for secret in (serial, mlb, ecid.hex(), mac.hex()):
                self.assertNotIn(secret, r_ok.stdout)

            # Corrupt CRC must fail
            bad_crc = bytearray(raw)
            bad_crc[-1] ^= 0x5A
            bad_crc_p = tdir / "bad_crc.bin"
            bad_crc_p.write_bytes(bytes(bad_crc))
            r_crc = subprocess.run([str(self._bin), "verify-identity", str(bad_crc_p)], capture_output=True, text=True)
            self.assertNotEqual(r_crc.returncode, 0)
            self.assertIn("CRC-32", r_crc.stderr)

            # Placeholder Wi-Fi MAC must fail
            import zlib
            bad_mac = bytearray(raw[:60])
            bad_mac[16:22] = ei.PLACEHOLDER_WIFI_MAC
            bad_mac_full = bytes(bad_mac) + struct.pack("<I", zlib.crc32(bad_mac) & 0xFFFFFFFF)
            bad_mac_p = tdir / "bad_mac.bin"
            bad_mac_p.write_bytes(bad_mac_full)
            r_mac = subprocess.run([str(self._bin), "verify-identity", str(bad_mac_p)], capture_output=True, text=True)
            self.assertNotEqual(r_mac.returncode, 0)
            self.assertIn("MAC", r_mac.stderr)

            # Help output advertises ensure-identity, heal-secure-token and verify-identity
            r_help = subprocess.run([str(self._bin), "--help"], capture_output=True, text=True)
            self.assertIn("ensure-identity", r_help.stdout + r_help.stderr)
            self.assertIn("heal-secure-token", r_help.stdout + r_help.stderr)
            self.assertIn("verify-identity", r_help.stdout + r_help.stderr)

    def test_update_recovers_identity_without_rotating_ecid(self):
        import importlib.util
        import zlib

        spec = importlib.util.spec_from_file_location("identity_fixture", REPO_ROOT / "scripts/elden_identity.py")
        ei = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(ei)
        root = Path(self._tmpdir.name) / "esp"
        live = root / "EFI/DARWIN/IDENTITY.BIN"
        backup = root / "EFI/elden-installer/backup/IDENTITY.BIN"
        live.parent.mkdir(parents=True)
        backup.parent.mkdir(parents=True)
        # Exercise the production Swift read/choose/archive/write path on normal files.
        swift = root / "fixture.swift"
        harness = root / "fixture"
        # Exclude both CLI entry points, including the paired build's conditional.
        swift.write_text(OTA_SWIFT.read_text().rsplit("\nfunc main() {", 1)[0] + """
do {
    let files = try EspIdentities(URL(fileURLWithPath: CommandLine.arguments[1]))
    let staged = CommandLine.arguments.contains("staged") ? generateDridV2Identity() : nil
    print(try files.sync(staged: staged, updating: CommandLine.arguments.contains("update")).0)
} catch {
    print(error)
    exit(1)
}
""")
        subprocess.run(["swiftc", swift, "-o", harness], check=True)

        def run(*args, success=True):
            result = subprocess.run([harness, root, *args], capture_output=True, text=True)
            self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
            return result.stdout.strip()

        original = ei.generate_identity()
        for mac in (ei.PLACEHOLDER_WIFI_MAC, bytes(6), b"\x03" * 6):
            body = original[:16] + mac + original[22:60]
            legacy = body + struct.pack("<I", zlib.crc32(body))
            live.write_bytes(legacy)
            backup.unlink(missing_ok=True)
            self.assertEqual(run("update"), "repaired_mac")
            fixed = live.read_bytes()
            ei.unpack_identity(fixed)
            self.assertEqual(fixed[:16] + fixed[22:60], legacy[:16] + legacy[22:60])
            self.assertEqual(fixed, backup.read_bytes())
            archive = backup.parent / "identity-originals" / (ei.fingerprint(legacy) + ".bin")
            self.assertEqual(archive.read_bytes(), legacy)
            self.assertEqual(run("update"), "preserved")
            self.assertEqual(live.read_bytes(), fixed)

        live.write_bytes(legacy)
        self.assertIn("IDENTITY MISMATCH", run("staged", success=False))
        self.assertEqual(backup.read_bytes(), fixed)
        self.assertEqual(run("update"), "restored_from_backup")
        self.assertEqual(live.read_bytes(), fixed)
        live.write_bytes(legacy)
        backup.write_bytes(ei.generate_identity())
        self.assertEqual(run("update"), "repaired_mac")
        self.assertEqual(live.read_bytes()[8:16], original[8:16])

        backup.unlink()
        for raw in (legacy[:12], legacy[:-1] + bytes([legacy[-1] ^ 1])):
            live.write_bytes(raw)
            self.assertIn("Refusing to silently rotate", run(success=False))
            self.assertEqual(run("update"), "deferred")
            self.assertEqual(live.read_bytes(), raw)
            self.assertFalse(backup.exists())
        backup.write_bytes(legacy)
        live.unlink()
        self.assertEqual(run("update"), "repaired_mac")
        self.assertEqual(live.read_bytes()[8:16], original[8:16])

    def test_pitfall170_secure_token_hmac_heal_and_boot_auto_heal(self):
        """Run pure #170 fixtures and check the daemon uses the guarded entry points."""
        ota_src = OTA_SWIFT.read_text(encoding="utf-8")
        for token in (
            "func deriveKeyStoreDeviceKey(",
            "func verifyFvDeviceMac(",
            "func cmdHealSecureToken(",
            "APFSVolumeGetUnlockRecord",
            "APFSVolumeRemoveUnlockRecord",
            "FileVault is Off",
            "Refusing to modify SecureToken on encrypted/FileVault volume",
            "writeIdentityAutoHealedMarker(",
        ):
            self.assertIn(token, ota_src, f"elden-ota.swift missing Pitfall #170 token: {token}")

        refreshd_src = (REPO_ROOT / "tools/EldenStatus/elden-refreshd.swift").read_text(encoding="utf-8")
        for token in (
            "func scheduleBootSelfHealIfNeeded()",
            'runBootHealOta(["ensure-identity"])',
            'runBootHealOta(["boot-secure-token"]) == 75',
            'runBootHealOta(["verify-secure-token"]) == 75',
            "process.terminationStatus",
        ):
            self.assertIn(token, refreshd_src, f"elden-refreshd.swift missing Pitfall #170 token: {token}")

        scanner_src = (REPO_ROOT / "tools/EldenToolbox/ToolboxScanner.swift").read_text(encoding="utf-8")
        self.assertIn("func isIdentityAutoHealedThisBoot(", scanner_src)

        self.assertNotIn('"AuthenticationAuthority", ";DisabledTags;SecureToken"', ota_src)
        self.assertNotIn("orphan_bound_token", ota_src)
        r = subprocess.run([str(self._bin), "--self-test-secure-token"], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, f"--self-test-secure-token failed: {r.stdout} {r.stderr}")
        for result in (
            "HMAC self-test OK",
            "inspection failures blocked",
            "pending login and same-user Volume Owner verified",
            "partial cleanup stopped at every failed step",
            "boot and identity replay checks OK",
        ):
            self.assertIn(result, r.stdout)


if __name__ == "__main__":
    unittest.main()
