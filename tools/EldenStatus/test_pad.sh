#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed '/^final class PadDriver/,$d' EldenPad.swift > "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'TESTS'
// Initial grant, denial after an update, and revocation while running.
assert(padCanPostEvents(requestIfNeeded:true, check:{true}, request:{fatalError()}))
assert(padCanPostEvents(requestIfNeeded:true, check:{false}, request:{true}))
assert(!padCanPostEvents(requestIfNeeded:true, check:{false}, request:{false}))
assert(!padCanPostEvents(requestIfNeeded:false, check:{false}, request:{fatalError()}))
assert(padCanPostEvents(requestIfNeeded:false, check:{true}, request:{fatalError()}))
print("pad permission checks passed")
var g=PadGesture()
func go(_ x:Int,_ count:Int,_ t:Double) -> [PadGesture.Output] {
    g.frame(CGPoint(x:x,y:10),ids:(1<<count)-1,now:t)
}
assert(go(2,1,0)==[])
assert(go(2,0,0.12)==[.button(true,1),.button(false,1)])
assert(go(2,1,0.28)==[.button(true,2)])
assert(go(30,1,0.35).count==1)
assert(go(30,0,0.5)==[.button(false,2)])
assert(go(30,2,1)==[])
assert(go(30,0,1.1)==[.secondary])
assert(go(20,2,2)==[])
assert(go(40,2,2.2).count==1)
assert(go(40,0,2.3)==[])
assert(go(20,3,3)==[])
assert(go(140,3,3.2)==[.swipe(123)])
assert(go(150,0,3.4)==[])
for r in [0,90,180,270] {
    let p=PadGesture.contact(0.25,0.75,r)
    assert(PadGesture.contact(p.x,p.y,360-r)==CGPoint(x:0.25,y:0.75))
}
// Rotation while a finger is down must suppress contacts until all fingers lift (no stray click).
assert(go(10,1,4.0)==[])
g.cancelActive()
g.cancelActive() // More than one display notification can arrive before lift.
assert(go(10,1,4.05)==[])
assert(go(10,0,4.10)==[])
assert(go(10,1,4.20)==[])
assert(go(10,0,4.30)==[.button(true,1),.button(false,1)])
// Multi-display pointer clamping must allow entering secondary displays.
let displays = [CGRect(x:0,y:0,width:1000,height:600), CGRect(x:1000,y:0,width:1920,height:1080)]
assert(PadGesture.clampPointer(CGPoint(x:1500,y:500), displays: displays) == CGPoint(x:1500,y:500))
assert(PadGesture.clampPointer(CGPoint(x:3200,y:500), displays: displays) == CGPoint(x:2919,y:500))
// System Settings trackpad & scroll speed curve (iDroid #4665 adaptation).
assert(abs(PadSpeedCurve.pointerMultiplier(for: nil) - 1.0) < 0.001)
assert(abs(PadSpeedCurve.pointerMultiplier(for: .nan) - 1.0) < 0.001)
assert(abs(PadSpeedCurve.pointerMultiplier(for: PadSpeedCurve.defaultPointerScaling) - 1.0) < 0.001)
assert(abs(PadSpeedCurve.pointerMultiplier(for: 0.0) - 0.55) < 0.001)
assert(abs(PadSpeedCurve.pointerMultiplier(for: 3.0) - 2.0) < 0.001)
assert(PadSpeedCurve.pointerMultiplier(for: 2.0) > PadSpeedCurve.pointerMultiplier(for: 1.0))
assert(abs(PadSpeedCurve.scrollMultiplier(for: nil) - 1.0) < 0.001)
assert(abs(PadSpeedCurve.scrollMultiplier(for: PadSpeedCurve.defaultScrollScaling) - 1.0) < 0.001)
assert(abs(PadSpeedCurve.scrollMultiplier(for: 0.0) - 0.55) < 0.001)
assert(abs(PadSpeedCurve.scrollMultiplier(for: 1.0) - 1.85) < 0.001)
// Pointer & scroll scaling multipliers scale emitted gesture deltas proportionally.
var gFast = PadGesture()
_ = gFast.frame(CGPoint(x: 0, y: 0), ids: 1, now: 10.0, pointerScale: 2.0)
let fastMove = gFast.frame(CGPoint(x: 10, y: 0), ids: 1, now: 10.1, pointerScale: 2.0)
var gNorm = PadGesture()
_ = gNorm.frame(CGPoint(x: 0, y: 0), ids: 1, now: 10.0, pointerScale: 1.0)
let normMove = gNorm.frame(CGPoint(x: 10, y: 0), ids: 1, now: 10.1, pointerScale: 1.0)
if case let (.move(fastPt), .move(normPt)) = (fastMove.first, normMove.first) {
    assert(abs(fastPt.x - normPt.x * 2.0) < 0.01)
} else {
    assertionFailure("expected move events")
}
var gsFast = PadGesture()
_ = gsFast.frame(CGPoint(x: 0, y: 0), ids: 3, now: 11.0, scrollScale: 1.5)
let fastScroll = gsFast.frame(CGPoint(x: 0, y: 12), ids: 3, now: 11.1, scrollScale: 1.5)
var gsNorm = PadGesture()
_ = gsNorm.frame(CGPoint(x: 0, y: 0), ids: 3, now: 11.0, scrollScale: 1.0)
let normScroll = gsNorm.frame(CGPoint(x: 0, y: 12), ids: 3, now: 11.1, scrollScale: 1.0)
if case let (.scroll(fs), .scroll(ns)) = (fastScroll.first, normScroll.first) {
    assert(abs(fs.y - ns.y * 1.5) < 0.01)
} else {
    assertionFailure("expected scroll events")
}
print("gestures and speed scaling passed")
// External display resolution: direct UUID match (awake/asleep), WindowServer
// DisplayUUIDMappings_v3 remap fallback (EDID vendor/model/serial across all
// online non-builtin displays including asleep ones, order-independent same-model
// disambiguation, no blind sole-external fallback), and all-zero disconnected guard.
if let edid = padExternalUUIDIdentity("10ACA1D0-3055-4842-0707-E60002580154") {
    assert(edid == PadExternalEDID(vendor: 0x10AC, model: 0xA1D0, serial: 0x30554842))
} else {
    assertionFailure("expected vendor/model/serial")
}
if let zeroSerial = padExternalUUIDIdentity("10ACA1D0-0000-0000-0707-E60002580154") {
    assert(zeroSerial == PadExternalEDID(vendor: 0x10AC, model: 0xA1D0, serial: 0))
} else {
    assertionFailure("expected vendor/model with zero serial")
}
assert(padExternalUUIDIdentity("00000000-0000-0000-0000-000000000000") == nil)
assert(padExternalUUIDIdentity("not-a-uuid") == nil)
assert(padExternalUUIDIdentity("+10ACA1D-3055-4842-0707-E60002580154") == nil)

