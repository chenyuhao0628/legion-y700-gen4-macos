#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# TB322FC read-only sampler. Use the same Settings pane, brightness, scale,
# power source and scroll cadence for both runs. Change just one variable.
set -eu
mode=quick
json=0
dry=0
for arg in "$@"; do
    case "$arg" in
        --quick) mode=quick ;;
        --full) mode=full ;;
        --json) json=1 ;;
        --dry-run) dry=1 ;;
        -h|--help)
            echo "Usage: elden_fluidity_bench.sh [--quick (10s) | --full (60s)] [--json] [--dry-run]"
            echo "Read-only. Requires Python 3.8+. Dry run uses synthetic inputs without device probes."
            exit 0 ;;
        *) echo "Unknown option; use --help" >&2; exit 2 ;;
    esac
done

# Use the toolkit runtime or third-party Python before touching macOS /usr/bin/python3.
# On macOS without Xcode/CLT, invoking /usr/bin/python3 pops up a GUI install dialog.
export LC_ALL=C

is_macos_python_stub() {
    case "$1" in
        /usr/bin/python|/usr/bin/python3) return 0 ;;
        *) return 1 ;;
    esac
}

macos_clt_python_ready() {
    local dev_dir=""
    dev_dir="$(xcode-select -p 2>/dev/null || true)"
    if [ -n "$dev_dir" ]; then
        [ -x "${dev_dir}/usr/bin/python3" ]
        return
    fi
    [ -x /Library/Developer/CommandLineTools/usr/bin/python3 ]
}

select_python() {
    local os_name cand resolved
    os_name="$(uname -s 2>/dev/null || true)"
    for cand in \
        /opt/elden/python/bin/python3 \
        "${HOME:-}/Library/Application Support/Elden/runtime/python/bin/python3" \
        /opt/homebrew/bin/python3 \
        /usr/local/bin/python3 \
        /Library/Frameworks/Python.framework/Versions/Current/bin/python3 \
        python3 \
        python; do
        resolved="$(command -v "$cand" 2>/dev/null || true)"
        [ -n "$resolved" ] && [ -x "$resolved" ] || continue
        if [ "$os_name" = "Darwin" ] && is_macos_python_stub "$resolved"; then
            macos_clt_python_ready || continue
        fi
        if "$resolved" -I -B -c 'import sys;sys.exit(sys.version_info < (3,8))' 2>/dev/null; then
            printf '%s\n' "$resolved"
            return 0
        fi
    done
    return 1
}

py="$(select_python || true)"
if [ -z "$py" ]; then
    echo "Python 3.8+ required (install Elden Toolkit runtime or Xcode Command Line Tools)" >&2
    exit 1
fi
exec "$py" -I -B - "$mode" "$json" "$dry" <<'PY'
import json
import math
import plistlib
import re
import struct
import subprocess
import sys
import time
import xml.parsers.expat

mode, as_json, dry = sys.argv[1], sys.argv[2] == "1", sys.argv[3] == "1"
duration = 10 if mode == "quick" else 60
if not dry and sys.platform != "darwin":
    sys.exit("Live sampling requires macOS; use --dry-run for synthetic data.")

def run(*args):
    try:
        return subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              timeout=4, check=False).stdout
    except (OSError, subprocess.TimeoutExpired):
        return b""

def text(*args):
    return run(*args).decode("utf-8", "replace")

def parse_properties(data):
    try:
        items = plistlib.loads(data)
    except (ValueError, TypeError, IndexError, KeyError, plistlib.InvalidFileException,
            xml.parsers.expat.ExpatError):
        return {}
    return items[0] if isinstance(items, list) and items and isinstance(items[0], dict) else {}

def properties(cls):
    return parse_properties(run("/usr/sbin/ioreg", "-a", "-r", "-c", cls, "-d", "1"))

def external_power(battery, power):
    connected = battery.get("ExternalConnected")
    if isinstance(connected, int):
        return int(bool(connected))
    # Either port proves AC; both must report offline to prove battery operation.
    ports = (power.get("ExternalOnline"), power.get("ShortPortOnline"))
    if any(isinstance(v, int) and v != 0 for v in ports):
        return 1
    return 0 if ports == (0, 0) else None

