// SPDX-License-Identifier: BSD-2-Clause-Patent
import CoreGraphics
import Foundation

extension TypingTests {
    static func checkWindowAvoidance() {
        // Real Legion Y700 Gen 4 portrait geometry: 762x1217, top menu bar 30pt, bottom Dock 59pt.
        let primaryMaxY: CGFloat = 1217
        let screenAppKit = CGRect(x: 0, y: 0, width: 762, height: 1217)
        let visibleAppKit = CGRect(x: 0, y: 59, width: 762, height: 1128)
        let panelAppKit = CGRect(x: 8, y: 67, width: 746, height: 376)
        let gripAppKit = KeyboardGeometry.gripFrame(for: panelAppKit, in: visibleAppKit)

        let screenCG = WindowAvoidanceLayout.cgRect(fromAppKit: screenAppKit, primaryScreenMaxY: primaryMaxY)
        let visibleCG = WindowAvoidanceLayout.cgRect(fromAppKit: visibleAppKit, primaryScreenMaxY: primaryMaxY)
        let panelCG = WindowAvoidanceLayout.cgRect(fromAppKit: panelAppKit, primaryScreenMaxY: primaryMaxY)
        let gripCG = WindowAvoidanceLayout.cgRect(fromAppKit: gripAppKit, primaryScreenMaxY: primaryMaxY)

        precondition(screenCG == CGRect(x: 0, y: 0, width: 762, height: 1217))
        precondition(visibleCG == CGRect(x: 0, y: 30, width: 762, height: 1128))
        precondition(panelCG == CGRect(x: 8, y: 774, width: 746, height: 376))
        precondition(gripCG == CGRect(x: 329, y: 744, width: 104, height: 30))

        let portraitEnv = WindowAvoidanceEnvironment(
            screenBounds: screenCG, visibleBounds: visibleCG, panelFrame: panelCG, gripFrame: gripCG
        )
        precondition(portraitEnv.isPortrait)
        precondition(portraitEnv.obstacleTopY == 744)
        precondition(portraitEnv.availableHeightAboveKeyboard == 714)

        // 0. Opt-in default: automatic avoidance and toolbar button both default to off.
        var defaultPrefs = Preferences()
        precondition(defaultPrefs.effectiveWindowAvoidance == .off)
        precondition(!defaultPrefs.effectiveWindowAvoidanceButton)
        precondition(defaultPrefs.effectiveExpandWindowOnHide)
        precondition(!defaultPrefs.effectiveTopRight.contains(WindowAvoidanceTool.id))
        precondition(!defaultPrefs.enabledLeftChinIDs.contains(WindowAvoidanceTool.id))
        precondition(!defaultPrefs.enabledRightChinIDs.contains(WindowAvoidanceTool.id))
        defaultPrefs.effectiveWindowAvoidance = .portrait
        precondition(defaultPrefs.effectiveWindowAvoidanceButton)
        precondition(defaultPrefs.effectiveTopRight.contains(WindowAvoidanceTool.id))
        defaultPrefs.effectiveWindowAvoidanceButton = false
        precondition(!defaultPrefs.effectiveWindowAvoidanceButton)
        precondition(!defaultPrefs.effectiveTopRight.contains(WindowAvoidanceTool.id))
        let encodedPrefs = try! JSONEncoder().encode(defaultPrefs)
        let decodedPrefs = try! JSONDecoder().decode(Preferences.self, from: encodedPrefs)
        precondition(decodedPrefs.effectiveWindowAvoidance == .portrait)
        precondition(!decodedPrefs.effectiveWindowAvoidanceButton)
        precondition(decodedPrefs.effectiveExpandWindowOnHide)

        // 1. Mode orientation gating.
        precondition(!WindowAvoidanceMode.off.allowsAutomatic(isPortrait: true))
        precondition(!WindowAvoidanceMode.off.allowsAutomatic(isPortrait: false))
        precondition(WindowAvoidanceMode.portrait.allowsAutomatic(isPortrait: true))
        precondition(!WindowAvoidanceMode.portrait.allowsAutomatic(isPortrait: false))
        precondition(WindowAvoidanceMode.always.allowsAutomatic(isPortrait: true))
        precondition(WindowAvoidanceMode.always.allowsAutomatic(isPortrait: false))

        // 2. Auto fit: full-height portrait window shrinks cleanly to Y=30..744 (height 714).
        let fullWin = CGRect(x: 0, y: 30, width: 762, height: 1128)
        let autoFitted = WindowAvoidanceLayout.fittedFrame(for: fullWin, in: portraitEnv, manual: false)
        precondition(autoFitted == CGRect(x: 0, y: 30, width: 762, height: 714))

        // 3. Auto fit: smaller window overlapping keyboard shifts upward without shrinking.
        let smallWin = CGRect(x: 80, y: 450, width: 520, height: 480)
        let shifted = WindowAvoidanceLayout.fittedFrame(for: smallWin, in: portraitEnv, manual: false)
        precondition(shifted == CGRect(x: 80, y: 264, width: 520, height: 480))

        // 4. Auto fit: window already completely above keyboard is untouched.
        let topWin = CGRect(x: 40, y: 40, width: 600, height: 500)
        precondition(WindowAvoidanceLayout.fittedFrame(for: topWin, in: portraitEnv, manual: false) == nil)

        // 4b. Auto fit: window entirely below a mid-screen floating keyboard is untouched.
        let midFloatingPanel = CGRect(x: 8, y: 560, width: 746, height: 240)
        let midFloatingEnv = WindowAvoidanceEnvironment(
            screenBounds: screenCG, visibleBounds: visibleCG, panelFrame: midFloatingPanel, gripFrame: nil
        )
        let belowFloatingWin = CGRect(x: 40, y: 820, width: 600, height: 300)
        precondition(WindowAvoidanceLayout.fittedFrame(for: belowFloatingWin, in: midFloatingEnv, manual: false) == nil)
        let overlapsFloatingWin = CGRect(x: 40, y: 700, width: 600, height: 220)
        precondition(WindowAvoidanceLayout.fittedFrame(for: overlapsFloatingWin, in: midFloatingEnv, manual: false)
                     == CGRect(x: 40, y: 340, width: 600, height: 220))

        // 5. Auto fit: keyboard dragged into upper half of screen does not push windows.
        let upperPanel = CGRect(x: 8, y: 120, width: 746, height: 376)
        let upperEnv = WindowAvoidanceEnvironment(
            screenBounds: screenCG, visibleBounds: visibleCG, panelFrame: upperPanel, gripFrame: nil
        )
        precondition(WindowAvoidanceLayout.fittedFrame(for: fullWin, in: upperEnv, manual: false) == nil)

        // 6. Manual button click: snaps any portrait window (even floating small window) to full width above keyboard.
        let manualSnap = WindowAvoidanceLayout.fittedFrame(for: topWin, in: portraitEnv, manual: true)
        precondition(manualSnap == CGRect(x: 0, y: 30, width: 762, height: 714))

        // 7. Pre-docked window detection.
        let preDocked = CGRect(x: 8, y: 30, width: 749, height: 714)
        precondition(WindowAvoidanceLayout.isPreDockedAboveKeyboard(preDocked, in: portraitEnv))
        precondition(!WindowAvoidanceLayout.isPreDockedAboveKeyboard(fullWin, in: portraitEnv))
        precondition(!WindowAvoidanceLayout.isPreDockedAboveKeyboard(topWin, in: portraitEnv))

        // 8. State machine: keyboard resize while visible preserves originalFrame and updates appliedFrame.
        var state = WindowAvoidanceState<Int>()
        let firstTarget = state.planFit(for: 1, currentFrame: fullWin, in: portraitEnv, manual: false)!
        state.recordFit(for: 1, originalFrame: fullWin, appliedFrame: firstTarget,
                        in: portraitEnv, manual: false, wasPreDocked: false)
        precondition(state.records[1]?.originalFrame == fullWin)

        // Keyboard grows taller by 40pt (obstacleTopY moves from 744 -> 704).
        let tallerPanel = CGRect(x: 8, y: 734, width: 746, height: 416)
        let tallerGrip = CGRect(x: 329, y: 704, width: 104, height: 30)
        let tallerEnv = WindowAvoidanceEnvironment(
            screenBounds: screenCG, visibleBounds: visibleCG, panelFrame: tallerPanel, gripFrame: tallerGrip
        )
        let refitted = state.planFit(for: 1, currentFrame: firstTarget, in: tallerEnv, manual: false)!
        precondition(refitted == CGRect(x: 0, y: 30, width: 762, height: 674))
        state.recordFit(for: 1, originalFrame: fullWin, appliedFrame: refitted,
                        in: tallerEnv, manual: false, wasPreDocked: false)
        precondition(state.records[1]?.originalFrame == fullWin)
        precondition(state.records[1]?.appliedFrame == refitted)

        // 9. Restore on keyboard hide: full-height window expands cleanly back to full visibleBounds.
        let rec1 = state.records[1]!
        let restoredFull = WindowAvoidanceLayout.restoredFrame(
            for: rec1, currentFrame: refitted, visibleBounds: visibleCG,
            isPortrait: true, expandOnHide: true
        )
        precondition(restoredFull == visibleCG)

        // 10. Restore preserves user's manual horizontal resize while still restoring vertical height.
        let userNarrowed = CGRect(x: 0, y: 30, width: 420, height: 674)
        let restoredHorizontal = WindowAvoidanceLayout.restoredFrame(
            for: rec1, currentFrame: userNarrowed, visibleBounds: visibleCG,
            isPortrait: true, expandOnHide: true
        )
        precondition(restoredHorizontal == CGRect(x: 0, y: 30, width: 420, height: 1128))

        // 11. If user manually dragged/resized the window vertically while typing, do not fight them on hide.
        let userMovedVertically = CGRect(x: 0, y: 120, width: 762, height: 400)
        precondition(WindowAvoidanceLayout.restoredFrame(
            for: rec1, currentFrame: userMovedVertically, visibleBounds: visibleCG,
            isPortrait: true, expandOnHide: true
        ) == nil)

        // 12. Small window shifted automatically restores to its exact original small size (not forced full-screen).
        var smallState = WindowAvoidanceState<Int>()
        smallState.recordFit(for: 2, originalFrame: smallWin, appliedFrame: shifted!,
                             in: portraitEnv, manual: false, wasPreDocked: false)
        let restoredSmall = WindowAvoidanceLayout.restoredFrame(
            for: smallState.records[2]!, currentFrame: shifted!, visibleBounds: visibleCG,
            isPortrait: true, expandOnHide: true
        )
        precondition(restoredSmall == smallWin)

        // 13. Manual button fit on a small window in portrait.
        var manualState = WindowAvoidanceState<Int>()
        manualState.recordFit(for: 3, originalFrame: topWin, appliedFrame: manualSnap!,
                              in: portraitEnv, manual: true, wasPreDocked: false)
        let expandedOnHide = WindowAvoidanceLayout.restoredFrame(
            for: manualState.records[3]!, currentFrame: manualSnap!, visibleBounds: visibleCG,
            isPortrait: true, expandOnHide: true
        )
        precondition(expandedOnHide == visibleCG)
        let exactRestore = WindowAvoidanceLayout.restoredFrame(
            for: manualState.records[3]!, currentFrame: manualSnap!, visibleBounds: visibleCG,
            isPortrait: true, expandOnHide: false
        )
        precondition(exactRestore == topWin)

        // 14. Landscape manual fit fills the entire upper half width and trims tight grip padding (+10pt).
        let landScreen = CGRect(x: 0, y: 0, width: 1217, height: 762)
        let landVisible = CGRect(x: 0, y: 30, width: 1217, height: 673)
        let landPanel = CGRect(x: 148, y: 345, width: 920, height: 350)
        let landGrip = CGRect(x: 556, y: 315, width: 104, height: 30)
        let landEnv = WindowAvoidanceEnvironment(
            screenBounds: landScreen, visibleBounds: landVisible, panelFrame: landPanel, gripFrame: landGrip
        )
        precondition(!landEnv.isPortrait)
        precondition(landEnv.obstacleTopY == 325)
        let rotatedPortraitWin = CGRect(x: 0, y: 30, width: 762, height: 673)
        let landManual = WindowAvoidanceLayout.fittedFrame(for: rotatedPortraitWin, in: landEnv, manual: true)
        precondition(landManual == CGRect(x: 0, y: 30, width: 1217, height: 295))

        var landState = WindowAvoidanceState<Int>()
        landState.recordFit(for: 4, originalFrame: rotatedPortraitWin, appliedFrame: landManual!,
                            in: landEnv, manual: true, wasPreDocked: false)
        precondition(WindowAvoidanceLayout.restoredFrame(
            for: landState.records[4]!, currentFrame: landManual!, visibleBounds: landVisible,
            isPortrait: false, expandOnHide: true
        ) == landVisible)
        precondition(WindowAvoidanceLayout.restoredFrame(
            for: landState.records[4]!, currentFrame: landManual!, visibleBounds: landVisible,
            isPortrait: false, expandOnHide: false
        ) == rotatedPortraitWin)

        // 14c. Tight landscape manual fit still works down to minimumManualHeight (120pt).
        let tallLandPanel = CGRect(x: 148, y: 185, width: 920, height: 510)
        let tallLandEnv = WindowAvoidanceEnvironment(
            screenBounds: landScreen, visibleBounds: landVisible, panelFrame: tallLandPanel, gripFrame: nil
        )
        precondition(WindowAvoidanceLayout.fittedFrame(for: rotatedPortraitWin, in: tallLandEnv, manual: true)
                     == CGRect(x: 0, y: 30, width: 1217, height: 155))
        precondition(WindowAvoidanceLayout.fittedFrame(for: rotatedPortraitWin, in: tallLandEnv, manual: false) == nil)

        // 15. Secondary display window is ignored when keyboard is on primary display.
        let otherDisplayWin = CGRect(x: 1000, y: 40, width: 700, height: 900)
        precondition(WindowAvoidanceLayout.fittedFrame(for: otherDisplayWin, in: portraitEnv, manual: true) == nil)

        // 16. Refitting tracked windows (including pre-docked portrait windows) when keyboard height changes.
        let shorterPanel = CGRect(x: 8, y: 854, width: 746, height: 296)
        let shorterGrip = CGRect(x: 329, y: 836, width: 104, height: 18)
        let shorterEnv = WindowAvoidanceEnvironment(
            screenBounds: screenCG, visibleBounds: visibleCG, panelFrame: shorterPanel, gripFrame: shorterGrip
        )
        let preDockedRec = WindowAvoidanceRecord(
            originalFrame: preDocked, appliedFrame: preDocked, visibleBoundsAtFit: visibleCG,
            fittedManually: false, wasPreDocked: true
        )
        precondition(WindowAvoidanceLayout.refittedFrame(for: preDockedRec, currentFrame: preDocked, in: shorterEnv)
                     == CGRect(x: 8, y: 30, width: 749, height: 806))
        precondition(WindowAvoidanceLayout.refittedFrame(for: preDockedRec, currentFrame: preDocked, in: tallerEnv)
                     == CGRect(x: 8, y: 30, width: 749, height: 674))
        precondition(WindowAvoidanceLayout.refittedFrame(for: rec1, currentFrame: userNarrowed, in: shorterEnv)
                     == CGRect(x: 0, y: 30, width: 420, height: 806))
        let lowPanel = CGRect(x: 8, y: 980, width: 746, height: 170)
        let lowEnv = WindowAvoidanceEnvironment(
            screenBounds: screenCG, visibleBounds: visibleCG, panelFrame: lowPanel, gripFrame: nil
        )
        precondition(WindowAvoidanceLayout.refittedFrame(for: smallState.records[2]!, currentFrame: shifted!, in: lowEnv)
                     == smallWin)

        // 17. CodeRabbit regression tests via serialized WindowAvoidanceSession.
        let secondaryDisplay = WindowDisplayBounds(
            screen: CGRect(x: 762, y: 0, width: 1200, height: 1217),
            visible: CGRect(x: 762, y: 30, width: 1200, height: 1128)
        )
        let allDisplays = [portraitEnv.displayBounds, secondaryDisplay]

        // Helper for deterministic in-memory window backing.
        final class FakeWindowStore: @unchecked Sendable {
            let lock = NSLock()
            var frame: CGRect
            var failApply = false
            var failPostRead = false
            var adjustable = true
            var minimized = false
            var onAfterApply: ((CGRect) -> Void)?
            init(_ frame: CGRect) { self.frame = frame }
            func getFrame() -> CGRect { lock.lock(); defer { lock.unlock() }; return frame }
            func setFrame(_ rect: CGRect) { lock.lock(); frame = rect; lock.unlock() }
        }
        func makeSession(_ store: FakeWindowStore) -> WindowAvoidanceSession<Int> {
            WindowAvoidanceSession<Int>(
                label: "test.windowAvoidance." + UUID().uuidString,
                driver: WindowAvoidanceDriver<Int>(
                    resolveFrontmostWindow: { _ in (1, store.getFrame()) },
                    readFrame: { _ in store.getFrame() },
                    isWindowAdjustable: { _ in
                        store.lock.lock(); defer { store.lock.unlock() }
                        return store.adjustable && !store.minimized
                    },
                    isWindowMinimized: { _ in
                        store.lock.lock(); defer { store.lock.unlock() }
                        return store.minimized
                    },
                    applyFrame: { target, _, _, _, allowUnverifiedWrite in
                        store.lock.lock()
                        let before = store.frame
                        let shouldFail = store.failApply
                        let postReadNil = store.failPostRead
                        let hook = store.onAfterApply
                        if !shouldFail { store.frame = target }
                        let readAfter: CGRect? = (shouldFail || postReadNil) ? nil : store.frame
                        store.lock.unlock()
                        hook?(target)
                        return WindowAvoidanceLayout.resolvedAppliedFrame(
                            before: before, target: target, readAfter: readAfter,
                            wrotePosition: !shouldFail, wroteSize: !shouldFail,
                            allowUnverifiedWrite: allowUnverifiedWrite
                        )
                    },
                    pidOf: { _ in 42 }
                )
            )
        }
        func waitDone(_ block: (@escaping @Sendable () -> Void) -> Void) {
            let sem = DispatchSemaphore(value: 0)
            block { sem.signal() }
            precondition(sem.wait(timeout: .now() + 2) == .success)
        }

        // 17a. Consecutive refits & hide preserve user-adjusted horizontal width/position.
        do {
            let store = FakeWindowStore(fullWin)
            let session = makeSession(store)
            waitDone { done in session.applyAutomatic(pid: 42, env: portraitEnv) { _ in done() } }
            precondition(store.getFrame() == CGRect(x: 0, y: 30, width: 762, height: 714))

            // User narrows and moves horizontally to x=120, width=420.
            store.setFrame(CGRect(x: 120, y: 30, width: 420, height: 714))
            waitDone { done in session.applyFrameChange(env: tallerEnv, autoFrontPid: nil, onFittedPids: { _ in }, onComplete: done) }
            precondition(store.getFrame() == CGRect(x: 120, y: 30, width: 420, height: 674))

            // Second refit (keyboard grows shorter) MUST keep x=120, width=420 (not snap back to x=0, width=762).
            waitDone { done in session.applyFrameChange(env: shorterEnv, autoFrontPid: nil, onFittedPids: { _ in }, onComplete: done) }
            precondition(store.getFrame() == CGRect(x: 120, y: 30, width: 420, height: 806))

            // Hide after successive refits also keeps x=120, width=420.
            waitDone { done in session.hideAndRestore(env: shorterEnv, displays: allDisplays, fallbackAutoPid: nil, expandOnHide: true) { _ in done() } }
            precondition(store.getFrame() == CGRect(x: 120, y: 30, width: 420, height: 1128))
        }

        // 17b. Failed manual restore keeps the tracking record and reports .unavailable.
        do {
            final class ResultBox<T>: @unchecked Sendable {
                let lock = NSLock()
                private var value: T
                init(_ value: T) { self.value = value }
                func set(_ next: T) { lock.lock(); value = next; lock.unlock() }
                func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
            }
            let store = FakeWindowStore(fullWin)
            let session = makeSession(store)
            let fb = ResultBox<WindowFitFeedback?>(nil)
            waitDone { done in
                session.toggleFit(pid: 42, env: portraitEnv, displays: allDisplays, expandOnHide: true, onFittedPids: { _ in }) { result in
                    fb.set(result); done()
                }
            }
            precondition(fb.get() == .fitted)
            precondition(session.snapshotRecordsForTesting()[1] != nil)

            store.failApply = true
            waitDone { done in
                session.toggleFit(pid: 42, env: portraitEnv, displays: allDisplays, expandOnHide: true, onFittedPids: { _ in }) { result in
                    fb.set(result); done()
                }
            }
            precondition(fb.get() == .unavailable)
            precondition(session.snapshotRecordsForTesting()[1] != nil)
            precondition(store.getFrame() == CGRect(x: 0, y: 30, width: 762, height: 714))

            // Retrying once AX writes succeed restores cleanly and removes the record.
            store.failApply = false
            waitDone { done in
                session.toggleFit(pid: 42, env: portraitEnv, displays: allDisplays, expandOnHide: true, onFittedPids: { _ in }) { result in
                    fb.set(result); done()
                }
            }
            precondition(fb.get() == .expanded)
            precondition(session.snapshotRecordsForTesting().isEmpty)
            precondition(store.getFrame() == visibleCG)
        }

        // 17c. Hide during in-flight refit (714 -> 674) restores cleanly instead of mistaking 40pt delta for user resize.
        do {
            let store = FakeWindowStore(fullWin)
            let session = makeSession(store)
            waitDone { done in session.applyAutomatic(pid: 42, env: portraitEnv) { _ in done() } }

            let appliedSem = DispatchSemaphore(value: 0)
            let resumeSem = DispatchSemaphore(value: 0)
            store.onAfterApply = { _ in
                appliedSem.signal()
                _ = resumeSem.wait(timeout: .now() + 2)
            }
            let refitDone = DispatchSemaphore(value: 0)
            session.applyFrameChange(env: tallerEnv, autoFrontPid: nil, onFittedPids: { _ in }) {
                refitDone.signal()
            }
            // Wait until the AX worker physically changed height 714 -> 674, BEFORE bookkeeping finishes.
            precondition(appliedSem.wait(timeout: .now() + 2) == .success)
            store.lock.lock(); store.onAfterApply = nil; store.lock.unlock()
            let hideDone = DispatchSemaphore(value: 0)
            session.hideAndRestore(env: tallerEnv, displays: allDisplays, fallbackAutoPid: nil, expandOnHide: false) { _ in
                hideDone.signal()
            }
            resumeSem.signal()
            precondition(refitDone.wait(timeout: .now() + 2) == .success)
            precondition(hideDone.wait(timeout: .now() + 2) == .success)
            precondition(store.getFrame() == fullWin)
            precondition(session.snapshotRecordsForTesting().isEmpty)
        }

        // 17d. Hide during in-flight first fit with expandOnHide == false restores back to originalFrame.
        do {
            let store = FakeWindowStore(fullWin)
            let session = makeSession(store)
            let appliedSem = DispatchSemaphore(value: 0)
            let resumeSem = DispatchSemaphore(value: 0)
            store.onAfterApply = { _ in
                appliedSem.signal()
                _ = resumeSem.wait(timeout: .now() + 2)
            }
            let fitDone = DispatchSemaphore(value: 0)
            session.applyAutomatic(pid: 42, env: portraitEnv) { _ in fitDone.signal() }
            precondition(appliedSem.wait(timeout: .now() + 2) == .success)
            store.lock.lock(); store.onAfterApply = nil; store.lock.unlock()
            let hideDone = DispatchSemaphore(value: 0)
            session.hideAndRestore(env: portraitEnv, displays: allDisplays, fallbackAutoPid: nil, expandOnHide: false) { _ in
                hideDone.signal()
            }
            resumeSem.signal()
            precondition(fitDone.wait(timeout: .now() + 2) == .success)
            precondition(hideDone.wait(timeout: .now() + 2) == .success)
            precondition(store.getFrame() == fullWin)
            precondition(session.snapshotRecordsForTesting().isEmpty)
        }

        // 17e. Hide after refit completion commits also restores, while genuine user vertical resize is preserved.
        do {
            let store = FakeWindowStore(fullWin)
            let session = makeSession(store)
            waitDone { done in session.applyAutomatic(pid: 42, env: portraitEnv) { _ in done() } }
            waitDone { done in session.applyFrameChange(env: tallerEnv, autoFrontPid: nil, onFittedPids: { _ in }, onComplete: done) }
            // Genuine user vertical resize.
            let manualVertical = CGRect(x: 0, y: 80, width: 762, height: 500)
            store.setFrame(manualVertical)
            waitDone { done in session.hideAndRestore(env: tallerEnv, displays: allDisplays, fallbackAutoPid: nil, expandOnHide: true) { _ in done() } }
            precondition(store.getFrame() == manualVertical)
            precondition(session.snapshotRecordsForTesting().isEmpty)
        }

        // 17f. Cross-display horizontal drag: restoration clamps against the window's current display, not keyboard display.
        do {
            let movedToSecondDisplay = CGRect(x: 900, y: 264, width: 520, height: 480)
            let resolvedDisplay = WindowAvoidanceLayout.displayBounds(
                for: movedToSecondDisplay, in: allDisplays, fallback: portraitEnv.displayBounds
            )
            precondition(resolvedDisplay == secondaryDisplay)

            let store = FakeWindowStore(smallWin)
            let session = makeSession(store)
            waitDone { done in session.applyAutomatic(pid: 42, env: portraitEnv) { _ in done() } }
            precondition(store.getFrame() == shifted!)
            store.setFrame(movedToSecondDisplay)
            waitDone { done in session.hideAndRestore(env: portraitEnv, displays: allDisplays, fallbackAutoPid: nil, expandOnHide: true) { _ in done() } }
            // Restores original vertical Y/height while keeping x=900 on the secondary display!
            precondition(store.getFrame() == CGRect(x: 900, y: 450, width: 520, height: 480))
        }

        // 17g. Synchronous termination restore works even without hidePanel().
        do {
            let store = FakeWindowStore(fullWin)
            let session = makeSession(store)
            waitDone { done in session.applyAutomatic(pid: 42, env: portraitEnv) { _ in done() } }
            precondition(store.getFrame() == CGRect(x: 0, y: 30, width: 762, height: 714))
            let syncedPids = session.restoreAllSynchronously(env: portraitEnv, displays: allDisplays, expandOnHide: true)
            precondition(store.getFrame() == visibleCG)
            precondition(syncedPids.isEmpty)
            precondition(session.snapshotRecordsForTesting().isEmpty)
        }

        // 18. Refit fallback uses window's own display visibleBounds instead of keyboard display bounds.
        do {
            let movedWideOnSecondary = CGRect(x: 800, y: 264, width: 1000, height: 480)
            let refitFallback = WindowAvoidanceLayout.refittedFrame(
                for: smallState.records[2]!, currentFrame: movedWideOnSecondary,
                in: tallerEnv, windowDisplayVisibleBounds: secondaryDisplay.visible
            )
            // Keeps full width=1000 on the 1200pt secondary display instead of squashing to 762pt!
            precondition(refitFallback == CGRect(x: 800, y: 450, width: 1000, height: 480))

            let store = FakeWindowStore(smallWin)
            let session = makeSession(store)
            waitDone { done in session.applyAutomatic(pid: 42, env: portraitEnv) { _ in done() } }
            store.setFrame(movedWideOnSecondary)
            waitDone { done in
                session.applyFrameChange(env: tallerEnv, displays: allDisplays, autoFrontPid: nil,
                                         onFittedPids: { _ in }, onComplete: done)
            }
            precondition(store.getFrame() == CGRect(x: 800, y: 450, width: 1000, height: 480))
        }

        // 19. Automatic re-fitting honors user's manual vertical move/resize on app re-activation.
        do {
            let store = FakeWindowStore(fullWin)
            let session = makeSession(store)
            waitDone { done in session.applyAutomatic(pid: 42, env: portraitEnv) { _ in done() } }
            precondition(store.getFrame() == CGRect(x: 0, y: 30, width: 762, height: 714))

            // User manually moves/resizes vertically (even overlapping keyboard slightly).
            let userVertical = CGRect(x: 0, y: 120, width: 762, height: 700)
            store.setFrame(userVertical)
            let syncSem = DispatchSemaphore(value: 0)
            session.applyAutomatic(pid: 42, env: portraitEnv) { _ in }
            session.queue.async { syncSem.signal() }
            precondition(syncSem.wait(timeout: .now() + 2) == .success)
            // Must NOT overwrite user's vertical adjustment!
            precondition(store.getFrame() == userVertical)
        }

        // 20. Minimize resilience: hiding while tracked window is temporarily minimized preserves record.
        do {
            let store = FakeWindowStore(fullWin)
            let session = makeSession(store)
            waitDone { done in session.applyAutomatic(pid: 42, env: portraitEnv) { _ in done() } }
            precondition(store.getFrame() == CGRect(x: 0, y: 30, width: 762, height: 714))

            // Window is temporarily minimized when keyboard hides.
            store.lock.lock(); store.adjustable = false; store.lock.unlock()
            waitDone { done in
                session.hideAndRestore(env: portraitEnv, displays: allDisplays, fallbackAutoPid: nil, expandOnHide: true) { _ in done() }
            }
            precondition(session.snapshotRecordsForTesting()[1] != nil)
            precondition(store.getFrame() == CGRect(x: 0, y: 30, width: 762, height: 714))

            // Once unminimized, subsequent hide/restore recovers original frame cleanly.
            store.lock.lock(); store.adjustable = true; store.lock.unlock()
            waitDone { done in
                session.hideAndRestore(env: portraitEnv, displays: allDisplays, fallbackAutoPid: nil, expandOnHide: true) { _ in done() }
            }
            precondition(session.snapshotRecordsForTesting().isEmpty)
            precondition(store.getFrame() == visibleCG)
        }

        // 21. Display change resilience: preserves records on unchanged displays when keyboard display rotates.
        do {
            let leftExternal = WindowDisplayBounds(
                screen: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
                visible: CGRect(x: -1920, y: 25, width: 1920, height: 1055)
            )
            let prevDisplays = [portraitEnv.displayBounds, leftExternal]
            let rotatedDisplays = [landEnv.displayBounds, leftExternal]
            let unchanged = WindowAvoidanceLayout.unchangedDisplays(previous: prevDisplays, current: rotatedDisplays)
            precondition(unchanged == [leftExternal])

            // Multi-window session: key 1 on rotating primary display, key 2 on unchanged left external display.
            final class MultiWindowStore: @unchecked Sendable {
                let lock = NSLock()
                var frames: [Int: CGRect]
                init(_ frames: [Int: CGRect]) { self.frames = frames }
                func get(_ k: Int) -> CGRect? { lock.lock(); defer { lock.unlock() }; return frames[k] }
                func set(_ k: Int, _ r: CGRect) { lock.lock(); frames[k] = r; lock.unlock() }
            }
            let extWin = CGRect(x: -1800, y: 25, width: 1600, height: 1055)
            let extPanel = CGRect(x: -1600, y: 700, width: 1200, height: 350)
            let extEnv = WindowAvoidanceEnvironment(
                screenBounds: leftExternal.screen, visibleBounds: leftExternal.visible,
                panelFrame: extPanel, gripFrame: nil
            )
            let multi = MultiWindowStore([1: fullWin, 2: extWin])
            let multiSession = WindowAvoidanceSession<Int>(
                label: "test.windowAvoidance.multi." + UUID().uuidString,
                driver: WindowAvoidanceDriver<Int>(
                    resolveFrontmostWindow: { pid in
                        let k = Int(pid)
                        guard let f = multi.get(k) else { return nil }
                        return (k, f)
                    },
                    readFrame: { k in multi.get(k) },
                    isWindowAdjustable: { _ in true },
                    applyFrame: { target, k, _, _, _ in multi.set(k, target); return target },
                    pidOf: { pid_t($0) }
                )
            )
            waitDone { done in multiSession.applyAutomatic(pid: 1, env: portraitEnv) { _ in done() } }
            waitDone { done in multiSession.applyAutomatic(pid: 2, env: extEnv) { _ in done() } }
            precondition(multiSession.snapshotRecordsForTesting().count == 2)

            waitDone { done in
                multiSession.clearRecordsOnChangedDisplays(unchangedDisplays: unchanged) { _ in done() }
            }
            let remaining = multiSession.snapshotRecordsForTesting()
            precondition(remaining[1] == nil)
            precondition(remaining[2] != nil)
        }

        // 22. Post-write read failure: fit write that changed window still records originalFrame for later recovery.
        do {
            let synth = WindowAvoidanceLayout.resolvedAppliedFrame(
                before: fullWin, target: CGRect(x: 0, y: 30, width: 762, height: 714),
                readAfter: nil, wrotePosition: false, wroteSize: true, allowUnverifiedWrite: true
            )
            precondition(synth == CGRect(x: 0, y: 30, width: 762, height: 714))
            // Restore path (allowUnverifiedWrite == false) still requires verified readback.
            precondition(WindowAvoidanceLayout.resolvedAppliedFrame(
                before: CGRect(x: 0, y: 30, width: 762, height: 714), target: fullWin,
                readAfter: nil, wrotePosition: true, wroteSize: true, allowUnverifiedWrite: false
            ) == nil)

            let store = FakeWindowStore(fullWin)
            store.failPostRead = true
            let session = makeSession(store)
            waitDone { done in session.applyAutomatic(pid: 42, env: portraitEnv) { _ in done() } }
            // Record MUST exist even though post-write read returned nil!
            precondition(session.snapshotRecordsForTesting()[1]?.originalFrame == fullWin)
            precondition(store.getFrame() == CGRect(x: 0, y: 30, width: 762, height: 714))

            // Once readback recovers, hiding restores originalFrame cleanly.
            store.lock.lock(); store.failPostRead = false; store.lock.unlock()
            waitDone { done in
                session.hideAndRestore(env: portraitEnv, displays: allDisplays, fallbackAutoPid: nil, expandOnHide: false) { _ in done() }
            }
            precondition(store.getFrame() == fullWin)
            precondition(session.snapshotRecordsForTesting().isEmpty)
        }

        print("PASS window avoidance (opt-in defaults, live refit, horizontal override, verified restore, serialized hide/exit, cross-display, edge-case hardening)")
    }
}