let dellUUID = "10ACA1D0-3055-4842-0707-E60002580154"
let dellZeroSerialUUID = "10ACA1D0-0000-0000-0707-E60002580154"
let builtIn = PadDisplayCandidate(id: 1, isBuiltin: true, isOnline: true, isAsleep: false, vendor: 0x0610, model: 0x8750, serial: 0)
let dellExt = PadDisplayCandidate(id: 2, isBuiltin: false, isOnline: true, isAsleep: false, vendor: 0x10AC, model: 0xA1D0, serial: 0x30554842)
let virtExt = PadDisplayCandidate(id: 3, isBuiltin: false, isOnline: true, isAsleep: false, vendor: 0xFFFF, model: 0x0001, serial: 0)
let asleepExt = PadDisplayCandidate(id: 4, isBuiltin: false, isOnline: true, isAsleep: true, vendor: 0x10AC, model: 0xA1D0, serial: 0x30554842)
let dellOtherSerial = PadDisplayCandidate(id: 5, isBuiltin: false, isOnline: true, isAsleep: false, vendor: 0x10AC, model: 0xA1D0, serial: 0x11223344)
let dellDupSerial = PadDisplayCandidate(id: 6, isBuiltin: false, isOnline: true, isAsleep: false, vendor: 0x10AC, model: 0xA1D0, serial: 0x30554842)
let dellNoSerialA = PadDisplayCandidate(id: 7, isBuiltin: false, isOnline: true, isAsleep: false, vendor: 0x10AC, model: 0xA1D0, serial: 0)
let dellNoSerialB = PadDisplayCandidate(id: 8, isBuiltin: false, isOnline: true, isAsleep: false, vendor: 0x10AC, model: 0xA1D0, serial: 0)

