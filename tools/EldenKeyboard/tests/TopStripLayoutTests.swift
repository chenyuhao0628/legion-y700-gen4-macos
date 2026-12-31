// SPDX-License-Identifier: BSD-2-Clause-Patent
import CoreGraphics
import Foundation

extension TypingTests {
    @MainActor static func checkTopStripLayout() async throws {
        checkTopStripOverflow()
        checkMoreMenuMergingAndSizing()
        checkHeaderDragStateMachine()
        try await checkShortcutPressEngagement()
        checkKeyboardGeometryMovementAndMoreFrame()
        print("PASS top strip overflow layout, more menu deduplication, header drag state machine, hold engagement and geometry clamps")
    }

    @MainActor private static func checkTopStripOverflow() {
        var prefs = Preferences()
        let defaultEnabled = TopStripLayout.enabledTools(for: prefs)
        precondition(defaultEnabled == ["模式", "键盘", "表情", "选择", "复制", "粘贴", "全选", "撤销", "关闭标签"])

        // 1. Wide full keyboard (920pt panel -> 880pt strip): all default enabled tools fit with room to drag.
        let wide = TopStripLayout.compute(
            availableWidth: 880, prefs: prefs, badge: "中", sizeTitle: "标准",
            showsMoreButton: true, showsLayoutSwitch: true, layoutCount: 2,
            showsVoice: true, needsAccess: false, isPreview: false
        )
        precondition(wide.visibleTools == defaultEnabled)
        precondition(wide.overflowTools.isEmpty)
        precondition(wide.availableToolsWidth > 400)

        // 2. Compact full keyboard (740pt panel -> 700pt strip) & minimum full keyboard (530pt -> 490pt):
        //    strictly preserve order and never drop or duplicate items.
        for stripWidth: CGFloat in [700, 490, 408, 344, 240, 0] {
            let layout = TopStripLayout.compute(
                availableWidth: stripWidth, prefs: prefs, badge: "中", sizeTitle: "标准",
                showsMoreButton: true, showsLayoutSwitch: true,
                layoutCount: stripWidth < 380 ? 1 : 2,
                showsVoice: true, needsAccess: false, isPreview: false
            )
            precondition(layout.visibleTools + layout.overflowTools == defaultEnabled)
            precondition(Set(layout.visibleTools).isDisjoint(with: Set(layout.overflowTools)))
        }

        // Minimum full keyboard (530pt -> 490pt strip) shows a prefix and overflows the rest.
        let minFull = TopStripLayout.compute(
            availableWidth: 490, prefs: prefs, badge: "中", sizeTitle: "标准",
            showsMoreButton: true, showsLayoutSwitch: true, layoutCount: 2,
            showsVoice: true, needsAccess: false, isPreview: false
        )
        precondition(!minFull.visibleTools.isEmpty && !minFull.overflowTools.isEmpty)
        precondition(minFull.visibleTools + minFull.overflowTools == defaultEnabled)

        // Nine-key minimum width (384pt panel -> 344pt strip) with compact single layout button.
        let minNine = TopStripLayout.compute(
            availableWidth: 344, prefs: prefs, badge: "中", sizeTitle: "紧凑",
            showsMoreButton: true, showsLayoutSwitch: true, layoutCount: 1,
            showsVoice: true, needsAccess: false, isPreview: false
        )
        precondition(minNine.visibleTools == ["模式"])
        precondition(minNine.overflowTools == Array(defaultEnabled.dropFirst()))

        // Same 384pt nine-key width when needsAccess is shown: access button takes priority, tools overflow cleanly.
        let minNineNeedsAccess = TopStripLayout.compute(
            availableWidth: 344, prefs: prefs, badge: "中", sizeTitle: "紧凑",
            showsMoreButton: true, showsLayoutSwitch: true, layoutCount: 1,
            showsVoice: true, needsAccess: true, isPreview: false
        )
        precondition(minNineNeedsAccess.visibleTools.isEmpty)
        precondition(minNineNeedsAccess.overflowTools == defaultEnabled)

        // Boundary width 420pt (strip 380pt) with needsAccess switches layout control to compact mode to avoid clipping.
        precondition(TopStripLayout.shouldUseCompactLayouts(stripWidth: 380, pageSize: 3, needsAccess: true, isPreview: false))
        precondition(!TopStripLayout.shouldUseCompactLayouts(stripWidth: 380, pageSize: 3, needsAccess: false, isPreview: false))
        precondition(!TopStripLayout.shouldUseCompactLayouts(stripWidth: 344, pageSize: 2, needsAccess: true, isPreview: true))

        // Hidden items never enter visible or overflow; custom shortcuts respect order and text width.
        prefs[showsTool: "表情"] = false
        let longShortcut = Shortcut(name: "一键打开系统终端窗口", key: "T", command: true, shift: true)
        prefs.saveShortcut(longShortcut)
        let customWidth = TopStripLayout.estimatedToolWidth(
            for: longShortcut.id, prefs: prefs, badge: "中", sizeTitle: "标准"
        )
        precondition(customWidth > 150)

        let narrowCustom = TopStripLayout.compute(
            availableWidth: 344, prefs: prefs, badge: "中", sizeTitle: "标准",
            showsMoreButton: true, showsLayoutSwitch: true, layoutCount: 1,
            showsVoice: true, needsAccess: false, isPreview: false
        )
        precondition(narrowCustom.visibleTools.isEmpty)
        precondition(narrowCustom.overflowTools.first == longShortcut.id)
        precondition(!narrowCustom.overflowTools.contains("表情"))

        let wideCustom = TopStripLayout.compute(
            availableWidth: 880, prefs: prefs, badge: "中", sizeTitle: "标准",
            showsMoreButton: true, showsLayoutSwitch: true, layoutCount: 2,
            showsVoice: true, needsAccess: false, isPreview: false
        )
        precondition(wideCustom.visibleTools.first == longShortcut.id)
        precondition(!wideCustom.visibleTools.contains("表情"))
        precondition(wideCustom.visibleTools + wideCustom.overflowTools == TopStripLayout.enabledTools(for: prefs))

        // Emoji (>= 0x1F000 -> 18pt) and wide glyphs W/M (12pt) receive accurate width budgets.
        precondition(TopStripLayout.estimatedTextButtonWidth("😀😀") == 50)
        precondition(TopStripLayout.estimatedTextButtonWidth("汉字") == 44)
        precondition(TopStripLayout.estimatedTextButtonWidth("WWMM") == 62)
        precondition(TopStripLayout.estimatedTextButtonWidth("AAAA") == 54)

        // KeyboardState integrates toolbar width, showsLayoutSwitch and showMore callback cleanly.
        let state = KeyboardState()
        state.previewText = ""
        state.prefs = prefs
        var moreEvents = [Bool]()
        state.showMore = { moreEvents.append($0) }
        state.updatePageSize(for: 384)
        precondition(state.toolbarWidth == 344)
        precondition(state.showsLayoutSwitch)
        state.strip = .more
        precondition(state.showsLayoutSwitch)
        precondition(moreEvents == [true])
        state.strip = .layouts
        precondition(!state.showsLayoutSwitch)
        precondition(moreEvents == [true, false])
        state.strip = .normal
        precondition(state.showsLayoutSwitch)
        precondition(moreEvents == [true, false])
    }

