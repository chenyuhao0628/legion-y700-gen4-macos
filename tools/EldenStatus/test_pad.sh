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

// Host liveness checks: hosted worker tracks initialPpid (preventing reparented orphan leaks),
// detached NSWorkspace launch accepts both unified EldenCenter and legacy EldenStatus.
assert(padHostIsAlive(initialPpid: 4321, currentPpid: 4321, hasRunningHostBundle: { _ in fatalError("hosted worker must not query bundle ids") }))
assert(!padHostIsAlive(initialPpid: 4321, currentPpid: 1, hasRunningHostBundle: { _ in true }))
assert(!padHostIsAlive(initialPpid: 4321, currentPpid: 9999, hasRunningHostBundle: { _ in true }))
assert(padHostIsAlive(initialPpid: 1, currentPpid: 1, hasRunningHostBundle: { ids in
    assert(ids.contains("org.elden.EldenCenter") && ids.contains("org.elden.EldenStatus"))
    return ids.contains("org.elden.EldenCenter")
}))
assert(padHostIsAlive(initialPpid: 1, currentPpid: 1, hasRunningHostBundle: { ids in
    ids.contains("org.elden.EldenStatus")
}))
assert(!padHostIsAlive(initialPpid: 1, currentPpid: 1, hasRunningHostBundle: { _ in false }))
print("pad host liveness checks passed")
typealias Event = PadGesture.Output
let click: [Event] = [.button(true, 1), .button(false, 1)]

// Exercise the report decoder and the same transform used by both gestures.
func sample(_ surface: PadSurface, _ dx: Int, _ dy: Int, fingers: Int, withID: Bool) -> PadSurface.Sample {
    var bytes = [UInt8](repeating: 0, count: withID ? 49 : 48)
    if withID { bytes[0] = 1 }
    for slot in [0, 7].prefix(fingers) {
        let j = (withID ? 1 : 0) + slot * 6
        let x = 12000 + slot * 1000 + dx, y = 18000 + dy
        bytes[j] = 7
        bytes[j+1] = UInt8(slot + 1)
        bytes[j+2] = UInt8(x & 255)
        bytes[j+3] = UInt8(x >> 8)
        bytes[j+4] = UInt8(y & 255)
        bytes[j+5] = UInt8(y >> 8)
    }
    return bytes.withUnsafeBufferPointer { surface.sample($0) }
}

// Angle, raw HID step for physical right, raw HID step for physical up.
let axes = [(0, 512, 0, 0, -512), (90, 0, -512, -512, 0),
            (180, -512, 0, 0, 512), (270, 0, 512, 512, 0)]
