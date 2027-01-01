// SPDX-License-Identifier: BSD-2-Clause-Patent
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

enum WindowAvoidanceTool {
    static let id = "适配窗口"
    static let symbol = "rectangle.tophalf.inset.filled"
}

enum WindowAvoidanceMode: String, Codable, CaseIterable {
    case off = "关闭"
    case portrait = "仅竖屏"
    case always = "横竖屏"

    func allowsAutomatic(isPortrait: Bool) -> Bool {
        switch self {
        case .off: return false
        case .portrait: return isPortrait
        case .always: return true
        }
    }
}

struct WindowDisplayBounds: Equatable, Sendable {
    let screen: CGRect
    let visible: CGRect

    var isPortrait: Bool { screen.height > screen.width }
}

struct WindowAvoidanceEnvironment: Equatable, Sendable {
    /// Display full bounds in CG top-left coordinates.
    let screenBounds: CGRect
    /// Display visible bounds (excluding menu bar and Dock) in CG top-left coordinates.
    let visibleBounds: CGRect
    /// Keyboard panel frame in CG top-left coordinates.
    let panelFrame: CGRect
    /// Optional drag grip frame in CG top-left coordinates.
    let gripFrame: CGRect?

    var isPortrait: Bool { screenBounds.height > screenBounds.width }
    var displayBounds: WindowDisplayBounds {
        WindowDisplayBounds(screen: screenBounds, visible: visibleBounds)
    }

    /// The top Y edge (in CG top-left coordinates) occupied by the keyboard and any grip directly above it.
    var obstacleTopY: CGFloat {
        if let grip = gripFrame, grip.maxY <= panelFrame.minY + 4 {
            let fullGripTop = min(panelFrame.minY, grip.minY)
            // In tight landscape layouts, trim the 10pt transparent padding above the centered drag pill
            // so apps get extra vertical room while keeping the pill fully visible and grabbable.
            let tightSpace = (fullGripTop - visibleBounds.minY) < 360
            if !isPortrait && tightSpace {
                return min(panelFrame.minY, fullGripTop + min(10, floor(grip.height * 0.34)))
            }
            return fullGripTop
        }
        return panelFrame.minY
    }

    var availableHeightAboveKeyboard: CGFloat {
        obstacleTopY - visibleBounds.minY
    }
}

enum WindowAvoidanceLayout {
    static let minimumUsableHeight: CGFloat = 180
    static let minimumManualHeight: CGFloat = 120
    static let positionTolerance: CGFloat = 16

