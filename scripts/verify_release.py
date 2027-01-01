#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Pre-flash hard gate & binary diff verifier for Lenovo Legion Y700 Gen 4 (TB322FC / elden).

Zero external dependencies (Python 3.11+ stdlib only).
Checks:
  1. BOOT.BIN / kernelcollection binary scan:
     - ZERO banned hardware-hazard modules (ErhaiPump, ErhaiPenCharger, ErhaiKeyboard; and ErhaiAudio/ErhaiAudioOutput unless built with verified elden AW88461 guards)
     - Required profile modules present
     - Required boot-args present (watchdog guard >= 180s, RTC offset 0xb0, builtin=1 for touch, USB cold-steps != bit 1)
     - Lenovo-signed gen80000_zap.mbn SHA-256 & cert marker present (and OPLUS zap absent)
     - Optional elden touch firmware & 6-file WCN7851 Wi-Fi firmware SHA-256 present (and OPLUS amss20.bin absent)
  2. boot_a image AVB Green Lock invariant check:
     - Exact 96 MiB (100,663,296 bytes)
     - AVBf footer + AVB0 header
     - rollback_index == 0, flags == 0, rollback_location == 0
     - Public key SHA-1 matches AOSP testkey_rsa4096.pem (2597c218...)
  3. qdl XML partition safety check:
     - Every <program> has file_sector_offset
     - ZERO writes overlapping protected LUN0 sda1..sda15 (6..5,972,391)
     - Every <program> matches an explicitly whitelisted target partition LBA/count
  4. Binary Diff against a baseline BOOT.BIN (e.g., KNOWN_GOOD)