    @MainActor private static func checkMoreMenuMergingAndSizing() {
        // Overflow contains fixed items ("键盘", "设置", "Fn") and custom/built-in tools.
        let rawOverflow = ["键盘", "表情", "复制", "设置", "Fn", "custom-1", "复制"]
        let fullSections = MoreMenuSections.build(overflowTools: rawOverflow, usesNineSize: false)
        precondition(fullSections.fixedOptions == ["设置", "尺寸", "声音", "振动", "Fn", "键盘"])
        precondition(fullSections.overflowTools == ["表情", "复制", "custom-1"])
        precondition(Set(fullSections.overflowTools).isDisjoint(with: Set(fullSections.fixedOptions)))
        precondition(Set(rawOverflow).isSubset(of: Set(fullSections.overflowTools).union(Set(fullSections.fixedOptions))))

        // Nine-key mode omits "Fn" from fixed options.
        let nineSections = MoreMenuSections.build(overflowTools: ["键盘", "表情", "粘贴"], usesNineSize: true)
        precondition(nineSections.fixedOptions == ["设置", "尺寸", "声音", "振动", "键盘"])
        precondition(nineSections.overflowTools == ["表情", "粘贴"])
        precondition(!nineSections.fixedOptions.contains("Fn"))

        // Empty overflow leaves only fixed options.
        let emptyOverflow = MoreMenuSections.build(overflowTools: [], usesNineSize: false)
        precondition(emptyOverflow.overflowTools.isEmpty)
        precondition(emptyOverflow.fixedOptions.count == 6)

        // Panel size adapts to narrow portrait screens (switches to 2 columns below 264pt) and caps height cleanly.
        let narrowTwoColSize = MoreMenuSections.panelSize(
            for: emptyOverflow, keyboardWidth: 384, availableSize: CGSize(width: 252, height: 600)
        )
        precondition(narrowTwoColSize == CGSize(width: 252, height: 144))
        let compactSize = MoreMenuSections.panelSize(
            for: emptyOverflow, keyboardWidth: 384, availableSize: CGSize(width: 360, height: 600)
        )
        precondition(compactSize == CGSize(width: 296, height: 102))
        let richOverflow = MoreMenuSections.build(
            overflowTools: (0..<24).map { "tool-\($0)" }, usesNineSize: false
        )
        let tallSize = MoreMenuSections.panelSize(
            for: richOverflow, keyboardWidth: 448, availableSize: CGSize(width: 420, height: 400)
        )
        precondition(compactSize.width <= 360 && compactSize.height < tallSize.height)
        precondition(tallSize.width <= 420 && tallSize.height <= 400)
        precondition(TopStripLayout.keepsMoreMenuOpen("尺寸") && TopStripLayout.keepsMoreMenuOpen("声音"))
        precondition(!TopStripLayout.keepsMoreMenuOpen("复制") && !TopStripLayout.keepsMoreMenuOpen("设置"))
    }

