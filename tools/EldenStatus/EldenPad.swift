// SPDX-License-Identifier: BSD-2-Clause-Patent
// For the Y700's own 49-byte, 8-slot direct digitizer reports only.
import AppKit
import Darwin
import IOKit.hid
import ApplicationServices
import ColorSync

// The driver has already applied erhai-touch-fixed-rotate. Only the live
// WindowServer rotation of the built-in panel remains (Quartz Y points down).
struct PadSurface {
    let size: CGSize
    let rotation: Int

    // Relative coordinates need no desktop origin or translation at the corners.
    func vector(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        let u: CGFloat, v: CGFloat
        switch (rotation % 360 + 360) % 360 {
        case 90:  (u, v) = (-y, x)
        case 180: (u, v) = (-x, -y)
        case 270: (u, v) = (y, -x)
        default:  (u, v) = (x, y)
        }
        return CGPoint(x: u * size.width, y: v * size.height)
    }

    struct Sample {
        var center = CGPoint.zero
        var span = CGPoint.zero
        var ids = 0
        var cancel = false
    }

    // IOHID may include or strip report ID 1. Slot order is stable until lift.
    func sample(_ bytes: UnsafeBufferPointer<UInt8>) -> Sample {
        var result = Sample()
        for i in 0..<8 {
            let j = bytes.count - 48 + 6 * i
            if bytes[j] & 8 != 0 { result.cancel = true }
            guard bytes[j] & 5 == 5 else { continue }
            let x = Int(bytes[j+2]) + Int(bytes[j+3]) * 256
            let y = Int(bytes[j+4]) + Int(bytes[j+5]) * 256
            let point = vector(CGFloat(x) / 32767, CGFloat(y) / 32767)
            if result.ids.nonzeroBitCount == 1 {
                result.span = CGPoint(x: point.x - result.center.x, y: point.y - result.center.y)
            }
            result.ids |= 1 << i
            result.center.x += point.x
            result.center.y += point.y
        }
        let count = CGFloat(max(1, result.ids.nonzeroBitCount))
        result.center.x /= count
        result.center.y /= count
        return result
    }
}

// MARK: - Protocol v2 Trackpad Theme & Gestures Specs (self-contained for standalone worker)

struct TrackpadThemeSpec: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let description: String?
    let opacity: Double
    let borderColor: String
    let rippleColor: String
    let rippleRadius: Double
    let showTouchFeedback: Bool
    let floatingButtonStyle: String

    enum CodingKeys: String, CodingKey {
        case id, name, description, opacity
        case borderColor = "border_color"
        case rippleColor = "ripple_color"
        case rippleRadius = "ripple_radius"
        case showTouchFeedback = "show_touch_feedback"
        case floatingButtonStyle = "floating_button_style"
    }

    var clampedOpacity: CGFloat {
        CGFloat(min(1.0, max(0.15, opacity.isFinite ? opacity : 0.78)))
    }

    var clampedRippleRadius: CGFloat {
        CGFloat(min(64.0, max(12.0, rippleRadius.isFinite ? rippleRadius : 28.0)))
    }

    static let defaultTheme = TrackpadThemeSpec(
        id: "org.elden.builtin.trackpad.theme.default",
        name: "默认触控波纹",
        description: "官方标准轻透触控板外观与柔和反馈波纹。",
        opacity: 0.78,
        borderColor: "#FFFFFF24",
        rippleColor: "#0A84FF99",
        rippleRadius: 28,
        showTouchFeedback: true,
        floatingButtonStyle: "pill"
    )
}

struct TrackpadGesturesSpec: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let description: String?
    let tapToClick: Bool
    let twoFingerTap: String
    let threeFingerTap: String
    let threeFingerSwipeLeft: String
    let threeFingerSwipeRight: String
    let threeFingerSwipeUp: String
    let threeFingerSwipeDown: String
    let fourFingerSwipeLeft: String
    let fourFingerSwipeRight: String
    let fourFingerSwipeUp: String
    let fourFingerSwipeDown: String
    let pointerSpeedScale: Double
    let scrollSpeedScale: Double

    enum CodingKeys: String, CodingKey {
        case id, name, description
        case tapToClick = "tap_to_click"
        case twoFingerTap = "two_finger_tap"
        case threeFingerTap = "three_finger_tap"
        case threeFingerSwipeLeft = "three_finger_swipe_left"
        case threeFingerSwipeRight = "three_finger_swipe_right"
        case threeFingerSwipeUp = "three_finger_swipe_up"
        case threeFingerSwipeDown = "three_finger_swipe_down"
        case fourFingerSwipeLeft = "four_finger_swipe_left"
        case fourFingerSwipeRight = "four_finger_swipe_right"
        case fourFingerSwipeUp = "four_finger_swipe_up"
        case fourFingerSwipeDown = "four_finger_swipe_down"
        case pointerSpeedScale = "pointer_speed_scale"
        case scrollSpeedScale = "scroll_speed_scale"
    }

    var clampedPointerScale: CGFloat {
        CGFloat(min(3.0, max(0.25, pointerSpeedScale.isFinite ? pointerSpeedScale : 1.0)))
    }

    var clampedScrollScale: CGFloat {
        CGFloat(min(3.0, max(0.25, scrollSpeedScale.isFinite ? scrollSpeedScale : 1.0)))
    }

    var hasFourFingerSwipe: Bool {
        [fourFingerSwipeLeft, fourFingerSwipeRight, fourFingerSwipeUp, fourFingerSwipeDown]
            .contains { $0.lowercased() != "none" && !$0.isEmpty }
    }

    static func swipeKeyCode(for action: String) -> UInt16? {
        switch action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "space_left": return 123
        case "space_right": return 124
        case "app_expose": return 125
        case "mission_control": return 126
        case "none", "": return nil
        default:
            if action.hasPrefix("key:"), let code = Int(action.dropFirst(4)), (0...127).contains(code) {
                return UInt16(code)
            }
            return nil
        }
    }

    static let defaultGestures = TrackpadGesturesSpec(
        id: "org.elden.builtin.trackpad.gestures.default",
        name: "标准 macOS 手势",
        description: "单指点击、双指右键、三指切桌面与调度中心。",
        tapToClick: true,
        twoFingerTap: "secondary_click",
        threeFingerTap: "none",
        threeFingerSwipeLeft: "space_right",
        threeFingerSwipeRight: "space_left",
        threeFingerSwipeUp: "mission_control",
        threeFingerSwipeDown: "app_expose",
        fourFingerSwipeLeft: "none",
        fourFingerSwipeRight: "none",
        fourFingerSwipeUp: "none",
        fourFingerSwipeDown: "none",
        pointerSpeedScale: 1.0,
        scrollSpeedScale: 1.0
    )
}