    /// Converts an AppKit bottom-left screen rect into CoreGraphics top-left screen coordinates.
    static func cgRect(fromAppKit rect: CGRect, primaryScreenMaxY: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryScreenMaxY - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Picks the display currently containing `windowFrame` (center match first, then largest overlap).
    static func displayBounds(for windowFrame: CGRect, in displays: [WindowDisplayBounds],
                              fallback: WindowDisplayBounds) -> WindowDisplayBounds {
        let center = CGPoint(x: windowFrame.midX, y: windowFrame.midY)
        if let exact = displays.first(where: { $0.screen.contains(center) }) {
            return exact
        }
        var best: (display: WindowDisplayBounds, area: CGFloat)?
        for display in displays {
            let inter = windowFrame.intersection(display.screen)
            guard !inter.isNull, inter.width > 0, inter.height > 0 else { continue }
            let area = inter.width * inter.height
            if best == nil || area > best!.area {
                best = (display, area)
            }
        }
        return best?.display ?? fallback
    }

    /// Returns true if `window` primarily resides on the same display as `env`.
    static func isWindowOnSameScreen(_ window: CGRect, env: WindowAvoidanceEnvironment) -> Bool {
        let inter = window.intersection(env.screenBounds)
        guard !inter.isNull, window.width > 0, window.height > 0 else { return false }
        let areaRatio = (inter.width * inter.height) / (window.width * window.height)
        return areaRatio >= 0.45 || env.screenBounds.contains(CGPoint(x: window.midX, y: window.midY))
    }

    /// Computes the target CG frame to fit `window` above the keyboard.
    /// - Parameter manual: When true (toolbar button click), always snaps the window cleanly to fill
    ///   the full upper area above the keyboard in both portrait and landscape. When false (automatic
    ///   avoidance), only adjusts windows that actually overlap a lower-half keyboard, preserving
    ///   horizontal bounds.
    static func fittedFrame(for window: CGRect, in env: WindowAvoidanceEnvironment, manual: Bool) -> CGRect? {
        guard isWindowOnSameScreen(window, env: env) else { return nil }
        let availHeight = env.availableHeightAboveKeyboard
        let minHeight = manual ? minimumManualHeight : minimumUsableHeight
        guard availHeight >= minHeight else { return nil }
        let topY = env.visibleBounds.minY
        let bottomY = env.obstacleTopY

        if manual {
            return CGRect(x: env.visibleBounds.minX.rounded(), y: topY.rounded(),
                          width: env.visibleBounds.width.rounded(), height: availHeight.rounded())
        }

        // Automatic mode: only avoid keyboards anchored in the lower half of the display.
        guard env.panelFrame.midY >= env.visibleBounds.midY else { return nil }
        let overlapsHorizontally = window.maxX > env.panelFrame.minX + 4 && window.minX < env.panelFrame.maxX - 4
        let overlapsVertically = window.maxY > bottomY + 2 && window.minY < env.panelFrame.maxY - 2
        guard overlapsHorizontally && overlapsVertically else { return nil }

        let targetY: CGFloat
        let targetHeight: CGFloat
        if window.height <= availHeight {
            targetHeight = window.height
            targetY = max(topY, bottomY - targetHeight)
        } else {
            targetY = topY
            targetHeight = availHeight
        }
        return CGRect(x: window.minX.rounded(), y: targetY.rounded(),
                      width: window.width.rounded(), height: targetHeight.rounded())
    }

    /// Detects whether an untracked window is already neatly docked between the menu bar and keyboard
    /// in portrait mode (e.g., manually arranged before the keyboard hid for the first time).
    static func isPreDockedAboveKeyboard(_ window: CGRect, in env: WindowAvoidanceEnvironment) -> Bool {
        guard env.isPortrait, isWindowOnSameScreen(window, env: env) else { return false }
        let nearTop = abs(window.minY - env.visibleBounds.minY) <= 18
        let nearKeyboardTop = abs(window.maxY - env.obstacleTopY) <= 24
        let wideEnough = window.width >= env.visibleBounds.width - 48
        let notAlreadyFull = window.height < env.visibleBounds.height - 60
        return nearTop && nearKeyboardTop && wideEnough && notAlreadyFull
    }

    static func framesApproximatelyEqual(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = positionTolerance) -> Bool {
        abs(a.minX - b.minX) <= tolerance &&
        abs(a.minY - b.minY) <= tolerance &&
        abs(a.width - b.width) <= tolerance &&
        abs(a.height - b.height) <= tolerance
    }

    static func horizontalBoundsDiffer(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = positionTolerance) -> Bool {
        abs(a.minX - b.minX) > tolerance || abs(a.width - b.width) > tolerance
    }

    static func didRestoreSucceed(applied: CGRect?, before: CGRect, target: CGRect) -> Bool {
        guard let applied else { return false }
        let moved = !framesApproximatelyEqual(applied, before, tolerance: 2)
        let aligned = framesApproximatelyEqual(applied, target, tolerance: positionTolerance)
        return moved || aligned
    }

    /// Resolves the effective post-write frame after an AX mutation.
    /// - When `allowUnverifiedWrite` is true (fit operations), if at least one AX write succeeded
    ///   before a post-write readback returned `nil`, synthesizes the expected frame on the
    ///   succeeded axes so the caller still records `originalFrame` for later restoration.
    /// - When `allowUnverifiedWrite` is false (restore operations), requires verified readback
    ///   before confirming convergence.
    static func resolvedAppliedFrame(before: CGRect, target: CGRect, readAfter: CGRect?,
                                     wrotePosition: Bool, wroteSize: Bool,
                                     allowUnverifiedWrite: Bool) -> CGRect? {
        if let readAfter { return readAfter }
        guard allowUnverifiedWrite, wrotePosition || wroteSize else { return nil }
        return CGRect(
            x: wrotePosition ? target.minX : before.minX,
            y: wrotePosition ? target.minY : before.minY,
            width: wroteSize ? target.width : before.width,
            height: wroteSize ? target.height : before.height
        )
    }

    /// Returns the subset of `current` displays whose full screen bounds remained unchanged from `previous`.
    static func unchangedDisplays(previous: [WindowDisplayBounds],
                                  current: [WindowDisplayBounds]) -> [WindowDisplayBounds] {
        current.filter { cur in
            previous.contains { prev in
                framesApproximatelyEqual(prev.screen, cur.screen, tolerance: 2)
            }
        }
    }

    /// Computes the frame to restore when the keyboard hides or the user toggles the fit button off.
    /// Returns nil if the user manually moved or resized the window vertically away from `record.appliedFrame`.
    static func restoredFrame(for record: WindowAvoidanceRecord, currentFrame: CGRect,
                              visibleBounds: CGRect, isPortrait: Bool,
                              expandOnHide: Bool, forceOriginalOnly: Bool = false) -> CGRect? {
        let verticalUnchanged =
            abs(currentFrame.minY - record.appliedFrame.minY) <= positionTolerance &&
            abs(currentFrame.height - record.appliedFrame.height) <= positionTolerance
        guard verticalUnchanged else { return nil }

        let horizontalUnchanged =
            !record.userAdjustedHorizontal &&
            !horizontalBoundsDiffer(currentFrame, record.appliedFrame)

        let shouldExpand: Bool
        if forceOriginalOnly || !expandOnHide {
            shouldExpand = false
        } else {
            let originalWasFullish = record.originalFrame.height >= record.visibleBoundsAtFit.height - 48
            shouldExpand = record.fittedManually || (isPortrait && (record.wasPreDocked || originalWasFullish))
        }

        if shouldExpand {
            if horizontalUnchanged && (record.fittedManually || record.wasPreDocked || record.originalFrame.width >= visibleBounds.width - 48) {
                return CGRect(x: visibleBounds.minX.rounded(), y: visibleBounds.minY.rounded(),
                              width: visibleBounds.width.rounded(), height: visibleBounds.height.rounded())
            }
            let clampedW = min(currentFrame.width, visibleBounds.width)
            let clampedX = max(visibleBounds.minX, min(currentFrame.minX, visibleBounds.maxX - clampedW))
            return CGRect(x: clampedX.rounded(), y: visibleBounds.minY.rounded(),
                          width: clampedW.rounded(), height: visibleBounds.height.rounded())
        }

        let targetX = horizontalUnchanged ? record.originalFrame.minX : currentFrame.minX
        let targetW = horizontalUnchanged ? record.originalFrame.width : currentFrame.width
        let clampedW = min(targetW, visibleBounds.width)
        let clampedH = min(record.originalFrame.height, visibleBounds.height)
        let clampedX = max(visibleBounds.minX, min(targetX, visibleBounds.maxX - clampedW))
        let clampedY = max(visibleBounds.minY, min(record.originalFrame.minY, visibleBounds.maxY - clampedH))
        return CGRect(x: clampedX.rounded(), y: clampedY.rounded(),
                      width: clampedW.rounded(), height: clampedH.rounded())
    }

    /// Computes the updated CG frame for an already-tracked window when the keyboard changes
    /// height, switches layout, or moves while visible.
    /// - Preserves any manual horizontal resize/move made by the user across successive refits.
    /// - Allows pre-docked portrait windows (`wasPreDocked == true`) to both shrink AND grow
    ///   downward when the keyboard height changes.
    /// - Restores vertically if the keyboard shrinks/moves completely clear of an automatically
    ///   shifted smaller window.
    static func refittedFrame(for record: WindowAvoidanceRecord, currentFrame: CGRect,
                              in env: WindowAvoidanceEnvironment,
                              windowDisplayVisibleBounds: CGRect? = nil) -> CGRect? {
        let verticalUnchanged =
            abs(currentFrame.minY - record.appliedFrame.minY) <= positionTolerance &&
            abs(currentFrame.height - record.appliedFrame.height) <= positionTolerance
        guard verticalUnchanged else { return nil }

        let horizontalUnchanged =
            !record.userAdjustedHorizontal &&
            !horizontalBoundsDiffer(currentFrame, record.appliedFrame)

        let baseX = horizontalUnchanged ? record.originalFrame.minX : currentFrame.minX
        let baseW = horizontalUnchanged ? record.originalFrame.width : currentFrame.width
        let effectiveBase: CGRect
        if record.wasPreDocked && env.isPortrait {
            effectiveBase = CGRect(x: baseX, y: env.visibleBounds.minY,
                                   width: baseW, height: env.visibleBounds.height)
        } else {
            effectiveBase = CGRect(x: baseX, y: record.originalFrame.minY,
                                   width: baseW, height: record.originalFrame.height)
        }

        if let target = fittedFrame(for: effectiveBase, in: env, manual: record.fittedManually) {
            if record.fittedManually && !horizontalUnchanged {
                return CGRect(x: currentFrame.minX.rounded(), y: target.minY,
                              width: currentFrame.width.rounded(), height: target.height)
            }
            return target
        }

        if !record.fittedManually && !record.wasPreDocked {
            let fallbackVisible = windowDisplayVisibleBounds ?? env.visibleBounds
            let clampedW = min(baseW, fallbackVisible.width)
            let clampedH = min(record.originalFrame.height, fallbackVisible.height)
            let clampedX = max(fallbackVisible.minX, min(baseX, fallbackVisible.maxX - clampedW))
            let clampedY = max(fallbackVisible.minY, min(record.originalFrame.minY, fallbackVisible.maxY - clampedH))
            return CGRect(x: clampedX.rounded(), y: clampedY.rounded(),
                          width: clampedW.rounded(), height: clampedH.rounded())
        }
        return nil
    }
}

struct WindowAvoidanceRecord: Equatable, Sendable {
    let originalFrame: CGRect
    var appliedFrame: CGRect
    let visibleBoundsAtFit: CGRect
    var fittedManually: Bool
    var wasPreDocked: Bool
    var userAdjustedHorizontal: Bool = false
}

/// Pure, deterministic tracker for windows currently adjusted above the keyboard.
struct WindowAvoidanceState<Key: Hashable> {
    private(set) var records: [Key: WindowAvoidanceRecord] = [:]