    private static func checkHeaderDragStateMachine() {
        let startFrame = CGRect(x: 200, y: 100, width: 600, height: 320)
        let limit = CGRect(x: 8, y: 8, width: 1200, height: 760)

        // 1. Mouse tap within 8pt threshold forwards everything and never starts a drag.
        var mouseTap = HeaderDragCoordinator(threshold: 8)
        precondition(mouseTap.mouseDown(inHeader: true, at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 10) == .forward)
        precondition(mouseTap.mouseDragged(to: CGPoint(x: 305, y: 405), now: 10.02) == .forward) // hypot ≈ 7.07 < 8
        precondition(!mouseTap.isDragging)
        precondition(mouseTap.mouseUp(now: 10.05) == .forward)

        // 2. Mouse drag >= 8pt begins drag, moves clamped origin, and consumes mouseUp to prevent button click.
        var mouseDrag = HeaderDragCoordinator(threshold: 8)
        precondition(mouseDrag.mouseDown(inHeader: true, at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 20) == .forward)
        precondition(mouseDrag.mouseDragged(to: CGPoint(x: 304, y: 400), now: 20.01) == .forward)
        precondition(mouseDrag.mouseDragged(to: CGPoint(x: 310, y: 400), now: 20.02) == .beginDrag(origin: CGPoint(x: 210, y: 100)))
        precondition(mouseDrag.isDragging)
        precondition(mouseDrag.mouseDragged(to: CGPoint(x: 2000, y: 2000), now: 20.05) == .moveDrag(origin: CGPoint(x: 608, y: 448)))
        precondition(mouseDrag.mouseUp(now: 20.08) == .endDrag)
        precondition(!mouseDrag.isDragging)

        // 3. Mouse down outside header never arms a header drag.
        var outside = HeaderDragCoordinator(threshold: 8)
        precondition(outside.mouseDown(inHeader: false, at: CGPoint(x: 300, y: 200), frame: startFrame, limit: limit, now: 30) == .forward)
        precondition(outside.mouseDragged(to: CGPoint(x: 400, y: 200), now: 30.05) == .forward)
        precondition(outside.mouseUp(now: 30.08) == .forward)

        // 4. Direct touch tap + synthetic mouse events: both tap and synthetic mouseUp pass through cleanly.
        var touchTap = HeaderDragCoordinator(threshold: 8)
        precondition(touchTap.directTouchBegan(at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 40))
        precondition(touchTap.mouseDown(inHeader: true, at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 40.002) == .forward)
        precondition(touchTap.directTouchMoved(to: CGPoint(x: 303, y: 404), now: 40.01) == .none) // hypot = 5 < 8
        precondition(touchTap.directTouchEnded(cancelled: false, now: 40.03) == .tapped)
        precondition(touchTap.mouseUp(now: 40.035) == .forward)

        // 5. Direct touch drag cancels active synthetic mouseDown and swallows trailing synthetic mouseDragged/mouseUp.
        var touchDrag = HeaderDragCoordinator(threshold: 8)
        precondition(touchDrag.directTouchBegan(at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 50))
        precondition(touchDrag.mouseDown(inHeader: true, at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 50.002) == .forward)
        precondition(touchDrag.directTouchMoved(to: CGPoint(x: 320, y: 410), now: 50.02)
                     == .beginDrag(origin: CGPoint(x: 220, y: 110), cancelSyntheticMouse: true))
        precondition(touchDrag.mouseDragged(to: CGPoint(x: 320, y: 410), now: 50.025) == .consume)
        precondition(touchDrag.directTouchMoved(to: CGPoint(x: 350, y: 410), now: 50.04)
                     == .moveDrag(origin: CGPoint(x: 250, y: 110)))
        precondition(touchDrag.directTouchEnded(cancelled: false, now: 50.06) == .dragged)
        // Late synthetic mouseDragged and mouseUp arriving right after finger lift must be swallowed.
        precondition(touchDrag.mouseDragged(to: CGPoint(x: 350, y: 410), now: 50.07) == .consume)
        precondition(touchDrag.mouseUp(now: 50.075) == .consume)

        // 6. Direct touch enters drag before synthetic mouseDown arrives: all synthetic mouse events are consumed.
        var earlyDrag = HeaderDragCoordinator(threshold: 8)
        precondition(earlyDrag.directTouchBegan(at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 55))
        precondition(earlyDrag.directTouchMoved(to: CGPoint(x: 320, y: 400), now: 55.01)
                     == .beginDrag(origin: CGPoint(x: 220, y: 100), cancelSyntheticMouse: false))
        precondition(earlyDrag.mouseDown(inHeader: true, at: CGPoint(x: 320, y: 400), frame: startFrame, limit: limit, now: 55.012) == .consume)
        precondition(earlyDrag.mouseDragged(to: CGPoint(x: 330, y: 400), now: 55.02) == .consume)
        precondition(earlyDrag.mouseUp(now: 55.03) == .consume)
        precondition(earlyDrag.directTouchEnded(cancelled: false, now: 55.035) == .dragged)

        // 7. A fresh direct touch tap shortly after finishing a drag works immediately.
        precondition(touchDrag.directTouchBegan(at: CGPoint(x: 260, y: 410), frame: startFrame, limit: limit, now: 50.15))
        precondition(touchDrag.mouseDown(inHeader: true, at: CGPoint(x: 260, y: 410), frame: startFrame, limit: limit, now: 50.152) == .forward)
        precondition(touchDrag.directTouchEnded(cancelled: false, now: 50.18) == .tapped)
        precondition(touchDrag.mouseUp(now: 50.185) == .forward)

        // 8. Reset clears any in-flight drag cleanly.
        precondition(touchDrag.directTouchBegan(at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 60))
        _ = touchDrag.directTouchMoved(to: CGPoint(x: 340, y: 400), now: 60.02)
        precondition(touchDrag.isDragging)
        touchDrag.reset()
        precondition(!touchDrag.isDragging && touchDrag.tracker.phase == .idle)

        // 9. P1-1a & P2: Out-of-order synthetic mouseDown arriving BEFORE directTouchBegan still hands off to directTouch
        //    and triggers cancelSyntheticMouse when crossing the 8pt threshold (even on a fast flick where button bit already cleared).
        var reordered = HeaderDragCoordinator(threshold: 8)
        precondition(reordered.mouseDown(inHeader: true, at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 100.000) == .forward)
        precondition(reordered.tracker.activeSource == .mouse)
        precondition(reordered.directTouchBegan(at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 100.005, mouseButtonPressed: false))
        precondition(reordered.tracker.activeSource == .directTouch)
        precondition(reordered.directTouchMoved(to: CGPoint(x: 320, y: 400), now: 100.020)
                     == .beginDrag(origin: CGPoint(x: 220, y: 100), cancelSyntheticMouse: true))
        precondition(reordered.directTouchEnded(cancelled: false, now: 100.040) == .dragged)

        // 10. P1-1b: Lost mouseUp (e.g. swallowed by NSMenu) never wedges subsequent directTouch or mouse taps.
        var lostMenuUp = HeaderDragCoordinator(threshold: 8)
        precondition(lostMenuUp.mouseDown(inHeader: true, at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 110.0) == .forward)
        precondition(lostMenuUp.directTouchBegan(at: CGPoint(x: 310, y: 400), frame: startFrame, limit: limit, now: 112.0, mouseButtonPressed: false))
        precondition(lostMenuUp.directTouchMoved(to: CGPoint(x: 330, y: 400), now: 112.02)
                     == .beginDrag(origin: CGPoint(x: 220, y: 100), cancelSyntheticMouse: false))
        precondition(lostMenuUp.directTouchEnded(cancelled: false, now: 112.05) == .dragged)

        var lostMouseDragUp = HeaderDragCoordinator(threshold: 8)
        precondition(lostMouseDragUp.mouseDown(inHeader: true, at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 120.0) == .forward)
        precondition(lostMouseDragUp.mouseDragged(to: CGPoint(x: 320, y: 400), now: 120.02) == .beginDrag(origin: CGPoint(x: 220, y: 100)))
        precondition(lostMouseDragUp.isDragging)
        // New mouseDown after a dropped mouseUp resets stale mouse drag instead of consuming the new click.
        precondition(lostMouseDragUp.mouseDown(inHeader: true, at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 121.0) == .forward)
        precondition(lostMouseDragUp.tracker.phase == .armed(source: .mouse))
        precondition(lostMouseDragUp.mouseUp(now: 121.03) == .forward)

        // 11. P1-1c: Synthetic mouseUp consumed BEFORE directTouchEnded must not prolong dropSyntheticMouseUntil
        //     and swallow a fast new tap within 0.12s.
        var earlyUp = HeaderDragCoordinator(threshold: 8)
        precondition(earlyUp.directTouchBegan(at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 130.00))
        precondition(earlyUp.mouseDown(inHeader: true, at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 130.002) == .forward)
        precondition(earlyUp.directTouchMoved(to: CGPoint(x: 320, y: 400), now: 130.02)
                     == .beginDrag(origin: CGPoint(x: 220, y: 100), cancelSyntheticMouse: true))
        precondition(earlyUp.mouseUp(now: 130.05) == .consume)
        precondition(earlyUp.directTouchEnded(cancelled: false, now: 130.06) == .dragged)
        // 0.04s later (< 0.12s): a brand new click must pass through untouched.
        precondition(earlyUp.mouseDown(inHeader: true, at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 130.10) == .forward)
        precondition(earlyUp.mouseUp(now: 130.12) == .forward)

        // 12. P1-5: Once a hold shortcut / voice press is engaged, crossing 8pt disarms header drag instead of stealing hold.
        var engagedMouse = HeaderDragCoordinator(threshold: 8)
        precondition(engagedMouse.mouseDown(inHeader: true, at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 140.0) == .forward)
        precondition(engagedMouse.mouseDragged(to: CGPoint(x: 304, y: 400), now: 140.05, holdEngaged: false) == .forward)
        precondition(engagedMouse.mouseDragged(to: CGPoint(x: 314, y: 400), now: 140.25, holdEngaged: true) == .forward)
        precondition(!engagedMouse.isDragging && engagedMouse.tracker.phase == .idle)
        precondition(engagedMouse.mouseUp(now: 140.40) == .forward)

        var engagedTouch = HeaderDragCoordinator(threshold: 8)
        precondition(engagedTouch.directTouchBegan(at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 150.0))
        precondition(engagedTouch.mouseDown(inHeader: true, at: CGPoint(x: 300, y: 400), frame: startFrame, limit: limit, now: 150.002) == .forward)
        precondition(engagedTouch.directTouchMoved(to: CGPoint(x: 314, y: 400), now: 150.25, holdEngaged: true) == .none)
        precondition(!engagedTouch.isDragging && engagedTouch.tracker.phase == .idle)
        precondition(engagedTouch.directTouchEnded(cancelled: false, now: 150.40) == .ignored)
        precondition(engagedTouch.mouseUp(now: 150.405) == .forward)
    }