def panel_mode():
    # CGDisplayMode describes the compositor, not the transient DPU idle rate.
    from ctypes import CDLL, POINTER, byref, c_double, c_int32, c_size_t, c_uint32, c_void_p
    try:
        cg = CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
        cg.CGGetActiveDisplayList.argtypes = [c_uint32, POINTER(c_uint32), POINTER(c_uint32)]
        cg.CGGetActiveDisplayList.restype = c_int32
        for fn in (cg.CGDisplayIsBuiltin, cg.CGDisplayVendorNumber, cg.CGDisplayModelNumber):
            fn.argtypes = [c_uint32]
            fn.restype = c_uint32
        cg.CGDisplayCopyDisplayMode.argtypes = [c_uint32]
        cg.CGDisplayCopyDisplayMode.restype = c_void_p
        for fn in (cg.CGDisplayModeRelease, cg.CGDisplayModeGetRefreshRate,
                   cg.CGDisplayModeGetPixelWidth, cg.CGDisplayModeGetPixelHeight):
            fn.argtypes = [c_void_p]
        cg.CGDisplayModeRelease.restype = None
        cg.CGDisplayModeGetRefreshRate.restype = c_double
        cg.CGDisplayModeGetPixelWidth.restype = cg.CGDisplayModeGetPixelHeight.restype = c_size_t
        displays, count = (c_uint32 * 8)(), c_uint32()
        if cg.CGGetActiveDisplayList(8, displays, byref(count)) != 0:
            return None
        for display in displays[:count.value]:
            if not (cg.CGDisplayIsBuiltin(display) or
                    (cg.CGDisplayVendorNumber(display) == 0x610 and cg.CGDisplayModelNumber(display) == 0x8750)):
                continue
            ref = c_void_p(cg.CGDisplayCopyDisplayMode(display))
            if not ref:
                return None
            try:
                return {"hz": round(cg.CGDisplayModeGetRefreshRate(ref), 2) or None,
                        "pixel_width": cg.CGDisplayModeGetPixelWidth(ref),
                        "pixel_height": cg.CGDisplayModeGetPixelHeight(ref)}
            finally:
                cg.CGDisplayModeRelease(ref)
    except (OSError, AttributeError):
        return None

def profile():
    try:
        with open("/Users/Shared/elden-refresh.json", "rb") as f:
            p = json.load(f).get("power_profile")
        return p if p in ("eco", "balanced", "performance") else None
    except (OSError, ValueError, AttributeError):
        return None

# Never serialize raw sysctl lines, registry trees, process names or file contents.
controls = {
    "cpu0_cap_khz": "kern.erhai_cpu.cap0_khz", "cpu1_cap_khz": "kern.erhai_cpu.cap1_khz",
    "cpu_mode": "kern.erhai_cpu.mode",
    "interactive_floor_mode": "kern.erhai_cpu.interactive_floor_mode",
    "up_rate_limit_us": "kern.erhai_cpu.up_rate_limit_us",
    "down_rate_limit_us": "kern.erhai_cpu.down_rate_limit_us",
    "gpu_cap_mhz": "machdep.sm8750_gpu_max_mhz",
    "gpu_max_mhz": "machdep.sm8750_gpu_max_available_mhz", "gpu_boost": "machdep.sm8750_gpu_boost",
    "dpu_mode": "machdep.sm8750_dpu_mode", "wifi_ps": "machdep.sm8750_wifi_ps",
    "lpm": "machdep.sm8750_policy_lpm", "trace_on": "machdep.erhai_trace_gpu_on",
}
busy_key, recovery_key = "machdep.sm8750_gpu_busy", "machdep.sm8750_gpu_recovery"
gpu_counters = ("busy_us", "low_busy_us", "submits", "bursts", "low_submits",
                "recoveries", "jobs_failed", "failures", "watchdog")
dpu_counters = ("flips", "compressed-flips", "underruns", "late-latches", "latch-timeouts", "decode-errors")
processes = ("WindowServer", "elden-refreshd")
vm_keys = {"compressions": "Compressions", "decompressions": "Decompressions",
           "pageins": "Pageins", "pageouts": "Pageouts", "swapins": "Swapins", "swapouts": "Swapouts",
           "compressor_pages": "Pages occupied by compressor"}