    var isEmpty: Bool { records.isEmpty }

    func isTracked(_ key: Key) -> Bool {
        records[key] != nil
    }

    /// Computes a fit action for `key` given its current frame. Never overwrites `originalFrame`
    /// if the window is already tracked (e.g., when keyboard resizes or switches layout).
    func planFit(for key: Key, currentFrame: CGRect, in env: WindowAvoidanceEnvironment,
                 manual: Bool) -> CGRect? {
        let baseFrame = records[key]?.originalFrame ?? currentFrame
        guard let target = WindowAvoidanceLayout.fittedFrame(for: baseFrame, in: env, manual: manual) else {
            return nil
        }
        if !manual && WindowAvoidanceLayout.framesApproximatelyEqual(currentFrame, target, tolerance: 2) {
            return nil
        }
        return target
    }

    mutating func recordFit(for key: Key, originalFrame: CGRect, appliedFrame: CGRect,
                            in env: WindowAvoidanceEnvironment, manual: Bool, wasPreDocked: Bool,
                            userAdjustedHorizontal: Bool = false, resetHorizontalOverride: Bool = false) {
        if var existing = records[key] {
            existing.appliedFrame = appliedFrame
            existing.fittedManually = existing.fittedManually || manual
            if resetHorizontalOverride {
                existing.userAdjustedHorizontal = false
            } else {
                existing.userAdjustedHorizontal = existing.userAdjustedHorizontal || userAdjustedHorizontal
            }
            records[key] = existing
        } else {
            records[key] = WindowAvoidanceRecord(
                originalFrame: originalFrame,
                appliedFrame: appliedFrame,
                visibleBoundsAtFit: env.visibleBounds,
                fittedManually: manual,
                wasPreDocked: wasPreDocked,
                userAdjustedHorizontal: resetHorizontalOverride ? false : userAdjustedHorizontal
            )
        }
    }

    mutating func remove(_ key: Key) -> WindowAvoidanceRecord? {
        records.removeValue(forKey: key)
    }

    mutating func removeAll() -> [(Key, WindowAvoidanceRecord)] {
        let items = Array(records)
        records.removeAll()
        return items
    }
}

enum WindowFitFeedback: Equatable, Sendable {
    case fitted
    case fittedMinHeight
    case restored
    case expanded
    case needsAccessibility
    case unavailable
    case noSpace

    var message: String {
        switch self {
        case .fitted: return "窗口已适配到键盘上方"
        case .fittedMinHeight: return "已适配（受应用最小高度限制）"
        case .restored: return "窗口已恢复"
        case .expanded: return "窗口已充满屏幕"
        case .needsAccessibility: return "请先开启辅助功能"
        case .unavailable: return "当前窗口不支持调整"
        case .noSpace: return "键盘上方空间不足"
        }
    }
}

struct WindowAvoidanceDriver<Key: Hashable> {
    let resolveFrontmostWindow: (pid_t) -> (Key, CGRect)?
    let readFrame: (Key) -> CGRect?
    let isWindowAdjustable: (Key) -> Bool
    let isWindowMinimized: (Key) -> Bool
    let applyFrame: (_ target: CGRect, _ key: Key, _ bounds: CGRect, _ timeout: Float?, _ allowUnverifiedWrite: Bool) -> CGRect?
    let pidOf: (Key) -> pid_t

    init(resolveFrontmostWindow: @escaping (pid_t) -> (Key, CGRect)?,
         readFrame: @escaping (Key) -> CGRect?,
         isWindowAdjustable: @escaping (Key) -> Bool,
         isWindowMinimized: @escaping (Key) -> Bool = { _ in false },
         applyFrame: @escaping (_ target: CGRect, _ key: Key, _ bounds: CGRect, _ timeout: Float?, _ allowUnverifiedWrite: Bool) -> CGRect?,
         pidOf: @escaping (Key) -> pid_t) {
        self.resolveFrontmostWindow = resolveFrontmostWindow
        self.readFrame = readFrame
        self.isWindowAdjustable = isWindowAdjustable
        self.isWindowMinimized = isWindowMinimized
        self.applyFrame = applyFrame
        self.pidOf = pidOf
    }
}

/// Serialized worker state owned exclusively by `queue` so fit writes, bookkeeping, and hide/exit
/// restoration never race against main-actor completion delivery.
final class WindowAvoidanceSession<Key: Hashable>: @unchecked Sendable {
    let queue: DispatchQueue
    private let driver: WindowAvoidanceDriver<Key>
    private let lock = NSLock()
    private var cancelGeneration: UInt64 = 0
    // Mutated exclusively on `queue`.
    private var state = WindowAvoidanceState<Key>()

    init(label: String, driver: WindowAvoidanceDriver<Key>) {
        self.queue = DispatchQueue(label: label, qos: .userInitiated)
        self.driver = driver
    }