for (angle, rx, ry, ux, uy) in axes {
    let portrait = angle == 0 || angle == 180
    let size = portrait ? CGSize(width: 640, height: 1024) : CGSize(width: 1024, height: 640)
    let surface = PadSurface(size: size, rotation: angle)
    let horizontal: Int32 = portrait ? 16 : 26
    let vertical: Int32 = portrait ? 26 : 16
    for sign in [Int32(1), -1] {
        for (x, y, h, v) in [(rx, ry, horizontal, Int32(0)), (ux, uy, Int32(0), -vertical)] {
            let a = sample(surface, 0, 0, fingers: 1, withID: true)
            let b = sample(surface, Int(sign)*x, Int(sign)*y, fingers: 1, withID: false)
            assert(a.ids == 1 && b.ids == 1)
            for drag in 0...2 {
                var pad = PadGesture()
                if drag == 2 {
                    assert(pad.frame(a.center, ids: a.ids, now: 0).isEmpty)
                    assert(pad.frame(.zero, ids: 0, now: 0.1) == click)
                }
                assert(pad.frame(a.center, ids: a.ids, now: 0.2).isEmpty)
                if drag == 1 {
                    assert(pad.hold(now: 0.5).isEmpty)
                    assert(pad.hold(now: 0.6) == [.button(true, 1)])
                }
                let events = pad.frame(b.center, ids: b.ids, now: drag == 1 ? 0.7 : 0.3)
                assert(events.count == (drag == 2 ? 2 : 1))
                if drag == 2 { assert(events.first == .button(true, 2)) }
                guard case let .move(delta) = events.last else { fatalError("missing move at \(angle)") }
                assert(h == 0 ? delta.x == 0 : delta.x * CGFloat(h * sign) > 0)
                assert(v == 0 ? delta.y == 0 : delta.y * CGFloat(v * sign) > 0)
                assert(pad.dragging == (drag != 0))
                assert(pad.frame(.zero, ids: 0, now: drag == 1 ? 0.8 : 0.4) ==
                       (drag == 0 ? [] : [.button(false, drag)]))
                assert(!pad.dragging)
            }

            let first = sample(surface, 0, 0, fingers: 2, withID: false)
            let next = sample(surface, Int(sign)*x, Int(sign)*y, fingers: 2, withID: true)
            assert(first.ids == 129 && next.ids == 129)
            for natural in [true, false] {
                var pad = PadGesture()
                let direction = natural ? sign : -sign
                assert(pad.frame(first.center, ids: first.ids, now: 0, span: first.span).isEmpty)
                assert(pad.frame(next.center, ids: next.ids, now: 0.1, span: next.span, natural: natural) ==
                       [.scroll(vertical: v * direction, horizontal: h * direction)])
                assert(pad.frame(.zero, ids: 0, now: 0.2).isEmpty)
            }
        }
    }
    var taps = PadGesture()
    let a = sample(surface, 0, 0, fingers: 1, withID: false)
    let b = sample(surface, 0, 0, fingers: 2, withID: true)
    assert(taps.frame(a.center, ids: a.ids, now: 0).isEmpty)
    assert(taps.frame(.zero, ids: 0, now: 0.1) == click)
    assert(taps.frame(a.center, ids: a.ids, now: 0.2).isEmpty)
    assert(taps.frame(b.center, ids: b.ids, now: 0.23, span: b.span).isEmpty)
    assert(taps.frame(a.center, ids: a.ids, now: 0.27).isEmpty)
    assert(taps.frame(.zero, ids: 0, now: 0.3) == [.secondary])
}
print("four rotations, HID layouts, pointer, drag, taps and both scroll axes passed")

var g = PadGesture()
func go(_ x: CGFloat, _ count: Int, _ t: Double) -> [Event] {
    g.frame(CGPoint(x: x, y: 10), ids: (1 << count) - 1, now: t)
}
assert(go(2, 1, 0).isEmpty)
assert(go(4, 1, 0.1).isEmpty)
assert(go(4, 0, 0.12) == click)
assert(go(4, 1, 0.2).isEmpty)
assert(go(4, 0, 0.3) == [.button(true, 2), .button(false, 2)])
assert(go(10, 1, 1).isEmpty)
assert(go(14, 1, 1.1).count == 1)
assert(go(14, 0, 1.2).isEmpty) // Short motion must not also click.
assert(go(20, 2, 2).isEmpty)
assert(go(26, 2, 2.05).isEmpty)
assert(go(30, 2, 2.1) == [.scroll(vertical: 0, horizontal: 16)])
assert(go(30.2, 2, 2.12).isEmpty)
assert(go(30.4, 2, 2.14) == [.scroll(vertical: 0, horizontal: 1)])
assert(go(30, 1, 2.16).isEmpty)
assert(go(30, 0, 2.2).isEmpty)
assert(go(20, 3, 3).isEmpty)
assert(go(140, 3, 3.2) == [.swipe(123)])
assert(go(160, 3, 3.3).isEmpty)
assert(go(150, 0, 3.4).isEmpty)
assert(go(10, 1, 4).isEmpty)
assert(g.cancelActive().isEmpty && g.cancelActive().isEmpty)
assert(go(10, 1, 4.05).isEmpty && go(10, 0, 4.1).isEmpty)
assert(go(10, 1, 4.2).isEmpty && go(10, 0, 4.3) == click)
assert(g.frame(.zero, ids: 3, now: 5).isEmpty)
assert(g.frame(.zero, ids: 3, now: 5.1, span: CGPoint(x: 20, y: 0)).isEmpty)
assert(go(0, 0, 5.2).isEmpty)
assert(go(0, 1, 6).isEmpty)
assert(go(0, 2, 6.1).isEmpty && g.hold(now: 6.4).isEmpty)
assert(g.frame(CGPoint(x: 10, y: 5), ids: 3, now: 6.5) == [.scroll(vertical: -8, horizontal: 16)])
assert(go(0, 0, 6.6).isEmpty)
assert(go(0, 4, 7).isEmpty && go(0, 2, 7.05).isEmpty && go(0, 0, 7.1).isEmpty)