"""

from __future__ import annotations

import argparse
import hashlib
import json
import lzma
import re
import struct
import sys
import tomllib
import xml.etree.ElementTree as ET
import zlib
from pathlib import Path

_SCRIPT_DIR = Path(__file__).resolve().parent
if str(_SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(_SCRIPT_DIR))

_CALLER_ROOT = Path(__file__).absolute().parent.parent
_ROOT = _SCRIPT_DIR.parent
if (_CALLER_ROOT / "config/elden_config.toml").is_file():
    DEFAULT_CONFIG = _CALLER_ROOT / "config/elden_config.toml"
elif (_CALLER_ROOT / "elden_config.toml").is_file():
    DEFAULT_CONFIG = _CALLER_ROOT / "elden_config.toml"
else:
    DEFAULT_CONFIG = _ROOT / "config/elden_config.toml" if (_ROOT / "config/elden_config.toml").is_file() else _ROOT / "elden_config.toml"
DRIVER_RE = re.compile(rb"org\.erhai\.driver\.[A-Za-z0-9_]+")

# User-tunable profile boot-arg keys: matched by key presence + dedicated format/safety range
# validation rather than brittle exact default value equality (allows regional Wi-Fi country,
# audio attenuation >= 53 with HAGC RMS or >= 107 open-loop, 12 GB RAM reserve tuning, DP/SDHC/DPU mode selection).
AW88461_HAGC_RMS_MARKER = b"EldenAw88461: stereo running, hagc=rms"


def _kernel_payload_slice(blob: bytes) -> bytes:
    """Slice BOOT.BIN to the Mach-O MH_FILESET kernelcollection payload when present."""
    pos = blob.find(b"\xcf\xfa\xed\xfe", 0, min(len(blob), 65536))
    while pos >= 0 and pos + 32 <= len(blob):
        _magic, _cpu, _sub, ftype, ncmds, _scmds, _fl, _r = struct.unpack_from("<IIIIIIII", blob, pos)
        if ftype == 12:  # MH_FILESET
            end = 0
            off = pos + 32
            for _ in range(ncmds):
                if off + 8 > len(blob):
                    break
                cmd, csz = struct.unpack_from("<II", blob, off)
                if csz < 8:
                    break
                if cmd == 0x19 and off + 56 <= len(blob):  # LC_SEGMENT_64
                    foff, fsz = struct.unpack_from("<QQ", blob, off + 40)
                    end = max(end, foff + fsz)
                off += csz
            if end > 0 and pos + end <= len(blob):
                return blob[: pos + end]
        pos = blob.find(b"\xcf\xfa\xed\xfe", pos + 4, min(len(blob), 65536))
    return blob


TUNABLE_PROFILE_BOOT_ARG_KEYS = frozenset({
    "sm8750-wifi-country",
    "elden-audio-atten",
    "sm8750-gpu-mem-ws-reserve-mib",
    "sm8750-dp",
    "elden-sdhc",
    "sm8750-dpu-mode",
    "sm8750-dpu-still",
})

KNOWN_BOARD_BOOT_ARG_PREFIXES = (
    "sm8750-",
    "elden-",
    "erhai-",
    "native-ufs-",
    "native-gop-",
    "ml-",
)

# Verified board/driver/XNU boot-arg allowlist for KNOWN_BOARD_BOOT_ARG_PREFIXES (Pitfall #56).
# Any unknown or misspelled key under these prefixes is silently ignored by XNU (e.g. #130 sm8750-sleep-max-s).
KNOWN_BOARD_BOOT_ARG_KEYS = frozenset({
    "elden-audio",
    "elden-audio-atten",
    "elden-audio-mic",
    "elden-cam",
    "elden-cam-af",
    "elden-cam-c2",
    "elden-cam-c2-thumb",
    "elden-cam-probe",
    "elden-charge-ctrl",
    "elden-charge-mode",
    "elden-dp",
    "elden-dp-audio",
    "elden-dp-mode",
    "elden-dpout",
    "elden-haptics",
    "elden-pen",
    "elden-pen-palm",
    "elden-pen-palm-grace-ms",
    "elden-sdhc",
    "elden-double-tap",
    "elden-touch-dma",
    "elden-touch-dma-hz",
    "erhai-backlight",
    "erhai-backlight-keys",
    "erhai-battery-percent",
    "erhai-boot-guard",
    "erhai-boot-guard-cpus",
    "erhai-boot-guard-exec",
    "erhai-boot-guard-ping",
    "erhai-boot-guard-test",
    "erhai-buttons",
    "erhai-charge-limit",
    "erhai-fbdump",
    "erhai-keyboard-lid",
    "erhai-keyboard-sim",
    "erhai-keyboard-trace",
    "erhai-panel-reset-reg",
    "erhai-panic-record",
    "erhai-panic-test",
    "erhai-port-events",
    "erhai-reset-after",
    "erhai-reset-cause-sdam",
    "erhai-reset-to",
    "erhai-tc-trace",
    "erhai-touch",
    "erhai-touch-fixed-rotate",
    "erhai-touch-geni-spi",
    "erhai-touch-inject",
    "erhai-ucsi-connector",
    "erhai-ucsi-observe",
    "ml-timeout-debug-ack",
    "native-gop-display",
    "native-gop-display-bars",
    "native-gop-display-builtin",
    "native-gop-display-color-log",
    "native-gop-display-copy",
    "native-gop-display-copy-ab",
    "native-gop-display-copy-threads",
    "native-gop-display-cursor",
    "native-gop-display-damage",
    "native-gop-display-damage-full",
    "native-gop-display-defer",
    "native-gop-display-fill",
    "native-gop-display-flip",
    "native-gop-display-flip-lossless",
    "native-gop-display-hw-cursor",
    "native-gop-display-mm",
    "native-gop-display-night-shift",
    "native-gop-display-refresh",
    "native-gop-display-rotate",
    "native-gop-display-shot",
    "native-gop-display-status",
    "native-gop-display-thumb",
    "native-gop-display-thumbs",
    "native-gop-display-vbl",
    "native-ufs-deliver",
    "native-ufs-diagnostics",
    "native-ufs-fault-test",
    "native-ufs-gdsc-sleep",
    "native-ufs-perf",
    "native-ufs-root",
    "native-ufs-suspend",
    "native-ufs-suspend-abort-test",
    "native-ufs-suspend-cancel",
    "native-ufs-wb",
    "sm8750-bt",
    "sm8750-bt-park",
    "sm8750-cpuidle",
    "sm8750-cpuidle-pc",
    "sm8750-cpuidle-pd",
    "sm8750-cpuidle-period",
    "sm8750-dp",
    "sm8750-dpu",
    "sm8750-dpu-ahb-vote",
    "sm8750-dpu-cadence",
    "sm8750-dpu-cold",
    "sm8750-dpu-delay",
    "sm8750-dpu-ext-vig",
    "sm8750-dpu-flip",
    "sm8750-dpu-flush",
    "sm8750-dpu-measure",
    "sm8750-dpu-mode",
    "sm8750-dpu-panel",
    "sm8750-dpu-panel-engines",
    "sm8750-dpu-pcc",
    "sm8750-dpu-repeat",
    "sm8750-dpu-samples",
    "sm8750-dpu-sleep-scanout",
    "sm8750-dpu-smmu",
    "sm8750-dpu-status",
    "sm8750-dpu-still",
    "sm8750-dpu-watch",
    "sm8750-dpu-yuv",
    "sm8750-glink-intent-grant",
    "sm8750-gpu",
    "sm8750-gpu-boost",
    "sm8750-gpu-cohtest",
    "sm8750-gpu-delay",
    "sm8750-gpu-fault-test",
    "sm8750-gpu-idle",
    "sm8750-gpu-idle-ddr",
    "sm8750-gpu-idle-ms",
    "sm8750-gpu-ifpc",
    "sm8750-gpu-llcc",
    "sm8750-gpu-logger-ms",
    "sm8750-gpu-mem",
    "sm8750-gpu-mem-cap-mib",
    "sm8750-gpu-mem-ws-reserve-mib",
    "sm8750-gpu-slumber",
    "sm8750-gpu-stop",
    "sm8750-gpu-survey",
    "sm8750-gpu-suspend",
    "sm8750-gpu-suspend-display-ms",
    "sm8750-gpu-suspend-fail-test",
    "sm8750-gpu-suspend-rails",
    "sm8750-gpu-suspend-wake",
    "sm8750-gpu-suspend-wake-ms",
    "sm8750-gpu-trace",
    "sm8750-gpu-user-vm",
    "sm8750-gpu-wire-workers",
    "sm8750-llcc-audit",
    "sm8750-llcc-early",
    "sm8750-llcc-island",
    "sm8750-llcc-island-live",
    "sm8750-llcc-island-ok",
    "sm8750-pm-probe",
    "sm8750-policy",
    "sm8750-policy-display-tick",
    "sm8750-policy-kbd",
    "sm8750-policy-kbd-holdoff",
    "sm8750-policy-lid",
    "sm8750-policy-lid-arm",
    "sm8750-policy-lid-sleep-ac",
    "sm8750-policy-powerkey",
    "sm8750-power",
    "sm8750-power-delay",
    "sm8750-power-fw",
    "sm8750-reboot-grace",
    "sm8750-rotate",
    "sm8750-rotate-cover",
    "sm8750-rotate-map",
    "sm8750-rotate-test",
    "sm8750-rtc",
    "sm8750-rtc-offset",
    "sm8750-rtc-sdam-offset",
    "sm8750-sensors",
    "sm8750-sensors-accel-batch",
    "sm8750-sensors-accel-cover",
    "sm8750-sensors-accel-hz",
    "sm8750-sensors-als",
    "sm8750-sensors-axes",
    "sm8750-sensors-bank",
    "sm8750-sensors-channel",
    "sm8750-sensors-condition-trace",
    "sm8750-sensors-delay",
    "sm8750-sensors-log",
    "sm8750-sensors-nopack",
    "sm8750-sensors-rotate",
    "sm8750-sensors-rpc-deadline",
    "sm8750-sensors-rpc-frame",
    "sm8750-sensors-rpc-ladder",
    "sm8750-sensors-rpc-pa",
    "sm8750-sensors-settle",
    "sm8750-sensors-smmu",
    "sm8750-sleep",
    "sm8750-sleep-cancel",
    "sm8750-sleep-cancel-test",
    "sm8750-sleep-hall-gpio",
    "sm8750-sleep-kbd-gpio",
    "sm8750-sleep-max",
    "sm8750-sleep-park",
    "sm8750-sleep-poll",
    "sm8750-sleep-state",
    "sm8750-sleep-test",
    "sm8750-sleep-test-count",
    "sm8750-sleep-wake",
    "sm8750-sleep-wdt",
    "sm8750-thermal",
    "sm8750-thermal-gpu-mhz",
    "sm8750-torch",
    "sm8750-usb",
    "sm8750-usb-cold",
    "sm8750-usb-cold-sim",
    "sm8750-usb-cold-steps",
    "sm8750-usb-cold-wait",
    "sm8750-usb-delay",
    "sm8750-usb-handoff",
    "sm8750-usb-hid",
    "sm8750-usb-hid-hold",
    "sm8750-usb-net",
    "sm8750-usb-net-fifo",
    "sm8750-usb-net-txflow",
    "sm8750-usb-phy",
    "sm8750-usb-phyread",
    "sm8750-usb-pid",
    "sm8750-usb-poke",
    "sm8750-usb-replay",
    "sm8750-usb-shell",
    "sm8750-usb-smmu",
    "sm8750-usb-spmi",
    "sm8750-usb-trace",
    "sm8750-usb-utmi",
    "sm8750-usb-wedge-sim",
    "sm8750-usbhost",
    "sm8750-usbhost-a2",
    "sm8750-usbhost-attach",
    "sm8750-usbhost-back",
    "sm8750-usbhost-csr",
    "sm8750-usbhost-debounce",
    "sm8750-usbhost-delay",
    "sm8750-usbhost-diagnostic-seconds",
    "sm8750-usbhost-handoff",
    "sm8750-usbhost-irq",
    "sm8750-usbhost-mux",
    "sm8750-usbhost-period",
    "sm8750-usbhost-probe",
    "sm8750-usbhost-qmp",
    "sm8750-usbhost-reset",
    "sm8750-usbhost-slots",
    "sm8750-usbhost-smmu",
    "sm8750-usbhost-spmi",
    "sm8750-usbhost-test-loan",
    "sm8750-usbhost-uor",
    "sm8750-usbhost-utmi",
    "sm8750-usbhost-watch",
    "sm8750-usbhost-xhci",
    "sm8750-uva47",
    "sm8750-video",
    "sm8750-video-carveout",
    "sm8750-video-cc",
    "sm8750-video-unload",
    "sm8750-video-vt",
    "sm8750-wake-log",
    "sm8750-wifi",
    "sm8750-wifi-apple80211",
    "sm8750-wifi-apple80211-accept",
    "sm8750-wifi-apple80211-gaps",
    "sm8750-wifi-apple80211-uc",
    "sm8750-wifi-band",
    "sm8750-wifi-bgscan",
    "sm8750-wifi-boot-on",
    "sm8750-wifi-bssid",
    "sm8750-wifi-clientwait",
    "sm8750-wifi-cmddb",
    "sm8750-wifi-country",
    "sm8750-wifi-crashtest",
    "sm8750-wifi-ctxearly",
    "sm8750-wifi-deadline",
    "sm8750-wifi-defer",
    "sm8750-wifi-delay",
    "sm8750-wifi-dma",
    "sm8750-wifi-droptest",
    "sm8750-wifi-fastrestart",
    "sm8750-wifi-fwtimeout",
    "sm8750-wifi-gen",
    "sm8750-wifi-haltwatch",
    "sm8750-wifi-hwcg",
    "sm8750-wifi-idle-tick",
    "sm8750-wifi-iova",
    "sm8750-wifi-join-current",
    "sm8750-wifi-kickout-ends",
    "sm8750-wifi-l6hold",
    "sm8750-wifi-l6pace",
    "sm8750-wifi-l6pre",
    "sm8750-wifi-l6regwait",
    "sm8750-wifi-l7",
    "sm8750-wifi-l7cands",
    "sm8750-wifi-l7file",
    "sm8750-wifi-l7frame",
    "sm8750-wifi-l7hold",
    "sm8750-wifi-l7scans",
    "sm8750-wifi-l7step",
    "sm8750-wifi-l7tries",
    "sm8750-wifi-l7wait",
    "sm8750-wifi-l8",
    "sm8750-wifi-l8blocks",
    "sm8750-wifi-l8status",
    "sm8750-wifi-l8tracems",
    "sm8750-wifi-mode",
    "sm8750-wifi-native-boot",
    "sm8750-wifi-noc",
    "sm8750-wifi-phy",
    "sm8750-wifi-physeq",
    "sm8750-wifi-poll-adapt",
    "sm8750-wifi-ps",
    "sm8750-wifi-psidle",
    "sm8750-wifi-qmitimeout",
    "sm8750-wifi-ras",
    "sm8750-wifi-rcg",
    "sm8750-wifi-rddm",
    "sm8750-wifi-rejoin",
    "sm8750-wifi-reopool",
    "sm8750-wifi-repeat",
    "sm8750-wifi-restart",
    "sm8750-wifi-restarts",
    "sm8750-wifi-rxba",
    "sm8750-wifi-samples",
    "sm8750-wifi-scanwait",
    "sm8750-wifi-shadow",
    "sm8750-wifi-sheng",
    "sm8750-wifi-sleepoff",
    "sm8750-wifi-smmu",
    "sm8750-wifi-socreset",
    "sm8750-wifi-spmi",
    "sm8750-wifi-stop",
    "sm8750-wifi-tx-opt",
    "sm8750-wifi-txerr",
    "sm8750-wifi-wake",
    "sm8750-wifi-wmitimeout",
})



def _edit_distance(a: str, b: str) -> int:
    """Compute Levenshtein edit distance between two ASCII boot-arg keys."""
    if a == b:
        return 0
    if not a:
        return len(b)
    if not b:
        return len(a)
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        cur = [i] + [0] * len(b)
        for j, cb in enumerate(b, 1):
            cost = 0 if ca == cb else 1
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
        prev = cur
    return prev[-1]


def check_boot_arg_keys(tokens: list[str] | set[str]) -> list[str]:
    """Reject unknown or misspelled board/driver boot-arg keys under KNOWN_BOARD_BOOT_ARG_PREFIXES (Pitfall #56)."""
    errors: list[str] = []
    seen_bad: set[str] = set()
    for tok in sorted(tokens):
        key = tok.split("=", 1)[0]
        if not key.startswith(KNOWN_BOARD_BOOT_ARG_PREFIXES):
            continue
        if key in KNOWN_BOARD_BOOT_ARG_KEYS or key in seen_bad:
            continue
        seen_bad.add(key)
        if key == "sm8750-sleep-max-s":
            errors.append(
                "FORBIDDEN: boot-arg typo 'sm8750-sleep-max-s=...' is silently ignored by XNU "
                "(leaves max=0 s unlimited sleep); use exact 'sm8750-sleep-max=<seconds>'"
            )
            continue
        best_dist = 999
        best_key = ""
        for cand in KNOWN_BOARD_BOOT_ARG_KEYS:
            d = _edit_distance(key, cand)
            if d < best_dist or (d == best_dist and cand < best_key):
                best_dist = d
                best_key = cand
        if best_key and best_dist <= 4:
            errors.append(
                f"FORBIDDEN: unknown/misspelled boot-arg key '{key}' "
                f"(closest valid key: '{best_key}', edit distance {best_dist}; "
                f"XNU silently ignores unrecognized boot-args!)"
            )
        else:
            errors.append(
                f"FORBIDDEN: unknown boot-arg key '{key}' not in verified allowlist "
                f"(XNU silently ignores unrecognized boot-args!)"
            )
    return errors


def check_pre_sleep_safety(boot_args: str, sleep_sysctl: str | None = None) -> tuple[bool, str]:
    """Assert sm8750-sleep-max > 0 in boot-args (and live machdep.sm8750_sleep if provided) before unattended pmset sleepnow."""
    tokens = boot_args.split()
    key_errs = check_boot_arg_keys(tokens)
    if key_errs:
        return False, "; ".join(key_errs)
    max_vals = [t.split("=", 1)[1] for t in tokens if t.startswith("sm8750-sleep-max=")]
    if not max_vals:
        return (
            False,
            "PRE-SLEEP SAFETY BLOCK: 'sm8750-sleep-max=<seconds>' missing from boot-args "
            "(unattended pmset sleepnow would enter unlimited s2idle!)",
        )
    try:
        boot_max = int(max_vals[-1], 0)
    except ValueError:
        return False, f"PRE-SLEEP SAFETY BLOCK: unparseable sm8750-sleep-max={max_vals[-1]!r}"
    if boot_max <= 0:
        return (
            False,
            f"PRE-SLEEP SAFETY BLOCK: sm8750-sleep-max={boot_max} must be > 0 before unattended pmset sleepnow",
        )
    if sleep_sysctl is not None:
        s = sleep_sysctl.strip()
        if not re.search(r"\bon\s*;", s):
            return False, f"PRE-SLEEP SAFETY BLOCK: machdep.sm8750_sleep is not 'on;': {s[:120]}"
        m_max = re.search(r"\bmax\s+(\d+)\s+s\b", s)
        if not m_max:
            return False, f"PRE-SLEEP SAFETY BLOCK: could not parse 'max <N> s' from machdep.sm8750_sleep: {s[:120]}"
        live_max = int(m_max.group(1))
        if live_max <= 0:
            return (
                False,
                f"PRE-SLEEP SAFETY BLOCK: live machdep.sm8750_sleep reports max {live_max} s "
                f"(unlimited sleep — unattended pmset sleepnow refused!)",
            )
        if live_max != boot_max:
            return (
                False,
                f"PRE-SLEEP SAFETY BLOCK: boot-arg sm8750-sleep-max={boot_max} s != live machdep.sm8750_sleep max {live_max} s",
            )
        return True, f"PRE-SLEEP SAFE: sm8750-sleep-max={boot_max} s (live machdep.sm8750_sleep max {live_max} s)"
    return True, f"PRE-SLEEP SAFE: sm8750-sleep-max={boot_max} s"


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def extract_boot_args(data: bytes) -> str | None:
    idx = data.find(b"-v sheng-smp=")
    if idx < 0:
        idx = data.find(b"sheng-smp=")
    if idx < 0:
        return None
    end = data.find(b"\x00", idx)
    if end < 0:
        end = min(len(data), idx + 2048)
    head = data[idx:end].decode("ascii", errors="replace").strip()

    # boot-build-kc.py splits boot-args > 896 B into CommandLine + ADT /chosen/erhai-boot-args
    # ADT property encoding: 32-byte NUL-padded name + uint32le length + value bytes.
    adt_key = b"erhai-boot-args".ljust(32, b"\x00")
    kidx = data.find(adt_key)
    if kidx >= 0 and kidx + 36 <= len(data):
        (val_len,) = struct.unpack_from("<I", data, kidx + 32)
        if 0 < val_len <= 4096 and kidx + 36 + val_len <= len(data):
            tail = data[kidx + 36 : kidx + 36 + val_len].rstrip(b"\x00").decode("ascii", errors="replace").strip()
            if tail:
                return f"{head} {tail}"
    return head


def inspect_boot_bin(path: Path) -> dict:
    data = path.read_bytes()
    drivers = sorted(set(m.decode("ascii") for m in DRIVER_RE.findall(data)))
    boot_args_str = extract_boot_args(data)
    boot_args_tokens = boot_args_str.split() if boot_args_str else []
    return {
        "path": str(path),
        "size": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
        "drivers": drivers,
        "boot_args": boot_args_str,
        "boot_args_tokens": boot_args_tokens,
        "raw": data,
    }


def check_cdsp_shell_pin(data: bytes, fw: dict) -> list[str]:
    """Match the optional tensor loader to the same pin as native/stage.py."""
    if b"libelden_mix_skel.so" not in data and b"verified local V79 factory shell" not in data:
        return []
    try:
        with DEFAULT_CONFIG.open("rb") as f:
            expected = tomllib.load(f)["firmware"]["cdsp_user_shell_sha256"]
    except (OSError, KeyError, tomllib.TOMLDecodeError):
        return ["CDSP tensor diagnostic requires the repository factory shell pin"]
    if not isinstance(expected, str) or not re.fullmatch(r"[0-9a-f]{64}", expected):
        return ["Invalid CDSP factory shell SHA-256"]
    # Private boot profiles may predate this diagnostic. They must never
    # replace the build-time digest with a different device's firmware.
    if fw.get("cdsp_user_shell_sha256", expected) != expected:
        return ["CDSP factory shell pin conflicts with the repository pin"]
    if bytes.fromhex(expected) not in data:
        return ["CDSP tensor diagnostic missing the pinned factory shell SHA-256"]
    return []


GUNYAH_ABI = re.compile(rb"elden-gh-abi-v1-[0-9a-f]{24}")
GUNYAH_EFI_PATHS = ("EFI/BOOT/BOOTAA64.EFI", "EFI/UNIXNU/UNIXNU.EFI")
GUNYAH_BOOT_PATHS = ("EFI/DARWIN/BOOT.BIN", "EFI/UNIXNU/BOOT.BIN")


def requires_gunyah_pair(path: Path) -> bool:
    """Detect either half of a Gunyah pair, including a damaged or old ABI."""
    markers = (b"elden-gh-abi-", b"org.erhai.driver.Sm8750Gunyah", b"elden-gunyah-vm\0")
    previous = b""
    with path.open("rb") as stream:
        while block := stream.read(1 << 20):
            data = previous + block
            if any(marker in data for marker in markers):
                return True
            previous = block[-64:]
    return False


def factory_config(cfg: dict, profile_name: str) -> dict:
    """Derive one VM profile without weakening the original profile or OTA gate."""
    spec = cfg.get("gunyah_experiment", {})
    abi = spec.get("factory_abi", "")
    if (not spec.get("base_profile") or profile_name != spec["base_profile"]
            or not GUNYAH_ABI.fullmatch(abi.encode())
            or spec.get("bundle_id") != "org.erhai.driver.Sm8750Gunyah"):
        raise ValueError("Expected the pinned elden Docker base profile and loader ABI")
    base = cfg["profiles"][profile_name]
    vm = dict(base, gunyah_mode="vm", gunyah_abi=abi, modules=[*base["modules"], "Sm8750Gunyah"],
              required_bundle_ids=[*base["required_bundle_ids"], spec["bundle_id"]])
    return dict(cfg, profiles=dict(cfg["profiles"], gunyah_vm=vm))


def check_gunyah_abi(prof: dict, data: bytes, name: str) -> list[str]:
    """Both components must contain the same single, NUL-terminated wire ID."""
    if not prof.get("gunyah_mode"):
        return [f"Experimental Gunyah ABI in standard {name}"] if b"elden-gh-abi-" in data else []
    abi = prof.get("gunyah_abi", "")
    if (not isinstance(abi, str) or not GUNYAH_ABI.fullmatch(abi.encode())
            or data.count(b"elden-gh-abi-") != data.count(abi.encode() + b"\0")
            or abi.encode() + b"\0" not in data
            or b"elden-gunyah-abi\0" not in data or b"gunyah-resource-manager\0" not in data):
        return [f"{name} missing or mismatched Gunyah loader ABI (Pitfall #169)"]
    return []


def check_gunyah_profile(profile_name: str, prof: dict, data: bytes) -> list[str]:
    """Prevent an experimental VM kernel from shipping as a production or probe image."""
    bundle = "org.erhai.driver.Sm8750Gunyah"
    mode = prof.get("gunyah_mode")
    markers = {m for m in ("probe", "rm", "vm") if f"elden-gunyah-{m}".encode() in data}
    present = bundle.encode() in data
    if mode is None:
        return (["Experimental Sm8750Gunyah in a standard profile"] if present or markers
                else check_gunyah_abi(prof, data, "BOOT.BIN"))
    if (mode not in ("probe", "rm", "vm") or profile_name != f"gunyah_{mode}"
            or f"elden-gunyah-{mode}\0".encode() not in data
            or not present or markers != {mode} or "Sm8750Gunyah" not in prof.get("modules", [])
            or bundle not in prof.get("required_bundle_ids", [])):
        return ["Gunyah driver or mode marker does not match experimental profile"]
    return check_gunyah_abi(prof, data, "BOOT.BIN")


def check_boot_bin(
    path: Path,
    cfg: dict,
    profile_name: str,
    strict_caution: bool = False,
    allow_unlisted_lenovo_mbn: bool = False,
) -> tuple[list[str], list[str], dict]:
    errors: list[str] = []
    warnings: list[str] = []

    if not path.is_file():
        return [f"BOOT.BIN not found: {path}"], warnings, {}

    profiles = cfg.get("profiles", {})
    if profile_name not in profiles:
        return [f"Unknown profile '{profile_name}'. Available: {sorted(profiles.keys())}"], warnings, {}

    prof = profiles[profile_name]
    info = inspect_boot_bin(path)
    data = info["raw"]
    drivers_set = set(info["drivers"])
    errors.extend(check_gunyah_profile(profile_name, prof, data))

    # 1. Banned modules — absolute hard fail (plus audio opt-in ban on non-AW88461 profiles)
    banned = list(cfg["modules"]["banned_bundle_ids"])
    if not prof.get("require_elden_aw88461", False):
        banned.extend(cfg["modules"].get("audio_opt_in_bundle_ids", ["org.erhai.driver.ErhaiAudio", "org.erhai.driver.ErhaiAudioOutput"]))
    leaked = [b for b in banned if b in drivers_set or b.encode("ascii") in data]
    if leaked:
        errors.append(f"BANNED module(s) leaked into {path.name}: {leaked}")

    # 2. Caution modules — transparent warning (or fail if --strict-caution)
    caution = [c for c in cfg["modules"].get("caution_bundle_ids", []) if c in drivers_set]
    if caution:
        msg = f"Caution board module(s) present in {path.name}: {caution}"
        if strict_caution:
            errors.append(msg)
        else:
            warnings.append(msg)

    # 3. Required profile modules
    req_mods = prof.get("required_bundle_ids", [])
    missing_mods = [m for m in req_mods if m not in drivers_set]
    if missing_mods:
        errors.append(f"Required module(s) missing for profile '{profile_name}': {missing_mods}")

    # 4. Boot-args checks
    if not info["boot_args"]:
        errors.append(f"Could not locate boot-args string in {path.name}")
    else:
        tokens = set(info["boot_args_tokens"])
        token_map: dict[str, list[str]] = {}
        for tok in info["boot_args_tokens"]:
            if "=" in tok:
                k, v = tok.split("=", 1)
                token_map.setdefault(k, []).append(v)

        missing_args: list[str] = []
        for a in cfg["modules"].get("required_boot_args", []):
            if a not in tokens:
                missing_args.append(a)
        for a in prof.get("extra_boot_args", []):
            key = a.split("=", 1)[0]
            if key in TUNABLE_PROFILE_BOOT_ARG_KEYS:
                if key not in token_map:
                    missing_args.append(a)
            elif a not in tokens:
                missing_args.append(a)
        if missing_args:
            errors.append(f"Required boot-arg(s) missing for profile '{profile_name}': {missing_args}")

        # Format / safety range checks for tunable profile boot-args
        for cc in token_map.get("sm8750-wifi-country", []):
            if not re.fullmatch(r"[A-Z]{2}", cc):
                errors.append(
                    f"FORBIDDEN: invalid sm8750-wifi-country={cc!r} (must be 2-letter uppercase ISO-3166 country code, e.g. CN, US, JP)"
                )
        for ws_res in token_map.get("sm8750-gpu-mem-ws-reserve-mib", []):
            try:
                ws_mib = int(ws_res, 0)
                if not (0 <= ws_mib <= 4096):
                    errors.append(
                        f"FORBIDDEN: sm8750-gpu-mem-ws-reserve-mib={ws_mib} out of safe range 0..4096 MiB"
                    )
            except ValueError:
                errors.append(f"Unparseable sm8750-gpu-mem-ws-reserve-mib={ws_res}")
        for dpu_m in token_map.get("sm8750-dpu-mode", []):
            try:
                dm_val = int(dpu_m, 0)
                if not (0 <= dm_val <= 4):
                    errors.append(f"FORBIDDEN: unsupported sm8750-dpu-mode={dm_val} (allowed 0..4)")
            except ValueError:
                errors.append(f"Unparseable sm8750-dpu-mode={dpu_m}")
        for dpu_s in token_map.get("sm8750-dpu-still", []):
            if dpu_s not in ("0", "1"):
                errors.append(f"FORBIDDEN: unsupported sm8750-dpu-still={dpu_s} (only 0 or 1 allowed)")
        kc_audio_blob = _kernel_payload_slice(data)
        has_hw_rms_agc = AW88461_HAGC_RMS_MARKER in kc_audio_blob
        min_audio_atten = 53 if has_hw_rms_agc else 107
        atten_floor_desc = "Hardware RMS AGC floor" if has_hw_rms_agc else "~-9 dB anti-burnout floor"
        atten_list = token_map.get("elden-audio-atten", [])
        if len(atten_list) > 1:
            errors.append(
                f"AUDIO SAFETY REDLINE: duplicate elden-audio-atten arguments ({', '.join(atten_list)})!"
            )
        for atten_raw in atten_list:
            try:
                atten_v = int(atten_raw, 0)
                if atten_v < min_audio_atten or atten_v > 255:
                    errors.append(
                        f"AUDIO SAFETY REDLINE: elden-audio-atten={atten_v} outside safe range {min_audio_atten}..255 ({atten_floor_desc})!"
                    )
            except ValueError:
                errors.append(f"Unparseable elden-audio-atten={atten_raw}")

        # Hard invariant: ErhaiTouch requires native-gop-display-builtin=1 (0 breaks direct touch routing)
        if "org.erhai.driver.ErhaiTouch" in req_mods and "native-gop-display-builtin=0" in tokens:
            errors.append("FORBIDDEN: native-gop-display-builtin=0 breaks ErhaiTouch direct-touch routing; must be 1")

        # Hard invariant: native-gop-display-rotate and erhai-touch-fixed-rotate must stay in lockstep (0 or 90)
        disp_rot_vals = [t.split("=", 1)[1] for t in tokens if t.startswith("native-gop-display-rotate=")]
        touch_rot_vals = [t.split("=", 1)[1] for t in tokens if t.startswith("erhai-touch-fixed-rotate=")]
        disp_rot = disp_rot_vals[0] if disp_rot_vals else "0"
        touch_rot = touch_rot_vals[0] if touch_rot_vals else "0"
        if disp_rot not in ("0", "90"):
            errors.append(f"FORBIDDEN: unsupported native-gop-display-rotate={disp_rot} (only 0 or 90 supported)")
        if touch_rot not in ("0", "90"):
            errors.append(f"FORBIDDEN: unsupported erhai-touch-fixed-rotate={touch_rot} (only 0 or 90 supported)")
        if "org.erhai.driver.ErhaiTouch" in req_mods and disp_rot != touch_rot:
            errors.append(
                f"FORBIDDEN: native-gop-display-rotate={disp_rot} and erhai-touch-fixed-rotate={touch_rot} "
                f"must be paired in lockstep when ErhaiTouch is enabled (unpaired 90-deg causes display/touch mismatch)"
            )

        # Hard invariant: erhai-boot-guard must be present and >= 180s (warn if < 300s)
        guard_vals = [int(t.split("=", 1)[1], 0) for t in tokens if t.startswith("erhai-boot-guard=") and t.split("=", 1)[1].isdigit()]
        if not guard_vals:
            errors.append("Required boot-arg 'erhai-boot-guard=<seconds>' missing (32s hardware watchdog hazard!)")
        elif guard_vals[0] < 180:
            errors.append(f"erhai-boot-guard={guard_vals[0]} is too short (< 180s)")
        elif guard_vals[0] < 300:
            warnings.append(f"erhai-boot-guard={guard_vals[0]} < 300s (may trip on slow post-power-cut APFS fsck)")

        # Hard invariant: if sm8750-usb=2 is active on elden, forbid kStepRepeater (bit 1 = erhai PMIC @fd00)
        if "sm8750-usb=2" in tokens:
            step_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("sm8750-usb-cold-steps=")]
            if not step_toks:
                errors.append("sm8750-usb=2 without sm8750-usb-cold-steps defaults to touching PMIC repeater @fd00; set 0x15!")
            else:
                try:
                    step_val = int(step_toks[0], 0)
                    if step_val & 0x02:
                        errors.append(
                            f"FORBIDDEN: sm8750-usb-cold-steps={step_toks[0]} has bit 1 (kStepRepeater @fd00) set; "
                            f"elden uses external NXP PTN3222 @4f (use 0x15)"
                        )
                    if not (step_val & 0x01):
                        warnings.append(
                            f"sm8750-usb-cold-steps={step_toks[0]} omits bit 0 (kStepRails); "
                            f"USB may fail to enumerate on cold boot (recommended 0x15)"
                        )
                except ValueError:
                    errors.append(f"Unparseable sm8750-usb-cold-steps={step_toks[0]}")

        # Hard invariant (Stage 4 Batch 9A / Pitfall #34): portrait rotate=0 profile must use
        # right-handed sm8750-sensors-axes=a-x+y-z (a+x-y-z inverts auto-rotation by 180 deg).
        if disp_rot == "0" and "sm8750-sensors-axes=a+x-y-z" in tokens:
            errors.append(
                "FORBIDDEN: sm8750-sensors-axes=a+x-y-z inverts portrait (rotate=0) auto-rotation by 180 deg; "
                "use right-handed sm8750-sensors-axes=a-x+y-z"
            )

        # Hard invariant (Stage 4 N3): never mix native-gop-display-flip=1 (DPU zero-copy) with
        # native-gop-display-rotate=90 unless hardware inline DPU rotation is verified.
        if "native-gop-display-flip=1" in tokens and "native-gop-display-rotate=90" in tokens:
            errors.append(
                "FORBIDDEN: native-gop-display-flip=1 combined with native-gop-display-rotate=90 "
                "(DPU scanout lacks verified 90-deg inline rotation; would display garbled unrotated frames)"
            )

        # Hard invariant (Pitfall #69): when sm8750-usbhost is enabled, Sm8750UsbHost must
        # keep pure power-only PD wall chargers (provider=0, PD, partnerFlags=0) in Device mode
        # so they never wake xHCI or assert Sm8750Policy sm8750-policy-usb-sleep-hold.
        usbhost_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("sm8750-usbhost=")]
        if usbhost_toks and usbhost_toks[0] != "0":
            if b"long-edge UFP (fallback)" in data:
                errors.append(
                    f"PITFALL #69 USB PD CHARGER GUARD: {path.name} contains buggy 'long-edge UFP (fallback)' "
                    f"mux branch (causes pure PD wall chargers to wake xHCI and block s2idle; rebuild Sm8750UsbHost)"
                )
            if b"sm8750-usbhost-mux-why" in data:
                for marker in (b"UCSI: power-only PD charger", b"long-edge device (power-only PD charger)"):
                    if marker not in data:
                        errors.append(
                            f"PITFALL #69 USB PD CHARGER GUARD: sm8750-usbhost={usbhost_toks[0]} requires "
                            f"'{marker.decode('ascii')}' marker in {path.name} (rebuild Sm8750UsbHost)"
                        )

        # Hard invariant (Stage 4 N5): elden has no WCD9390-USBSS; block erhai-port-events != 0
        # UNLESS DP-0 read-only FSA4480 observer (elden-dp=1 or v0.17.0 sm8750-dp=1 + EldenDpFsa4480: marker) is active.
        pe_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("erhai-port-events=")]
        dp_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("elden-dp=")]
        sm_dp_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("sm8750-dp=")]
        if dp_toks:
            if dp_toks[0] not in ("0", "1"):
                errors.append(
                    f"DP-0 READ-ONLY REDLINE: unsupported elden-dp={dp_toks[0]} (only 0 or 1 read-only allowed)"
                )
            elif dp_toks[0] == "1" and b"EldenDpFsa4480:" not in data:
                errors.append(
                    f"DP-0 READ-ONLY REDLINE: elden-dp=1 requires 'EldenDpFsa4480:' marker in {path.name} "
                    f"(rebuild Sm8750Dp with ERHAI_BOARD=elden)"
                )
        if sm_dp_toks:
            if sm_dp_toks[0] not in ("0", "1", "2", "3"):
                errors.append(
                    f"DP REDLINE: unsupported sm8750-dp={sm_dp_toks[0]} (only 0..3 allowed)"
                )
            elif sm_dp_toks[0] != "0" and b"EldenDpFsa4480:" not in data:
                errors.append(
                    f"DP REDLINE: sm8750-dp={sm_dp_toks[0]} requires 'EldenDpFsa4480:' marker in {path.name} "
                    f"(rebuild Sm8750UsbHost/Sm8750Dp with ERHAI_BOARD=elden; forbids WCD939x USBSS)"
                )
        if pe_toks and pe_toks[0] != "0":
            dp_arg_ok = (bool(dp_toks) and dp_toks[0] == "1") or (bool(sm_dp_toks) and sm_dp_toks[0] in ("1", "2", "3"))
            dp0_ok = (pe_toks[0] == "1") and dp_arg_ok and (b"EldenDpFsa4480:" in data)
            if not dp0_ok:
                errors.append(
                    f"FORBIDDEN: erhai-port-events={pe_toks[0]} (elden has no WCD9390-USBSS; "
                    f"requires elden-dp=1 or sm8750-dp=1 + EldenDpFsa4480: marker, or keep erhai-port-events=0)"
                )

        # Hard invariant (Stage 4 N4): block sm8750-video >= 3 (firmware load) unless Lenovo vpu35 pin exists.
        vid_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("sm8750-video=")]
        if vid_toks:
            try:
                vid_lvl = int(vid_toks[0], 0)
                if vid_lvl >= 3 and "vpu35_mbn_sha256" not in cfg.get("firmware", {}):
                    errors.append(
                        f"FORBIDDEN: sm8750-video={vid_lvl} loads VPU firmware without a pinned Lenovo "
                        f"firmware.vpu35_mbn_sha256 in elden_config.toml (risk of OnePlus vpu35_4v.mbn leak!)"
                    )
            except ValueError:
                errors.append(f"Unparseable sm8750-video={vid_toks[0]}")

        # Hard invariant (Stage 4 Batch 4B / Pitfall #26): when sm8750-sleep=1 is enabled without
        # Sm8750Dpu cold panel/DSI/MDSS restore (org.erhai.driver.Sm8750Dpu + sm8750-dpu>=2 +
        # sm8750-dpu-cold>=3), ss3 (state>=3) collapses CXSD/DDR and gpu-suspend-rails=0 drops
        # CX/MX, killing UEFI video-mode GOP scanout (permanent black wake).
        # Also block nonexistent hall-lid (bit 1) / pogo-kbd (bit 4) wake bits when lid/kbd are disabled.
        sleep_on = any(t == "sm8750-sleep=1" for t in tokens)
        dpu_lvl_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("sm8750-dpu=")]
        dpu_cold_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("sm8750-dpu-cold=")]
        try:
            dpu_lvl = int(dpu_lvl_toks[0], 0) if dpu_lvl_toks else 0
        except ValueError:
            dpu_lvl = 0
        try:
            dpu_cold = int(dpu_cold_toks[0], 0) if dpu_cold_toks else 0
        except ValueError:
            dpu_cold = 0
        dpu_cold_ready = (
            "org.erhai.driver.Sm8750Dpu" in drivers_set
            and dpu_lvl >= 2
            and dpu_cold >= 3
        )
        if sleep_on:
            state_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("sm8750-sleep-state=")]
            if state_toks and not dpu_cold_ready:
                try:
                    st_val = int(state_toks[0], 0)
                    if st_val >= 3:
                        errors.append(
                            f"FORBIDDEN: sm8750-sleep-state={st_val} (ss3 CXSD/DDR collapse) without "
                            f"Sm8750Dpu cold restore (sm8750-dpu>=2 + sm8750-dpu-cold>=3) kills live UEFI GOP "
                            f"scanout on elden (use state=2 or enable verified Sm8750Dpu cold path)"
                        )
                except ValueError:
                    errors.append(f"Unparseable sm8750-sleep-state={state_toks[0]}")

            if "sm8750-gpu-suspend=1" in tokens and not dpu_cold_ready:
                rail_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("sm8750-gpu-suspend-rails=")]
                try:
                    rail_val = int(rail_toks[0], 0) if rail_toks else 0
                    if rail_val == 0:
                        errors.append(
                            "FORBIDDEN: sm8750-gpu-suspend=1 with sm8750-gpu-suspend-rails=0 (default) "
                            "without Sm8750Dpu cold restore (sm8750-dpu>=2 + sm8750-dpu-cold>=3) drops CX/MX "
                            "needed by live GOP scanout (pass sm8750-gpu-suspend-rails=0x140)"
                        )
                except ValueError:
                    errors.append(f"Unparseable sm8750-gpu-suspend-rails={rail_toks[0]}")

            wake_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("sm8750-sleep-wake=")]
            if wake_toks:
                try:
                    wake_mask = int(wake_toks[0], 0)
                    if (wake_mask & 0x02) and "sm8750-policy-lid=0" in tokens:
                        errors.append(
                            f"FORBIDDEN: sm8750-sleep-wake={wake_toks[0]} arms lid wake (bit 1) on elden "
                            f"with sm8750-policy-lid=0 (use 0x1 power key)"
                        )
                    if (wake_mask & 0x10) and "sm8750-policy-kbd=0" in tokens:
                        errors.append(
                            f"FORBIDDEN: sm8750-sleep-wake={wake_toks[0]} arms pogo-kbd wake (bit 4) on elden "
                            f"with sm8750-policy-kbd=0 (use 0x1 power key)"
                        )
                except ValueError:
                    errors.append(f"Unparseable sm8750-sleep-wake={wake_toks[0]}")

        # Hard invariant (Pitfalls #55/#56): reject ANY unknown/misspelled board/driver boot-arg key
        # (generalizes 'sm8750-sleep-max-s=' to all sm8750-*/elden-*/erhai-*/native-ufs-*/native-gop-*/ml-* keys).
        errors.extend(check_boot_arg_keys(info["boot_args_tokens"]))

        # Hard invariant (Wave 11 UFS 4.1 delivery pool): validate native-ufs-deliver mode in {0, 1, 2}.
        ufs_dlv_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("native-ufs-deliver=")]
        if ufs_dlv_toks and ufs_dlv_toks[0] not in ("0", "1", "2"):
            errors.append(
                f"FORBIDDEN: unsupported native-ufs-deliver={ufs_dlv_toks[0]} (only 0, 1, or 2 allowed)"
            )

        # Hard invariant (Perf P2/P3 / Pitfall #43): sm8750-gpu-llcc=1 (SCID 9/11) must keep
        # sm8750-llcc-island-live=1 (SCID 12 s2idle protection, P-NEG-1), sm8750-gpu-cohtest=1
        # (proves SMMU IO coherence for GPU-writable shared buffers), and sm8750-power-delay>=20
        # when sm8750-power is active (ordering fence so GPU programs LLCC before ADSP auth).
        llcc_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("sm8750-gpu-llcc=")]
        if llcc_toks:
            try:
                llcc_val = int(llcc_toks[0], 0)
            except ValueError:
                llcc_val = 0
                errors.append(f"Unparseable sm8750-gpu-llcc={llcc_toks[0]}")
            if llcc_val != 0:
                if "sm8750-llcc-island-live=1" not in tokens:
                    errors.append(
                        "FORBIDDEN: sm8750-gpu-llcc=1 requires sm8750-llcc-island-live=1 "
                        "(protects LLCC ISLAND1 SCID 12 across s2idle state=3, P-NEG-1)"
                    )
                if "sm8750-gpu-cohtest=1" not in tokens:
                    errors.append(
                        "FORBIDDEN: sm8750-gpu-llcc=1 requires sm8750-gpu-cohtest=1 "
                        "(must prove SMMU IO coherence for GPU-writable shared buffers)"
                    )
                pwr_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("sm8750-power=")]
                pwr_on = any(v != "0" for v in pwr_toks)
                if pwr_on:
                    pdelay_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("sm8750-power-delay=")]
                    if not pdelay_toks:
                        errors.append(
                            "FORBIDDEN: sm8750-gpu-llcc=1 with sm8750-power active requires "
                            "sm8750-power-delay>=20 (LLCC-before-ADSP ordering fence)"
                        )
                    else:
                        try:
                            if int(pdelay_toks[0], 0) < 20:
                                errors.append(
                                    f"FORBIDDEN: sm8750-power-delay={pdelay_toks[0]} < 20 with "
                                    f"sm8750-gpu-llcc=1 (risks ADSP auth racing GPU LLCC setup)"
                                )
                        except ValueError:
                            errors.append(f"Unparseable sm8750-power-delay={pdelay_toks[0]}")

        # Hard invariant (Pitfall #72): upstream v0.17.0+ 2-ring GPU preemption (A830Rings)
        # conflicts with sm8750-gpu-ifpc=1 (A830Rings::leave writes preemption keepalive against
        # IFPC-collapsed GX -> CX-on/GX-off watchdogs & CP_SW_FAULT_OPCODE_ERROR 0x100 storm).
        ifpc_toks = [t.split("=", 1)[1] for t in tokens if t.startswith("sm8750-gpu-ifpc=")]
        if ifpc_toks:
            try:
                ifpc_val = int(ifpc_toks[0], 0)
            except ValueError:
                ifpc_val = 0
                errors.append(f"Unparseable sm8750-gpu-ifpc={ifpc_toks[0]}")
            is_v017_gpu = (
                b"onepluspad-2pro-macos-0.17" in data
                or b"sm8750-dpu-still" in data
                or "v017" in profile_name
            )
            if ifpc_val != 0 and is_v017_gpu:
                errors.append(
                    f"FORBIDDEN (Pitfall #72): sm8750-gpu-ifpc={ifpc_toks[0]} is incompatible with "
                    f"v0.17.0+ 2-ring GPU preemption (triggers CX-on/GX-off watchdog & CP opcode 0x100 recovery storm); "
                    f"omit sm8750-gpu-ifpc (defaults to 0)"
                )

        # Hard invariant (Pitfall #73): upstream v0.17.0+ (commit 78081e9e) looks up backlight and
        # touch services by canonical IOService::nameMatching() ('sm8750-backlight' / 'sm8750-touch').
        # Verify each kext's own MH_FILESET entry payload (or synthetic blob) publishes its canonical name.
        is_v017_svc = (
            b"onepluspad-2pro-macos-0.17" in data
            or b"sm8750-dpu-still" in data
            or "v017" in profile_name
        )
        if is_v017_svc:
            def _fileset_entry_payload(blob: bytes, bundle_id: str) -> bytes | None:
                pos = blob.find(b"\xcf\xfa\xed\xfe", 0, min(len(blob), 65536))
                while pos >= 0 and pos + 32 <= len(blob):
                    _m, _c, _s, ftype, ncmds, _sc, _fl, _r = struct.unpack_from("<IIIIIIII", blob, pos)
                    if ftype == 12:
                        kc = blob[pos:]
                        off = 32
                        for _ in range(ncmds):
                            if off + 8 > len(kc):
                                break
                            cmd, csz = struct.unpack_from("<II", kc, off)
                            if csz < 8:
                                break
                            if cmd == 0x80000035 and off + 32 <= len(kc):
                                _vm, foff, name_off, _res = struct.unpack_from("<QQII", kc, off + 8)
                                nstart = off + name_off
                                nend = kc.find(b"\x00", nstart, off + csz)
                                name = kc[nstart : (nend if nend >= 0 else off + csz)].decode("ascii", "replace")
                                if name == bundle_id and foff + 32 <= len(kc):
                                    m2, _, _, _, n2, _, _, _ = struct.unpack_from("<IIIIIIII", kc, foff)
                                    if m2 == 0xFEEDFACF:
                                        o2 = foff + 32
                                        parts: list[bytes] = []
                                        for _ in range(n2):
                                            if o2 + 8 > len(kc):
                                                break
                                            c2, s2 = struct.unpack_from("<II", kc, o2)
                                            if s2 < 8:
                                                break
                                            if c2 == 0x19 and o2 + 56 <= len(kc):
                                                seg_foff, seg_fsz = struct.unpack_from("<QQ", kc, o2 + 40)
                                                if seg_fsz > 0 and seg_foff + seg_fsz <= len(kc):
                                                    parts.append(kc[seg_foff : seg_foff + seg_fsz])
                                            o2 += s2
                                        return b"".join(parts)
                            off += csz
                        return None
                    pos = blob.find(b"\xcf\xfa\xed\xfe", pos + 4, min(len(blob), 65536))
                return blob  # synthetic non-MH_FILESET buffer

            for b_id, svc_tok in (
                ("org.erhai.driver.Backlight", b"sm8750-backlight"),
                ("org.erhai.driver.ErhaiTouch", b"sm8750-touch"),
            ):
                if b_id in drivers_set:
                    ent = _fileset_entry_payload(data, b_id)
                    if ent is not None and svc_tok not in ent:
                        errors.append(
                            f"SERVICE NAME REDLINE (Pitfall #73): {b_id} in v0.17.0+ {path.name} missing "
                            f"canonical setName({svc_tok.decode('ascii')!r}) (breaks NativeGopDisplay sleep/wake "
                            f"backlight sync, brightness slider, or sm8750-rotated touch discovery)"
                        )

    # 5. Firmware digest checks
    fw = cfg["firmware"]
    errors.extend(check_cdsp_shell_pin(data, fw))

    def _allowed_fw_hex(primary_key: str, alt_key: str) -> list[str]:
        out: list[str] = []
        prim = fw.get(primary_key)
        if prim:
            out.append(prim)
        for extra in fw.get(alt_key, ()):
            if extra and extra not in out:
                out.append(extra)
        return out

    # v0.17.0+ drivers embed 3-tier Lenovo PIL auth ('Elden Attestation CA1' + 'Elden Root CA1')
    # so unlisted Lenovo TB322FC ZUXOS batches are authenticated at boot by QTEE PAS while OnePlus
    # hashes remain permanently banned. Auto-recognize this capability when both cert markers exist.
    has_v017_three_tier_pil = (
        b"Elden Attestation CA1" in data and b"Elden Root CA1" in data
    )
    effective_allow_unlisted_mbn = allow_unlisted_lenovo_mbn or has_v017_three_tier_pil

    if prof.get("require_lenovo_zap", False):
        allowed_zap = _allowed_fw_hex("zap_mbn_sha256", "zap_mbn_alt_sha256")
        oplus_zap = bytes.fromhex(fw["oplus_zap_sha256_banned"])
        cert_marker = fw["zap_cert_marker"].encode("ascii")
        if oplus_zap in data:
            errors.append(f"BANNED OPLUS gen80000_zap.mbn SHA-256 ({fw['oplus_zap_sha256_banned'][:12]}...) still present!")
        if cert_marker not in data:
            errors.append(f"Lenovo ZAP certificate marker '{fw['zap_cert_marker']}' NOT found in {path.name}")
        if not any(bytes.fromhex(h) in data for h in allowed_zap):
            shown = ", ".join(f"{h[:12]}..." for h in allowed_zap)
            if effective_allow_unlisted_mbn and cert_marker in data and oplus_zap not in data:
                via = "v0.17.0+ 3-tier Lenovo PIL auth" if has_v017_three_tier_pil else "--allow-unlisted-lenovo-mbn"
                warnings.append(
                    f"Unlisted ZUXOS gen80000_zap.mbn SHA-256 accepted under {via} "
                    f"(Lenovo '{fw['zap_cert_marker']}' present, OnePlus ZAP absent; QTEE PAS verifies signature at boot)"
                )
            else:
                errors.append(f"Lenovo gen80000_zap.mbn SHA-256 ({shown}) NOT found in {path.name}")

    if prof.get("require_touch_fw", False):
        allowed_touch = _allowed_fw_hex("touch_fw_sha256", "touch_fw_alt_sha256")
        touch_name = fw["touch_fw_name"].encode("ascii")
        banned_touch_hex = fw.get(
            "oplus_touch_fw_sha256_banned",
            "3e3596895975b28459b1937ea35c819b96386b82cbdcc9c61592af8488db702b",
        )
        if bytes.fromhex(banned_touch_hex) in data:
            errors.append(
                f"BANNED OnePlus touch firmware SHA-256 ({banned_touch_hex[:12]}...) still present in {path.name}!"
            )
        if touch_name not in data:
            errors.append(f"Lenovo touch firmware filename '{fw['touch_fw_name']}' NOT found in {path.name}")
        has_dynamic_touch_fw = b"ErhaiTouch: accepting unlisted Lenovo ZUXOS touch FW" in data
        if not any(bytes.fromhex(h) in data for h in allowed_touch):
            shown = ", ".join(f"{h[:12]}..." for h in allowed_touch)
            if (allow_unlisted_lenovo_mbn or has_dynamic_touch_fw) and touch_name in data and bytes.fromhex(banned_touch_hex) not in data:
                via = "dynamic NT36536 header auth" if has_dynamic_touch_fw else "--allow-unlisted-lenovo-mbn"
                warnings.append(
                    f"Unlisted ZUXOS {fw['touch_fw_name']} SHA-256 accepted under {via} "
                    f"(Lenovo touch filename present, OnePlus touch FW absent)"
                )
            else:
                errors.append(f"Lenovo touch firmware SHA-256 ({shown}) NOT found in {path.name}")

    if prof.get("require_lenovo_wifi", False):
        wifi_checks = [
            ("amss20.bin", "wifi_amss_sha256"),
            ("phy_ucode20.elf", "wifi_phy_ucode_sha256"),
            ("aux_ucode20.elf", "wifi_aux_ucode_sha256"),
            ("bdwlan.elf", "wifi_bdwlan_sha256"),
            ("regdb.bin", "wifi_regdb_sha256"),
            ("qdss_trace_config_v2.cfg", "wifi_qdss_sha256"),
        ]
        for fname, key in wifi_checks:
            if key in fw and bytes.fromhex(fw[key]) not in data:
                errors.append(f"Lenovo Wi-Fi {fname} SHA-256 ({fw[key][:12]}...) NOT found in {path.name}")
        banned_amss_hex = fw.get("oplus_amss_sha256_banned", "f89a5348a4076d4db062eb335ac97b5fb028397bd3d21c96a837fb138503d84e")
        if bytes.fromhex(banned_amss_hex) in data:
            errors.append(f"BANNED OnePlus Wi-Fi amss20.bin SHA-256 still present in {path.name}!")

    # Stage 4 N4 binary pin check: require Lenovo vpu35 digest & path and forbid OnePlus vpu35_4v.mbn
    vid_lvl_loaded = False
    boot_args_str = info.get("boot_args") or ""
    for t in boot_args_str.split():
        if t.startswith("sm8750-video="):
            try:
                if int(t.split("=", 1)[1], 0) >= 3:
                    vid_lvl_loaded = True
            except ValueError:
                pass
    if prof.get("require_lenovo_video", False) or vid_lvl_loaded:
        allowed_vpu = _allowed_fw_hex("vpu35_mbn_sha256", "vpu35_mbn_alt_sha256")
        vpu_name = fw.get("vpu35_mbn_name", "Sm8750Video-elden/vpu35_4v.mbn").encode("ascii")
        banned_vpu_hex = fw.get("oplus_vpu35_sha256_banned", "4fbe0a9709449bbb714a20acad9503b5e4e8feff51e0b76988370d1e753f9c65")
        if vpu_name not in data:
            errors.append(f"Lenovo VPU firmware path '{vpu_name.decode()}' NOT found in {path.name}")
        if bytes.fromhex(banned_vpu_hex) in data:
            errors.append(f"BANNED OnePlus vpu35_4v.mbn SHA-256 ({banned_vpu_hex[:12]}...) still present in {path.name}!")
        if not allowed_vpu:
            errors.append("Lenovo VPU firmware pin (firmware.vpu35_mbn_sha256) missing in elden_config.toml")
        elif not any(bytes.fromhex(h) in data for h in allowed_vpu):
            shown = ", ".join(f"{h[:12]}..." for h in allowed_vpu)
            if effective_allow_unlisted_mbn and vpu_name in data and bytes.fromhex(banned_vpu_hex) not in data:
                via = "v0.17.0+ 3-tier Lenovo PIL auth" if has_v017_three_tier_pil else "--allow-unlisted-lenovo-mbn"
                warnings.append(
                    f"Unlisted ZUXOS vpu35_4v.mbn SHA-256 accepted under {via} "
                    f"(Lenovo '{vpu_name.decode()}' path present, OnePlus VPU absent; QTEE PAS verifies signature at boot)"
                )
            else:
                errors.append(f"Lenovo vpu35_4v.mbn SHA-256 ({shown}) NOT found in {path.name} (did you rebuild Sm8750Video with ERHAI_BOARD=elden?)")
        # Pitfall #66: inspect embedded fields[2] (data_seed + scratch-project.img DBRDISK1 streams) inside BOOT.BIN
        if len(data) > 1040:
            kc_len, adt_len, seed_proj_len, trust_len = struct.unpack_from("<4I", data, 0)
            if kc_len > 0 and adt_len > 0 and 1040 + kc_len + adt_len + seed_proj_len + trust_len == len(data):
                if "project-image=1" in (info.get("boot_args_tokens") or []):
                    seed_off = 1040 + kc_len + adt_len
                    seed_proj = data[seed_off : seed_off + seed_proj_len]
                    proj_errs = check_project_image_blob(
                        seed_proj,
                        cfg,
                        f"{path.name}[fields[2]:project-image]",
                        expect_second_dbrdisk=True,
                        require_elden_audio_acf=(b"/Library/Firmware/EldenAudio/aw882xx_acf.bin" in data),
                    )
                    if proj_errs:
                        if info["sha256"].startswith(_PRE_PITFALL66_LEGACY_BOOT_SHA8):
                            for pe in proj_errs:
                                warnings.append(
                                    f"Pre-Pitfall-#66 historical baseline ({_PRE_PITFALL66_LEGACY_BOOT_SHA8}): {pe}"
                                )
                        else:
                            errors.extend(proj_errs)

    # Stage 4 Batch 6 binary safety gate: dual AW88461 audio must carry Lenovo ACF pin & zero AW88261
    if prof.get("require_elden_aw88461", False):
        if b"EldenAw88461:" not in data:
            errors.append(f"AUDIO SAFETY REDLINE: 'EldenAw88461:' marker NOT found in {path.name} (refusing unadapted ErhaiAudio)")
        if b"all six AW88261" in data or b"ErhaiAudio: amp probe bus" in data:
            errors.append(f"AUDIO SAFETY REDLINE: BANNED OnePlus AW88261 strings leaked into {path.name}!")
        acf_hex = fw.get("aw88461_acf_sha256")
        if not acf_hex:
            errors.append("Lenovo AW88461 ACF pin (firmware.aw88461_acf_sha256) missing in elden_config.toml")
        elif bytes.fromhex(acf_hex) not in data:
            errors.append(f"Lenovo AW88461 ACF SHA-256 ({acf_hex[:12]}...) NOT found in {path.name}")
        banned_acf_hex = fw.get("oplus_aw88261_acf_sha256_banned", "97ae5a34df87637eb7b68e92dbfedf1930253a1843c0140389d9fb0ae09d1ac7")
        if bytes.fromhex(banned_acf_hex) in data:
            errors.append(f"BANNED OnePlus aw88261_acf.bin SHA-256 ({banned_acf_hex[:12]}...) still present in {path.name}!")
        if info["boot_args"]:
            tokens = set(info["boot_args_tokens"])
            amode_vals = [t.split("=", 1)[1] for t in tokens if t.startswith("elden-audio=")]
            if not amode_vals or amode_vals[0] not in ("1", "2"):
                errors.append(f"AUDIO SAFETY REDLINE: require_elden_aw88461 profile must set elden-audio=1 or 2 (got {amode_vals})")
            has_hw_rms_agc = AW88461_HAGC_RMS_MARKER in _kernel_payload_slice(data)
            min_audio_atten = 53 if has_hw_rms_agc else 107
            atten_floor_desc = "Hardware RMS AGC floor" if has_hw_rms_agc else "~-9 dB anti-burnout floor"
            atten_vals = [t.split("=", 1)[1] for t in info["boot_args_tokens"] if t.startswith("elden-audio-atten=")]
            if len(atten_vals) > 1:
                errors.append(
                    f"AUDIO SAFETY REDLINE: duplicate elden-audio-atten arguments ({', '.join(atten_vals)})!"
                )
            for atten_s in atten_vals:
                try:
                    atten_n = int(atten_s, 0)
                    if atten_n < min_audio_atten:
                        errors.append(
                            f"AUDIO SAFETY REDLINE: elden-audio-atten={atten_n} < {min_audio_atten} ({atten_floor_desc})!"
                        )
                    elif atten_n > 255:
                        errors.append(
                            f"AUDIO SAFETY REDLINE: elden-audio-atten={atten_n} > 255 (outside safe range {min_audio_atten}..255)!"
                        )
                except ValueError:
                    errors.append(f"Unparseable elden-audio-atten={atten_s}")

    # Track aw88461_speakers_dmic capture gate: elden-audio-mic=1 enables WCD9395 AMIC1+AMIC4
    # (BOB1+L15B, GPIO 101 reset retry; no VA-DMIC, no OnePlus ldoi2) and requires EldenAw88461.
    if info["boot_args"]:
        mic_vals = [t.split("=", 1)[1] for t in info["boot_args_tokens"] if t.startswith("elden-audio-mic=")]
        if mic_vals:
            if mic_vals[0] not in ("0", "1"):
                errors.append(f"AUDIO MIC REDLINE: unsupported elden-audio-mic={mic_vals[0]} (must be 0 or 1)")
            elif mic_vals[0] == "1":
                if "org.erhai.driver.ErhaiAudio" not in drivers_set:
                    errors.append(f"AUDIO MIC REDLINE: elden-audio-mic=1 requires org.erhai.driver.ErhaiAudio in {path.name}")
                if b"EldenAw88461:" not in data:
                    errors.append(
                        f"AUDIO MIC REDLINE: elden-audio-mic=1 requires 'EldenAw88461:' marker in {path.name} "
                        f"(rebuild ErhaiAudio with ERHAI_BOARD=elden)"
                    )

    # Track pd_pps_battery_limit binary safety gate: elden-charge-ctrl=1 requires clean-room
    # EldenChargeLimit marker (0x31 prop=10 only, 13000000 uA restore, zero ErhaiPump).
    if info["boot_args"]:
        cc_vals = [t.split("=", 1)[1] for t in info["boot_args_tokens"] if t.startswith("elden-charge-ctrl=")]
        if cc_vals:
            if cc_vals[0] not in ("0", "1"):
                errors.append(f"CHARGE LIMIT REDLINE: unsupported elden-charge-ctrl={cc_vals[0]} (must be 0 or 1)")
            elif cc_vals[0] == "1" and b"EldenChargeLimit:" not in data:
                errors.append(
                    f"CHARGE LIMIT REDLINE: elden-charge-ctrl=1 requires 'EldenChargeLimit:' marker in {path.name} "
                    f"(rebuild ErhaiPower with EldenChargeLimit.h)"
                )

    # Track haptics_aw86937 binary safety gate: elden-haptics=1 requires clean-room EldenHaptics
    # dual AW86937 (0x5A/0x5B, chip ID 0x9370, 7.0V boost cap, single-shot SRAM) marker.
    if info["boot_args"]:
        hap_vals = [t.split("=", 1)[1] for t in info["boot_args_tokens"] if t.startswith("elden-haptics=")]
        if hap_vals:
            if hap_vals[0] not in ("0", "1"):
                errors.append(f"HAPTICS REDLINE: unsupported elden-haptics={hap_vals[0]} (must be 0 or 1)")
            elif hap_vals[0] == "1" and b"EldenHaptics:" not in data:
                errors.append(
                    f"HAPTICS REDLINE: elden-haptics=1 requires 'EldenHaptics:' marker in {path.name} "
                    f"(rebuild ErhaiButtons with EldenHaptics.h)"
                )

    # Track active_stylus_ap501u binary safety gate: elden-pen=1 requires clean-room EldenPen
    # AP501U SPI HID marker (19040x30400, 4095 pressure, zero ColorOS 0x7f writes, zero ErhaiPenCharger).
    if info["boot_args"]:
        pen_vals = [t.split("=", 1)[1] for t in info["boot_args_tokens"] if t.startswith("elden-pen=")]
        if pen_vals:
            if pen_vals[0] not in ("0", "1"):
                errors.append(f"STYLUS REDLINE: unsupported elden-pen={pen_vals[0]} (must be 0 or 1)")
            elif pen_vals[0] == "1" and b"EldenPen:" not in data:
                errors.append(
                    f"STYLUS REDLINE: elden-pen=1 requires 'EldenPen:' marker in {path.name} "
                    f"(rebuild ErhaiTouch with EldenPen.h)"
                )

    # Track camera_front_gc08a8 Phase C0 binary safety gate: elden-cam-probe=1 requires read-only
    # WL2868C @0x2f probe marker on shared i2c10 (zero writes, zero s2idle rail leak).
    if info["boot_args"]:
        cam_vals = [t.split("=", 1)[1] for t in info["boot_args_tokens"] if t.startswith("elden-cam-probe=")]
        if cam_vals:
            if cam_vals[0] not in ("0", "1"):
                errors.append(f"CAMERA C0 REDLINE: unsupported elden-cam-probe={cam_vals[0]} (must be 0 or 1)")
            elif cam_vals[0] == "1" and b"EldenCameraC0:" not in data:
                errors.append(
                    f"CAMERA C0 REDLINE: elden-cam-probe=1 requires 'EldenCameraC0:' marker in {path.name} "
                    f"(rebuild ErhaiBacklight with WL2868C RO probe)"
                )

    # Track camera_front_gc08a8 Phase C1-C3 binary safety gate (Pitfall #33):
    # - Never allow unadapted OnePlus SmartSens (SC820CS/SC1300CS) inside Sm8750Camera/kernelcollection on elden.
    # - Scope SmartSens marker scan to the Mach-O MH_FILESET kernelcollection payload (excluding appended
    #   project.img APFS NOTICE/LICENSE prose); synthetic buffers without MH_FILESET scan the full buffer.
    # - elden-cam must be 0 or 1; 1 requires Sm8750Camera + EldenCameraGC08A8: marker.
    has_sm8750_cam = "org.erhai.driver.Sm8750Camera" in info["drivers"]
    kc_blob_board = _kernel_payload_slice(data)
    if "org.erhai.driver.Sm8750Dpu" in drivers_set and b"Tianma NT36532" in kc_blob_board:
        errors.append(
            f"DISPLAY BOARD-LEAK REDLINE: BANNED OnePlus panel 'Tianma NT36532' leaked into {path.name} "
            f"(rebuild Sm8750Dpu with ERHAI_BOARD=elden; Pitfall #63)"
        )
    if "org.erhai.driver.Backlight" in drivers_set and b"ktz8866" in kc_blob_board.lower():
        errors.append(
            f"BACKLIGHT BOARD-LEAK REDLINE: BANNED OnePlus backlight 'ktz8866' leaked into {path.name} "
            f"(rebuild ErhaiBacklight with ERHAI_BOARD=elden; Pitfall #63)"
        )
    if has_sm8750_cam:
        kc_blob = _kernel_payload_slice(data)
        if b"EldenCameraGC08A8:" not in kc_blob:
            errors.append(
                f"CAMERA REDLINE: org.erhai.driver.Sm8750Camera in {path.name} missing 'EldenCameraGC08A8:' marker "
                f"(refusing unadapted OnePlus SmartSens/RPMh camera driver)"
            )
        for bad_cam_tok in (b"SC820CS", b"sc820cs", b"SC1300CS", b"sc1300cs", b"SmartSens"):
            if bad_cam_tok in kc_blob:
                errors.append(
                    f"CAMERA REDLINE: BANNED OnePlus camera sensor marker {bad_cam_tok.decode('ascii')!r} "
                    f"leaked into {path.name} kernelcollection alongside Sm8750Camera!"
                )
    if info["boot_args"]:
        ecam_vals = [t.split("=", 1)[1] for t in info["boot_args_tokens"] if t.startswith("elden-cam=")]
        if ecam_vals:
            if ecam_vals[0] not in ("0", "1"):
                errors.append(f"CAMERA REDLINE: unsupported elden-cam={ecam_vals[0]} (must be 0 or 1; rear/dual unverified)")
            elif ecam_vals[0] == "1":
                if not has_sm8750_cam:
                    errors.append(f"CAMERA REDLINE: elden-cam=1 requires org.erhai.driver.Sm8750Camera in {path.name}")
                if b"EldenCameraGC08A8:" not in data:
                    errors.append(f"CAMERA REDLINE: elden-cam=1 requires 'EldenCameraGC08A8:' marker in {path.name}")
        ecam_c2_vals = [t.split("=", 1)[1] for t in info["boot_args_tokens"] if t.startswith("elden-cam-c2=")]
        if ecam_c2_vals:
            if ecam_c2_vals[0] not in ("0", "1"):
                errors.append(f"CAMERA C2 REDLINE: unsupported elden-cam-c2={ecam_c2_vals[0]} (must be 0 or 1)")
            elif ecam_c2_vals[0] == "1":
                if not ecam_vals or ecam_vals[0] != "1":
                    errors.append(f"CAMERA C2 REDLINE: elden-cam-c2=1 requires elden-cam=1 in {path.name}")
                if not has_sm8750_cam:
                    errors.append(f"CAMERA C2 REDLINE: elden-cam-c2=1 requires org.erhai.driver.Sm8750Camera in {path.name}")
                if b"EldenCamC2:" not in data:
                    errors.append(f"CAMERA C2 REDLINE: elden-cam-c2=1 requires 'EldenCamC2:' marker in {path.name}")
        ecam_af_vals = [t.split("=", 1)[1] for t in info["boot_args_tokens"] if t.startswith("elden-cam-af=")]
        if ecam_af_vals:
            if ecam_af_vals[0] not in ("0", "1"):
                errors.append(f"CAMERA AF REDLINE: unsupported elden-cam-af={ecam_af_vals[0]} (must be 0 or 1)")
            elif ecam_af_vals[0] == "1":
                if not ecam_vals or ecam_vals[0] != "1" or not ecam_c2_vals or ecam_c2_vals[0] != "1":
                    errors.append(f"CAMERA AF REDLINE: elden-cam-af=1 requires elden-cam=1 and elden-cam-c2=1 in {path.name}")
                if not has_sm8750_cam:
                    errors.append(f"CAMERA AF REDLINE: elden-cam-af=1 requires org.erhai.driver.Sm8750Camera in {path.name}")
                if b"EldenCameraGT9764:" not in _kernel_payload_slice(data):
                    errors.append(f"CAMERA AF REDLINE: elden-cam-af=1 requires 'EldenCameraGT9764:' marker in {path.name}")

    # TB322FC rear torch gate: require ERHAI_BOARD_ELDEN=1 (0x09 2-ch / 500 mA cap) marker whenever Sm8750Torch is enabled.
    has_sm8750_torch = "org.erhai.driver.Sm8750Torch" in info["drivers"]
    if has_sm8750_torch and b"EldenTorch:" not in data:
        errors.append(
            f"TORCH REDLINE: org.erhai.driver.Sm8750Torch in {path.name} missing 'EldenTorch:' marker "
            f"(rebuild Sm8750Torch with ERHAI_BOARD=elden for TB322FC 0x09 2-ch / 500 mA cap)"
        )
    if info["boot_args"]:
        torch_vals = [t.split("=", 1)[1] for t in info["boot_args_tokens"] if t.startswith("sm8750-torch=")]
        if torch_vals:
            if torch_vals[0] not in ("0", "1", "2"):
                errors.append(f"TORCH REDLINE: unsupported sm8750-torch={torch_vals[0]} (must be 0, 1, or 2)")
            elif torch_vals[0] in ("1", "2"):
                if not has_sm8750_torch:
                    errors.append(f"TORCH REDLINE: sm8750-torch={torch_vals[0]} requires org.erhai.driver.Sm8750Torch in {path.name}")
                if b"EldenTorch:" not in data:
                    errors.append(f"TORCH REDLINE: sm8750-torch={torch_vals[0]} requires 'EldenTorch:' marker in {path.name}")

        sdhc_vals = token_map.get("elden-sdhc", [])
        if len(sdhc_vals) > 1:
            errors.append("SDHC REDLINE: duplicate elden-sdhc arguments")
        elif sdhc_vals:
            if sdhc_vals[0] not in ("0", "1", "2"):
                errors.append(f"SDHC REDLINE: unsupported elden-sdhc={sdhc_vals[0]} (must be 0, 1=RO, or 2=RW)")
            elif sdhc_vals[0] in ("1", "2") and b"EldenSdhc:" not in data:
                errors.append(
                    f"SDHC REDLINE: elden-sdhc={sdhc_vals[0]} requires 'EldenSdhc:' marker in {path.name} "
                    f"(rebuild NativeRamBlock with EldenSdhc.h)"
                )

        # Track perf_ufs_sdhc_storage (P4 / Pitfall #52): runtime-only UFS WriteBooster gate.
        wb_vals = [t.split("=", 1)[1] for t in info["boot_args_tokens"] if t.startswith("native-ufs-wb=")]
        if wb_vals:
            if wb_vals[0] not in ("0", "1", "2"):
                errors.append(
                    f"UFS WB REDLINE: unsupported native-ufs-wb={wb_vals[0]} (must be 0=off, 1=enable, or 2=probe)"
                )
            elif wb_vals[0] in ("1", "2"):
                if b"NativeUfs: wb" not in data:
                    errors.append(
                        f"UFS WB REDLINE: native-ufs-wb={wb_vals[0]} requires 'NativeUfs: wb' marker in {path.name} "
                        f"(rebuild persistent NativeUfs with WriteBooster.h)"
                    )
                if (
                    wb_vals[0] == "1"
                    and "native-ufs-suspend=1" in info["boot_args_tokens"]
                    and b"UfsWbResumeChecks" not in data
                ):
                    errors.append(
                        f"UFS WB REDLINE (P-NEG-4): native-ufs-wb=1 with native-ufs-suspend=1 requires "
                        f"Hibern8 resume re-check ('UfsWbResumeChecks') in {path.name}"
                    )

        # Standalone display wake needs a kernel-side request, even before login.
        taps = token_map.get("elden-double-tap", [])
        if "elden-double-tap" in tokens or (taps and taps not in (["0"], ["1"])):
            errors.append("elden-double-tap expects a single 0 or 1")
        elif taps == ["1"]:
            gate = cfg.get("optional_boot_args", {}).get("elden-double-tap")
            if not gate or gate["required_driver"] not in drivers_set or not all(
                marker.encode("ascii") in data for marker in gate["required_markers"]
            ):
                errors.append("elden-double-tap=1 requires ErhaiTouch with in-kernel display wake")

        # Track perf_touch_geni_spi (P6 / Pitfall #54): QUPv3_1 GENI SE4 SE-DMA gate.
        tdma_vals = [t.split("=", 1)[1] for t in info["boot_args_tokens"] if t.startswith("elden-touch-dma=")]
        if tdma_vals:
            if tdma_vals[0] not in ("0", "1", "2", "3"):
                errors.append(
                    f"TOUCH DMA REDLINE: unsupported elden-touch-dma={tdma_vals[0]} (must be 0, 1, 2, or 3)"
                )
            elif tdma_vals[0] in ("1", "2", "3"):
                if "org.erhai.driver.ErhaiTouch" not in drivers_set:
                    errors.append(
                        f"TOUCH DMA REDLINE: elden-touch-dma={tdma_vals[0]} requires org.erhai.driver.ErhaiTouch in {path.name}"
                    )
                if b"geni-se4-dma" not in data or b"TouchDmaSurvey" not in data:
                    errors.append(
                        f"TOUCH DMA REDLINE: elden-touch-dma={tdma_vals[0]} requires 'geni-se4-dma' & 'TouchDmaSurvey' "
                        f"markers in {path.name} (rebuild ErhaiTouch with TouchDmaSmmu.h)"
                    )

    summary = {k: v for k, v in info.items() if k != "raw"}
    summary["caution_drivers"] = caution
    return errors, warnings, summary