enum PadPackLoader {
    private struct MinimalSlotState: Decodable {
        let activeSlots: [String: String]?
        let safeMode: Bool?
    }

    private struct MinimalManifest: Decodable {
        let id: String
        let kind: String?
        let slot: String?
        let payload: String?
    }

    private static func safePayloadURL(in dir: URL, relative: String) -> URL? {
        let trimmed = relative.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.contains("\\"), !trimmed.contains("\0") else {
            return nil
        }
        let segs = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard !segs.contains(".."), !segs.contains("") else { return nil }
        let base = dir.standardizedFileURL.resolvingSymlinksInPath()
        let cand = base.appendingPathComponent(trimmed).standardizedFileURL.resolvingSymlinksInPath()
        let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        return cand.path.hasPrefix(prefix) ? cand : nil
    }

    static func load(
        builtinDir: URL? = nil,
        adminDir: URL = URL(fileURLWithPath: "/Library/Application Support/Elden/Plugins", isDirectory: true),
        userDir: URL? = nil,
        slotStateURL: URL? = nil,
        safeModeFlagURL: URL? = nil
    ) -> (theme: TrackpadThemeSpec, gestures: TrackpadGesturesSpec) {
        let fm = FileManager.default
        let appSupport = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Elden", isDirectory: true)
        let resolvedSlotURL = slotStateURL ?? appSupport.appendingPathComponent("slot_state.json")
        let resolvedSafeFlag = safeModeFlagURL ?? appSupport.appendingPathComponent("safe_mode.flag")
        let resolvedUser = userDir ?? appSupport.appendingPathComponent("Plugins", isDirectory: true)
        let resolvedBuiltin: URL
        if let builtinDir {
            resolvedBuiltin = builtinDir
        } else {
            let centerB = URL(fileURLWithPath: "/Applications/EldenCenter.app/Contents/Resources/BuiltinPlugins", isDirectory: true)
            resolvedBuiltin = fm.fileExists(atPath: centerB.path)
                ? centerB
                : Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/BuiltinPlugins", isDirectory: true)
        }

        let slotState = (try? Data(contentsOf: resolvedSlotURL)).flatMap { try? JSONDecoder().decode(MinimalSlotState.self, from: $0) }
        let safeMode = (slotState?.safeMode == true) || fm.fileExists(atPath: resolvedSafeFlag.path)
        if safeMode {
            return (.defaultTheme, .defaultGestures)
        }
        let targetThemeId = slotState?.activeSlots?["trackpad.theme"] ?? TrackpadThemeSpec.defaultTheme.id
        let targetGestureId = slotState?.activeSlots?["trackpad.gestures"] ?? TrackpadGesturesSpec.defaultGestures.id

        var resolvedTheme = TrackpadThemeSpec.defaultTheme
        var resolvedGestures = TrackpadGesturesSpec.defaultGestures
        let decoder = JSONDecoder()

        for (root, isBuiltin) in [(resolvedBuiltin, true), (adminDir, false), (resolvedUser, false)] {
            guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for dir in items {
                guard let mData = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
                      let m = try? decoder.decode(MinimalManifest.self, from: mData),
                      let payload = m.payload,
                      let pURL = safePayloadURL(in: dir, relative: payload),
                      let pData = try? Data(contentsOf: pURL) else { continue }
                if !isBuiltin && m.id.hasPrefix("org.elden.builtin.") { continue }
                if m.kind == "theme_pack" && m.slot == "trackpad.theme" && m.id == targetThemeId {
                    if let decoded = try? decoder.decode(TrackpadThemeSpec.self, from: pData) {
                        resolvedTheme = decoded
                    }
                } else if m.kind == "layout_pack" && m.slot == "trackpad.gestures" && m.id == targetGestureId {
                    if let decoded = try? decoder.decode(TrackpadGesturesSpec.self, from: pData) {
                        resolvedGestures = decoded
                    }
                }
            }
        }
        return (resolvedTheme, resolvedGestures)
    }
}

struct PadGesture {
    enum Output: Equatable {
        case move(CGPoint), scroll(vertical: Int32, horizontal: Int32)
        case button(Bool, Int), secondary, middleClick, swipe(UInt16)
    }

    static let tapInterval = 0.32
    private var start = 0.0, lastFrame = 0.0
    private var lastTap: Double?
    private var clicks = 1
    private var peak = 0, ids = 0
    private var origin = CGPoint.zero, last = CGPoint.zero, initialSpan = CGPoint.zero
    private var scrollRemainder = CGPoint.zero
    private var moving = false, canTap = true, swiped = false, canceled = false
    private(set) var dragging = false

    static func clampPointer(_ point: CGPoint, displays: [CGRect]) -> CGPoint {
        // Preserve subpixel travel across the seam between adjacent displays.
        var best = point
        var bestDistSq = CGFloat.greatestFiniteMagnitude
        for rect in displays where rect.width > 0 && rect.height > 0 {
            if rect.contains(point) { return point }
            let cx = min(rect.maxX - 1, max(rect.minX, point.x))
            let cy = min(rect.maxY - 1, max(rect.minY, point.y))
            let dx = point.x - cx, dy = point.y - cy
            let d2 = dx * dx + dy * dy
            if d2 < bestDistSq {
                bestDistSq = d2
                best = CGPoint(x: cx, y: cy)
            }
        }
        return best
    }