// Interrupt both types of drag, including cancellation before a separate lift report.
for clicks in 1...2 {
    for reason in ["rotation/exit", "untouch", "second finger", "replaced slot"] {
        var pad = PadGesture()
        if clicks == 2 {
            assert(pad.frame(.zero, ids: 1, now: 0).isEmpty)
            assert(pad.frame(.zero, ids: 0, now: 0.1) == click)
        }
        assert(pad.frame(.zero, ids: 1, now: 0.2).isEmpty)
        assert(pad.hold(now: 0.6) == [.button(true, clicks)])
        assert(pad.hold(now: 0.61).isEmpty)
        let release: [Event]
        switch reason {
        case "rotation/exit": release = pad.cancelActive()
        case "untouch":
            var bytes = [UInt8](repeating: 0, count: 48)
            bytes[0] = 15
            let s = bytes.withUnsafeBufferPointer { PadSurface(size: .zero, rotation: 0).sample($0) }
            assert(s.cancel && s.ids == 1)
            release = pad.frame(s.center, ids: s.ids, now: 0.7, cancel: s.cancel)
        case "second finger": release = pad.frame(.zero, ids: 3, now: 0.7)
        default: release = pad.frame(.zero, ids: 2, now: 0.7)
        }
        assert(release == [.button(false, clicks)])
        assert(!pad.dragging && pad.cancelActive().isEmpty)
        assert(pad.frame(.zero, ids: 1, now: 0.8).isEmpty)
        assert(pad.frame(.zero, ids: 0, now: 0.9).isEmpty)
        assert(pad.frame(.zero, ids: 1, now: 1).isEmpty)
        assert(pad.frame(.zero, ids: 0, now: 1.1) == click)
    }
}