    func currentGeneration() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return cancelGeneration
    }

    @discardableResult
    func advanceGeneration() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        cancelGeneration &+= 1
        return cancelGeneration
    }

    private func isCancelled(_ ticket: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return ticket < cancelGeneration
    }

    private func trackedPids() -> Set<pid_t> {
        Set(state.records.keys.map(driver.pidOf))
    }

    /// Reads a snapshot of tracked records for tests and diagnostics.
    func snapshotRecordsForTesting() -> [Key: WindowAvoidanceRecord] {
        queue.sync { state.records }
    }

    func toggleFit(pid: pid_t, env: WindowAvoidanceEnvironment, displays: [WindowDisplayBounds],
                   expandOnHide: Bool, onFittedPids: @escaping @Sendable (Set<pid_t>) -> Void,
                   completion: @escaping @Sendable (WindowFitFeedback) -> Void) {
        let ticket = currentGeneration()
        queue.async { [self] in
            guard !isCancelled(ticket) else { return }
            guard let (key, currentFrame) = driver.resolveFrontmostWindow(pid) else {
                completion(.unavailable)
                return
            }

            if let existing = state.records[key],
               WindowAvoidanceLayout.framesApproximatelyEqual(currentFrame, existing.appliedFrame),
               (existing.wasPreDocked || !WindowAvoidanceLayout.framesApproximatelyEqual(existing.appliedFrame, existing.originalFrame, tolerance: 4))
            {
                let targetDisplay = WindowAvoidanceLayout.displayBounds(
                    for: currentFrame, in: displays, fallback: env.displayBounds
                )
                if let restore = WindowAvoidanceLayout.restoredFrame(
                    for: existing, currentFrame: currentFrame,
                    visibleBounds: targetDisplay.visible, isPortrait: targetDisplay.isPortrait,
                    expandOnHide: expandOnHide
                ) {
                    let applied = driver.applyFrame(restore, key, targetDisplay.screen, nil, false)
                    guard WindowAvoidanceLayout.didRestoreSucceed(applied: applied, before: currentFrame, target: restore),
                          let applied else {
                        completion(.unavailable)
                        return
                    }
                    let expanded = expandOnHide &&
                        abs(applied.height - targetDisplay.visible.height) <= 4 &&
                        abs(applied.width - targetDisplay.visible.width) <= 4
                    _ = state.remove(key)
                    onFittedPids(trackedPids())
                    completion(expanded ? .expanded : .restored)
                    return
                }
            }

            let baseFrame = state.records[key]?.originalFrame ?? currentFrame
            let preDocked = state.records[key]?.wasPreDocked ??
                WindowAvoidanceLayout.isPreDockedAboveKeyboard(currentFrame, in: env)
            guard let target = WindowAvoidanceLayout.fittedFrame(for: baseFrame, in: env, manual: true) else {
                completion(.noSpace)
                return
            }
            guard let applied = driver.applyFrame(target, key, env.screenBounds, nil, true) else {
                completion(.unavailable)
                return
            }
            let moved = !WindowAvoidanceLayout.framesApproximatelyEqual(applied, currentFrame, tolerance: 2)
            let alignedTopAndWidth =
                abs(applied.minY - target.minY) <= WindowAvoidanceLayout.positionTolerance &&
                abs(applied.width - target.width) <= 32
            let hitMinHeight = applied.height > target.height + 12

            guard moved || alignedTopAndWidth else {
                completion(.unavailable)
                return
            }
            state.recordFit(for: key, originalFrame: baseFrame, appliedFrame: applied,
                            in: env, manual: true, wasPreDocked: preDocked,
                            resetHorizontalOverride: true)
            onFittedPids(trackedPids())
            completion(hitMinHeight ? .fittedMinHeight : .fitted)
        }
    }

    func applyAutomatic(pid: pid_t, env: WindowAvoidanceEnvironment,
                        onFittedPids: @escaping @Sendable (Set<pid_t>) -> Void) {
        let ticket = currentGeneration()
        queue.async { [self] in
            guard !isCancelled(ticket) else { return }
            guard let (key, currentFrame) = driver.resolveFrontmostWindow(pid) else { return }

            if state.records[key] == nil,
               WindowAvoidanceLayout.isPreDockedAboveKeyboard(currentFrame, in: env) {
                state.recordFit(for: key, originalFrame: currentFrame, appliedFrame: currentFrame,
                                in: env, manual: false, wasPreDocked: true)
                onFittedPids(trackedPids())
                return
            }

            let existing = state.records[key]
            if let existing {
                let verticalUnchanged =
                    abs(currentFrame.minY - existing.appliedFrame.minY) <= WindowAvoidanceLayout.positionTolerance &&
                    abs(currentFrame.height - existing.appliedFrame.height) <= WindowAvoidanceLayout.positionTolerance
                guard verticalUnchanged else { return }
            }
            let horizontalChanged = existing.map {
                WindowAvoidanceLayout.horizontalBoundsDiffer(currentFrame, $0.appliedFrame)
            } ?? false
            let baseFrame: CGRect
            if let existing {
                let keepHorizontal = existing.userAdjustedHorizontal || horizontalChanged
                baseFrame = CGRect(
                    x: keepHorizontal ? currentFrame.minX : existing.originalFrame.minX,
                    y: existing.originalFrame.minY,
                    width: keepHorizontal ? currentFrame.width : existing.originalFrame.width,
                    height: existing.originalFrame.height
                )
            } else {
                baseFrame = currentFrame
            }

            guard let target = WindowAvoidanceLayout.fittedFrame(for: baseFrame, in: env, manual: false) else {
                return
            }
            guard !WindowAvoidanceLayout.framesApproximatelyEqual(currentFrame, target, tolerance: 2) else {
                if horizontalChanged {
                    state.recordFit(for: key, originalFrame: existing?.originalFrame ?? currentFrame,
                                    appliedFrame: currentFrame, in: env, manual: existing?.fittedManually ?? false,
                                    wasPreDocked: existing?.wasPreDocked ?? false, userAdjustedHorizontal: true)
                }
                return
            }
            guard let applied = driver.applyFrame(target, key, env.screenBounds, nil, true) else { return }
            guard !WindowAvoidanceLayout.framesApproximatelyEqual(applied, currentFrame, tolerance: 2)
                || WindowAvoidanceLayout.framesApproximatelyEqual(applied, target) else { return }
            state.recordFit(for: key, originalFrame: existing?.originalFrame ?? currentFrame,
                            appliedFrame: applied, in: env, manual: existing?.fittedManually ?? false,
                            wasPreDocked: existing?.wasPreDocked ?? false,
                            userAdjustedHorizontal: horizontalChanged)
            onFittedPids(trackedPids())
        }
    }

    func applyFrameChange(env: WindowAvoidanceEnvironment,
                          displays: [WindowDisplayBounds] = [],
                          autoFrontPid: pid_t?,
                          onFittedPids: @escaping @Sendable (Set<pid_t>) -> Void,
                          onComplete: @escaping @Sendable () -> Void) {
        let ticket = currentGeneration()
        queue.async { [self] in
            defer { onComplete() }
            guard !isCancelled(ticket) else { return }
            let tracked = Array(state.records)
            let trackedKeys = Set(tracked.map(\.0))
            var changedPids = false

            for (key, record) in tracked {
                guard !isCancelled(ticket) else { break }
                guard let current = driver.readFrame(key) else { continue }
                let horizontalChanged = WindowAvoidanceLayout.horizontalBoundsDiffer(current, record.appliedFrame)
                let windowDisplay = WindowAvoidanceLayout.displayBounds(
                    for: current, in: displays, fallback: env.displayBounds
                )
                guard let target = WindowAvoidanceLayout.refittedFrame(
                    for: record, currentFrame: current, in: env,
                    windowDisplayVisibleBounds: windowDisplay.visible
                ) else { continue }
                if !WindowAvoidanceLayout.framesApproximatelyEqual(current, target, tolerance: 2) {
                    if let applied = driver.applyFrame(target, key, windowDisplay.screen, nil, true) {
                        state.recordFit(for: key, originalFrame: record.originalFrame,
                                        appliedFrame: applied, in: env,
                                        manual: record.fittedManually,
                                        wasPreDocked: record.wasPreDocked,
                                        userAdjustedHorizontal: horizontalChanged)
                    }
                } else if horizontalChanged && !record.userAdjustedHorizontal {
                    state.recordFit(for: key, originalFrame: record.originalFrame,
                                    appliedFrame: record.appliedFrame, in: env,
                                    manual: record.fittedManually,
                                    wasPreDocked: record.wasPreDocked,
                                    userAdjustedHorizontal: true)
                }
            }

            if !isCancelled(ticket), let pid = autoFrontPid,
               let (key, currentFrame) = driver.resolveFrontmostWindow(pid),
               !trackedKeys.contains(key) {
                if WindowAvoidanceLayout.isPreDockedAboveKeyboard(currentFrame, in: env) {
                    state.recordFit(for: key, originalFrame: currentFrame, appliedFrame: currentFrame,
                                    in: env, manual: false, wasPreDocked: true)
                    changedPids = true
                } else if let target = WindowAvoidanceLayout.fittedFrame(for: currentFrame, in: env, manual: false),
                          !WindowAvoidanceLayout.framesApproximatelyEqual(currentFrame, target, tolerance: 2),
                          let applied = driver.applyFrame(target, key, env.screenBounds, nil, true),
                          (!WindowAvoidanceLayout.framesApproximatelyEqual(applied, currentFrame, tolerance: 2)
                           || WindowAvoidanceLayout.framesApproximatelyEqual(applied, target)) {
                    state.recordFit(for: key, originalFrame: currentFrame, appliedFrame: applied,
                                    in: env, manual: false, wasPreDocked: false)
                    changedPids = true
                }
            }

            if changedPids {
                onFittedPids(trackedPids())
            }
        }
    }

    /// Runs serialized behind any in-flight AX fit so `state.records` reflects the true last
    /// applied frame before restoring every tracked window against its own current display.
    func hideAndRestore(env: WindowAvoidanceEnvironment?, displays: [WindowDisplayBounds],
                        fallbackAutoPid: pid_t?, expandOnHide: Bool,
                        onFittedPids: @escaping @Sendable (Set<pid_t>) -> Void) {
        advanceGeneration()
        queue.async { [self] in
            performRestore(env: env, displays: displays, fallbackAutoPid: fallbackAutoPid,
                           expandOnHide: expandOnHide, timeout: nil)
            onFittedPids(trackedPids())
        }
    }

    @discardableResult
    func restoreAllSynchronously(env: WindowAvoidanceEnvironment?, displays: [WindowDisplayBounds],
                               expandOnHide: Bool) -> Set<pid_t> {
        advanceGeneration()
        return queue.sync {
            performRestore(env: env, displays: displays, fallbackAutoPid: nil,
                           expandOnHide: expandOnHide, timeout: 0.08)
            return trackedPids()
        }
    }

    func clearAll(onFittedPids: @escaping @Sendable (Set<pid_t>) -> Void) {
        advanceGeneration()
        queue.async { [self] in
            _ = state.removeAll()
            onFittedPids(trackedPids())
        }
    }

    /// Drops tracked records whose windows reside on changed/removed displays while preserving
    /// records for windows still residing on unchanged displays.
    func clearRecordsOnChangedDisplays(unchangedDisplays: [WindowDisplayBounds],
                                       onFittedPids: @escaping @Sendable (Set<pid_t>) -> Void) {
        advanceGeneration()
        queue.async { [self] in
            if unchangedDisplays.isEmpty {
                _ = state.removeAll()
            } else {
                for (key, record) in Array(state.records) {
                    let frame = driver.readFrame(key) ?? record.appliedFrame
                    let onUnchangedDisplay = unchangedDisplays.contains { display in
                        let center = CGPoint(x: frame.midX, y: frame.midY)
                        if display.screen.contains(center) { return true }
                        let inter = frame.intersection(display.screen)
                        guard !inter.isNull, frame.width > 0, frame.height > 0 else { return false }
                        return (inter.width * inter.height) / (frame.width * frame.height) >= 0.45
                    }
                    if !onUnchangedDisplay {
                        _ = state.remove(key)
                    }
                }
            }
            onFittedPids(trackedPids())
        }
    }

    func clearImmediatelyForUntrusted(onFittedPids: @escaping @Sendable (Set<pid_t>) -> Void) {
        advanceGeneration()
        queue.async { [self] in
            _ = state.removeAll()
            onFittedPids(trackedPids())
        }
    }

    private func performRestore(env: WindowAvoidanceEnvironment?, displays: [WindowDisplayBounds],
                                fallbackAutoPid: pid_t?, expandOnHide: Bool, timeout: Float?) {
        let tracked = Array(state.records)
        guard !tracked.isEmpty || fallbackAutoPid != nil else { return }
        guard let env else {
            _ = state.removeAll()
            return
        }

        let fallbackDisplay = env.displayBounds
        for (key, record) in tracked {
            if driver.isWindowMinimized(key) {
                // Temporarily minimized; keep its restoration record until it is unminimized.
                continue
            }
            guard let current = driver.readFrame(key) else {
                // Window is closed or inaccessible; drop stale tracking record.
                _ = state.remove(key)
                continue
            }
            guard driver.isWindowAdjustable(key) else {
                // Temporarily non-adjustable (e.g. minimized or transitioning); keep its record.
                continue
            }
            let targetDisplay = WindowAvoidanceLayout.displayBounds(
                for: current, in: displays, fallback: fallbackDisplay
            )
            guard let restore = WindowAvoidanceLayout.restoredFrame(
                for: record, currentFrame: current,
                visibleBounds: targetDisplay.visible, isPortrait: targetDisplay.isPortrait,
                expandOnHide: expandOnHide
            ) else {
                // User manually moved or resized vertically; stop tracking so we do not fight them.
                _ = state.remove(key)
                continue
            }
            let applied = driver.applyFrame(restore, key, targetDisplay.screen, timeout, false)
            if WindowAvoidanceLayout.didRestoreSucceed(applied: applied, before: current, target: restore) {
                _ = state.remove(key)
            }
        }

        // If no tracked record existed yet, still expand a pre-docked portrait window smoothly on hide.
        if tracked.isEmpty, let pid = fallbackAutoPid, env.isPortrait, expandOnHide,
           let (key, current) = driver.resolveFrontmostWindow(pid),
           WindowAvoidanceLayout.isPreDockedAboveKeyboard(current, in: env) {
            let targetDisplay = WindowAvoidanceLayout.displayBounds(
                for: current, in: displays, fallback: fallbackDisplay
            )
            _ = driver.applyFrame(targetDisplay.visible, key, targetDisplay.screen, timeout, false)
        }
    }
}