def number(n):
    return n if type(n) is int and n >= 0 else None

def parse_system(raw, vm, ps):
    lines = dict(re.findall(r"^([\w.]+):[ \t]*(.*)$", raw, re.M))
    s = {name: int(lines[key]) if re.fullmatch(r"\d+", lines.get(key, "")) else None
         for name, key in controls.items()}
    busy, recovery = lines.get(busy_key, ""), lines.get(recovery_key, "")
    for key in gpu_counters + ("lost", "last_us", "max_us"):
        m = re.search(r"\b" + key + r"\s+(\d+)\b", busy + " " + recovery)
        s[key] = int(m[1]) if m else None
    s["residency"] = {int(k): int(v) for k, v in re.findall(
        r"(?:^|\s)(\d{1,4}):(\d+)(?=\s|$)", busy.partition("ms_at_mhz")[2])}
    swap = re.search(r"\bused\s*=\s*(\d+(?:\.\d+)?)\s*([KMGT])", lines.get("vm.swapusage", ""))
    s["swap_used_mib"] = round(float(swap[1]) * 1024 ** ("KMGT".index(swap[2])-1), 3) if swap else None
    size = re.search(r"page size of (\d+) bytes", vm)
    s["page_bytes"] = int(size[1]) if size else None
    for key, label in vm_keys.items():
        m = re.search("^" + label + r":\s+(\d+)", vm, re.M)
        s[key] = int(m[1]) if m else None
    for line in ps.splitlines():
        fields = line.split(None, 3)
        if len(fields) != 4:
            continue
        pid, cpu, rss, path = fields
        name = path.rsplit("/", 1)[-1]
        match = re.fullmatch(r"(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+(?:\.\d+)?)", cpu)
        if name in processes and pid.isdigit() and rss.isdigit() and match:
            days, hours, minutes, seconds = (float(x or 0) for x in match.groups())
            s[name] = (pid, days*86400 + hours*3600 + minutes*60 + seconds, int(rss))
    return s

def sample():
    raw = text("/usr/sbin/sysctl", *controls.values(), busy_key, recovery_key, "vm.swapusage")
    thermal = properties("Sm8750Thermal")
    dpu = properties("Sm8750Dpu")
    power = properties("ErhaiPower")
    battery = properties("AppleSmartBattery")
    s = parse_system(raw, text("/usr/bin/vm_stat"), text("/bin/ps", "-Aww", "-o", "pid=,time=,rss=,comm="))
    s["profile"] = profile()
    s["ws_panel"] = panel_mode()
    s["load_mw"] = number(battery.get("PowerTelemetryData", {}).get("SystemLoad"))
    s["pack_uv"] = number(power.get("PackVoltageUV"))
    s["battery_pct"] = number(battery.get("CurrentCapacity"))
    s["external"] = external_power(battery, power)
    for k in ("thermal-state", "hottest-cpu-deci-c", "gpu-temp-deci-c", "skin-mC", "xo-mC",
              "gpu-ceiling-khz", "cpu-input-boosts"):
        s[k] = number(thermal.get(k))
    for cpu in ("cpu0", "cpu1"):
        for field in ("demand-khz", "current-khz", "ceiling-khz", "level-changes"):
            k = cpu + "-" + field
            s[k] = number(thermal.get(k))
    for k in dpu_counters + ("mode-hz",):
        s[k] = number(dpu.get("sm8750-dpu-" + k))
    return s

# FrameTrace.h v2: only observe an already active ring. Retire carries no ring ID,
# so use unique exact fence endpoints only; omit batched predecessors and collisions.
def trace():
    data = run("/usr/sbin/sysctl", "-b", "machdep.erhai_trace_gpu")
    if len(data) < 48:
        return None
    magic, version, size, cap, on, num, den, _, count, now = struct.unpack_from("<8I2Q", data)
    if (magic, version, size, on) != (0x31525445, 2, 24, 1) or not cap or not den or len(data) != 48 + cap*24:
        return None
    return data, cap, num, den, count, now