def boot_uefi_region(kernel: bytes) -> bytes:
    """Return a plain kernel unchanged, or the BootShim + FD declared by Stage 0."""
    magic = b"STAGE0-META-V1\x00\x00"
    pos = kernel.find(magic)
    if pos < 0:
        return kernel

    # struct stage0_meta in boot/stage0/handoff.h. orig_code1 and have_android are u32.
    meta_end = pos + 272
    if meta_end > len(kernel) or kernel[56:60] != b"ARMd" or kernel.find(magic, pos + 1) >= 0:
        raise ValueError("Invalid Stage 0 ARM64 header or metadata")
    stage0, _, _, offset, size = struct.unpack_from("<QIIQQ", kernel, pos + len(magic))
    branch = struct.unpack_from("<I", kernel, 4)[0]
    if (branch >> 26) != 0b000101 or 4 + ((branch & 0x03FFFFFF) << 2) != stage0:
        raise ValueError("Stage 0 branch target does not match stage0_offset")
    if stage0 > pos or offset < meta_end or size < 64 or offset + size > len(kernel):
        raise ValueError("Invalid Stage 0 UEFI offset or size")
    uefi = kernel[offset : offset + size]
    if uefi[56:60] != b"ARMd" or (b"UEFI SHIM armed" not in uefi and b"_FVH" not in uefi):
        raise ValueError("Stage 0 UEFI region is missing its BootShim")
    if struct.unpack_from("<Q", uefi, 16)[0] > size:
        raise ValueError("Stage 0 UEFI region is shorter than the BootShim image")
    return uefi