private struct AXWindowKey: Hashable, @unchecked Sendable {
    let pid: pid_t
    let element: AXUIElement
}

/// Manages non-blocking Accessibility window adjustments on a serial background queue.
@MainActor
final class WindowAvoidanceController {
    private static let excludedBundleIDs: Set<String> = [
        "org.elden.EldenKeyboard",
        "com.apple.dock",
        "com.apple.Spotlight",
        "com.apple.campo",
        "com.apple.notificationcenterui",
        "com.apple.controlcenter",
        "com.apple.WindowManager",
        "com.apple.loginwindow",
        "com.apple.ScreenSaver.Engine",
    ]

    private let session: WindowAvoidanceSession<AXWindowKey>
    private var trackedPids = Set<pid_t>()
    private var lastExternalApp: NSRunningApplication?
    private var lastEnvironment: WindowAvoidanceEnvironment?
    private var lastDisplays: [WindowDisplayBounds] = []
    private var frameChangeInFlight = false
    private var pendingFrameChange: (env: WindowAvoidanceEnvironment, mode: WindowAvoidanceMode)?

    var onActiveWindowFittedChanged: ((Bool) -> Void)?

    init() {
        self.session = WindowAvoidanceSession<AXWindowKey>(
            label: "org.elden.EldenKeyboard.windowAvoidance",
            driver: WindowAvoidanceDriver<AXWindowKey>(
                resolveFrontmostWindow: { pid in
                    guard let (win, frame) = Self.resolveFrontmostWindow(pid: pid) else { return nil }
                    return (AXWindowKey(pid: pid, element: win), frame)
                },
                readFrame: { key in Self.readFrame(of: key.element) },
                isWindowAdjustable: { key in Self.isWindowAdjustable(key.element) },
                isWindowMinimized: { key in Self.isWindowMinimized(key.element) },
                applyFrame: { target, key, bounds, timeout, allowUnverifiedWrite in
                    if let timeout { AXUIElementSetMessagingTimeout(key.element, timeout) }
                    return Self.applyFrame(
                        target, to: key.element, pid: key.pid, bounds: bounds,
                        appTimeout: timeout ?? 0.12, allowUnverifiedWrite: allowUnverifiedWrite
                    )
                },
                pidOf: { $0.pid }
            )
        )
    }

