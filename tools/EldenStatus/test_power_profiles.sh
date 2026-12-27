#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Exercise the policy and simulated hardware only. Never start the daemon.
set -eu
cd "$(dirname "$0")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
grep -q '^// MARK: - Main Loop$' elden-refreshd.swift
sed '/^\/\/ MARK: - Main Loop$/,$d' elden-refreshd.swift > "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'TEST'
func sample(_ cpu:Double=55, _ skin:Double=36, _ gpu:Double=50, _ state:Int=0) -> ThermalReading {
    var r=ThermalReading()
    r.cpuC=cpu; r.gpuC=gpu; r.skinC=skin; r.validState=true; r.thermalState=state
    return r
}
for p in [PowerPreset.eco,.balanced,.performance] {
    var c=PowerCurve()
    func run(_ s:ThermalReading,_ t:Double) -> ClockLimits { c.evaluate(p,s,low:false,now:t).0 }
    let w=p.thresholds[0], h=p.thresholds[1]
    assert(run(sample(),0)==p.limits(0))
    assert(run(sample(w.chip),1)==p.limits(1))
    assert(run(sample(50,h.skin),2)==p.limits(2))
    assert(run(sample(),4)==p.limits(2))
    assert(run(sample(),13)==p.limits(2))
    assert(run(sample(50,h.skin-1),14)==p.limits(2))
    assert(run(sample(),15)==p.limits(2))
    assert(run(sample(),25)==p.limits(1))
    assert(run(sample(),26)==p.limits(1))
    assert(run(sample(),36)==p.limits(0))
    assert(run(sample(50,36,h.chip),37)==p.limits(2))
    assert(run(sample(50,36,50,2),38)==PowerPreset.eco.limits(2))
    assert(run(ThermalReading(),39)==PowerPreset.eco.limits(2))
    assert(run(sample(50,.nan),40)==PowerPreset.eco.limits(2))
    var lp=PowerCurve()
    assert(lp.evaluate(p,sample(),low:true,now:41).0==PowerPreset.eco.limits(0))
    print(p, "PASS thresholds, cooldown, GPU, pressure, sensor loss, low power")
}
let k = ["kern.erhai_cpu.cap0_khz","kern.erhai_cpu.cap1_khz","machdep.sm8750_gpu_max_mhz"]
let oldValues = Dictionary(uniqueKeysWithValues:k.map{($0,Int32(0))})
var values=oldValues
let testLimits=PowerPreset.balanced.limits(0)
assert(!testLimits.apply(read:{values[$0]},write:{ name, value in
    if name == k[2] { return false }
    values[name] = value
    return true
}))
assert(values==oldValues)
assert(testLimits.apply(read:{values[$0]},write:{values[$0]=$1;return true}))
assert(testLimits.apply(read:{values[$0]},write:{_,_ in fatalError()}))
assert(!testLimits.apply(read:{_ in nil},write:{_,_ in fatalError()}))
for text in ["{}",#"{"power_profile":"custom"}"#] {
    let cfg = try! JSONDecoder().decode(RefreshConfig.self,from:Data(text.utf8))
    assert(cfg.power_profile=="balanced")
}
print("PASS simulated write rollback, no-op, absent knobs, config migration")
TEST
swiftc "$tmp/main.swift" -o "$tmp/profiles"
"$tmp/profiles"