def latency(start, end):
    if not start or not end or start[1:4] != end[1:4]:
        return None
    data, cap, num, den, count, now = end
    if not 0 < count - start[4] <= cap:
        return None
    submits, retires = {}, {}
    for i in range(start[4], count):
        t, kind, fence, _, _ = struct.unpack_from("<Q4I", data, 48 + i % cap * 24)
        if start[5] <= t <= now and kind in (1, 2):
            events = submits if kind == 1 else retires
            events[fence] = None if fence in events else t
    values = sorted((retires[f] - t)*num/den/1000 for f, t in submits.items()
                    if t and retires.get(f) and retires[f] >= t)
    if not values:
        return None
    return {"matched": len(values), "p50": round(values[(len(values)-1)//2], 2),
            "p95": round(values[math.ceil(len(values)*.95)-1], 2)}

def check_fixtures():
    short_only = {"ExternalOnline": 0, "ShortPortOnline": 1}
    xml = plistlib.dumps([short_only])
    assert external_power({}, parse_properties(xml)) == 1
    assert external_power({"ExternalConnected": False}, short_only) == 0
    assert external_power({"ExternalConnected": True}, {}) == 1
    assert external_power({}, {"ExternalOnline": 1}) == 1
    assert external_power({}, {"ExternalOnline": 0, "ShortPortOnline": 0}) == 0
    assert external_power({}, {"ExternalOnline": 0}) is None
    assert external_power({}, {}) is None
    for bad in (xml[:-12], xml.replace(b"ShortPortOnline", b"Short\x01PortOnline"),
                plistlib.dumps([]), plistlib.dumps(short_only), plistlib.dumps([123])):
        assert parse_properties(bad) == {}

def fixture(i):
    s = parse_system("""kern.erhai_cpu.cap0_khz: 2400000
kern.erhai_cpu.cap1_khz: 2649600
machdep.sm8750_gpu_max_mhz: 734
machdep.sm8750_gpu_max_available_mhz: 1100
machdep.sm8750_gpu_boost: 0
machdep.sm8750_dpu_mode: 0
machdep.sm8750_wifi_ps: 0
machdep.sm8750_gpu_busy: busy_us %d low_busy_us 55 submits %d bursts 2 low_submits 1 ms_at_mhz 0:%d 660:50 734:%d
machdep.sm8750_gpu_recovery: lost 0 recoveries 0 jobs_failed 0 failures 0 watchdog 0 last_us 0 max_us 0
vm.swapusage: total = 512.00M used = 12.50M free = 499.50M""" % (1000+i*400000, 10+i*120, i*800, i*1200),
        "Mach Virtual Memory Statistics: (page size of 16384 bytes)\nPages occupied by compressor: 100.\nSwapouts: 0.",
        " 123 0:%02d.00 51200 /System/WindowServer\n 456 0:00.12 8192 elden-refreshd" % i)
    s["external"] = external_power({}, {"ExternalOnline": 0, "ShortPortOnline": 1})
    s.update({"profile": "eco", "cpu0-level-changes": 100+i*20, "cpu1-level-changes": 50+i*4,
              "cpu0-demand-khz": 2400000, "cpu0-ceiling-khz": 2400000, "cpu-input-boosts": i*80,
              "ws_panel": {"hz": 120, "pixel_width": 1524, "pixel_height": 2434},
              "flips": i*200, "compressed-flips": i*200, "underruns": 0, "mode-hz": 120, "load_mw": 4000+i, "hottest-cpu-deci-c": 297})
    return s

if dry:
    check_fixtures()

rows = []
start_trace = end_trace = None
for i in range(duration//2+1):
    if dry:
        rows.append(fixture(i))
        elapsed = i*2
    else:
        if i:
            time.sleep(max(0, t0 + i*2 - time.monotonic()))
        before = time.monotonic()
        rows.append(sample())
        stamp = (before + time.monotonic()) / 2
        if not i:
            t0 = stamp
            if rows[0]["trace_on"] == 1:
                start_trace = trace()
        elapsed = stamp - t0
if start_trace:
    end_trace = trace()

first, last = rows[0], rows[-1]
def delta(key, series=rows):
    values = [s.get(key) for s in series]
    if None in values or any(x > y for x, y in zip(values, values[1:])):
        return None
    return values[-1] - values[0]

def stats(key, scale=1):
    vals = [s[key]/scale for s in rows if s.get(key) is not None]
    if not vals:
        return None
    return {"n": len(vals), "mean": round(sum(vals)/len(vals), 3), "max": round(max(vals), 3)}

def endpoints(key):
    return [first.get(key), last.get(key)]

report = {"mode": mode, "synthetic": dry, "elapsed_s": round(elapsed, 3), "samples": len(rows)}
settings = ("profile", "ws_panel", "battery_pct", "external", *controls)
report["start_end"] = {k: endpoints(k) for k in settings}
report["changed_during_run"] = [k for k in settings if any(s.get(k) != first.get(k) for s in rows)]
report["cpu_input_boosts"] = delta("cpu-input-boosts")
for cpu in ("cpu0", "cpu1"):
    changes = delta(cpu + "-level-changes")
    demand, cap = cpu + "-demand-khz", cpu + "-ceiling-khz"
    valid = [s for s in rows if s.get(demand) is not None and s.get(cap)]
    report[cpu] = {"opp_changes": changes, "changes_per_s": round(changes/elapsed, 3) if changes is not None else None,
                   "current_khz": stats(cpu + "-current-khz"), "ceiling_khz": endpoints(cap),
                   "demand_khz": stats(demand), "at_ceiling_samples": sum(s[demand] >= s[cap] for s in valid) if valid else None,
                   "valid_samples": len(valid)}
gpu = {key: delta(key) for key in gpu_counters}
gpu["busy_us_per_submit"] = round(gpu["busy_us"]/gpu["submits"], 2) if gpu["submits"] and gpu["busy_us"] is not None else None
gpu["submit_to_retire_us"] = latency(start_trace, end_trace)
gpu["recovery_last_us"] = last["last_us"]
gpu["recovery_max_us_since_boot"] = last["max_us"]
gpu["lost"] = last["lost"]
gpu["thermal_ceiling_khz"] = endpoints("gpu-ceiling-khz")
levels = [s["residency"] for s in rows]
gpu["residency_ms_by_mhz"] = {k: delta(k, levels) for k in sorted(set().union(*levels))} or None
report["gpu"] = gpu
report["dpu"] = {key: delta(key) for key in dpu_counters}
report["dpu"]["sampled_hz"] = sorted({s["mode-hz"] for s in rows if s.get("mode-hz")}) or None
for name in processes:
    a, b = first.get(name), last.get(name)
    cpu_pct = round((b[1]-a[1])*100/elapsed, 2) if a and b and a[0] == b[0] and b[1] >= a[1] else None
    report[name] = {"cpu_pct_one_core": cpu_pct, "rss_kib": [p[2] if p else None for p in (a, b)]}
report["vm"] = {k: delta(k) for k in vm_keys if k != "compressor_pages"}
report["vm"].update(page_bytes=last["page_bytes"], compressor_pages=endpoints("compressor_pages"),
                    swap_used_mib=endpoints("swap_used_mib"))
report["power"] = {"system_load_mw": stats("load_mw"), "pack_uv": endpoints("pack_uv"),
                   "cpu_c": stats("hottest-cpu-deci-c", 10), "gpu_c": stats("gpu-temp-deci-c", 10),
                   "skin_c": stats("skin-mC", 1000), "xo_c": stats("xo-mC", 1000),
                   "thermal_state": stats("thermal-state")}
if as_json:
    print(json.dumps(report, sort_keys=True, allow_nan=False))
else:
    print("TB322FC | %s | %.2f s | %s" % (mode, elapsed, "SYNTHETIC" if dry else "LIVE"))
    for k, value in report.items():
        if k not in ("mode", "elapsed_s", "synthetic"):
            print(k + ": " + json.dumps(value, sort_keys=True))
    print("null = unavailable/reset. GPU 0 MHz = sleep. Busy time per submit is not latency.")
PY