    func noteActiveApplication(_ app: NSRunningApplication?) {
        guard let app, isEligibleApp(app) else { return }
        lastExternalApp = app
        publishFittedState()
    }

    func makeEnvironment(panel: NSWindow, grip: NSWindow?) -> WindowAvoidanceEnvironment? {
        guard let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first else { return nil }
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
        let screenCG = WindowAvoidanceLayout.cgRect(fromAppKit: screen.frame, primaryScreenMaxY: primaryMaxY)
        let visibleCG = WindowAvoidanceLayout.cgRect(fromAppKit: screen.visibleFrame, primaryScreenMaxY: primaryMaxY)
        let panelCG = WindowAvoidanceLayout.cgRect(fromAppKit: panel.frame, primaryScreenMaxY: primaryMaxY)
        let gripCG: CGRect?
        if let grip {
            if grip.isVisible {
                gripCG = WindowAvoidanceLayout.cgRect(fromAppKit: grip.frame, primaryScreenMaxY: primaryMaxY)
            } else {
                let computed = KeyboardGeometry.gripFrame(for: panel.frame, in: screen.visibleFrame)
                gripCG = WindowAvoidanceLayout.cgRect(fromAppKit: computed, primaryScreenMaxY: primaryMaxY)
            }
        } else {
            gripCG = nil
        }
        return WindowAvoidanceEnvironment(screenBounds: screenCG, visibleBounds: visibleCG,
                                          panelFrame: panelCG, gripFrame: gripCG)
    }

    private func captureDisplays() -> [WindowDisplayBounds] {
        guard let primaryMaxY = NSScreen.screens.first?.frame.maxY else { return [] }
        return NSScreen.screens.map { screen in
            WindowDisplayBounds(
                screen: WindowAvoidanceLayout.cgRect(fromAppKit: screen.frame, primaryScreenMaxY: primaryMaxY),
                visible: WindowAvoidanceLayout.cgRect(fromAppKit: screen.visibleFrame, primaryScreenMaxY: primaryMaxY)
            )
        }
    }

    private func isEligibleApp(_ app: NSRunningApplication) -> Bool {
        guard app.processIdentifier != getpid(), !app.isTerminated else { return false }
        if let id = app.bundleIdentifier, Self.excludedBundleIDs.contains(id) { return false }
        return true
    }