def check_boot_a_avb(
    path: Path,
    cfg: dict,
    *,
    expected_rollback_index: int | None = None,
    unlocked_bl: bool = False,
) -> tuple[list[str], dict]:
    errors: list[str] = []
    if not path.is_file():
        return [f"boot_a image not found: {path}"], {}

    avb = cfg["avb_redlines"]
    data = path.read_bytes()
    size = len(data)
    if size != avb["boot_partition_bytes"]:
        errors.append(f"boot_a size mismatch: got {size}, expected {avb['boot_partition_bytes']} (96 MiB)")

    if size < 1024:
        return errors + ["boot_a image too small to contain AVB footer"], {}

    boot_hv = None
    if data[:8] == b"ANDROID!":
        boot_hv = struct.unpack_from("<I", data, 40)[0]
        if boot_hv == 2:
            errors.append(
                "TB322FC GKI v4 REDLINE VIOLATION (Pitfall #70): boot_a uses Android Boot Header v2 "
                "(MUST be header_version=4, header_size=1584, zero embedded DTB; repack with elden-sign-boot.py)."
            )
        k_sz = struct.unpack_from("<I", data, 8)[0]
        if k_sz > 0 and 4096 + k_sz <= size:
            kernel = data[4096 : 4096 + k_sz]
            try:
                uefi_blob = boot_uefi_region(kernel)
            except ValueError as exc:
                errors.append(str(exc))
                uefi_blob = b""
            uefi_sz = len(uefi_blob)
            fvh_pos = uefi_blob.find(b"_FVH")
            if b"UEFI SHIM armed" in uefi_blob or fvh_pos >= 0:
                shim = uefi_blob[: max(0, fvh_pos - 40)] if fvh_pos >= 40 else uefi_blob[: min(uefi_sz, 32768)]
                if struct.pack("<Q", 0xAFFFA0000) in shim or struct.pack("<Q", 0xAFFF00000) in shim:
                    errors.append(
                        "TB322FC SHIM RAMOOPS REDLINE VIOLATION (Pitfall #71): boot_a esp-shim.bin embeds OnePlus erhai "
                        "ramoops 0xAFFFA0000/0xAFFF00000 (triggers PlatformSec system_reset boot loop with no UEFI text); "
                        "rebuild esp-shim.bin with ERHAI_BOARD=elden (CONSOLE_BASE=0xC2000000)."
                    )
                elif struct.pack("<Q", 0xC2000000) not in shim:
                    errors.append(
                        "TB322FC SHIM RAMOOPS REDLINE VIOLATION (Pitfall #71): boot_a esp-shim.bin missing TB322FC elden "
                        "ramoops 0xC2000000; rebuild esp-shim.bin with ERHAI_BOARD=elden."
                    )
                if uefi_sz >= 4096 and len(shim) >= 64 and shim[56:60] == b"ARM\x64":
                    image_bytes = struct.unpack_from("<Q", shim, 16)[0]
                    if image_bytes < uefi_sz:
                        compiled_fd_bytes = image_bytes - len(shim)
                        errors.append(
                            f"TB322FC SHIM FD_BYTES REDLINE VIOLATION (Pitfall #77): boot_a esp-shim.bin ARM64 "
                            f"IMAGE_BYTES={image_bytes:#x} does not cover embedded UEFI FD (uefi_size={uefi_sz:#x}, "
                            f"compiled FD_BYTES={compiled_fd_bytes} B -> instant Qualcomm CrashDump); rebuild "
                            f"compile_esp_parts against the real ~2.78 MiB erhai-esp.fd file with ERHAI_BOARD=elden."
                        )
                # Pitfall #75: inspect embedded LZMA UEFI FV SimpleFbDxe for OnePlus 3392x2400 vs TB322FC 1904x3040.
                lzma_guid = bytes.fromhex("98584eee143959429d6edc7bd79403cf")
                fb_pos = 0
                while True:
                    gidx = uefi_blob.find(lzma_guid, fb_pos)
                    if gidx < 0:
                        break
                    sec_start = gidx - 4
                    if sec_start >= 0 and gidx + 18 <= uefi_sz:
                        d_off = struct.unpack_from("<H", uefi_blob, gidx + 16)[0]
                        st_off = sec_start + d_off
                        if st_off < uefi_sz:
                            try:
                                dec = lzma.LZMADecompressor(format=lzma.FORMAT_ALONE).decompress(uefi_blob[st_off:])
                            except lzma.LZMAError:
                                dec = b""
                            sf_pos = dec.find(b"SimpleFbDxe.dll")
                            if sf_pos < 0:
                                sf_pos = dec.find(b"SimpleFbDxe")
                            if sf_pos >= 0:
                                mz = dec.rfind(b"MZ", max(0, sf_pos - 0x10000), sf_pos)
                                pe = dec[mz : mz + 0x8000] if mz >= 0 else dec[max(0, sf_pos - 0x4000) : sf_pos + 0x4000]
                                imms: set[int] = set()
                                want_imms = {1904, 3040, 7616, 3392, 2400, 13568}
                                for off in range(0, len(pe) - (len(pe) % 4), 4):
                                    insn = struct.unpack_from("<I", pe, off)[0]
                                    if (insn & 0x7FE00000) == 0x52800000:
                                        imm = (insn >> 5) & 0xFFFF
                                        if imm in want_imms:
                                            imms.add(imm)
                                if {3392, 2400}.issubset(imms) or 13568 in imms:
                                    errors.append(
                                        f"TB322FC UEFI FRAMEBUFFER REDLINE VIOLATION (Pitfall #75): boot_a embedded SimpleFbDxe "
                                        f"uses OnePlus erhai 3392x2400/13568 geometry (imms={sorted(imms)}) instead of TB322FC "
                                        f"1904x3040/7616; rebuild firmware with boards/elden/uefi.patch or use elden-prebuilt-boot.tar.zst."
                                    )
                                elif not {1904, 3040}.issubset(imms):
                                    errors.append(
                                        f"TB322FC UEFI FRAMEBUFFER REDLINE VIOLATION (Pitfall #75): boot_a embedded SimpleFbDxe "
                                        f"missing 1904x3040 geometry (imms={sorted(imms)}); rebuild firmware with boards/elden/uefi.patch."
                                    )
                                break
                    fb_pos = gidx + 16

    footer = data[-64:]
    magic = footer[:4]
    if unlocked_bl and magic != b"AVBf":
        return errors, {
            "path": str(path),
            "size": size,
            "sha256": hashlib.sha256(data).hexdigest(),
            "boot_header_version": boot_hv,
            "unlocked_bl": True,
            "avb_present": False,
        }
    if magic != b"AVBf":
        return errors + [f"Missing AVB footer magic (got {magic!r}, expected b'AVBf')"], {}

    _, _, orig_sz, vb_off, vb_sz = struct.unpack(">IIQQQ", footer[4:36])
    if vb_off + vb_sz > size or vb_sz < 256:
        if unlocked_bl:
            return errors, {
                "path": str(path),
                "size": size,
                "sha256": hashlib.sha256(data).hexdigest(),
                "boot_header_version": boot_hv,
                "unlocked_bl": True,
                "avb_present": False,
            }
        return errors + [f"Invalid VBMeta bounds: offset={vb_off}, size={vb_sz}"], {}

    vb = data[vb_off : vb_off + vb_sz]
    if vb[:4] != b"AVB0":
        return errors + [f"Invalid VBMeta magic: {vb[:4]!r}"], {}

    auth_sz, _aux_sz, _algo = struct.unpack(">QQI", vb[12:32])
    pk_off, pk_sz = struct.unpack(">QQ", vb[64:80])
    rb_idx, flags, rb_loc = struct.unpack(">QII", vb[112:128])
    aux_start = 256 + auth_sz
    pubkey = vb[aux_start + pk_off : aux_start + pk_off + pk_sz]
    pk_sha1 = hashlib.sha1(pubkey).hexdigest()

    if not unlocked_bl:
        if expected_rollback_index is not None:
            if rb_idx != expected_rollback_index:
                errors.append(
                    f"GREEN LOCK REDLINE VIOLATION: rollback_index={rb_idx} "
                    f"(MUST match --expected-rollback-index={expected_rollback_index})"
                )
        else:
            allowed_rbs = set(avb.get("allowed_rollback_indices", ())) | {avb["required_rollback_index"]}
            if rb_idx not in allowed_rbs:
                errors.append(
                    f"GREEN LOCK REDLINE VIOLATION: rollback_index={rb_idx} "
                    f"(MUST be in {sorted(allowed_rbs)}; pass --expected-rollback-index <N> to match your stock boot_a)"
                )
        if flags != avb["required_flags"]:
            errors.append(f"GREEN LOCK REDLINE VIOLATION: flags={flags} (MUST be {avb['required_flags']})")
        if rb_loc != avb["required_rollback_location"]:
            errors.append(f"GREEN LOCK REDLINE VIOLATION: rollback_location={rb_loc} (MUST be {avb['required_rollback_location']})")
        if pk_sha1 != avb["required_pubkey_sha1"]:
            errors.append(f"GREEN LOCK REDLINE VIOLATION: pubkey SHA-1={pk_sha1} (MUST be {avb['required_pubkey_sha1']})")

    meta = {
        "path": str(path),
        "size": size,
        "sha256": hashlib.sha256(data).hexdigest(),
        "boot_header_version": boot_hv,
        "unlocked_bl": unlocked_bl,
        "original_image_size": orig_sz,
        "rollback_index": rb_idx,
        "flags": flags,
        "rollback_location": rb_loc,
        "pubkey_sha1": pk_sha1,
    }
    return errors, meta