// Clamp to the nearest real display, not the bounding box of the whole layout.
let main = CGRect(x: 0, y: 0, width: 1000, height: 600)
let right = CGRect(x: 1000, y: 0, width: 1920, height: 1080)
let left = CGRect(x: -800, y: -100, width: 800, height: 600)
let above = CGRect(x: 200, y: -900, width: 700, height: 900)
let displays = [main, right, left, above]
func clamp(_ x: Int, _ y: Int, _ screens: [CGRect] = displays) -> CGPoint {
    PadGesture.clampPointer(CGPoint(x: x, y: y), displays: screens)
}
assert(clamp(1500, 500) == CGPoint(x: 1500, y: 500))
assert(clamp(3200, 500) == CGPoint(x: 2919, y: 500))
assert(clamp(-20, 0) == CGPoint(x: -20, y: 0))
let seam = CGPoint(x: -0.25, y: 20)
assert(PadGesture.clampPointer(seam, displays: displays) == seam)
assert(clamp(-850, -150) == CGPoint(x: -800, y: -100))
assert(clamp(300, -500) == CGPoint(x: 300, y: -500))
assert(clamp(300, -950) == CGPoint(x: 300, y: -900))
assert(clamp(150, -500) == CGPoint(x: 200, y: -500))
assert(clamp(-20, -10, [main]) == .zero)
assert(clamp(1200, 800, [main]) == CGPoint(x: 999, y: 599))
assert(clamp(50, 30, [left]) == CGPoint(x: -1, y: 30))
print("gesture cancellation, debounce and multi-display clamping passed")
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
let fastScroll = gsFast.frame(CGPoint(x: 0, y: 10), ids: 3, now: 11.1, scrollScale: 1.5)
var gsNorm = PadGesture()
_ = gsNorm.frame(CGPoint(x: 0, y: 0), ids: 3, now: 11.0, scrollScale: 1.0)
let normScroll = gsNorm.frame(CGPoint(x: 0, y: 10), ids: 3, now: 11.1, scrollScale: 1.0)
assert(fastScroll == [.scroll(vertical: 24, horizontal: 0)])
assert(normScroll == [.scroll(vertical: 16, horizontal: 0)])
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
assert(padDesktopMirrorAction(panel: 1, monitor: 2, panelMirrors: 0, monitorMirrors: 0) == .mirrorPanelToMonitor)
assert(padDesktopMirrorAction(panel: 1, monitor: 2, panelMirrors: 2, monitorMirrors: 0) == .none)
assert(padDesktopMirrorAction(panel: 1, monitor: 2, panelMirrors: 0, monitorMirrors: 1) == .flipMonitorMirrorToPanel)
// Keep built-in panel surface size consistent when mirrored onto a larger external monitor.
assert(padOrientedSize(CGSize(width: 952, height: 1520), rotation: 0) == CGSize(width: 952, height: 1520))
assert(padOrientedSize(CGSize(width: 952, height: 1520), rotation: 90) == CGSize(width: 1520, height: 952))
assert(padOrientedSize(CGSize(width: 952, height: 1520), rotation: 180) == CGSize(width: 952, height: 1520))
assert(padOrientedSize(CGSize(width: 952, height: 1520), rotation: 270) == CGSize(width: 1520, height: 952))
assert(padSurfaceSize(
    panelBounds: CGSize(width: 1351, height: 846),
    panelMirrors: kCGNullDirectDisplay,
    rotation: 90,
    unrotatedPanelSize: CGSize(width: 952, height: 1520)
) == CGSize(width: 1351, height: 846))
assert(padSurfaceSize(
    panelBounds: CGSize(width: 2560, height: 1440),
    panelMirrors: 2,
    rotation: 0,
    unrotatedPanelSize: CGSize(width: 952, height: 1520)
) == CGSize(width: 952, height: 1520))
assert(padSurfaceSize(
    panelBounds: CGSize(width: 2560, height: 1440),
    panelMirrors: 2,
    rotation: 90,
    unrotatedPanelSize: CGSize(width: 846, height: 1351)
) == CGSize(width: 1351, height: 846))
assert(padSurfaceSize(
    panelBounds: CGSize(width: 2560, height: 1440),
    panelMirrors: 2,
    rotation: 0,
    unrotatedPanelSize: nil
) == CGSize(width: 2560, height: 1440))
let panelModes = [
    PadPanelModeCandidate(width: 852, height: 1360, pixelWidth: 1704, pixelHeight: 2720, isNative: false),
    PadPanelModeCandidate(width: 952, height: 1520, pixelWidth: 1904, pixelHeight: 3040, isNative: true),
    PadPanelModeCandidate(width: 1904, height: 3040, pixelWidth: 1904, pixelHeight: 3040, isNative: true),
]
assert(padNativeUnrotatedPanelSize(
    displayPixels: CGSize(width: 1904, height: 3040),
    modes: panelModes,
    rotation: 0
) == CGSize(width: 952, height: 1520))
assert(padNativeUnrotatedPanelSize(
    displayPixels: CGSize(width: 3040, height: 1904),
    modes: [],
    rotation: 0
) == CGSize(width: 1520, height: 952))
assert(padNativeUnrotatedPanelSize(
    displayPixels: nil,
    modes: [PadPanelModeCandidate(width: 1520, height: 952, pixelWidth: 3040, pixelHeight: 1904, isNative: true)],
    rotation: 90
) == CGSize(width: 952, height: 1520))
print("external display resolution, host detection, mirror direction and surface sizing checks passed")

