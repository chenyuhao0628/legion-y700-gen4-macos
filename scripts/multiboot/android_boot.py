#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""在电脑上通过 adb 对照 Y700 的两次安卓启动。每次进入安卓后、重启前采集。

  强制关机后意外直进安卓时   python3 android_boot.py direct > direct.json
  从启动菜单点选安卓后       python3 android_boot.py menu --compare direct.json > menu.json

两份报告都可发回。只输出启动相关的已知字段和取值，null 表示该来源不可读。
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import subprocess


MODES = {"normal", "charger", "recovery", "fastboot", "bootloader", "unknown"}
SLOTS = {"a", "b", "_a", "_b"}
REASONS = {
    "cold", "warm", "hard", "hard_reset", "soft_reset", "power_on", "power_key",
    "powerkey", "powerbutton", "power_button", "kpdpwr", "resin", "longkey",
    "long_press", "reboot", "shutdown", "userrequested", "watchdog", "kernel_panic",
    "usb", "rtc", "charger", "recovery", "bootloader", "adb", "unknown",
}
BOOT_KEYS = {
    "androidboot.bootreason": REASONS,
    "androidboot.mode": MODES,
    "ufsffu.boot_mode": MODES,
    "androidboot.slot_suffix": SLOTS,
    "androidboot.slot": SLOTS,
    "androidboot.force_normal_boot": {"0", "1"},
}
PROPERTIES = {
    "ro.boot.bootreason": REASONS,
    "sys.boot.reason": REASONS,
    "sys.boot.reason.last": REASONS,
    "ro.bootmode": MODES,
    "ro.boot.mode": MODES,
    "ro.boot.slot_suffix": SLOTS,
    "ro.boot.slot": SLOTS,
    "ro.boot.force_normal_boot": {"0", "1"},
}
SOURCES = {
    "chosen": "/sys/firmware/devicetree/base/chosen/bootargs",
    "cmdline": "/proc/cmdline",
    "bootconfig": "/proc/bootconfig",
}


def safe_value(value: str, allowed: set[str]) -> str:
    value = value.strip().strip("\"'").lower()
    if allowed is REASONS:
        # Android can append a comma-separated subreason, sometimes with vendor data.
        return ",".join(part if part in allowed else "other" for part in value.split(",")[:3])
    return value if value in allowed else "other"


def boot_fields(raw: str, *, bootconfig: bool) -> dict:
    fields = {}
    entries = raw.splitlines() if bootconfig else raw.split()
    for entry in entries:
        name, sep, value = entry.partition("=")
        name = name.strip()
        if not sep or not re.fullmatch(r"[a-zA-Z0-9._-]+", name):
            continue
        if bootconfig and name.startswith("androidboot."):
            # Stage 0 infers recovery only for Android bootconfig with this key absent.
            fields.setdefault("androidboot.force_normal_boot", "absent")
        if name in BOOT_KEYS:
            fields[name] = safe_value(value, BOOT_KEYS[name])
    return fields


def collect(adb: list[str]) -> dict:
    def read(*command: str) -> str | None:
        result = subprocess.run(
            [*adb, "shell", *command], capture_output=True, timeout=8, stdin=subprocess.DEVNULL,
        )
        if result.returncode:
            return None
        return result.stdout.decode("utf-8", errors="replace").strip("\0\r\n ")

    data = {}
    for source, path in SOURCES.items():
        raw = read("cat", path)
        data[source] = boot_fields(raw, bootconfig=source == "bootconfig") if raw else None
    for name, allowed in PROPERTIES.items():
        raw = read("getprop", name)
        data[name] = safe_value(raw, allowed) if raw else None
    if not any(data.values()):
        raise ValueError("未读到启动参数，请确认已连接一台平板并在安卓中允许 USB 调试。")
    return data


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("case", choices=("direct", "menu"))
    parser.add_argument("-s", "--serial", help="连接多台设备时指定 adb 设备")
    parser.add_argument("--compare", type=Path, help="另一次启动的 JSON 报告")
    args = parser.parse_args(argv)
    adb = ["adb"]
    if args.serial:
        adb.extend(("-s", args.serial))
    try:
        data = collect(adb)
    except (OSError, subprocess.TimeoutExpired):
        parser.error("无法运行 adb 或读取超时，请确认电脑已安装 adb 并检查 USB 连接。")
    except ValueError as exc:
        parser.error(str(exc))
    report = {"case": args.case, "readings": data}
    if args.compare:
        try:
            previous = json.loads(args.compare.read_text(encoding="utf-8-sig"))
        except (OSError, ValueError):
            parser.error("无法读取对照报告。")
        other = "menu" if args.case == "direct" else "direct"
        if not isinstance(previous, dict) or previous.get("case") != other or not isinstance(previous.get("readings"), dict):
            parser.error(f"需要 {other} 的对照报告。")
        # Only emit names from this capture. The supplied file can contain private text.
        report["changed_vs_" + other] = [key for key, value in data.items() if previous["readings"].get(key) != value]
    print(json.dumps(report, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