def _load_adjacent_gpt_metadata_spec(
    xml_path: Path,
    prot_e: int,
    sector_size: int,
) -> tuple[dict[str, tuple[int, int, int]] | None, str | None]:
    """Derive exact PrimaryGPT/BackupGPT geometry from adjacent layout_summary.json (Issue #17)."""
    layout_path = xml_path.parent / "layout_summary.json"
    if not layout_path.is_file():
        return None, (
            f"GPT metadata targets (PrimaryGPT/BackupGPT) require adjacent {layout_path.name} "
            f"emitted by elden_multiboot.py / elden_gpt_carve.py"
        )
    try:
        layout = json.loads(layout_path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        return None, f"Failed to parse adjacent {layout_path.name}: {exc}"
    if not isinstance(layout, dict):
        return None, f"Adjacent {layout_path.name} must be a JSON object"
    bak_start = layout.get("backup_gpt_start_lba")
    bak_cnt = layout.get("backup_gpt_num_sectors", 5)
    if (
        not isinstance(bak_start, int)
        or isinstance(bak_start, bool)
        or not isinstance(bak_cnt, int)
        or isinstance(bak_cnt, bool)
    ):
        return None, f"Adjacent {layout_path.name} missing integer backup_gpt_start_lba / backup_gpt_num_sectors"
    if bak_cnt != 5:
        return None, f"Adjacent {layout_path.name} has backup_gpt_num_sectors={bak_cnt} (expected 5)"
    if bak_start < 6_000_000 or bak_start <= prot_e:
        return None, (
            f"Adjacent {layout_path.name} has invalid backup_gpt_start_lba={bak_start} "
            f"(must be >= 6,000,000 and above protected sda1..sda15 end {prot_e})"
        )
    sec_in_layout = layout.get("sector_size")
    if sec_in_layout is not None and (isinstance(sec_in_layout, bool) or sec_in_layout != sector_size):
        return None, f"Adjacent {layout_path.name} sector_size={sec_in_layout} != {sector_size}"
    last_usable = layout.get("last_usable_lba")
    if last_usable is not None and (
        not isinstance(last_usable, int) or isinstance(last_usable, bool) or bak_start != last_usable + 1
    ):
        return None, (
            f"Adjacent {layout_path.name} inconsistent: backup_gpt_start_lba({bak_start}) "
            f"!= last_usable_lba({last_usable}) + 1"
        )
    bak_hdr = layout.get("backup_header_lba")
    if bak_hdr is not None and (
        not isinstance(bak_hdr, int) or isinstance(bak_hdr, bool) or bak_hdr != bak_start + bak_cnt - 1
    ):
        return None, (
            f"Adjacent {layout_path.name} inconsistent: backup_header_lba({bak_hdr}) "
            f"!= backup_gpt_start_lba({bak_start}) + {bak_cnt} - 1"
        )
    return {
        "PrimaryGPT": (0, 0, 6),
        "BackupGPT": (0, bak_start, bak_cnt),
    }, None


def check_qdl_xml(
    xml_path: Path,
    cfg: dict,
    allow_boot_a: bool = False,
    custom_gpt: bool = False,
    gpt4: Path | None = None,
) -> tuple[list[str], list[dict]]:
    errors: list[str] = []
    programs: list[dict] = []
    if not xml_path.is_file():
        return [f"qdl XML not found: {xml_path}"], programs

    try:
        tree = ET.parse(xml_path)
    except ET.ParseError as e:
        return [f"XML parse error in {xml_path}: {e}"], programs

    part_cfg = cfg["partitions"]
    prot_s = part_cfg["lun0_protected_start"]
    prot_e = part_cfg["lun0_protected_end_inclusive"]
    allowed = part_cfg["allowed_targets"]
    slots = None
    gpt4_primary_bytes: bytes | None = None
    gpt4_info: dict | None = None
    if gpt4 is not None:
        from elden_gpt_carve import PRIMARY_GPT_BYTES, inspect_lun4_gpt
        try:
            with gpt4.open("rb") as stream:
                gpt4_primary_bytes = stream.read(PRIMARY_GPT_BYTES)
            gpt4_info = inspect_lun4_gpt(gpt4_primary_bytes, label=str(gpt4))
            slots = gpt4_info["entries"]
        except (OSError, ValueError) as exc:
            return [str(exc)], programs
    lun0_ranges: list[tuple[int, int, str, str]] = []
    paired_macos_header_ranges: set[tuple[int, int]] = set()
    gpt_meta_loaded = False
    gpt_meta_specs: dict[str, tuple[int, int, int]] | None = None
    gpt_meta_err: str | None = None
    lun4_gpt_staged: dict[str, tuple[int, int, int, str]] = {}
    boot_targets_in_xml: set[str] = set()

    root = tree.getroot()
    for idx, elem in enumerate(root.findall("program"), 1):
        attrib = elem.attrib
        label = attrib.get("label", "")
        lun = int(attrib.get("physical_partition_number", "-1"))
        start = int(attrib.get("start_sector", "-1"))
        count = int(attrib.get("num_partition_sectors", "0"))
        sec_sz = int(attrib.get("SECTOR_SIZE_IN_BYTES", "0"))
        fso = attrib.get("file_sector_offset")
        filename = attrib.get("filename", "")
        end_incl = start + count - 1

        entry = {
            "index": idx,
            "label": label,
            "lun": lun,
            "start_sector": start,
            "num_sectors": count,
            "filename": filename,
        }
        programs.append(entry)

        if sec_sz != part_cfg["sector_size"]:
            errors.append(f"XML <program #{idx} {label}>: SECTOR_SIZE_IN_BYTES={sec_sz}, expected {part_cfg['sector_size']}")
        if fso is None:
            errors.append(f"XML <program #{idx} {label}>: missing required attribute file_sector_offset (qdl v2.9.1 rejects it)")

        if lun == 0 and count > 0 and not (end_incl < prot_s or start > prot_e):
            errors.append(
                f"REDLINE VIOLATION: XML <program #{idx} {label}> writes LUN0 [{start}..{end_incl}], "
                f"overlapping protected sda1..sda15 [{prot_s}..{prot_e}]!"
            )

        if label in ("PrimaryGPT", "BackupGPT"):
            if not custom_gpt:
                errors.append(
                    f"XML <program #{idx}> reserved GPT metadata target '{label}' requires --custom-gpt "
                    f"with adjacent layout_summary.json"
                )
                continue
            if not gpt_meta_loaded:
                gpt_meta_specs, gpt_meta_err = _load_adjacent_gpt_metadata_spec(
                    xml_path, prot_e, part_cfg["sector_size"]
                )
                gpt_meta_loaded = True
            if gpt_meta_err or gpt_meta_specs is None:
                errors.append(f"XML <program #{idx} {label}>: {gpt_meta_err}")
                continue
            exp_lun, exp_start, exp_cnt = gpt_meta_specs[label]
            if lun != exp_lun or start != exp_start or count != exp_cnt:
                errors.append(
                    f"XML <program #{idx} {label}> reserved GPT metadata mismatch: "
                    f"got LUN{lun} {start}+{count}, expected LUN{exp_lun} {exp_start}+{exp_cnt}"
                )
                continue
            for prev_s, prev_e, prev_lbl, _prev_fn in lun0_ranges:
                if not (end_incl < prev_s or start > prev_e):
                    errors.append(
                        f"XML <program #{idx} {label}> LUN0 [{start}..{end_incl}] overlaps "
                        f"earlier <program {prev_lbl}> [{prev_s}..{prev_e}]!"
                    )
            lun0_ranges.append((start, end_incl, label, filename))
            continue

        if label in ("PrimaryGPT4", "BackupGPT4"):
            if not (custom_gpt and allow_boot_a and gpt4_info is not None and gpt4_primary_bytes is not None):
                errors.append(
                    f"XML <program #{idx}> LUN4 metadata target '{label}' requires --custom-gpt, --allow-boot-a, and --gpt4"
                )
                continue
            exp = (4, 0, 6) if label == "PrimaryGPT4" else (4, gpt4_info["backup_lba"] - 4, 5)
            if (lun, start, count) != exp:
                errors.append(
                    f"XML <program #{idx} {label}> LUN4 GPT geometry mismatch: "
                    f"got LUN{lun} {start}+{count}, expected LUN{exp[0]} {exp[1]}+{exp[2]}"
                )
                continue
            if label in lun4_gpt_staged:
                errors.append(f"XML <program #{idx} {label}> duplicate LUN4 GPT metadata target")
                continue
            lun4_gpt_staged[label] = (lun, start, count, filename)
            continue

        if slots is not None and label in ("boot_a", "boot_b"):
            if not allow_boot_a:
                errors.append(f"XML <program #{idx}> writes '{label}' without --allow-boot-a flag!")
            if lun != 4 or count != 24576 or slots.get(label, ())[:2] != (start, end_incl):
                errors.append(f"XML <program #{idx} {label}> does not match device LUN4 GPT")
            boot_targets_in_xml.add(label)
            continue
        if label == "boot_b":
            if not allow_boot_a:
                errors.append(f"XML <program #{idx}> writes 'boot_b' without --allow-boot-a / --allow-boot flag!")
                continue
            if lun != 4 or count != 24576 or start < 6:
                errors.append(
                    f"XML <program #{idx} boot_b> invalid geometry: got LUN{lun} {start}+{count} "
                    f"(expected LUN4, start_sector>=6, num_sectors=24576 = 96 MiB)"
                )
            continue

        if label not in allowed:
            errors.append(f"XML <program #{idx}> target label '{label}' is NOT in allowed_targets {sorted(allowed.keys())}")
            continue
        if label == "boot_a" and not allow_boot_a:
            errors.append(f"XML <program #{idx}> writes 'boot_a' without --allow-boot-a flag!")

        spec = allowed[label]
        if custom_gpt and label != "boot_a":
            if lun != spec["lun"]:
                errors.append(f"XML <program #{idx} {label}>: expected LUN{spec['lun']}, got LUN{lun}")
            elif start < 6_000_000:
                errors.append(
                    f"REDLINE VIOLATION: XML <program #{idx} {label}> --custom-gpt LUN0 start_sector={start} "
                    f"must be >= 6,000,000 (safely above protected sda1..sda15 end {prot_e})"
                )
            if label == "macos_esp" and count < 65_536:
                errors.append(
                    f"XML <program #{idx} {label}>: --custom-gpt macos_esp num_sectors={count} too small (require >= 65536 = 256 MiB)"
                )
            elif label == "macos_nvram" and count != 2048:
                errors.append(
                    f"XML <program #{idx} {label}>: --custom-gpt macos_nvram num_sectors={count} (MUST be 2048 = 8 MiB)"
                )
            elif label == "macos" and count < 4_194_304:
                errors.append(
                    f"XML <program #{idx} {label}>: --custom-gpt macos num_sectors={count} too small (require >= 4194304 = 16 GiB)"
                )
            elif count <= 0:
                errors.append(f"XML <program #{idx} {label}>: num_sectors={count} must be > 0")
            if lun == 0 and count > 0:
                overlaps = [
                    (prev_s, prev_e, prev_lbl, prev_fn)
                    for prev_s, prev_e, prev_lbl, prev_fn in lun0_ranges
                    if not (end_incl < prev_s or start > prev_e)
                ]
                if overlaps:
                    # Issue #17: In --custom-gpt mode, allow ONLY the exact ordered Stage 2B
                    # persistent-store pair `disk.sparse` -> `disk-header.sparse` on identical `macos` bounds.
                    is_valid_store_header_pair = (
                        len(overlaps) == 1
                        and label == "macos"
                        and filename == "disk-header.sparse"
                        and overlaps[0][2] == "macos"
                        and overlaps[0][3] == "disk.sparse"
                        and overlaps[0][0] == start
                        and overlaps[0][1] == end_incl
                        and (start, end_incl) not in paired_macos_header_ranges
                    )
                    if is_valid_store_header_pair:
                        paired_macos_header_ranges.add((start, end_incl))
                    else:
                        for prev_s, prev_e, prev_lbl, _prev_fn in overlaps:
                            errors.append(
                                f"XML <program #{idx} {label}> LUN0 [{start}..{end_incl}] overlaps "
                                f"earlier <program {prev_lbl}> [{prev_s}..{prev_e}]!"
                            )
                lun0_ranges.append((start, end_incl, label, filename))
        else:
            if lun != spec["lun"] or start != spec["start_sector"] or count != spec["num_sectors"]:
                errors.append(
                    f"XML <program #{idx} {label}> mismatch: got LUN{lun} {start}+{count}, "
                    f"expected LUN{spec['lun']} {spec['start_sector']}+{spec['num_sectors']}"
                )

    if lun4_gpt_staged:
        if set(lun4_gpt_staged.keys()) != {"PrimaryGPT4", "BackupGPT4"}:
            errors.append("XML LUN4 GPT update must include both BackupGPT4 and PrimaryGPT4")
        elif len(boot_targets_in_xml) != 1:
            errors.append("XML LUN4 GPT update must pair with exactly one inactive boot_{a,b} target")
        elif gpt4_info is not None and gpt4_primary_bytes is not None:
            from elden_gpt_carve import (
                GPT_ENTRY_SIZE,
                SECTOR_SIZE,
                _refresh_gpt_crc,
                active_boot_slot,
                validate_lun4_backup_gpt,
            )
            target_boot = next(iter(boot_targets_in_xml))
            target_slot = target_boot[-1]
            p4_path = xml_path.parent / lun4_gpt_staged["PrimaryGPT4"][3]
            b4_path = xml_path.parent / lun4_gpt_staged["BackupGPT4"][3]
            try:
                if active_boot_slot(gpt4_info["entries"]) == target_slot:
                    raise ValueError(f"Refusing to mark active LUN4 slot {target_boot} unbootable")
                staged_p4 = p4_path.read_bytes()
                staged_b4 = b4_path.read_bytes()
                validate_lun4_backup_gpt(staged_p4, staged_b4)
                part = next(p for p in gpt4_info["partitions"] if p["name"] == target_boot)
                idx0 = part["number"] - 1
                expected_p4 = bytearray(gpt4_primary_bytes)
                old_attrs = struct.unpack_from("<Q", expected_p4, 2 * SECTOR_SIZE + idx0 * GPT_ENTRY_SIZE + 48)[0]
                new_attrs = (old_attrs & ~(0xFF << 48)) | (0x80 << 48)
                struct.pack_into("<Q", expected_p4, 2 * SECTOR_SIZE + idx0 * GPT_ENTRY_SIZE + 48, new_attrs)
                _refresh_gpt_crc(expected_p4, 2 * SECTOR_SIZE, SECTOR_SIZE, gpt4_info["num_entries"] * GPT_ENTRY_SIZE)
                if staged_p4 != bytes(expected_p4):
                    raise ValueError("Staged PrimaryGPT4 differs outside target slot unbootable attribute")
            except (OSError, ValueError, StopIteration) as exc:
                errors.append(f"XML LUN4 GPT verification failed: {exc}")

    if not programs:
        errors.append(f"XML {xml_path} contains no <program> elements")
    return errors, programs


def _fat32_read_cluster_chain(f, fat_off: int, data_off: int, clus_sz: int, start_clus: int, max_bytes: int | None = None) -> bytes:
    out = bytearray()
    clus = start_clus & 0x0FFFFFFF
    seen: set[int] = set()
    while 2 <= clus < 0x0FFFFFF8:
        if clus in seen:
            raise ValueError(f"FAT32 cluster loop at cluster {clus}")
        seen.add(clus)
        f.seek(data_off + (clus - 2) * clus_sz)
        chunk = f.read(clus_sz)
        if not chunk:
            break
        if max_bytes is not None:
            rem = max_bytes - len(out)
            if rem <= 0:
                break
            out.extend(chunk[:rem])
            if len(out) >= max_bytes:
                break
        else:
            out.extend(chunk)
        f.seek(fat_off + clus * 4)
        nxt_raw = f.read(4)
        if len(nxt_raw) < 4:
            break
        clus = struct.unpack("<I", nxt_raw)[0] & 0x0FFFFFFF
    return bytes(out)


def _fat32_find_entry(dir_bytes: bytes, short_name_83: bytes, *, directory: bool = False) -> tuple[int, int] | None:
    match = None
    for off in range(0, len(dir_bytes), 32):
        ent = dir_bytes[off : off + 32]
        if len(ent) < 32 or ent[0] == 0x00:
            break
        if ent[0] == 0xE5 or ent[11] == 0x0F:
            continue
        if ent[:11].upper() == short_name_83:
            if match is not None or ent[11] & 0x08 or bool(ent[11] & 0x10) != directory:
                raise ValueError(f"Ambiguous or wrong FAT32 entry type for {short_name_83!r}")
            hi = struct.unpack("<H", ent[20:22])[0]
            lo = struct.unpack("<H", ent[26:28])[0]
            sz = struct.unpack("<I", ent[28:32])[0]
            match = (hi << 16) | lo, sz
    return match


def check_esp_fat_boot_bin(esp_fat: Path, expected_boot_bin: Path, expected_sha256: str,
                           member: str = "EFI/DARWIN/BOOT.BIN") -> tuple[list[str], dict]:
    """Read back a specific short-name payload, streaming even the large BOOT.BIN copies."""
    if member not in GUNYAH_EFI_PATHS + GUNYAH_BOOT_PATHS:
        raise ValueError("unexpected ESP payload")
    directory, filename = member.rsplit("/", 1)
    stem, ext = filename.split(".")
    short_name = f"{stem:8}{ext:3}".encode("ascii")
    errors: list[str] = []
    if not esp_fat.is_file():
        return [f"ESP FAT image not found: {esp_fat}"], {}
    try:
        with esp_fat.open("rb") as f:
            bpb = f.read(512)
            if len(bpb) < 512 or bpb[510:512] != b"\x55\xaa":
                return [f"Invalid FAT boot sector signature in {esp_fat}"], {}
            bps, spc, rsvd, nfats = struct.unpack("<HBHB", bpb[11:17])
            fat_sz16 = struct.unpack("<H", bpb[22:24])[0]
            fat_sz32 = struct.unpack("<I", bpb[36:40])[0]
            root_clus = struct.unpack("<I", bpb[44:48])[0]
            if (bps not in (512, 1024, 2048, 4096) or not spc or spc & (spc - 1)
                    or not rsvd or not nfats or fat_sz16 != 0 or fat_sz32 == 0 or root_clus < 2):
                return [f"Unsupported or non-FAT32 BPB in {esp_fat}"], {}
            fat_off = rsvd * bps
            data_off = (rsvd + nfats * fat_sz32) * bps
            clus_sz = spc * bps

            clus = root_clus
            for folder in directory.split("/"):
                part = folder.ljust(11).encode("ascii")
                dir_data = _fat32_read_cluster_chain(f, fat_off, data_off, clus_sz, clus)
                found = _fat32_find_entry(dir_data, part, directory=True)
                if not found:
                    return [f"ESP FAT {esp_fat} missing directory /{part.decode().strip()}"], {}
                clus, _ = found

            files = _fat32_read_cluster_chain(f, fat_off, data_off, clus_sz, clus)
            boot_ent = _fat32_find_entry(files, short_name)
            if not boot_ent:
                return [f"ESP FAT {esp_fat} missing ::/{member}"], {}
            boot_clus, boot_sz = boot_ent

            # Do not hold a second copy of the boot image in RAM.
            h = hashlib.sha256()
            remaining = boot_sz
            cur = boot_clus & 0x0FFFFFFF
            seen: set[int] = set()
            while remaining > 0 and 2 <= cur < 0x0FFFFFF8:
                if cur in seen:
                    return [f"FAT32 cluster loop in ::/{member} at cluster {cur}"], {}
                seen.add(cur)
                f.seek(data_off + (cur - 2) * clus_sz)
                take = min(clus_sz, remaining)
                chunk = f.read(take)
                if len(chunk) < take:
                    return [f"Truncated FAT32 image {esp_fat} while reading ::/{member}"], {}
                h.update(chunk)
                remaining -= take
                if remaining <= 0:
                    break
                f.seek(fat_off + cur * 4)
                nxt_raw = f.read(4)
                if len(nxt_raw) < 4:
                    break
                cur = struct.unpack("<I", nxt_raw)[0] & 0x0FFFFFFF
            if remaining != 0:
                return [f"FAT32 cluster chain ended early ({remaining} B unread) for ::/{member}"], {}
            emb_sha = h.hexdigest()
    except (OSError, ValueError) as e:
        return [f"Failed reading ESP FAT {esp_fat}: {e}"], {}

    exp_sz = expected_boot_bin.stat().st_size if expected_boot_bin.is_file() else -1
    if boot_sz != exp_sz or emb_sha != expected_sha256:
        errors.append(
            f"STALE ESP FAT MISMATCH: {esp_fat}::/{member} "
            f"(size={boot_sz}, sha256={emb_sha[:12]}...) != gated {expected_boot_bin.name} "
            f"(size={exp_sz}, sha256={expected_sha256[:12]}...)! Rebuild the ESP before flashing."
        )
    return errors, {
        "path": str(esp_fat),
        "embedded_size": boot_sz,
        "embedded_sha256": emb_sha,
        "matches_boot_bin": len(errors) == 0,
    }


def diff_boot_bins(cur_info: dict, base_path: Path) -> dict:
    base_info = inspect_boot_bin(base_path)
    cur_mods = set(cur_info["drivers"])
    base_mods = set(base_info["drivers"])
    cur_args = set(cur_info["boot_args_tokens"])
    base_args = set(base_info["boot_args_tokens"])
    return {
        "baseline_path": str(base_path),
        "baseline_sha256": base_info["sha256"],
        "size_delta_bytes": cur_info["size"] - base_info["size"],
        "added_drivers": sorted(cur_mods - base_mods),
        "removed_drivers": sorted(base_mods - cur_mods),
        "added_boot_args": sorted(cur_args - base_args),
        "removed_boot_args": sorted(base_args - cur_args),
    }



OPLUS_VPU35_HEAD4K_SHA256 = "9231e54078454ae02725b54268ef421ab6669c88d5f922d0085304c00be18b15"
_PRE_PITFALL66_LEGACY_BOOT_SHA8 = "1dad30f0"
_ZERO_4K = b"\x00" * 4096


def check_project_image_blob(
    blob: bytes,
    cfg: dict,
    label: str,
    *,
    expect_second_dbrdisk: bool = False,
    require_elden_audio_acf: bool = False,
) -> list[str]:
    """Verify packed DBRDISK1 scratch-project.img (or raw 4 KiB-aligned project.img) carries Sm8750Video-elden
    and zero OnePlus Sm8750Video/vpu35_4v.mbn 4 KiB header blocks (Pitfall #66)."""
    errors: list[str] = []
    fw = cfg.get("firmware", {})
    vpu_rel = fw.get("vpu35_mbn_name", "Sm8750Video-elden/vpu35_4v.mbn")
    vpu_dir_marker = (Path(vpu_rel).parent.name or "Sm8750Video-elden").encode("ascii")
    banned_head4k = fw.get("oplus_vpu35_head4k_sha256_banned", OPLUS_VPU35_HEAD4K_SHA256).lower()

    if blob.startswith(b"DBRDISK1"):
        pos = 0
        streams: list[tuple[bytes, bytes, int]] = []
        while pos < len(blob):
            if pos + 32 > len(blob):
                return [f"PROJECT IMAGE REDLINE ({label}): truncated DBRDISK1 header at offset {pos}"]
            magic, ver, page_sz, _logical_sz, n_ext = struct.unpack_from("<8sIIQQ", blob, pos)
            if magic != b"DBRDISK1" or ver != 1 or page_sz != 4096 or n_ext > 65536:
                return [
                    f"PROJECT IMAGE REDLINE ({label}): invalid DBRDISK1 header at offset {pos} "
                    f"(magic={magic!r}, ver={ver}, page={page_sz}, extents={n_ext})"
                ]
            tbl_end = pos + 32 + n_ext * 16
            if tbl_end > len(blob):
                return [f"PROJECT IMAGE REDLINE ({label}): truncated DBRDISK1 extent table at offset {pos}"]
            payload_len = 0
            for idx in range(n_ext):
                _ext_off, ext_len = struct.unpack_from("<QQ", blob, pos + 32 + idx * 16)
                if ext_len == 0 or ext_len % page_sz != 0:
                    return [
                        f"PROJECT IMAGE REDLINE ({label}): unaligned DBRDISK1 extent length {ext_len} at index {idx}"
                    ]
                payload_len += ext_len
            stream_end = tbl_end + payload_len
            if stream_end > len(blob):
                return [
                    f"PROJECT IMAGE REDLINE ({label}): truncated DBRDISK1 extent payload (need {stream_end}, have {len(blob)})"
                ]
            streams.append((blob[pos:stream_end], blob[tbl_end:stream_end], page_sz))
            pos = stream_end
        if expect_second_dbrdisk and len(streams) < 2:
            return [
                f"PROJECT IMAGE REDLINE ({label}): project-image=1 requires second DBRDISK1 stream after data-seed "
                f"(found {len(streams)})"
            ]
        proj_raw, proj_pages, page_sz = streams[1 if expect_second_dbrdisk else -1]
    else:
        if len(blob) == 0 or len(blob) % 4096 != 0:
            return [
                f"PROJECT IMAGE REDLINE ({label}): unrecognized Project image format "
                f"(expected DBRDISK1 packed ramdisk or 4 KiB-aligned raw APFS image)"
            ]
        proj_raw, proj_pages, page_sz = blob, blob, 4096

    if vpu_dir_marker not in proj_raw:
        errors.append(
            f"PROJECT IMAGE REDLINE ({label}): missing '{vpu_dir_marker.decode()}' mount/directory in Project image "
            f"(Pitfall #66: rebuild scratch-project.img with ERHAI_BOARD=elden so Sm8750Video does not fail at stage 30 "
            f"and leave power-held=1 across s2idle!)"
        )
    if require_elden_audio_acf:
        acf_name = fw.get("aw88461_acf_name", "aw882xx_acf.bin").encode("ascii")
        if b"EldenAudio" not in proj_raw or acf_name not in proj_raw:
            errors.append(
                f"PROJECT IMAGE REDLINE ({label}): runtime-ACF Aw88461 requires 'EldenAudio/{acf_name.decode()}' "
                f"in Project image (stage firmware/vendor/elden/audio/aw882xx_acf.bin and rebuild project.img!)"
            )
    for off in range(0, len(proj_pages), page_sz):
        page = proj_pages[off : off + page_sz]
        if page != _ZERO_4K and hashlib.sha256(page).hexdigest() == banned_head4k:
            errors.append(
                f"PROJECT IMAGE REDLINE ({label}): BANNED OnePlus Sm8750Video/vpu35_4v.mbn 4 KiB header payload "
                f"({banned_head4k[:12]}...) leaked into Project image (Pitfall #66)!"
            )
            break
    return errors


# Static patch-diff linters live in sibling scripts/patch_invariants.py; re-export here for caller compatibility.
def _load_patch_invariants_module():
    import importlib.util as _ilu
    _pi_path = Path(__file__).resolve().parent / "patch_invariants.py"
    if not _pi_path.is_file():
        return None
    _spec = _ilu.spec_from_file_location("_elden_patch_invariants", _pi_path)
    if not _spec or not _spec.loader:
        return None
    _mod = _ilu.module_from_spec(_spec)
    _spec.loader.exec_module(_mod)
    return _mod


_PATCH_INVARIANTS_MOD = _load_patch_invariants_module()
if _PATCH_INVARIANTS_MOD is not None:
    for _sym in (
        "GPL_2_0_ONLY_ALLOWLIST",
        "load_elden_patch_text",
        "_extract_patch_section",
        "check_thermal_board_source",
        "check_compose_band_zero_alloc",
        "check_bt_vsc_and_ibs_patch",
        "check_aw99706_patch",
        "check_wifi_link_cookie_patch",
        "check_compose_band_strict_zero_alloc",
        "check_virtual_kbd_hid_patch",
        "check_wls_rx_whitelist_patch",
        "check_policy_sleep_transition_guard",
        "check_aw88461_audio_patch",
        "check_elden_charge_limit_patch",
        "check_touch_se4_dma_patch",
        "_iter_patch_sections",
        "_active_diff_code",
        "check_patch_license_and_redlines",
        "check_xnu_macro_collisions_patch",
        "check_turnip_metal_texture_usage_patch",
        "check_camera_auto_rotate_patch",
        "check_build_board_forwarding_patch",
        "check_usb_sleep_hold_and_bt_park_patch",
        "check_video_pre_pas_powerdown_and_project_mount_patch",
        "check_cursor_superseded_retire_and_show_dirty_patch",
        "check_usb_power_only_pd_charger_patch",
        "check_touch_dynamic_fw_header_patch",
        "check_aw86937_haptics_bitfields_patch",
        "check_elden_pen_f1_and_sc8541_ibus_patch",
        "check_hidpi_ubwc_override_patch",
        "check_policy_no_kernel_dw_force_idle_patch",
        "check_thermal_warning_no_emergency_sleep_patch",
    ):
        if hasattr(_PATCH_INVARIANTS_MOD, _sym):
            globals()[_sym] = getattr(_PATCH_INVARIANTS_MOD, _sym)



def check_launchd_inplace_update_safety(roots: list[Path]) -> list[str]:
    """Ensure deploy/build/update scripts never rm/unlink installed LaunchAgents/LaunchDaemons plists (breaks macOS BTM UUID, Pitfall #59)."""
    errors: list[str] = []
    scan_exts = {".sh", ".py", ".swift", ".c", ".m", ".mm"}
    rm_re = re.compile(r"(?:\brm\s+(?:-[A-Za-z]+\s+)*|\bunlink\s*\(|\bremoveItem\s*\(|\bos\.remove\s*\(|\bos\.unlink\s*\(|\.unlink\s*\()")
    plist_re = re.compile(r"""(?:LaunchAgents|LaunchDaemons)/[^\s"']*\.plist""")
    for root in roots:
        if not root.exists():
            continue
        files = [root] if root.is_file() else sorted(root.rglob("*"))
        for p in files:
            if not p.is_file() or p.suffix.lower() not in scan_exts:
                continue
            if ".git" in p.parts or "__pycache__" in p.parts or "tests" in p.parts:
                continue
            for lineno, line in enumerate(p.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
                stripped = line.lstrip()
                if stripped.startswith(("#", "//", "/*", "*")):
                    continue
                if plist_re.search(stripped) and rm_re.search(stripped):
                    errors.append(
                        f"LAUNCHD BTM REDLINE in {p.name}:{lineno}: never delete/unlink LaunchAgents/LaunchDaemons plist "
                        f"(breaks macOS BTM UUID; update binary in-place + launchctl kickstart -k)"
                    )
    return errors


def check_store_sparse_pair(
    body_sparse_path: Path,
    header_sparse_path: Path,
    *,
    expected_partition_sectors: int | None = None,
) -> tuple[list[str], dict]:
    """Verify Stage 2B disk.sparse + disk-header.sparse encode a valid UniXNU persistent store (Pitfall #74).

    Enforces:
      - Valid 4096B Android sparse header on both images with matching partition-spanning total_blocks.
      - `disk.sparse` starts with a zeroed block 0 (no premature SHNGDATA) + RAW bitmap blocks.
      - `disk-header.sparse` writes ONLY block 0 = valid SHNGDATA v1 + SHNGEXT1 (SELF_CONTAINED|SYSTEM)
        with valid CRC32 checksums and matching empty-seed SHA-256, followed by DONT_CARE covering the rest.
      - Store footprint `1 + ceil(pages / 32768) + pages <= partition_sectors` (prevents
        'NativeRamBlock: persistent store refused: the macos partition is smaller than the store').
    """
    errors: list[str] = []
    meta: dict = {
        "disk_sparse": str(body_sparse_path),
        "disk_header_sparse": str(header_sparse_path),
    }
    for label, p in (("disk.sparse", body_sparse_path), ("disk-header.sparse", header_sparse_path)):
        if not p.is_file():
            errors.append(f"STORE SPARSE REDLINE (Pitfall #74): missing {label}: {p}")
    if errors:
        return errors, meta

    MAX_SAFE_DONT_CARE_BLOCKS = 0x7FFFFFFF // 4096  # 524,287 blocks (< 2 GiB: blocks fh_loader int32/uint32 overflow, Pitfall #118)

    def _inspect_sparse(p: Path, *, walk_all: bool = False) -> dict:
        with p.open("rb") as fh:
            hdr_b = fh.read(28)
            if len(hdr_b) < 28:
                raise ValueError(f"{p.name}: truncated Android sparse header")
            shdr = struct.unpack("<I4H4I", hdr_b)
            magic, maj, _min, fhdr, chdr, bsz, tblks, tchunks, _csum = shdr
            if (magic, maj, fhdr, chdr, bsz) != (0xED26FF3A, 1, 28, 12, 4096):
                raise ValueError(f"{p.name}: invalid Android sparse header (magic={magic:#x}, bsz={bsz})")
            ch0_b = fh.read(12)
            if len(ch0_b) < 12:
                raise ValueError(f"{p.name}: missing first sparse chunk")
            ctype0, _r0, cblks0, tsz0 = struct.unpack("<2H2I", ch0_b)
            blk0 = fh.read(4096) if ctype0 == 0xCAC1 and cblks0 >= 1 else b""
            leading_raw_blocks = 0
            max_raw_blocks = 0
            max_dont_care_blocks = 0
            summed_blocks = 0
            tail_only_dont_care = True
            if walk_all:
                fh.seek(28)
                in_leading_raw = True
                for idx in range(tchunks):
                    ch_b = fh.read(12)
                    if len(ch_b) < 12:
                        raise ValueError(f"{p.name}: truncated chunk header #{idx}")
                    ctype, _r, cblks, tsz = struct.unpack("<2H2I", ch_b)
                    if tsz < 12:
                        raise ValueError(f"{p.name}: invalid chunk #{idx} total_sz={tsz}")
                    summed_blocks += cblks
                    if idx >= 1 and ctype != 0xCAC3:
                        tail_only_dont_care = False
                    if ctype == 0xCAC1:
                        if tsz != 12 + cblks * 4096:
                            raise ValueError(
                                f"{p.name}: RAW chunk #{idx} total_sz={tsz} != 12 + {cblks}*4096"
                            )
                        if in_leading_raw:
                            leading_raw_blocks += cblks
                        if cblks > max_raw_blocks:
                            max_raw_blocks = cblks
                    else:
                        in_leading_raw = False
                        if ctype == 0xCAC3:
                            if tsz != 12:
                                raise ValueError(f"{p.name}: DONT_CARE chunk #{idx} total_sz={tsz} != 12")
                            if cblks > max_dont_care_blocks:
                                max_dont_care_blocks = cblks
                    fh.seek(tsz - 12, 1)
            else:
                leading_raw_blocks = cblks0 if ctype0 == 0xCAC1 else 0
                max_raw_blocks = leading_raw_blocks
                summed_blocks = tblks
            return {
                "hdr": (magic, maj, fhdr, chdr, bsz, tblks, tchunks, _csum),
                "ch0": (ctype0, cblks0, tsz0),
                "blk0": blk0,
                "leading_raw_blocks": leading_raw_blocks,
                "max_raw_blocks": max_raw_blocks,
                "max_dont_care_blocks": max_dont_care_blocks,
                "summed_blocks": summed_blocks,
                "tail_only_dont_care": tail_only_dont_care,
            }

    try:
        b_info = _inspect_sparse(body_sparse_path, walk_all=True)
        h_info = _inspect_sparse(header_sparse_path, walk_all=True)
    except ValueError as exc:
        return [f"STORE SPARSE REDLINE (Pitfall #74): {exc}"], meta

    b_hdr, b_ch0, b_blk0 = b_info["hdr"], b_info["ch0"], b_info["blk0"]
    h_hdr, h_ch0, h_blk0 = h_info["hdr"], h_info["ch0"], h_info["blk0"]

    b_tblks, h_tblks = b_hdr[5], h_hdr[5]
    meta["body_total_blocks"] = b_tblks
    meta["header_total_blocks"] = h_tblks
    meta["body_max_raw_blocks"] = b_info["max_raw_blocks"]
    meta["body_max_dont_care_blocks"] = b_info["max_dont_care_blocks"]
    meta["header_max_dont_care_blocks"] = h_info["max_dont_care_blocks"]
    if b_info["summed_blocks"] != b_tblks:
        errors.append(
            f"STORE SPARSE REDLINE (Pitfall #74): disk.sparse chunk block sum ({b_info['summed_blocks']}) "
            f"!= sparse header total_blocks ({b_tblks})"
        )
    if h_info["summed_blocks"] != h_tblks:
        errors.append(
            f"STORE SPARSE REDLINE (Pitfall #74): disk-header.sparse chunk block sum ({h_info['summed_blocks']}) "
            f"!= sparse header total_blocks ({h_tblks})"
        )
    if b_info["max_raw_blocks"] > 16384:  # > 64 MiB risks qdl USB bulk / signed-32-bit overflow (e.g. 2 GiB chunk)
        errors.append(
            f"STORE SPARSE REDLINE (Pitfall #74): disk.sparse contains oversized RAW chunk "
            f"({b_info['max_raw_blocks']} blocks = {b_info['max_raw_blocks'] * 4096 / (1 << 20):.1f} MiB > 64 MiB cap; "
            f"qdl can corrupt huge RAW chunks on UFS); re-pack with scripts/prepare_stage2b.py (<= 16 MiB chunks)"
        )
    if b_info["max_dont_care_blocks"] > MAX_SAFE_DONT_CARE_BLOCKS:
        errors.append(
            f"STORE SPARSE REDLINE (Pitfall #118): disk.sparse contains oversized DONT_CARE chunk "
            f"({b_info['max_dont_care_blocks']} blocks = {b_info['max_dont_care_blocks'] * 4096 / (1 << 30):.2f} GiB >= 2 GiB cap; "
            f"Windows QFIL/fh_loader 32-bit chunk-size multiplication overflow misplaces tail APFS metadata); "
            f"re-pack with scripts/prepare_stage2b.py (<= 1 GiB DONT_CARE chunks)"
        )
    if h_info["max_dont_care_blocks"] > MAX_SAFE_DONT_CARE_BLOCKS:
        errors.append(
            f"STORE SPARSE REDLINE (Pitfall #118): disk-header.sparse contains oversized DONT_CARE chunk "
            f"({h_info['max_dont_care_blocks']} blocks = {h_info['max_dont_care_blocks'] * 4096 / (1 << 30):.2f} GiB >= 2 GiB cap; "
            f"risks Windows QFIL/fh_loader 32-bit chunk-size overflow); re-pack with scripts/prepare_stage2b.py"
        )
    if b_tblks != h_tblks:
        errors.append(
            f"STORE SPARSE REDLINE (Pitfall #74): total_blocks mismatch between disk.sparse ({b_tblks}) "
            f"and disk-header.sparse ({h_tblks})"
        )
    if expected_partition_sectors is not None and b_tblks != expected_partition_sectors:
        errors.append(
            f"STORE SPARSE REDLINE (Pitfall #74): sparse total_blocks ({b_tblks}) != target macos partition "
            f"sectors ({expected_partition_sectors})"
        )

    # disk.sparse chunk 0 must be RAW starting with zeroed block 0 (never premature SHNGDATA or raw APFS NXSB).
    if b_ch0[0] != 0xCAC1 or len(b_blk0) != 4096:
        errors.append("STORE SPARSE REDLINE (Pitfall #74): disk.sparse chunk 0 must be RAW covering block 0 + bitmap")
    elif b_blk0 != b"\x00" * 4096:
        errors.append(
            "STORE SPARSE REDLINE (Pitfall #74): disk.sparse block 0 is non-zero (must clear store header until disk-header.sparse runs last)"
        )

    # disk-header.sparse must contain 1 RAW SHNGDATA+SHNGEXT1 header block followed solely by DONT_CARE chunk(s).
    if (
        (h_tblks > 1 and h_hdr[6] < 2)
        or h_ch0[0] != 0xCAC1
        or h_ch0[1] != 1
        or len(h_blk0) != 4096
        or not h_info["tail_only_dont_care"]
    ):
        errors.append(
            f"STORE SPARSE REDLINE (Pitfall #74): disk-header.sparse must contain 1 RAW header block followed solely by DONT_CARE chunk(s); "
            f"got chunks={h_hdr[6]}, chunk0_type={h_ch0[0]:#x}, chunk0_blocks={h_ch0[1]}, tail_only_dont_care={h_info['tail_only_dont_care']} (legacy raw APFS sparse detected!)"
        )
        return errors, meta

    magic, ver, hsz, pages, seed_hash, gen, crc1 = struct.unpack_from("<8sIIQ32sII", h_blk0, 0)
    ext_magic, ext_flags, ext_rsv, present = struct.unpack_from("<8sIIQ", h_blk0, 64)
    crc2 = struct.unpack_from("<I", h_blk0, 124)[0]
    meta.update(
        {
            "store_magic": magic.decode("ascii", "replace"),
            "store_pages": pages,
            "present_pages": present,
            "store_flags": ext_flags,
        }
    )
    if (magic, ver, hsz, gen) != (b"SHNGDATA", 1, 64, 1) or ext_magic != b"SHNGEXT1":
        errors.append(
            f"STORE SPARSE REDLINE (Pitfall #74): disk-header.sparse block 0 is not a UniXNU SHNGDATA/SHNGEXT1 store "
            f"(magic={magic!r}, ext={ext_magic!r}); re-pack with scripts/prepare_stage2b.py"
        )
        return errors, meta

    want_crc1 = zlib.crc32(h_blk0[:60]) & 0xFFFFFFFF
    want_crc2 = zlib.crc32(h_blk0[:60] + h_blk0[64:124]) & 0xFFFFFFFF
    if crc1 != want_crc1 or crc2 != want_crc2:
        errors.append(
            f"STORE SPARSE REDLINE (Pitfall #74): SHNGDATA header CRC32 mismatch "
            f"(got {crc1:#x}/{crc2:#x}, expected {want_crc1:#x}/{want_crc2:#x})"
        )
    if (ext_flags & 5) != 5 or ext_rsv != 0:
        errors.append(
            f"STORE SPARSE REDLINE (Pitfall #74): SHNGEXT1 flags must include SELF_CONTAINED|SYSTEM (0x5), got {ext_flags:#x}"
        )

    bmp_blocks = (pages + 32767) // 32768
    required_blocks = 1 + bmp_blocks + pages
    meta["bitmap_blocks"] = bmp_blocks
    meta["required_blocks"] = required_blocks
    if b_info["leading_raw_blocks"] < 1 + bmp_blocks:
        errors.append(
            f"STORE SPARSE REDLINE (Pitfall #74): disk.sparse leading RAW blocks ({b_info['leading_raw_blocks']}) "
            f"smaller than 1 header + {bmp_blocks} bitmap blocks"
        )
    if required_blocks > b_tblks:
        errors.append(
            f"STORE SPARSE REDLINE (Pitfall #74): store requires {required_blocks} x 4K blocks "
            f"(1 header + {bmp_blocks} bitmap + {pages} pages) > partition {b_tblks} blocks "
            f"(short by {required_blocks - b_tblks} sectors -> NativeRamBlock refuses mount!)"
        )
    logical_bytes = pages * 4096
    if logical_bytes > 2 * 1024**3:
        want_seed = hashlib.sha256(b"SHNGSEED2" + struct.pack("<Q", logical_bytes)).digest()
    else:
        dig = hashlib.sha256()
        z = bytes(1 << 20)
        rem = logical_bytes
        while rem > 0:
            n = min(1 << 20, rem)
            dig.update(memoryview(z)[:n])
            rem -= n
        want_seed = dig.digest()
    if seed_hash != want_seed:
        errors.append("STORE SPARSE REDLINE (Pitfall #74): SHNGDATA seed SHA-256 does not match empty-seed identity")

    return errors, meta


def format_error_hints(errors: list[str]) -> list[str]:
    """Return deduplicated, actionable troubleshooting hints for common verify_release.py failures."""
    hints: list[str] = []

    def add(msg: str) -> None:
        if msg not in hints:
            hints.append(msg)

    for e in errors:
        if "rollback_index=" in e:
            add(
                "AVB rollback_index: Repo default baseline is ZUXOS 1.5.10.096 (rollback_index=0). "
                "Android 16 builds (e.g. 1.5.10.259/.358) use 1738713600. Run "
                "`python3 scripts/elden-sign-boot.py inspect <stock_boot_a.img>` to check pubkey_sha1 first "
                "(docs/TROUBLESHOOTING.md#avb-rollback-index)."
            )
        if "pubkey SHA-1=" in e:
            add(
                "AVB pubkey: Route 1 locked-BL green boot requires standard AOSP testkey (2597c218...). "
                "Inspect your stock boot_a / vbmeta_a or 9008 full-flash ZUXOS 1.5.10.096 "
                "(docs/TROUBLESHOOTING.md#avb-rollback-index)."
            )
        if "overlapping protected sda1..sda15" in e:
            add(
                "LUN0 redline: Never write to protected Lenovo partitions sda1..sda15 (LBA 6..5,972,391). "
                "Place macos_esp at LBA >= 6,000,000 inside the resized userdata tail "
                "(docs/TROUBLESHOOTING.md#qdl-xml-lba)."
            )
        if "XML <program" in e and ("mismatch:" in e or "NOT in allowed_targets" in e):
            add(
                "Partition LBA mismatch (256GB / custom GPT): Pass `--custom-gpt` (still strictly protects "
                "LUN0 sda1..sda15 and exact LUN4 boot_a) or update BOTH config/elden_config.toml "
                "([partitions.allowed_targets.*]) AND templates/qdl/*.xml to match your tablet's actual LUN0/LUN4 GPT "
                "(docs/TROUBLESHOOTING.md#qdl-xml-lba)."
            )
        if "file_sector_offset" in e:
            add(
                "qdl XML schema: Every <program> element must include file_sector_offset=\"0\" for qdl v2.9.1+ "
                "(docs/TROUBLESHOOTING.md#qdl-xml-lba)."
            )
        if "BANNED" in e and ("driver" in e.lower() or "module" in e.lower() or "aw88261" in e.lower() or "erhaipump" in e.lower()):
            add(
                "Banned OnePlus hardware driver: ErhaiPump, ErhaiPenCharger, ErhaiKeyboard, and OnePlus AW88261 "
                "target OnePlus Pad 2 Pro PMIC/I2C rails and are strictly blocked on TB322FC "
                "(docs/TROUBLESHOOTING.md#banned-modules)."
            )
        if (
            "gen80000_zap.mbn" in e
            or "vpu35_4v.mbn" in e
            or "novatek_ts_csot_3k_fw.bin" in e
            or "amss20.bin" in e
            or "aw882xx_acf.bin" in e
        ):
            add(
                "Firmware pin mismatch: Run `python3 scripts/check_firmware_pins.py --fw-root <dir> --require-video --require-audio` "
                "and rebuild affected drivers with ERHAI_BOARD=elden (docs/TROUBLESHOOTING.md#firmware-pins)."
            )
        if "UNKNOWN BOOT-ARG" in e:
            add(
                "Boot-arg typo guard: Check the exact boot-arg spelling against config/elden_config.toml "
                "(docs/TROUBLESHOOTING.md#boot-args)."
            )
        if "PROJECT IMAGE REDLINE" in e:
            add(
                "Project image VPU staging (Pitfall #66): Stage Lenovo vpu35_4v.mbn under "
                "firmware/vendor/elden/Sm8750Video-elden/vpu35_4v.mbn and rebuild with "
                "`ERHAI_BOARD=elden scripts/builder/elden-pack-boot.sh --profile gpu_touch_wifi_usb_v017_dpuflip --rebuild-project` "
                "(docs/TROUBLESHOOTING.md#sleep-powerkey-bt)."
            )
    return hints


def check_sensor_pack(pack_path: Path) -> tuple[list[str], dict]:
    """Verify TB322FC EFI/DARWIN/erhai-sensors.pack (SSCPACK1) integrity and Lenovo json.lst contract (Pitfall #82)."""
    errors: list[str] = []
    if not pack_path.is_file():
        return [f"Sensor pack not found: {pack_path}"], {}
    data = pack_path.read_bytes()
    size = len(data)
    if size < 32:
        return [f"Sensor pack too short ({size} B < 32 B): {pack_path}"], {"path": str(pack_path), "size": size}
    if size > (4 << 20):
        return [f"Sensor pack exceeds 4 MiB Sm8750Sensors limit ({size:,} B): {pack_path}"], {"path": str(pack_path), "size": size}
    magic, count, name_bytes, total, checksum, pad = struct.unpack_from("<8sIIQII", data, 0)
    if magic != b"SSCPACK1":
        errors.append(f"Sensor pack bad magic {magic!r} (expected b'SSCPACK1')")
    if pad != 0:
        errors.append(f"Sensor pack non-zero header padding ({pad:#x})")
    if count == 0 or count > 8192:
        errors.append(f"Sensor pack entry count {count} out of range 1..8192")
    if name_bytes == 0 or name_bytes > 0x100000:
        errors.append(f"Sensor pack name_bytes {name_bytes} out of range 1..1048576")
    if total != size:
        errors.append(f"Sensor pack header total {total} != actual size {size}")
    head_end = 32 + count * 24 + name_bytes
    if head_end > size:
        errors.append(f"Sensor pack header+table+names ({head_end}) exceeds file size ({size})")
        return errors, {"path": str(pack_path), "size": size}
    actual_sum = sum(data[32:head_end]) & 0xFFFFFFFF
    if actual_sum != checksum:
        errors.append(f"Sensor pack checksum {actual_sum:#010x} != header {checksum:#010x}")
    names_start = 32 + count * 24
    prev_raw: bytes | None = None
    file_names: set[str] = set()
    for i in range(count):
        off, sz, noff, flags = struct.unpack_from("<QQII", data, 32 + i * 24)
        if noff >= name_bytes:
            errors.append(f"Sensor pack entry {i} name offset {noff} >= {name_bytes}")
            break
        nul = data.find(b"\x00", names_start + noff, head_end)
        if nul < 0:
            errors.append(f"Sensor pack entry {i} name missing NUL terminator")
            break
        raw_name = data[names_start + noff : nul]
        if prev_raw is not None and raw_name <= prev_raw:
            errors.append(f"Sensor pack entries not strictly sorted at index {i}")
            break
        prev_raw = raw_name
        name = raw_name.decode("utf-8", errors="replace")
        if not (flags & 1):
            if off < head_end or off + sz > total:
                errors.append(f"Sensor pack entry {i} ({name}) body out of bounds")
                break
            file_names.add(name)
    has_reg = "/vendor/etc/sensors/sns_reg_config" in file_names
    has_lst = "/vendor/etc/sensors/config/json.lst" in file_names
    has_oplus_lst = "/odm/etc/sensor/config/json_list" in file_names
    has_soc = "/sys/devices/soc0/soc_id" in file_names
    reg_cnt = sum(1 for n in file_names if n.startswith("/mnt/vendor/persist/sensors/registry/registry/"))
    if not has_reg:
        errors.append("Sensor pack missing /vendor/etc/sensors/sns_reg_config")
    if not has_lst:
        if has_oplus_lst:
            errors.append("Sensor pack contains OnePlus /odm/etc/sensor/config/json_list instead of Lenovo /vendor/etc/sensors/config/json.lst")
        else:
            errors.append("Sensor pack missing /vendor/etc/sensors/config/json.lst")
    if not has_soc:
        errors.append("Sensor pack missing /sys/devices/soc0/soc_id")
    meta = {
        "path": str(pack_path),
        "size": size,
        "sha256": hashlib.sha256(data).hexdigest(),
        "entry_count": count,
        "file_count": len(file_names),
        "registry_file_count": reg_cnt,
        "passed": not errors,
    }
    return errors, meta


def check_unixnu_efi(efi_path: Path, profile: dict | None = None) -> tuple[list[str], dict]:
    """Verify UniXNU.efi for TB322FC ramoops (Pitfall #71), 1904x3040 FB (Pitfall #75), and SDAM2 Android action (Pitfall #85)."""
    errors: list[str] = []
    if not efi_path.is_file():
        return [f"UniXNU.efi not found: {efi_path}"], {}
    data = efi_path.read_bytes()
    errors.extend(check_gunyah_abi(profile or {}, data, "UniXNU.efi"))
    if len(data) < 64 or data[:2] != b"MZ":
        return [f"UniXNU.efi invalid PE/COFF header: {efi_path}"], {"path": str(efi_path), "size": len(data), "passed": False}
    if (profile or {}).get("gunyah_mode"):
        pe = struct.unpack_from("<I", data, 60)[0]
        if (pe < 64 or pe + 24 + 70 > len(data) or data[pe:pe + 6] != b"PE\0\0\x64\xaa"
                or not 70 <= struct.unpack_from("<H", data, pe + 20)[0] <= len(data) - pe - 24
                or struct.unpack_from("<H", data, pe + 24)[0] != 0x20B
                or struct.unpack_from("<H", data, pe + 24 + 68)[0] != 10):
            errors.append("Gunyah loader must be an ARM64 PE32+ EFI application")

    erhai_ramoops = struct.pack("<Q", 0xAFFF00000)
    erhai_console = struct.pack("<Q", 0xAFFFA0000)
    elden_ramoops = struct.pack("<Q", 0xC2000000)
    if erhai_ramoops in data or erhai_console in data:
        errors.append("UniXNU.efi (Pitfall #71): embeds OnePlus erhai ramoops 0xAFFF00000; expected TB322FC 0xC2000000")
    elif elden_ramoops not in data:
        errors.append("UniXNU.efi (Pitfall #71): missing TB322FC elden ramoops 0xC2000000")

    n = len(data) - (len(data) % 4)
    insns = struct.unpack_from(f"<{n // 4}I", data, 0) if n >= 4 else ()
    fb_wanted = {1904, 3040, 7616, 3392, 2400, 13568}
    fb_imms = sorted({(x >> 5) & 0xFFFF for x in insns if (x & 0x7FE00000) == 0x52800000 and ((x >> 5) & 0xFFFF) in fb_wanted})
    fb_set = set(fb_imms)
    if {3392, 2400}.issubset(fb_set) or 13568 in fb_set:
        errors.append(f"UniXNU.efi (Pitfall #75): embeds OnePlus 3392x2400/13568 framebuffer (imms={fb_imms})")
    elif not {1904, 3040}.issubset(fb_set):
        errors.append(f"UniXNU.efi (Pitfall #75): missing TB322FC 1904x3040 framebuffer immediates (found {fb_imms})")

    # Pitfall #85 (Issue #16): Android menu action must implement SDAM2 write + read-back + EfiResetCold(0)
    for marker in (b"Menu android request written", b"Menu android failed: SDAM2 read-back"):
        if marker not in data:
            errors.append(
                f"UniXNU.efi (Pitfall #85): missing Android SDAM2 action marker {marker.decode()!r} "
                f"(ErhaiBootActionAndroid compiled with ERHAI_SDAM_PPID=0)"
            )
    has_spmi_core = struct.pack("<I", 0x0C400000) in data or any((x & 0x7FFFFFE0) == 0x52A18800 for x in insns)
    has_spmi_chnl = struct.pack("<I", 0x0C500000) in data or any((x & 0x7FFFFFE0) == 0x52A18A00 for x in insns)
    has_sdam_ppid = any((x & 0x7FFFFFE0) == 0x528E2000 for x in insns)
    if not (has_spmi_core and has_spmi_chnl and has_sdam_ppid):
        errors.append(
            f"UniXNU.efi (Pitfall #85): missing SM8750 SPMI SDAM2 ARM64 path "
            f"(core={has_spmi_core}, chnl={has_spmi_chnl}, ppid71={has_sdam_ppid})"
        )
    cold_w0_insns = {0x2A1F03E0, 0xAA1F03E0, 0x52800000, 0xD2800000}
    has_cold_reset = False
    for i in range(len(insns) - 1):
        if (insns[i] & 0xFFFFFC00) == 0xF9403400 and (insns[i + 1] & 0xFFFFFC1F) == 0xD63F0000:
            if any(w in cold_w0_insns for w in insns[max(0, i - 8) : i]):
                has_cold_reset = True
                break
    if not has_cold_reset:
        errors.append("UniXNU.efi (Pitfall #85): missing gRT->ResetSystem(EfiResetCold=0) call sequence")

    meta = {
        "path": str(efi_path),
        "size": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
        "fb_imms": fb_imms,
        "has_spmi_core": has_spmi_core,
        "has_spmi_chnl": has_spmi_chnl,
        "has_sdam_ppid": has_sdam_ppid,
        "has_cold_reset": has_cold_reset,
        "passed": not errors,
    }
    return errors, meta


def main() -> int:
    for _stream in (sys.stdout, sys.stderr):
        if _stream is not None and hasattr(_stream, "reconfigure"):
            try:
                _stream.reconfigure(encoding="utf-8", errors="replace")
            except Exception:
                pass
    ap = argparse.ArgumentParser(description="Hard pre-flash safety gate for Lenovo Legion Y700 Gen 4 (elden) macOS 27.3")
    ap.add_argument("--config", type=Path, default=DEFAULT_CONFIG, help="Path to elden_config.toml")
    ap.add_argument("--boot-bin", type=Path, help="Path to BOOT.BIN (or kernelcollection) to verify")
    ap.add_argument("--project-img", type=Path, help="Optional scratch-project.img or project.img to verify Sm8750Video-elden Project staging")
    ap.add_argument("--profile", default="gpu_touch_wifi_usb_v017_dpuflip", help="Profile name in elden_config.toml")
    ap.add_argument("--factory-docker", action="store_true", help="Check the pinned fresh-install Gunyah VM pair")
    ap.add_argument("--diff-against", type=Path, help="Optional baseline BOOT.BIN for module/boot-arg diff")
    ap.add_argument("--boot-a", type=Path, help="Optional boot_a/boot_b image to verify AVB Green Lock invariants")
    ap.add_argument("--expected-rollback-index", type=int, default=None, help="Override expected AVB rollback_index for --boot-a (e.g. 1738713600)")
    ap.add_argument("--match-reference", type=Path, default=None, help="Optional stock boot_a/boot_b backup to automatically inherit expected rollback_index from")
    ap.add_argument("--unlocked-bl", action="store_true", help="Route 2 unlocked bootloader: skip Green-Lock AVB pubkey/rollback checks (still enforces 96 MiB, GKI v4, and 0xC2000000 shim)")
    ap.add_argument("--esp-fat", type=Path, help="Optional esp.fat image to verify ::/EFI/DARWIN/BOOT.BIN matches --boot-bin byte-for-byte")
    ap.add_argument("--unixnu-efi", type=Path, help="Optional UniXNU.efi to verify TB322FC ramoops, 1904x3040 FB, and SDAM2 Android cold-reset path (Pitfall #85)")
    ap.add_argument("--sensors-pack", type=Path, help="Optional EFI/DARWIN/erhai-sensors.pack (SSCPACK1) to verify for auto-rotation & ALS (Pitfall #82)")
    ap.add_argument("--disk-sparse", type=Path, help="Optional Stage 2B disk.sparse to verify UniXNU SHNGDATA persistent store layout")
    ap.add_argument("--disk-header-sparse", type=Path, help="Optional Stage 2B disk-header.sparse paired with --disk-sparse")
    ap.add_argument("--macos-partition-sectors", type=int, default=None, help="Optional target macos partition 4K sector count for --disk-sparse verification")
    ap.add_argument("--gpt4", type=Path, help="Match boot_a and boot_b XML writes to the supplied device LUN4 GPT")
    ap.add_argument("--xml", type=Path, help="Optional qdl XML to verify partition whitelist & protected LBA redline")
    ap.add_argument("--allow-boot-a", "--allow-boot", dest="allow_boot_a", action="store_true", help="Allow XML to target LUN4 boot_a or boot_b (requires explicit opt-in)")
    ap.add_argument("--custom-gpt", action="store_true", help="Allow custom LUN0 start/count >= 6,000,000 and custom LUN4 boot_{a,b} start (for 256 GB / 1 TB / B-slot / custom GPT while still hard-protecting sda1..sda15)")
    ap.add_argument("--allow-unlisted-lenovo-mbn", action="store_true", help="Allow unlisted Lenovo TB322FC ZUXOS ZAP/VPU35 hashes when Elden cert/path markers pass and OnePlus hashes are absent")
    ap.add_argument("--strict-caution", action="store_true", help="Treat caution modules as hard failures")
    ap.add_argument("--json", action="store_true", dest="as_json", help="Print machine-readable JSON summary")
    args = ap.parse_args()

    if not any((args.boot_bin, args.project_img, args.boot_a, args.xml, args.disk_sparse, args.disk_header_sparse, args.sensors_pack, args.unixnu_efi)):
        ap.error("Provide at least one of --boot-bin, --project-img, --boot-a, --unixnu-efi, --sensors-pack, --disk-sparse, or --xml")

    with args.config.open("rb") as f:
        cfg = tomllib.load(f)

    if args.factory_docker:
        try:
            cfg = factory_config(cfg, args.profile)
        except ValueError as exc:
            ap.error(str(exc))
        args.profile = "gunyah_vm"

    all_errors: list[str] = []
    all_warnings: list[str] = []
    report: dict = {"profile": args.profile, "checks": {}}
    profile = cfg.get("profiles", {}).get(args.profile, {})
    experiment = args.profile.startswith("gunyah_") or "gunyah_mode" in profile
    if experiment and not (args.boot_bin and args.unixnu_efi):
        all_errors.append("Gunyah requires --boot-bin and --unixnu-efi together. BOOT.BIN-only OTA is unsafe.")
    if experiment and args.xml:
        all_errors.append("Gunyah pairs require named-volume installation. Never reuse fixed-LBA flash XML for them.")

    if args.boot_bin:
        errs, warns, info = check_boot_bin(
            args.boot_bin,
            cfg,
            args.profile,
            strict_caution=args.strict_caution,
            allow_unlisted_lenovo_mbn=args.allow_unlisted_lenovo_mbn,
        )
        all_errors.extend(errs)
        all_warnings.extend(warns)
        report["checks"]["boot_bin"] = info
        if args.diff_against and info:
            if args.diff_against.is_file():
                report["checks"]["diff"] = diff_boot_bins(info, args.diff_against)
            else:
                all_warnings.append(f"Baseline for diff not found: {args.diff_against}")
        if args.esp_fat and info:
            ef_errs, ef_meta = check_esp_fat_boot_bin(args.esp_fat, args.boot_bin, info["sha256"])
            all_errors.extend(ef_errs)
            report["checks"]["esp_fat"] = ef_meta
    elif args.esp_fat:
        all_errors.append("--esp-fat requires --boot-bin to compare SHA-256 against")

    if args.project_img:
        if not args.project_img.is_file():
            all_errors.append(f"Project image not found: {args.project_img}")
        else:
            p_blob = args.project_img.read_bytes()
            p_errs = check_project_image_blob(p_blob, cfg, args.project_img.name, expect_second_dbrdisk=False)
            all_errors.extend(p_errs)
            report["checks"]["project_img"] = {
                "path": str(args.project_img),
                "size": len(p_blob),
                "passed": len(p_errs) == 0,
            }

    if args.boot_a:
        exp_rb = args.expected_rollback_index
        if exp_rb is None and args.match_reference is not None:
            _ref_errs, ref_meta = check_boot_a_avb(args.match_reference, cfg, unlocked_bl=True)
            if "rollback_index" in ref_meta:
                exp_rb = int(ref_meta["rollback_index"])
            else:
                all_errors.append(f"--match-reference {args.match_reference} has no readable AVB rollback_index")
        errs, meta = check_boot_a_avb(
            args.boot_a,
            cfg,
            expected_rollback_index=exp_rb,
            unlocked_bl=args.unlocked_bl,
        )
        all_errors.extend(errs)
        report["checks"]["boot_a"] = meta

    if args.disk_sparse or args.disk_header_sparse:
        if not (args.disk_sparse and args.disk_header_sparse):
            all_errors.append("--disk-sparse and --disk-header-sparse must be passed together")
        else:
            exp_sec = args.macos_partition_sectors
            if exp_sec is None:
                exp_sec = int(cfg["partitions"]["allowed_targets"]["macos"]["num_sectors"])
            s_errs, s_meta = check_store_sparse_pair(
                args.disk_sparse,
                args.disk_header_sparse,
                expected_partition_sectors=exp_sec,
            )
            all_errors.extend(s_errs)
            report["checks"]["store_sparse"] = s_meta

    if args.sensors_pack:
        sp_errs, sp_meta = check_sensor_pack(args.sensors_pack)
        all_errors.extend(sp_errs)
        report["checks"]["sensors_pack"] = sp_meta

    if args.unixnu_efi:
        ue_errs, ue_meta = check_unixnu_efi(args.unixnu_efi, profile)
        all_errors.extend(ue_errs)
        report["checks"]["unixnu_efi"] = ue_meta
        if experiment and args.esp_fat and args.boot_bin and not all_errors:
            copies = {}
            for member in (*GUNYAH_EFI_PATHS, GUNYAH_BOOT_PATHS[1]):
                source, sha = ((args.unixnu_efi, ue_meta["sha256"]) if member in GUNYAH_EFI_PATHS
                               else (args.boot_bin, report["checks"]["boot_bin"]["sha256"]))
                errors, meta = check_esp_fat_boot_bin(args.esp_fat, source, sha, member)
                all_errors.extend(errors)
                copies[member] = meta.get("embedded_sha256") if not errors else None
            report["checks"]["gunyah_copies"] = copies

    if args.xml:
        errs, progs = check_qdl_xml(
            args.xml,
            cfg,
            allow_boot_a=args.allow_boot_a,
            custom_gpt=args.custom_gpt,
            gpt4=args.gpt4,
        )
        all_errors.extend(errs)
        report["checks"]["xml"] = {"path": str(args.xml), "programs": progs}

    report["warnings"] = all_warnings
    report["errors"] = all_errors
    report["passed"] = len(all_errors) == 0

    if args.as_json:
        print(json.dumps(report, indent=2, ensure_ascii=False))
    else:
        print(f"=== ELDEN PRE-FLASH GATE (profile={args.profile}) ===")
        if "boot_bin" in report["checks"] and report["checks"]["boot_bin"]:
            bi = report["checks"]["boot_bin"]
            print(f"[BOOT.BIN] {bi['path']}")
            print(f"  Size   : {bi['size']:,} B | SHA-256: {bi['sha256']}")
            print(f"  Drivers: {len(bi['drivers'])} org.erhai.driver.* bundles")
            print(f"  Args   : {bi['boot_args']}")
        if "diff" in report["checks"]:
            d = report["checks"]["diff"]
            print(f"[DIFF vs {Path(d['baseline_path']).name}] size_delta={d['size_delta_bytes']:+,} B")
            print(f"  +drivers: {d['added_drivers']}")
            print(f"  -drivers: {d['removed_drivers']}")
            print(f"  +args   : {d['added_boot_args']}")
            print(f"  -args   : {d['removed_boot_args']}")
        if "esp_fat" in report["checks"] and report["checks"]["esp_fat"]:
            ef = report["checks"]["esp_fat"]
            status = "MATCHES BOOT.BIN ✅" if ef["matches_boot_bin"] else "MISMATCH ❌"
            print(f"[esp.fat] {ef['path']} ::/EFI/DARWIN/BOOT.BIN ({ef['embedded_size']:,} B, {ef['embedded_sha256'][:12]}...) — {status}")
        for name, digest in report["checks"].get("gunyah_copies", {}).items():
            print(f"[esp.fat] ::/{name} {digest[:12] if digest else 'MISMATCH'}")
        if "boot_a" in report["checks"] and report["checks"]["boot_a"]:
            ba = report["checks"]["boot_a"]
            if ba.get("unlocked_bl") and not ba.get("avb_present", True):
                print(f"[boot_a] {ba['path']} | unlocked-bl (no AVB footer, hv={ba.get('boot_header_version')})")
            else:
                print(f"[boot_a] {ba['path']} | rb={ba['rollback_index']} flags={ba['flags']} loc={ba['rollback_location']} pk={ba['pubkey_sha1'][:12]}...")
        if "store_sparse" in report["checks"] and report["checks"]["store_sparse"]:
            st = report["checks"]["store_sparse"]
            print(
                f"[store sparse] pages={st.get('store_pages')} + 1 hdr + {st.get('bitmap_blocks')} bmp "
                f"= {st.get('required_blocks')} <= {st.get('body_total_blocks')} sectors "
                f"(present={st.get('present_pages')})"
            )
        if "sensors_pack" in report["checks"] and report["checks"]["sensors_pack"]:
            sp = report["checks"]["sensors_pack"]
            st_lbl = "VALID SSCPACK1 ✅" if sp.get("passed") else "INVALID ❌"
            print(
                f"[sensors] {sp['path']} ({sp.get('size', 0):,} B, files={sp.get('file_count', 0)}, "
                f"registry={sp.get('registry_file_count', 0)}) — {st_lbl}"
            )
        if "unixnu_efi" in report["checks"] and report["checks"]["unixnu_efi"]:
            ue = report["checks"]["unixnu_efi"]
            ue_lbl = "VALID SDAM2+FB ✅" if ue.get("passed") else "INVALID ❌"
            print(
                f"[UniXNU.efi] {ue['path']} ({ue.get('size', 0):,} B, {ue.get('sha256', '')[:12]}..., "
                f"fb={ue.get('fb_imms')}, cold_reset={ue.get('has_cold_reset')}) — {ue_lbl}"
            )
        if "xml" in report["checks"]:
            progs = report["checks"]["xml"]["programs"]
            print(f"[qdl XML] {args.xml} ({len(progs)} <program> entries): " +
                  ", ".join(f"{p['label']}(LUN{p['lun']}:{p['start_sector']}+{p['num_sectors']})" for p in progs))
        for w in all_warnings:
            print(f"  [WARN] {w}")
        for e in all_errors:
            print(f"  [FAIL] {e}")
        for h in format_error_hints(all_errors):
            print(f"  [HINT] {h}")
        print("RESULT:", "PASS ✅" if report["passed"] else "FAIL ❌ (FLASH BLOCKED)")

    return 0 if report["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