// Protocol v2 trackpad theme & gesture packs + custom taps/swipes + safe mode fallback
let midGestures = TrackpadGesturesSpec(
    id: "com.test.gestures", name: "Custom", description: nil,
    tapToClick: false, twoFingerTap: "middle_click", threeFingerTap: "middle_click",
    threeFingerSwipeLeft: "mission_control", threeFingerSwipeRight: "app_expose",
    threeFingerSwipeUp: "key:49", threeFingerSwipeDown: "none",
    fourFingerSwipeLeft: "space_right", fourFingerSwipeRight: "space_left",
    fourFingerSwipeUp: "mission_control", fourFingerSwipeDown: "app_expose",
    pointerSpeedScale: 1.5, scrollSpeedScale: 1.2
)
var gMid = PadGesture()
assert(gMid.frame(CGPoint(x: 0, y: 0), ids: 1, now: 0, gestures: midGestures).isEmpty)
assert(gMid.frame(.zero, ids: 0, now: 0.1, gestures: midGestures).isEmpty) // tap_to_click=false
assert(gMid.frame(CGPoint(x: 0, y: 0), ids: 3, now: 1.0, gestures: midGestures).isEmpty)
assert(gMid.frame(.zero, ids: 0, now: 1.1, gestures: midGestures) == [.middleClick])
assert(gMid.frame(CGPoint(x: 0, y: 0), ids: 7, now: 2.0, gestures: midGestures).isEmpty)
assert(gMid.frame(.zero, ids: 0, now: 2.1, gestures: midGestures) == [.middleClick])
assert(gMid.frame(CGPoint(x: 0, y: 0), ids: 7, now: 3.0, gestures: midGestures).isEmpty)
assert(gMid.frame(CGPoint(x: -120, y: 0), ids: 7, now: 3.1, gestures: midGestures) == [.swipe(126)])
assert(gMid.frame(.zero, ids: 0, now: 3.2, gestures: midGestures).isEmpty)
assert(gMid.frame(CGPoint(x: 0, y: 0), ids: 15, now: 4.0, gestures: midGestures).isEmpty)
assert(gMid.frame(CGPoint(x: 120, y: 0), ids: 15, now: 4.1, gestures: midGestures) == [.swipe(123)])
assert(gMid.frame(.zero, ids: 0, now: 4.2, gestures: midGestures).isEmpty)

let padBase = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("elden-pad-pack-\(UUID().uuidString)", isDirectory: true)
defer { try? FileManager.default.removeItem(at: padBase) }
let padUser = padBase.appendingPathComponent("user", isDirectory: true)
let padSlot = padBase.appendingPathComponent("slot_state.json")
let padSafe = padBase.appendingPathComponent("safe_mode.flag")
try! FileManager.default.createDirectory(at: padUser, withIntermediateDirectories: true)
let builtinTrackpadPacks = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("plugins/builtin/trackpad-packs", isDirectory: true)
try! #"{"version":2,"activeSlots":{"trackpad.theme":"org.elden.builtin.trackpad.theme.transparent","trackpad.gestures":"org.elden.builtin.trackpad.gestures.productivity"}}"#
    .data(using: .utf8)!.write(to: padSlot)
let loadedPad = PadPackLoader.load(builtinDir: builtinTrackpadPacks, adminDir: padUser, userDir: padUser, slotStateURL: padSlot, safeModeFlagURL: padSafe)
assert(loadedPad.theme.id == "org.elden.builtin.trackpad.theme.transparent")
assert(loadedPad.gestures.id == "org.elden.builtin.trackpad.gestures.productivity")
assert(loadedPad.gestures.hasFourFingerSwipe)
try! Data("1".utf8).write(to: padSafe)
let safePad = PadPackLoader.load(builtinDir: builtinTrackpadPacks, adminDir: padUser, userDir: padUser, slotStateURL: padSlot, safeModeFlagURL: padSafe)
assert(safePad.theme.id == TrackpadThemeSpec.defaultTheme.id)
assert(safePad.gestures.id == TrackpadGesturesSpec.defaultGestures.id)
print("trackpad theme/gesture packs and safe mode fallback passed")
TESTS
swiftc -warnings-as-errors ../EldenPluginContract.swift "$tmp/main.swift" -o "$tmp/test"
"$tmp/test"