    var holdDeadline: Double? {
        peak == 1 && !moving && !dragging ? start + Self.tapInterval : nil
    }

    mutating func hold(now: Double) -> [Output] {
        guard let deadline = holdDeadline, now >= deadline else { return [] }
        dragging = true
        return [.button(true, clicks)]
    }

    // Rotation, lost contacts and shutdown must release exactly the button we sent.
    mutating func cancelActive() -> [Output] {
        let release: [Output] = dragging ? [.button(false, clicks)] : []
        let waitForLift = canceled || ids != 0
        self = Self()
        canceled = waitForLift
        return release
    }

    mutating func frame(_ p: CGPoint, ids mask: Int, now: Double, cancel: Bool = false,
                        span: CGPoint = .zero, natural: Bool = true,
                        pointerScale: CGFloat = 1, scrollScale: CGFloat = 1,
                        gestures: TrackpadGesturesSpec = .defaultGestures) -> [Output] {
        let count = mask.nonzeroBitCount
        if cancel || canceled {
            let release = cancelActive()
            canceled = count > 0
            return release
        }
        if count == 0 {
            guard ids != 0 else { return [] }
            var nextTap: Double?
            defer { self = Self(); lastTap = nextTap }
            if dragging { return [.button(false, clicks)] }
            guard canTap, now - start < Self.tapInterval else { return [] }
            if peak == 3 {
                return gestures.threeFingerTap.lowercased() == "middle_click" ? [.middleClick] : []
            }
            if peak == 2 {
                switch gestures.twoFingerTap.lowercased() {
                case "secondary_click": return [.secondary]
                case "middle_click": return [.middleClick]
                default: return []
                }
            }
            guard peak == 1, gestures.tapToClick else { return [] }
            if clicks == 1 { nextTap = now }
            return [.button(true, clicks), .button(false, clicks)]
        }

        if mask != ids {
            // A new centroid is not motion. A replacement finger, extra contact
            // beyond enabled gestures, or another finger during a drag cancels the chord.
            let common = mask & ids
            let maxFingers = gestures.hasFourFingerSwipe ? 4 : 3
            if dragging || count > maxFingers || ids.nonzeroBitCount < peak || (common != ids && common != mask) {
                ids = mask
                return cancelActive()
            }
            if ids == 0 {
                start = now
                if let lastTap, now - lastTap < Self.tapInterval { clicks = 2 }
                lastTap = nil
            }
            ids = mask
            peak = max(peak, count)
            moving = false
            origin = p
            last = p
            lastFrame = now
            initialSpan = span
            return []
        }
        let ax = p.x - origin.x, ay = p.y - origin.y
        let travel = hypot(ax, ay)
        if count < peak {
            if travel >= 7 { canTap = false }
            return []
        }
        if count == 2 && !moving && travel < 7 &&
            hypot(span.x - initialSpan.x, span.y - initialSpan.y) >= 14 {
            return cancelActive() // Pinching around a stationary centroid is not a tap.
        }
        guard moving || travel >= (count == 1 ? 3 : 7) else { return [] }
        let dx = p.x - last.x, dy = p.y - last.y
        guard dx != 0 || dy != 0 else { return [] }
        defer { last = p; lastFrame = now; moving = true; canTap = false }

        if count == 1 {
            var out = hold(now: now)
            // Wait for motion before committing a second tap: a staggered
            // two-finger tap must not send a double-click on its first contact.
            if clicks == 2 && !dragging {
                dragging = true
                out.append(.button(true, clicks))
            }
            let speed = hypot(dx, dy) / max(0.004, CGFloat(now - lastFrame))
            let effScale = max(0.25, min(3, pointerScale)) * gestures.clampedPointerScale
            let gain = (0.85 + min(1.85, speed / 470)) * max(0.25, min(3, effScale))
            out.append(.move(CGPoint(x: dx * gain, y: dy * gain)))
            return out
        }
        if count == 2 {
            // Positive wheel values move content down/right. Keep fractional
            // pixels between reports so slow scrolling still reaches Quartz.
            let effScroll = max(0.25, min(3, scrollScale)) * gestures.clampedScrollScale
            let gain = (natural ? 1.6 : -1.6) * max(0.25, min(3, effScroll))
            scrollRemainder.x += dx * gain
            scrollRemainder.y += dy * gain
            let x = scrollRemainder.x.rounded(), y = scrollRemainder.y.rounded()
            scrollRemainder.x -= x
            scrollRemainder.y -= y
            if x == 0 && y == 0 { return [] }
            return [.scroll(vertical: Int32(y), horizontal: Int32(x))]
        }
        if !swiped && travel > 95 {
            swiped = true
            let action: String
            if count == 4 {
                action = abs(ax) > abs(ay)
                    ? (ax < 0 ? gestures.fourFingerSwipeLeft : gestures.fourFingerSwipeRight)
                    : (ay < 0 ? gestures.fourFingerSwipeUp : gestures.fourFingerSwipeDown)
            } else {
                action = abs(ax) > abs(ay)
                    ? (ax < 0 ? gestures.threeFingerSwipeLeft : gestures.threeFingerSwipeRight)
                    : (ay < 0 ? gestures.threeFingerSwipeUp : gestures.threeFingerSwipeDown)
            }
            guard let code = TrackpadGesturesSpec.swipeKeyCode(for: action) else { return [] }
            return [.swipe(code)]
        }
        return []
    }
}

/// Maps macOS System Settings -> Trackpad tracking/scroll preferences & IOHIDSystem HIDParameters
/// onto EldenPad pointer and two-finger scroll gains (adapted from iDroid #4665).
struct PadSpeedCurve {
    static let defaultPointerScaling: Double = 0.875   // macOS default com.apple.trackpad.scaling
    static let defaultScrollScaling: Double = 0.3125   // macOS default HIDScrollAcceleration (20480 / 65536)

    static func pointerMultiplier(for scaling: Double?) -> CGFloat {
        guard let raw = scaling, raw.isFinite else { return 1.0 }
        let clamped = max(0.0, min(3.0, raw))
        if clamped <= defaultPointerScaling {
            let t = clamped / defaultPointerScaling
            return CGFloat(0.55 + 0.45 * t)
        } else {
            let t = (clamped - defaultPointerScaling) / (3.0 - defaultPointerScaling)
            return CGFloat(1.0 + 1.0 * t)
        }
    }

