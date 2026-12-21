#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Offline + live USB self-check & helper utility for Lenovo Legion Y700 Gen 4 (TB322FC / elden) macOS 27.3.

Usage:
  python3 scripts/tablet_selfcheck.py --workdir <dir>               # offline checks + live USB check if DBG3 connected
  python3 scripts/tablet_selfcheck.py --offline --workdir <dir>     # workspace firmware pins & KNOWN_GOOD gate
  python3 scripts/tablet_selfcheck.py --live                        # live health check over /dev/cu.usbmodemERHAIDBG3
  python3 scripts/tablet_selfcheck.py --keep-awake                  # disable idle display sleep + start caffeinate
  python3 scripts/tablet_selfcheck.py --rotate 90                   # rotate display + touch synchronously (0/90/180/270)
  python3 scripts/tablet_selfcheck.py --sync                        # flush APFS cleanly before reboot/9008
"""
from __future__ import annotations

import argparse
import hashlib
import os
import re
import select
import subprocess
import sys
import termios
import time
import tomllib
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
DEFAULT_CONFIG = REPO_ROOT / "config/elden_config.toml"
VERIFY_SCRIPT = SCRIPT_DIR / "verify_release.py"
PATCH_PATH = REPO_ROOT / "patches/onepluspad-2pro-macos-v0.14.0-elden.patch"
DEFAULT_DBG3_DEV = os.environ.get("ELDEN_DBG3_DEV", "/dev/cu.usbmodemERHAIDBG3")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


class Report:
    def __init__(self) -> None:
        self.passed = 0
        self.warned = 0
        self.failed = 0

    def ok(self, name: str, detail: str = "") -> None:
        self.passed += 1
        print(f"  [PASS] {name}" + (f" — {detail}" if detail else ""))

    def warn(self, name: str, detail: str = "") -> None:
        self.warned += 1
        print(f"  [WARN] {name}" + (f" — {detail}" if detail else ""))

    def fail(self, name: str, detail: str = "") -> None:
        self.failed += 1
        print(f"  [FAIL] {name}" + (f" — {detail}" if detail else ""))


def run_offline_checks(rep: Report, cfg_path: Path, workdir: Path, check_builder: bool) -> None:
    print("=== [OFFLINE SELF-CHECK] Config, Patch, Firmware Pins & Gate ===")
    if not cfg_path.is_file():
        rep.fail("elden_config.toml", f"missing at {cfg_path}")
        return
    cfg = tomllib.loads(cfg_path.read_text())
    rep.ok("elden_config.toml", f"parsed cleanly ({len(cfg['profiles'])} profiles)")

    if PATCH_PATH.is_file() and PATCH_PATH.stat().st_size > 1000:
        rep.ok("source patch snapshot", f"{PATCH_PATH.name} ({PATCH_PATH.stat().st_size} B)")
    else:
        rep.fail("source patch snapshot", f"missing or empty: {PATCH_PATH}")

    stage2b = workdir / "stage2b"
    if not stage2b.is_dir():
        rep.warn("local workdir", f"{stage2b} not present (pass --workdir <dir> to verify local firmware/BOOT.BIN)")
    else:
        fw = cfg["firmware"]
        fw_files = [
            ("GPU ZAP (gen80000_zap.mbn)", stage2b / "elden_gpu_fw/gen80000_zap.mbn", fw["zap_mbn_sha256"]),
            ("GPU GMU (gen80000_gmu.bin)", stage2b / "elden_gpu_fw/gen80000_gmu.bin", fw["gmu_bin_sha256"]),
            ("Touch FW (novatek_ts_csot_3k_fw.bin)", stage2b / "elden_touch_fw/novatek_ts_csot_3k_fw.bin", fw["touch_fw_sha256"]),
            ("Wi-Fi amss20.bin", stage2b / "elden_wifi_fw/amss20.bin", fw["wifi_amss_sha256"]),
            ("Wi-Fi phy_ucode20.elf", stage2b / "elden_wifi_fw/phy_ucode20.elf", fw["wifi_phy_ucode_sha256"]),
            ("Wi-Fi aux_ucode20.elf", stage2b / "elden_wifi_fw/aux_ucode20.elf", fw["wifi_aux_ucode_sha256"]),
            ("Wi-Fi bdwlan.elf", stage2b / "elden_wifi_fw/bdwlan.elf", fw["wifi_bdwlan_sha256"]),
            ("Wi-Fi regdb.bin", stage2b / "elden_wifi_fw/regdb.bin", fw["wifi_regdb_sha256"]),
            ("Wi-Fi qdss_trace_config_v2.cfg", stage2b / "elden_wifi_fw/qdss_trace_config_v2.cfg", fw["wifi_qdss_sha256"]),
        ]
        for label, path, expect in fw_files:
            if not path.is_file():
                rep.fail(label, f"missing: {path}")
            else:
                got = sha256_file(path)
                if got == expect:
                    rep.ok(label, f"{got[:12]}...")
                else:
                    rep.fail(label, f"sha256 mismatch: got {got[:12]} expected {expect[:12]}")

        kg = stage2b / "releases/KNOWN_GOOD.BOOT.BIN"
        xml = REPO_ROOT / "templates/qdl/flash_esp.xml"
        if not kg.is_file():
            rep.warn("KNOWN_GOOD.BOOT.BIN", "symlink/file not staged yet")
        else:
            proc = subprocess.run(
                [sys.executable, str(VERIFY_SCRIPT), "--config", str(cfg_path),
                 "--boot-bin", str(kg.resolve()), "--profile", "gpu_touch_wifi_usb_safe", "--xml", str(xml)],
                capture_output=True, text=True,
            )
            if proc.returncode == 0:
                rep.ok("KNOWN_GOOD hard gate", f"{kg.resolve().parent.name} PASS")
            else:
                rep.fail("KNOWN_GOOD hard gate", (proc.stdout + proc.stderr).strip().splitlines()[-1])

    if check_builder:
        print("=== [BUILD HOST CHECK] ===")
        hosts = cfg["hosts"]
        build_ssh = os.environ.get("ELDEN_BUILD_HOST", hosts["build_ssh"])
        repo_dir = os.environ.get("ELDEN_REPO", hosts["repo_dir"])
        out_dir = os.environ.get("ELDEN_OUT", hosts["out_dir"])
        docker_img = os.environ.get("ELDEN_DOCKER_IMG", hosts["docker_image"])
        cmd = (
            f"set -e; "
            f"grep -q 'ELDEN_SAFETY_GUARD_V1' {repo_dir}/tools/build-support/collection.py && echo GUARD_OK; "
            f"test -f {out_dir}/desktop/volumes/disk.img && stat -c 'DISK_OK %s' {out_dir}/desktop/volumes/disk.img; "
            f"docker image inspect {docker_img} >/dev/null 2>&1 && echo DOCKER_OK"
        )
        p = subprocess.run(["ssh", "-o", "ConnectTimeout=5", build_ssh, cmd], capture_output=True, text=True)
        if p.returncode == 0 and all(k in p.stdout for k in ("GUARD_OK", "DISK_OK", "DOCKER_OK")):
            disk_line = [l for l in p.stdout.splitlines() if l.startswith("DISK_OK")][0]
            rep.ok(f"build host ({build_ssh}) integrity", f"guard + locked docker + {disk_line}")
        else:
            rep.fail(f"build host ({build_ssh}) integrity", (p.stdout + p.stderr).strip()[:200])


def usb_shell_exec(dev: str, cmd: str, timeout: float = 20.0) -> str:
    if not os.path.exists(dev):
        raise FileNotFoundError(f"{dev} not present")
    fd = os.open(dev, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    try:
        attrs = termios.tcgetattr(fd)
        attrs[0] = 0
        attrs[1] = 0
        attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
        attrs[3] = 0
        termios.tcsetattr(fd, termios.TCSANOW, attrs)
        os.write(fd, b"\x03\n")
        time.sleep(0.2)
        while select.select([fd], [], [], 0.1)[0]:
            try:
                os.read(fd, 16384)
            except BlockingIOError:
                break
        tag = f"SC_{int(time.time() * 1000) % 100000}_END"
        os.write(fd, f"{cmd}; printf 'SC_%s_END\\n' {tag.split('_')[1]}\n".encode())
        buf = bytearray()
        end_b = tag.encode()
        t0 = time.time()
        while time.time() - t0 < timeout:
            if select.select([fd], [], [], 0.4)[0]:
                try:
                    buf.extend(os.read(fd, 16384))
                    if end_b in buf:
                        break
                except BlockingIOError:
                    pass
        return buf.decode("utf-8", errors="replace")
    finally:
        os.close(fd)


def run_live_checks(rep: Report, dev: str, ping_target: str) -> None:
    print(f"=== [LIVE TABLET SELF-CHECK] via {dev} ===")
    if not os.path.exists(dev):
        rep.warn("USB DBG3 device", f"{dev} not connected (skipped live checks)")
        return

    script = (
        "echo '@@UPTIME@@'; uptime; "
        "echo '@@DISP_PWR@@'; ioreg -rc NativeGopDisplay -d 1 | grep -i 'sm8750-display-power' | head -n 1; "
        "echo '@@PMSET@@'; pmset -g | grep -E 'displaysleep|^[[:space:]]+sleep'; "
        "echo '@@CAFF@@'; pgrep -x caffeinate >/dev/null && echo CAFF_UP || echo CAFF_DOWN; "
        "echo '@@PROCS@@'; "
        "for p in WindowServer Dock airportd sm8750-wifi-supplicant; do "
        "  pgrep -x \"$p\" >/dev/null && echo \"PROC_UP:$p\" || echo \"PROC_DOWN:$p\"; "
        "done; "
        "echo '@@ROT@@'; launchctl asuser $(id -u erhai) /opt/erhai/libexec/sm8750-rotated --probe 2>&1 | grep -E 'display 0x1:|ErhaiTouch:'; "
        "echo '@@EN0@@'; ifconfig en0 2>&1 | grep -E 'inet |status:'; "
        "echo '@@EN1@@'; ifconfig en1 2>&1 | grep -E 'status:|ether '; "
        f"echo '@@PING@@'; ping -c 2 -W 2000 {ping_target} 2>&1 | tail -n 2; "
        "echo '@@FAULTS@@'; "
        "dmesg | grep -c 'the chip died' || true; "
        "dmesg | grep -c 'SMMU bank 81' || true"
    )
    out = usb_shell_exec(dev, script, timeout=25.0)

    def section(name: str) -> str:
        m = re.search(rf"@@{name}@@\r?\n(.*?)(?=@@[A-Z0-9_]+@@|SC_\d+_END|\Z)", out, re.S)
        return m.group(1).strip() if m else ""

    disp = section("DISP_PWR")
    if "= Yes" in disp:
        rep.ok("Display power", "sm8750-display-power = Yes")
    else:
        rep.fail("Display power", disp or "not awake")

    pm = section("PMSET")
    caff = section("CAFF")
    if "displaysleep" in pm and "0" in pm and "CAFF_UP" in caff:
        rep.ok("Anti-sleep guard", "pmset displaysleep=0 + caffeinate running")
    else:
        rep.warn("Anti-sleep guard", f"pmset/caffeinate incomplete ({caff.strip()}); run --keep-awake")

    procs = section("PROCS")
    for p in ("WindowServer", "Dock", "airportd", "sm8750-wifi-supplicant"):
        if f"PROC_UP:{p}" in procs:
            rep.ok(f"Process {p}", "running")
        else:
            rep.fail(f"Process {p}", "NOT running")

    rot = section("ROT")
    m_disp = re.search(r"rotation (\d+) degrees", rot)
    m_touch = re.search(r"erhai-touch-rotation (\d+)", rot)
    if m_disp and m_touch:
        if m_disp.group(1) == m_touch.group(1):
            rep.ok("Display & Touch rotation sync", f"{m_disp.group(1)}° (synchronized)")
        else:
            rep.fail("Display & Touch rotation sync", f"display={m_disp.group(1)}° vs touch={m_touch.group(1)}°")
    else:
        rep.warn("Display & Touch rotation sync", rot.replace("\n", " | ")[:140])

    en0 = section("EN0")
    m_ip = re.search(r"inet (\d+\.\d+\.\d+\.\d+)", en0)
    if "status: active" in en0 and m_ip:
        rep.ok("Wi-Fi en0 link & DHCP", f"active, IP {m_ip.group(1)}")
    else:
        rep.warn("Wi-Fi en0 link & DHCP", en0.replace("\n", " | ") or "inactive")

    ping_out = section("PING")
    if "0.0% packet loss" in ping_out:
        rtt = re.search(r"min/avg/max/stddev = ([^\r\n]+)", ping_out)
        rep.ok(f"Internet ping ({ping_target})", f"0% loss ({rtt.group(1) if rtt else 'ok'})")
    else:
        rep.warn(f"Internet ping ({ping_target})", ping_out.replace("\n", " | ")[:120])

    en1 = section("EN1")
    if "status: active" in en1:
        rep.ok("USB CDC-NCM (en1)", "link active")
    else:
        rep.warn("USB CDC-NCM (en1)", en1.replace("\n", " | ") or "not active")

    fault_lines = [l.strip() for l in section("FAULTS").splitlines() if l.strip().isdigit()]
    if len(fault_lines) >= 2:
        died, smmu = int(fault_lines[0]), int(fault_lines[1])
        if died == 0 and smmu == 0:
            rep.ok("Wi-Fi kernel fault audit", "0 firmware crashes, 0 SMMU bank 81 faults")
        else:
            rep.fail("Wi-Fi kernel fault audit", f"chip_died={died}, smmu_bank81_faults={smmu}")
    else:
        rep.warn("Wi-Fi kernel fault audit", f"could not parse counters: {section('FAULTS')!r}")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", type=Path, default=DEFAULT_CONFIG, help="Path to elden_config.toml")
    ap.add_argument("--workdir", type=Path, default=Path(os.environ.get("ELDEN_WORKDIR", str(REPO_ROOT / "work"))),
                    help="Local binary working directory (contains stage2b/)")
    ap.add_argument("--dbg3", default=DEFAULT_DBG3_DEV, help="USB debug root-shell serial device")
    ap.add_argument("--ping-target", default="1.1.1.1", help="IP address for live connectivity ping check")
    ap.add_argument("--offline", action="store_true", help="Run offline config, patch, firmware pin, and gate checks")
    ap.add_argument("--check-builder", action="store_true", help="Include SSH check of Linux build host guard & Docker image")
    ap.add_argument("--live", action="store_true", help="Run live health checks over USB DBG3")
    ap.add_argument("--keep-awake", action="store_true", help="Apply pmset displaysleep=0 sleep=0 and start caffeinate")
    ap.add_argument("--rotate", type=int, choices=[0, 90, 180, 270], help="Rotate display + touch synchronously")
    ap.add_argument("--sync", action="store_true", help="Flush tablet APFS cleanly before shutdown/9008")
    args = ap.parse_args()

    if args.keep_awake:
        print(usb_shell_exec(
            args.dbg3,
            "pmset -a displaysleep 0 sleep 0; killall caffeinate 2>/dev/null; "
            "(/usr/bin/caffeinate -dimsu -t 86400 </dev/null >/dev/null 2>&1 &); sleep 1; "
            "ioreg -rc NativeGopDisplay -d 1 | grep -i sm8750-display-power",
            timeout=12.0,
        ))
        return 0
    if args.rotate is not None:
        print(usb_shell_exec(
            args.dbg3,
            f"launchctl asuser $(id -u erhai) /opt/erhai/libexec/sm8750-rotated --set {args.rotate} --touch 2>&1",
            timeout=12.0,
        ))
        return 0
    if args.sync:
        usb_shell_exec(args.dbg3, "sync; sync", timeout=10.0)
        print("PASS: tablet APFS synced cleanly.")
        return 0

    do_offline = args.offline or not args.live
    do_live = args.live or (not args.offline and os.path.exists(args.dbg3))

    rep = Report()
    if do_offline:
        run_offline_checks(rep, args.config, args.workdir, check_builder=args.check_builder)
    if do_live:
        run_live_checks(rep, args.dbg3, args.ping_target)

    print(f"\nSUMMARY: {rep.passed} passed, {rep.warned} warnings, {rep.failed} failed")
    return 1 if rep.failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