// Disconnected physical DP (all-zero IOMFBUUID) must never match a virtual display.
assert(padResolveExternalDisplay(
    iomfbUUID: "00000000-0000-0000-0000-000000000000",
    directLookup: { _ in .awake(3) },
    candidates: { [builtIn, virtExt] }
) == nil)
// Direct CGDisplayGetDisplayIDFromUUID hit takes precedence when awake.
assert(padResolveExternalDisplay(
    iomfbUUID: dellUUID,
    directLookup: { _ in .awake(2) },
    candidates: { fatalError("should not enumerate when direct lookup succeeds") }
) == 2)
// Direct CGDisplayGetDisplayIDFromUUID asleep hit returns nil without falling through.
assert(padResolveExternalDisplay(
    iomfbUUID: dellUUID,
    directLookup: { _ in .asleep },
    candidates: { fatalError("should not fall through when direct lookup found asleep display") }
) == nil)
// Remapped UUID matches physical DP by EDID even with a virtual display online.
assert(padResolveExternalDisplay(
    iomfbUUID: dellUUID,
    directLookup: { _ in .miss },
    candidates: { [builtIn, virtExt, dellExt] }
) == 2)
// Asleep physical DP must return nil and never fall through to an awake virtual display.
assert(padResolveExternalDisplay(
    iomfbUUID: dellUUID,
    directLookup: { _ in .miss },
    candidates: { [builtIn, asleepExt] }
) == nil)
assert(padResolveExternalDisplay(
    iomfbUUID: dellUUID,
    directLookup: { _ in .miss },
    candidates: { [builtIn, asleepExt, virtExt] }
) == nil)
assert(padResolveExternalDisplay(
    iomfbUUID: dellUUID,
    directLookup: { _ in .miss },
    candidates: { [builtIn, virtExt, asleepExt] }
) == nil)
// Never blindly fall back to an unrelated sole external (e.g. a virtual display).
assert(padResolveExternalDisplay(
    iomfbUUID: dellUUID,
    directLookup: { _ in .miss },
    candidates: { [builtIn, virtExt] }
) == nil)
assert(padResolveExternalDisplay(
    iomfbUUID: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE",
    directLookup: { _ in .miss },
    candidates: { [builtIn, virtExt] }
) == nil)
// Same-model monitors with distinct serials disambiguate regardless of enumeration order.
assert(padResolveExternalDisplay(
    iomfbUUID: dellUUID,
    directLookup: { _ in .miss },
    candidates: { [builtIn, dellExt, dellOtherSerial] }
) == 2)
assert(padResolveExternalDisplay(
    iomfbUUID: dellUUID,
    directLookup: { _ in .miss },
    candidates: { [builtIn, dellOtherSerial, dellExt] }
) == 2)
// Asleep serial-matched monitor must return nil even when another same-model monitor is awake.
assert(padResolveExternalDisplay(
    iomfbUUID: dellUUID,
    directLookup: { _ in .miss },
    candidates: { [builtIn, asleepExt, dellOtherSerial] }
) == nil)
assert(padResolveExternalDisplay(
    iomfbUUID: dellUUID,
    directLookup: { _ in .miss },
    candidates: { [builtIn, dellOtherSerial, asleepExt] }
) == nil)
// Same-model monitors without a unique serial match remain ambiguous and return nil in any order.
assert(padResolveExternalDisplay(
    iomfbUUID: dellZeroSerialUUID,
    directLookup: { _ in .miss },
    candidates: { [builtIn, dellNoSerialA, dellNoSerialB] }
) == nil)
assert(padResolveExternalDisplay(
    iomfbUUID: dellZeroSerialUUID,
    directLookup: { _ in .miss },
    candidates: { [builtIn, dellNoSerialB, dellNoSerialA] }
) == nil)
assert(padResolveExternalDisplay(
    iomfbUUID: dellUUID,
    directLookup: { _ in .miss },
    candidates: { [builtIn, dellExt, dellDupSerial] }
) == nil)
assert(padResolveExternalDisplay(
    iomfbUUID: dellUUID,
    directLookup: { _ in .miss },
    candidates: { [builtIn, dellNoSerialA, dellNoSerialB] }
) == nil)
// Single same-model candidate with conflicting non-zero serial is rejected; zero serial still matches.
assert(padResolveExternalDisplay(
    iomfbUUID: dellUUID,
    directLookup: { _ in .miss },
    candidates: { [builtIn, dellOtherSerial] }
) == nil)
assert(padResolveExternalDisplay(
    iomfbUUID: dellUUID,
    directLookup: { _ in .miss },
    candidates: { [builtIn, dellNoSerialA] }
) == 7)
// Explicit ProductAttributes EDID identity works even with a synthetic IOMFBUUID.
assert(padResolveExternalDisplay(
    iomfbUUID: "4E474F50-4449-5350-0000-000000009999",
    edid: PadExternalEDID(vendor: 0x10AC, model: 0xA1D0, serial: 0x30554842),
    directLookup: { _ in .miss },
    candidates: { [builtIn, virtExt, dellExt] }
) == 2)
print("external display resolution checks passed")
TESTS
swiftc "$tmp/main.swift" -o "$tmp/test"
"$tmp/test"