    static func scrollMultiplier(for scaling: Double?) -> CGFloat {
        guard let raw = scaling, raw.isFinite else { return 1.0 }
        let clamped = max(0.0, min(1.0, raw))
        if clamped <= defaultScrollScaling {
            let t = clamped / defaultScrollScaling
            return CGFloat(0.55 + 0.45 * t)
        } else {
            let t = (clamped - defaultScrollScaling) / (1.0 - defaultScrollScaling)
            return CGFloat(1.0 + 0.85 * t)
        }
    }

    private static func readHIDParameterFixed16(_ key: String) -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let params = IORegistryEntryCreateCFProperty(service, "HIDParameters" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any],
              let num = params[key] as? NSNumber else { return nil }
        return num.doubleValue / 65536.0
    }

    static func currentMultipliers() -> (pointer: CGFloat, scroll: CGFloat) {
        let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        let pointerPref = (global?["com.apple.trackpad.scaling"] as? NSNumber)?.doubleValue
            ?? readHIDParameterFixed16("HIDTrackpadAcceleration")
            ?? (global?["com.apple.mouse.scaling"] as? NSNumber)?.doubleValue
            ?? readHIDParameterFixed16("HIDPointerAcceleration")
        let scrollPref = (global?["com.apple.scrollwheel.scaling"] as? NSNumber)?.doubleValue
            ?? readHIDParameterFixed16("HIDTrackpadScrollAcceleration")
            ?? readHIDParameterFixed16("HIDScrollAcceleration")
        return (pointerMultiplier(for: pointerPref), scrollMultiplier(for: scrollPref))
    }
}

// Check in EldenPad, the process that actually posts pointer events.
func padCanPostEvents(requestIfNeeded: Bool,
                      check: () -> Bool = CGPreflightPostEventAccess,
                      request: () -> Bool = CGRequestPostEventAccess) -> Bool {
    if check() { return true }
    return requestIfNeeded && (request() || check())
}

struct PadExternalEDID: Equatable {
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
}

// Parse EDID vendor/model/serial encoded in the NativeGopDisplay external IOMFBUUID
// (e.g. "10ACA1D0-3055-4842-0707-E60002580154" -> vendor 0x10AC, model 0xA1D0, serial 0x30554842).
func padExternalUUIDIdentity(_ uuidString: String) -> PadExternalEDID? {
    let parts = uuidString.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 5,
          parts[0].count == 8, parts[1].count == 4, parts[2].count == 4,
          parts[3].count == 4, parts[4].count == 12,
          parts.allSatisfy({ $0.allSatisfy({ $0.isASCII && $0.isHexDigit }) }),
          let vendorModel = UInt32(parts[0], radix: 16),
          let serialHi = UInt32(parts[1], radix: 16),
          let serialLo = UInt32(parts[2], radix: 16) else {
        return nil
    }
    let vendor = (vendorModel >> 16) & 0xffff
    let model = vendorModel & 0xffff
    let serial = (serialHi << 16) | serialLo
    guard vendor != 0 && model != 0 else { return nil }
    return PadExternalEDID(vendor: vendor, model: model, serial: serial)
}

enum PadDirectDisplayLookup: Equatable {
    case miss
    case awake(CGDirectDisplayID)
    case asleep
}

struct PadDisplayCandidate {
    let id: CGDirectDisplayID
    let isBuiltin: Bool
    let isOnline: Bool
    let isAsleep: Bool
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
}

// Resolve the physical DP external display ID.
// WindowServer may remap external monitors via DisplayUUIDMappings_v3 instead of
// adopting IOMFBUUID directly, making CGDisplayGetDisplayIDFromUUID return 0.
// Match EDID vendor/model (and serial to disambiguate identical models) across all
// online non-builtin displays—including asleep ones—before checking sleep state,
// and never fall back blindly to an unrelated sole external (e.g. a virtual display).
func padResolveExternalDisplay(iomfbUUID: String,
                               edid: PadExternalEDID? = nil,
                               directLookup: (String) -> PadDirectDisplayLookup,
                               candidates: () -> [PadDisplayCandidate]) -> CGDirectDisplayID? {
    guard iomfbUUID != "00000000-0000-0000-0000-000000000000" else { return nil }
    switch directLookup(iomfbUUID) {
    case .awake(let display):
        if display != 0 { return display }
    case .asleep:
        return nil
    case .miss:
        break
    }
    guard let expected = edid ?? padExternalUUIDIdentity(iomfbUUID),
          expected.vendor != 0 && expected.model != 0 else {
        return nil
    }
    let externals = candidates().filter { !$0.isBuiltin && $0.isOnline }
    let modelMatches = externals.filter { $0.vendor == expected.vendor && $0.model == expected.model }
    guard !modelMatches.isEmpty else { return nil }
    if modelMatches.count == 1 {
        let matched = modelMatches[0]
        if expected.serial != 0 && matched.serial != 0 && matched.serial != expected.serial {
            return nil
        }
        return matched.isAsleep ? nil : matched.id
    }
    guard expected.serial != 0 else { return nil }
    let serialMatches = modelMatches.filter { $0.serial == expected.serial }
    guard serialMatches.count == 1 else { return nil }
    return serialMatches[0].isAsleep ? nil : serialMatches[0].id
}

let padHostBundleIdentifiers = ["org.elden.EldenCenter", "org.elden.EldenStatus"]

func padHostIsRunning(
    hasRunningBundle: (String) -> Bool = {
        !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
    }
) -> Bool {
    padHostBundleIdentifiers.contains(where: hasRunningBundle)
}

enum PadDesktopMirrorAction: Equatable {
    case none
    case mirrorPanelToMonitor
    case flipMonitorMirrorToPanel
}