    @MainActor private static func checkShortcutPressEngagement() async throws {
        let press = ShortcutPress()
        let btn = UUID()
        let holdItem = Shortcut(name: "按住", key: "Z", command: false, control: true, hold: true)
        let tapItem = Shortcut(name: "点按", key: "C", command: true, hold: false)
        precondition(!press.isEngaged)

        press.begin(holdItem, owner: .gesture(btn), valid: { true }, current: { "ABC" }, select: {},
                    press: { .init(release: {}) }, message: { _ in })
        // Immediately after press-down (< 160ms), hold is not yet engaged so a fast drag can still take over.
        precondition(!press.isEngaged)
        let deadline = ContinuousClock.now + .milliseconds(1000)
        while !press.isEngaged && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(press.isEngaged)
        press.stop()
        precondition(!press.isEngaged)

        // Tap-only shortcuts never engage hold protection.
        press.begin(tapItem, owner: nil, valid: { true }, current: { "ABC" }, select: {},
                    press: { .init(release: {}) }, message: { _ in })
        precondition(!press.isEngaged)
        press.stop()

        // Regression: dismissing the More popover (which calls shortcutPress.stop()) BEFORE firing a tap shortcut
        // allows the async press() to execute cleanly without being cancelled.
        let model = KeyboardState()
        model.previewText = ""
        var fired = [String]()
        model.showMore = { [weak model] visible in
            if !visible { model?.shortcutPress.stop() }
        }
        model.shortcutDown = { [weak model] item, owner in
            model?.shortcutPress.begin(item, owner: owner, valid: { true }, current: { "ABC" }, select: {},
                                       press: {
                fired.append("down")
                return .init(release: { fired.append("up") })
            }, message: { preconditionFailure($0) })
        }
        model.strip = .more
        // Mirrors MoreToolsPopoverView tap-shortcut action order: onDismiss() then shortcutDown.
        model.strip = .normal
        model.shortcutDown?(tapItem, nil)
        let tapDeadline = ContinuousClock.now + .milliseconds(1000)
        while fired != ["down", "up"] && ContinuousClock.now < tapDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(fired == ["down", "up"] && model.strip == .normal)
    }