    private func targetApplication() -> NSRunningApplication? {
        if let front = NSWorkspace.shared.frontmostApplication, isEligibleApp(front) {
            lastExternalApp = front
            return front
        }
        if let last = lastExternalApp, isEligibleApp(last) {
            return last
        }
        return nil
    }

    private func publishFittedState() {
        let activePid = targetApplication()?.processIdentifier
        let fitted = activePid.map { trackedPids.contains($0) } ?? false
        onActiveWindowFittedChanged?(fitted)
    }

    private func updateTrackedPids(_ pids: Set<pid_t>) {
        trackedPids = pids
        publishFittedState()
    }

    /// Manual toolbar button action: fits the frontmost app's first standard window above the keyboard,
    /// or toggles it back to its restored/expanded frame if already fitted above the keyboard.
    func toggleFitFrontmostWindow(panel: NSWindow, grip: NSWindow?, expandOnHide: Bool,
                                  completion: @escaping @MainActor (WindowFitFeedback) -> Void) {
        guard AXIsProcessTrusted() else {
            completion(.needsAccessibility)
            return
        }
        guard let env = makeEnvironment(panel: panel, grip: grip) else {
            completion(.unavailable)
            return
        }
        guard env.availableHeightAboveKeyboard >= WindowAvoidanceLayout.minimumManualHeight else {
            completion(.noSpace)
            return
        }
        guard let app = targetApplication() else {
            completion(.unavailable)
            return
        }
        lastEnvironment = env
        let displays = captureDisplays()
        lastDisplays = displays
        session.toggleFit(
            pid: app.processIdentifier, env: env, displays: displays, expandOnHide: expandOnHide,
            onFittedPids: { [weak self] pids in
                Task { @MainActor [weak self] in self?.updateTrackedPids(pids) }
            },
            completion: { feedback in
                Task { @MainActor in completion(feedback) }
            }
        )
    }

    /// Automatically fits the frontmost window when the keyboard appears or the active app changes.
    func applyAutomaticIfNeeded(panel: NSWindow, grip: NSWindow?, mode: WindowAvoidanceMode) {
        guard AXIsProcessTrusted() else { return }
        guard let env = makeEnvironment(panel: panel, grip: grip) else { return }
        lastEnvironment = env
        lastDisplays = captureDisplays()
        guard mode.allowsAutomatic(isPortrait: env.isPortrait) else { return }
        guard let app = targetApplication() else { return }
        session.applyAutomatic(
            pid: app.processIdentifier, env: env,
            onFittedPids: { [weak self] pids in
                Task { @MainActor [weak self] in self?.updateTrackedPids(pids) }
            }
        )
    }

    /// Re-adjusts currently tracked windows (and fits an untracked frontmost window if auto mode
    /// is enabled) when the keyboard moves, resizes, or switches layout while visible.
    /// Coalesces rapid consecutive calls (e.g. corner drag or resize) so each pass reads fresh state
    /// after the previous AX write completes.
    func keyboardFrameDidChange(panel: NSWindow, grip: NSWindow?, mode: WindowAvoidanceMode) {
        guard panel.isVisible, AXIsProcessTrusted() else { return }
        guard let env = makeEnvironment(panel: panel, grip: grip) else { return }
        lastEnvironment = env
        if frameChangeInFlight {
            pendingFrameChange = (env, mode)
            return
        }
        runFrameChangePass(env: env, mode: mode)
    }