func padDesktopMirrorAction(panel: CGDirectDisplayID,
                            monitor: CGDirectDisplayID,
                            panelMirrors: CGDirectDisplayID,
                            monitorMirrors: CGDirectDisplayID) -> PadDesktopMirrorAction {
    if panelMirrors == monitor { return .none }
    if monitorMirrors == panel { return .flipMonitorMirrorToPanel }
    return .mirrorPanelToMonitor
}

func padIsQuarterTurn(_ rotation: Int) -> Bool {
    let normalized = (rotation % 360 + 360) % 360
    return normalized == 90 || normalized == 270
}

func padOrientedSize(_ baseSize: CGSize, rotation: Int) -> CGSize {
    padIsQuarterTurn(rotation)
        ? CGSize(width: baseSize.height, height: baseSize.width)
        : baseSize
}

struct PadPanelModeCandidate {
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let isNative: Bool
}

// Compute the built-in panel's unrotated (0 deg) logical size when elden-pad-worker
// starts while the panel is already mirroring an external monitor.
func padNativeUnrotatedPanelSize(displayPixels: CGSize?,
                                 modes: [PadPanelModeCandidate],
                                 rotation: Int = 0) -> CGSize? {
    let nativeHiDPI = modes.first {
        $0.isNative && $0.width > 0 && $0.height > 0 && $0.pixelWidth > $0.width
    }
    if let displayPixels, displayPixels.width > 0, displayPixels.height > 0 {
        let scale: CGFloat
        if let nativeHiDPI {
            scale = CGFloat(nativeHiDPI.pixelWidth) / CGFloat(nativeHiDPI.width)
        } else if max(displayPixels.width, displayPixels.height) >= 1900 {
            scale = 2.0
        } else {
            scale = 1.0
        }
        return CGSize(width: (displayPixels.width / scale).rounded(),
                      height: (displayPixels.height / scale).rounded())
    }
    if let nativeHiDPI {
        return padOrientedSize(
            CGSize(width: CGFloat(nativeHiDPI.width), height: CGFloat(nativeHiDPI.height)),
            rotation: rotation
        )
    }
    if let native1x = modes.first(where: { $0.isNative && $0.width > 0 && $0.height > 0 }) {
        let scale: CGFloat = max(native1x.width, native1x.height) >= 1900 ? 2.0 : 1.0
        return padOrientedSize(
            CGSize(width: (CGFloat(native1x.width) / scale).rounded(),
                   height: (CGFloat(native1x.height) / scale).rounded()),
            rotation: rotation
        )
    }
    return nil
}

// When the built-in panel mirrors an external display (such as in --external-pad mode),
// CGDisplayBounds(panel) returns the external mirror master's bounds instead of the
// panel's own logical size, inflating PadSurface movement/acceleration/scroll and
// distorting aspect ratio compared to single/dual-screen trackpad mode.
func padSurfaceSize(panelBounds: CGSize,
                    panelMirrors: CGDirectDisplayID,
                    rotation: Int,
                    unrotatedPanelSize: CGSize?) -> CGSize {
    if panelMirrors == kCGNullDirectDisplay {
        return panelBounds
    }
    if let base = unrotatedPanelSize, base.width > 0, base.height > 0 {
        return padOrientedSize(base, rotation: rotation)
    }
    return panelBounds
}

final class PadDriver: NSObject, NSApplicationDelegate {
    private let externalOnly = CommandLine.arguments.contains("--external-only")
    private let externalPad = CommandLine.arguments.contains("--external-pad")
    private var desktop: Bool { externalOnly || externalPad }
    private var panel: CGDirectDisplayID = 0
    private var monitor: CGDirectDisplayID = 0
    private var backlight: io_service_t = 0
    private var missedBlanks = 0
    private var desktopActivity: NSObjectProtocol?

    // The DP framebuffer also exists while disconnected, with an all-zero UUID.
    // Match the physical output even when a virtual display is already online or
    // WindowServer remapped the external display UUID in DisplayUUIDMappings_v3.
    private func externalDisplay() -> CGDirectDisplayID? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("NativeGopDisplay"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            func property(_ key: String) -> String? {
                IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String
            }
            func edidAttributes() -> PadExternalEDID? {
                guard let attrs = IORegistryEntryCreateCFProperty(service, "DisplayAttributes" as CFString,
                                                                  kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? [String: Any],
                      let product = attrs["ProductAttributes"] as? [String: Any],
                      let vendor = (product["LegacyManufacturerID"] as? NSNumber)?.uint32Value,
                      let model = (product["ProductID"] as? NSNumber)?.uint32Value,
                      vendor != 0 && model != 0 else { return nil }
                let serial = (product["SerialNumber"] as? NSNumber)?.uint32Value ?? 0
                return PadExternalEDID(vendor: vendor, model: model, serial: serial)
            }
            guard property("NativeGopDisplayRole") == "external",
                  let id = property("IOMFBUUID") else { continue }
            let resolved = padResolveExternalDisplay(
                iomfbUUID: id,
                edid: edidAttributes(),
                directLookup: { raw in
                    guard let uuid = CFUUIDCreateFromString(nil, raw as CFString) else { return .miss }
                    let display = CGDisplayGetDisplayIDFromUUID(uuid)
                    guard display != 0 && CGDisplayIsOnline(display) != 0 else { return .miss }
                    return CGDisplayIsAsleep(display) == 0 ? .awake(display) : .asleep
                },
                candidates: {
                    var displays = [CGDirectDisplayID](repeating: 0, count: 16)
                    var count: UInt32 = 0
                    guard CGGetOnlineDisplayList(16, &displays, &count) == .success else { return [] }
                    return displays.prefix(Int(count)).map { d in
                        let isBuiltin = CGDisplayIsBuiltin(d) != 0 ||
                            (CGDisplayVendorNumber(d) == 0x0610 && CGDisplayModelNumber(d) == 0x8750)
                        return PadDisplayCandidate(
                            id: d,
                            isBuiltin: isBuiltin,
                            isOnline: CGDisplayIsOnline(d) != 0,
                            isAsleep: CGDisplayIsAsleep(d) != 0,
                            vendor: CGDisplayVendorNumber(d),
                            model: CGDisplayModelNumber(d),
                            serial: CGDisplaySerialNumber(d)
                        )
                    }
                }
            )
            if let resolved { return resolved }
        }
        return nil
    }

