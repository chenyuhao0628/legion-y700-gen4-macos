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
    let normal = p == .eco ? ClockLimits(2400000,2649600,734) : p.limits(0)
    assert(run(sample(),0)==normal)
    assert(run(sample(w.chip),1)==p.limits(1))
    assert(run(sample(50,h.skin),2)==p.limits(2))
    assert(run(sample(),4)==p.limits(2))
    assert(run(sample(),13)==p.limits(2))
    assert(run(sample(50,h.skin-1),14)==p.limits(2))
    assert(run(sample(),15)==p.limits(2))
    assert(run(sample(),25)==p.limits(1))
    assert(run(sample(),26)==p.limits(1))
    assert(run(sample(),36)==normal)
    assert(run(sample(50,36,h.chip),37)==p.limits(2))
    assert(run(sample(50,36,50,2),38)==PowerPreset.eco.limits(2))
    assert(run(ThermalReading(),39)==PowerPreset.eco.limits(2))
    assert(run(sample(50,.nan),40)==PowerPreset.eco.limits(2))
    var lp=PowerCurve()
    assert(lp.evaluate(p,sample(),low:true,now:41).0==PowerPreset.eco.limits(0))
    print(p, "PASS thresholds, cooldown, GPU, pressure, sensor loss, low power")
}
do {
    let cold = sample(29.7,30,28.9)
    let saver = ClockLimits(2227200,2649600,660)
    let interactive = ClockLimits(2400000,2649600,734)
    var c = PowerCurve()
    var caps = Dictionary(uniqueKeysWithValues: zip(ClockLimits.sysctlKeys, [saver.cpu0,saver.cpu1,saver.gpu]))
    var writes = 0
    for i in 0...10 {
        let limits = c.evaluate(.eco,cold,low:false,now:Double(i*2),displayOn:true).0
        assert(limits == interactive)
        assert(limits.apply(read: { caps[$0] }, write: { key, value in
            caps[key] = value
            writes += 1
            return true
        }))
        assert(writes == 2)
    }
    assert(c.evaluate(.eco,cold,low:false,now:22,displayOn:false).0 == saver)
    assert(c.evaluate(.eco,cold,low:true,now:24).0 == saver)
    assert(c.evaluate(.eco,cold,low:false,now:26).0 == interactive)
    assert(c.evaluate(.eco,sample(64),low:false,now:28).0 == ClockLimits(1996800,2246400,525))
    assert(c.evaluate(.eco,cold,low:false,now:30).0 == PowerPreset.eco.limits(1))
    assert(c.evaluate(.eco,cold,low:false,now:40).0 == interactive)
    assert(c.evaluate(.balanced,cold,low:false,now:42).0 == ClockLimits(3072000,3801600,967))
    assert(lowPowerMode(hint:true, read:{ _ in fatalError() }))
    assert(lowPowerMode(hint:false, read:{ name in
        assert(name == "machdep.sm8750_policy_lpm")
        return 1
    }))
    assert(!lowPowerMode(hint:false, read:{ _ in 0 }))
    print("PASS input floors, sustained no-op, display transitions and LPM")
}
func recoverySample() -> ThermalReading {
    var r=sample(54,43.8,51)
    r.xoC=42
    r.rawState=0
    return r
}
let good=recoverySample()
for fault in 0...9 {
    var curve=PowerCurve()
    func step(_ r:ThermalReading,_ t:Double) -> Int {
        _=curve.evaluate(.performance,r,low:false,now:t)
        return curve.stage
    }
    assert(step(sample(77),0)==1)
    assert(step(good,2)==1 && step(good,4)==1)
    var next=good
    var now=6.0
    switch fault {
    case 0: next.rawState=nil
    case 1: next.rawState=1
    case 2: next.thermalState=1
    case 3: next.skinC=44.1
    case 4: next.cpuC=65
    case 5: next.gpuC=65
    case 6: next.xoC=0
    case 7: next.xoC=43.1
    case 8: now=24
    default: now=5
    }
    assert(step(next,now)==1)
    assert(step(good,now+2)==1)
    assert(step(good,now+4)==(fault<8 ? 1 : 0))
    assert(step(good,now+6)==0)
    assert(step(sample(52,45),now+7)==1)
    assert(step(sample(52,48),now+8)==2)
    for i in 5...9 { assert(step(good,now+Double(i*2))==2) }
    assert(step(good,now+20)==1)
}
for p in [PowerPreset.balanced,.eco,.performance] {
    var c=PowerCurve()
    var s=good
    s.skinC=p.thresholds[0].skin-1
    _=c.evaluate(p,sample(p.thresholds[0].chip),low:false,now:0)
    for i in 1...3 { _=c.evaluate(p,s,low:false,now:Double(2*i)) }
    assert(c.stage==(p == .performance ? 0 : 1))
    assert(c.evaluate(p,s,low:true,now:8).0==PowerPreset.eco.limits(1))
}
print("PASS performance recovery, raw pressure, sensor checks, sample gaps and unchanged hot recovery")
// Clear a prior preset once. Repeated warm/hot checks must not write
// any caps, even while the status label is waiting for its cooldown.
do {
    let keys = ["kern.erhai_cpu.cap0_khz","kern.erhai_cpu.cap1_khz","machdep.sm8750_gpu_max_mhz"]
    var caps = Dictionary(uniqueKeysWithValues: zip(keys,[Int32(3072000),3801600,967]))
    var writes = 0
    var c = PowerCurve()
    let free = ClockLimits(0,0,0)
    for (i,s) in [sample(),sample(76),sample(82),sample(50,48),
                  sample(50,37,88),sample(85,46,60,1),sample()].enumerated() {
        let limits = c.evaluate(.performance,s,low:false,now:Double(i*3)).0
        assert(limits == free)
        assert(limits.apply(read:{caps[$0]},write:{ key,value in
            assert(value == 0)
            caps[key] = value
            writes += 1
            return true
        }))
        assert(writes == 3 && caps.values.allSatisfy { $0 == 0 })
    }
    for state in [2,3] {
        assert(c.evaluate(.performance,sample(85,46,60,state),low:false,now:21).0 == PowerPreset.eco.limits(2))
    }
    assert(c.evaluate(.performance,ThermalReading(),low:false,now:24).0 == PowerPreset.eco.limits(2))
    assert(c.evaluate(.performance,sample(),low:false,now:27).0 == free)
    assert(c.evaluate(.performance,sample(76),low:true,now:30).0 == PowerPreset.eco.limits(2))
    assert(c.evaluate(.balanced,sample(72),low:false,now:33).0 == ClockLimits(2745600,3283200,832))
    assert(c.evaluate(.performance,sample(76),low:false,now:36).0 == free)
    print("PASS performance releases stale caps once, no thermal-band writes, safety overrides preserved")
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
// Daemon exit must restore CPU caps and any captured initial GPU cap.
var exitValues = values
ClockLimits.restoreOnExit(initialCaps: oldValues, read: { exitValues[$0] }, write: { exitValues[$0] = $1; return true })
assert(exitValues == oldValues)
print("PASS simulated write rollback, no-op, absent knobs, config migration, exit restore")
TEST
swiftc "$tmp/main.swift" -o "$tmp/profiles"
"$tmp/profiles"
