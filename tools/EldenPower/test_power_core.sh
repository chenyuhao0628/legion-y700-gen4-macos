#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Host-side unit tests for PowerCore: OPP snapping, display roundtrip, presets, tolerant decode.
# Does not touch sysctl or any root service.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

SDK="${ELDEN_SDK:-}"
if [ -z "$SDK" ]; then
  for cand in /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk \
              /Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk; do
    if [ -d "$cand" ]; then SDK="$cand"; break; fi
  done
fi
SDK_FLAGS=()
if [ -n "$SDK" ]; then SDK_FLAGS=(-sdk "$SDK"); fi

export CLANG_MODULE_CACHE_PATH="$TMP/cache"
export SWIFT_MODULE_CACHE_PATH="$TMP/cache"
export TMPDIR="$TMP"
mkdir -p "$TMP/cache"

cat > "$TMP/main.swift" <<'SWIFT'
import Foundation

func check(_ cond: Bool, _ msg: String) {
    if !cond { fputs("FAIL: \(msg)\n", stderr); exit(1) }
}

// OPP snapping and display mapping
check(PowerLimits.snapCPU0(0) == 0, "cpu0 0 stays 0")
check(PowerLimits.snapCPU0(3532800) == 0, "cpu0 top maps to 0 (firmware max)")
check(PowerLimits.snapCPU0(2500000) == 2400000, "cpu0 snaps down to OPP")
check(PowerLimits.snapCPU0(300000) == 384000, "cpu0 below min clamps to min")
check(PowerLimits.snapCPU1(4000000) == 3801600, "cpu1 snaps down")
check(PowerLimits.snapCPU1(4320000) == 0, "cpu1 top maps to 0")
check(PowerLimits.snapGPU(1000) == 967, "gpu snaps down")
check(PowerLimits.snapGPU(1100) == 0, "gpu top maps to 0 (no ceiling)")
check(PowerLimits.snapGPU(1200) == 0, "gpu above top maps to 0")
check(PowerLimits.snapGPU(100) == 160, "gpu below min clamps to 160")

for (i, o) in PowerLimits.cpu0Opps.enumerated() {
    let v = PowerLimits.value(forDisplayIndex: i, opps: PowerLimits.cpu0Opps)
    check(PowerLimits.displayIndex(for: v, opps: PowerLimits.cpu0Opps) == i, "cpu0 roundtrip idx \(i) (\(o))")
}
for (i, o) in PowerLimits.gpuOpps.enumerated() {
    let v = PowerLimits.value(forDisplayIndex: i, opps: PowerLimits.gpuOpps)
    check(PowerLimits.displayIndex(for: v, opps: PowerLimits.gpuOpps) == i, "gpu roundtrip idx \(i) (\(o))")
}

// Presets and matching
var c = PowerConfig()
check(c.matchedPreset == .balanced, "default matches balanced")
c.applyPreset(.eco)
check(c.matchedPreset == .eco && c.cpu0_max_khz == 1996800 && c.gpu_max_mhz == 525, "eco preset applied")
c.applyPreset(.aggressive)
check(c.matchedPreset == .aggressive && c.cpu0_max_khz == 0 && c.gpu_max_mhz == 0 && c.all_clusters, "aggressive preset applied")
check(c.down_rate_limit_us == 20000 && c.thermal_smooth == false, "aggressive boost fields")
c.cpu0_max_khz = 2745600
check(c.matchedPreset == .custom, "edited config becomes custom")
c.applyPreset(.custom)
check(c.cpu0_max_khz == 2745600, "custom preset is a no-op")
// Preset must keep master switches and optional GPU knobs
c.enabled = false; c.takeover = false; c.gpu_busy_target = 600
c.applyPreset(.balanced)
check(c.enabled == false && c.takeover == false && c.gpu_busy_target == 600, "preset preserves master switches and optional knobs")

// Config decode tolerates missing fields
let partial = #"{"cpu0_max_khz":2400000,"enabled":false}"#
let decoded = try! JSONDecoder().decode(PowerConfig.self, from: Data(partial.utf8))
check(decoded.cpu0_max_khz == 2400000 && decoded.enabled == false, "partial config decodes")
check(decoded.cpu1_max_khz == PowerConfig().cpu1_max_khz, "missing fields use defaults")
let empty = try! JSONDecoder().decode(PowerConfig.self, from: Data("{}".utf8))
check(empty == PowerConfig(), "empty JSON equals default config")

// Round-trip
let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
let round = try! JSONDecoder().decode(PowerConfig.self, from: try! enc.encode(c))
check(round == c, "config roundtrip")

// State decode tolerates missing fields
let st = try! JSONDecoder().decode(PowerState.self, from: Data(#"{"running":true,"cpu0_current_khz":1996800}"#.utf8))
check(st.running && st.cpu0_current_khz == 1996800 && st.cpu1_current_khz == 0, "partial state decodes")
print("PASS PowerCore: OPP snapping, display roundtrip, presets, tolerant decode, roundtrip")

SWIFT

swiftc -swift-version 5 "${SDK_FLAGS[@]}" "$DIR/PowerCore.swift" "$TMP/main.swift" -o "$TMP/test_core"
"$TMP/test_core"