    private func runFrameChangePass(env: WindowAvoidanceEnvironment, mode: WindowAvoidanceMode) {
        frameChangeInFlight = true
        pendingFrameChange = nil
        let displays = captureDisplays()
        lastDisplays = displays
        let autoFrontPid = mode.allowsAutomatic(isPortrait: env.isPortrait) ? targetApplication()?.processIdentifier : nil
        session.applyFrameChange(
            env: env, displays: displays, autoFrontPid: autoFrontPid,
            onFittedPids: { [weak self] pids in
                Task { @MainActor [weak self] in self?.updateTrackedPids(pids) }
            },
            onComplete: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.frameChangeInFlight = false
                    if let pending = self.pendingFrameChange {
                        self.runFrameChangePass(env: pending.env, mode: pending.mode)
                    }
                }
            }
        )
    }

    /// Restores or expands all adjusted windows when the keyboard is hidden.
    func keyboardDidHide(panel: NSWindow, mode: WindowAvoidanceMode, expandOnHide: Bool) {
        pendingFrameChange = nil
        guard AXIsProcessTrusted() else {
            session.clearImmediatelyForUntrusted { [weak self] pids in
                Task { @MainActor [weak self] in self?.updateTrackedPids(pids) }
            }
            return
        }
        let env = makeEnvironment(panel: panel, grip: nil) ?? lastEnvironment
        let displays = captureDisplays()
        let fallbackPid = mode.allowsAutomatic(isPortrait: env?.isPortrait ?? false) && expandOnHide
            ? targetApplication()?.processIdentifier : nil
        session.hideAndRestore(
            env: env, displays: displays, fallbackAutoPid: fallbackPid, expandOnHide: expandOnHide,
            onFittedPids: { [weak self] pids in
                Task { @MainActor [weak self] in self?.updateTrackedPids(pids) }
            }
        )
    }

    /// Clears stale frames for displays whose geometry/orientation changed (e.g., Portrait <-> Landscape
    /// rotation) while preserving tracked records for windows residing on unchanged displays.
    func screenParametersDidChange(panel: NSWindow, grip: NSWindow?, mode: WindowAvoidanceMode) {
        guard let env = makeEnvironment(panel: panel, grip: grip) else { return }
        let currentDisplays = captureDisplays()
        let prevDisplays = lastDisplays.isEmpty ? (lastEnvironment.map { [$0.displayBounds] } ?? []) : lastDisplays
        let unchanged = WindowAvoidanceLayout.unchangedDisplays(previous: prevDisplays, current: currentDisplays)
        let displayGeometryChanged =
            (lastEnvironment.map { !WindowAvoidanceLayout.framesApproximatelyEqual($0.screenBounds, env.screenBounds, tolerance: 2) } ?? false)
            || unchanged.count != prevDisplays.count
        if displayGeometryChanged {
            pendingFrameChange = nil
            session.clearRecordsOnChangedDisplays(unchangedDisplays: unchanged) { [weak self] pids in
                Task { @MainActor [weak self] in self?.updateTrackedPids(pids) }
            }
        }
        lastEnvironment = env
        lastDisplays = currentDisplays
        if panel.isVisible {
            applyAutomaticIfNeeded(panel: panel, grip: grip, mode: mode)
        }
    }

    /// Synchronous best-effort restore when EldenKeyboard is terminating.
    func restoreAllSynchronously(expandOnHide: Bool) {
        pendingFrameChange = nil
        guard AXIsProcessTrusted() else {
            session.clearImmediatelyForUntrusted { [weak self] pids in
                Task { @MainActor [weak self] in self?.updateTrackedPids(pids) }
            }
            return
        }
        let displays = captureDisplays()
        let remaining = session.restoreAllSynchronously(
            env: lastEnvironment, displays: displays, expandOnHide: expandOnHide
        )
        updateTrackedPids(remaining)
    }

    // MARK: - Accessibility Helpers (nonisolated, run on serial background queue)

    nonisolated private static func resolveFrontmostWindow(pid: pid_t) -> (AXUIElement, CGRect)? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var candidates: [AXUIElement] = []
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, attr as CFString, &ref) == .success,
               let value = ref, CFGetTypeID(value) == AXUIElementGetTypeID() {
                let win = value as! AXUIElement
                if !candidates.contains(win) { candidates.append(win) }
            }
        }
        if candidates.isEmpty {
            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let list = windowsRef as? [AXUIElement] {
                candidates.append(contentsOf: list.prefix(4))
            }
        }
        for win in candidates {
            AXUIElementSetMessagingTimeout(win, 0.15)
            guard isWindowAdjustable(win), let frame = readFrame(of: win) else { continue }
            return (win, frame)
        }
        return nil
    }

    nonisolated private static func isWindowMinimized(_ win: AXUIElement) -> Bool {
        var minRef: CFTypeRef?
        return AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minRef) == .success
            && (minRef as? Bool) == true
    }

    nonisolated private static func isWindowAdjustable(_ win: AXUIElement) -> Bool {
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXRoleAttribute as CFString, &roleRef) == .success,
              (roleRef as? String) == "AXWindow" else { return false }

        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(win, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String {
            let blocked: Set<String> = [
                "AXDialog", "AXSystemDialog", "AXSheet", "AXFloatingWindow",
                "AXPopover", "AXDrawer", "AXUnknown",
            ]
            if blocked.contains(subrole) { return false }
        }

        var minRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minRef) == .success,
           (minRef as? Bool) == true { return false }

        var fsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fsRef) == .success,
           (fsRef as? Bool) == true { return false }

        var posSettable = DarwinBoolean(false)
        var sizeSettable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(win, kAXPositionAttribute as CFString, &posSettable) == .success,
              AXUIElementIsAttributeSettable(win, kAXSizeAttribute as CFString, &sizeSettable) == .success,
              posSettable.boolValue, sizeSettable.boolValue else { return false }
        return true
    }

    nonisolated private static func readFrame(of win: AXUIElement) -> CGRect? {
        win.elementFrame()
    }

    nonisolated private static func setPosition(_ origin: CGPoint, on win: AXUIElement) -> Bool {
        var pt = origin
        guard let value = AXValueCreate(.cgPoint, &pt) else { return false }
        return AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, value) == .success
    }

    nonisolated private static func setSize(_ size: CGSize, on win: AXUIElement) -> Bool {
        var sz = size
        guard let value = AXValueCreate(.cgSize, &sz) else { return false }
        return AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, value) == .success
    }

    /// Temporarily disables AXEnhancedUserInterface on Chromium/Electron apps around AX frame
    /// mutations (prevents AppKit/Chromium animated resize throttling that drops rapid AXSize writes),
    /// skips redundant moves, and verifies both origin and size convergence with one short retry.
    nonisolated private static func applyFrame(_ target: CGRect, to win: AXUIElement,
                                               pid: pid_t, bounds: CGRect, appTimeout: Float = 0.12,
                                               allowUnverifiedWrite: Bool = false) -> CGRect? {
        guard let before = readFrame(of: win) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, appTimeout)
        let enhancedKey = "AXEnhancedUserInterface" as CFString
        var enhancedRef: CFTypeRef?
        let hadEnhanced = AXUIElementCopyAttributeValue(app, enhancedKey, &enhancedRef) == .success
            && (enhancedRef as? Bool) == true
        if hadEnhanced {
            _ = AXUIElementSetAttributeValue(app, enhancedKey, kCFBooleanFalse)
        }
        defer {
            if hadEnhanced {
                _ = AXUIElementSetAttributeValue(app, enhancedKey, kCFBooleanTrue)
            }
        }

        let originDiffers = abs(before.minX - target.minX) > 2 || abs(before.minY - target.minY) > 2
        let sizeDiffers = abs(before.width - target.width) > 2 || abs(before.height - target.height) > 2
        guard originDiffers || sizeDiffers else { return before }

        var wrotePosition = false
        var wroteSize = false
        if originDiffers {
            let wouldOverflowX = target.minX + before.width > bounds.maxX + 2
            let wouldOverflowY = target.minY + before.height > bounds.maxY + 2
            if (wouldOverflowX && target.width < before.width - 1)
                || (wouldOverflowY && target.height < before.height - 1)
            {
                let safeSize = CGSize(width: min(before.width, target.width),
                                      height: min(before.height, target.height))
                wroteSize = setSize(safeSize, on: win) || wroteSize
            }
            wrotePosition = setPosition(target.origin, on: win)
        }
        if sizeDiffers {
            wroteSize = setSize(target.size, on: win) || wroteSize
        }

        guard var after = readFrame(of: win) else {
            return WindowAvoidanceLayout.resolvedAppliedFrame(
                before: before, target: target, readAfter: nil,
                wrotePosition: wrotePosition, wroteSize: wroteSize,
                allowUnverifiedWrite: allowUnverifiedWrite
            )
        }
        let converged =
            abs(after.minX - target.minX) <= 4 &&
            abs(after.minY - target.minY) <= 4 &&
            abs(after.width - target.width) <= 4 &&
            abs(after.height - target.height) <= 4
        if !converged {
            Thread.sleep(forTimeInterval: 0.025)
            if abs(after.minX - target.minX) > 4 || abs(after.minY - target.minY) > 4 {
                _ = setPosition(target.origin, on: win)
            }
            if abs(after.width - target.width) > 4 || abs(after.height - target.height) > 4 {
                _ = setSize(target.size, on: win)
            }
            if let settled = readFrame(of: win) {
                after = settled
            }
        }
        return after
    }
}