    private static func checkKeyboardGeometryMovementAndMoreFrame() {
        let screens = [
            CGRect(x: 8, y: 8, width: 1200, height: 760),     // landscape
            CGRect(x: 8, y: 8, width: 760, height: 1160),     // portrait
            CGRect(x: -1200, y: 38, width: 1184, height: 720) // secondary negative-X monitor
        ]
        for limit in screens {
            let nineFrame = CGRect(x: limit.midX - 224, y: limit.minY + 20, width: 448, height: 400)
            for dx: CGFloat in [-2000, -50, 0, 50, 2000] {
                for dy: CGFloat in [-2000, -50, 0, 50, 2000] {
                    let origin = KeyboardGeometry.moved(nineFrame, delta: CGPoint(x: dx, y: dy), in: limit)
                    let movedRect = CGRect(origin: origin, size: nineFrame.size)
                    precondition(limit.contains(movedRect))
                }
            }

            // More popover always stays completely inside visible limit (both when keyboard is near bottom and near top).
            let popoverSize = CGSize(width: 296, height: 160)
            let bottomKeyboard = CGRect(x: limit.minX + 10, y: limit.minY + 10, width: 448, height: 350)
            let bottomAnchor = CGRect(x: bottomKeyboard.minX + 26, y: bottomKeyboard.maxY - 44, width: 36, height: 44)
            let aboveFrame = KeyboardGeometry.morePanelFrame(
                size: popoverSize, anchor: bottomAnchor, keyboard: bottomKeyboard, in: limit
            )
            precondition(limit.contains(aboveFrame))
            precondition(aboveFrame.minY >= bottomKeyboard.maxY)

            let topKeyboard = CGRect(x: limit.maxX - 448, y: limit.maxY - 350, width: 448, height: 350)
            let topAnchor = CGRect(x: topKeyboard.minX + 26, y: topKeyboard.maxY - 44, width: 36, height: 44)
            let belowFrame = KeyboardGeometry.morePanelFrame(
                size: popoverSize, anchor: topAnchor, keyboard: topKeyboard, in: limit
            )
            precondition(limit.contains(belowFrame))
            precondition(belowFrame.maxY <= topAnchor.minY)
        }

        // Oversized keyboard frame in an unexpectedly narrow limit clamps safely to limit.origin without inverting bounds.
        let tinyLimit = CGRect(x: 10, y: 20, width: 300, height: 200)
        let hugeKeyboard = CGRect(x: 50, y: 50, width: 530, height: 320)
        let safeOrigin = KeyboardGeometry.moved(hugeKeyboard, delta: CGPoint(x: 100, y: 100), in: tinyLimit)
        precondition(safeOrigin == tinyLimit.origin)
    }
}