    private func builtInDisplay() -> CGDirectDisplayID? {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &displays, &count) == .success else { return nil }
        let online = displays.prefix(Int(count))
        return online.first { CGDisplayIsBuiltin($0) != 0 } ?? online.first {
            CGDisplayVendorNumber($0) == 0x0610 && CGDisplayModelNumber($0) == 0x8750
        }
    }

    private func startDesktop() -> Bool {
        guard let externalID = externalDisplay(), externalID != panel else { return false }
        monitor = externalID
        backlight = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("ErhaiBacklight"))
        guard backlight != 0 else { return false }
        // Keep all windows and the pointer on one desktop with the external monitor as
        // primary. WindowServer restores the previous layout when this helper exits.
        let mirrorAction = padDesktopMirrorAction(
            panel: panel,
            monitor: monitor,
            panelMirrors: CGDisplayMirrorsDisplay(panel),
            monitorMirrors: CGDisplayMirrorsDisplay(monitor)
        )
        if mirrorAction != .none {
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success else { return false }
            if mirrorAction == .flipMonitorMirrorToPanel {
                guard CGConfigureDisplayMirrorOfDisplay(config, monitor, kCGNullDirectDisplay) == .success else {
                    CGCancelDisplayConfiguration(config)
                    return false
                }
            }
            guard CGConfigureDisplayMirrorOfDisplay(config, panel, monitor) == .success else {
                CGCancelDisplayConfiguration(config)
                return false
            }
            guard CGCompleteDisplayConfiguration(config, .forAppOnly) == .success else { return false }
        }
        // App Nap may otherwise coalesce the lease timer while a physical mouse is in use.
        desktopActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                               reason: "外接显示器正在使用")
        return refreshDesktop()
    }

    private var mirrored: Bool {
        CGDisplayMirrorsDisplay(panel) == monitor || CGDisplayMirrorsDisplay(monitor) == panel
    }

    private func refreshDesktop() -> Bool {
        guard externalDisplay() == monitor, mirrored, allowed() else { return false }
        guard IORegistryEntrySetCFProperties(backlight,
            ["elden-panel-blank": true] as NSDictionary) == KERN_SUCCESS else { return false }
        let applied = IORegistryEntryCreateCFProperty(backlight, "elden-panel-blanked" as CFString,
                                                       kCFAllocatorDefault, 0)?.takeRetainedValue()
        missedBlanks = applied as? Bool == true ? 0 : missedBlanks + 1
        return missedBlanks < 3
    }

    private var device: IOHIDDevice?
    private var manager: IOHIDManager?
    private var parentDeathSource: DispatchSourceProcess?
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity:64)
    private var gesture = PadGesture()
    private var timer: Timer?
    private var holdTimer: Timer?
    private var hasContact = false
    private var surface = PadSurface(size: .zero, rotation: 0)
    private var unrotatedPanelSize: CGSize?
    private var bounds = CGRect.zero
    private var displays: [CGRect] = []
    private var natural = true
    private var pointerScale: CGFloat = 1.0
    private var scrollScale: CGFloat = 1.0
    private var activeTheme = TrackpadThemeSpec.defaultTheme
    private var activeGestures = TrackpadGesturesSpec.defaultGestures
    private var lastSpeedRefreshAt: TimeInterval = -.infinity
    private static let speedRefreshIntervalSec: TimeInterval = 15.0
    private let source=CGEventSource(stateID:.hidSystemState)
    private var pos: CGPoint {
        let point = CGEvent(source: nil)?.location ?? CGPoint(x: bounds.midX, y: bounds.midY)
        return PadGesture.clampPointer(point, displays: displays)
    }

    private func allowed() -> Bool {
        guard let s=CGSessionCopyCurrentDictionary() as? [String:Any] else {return false}
        return s[kCGSessionOnConsoleKey as String] as? Bool == true &&
            s[kCGSessionLoginDoneKey as String] as? Bool == true && s["CGSSessionScreenIsLocked"] as? Bool != true
    }

    func applicationDidFinishLaunching(_ n:Notification) {
        // XNU AMP 2P+6E placement: elevate HID forwarding thread QoS without hard-pinning onto 2 Prime cores.
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
        // If spawned as a hosted worker under EldenStatus, immediately release HID seize and exit on host death (even SIGKILL).
        let ppid = getppid()
        if ppid > 1 {
            let src = DispatchSource.makeProcessSource(identifier: ppid, eventMask: .exit, queue: .main)
            src.setEventHandler { [weak self] in
                self?.stop()
                _exit(0)
            }
            src.resume()
            parentDeathSource = src
        }
        guard allowed(), let internalID = builtInDisplay() else { stop(); return }
        panel = internalID
        captureUnrotatedPanelSize()
        guard externalOnly || padCanPostEvents(requestIfNeeded: true) else {
            permissionLost()
            return
        }
        let m=IOHIDManagerCreate(nil,0)
        manager=m
        let match:[String:Any]=[kIOHIDVendorIDKey:0x1af4,kIOHIDProductIDKey:0x5453,kIOHIDTransportKey:"SPI",kIOHIDPrimaryUsagePageKey:13,kIOHIDPrimaryUsageKey:4]
        IOHIDManagerSetDeviceMatching(m,match as CFDictionary)
        guard let devices=IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice>,devices.count==1, let d=devices.first,
              (IOHIDDeviceGetProperty(d,kIOHIDMaxInputReportSizeKey as CFString) as? NSNumber)?.intValue==49,
              IOHIDDeviceOpen(d,IOOptionBits(kIOHIDOptionsTypeSeizeDevice))==0 else { stop();return }
        device=d
        if desktop && !startDesktop() { stop(); return }
        refreshSpeedScales(force: true)
        rotate()
        guard device != nil else { return }
        IOHIDDeviceRegisterRemovalCallback(d, { context, _, _ in
            guard let context else { return }
            Unmanaged<PadDriver>.fromOpaque(context).takeUnretainedValue().stop()
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceRegisterInputReportCallback(d,buffer,64,{ctx,rc,_,_,id,p,n in
            guard let ctx else {return}
            let selfRef=Unmanaged<PadDriver>.fromOpaque(ctx).takeUnretainedValue()
            guard rc==0, id==1, n==49 || n==48 else {selfRef.stop(); return}
            selfRef.report(p,n:n)
        },Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(d,CFRunLoopGetMain(),CFRunLoopMode.commonModes.rawValue)
        let w=NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification,NSWorkspace.willSleepNotification,NSWorkspace.sessionDidResignActiveNotification] {
            w.addObserver(self,selector:#selector(stop),name:name,object:nil)
        }
        reloadPacks()
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(reloadPacks), name: .init("org.elden.SlotManager.reload"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(reloadPacks), name: .init("org.elden.SlotManager.safeModeChanged"), object: nil)
        DistributedNotificationCenter.default().addObserver(self,selector:#selector(stop),name:.init("com.apple.screenIsLocked"),object:nil)
        NotificationCenter.default.addObserver(self,selector:#selector(rotate),name:NSApplication.didChangeScreenParametersNotification,object:nil)
        timer = Timer.scheduledTimer(timeInterval: 1, target: self, selector: #selector(checkSession(_:)),
                                     userInfo: nil, repeats: true)
        // An external mouse may be used for the entire desktop session.
        if desktop { return }
        // Never keep a panel that isn't delivering contact reports.
        DispatchQueue.main.asyncAfter(deadline:.now()+12) { [weak self] in
            if self?.hasContact == false {self?.stop()}
        }
        NSCursor.setHiddenUntilMouseMoves(false)
        if panelOnly { move(CGPoint(x: bounds.midX, y: bounds.midY)) }
    }

    private var panelOnly: Bool {
        !desktop && !bounds.isEmpty && CGMainDisplayID() == panel &&
            CGDisplayIsInMirrorSet(panel) == 0 && NSScreen.screens.count == 1
    }

    @objc private func checkSession(_ timer: Timer) {
        guard allowed(),
              padHostIsRunning(),
              !desktop || refreshDesktop() else {
            stop()
            return
        }
        if !externalOnly && !padCanPostEvents(requestIfNeeded: false) {
            permissionLost()
            return
        }
        refreshSpeedScales(force: false)
        // A half-turn changes neither width nor height.
        if surface.rotation != panelRotation { rotate() }
    }

    private func permissionLost() {
        // Restore direct touch before Status presents the alert.
        releaseDevice()
        DistributedNotificationCenter.default().postNotificationName(
            .init("org.elden.EldenPad.postAccessDenied"), object: nil, userInfo: nil, deliverImmediately: true)
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ n:Notification) { releaseDevice() }
    func releaseDevice() {
        cancelGesture()
        if let desktopActivity {
            ProcessInfo.processInfo.endActivity(desktopActivity)
            self.desktopActivity = nil
        }
        if backlight != 0 {
            IORegistryEntrySetCFProperties(backlight, ["elden-panel-blank": false] as NSDictionary)
            IOObjectRelease(backlight)
            backlight = 0
        }
        guard let d=device else {return}
        device=nil
        timer?.invalidate()
        IOHIDDeviceUnscheduleFromRunLoop(d,CFRunLoopGetMain(),CFRunLoopMode.commonModes.rawValue)
        IOHIDDeviceClose(d,IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        if panelOnly && allowed() {
            CGWarpMouseCursorPosition(CGPoint(x:bounds.maxX-1,y:bounds.maxY-1))
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }
    @objc func stop() { releaseDevice(); NSApp.terminate(nil) }
    @objc private func reloadPacks() {
        let loaded = PadPackLoader.load()
        activeTheme = loaded.theme
        activeGestures = loaded.gestures
    }
    private func refreshSpeedScales(force: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard force || (now - lastSpeedRefreshAt >= Self.speedRefreshIntervalSec) else { return }
        lastSpeedRefreshAt = now
        let m = PadSpeedCurve.currentMultipliers()
        pointerScale = m.pointer
        scrollScale = m.scroll
        natural = UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true
    }

    private var panelRotation: Int { Int(CGDisplayRotation(panel).rounded()) }

    private func builtInNativeDisplayPixels() -> CGSize? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("NativeGopDisplay"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            let role = IORegistryEntryCreateCFProperty(service, "NativeGopDisplayRole" as CFString,
                                                       kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            guard role != "external" else { continue }
            guard let w = (IORegistryEntryCreateCFProperty(service, "DisplayWidth" as CFString,
                                                           kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.doubleValue,
                  let h = (IORegistryEntryCreateCFProperty(service, "DisplayHeight" as CFString,
                                                           kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.doubleValue,
                  w > 0, h > 0 else { continue }
            return CGSize(width: w, height: h)
        }
        return nil
    }

    private func nativeUnrotatedPanelSize() -> CGSize? {
        let nativeModeFlag: UInt32 = 0x02000000 // kDisplayModeNativeFlag
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue as Any] as CFDictionary
        let modes = (CGDisplayCopyAllDisplayModes(panel, opts) as? [CGDisplayMode] ?? []).map {
            PadPanelModeCandidate(
                width: $0.width,
                height: $0.height,
                pixelWidth: $0.pixelWidth,
                pixelHeight: $0.pixelHeight,
                isNative: ($0.ioFlags & nativeModeFlag) != 0
            )
        }
        return padNativeUnrotatedPanelSize(
            displayPixels: builtInNativeDisplayPixels(),
            modes: modes,
            rotation: panelRotation
        )
    }

    private func captureUnrotatedPanelSize() {
        let currentBounds = CGDisplayBounds(panel).size
        if CGDisplayMirrorsDisplay(panel) == kCGNullDirectDisplay,
           currentBounds.width > 0, currentBounds.height > 0 {
            unrotatedPanelSize = padOrientedSize(currentBounds, rotation: panelRotation)
        } else if unrotatedPanelSize == nil {
            unrotatedPanelSize = nativeUnrotatedPanelSize()
        }
    }

    @objc func rotate() {
        guard device != nil else { return }
        cancelGesture()
        bounds = CGDisplayBounds(panel)
        guard CGDisplayIsOnline(panel) != 0, !bounds.isEmpty, !desktop || mirrored else {
            stop()
            return
        }
        let rotation = panelRotation
        let panelMirrors = CGDisplayMirrorsDisplay(panel)
        if panelMirrors == kCGNullDirectDisplay {
            unrotatedPanelSize = padOrientedSize(bounds.size, rotation: rotation)
        } else if unrotatedPanelSize == nil {
            unrotatedPanelSize = nativeUnrotatedPanelSize()
        }
        let surfaceSize = padSurfaceSize(
            panelBounds: bounds.size,
            panelMirrors: panelMirrors,
            rotation: rotation,
            unrotatedPanelSize: unrotatedPanelSize
        )
        surface = PadSurface(size: surfaceSize, rotation: rotation)
        // Only the black-screen modes own a single, temporary mirrored desktop.
        if desktop {
            let primary = CGDisplayMirrorsDisplay(monitor)
            displays = [CGDisplayBounds(primary == 0 ? monitor : primary)]
        } else {
            displays = activeDisplayBounds()
        }
    }
    private func activeDisplayBounds() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [bounds] }
        var list = Array(repeating: CGDirectDisplayID(0), count: Int(count))
        let capacity = count
        guard CGGetActiveDisplayList(capacity, &list, &count) == .success, count > 0 else { return [bounds] }
        let rects = list.prefix(Int(count)).map { CGDisplayBounds($0) }.filter { $0.width > 0 && $0.height > 0 }
        return rects.isEmpty ? [bounds] : rects
    }
    private func click(_ type:CGEventType,_ button:CGMouseButton,_ count:Int) {
        let e=CGEvent(mouseEventSource:source,mouseType:type,mouseCursorPosition:pos,mouseButton:button)
        e?.setIntegerValueField(.mouseEventClickState,value:Int64(count))
        e?.post(tap:.cghidEventTap)
    }
    private func move(_ point: CGPoint, from old: CGPoint? = nil) {
        let location = PadGesture.clampPointer(point, displays: displays)
        let old = old ?? pos
        let e = CGEvent(mouseEventSource: source, mouseType: gesture.dragging ? .leftMouseDragged : .mouseMoved,
                        mouseCursorPosition: location, mouseButton: .left)
        e?.setDoubleValueField(.mouseEventDeltaX,value:location.x-old.x)
        e?.setDoubleValueField(.mouseEventDeltaY,value:location.y-old.y)
        e?.post(tap:.cghidEventTap)
    }

    private func cancelGesture() {
        holdTimer?.invalidate()
        holdTimer = nil
        post(gesture.cancelActive())
    }

    private func updateHoldTimer() {
        guard let deadline = gesture.holdDeadline else {
            holdTimer?.invalidate()
            holdTimer = nil
            return
        }
        guard holdTimer == nil else { return }
        holdTimer = Timer.scheduledTimer(timeInterval: max(0, deadline - ProcessInfo.processInfo.systemUptime),
                                         target: self, selector: #selector(held(_:)), userInfo: nil, repeats: false)
    }

    @objc private func held(_ timer: Timer) {
        holdTimer = nil
        post(gesture.hold(now: ProcessInfo.processInfo.systemUptime))
        updateHoldTimer()
    }

    func report(_ p: UnsafePointer<UInt8>, n: Int) {
        guard device != nil && !externalOnly else { return }
        let sample = surface.sample(UnsafeBufferPointer(start: p, count: n))
        if sample.ids != 0 { hasContact = true }
        post(gesture.frame(sample.center, ids: sample.ids, now: ProcessInfo.processInfo.systemUptime,
                           cancel: sample.cancel, span: sample.span, natural: natural,
                           pointerScale: pointerScale, scrollScale: scrollScale,
                           gestures: activeGestures))
        updateHoldTimer()
    }

    private func post(_ actions: [PadGesture.Output]) {
        for action in actions {
            switch action {
            case .button(let held, let count):
                click(held ? .leftMouseDown : .leftMouseUp, .left, count)
            case .secondary:
                click(.rightMouseDown, .right, 1)
                click(.rightMouseUp, .right, 1)
            case .middleClick:
                click(.otherMouseDown, .center, 1)
                click(.otherMouseUp, .center, 1)
            case .move(let delta):
                let old = pos
                move(CGPoint(x: old.x + delta.x, y: old.y + delta.y), from: old)
            case .scroll(let vertical, let horizontal):
                let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                    wheel1: vertical, wheel2: horizontal, wheel3: 0)
                event?.location = pos
                event?.post(tap: .cghidEventTap)
            case .swipe(let key):
                for pressed in [true,false] {
                    let e=CGEvent(keyboardEventSource:source,virtualKey:key,keyDown:pressed)
                    e?.flags = .maskControl
                    e?.post(tap:.cghidEventTap)
                }
            }
        }
    }
}

if CommandLine.arguments.contains("--probe-permissions") ||
   CommandLine.arguments.contains("--probe-permissions-file") {
    let ax = AXIsProcessTrusted()
    let post = CGPreflightPostEventAccess()
    let payload = "{\"bundleId\":\"org.elden.EldenPad\",\"axTrusted\":\(ax),\"postEvent\":\(post)}\n"
    if let idx = CommandLine.arguments.firstIndex(of: "--probe-permissions-file"),
       idx + 1 < CommandLine.arguments.count {
        try? payload.write(toFile: CommandLine.arguments[idx + 1], atomically: true, encoding: .utf8)
    } else {
        print(payload, terminator: "")
    }
    exit(0)
}

if CommandLine.arguments.contains("--request-accessibility-only") {
    if !CGPreflightPostEventAccess() {
        _ = CGRequestPostEventAccess()
    }
    if !AXIsProcessTrusted() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }
    usleep(250_000)
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let driver = PadDriver()
app.delegate=driver
app.run()
