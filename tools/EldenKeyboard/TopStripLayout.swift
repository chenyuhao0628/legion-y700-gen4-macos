// SPDX-License-Identifier: BSD-2-Clause-Patent
import CoreGraphics
import Foundation
import SwiftUI

struct TopStripLayout: Equatable {
    static let horizontalPadding: CGFloat = 6
    static let itemSpacing: CGFloat = 4
    static let toolSpacing: CGFloat = 5
    static let moreButtonWidth: CGFloat = 36
    static let dividerWidth: CGFloat = 1
    static let singleLayoutWidth: CGFloat = 62
    static let dualLayoutWidth: CGFloat = 122
    static let voiceButtonWidth: CGFloat = 62
    static let shortcutButtonWidth: CGFloat = 50
    static let dismissButtonWidth: CGFloat = 36
    static let exitPreviewWidth: CGFloat = 40
    static let accessButtonWidth: CGFloat = 36
    static let minToolWidth: CGFloat = 36
    static let safetyMargin: CGFloat = 4

    static let icons: [String: String] = [
        "键盘": "keyboard",
        "表情": "face.smiling",
        "选择": "selection.pin.in.out",
        "复制": "doc.on.doc",
        "粘贴": "doc.on.clipboard",
        "全选": "text.badge.checkmark",
        "撤销": "arrow.uturn.backward",
        "重做": "arrow.uturn.forward",
        "关闭标签": "xmark.rectangle",
        "剪切": "scissors",
        "滑行": "scribble",
        "设置": "gearshape",
        "收起": "keyboard.chevron.compact.down",
        "授权": "lock.open",
        "取消": "xmark.circle",
        "声音": "speaker.wave.2",
        "振动": "waveform",
    ]

    static let builtInTools = Set(Preferences.tools)
    static let moreFixedBaseOptions = ["设置", "尺寸", "声音", "振动", "Fn", "键盘"]
    static let toggleTools: Set<String> = ["尺寸", "声音", "振动", "Fn", "简繁", "滑行"]

    let visibleTools: [String]
    let overflowTools: [String]
    let availableToolsWidth: CGFloat

    static func shouldUseCompactLayouts(
        stripWidth: CGFloat,
        pageSize: Int,
        needsAccess: Bool,
        isPreview: Bool
    ) -> Bool {
        guard !isPreview else { return false }
        if pageSize == 2 { return true }
        return needsAccess && stripWidth > 0 && stripWidth < 400
    }

    static func enabledTools(for prefs: Preferences) -> [String] {
        let customIDs = Set(prefs.shortcuts.map(\.id))
        var seen = Set<String>()
        return prefs.order.filter { id in
            guard prefs[showsTool: id],
                  builtInTools.contains(id) || customIDs.contains(id) else { return false }
            return seen.insert(id).inserted
        }
    }

    static func displayTitle(for id: String, prefs: Preferences, badge: String, sizeTitle: String) -> String {
        if let custom = prefs.shortcuts.first(where: { $0.id == id }) {
            return custom.name
        }
        switch id {
        case "模式": return badge
        case "尺寸": return sizeTitle
        case "简繁": return prefs.traditional ? "繁" : "简"
        default: return id
        }
    }

    static func estimatedToolWidth(for id: String, prefs: Preferences, badge: String, sizeTitle: String) -> CGFloat {
        if prefs.shortcuts.contains(where: { $0.id == id }) {
            let title = displayTitle(for: id, prefs: prefs, badge: badge, sizeTitle: sizeTitle)
            return estimatedTextButtonWidth(title)
        }
        if icons[id] != nil {
            return minToolWidth
        }
        let title = displayTitle(for: id, prefs: prefs, badge: badge, sizeTitle: sizeTitle)
        return estimatedTextButtonWidth(title)
    }

    static func estimatedTextButtonWidth(_ text: String) -> CGFloat {
        var width: CGFloat = 0
        for scalar in text.unicodeScalars {
            if scalar.value >= 0x1F000 {
                width += 18
            } else if scalar.value >= 0x2E80 {
                width += 15
            } else if "⌃⌥⇧⌘⌫⌦↑↓←→".unicodeScalars.contains(scalar) {
                width += 13
            } else if scalar == "W" || scalar == "M" {
                width += 12
            } else if scalar.properties.isUppercase {
                width += 10
            } else {
                width += 8.5
            }
        }
        // Horizontal padding (5 * 2) plus slight rendering safety margin.
        return max(minToolWidth, ceil(width + 14))
    }

    static func compute(
        availableWidth: CGFloat,
        prefs: Preferences,
        badge: String,
        sizeTitle: String,
        showsMoreButton: Bool,
        showsLayoutSwitch: Bool,
        layoutCount: Int,
        showsVoice: Bool,
        needsAccess: Bool,
        isPreview: Bool
    ) -> TopStripLayout {
        let enabled = enabledTools(for: prefs)
        var fixed: CGFloat = horizontalPadding * 2 + safetyMargin
        if showsMoreButton {
            fixed += moreButtonWidth + itemSpacing + dividerWidth + itemSpacing
        }
        if showsLayoutSwitch {
            if layoutCount == 1 {
                fixed += singleLayoutWidth + itemSpacing
            } else if layoutCount >= 2 {
                fixed += dualLayoutWidth + itemSpacing
            }
            if showsVoice {
                fixed += voiceButtonWidth + itemSpacing
            }
            fixed += shortcutButtonWidth + itemSpacing
        }
        if needsAccess {
            fixed += accessButtonWidth + itemSpacing
        }
        fixed += itemSpacing + dividerWidth + itemSpacing + (isPreview ? exitPreviewWidth : dismissButtonWidth)

        let budget = max(0, availableWidth - fixed)
        var visible = [String]()
        var overflow = [String]()
        var used: CGFloat = 0
        var overflowing = false

        for id in enabled {
            if overflowing {
                overflow.append(id)
                continue
            }
            let w = estimatedToolWidth(for: id, prefs: prefs, badge: badge, sizeTitle: sizeTitle)
            let needed = visible.isEmpty ? w : (used + toolSpacing + w)
            if needed <= budget {
                visible.append(id)
                used = needed
            } else {
                overflowing = true
                overflow.append(id)
            }
        }
        return TopStripLayout(visibleTools: visible, overflowTools: overflow, availableToolsWidth: budget)
    }

    static func keepsMoreMenuOpen(_ id: String) -> Bool {
        toggleTools.contains(id)
    }
}

struct MoreMenuSections: Equatable {
    static let twoColumnThreshold: CGFloat = 264

    let overflowTools: [String]
    let fixedOptions: [String]

    static func build(overflowTools: [String], usesNineSize: Bool) -> MoreMenuSections {
        let fixed = TopStripLayout.moreFixedBaseOptions.filter { !usesNineSize || $0 != "Fn" }
        let fixedSet = Set(fixed)
        var seen = Set<String>()
        let uniqueOverflow = overflowTools.filter { id in
            !fixedSet.contains(id) && seen.insert(id).inserted
        }
        return MoreMenuSections(overflowTools: uniqueOverflow, fixedOptions: fixed)
    }

    static func panelSize(
        for sections: MoreMenuSections,
        keyboardWidth: CGFloat,
        availableSize: CGSize
    ) -> CGSize {
        let maxWidth = max(180, availableSize.width)
        let preferredWidth = min(296, max(252, keyboardWidth - 24))
        let width = min(preferredWidth, maxWidth)
        let columns = width < twoColumnThreshold ? 2 : 3
        let padding: CGFloat = 12
        let rowHeight: CGFloat = 36
        let rowSpacing: CGFloat = 6
        let dividerBlock: CGFloat = 17

        func sectionHeight(count: Int) -> CGFloat {
            guard count > 0 else { return 0 }
            let rows = (count + columns - 1) / columns
            return CGFloat(rows) * rowHeight + CGFloat(max(0, rows - 1)) * rowSpacing
        }

        let topH = sectionHeight(count: sections.overflowTools.count)
        let bottomH = sectionHeight(count: sections.fixedOptions.count)
        let middle = (topH > 0 && bottomH > 0) ? dividerBlock : 0
        let contentHeight = padding * 2 + topH + middle + bottomH
        let maxHeight = max(140, min(availableSize.height, max(220, availableSize.height * 0.58)))
        return CGSize(width: width.rounded(), height: min(contentHeight, maxHeight).rounded())
    }
}

struct HeaderDragTracker: Equatable {
    enum Source: Equatable {
        case mouse
        case directTouch
    }

    enum Phase: Equatable {
        case idle
        case armed(source: Source)
        case dragging(source: Source)
    }

    enum MoveResult: Equatable {
        case ignored
        case pending
        case began(CGPoint)
        case moved(CGPoint)
    }

    enum EndResult: Equatable {
        case ignored
        case tapped
        case dragged
    }

    static let defaultThreshold: CGFloat = 8

    let threshold: CGFloat
    private(set) var phase: Phase = .idle
    private var startPoint: CGPoint = .zero
    private var startFrame: CGRect = .zero
    private var limit: CGRect = .zero

    init(threshold: CGFloat = Self.defaultThreshold) {
        self.threshold = max(0, threshold)
    }

    var isActive: Bool { phase != .idle }

    var isDragging: Bool {
        if case .dragging = phase { return true }
        return false
    }

    var activeSource: Source? {
        switch phase {
        case .idle: return nil
        case .armed(let s), .dragging(let s): return s
        }
    }

    mutating func begin(source: Source, at point: CGPoint, frame: CGRect, limit: CGRect) {
        phase = .armed(source: source)
        startPoint = point
        startFrame = frame
        self.limit = limit
    }

    mutating func move(source: Source, to point: CGPoint) -> MoveResult {
        let delta = CGPoint(x: point.x - startPoint.x, y: point.y - startPoint.y)
        switch phase {
        case .idle:
            return .ignored
        case .armed(let active):
            guard active == source else { return .ignored }
            guard hypot(delta.x, delta.y) >= threshold else { return .pending }
            phase = .dragging(source: active)
            return .began(KeyboardGeometry.moved(startFrame, delta: delta, in: limit))
        case .dragging(let active):
            guard active == source else { return .ignored }
            return .moved(KeyboardGeometry.moved(startFrame, delta: delta, in: limit))
        }
    }

    mutating func end(source: Source) -> EndResult {
        switch phase {
        case .idle:
            return .ignored
        case .armed(let active):
            guard active == source else { return .ignored }
            reset()
            return .tapped
        case .dragging(let active):
            guard active == source else { return .ignored }
            reset()
            return .dragged
        }
    }

    mutating func reset() {
        phase = .idle
        startPoint = .zero
        startFrame = .zero
        limit = .zero
    }
}

struct HeaderDragCoordinator: Equatable {
    enum DirectMoveAction: Equatable {
        case none
        case beginDrag(origin: CGPoint, cancelSyntheticMouse: Bool)
        case moveDrag(origin: CGPoint)
    }

    enum MouseDownAction: Equatable {
        case forward
        case consume
    }

    enum MouseMoveAction: Equatable {
        case forward
        case consume
        case beginDrag(origin: CGPoint)
        case moveDrag(origin: CGPoint)
    }

    enum MouseUpAction: Equatable {
        case forward
        case consume
        case endDrag
    }

    static let directTouchMouseCooldown: TimeInterval = 0.30
    static let lateSyntheticDownWindow: TimeInterval = 0.12
    static let mouseToTouchHandoffWindow: TimeInterval = 0.15

    private(set) var tracker: HeaderDragTracker
    private(set) var lastDirectTouchTime: TimeInterval = -.greatestFiniteMagnitude
    private(set) var forwardedHeaderMouseDownTime: TimeInterval = -.greatestFiniteMagnitude
    private(set) var syntheticMouseDownActive = false
    private(set) var syntheticMouseUpConsumed = false
    private(set) var headerMouseButtonOpen = false
    private(set) var dropSyntheticMouseUntil: TimeInterval = -.greatestFiniteMagnitude

    init(threshold: CGFloat = HeaderDragTracker.defaultThreshold) {
        tracker = HeaderDragTracker(threshold: threshold)
    }

    var isDragging: Bool { tracker.isDragging }

    mutating func directTouchBegan(
        at point: CGPoint,
        frame: CGRect,
        limit: CGRect,
        now: TimeInterval,
        mouseButtonPressed: Bool = true
    ) -> Bool {
        if tracker.activeSource == .directTouch {
            return false
        }
        let recentMouseDown = (now - forwardedHeaderMouseDownTime) <= Self.mouseToTouchHandoffWindow
        if tracker.activeSource == .mouse {
            let canTakeOver = !mouseButtonPressed || (!tracker.isDragging && recentMouseDown)
            guard canTakeOver else { return false }
            tracker.reset()
        }
        syntheticMouseDownActive = headerMouseButtonOpen && recentMouseDown
        syntheticMouseUpConsumed = false
        lastDirectTouchTime = now
        dropSyntheticMouseUntil = -.greatestFiniteMagnitude
        tracker.begin(source: .directTouch, at: point, frame: frame, limit: limit)
        return true
    }

    mutating func directTouchMoved(
        to point: CGPoint,
        now: TimeInterval,
        holdEngaged: Bool = false
    ) -> DirectMoveAction {
        guard tracker.activeSource == .directTouch else { return .none }
        lastDirectTouchTime = now
        if !tracker.isDragging && holdEngaged {
            tracker.reset()
            syntheticMouseDownActive = false
            return .none
        }
        switch tracker.move(source: .directTouch, to: point) {
        case .began(let origin):
            let cancelMouse = syntheticMouseDownActive
            syntheticMouseDownActive = false
            if cancelMouse { headerMouseButtonOpen = false }
            dropSyntheticMouseUntil = syntheticMouseUpConsumed
                ? -.greatestFiniteMagnitude
                : (now + Self.directTouchMouseCooldown)
            return .beginDrag(origin: origin, cancelSyntheticMouse: cancelMouse)
        case .moved(let origin):
            if !syntheticMouseUpConsumed {
                dropSyntheticMouseUntil = now + Self.directTouchMouseCooldown
            }
            return .moveDrag(origin: origin)
        case .pending, .ignored:
            return .none
        }
    }

    mutating func directTouchEnded(cancelled: Bool, now: TimeInterval) -> HeaderDragTracker.EndResult {
        guard tracker.activeSource == .directTouch else { return .ignored }
        lastDirectTouchTime = now
        let result = tracker.end(source: .directTouch)
        if result == .dragged {
            dropSyntheticMouseUntil = syntheticMouseUpConsumed
                ? -.greatestFiniteMagnitude
                : (now + Self.directTouchMouseCooldown)
        }
        syntheticMouseUpConsumed = false
        if cancelled {
            syntheticMouseDownActive = false
        }
        return result
    }

    mutating func mouseDown(
        inHeader: Bool,
        at point: CGPoint,
        frame: CGRect,
        limit: CGRect,
        now: TimeInterval
    ) -> MouseDownAction {
        if tracker.activeSource == .directTouch {
            if tracker.isDragging {
                return .consume
            }
            if inHeader {
                syntheticMouseDownActive = true
                headerMouseButtonOpen = true
                forwardedHeaderMouseDownTime = now
            }
            return .forward
        }
        if tracker.activeSource == .mouse {
            tracker.reset()
        }
        if now <= dropSyntheticMouseUntil && (now - lastDirectTouchTime) <= Self.lateSyntheticDownWindow {
            return .consume
        }
        dropSyntheticMouseUntil = -.greatestFiniteMagnitude
        syntheticMouseDownActive = false
        syntheticMouseUpConsumed = false
        if (now - lastDirectTouchTime) <= Self.directTouchMouseCooldown {
            headerMouseButtonOpen = inHeader
            if inHeader { forwardedHeaderMouseDownTime = now }
            return .forward
        }
        headerMouseButtonOpen = inHeader
        if inHeader {
            forwardedHeaderMouseDownTime = now
            tracker.begin(source: .mouse, at: point, frame: frame, limit: limit)
        }
        return .forward
    }

    mutating func mouseDragged(
        to point: CGPoint,
        now: TimeInterval,
        holdEngaged: Bool = false
    ) -> MouseMoveAction {
        if tracker.activeSource == .directTouch {
            return tracker.isDragging ? .consume : .forward
        }
        if now <= dropSyntheticMouseUntil && tracker.activeSource != .mouse {
            return .consume
        }
        guard tracker.activeSource == .mouse else { return .forward }
        if !tracker.isDragging && holdEngaged {
            tracker.reset()
            return .forward
        }
        switch tracker.move(source: .mouse, to: point) {
        case .began(let origin):
            headerMouseButtonOpen = false
            return .beginDrag(origin: origin)
        case .moved(let origin):
            return .moveDrag(origin: origin)
        case .pending, .ignored:
            return .forward
        }
    }

    mutating func mouseUp(now: TimeInterval) -> MouseUpAction {
        headerMouseButtonOpen = false
        if tracker.activeSource == .directTouch {
            syntheticMouseDownActive = false
            if tracker.isDragging {
                syntheticMouseUpConsumed = true
                dropSyntheticMouseUntil = -.greatestFiniteMagnitude
                return .consume
            }
            return .forward
        }
        if now <= dropSyntheticMouseUntil && tracker.activeSource != .mouse {
            syntheticMouseDownActive = false
            syntheticMouseUpConsumed = false
            dropSyntheticMouseUntil = -.greatestFiniteMagnitude
            return .consume
        }
        guard tracker.activeSource == .mouse else { return .forward }
        return tracker.end(source: .mouse) == .dragged ? .endDrag : .forward
    }

    mutating func reset() {
        tracker.reset()
        syntheticMouseDownActive = false
        syntheticMouseUpConsumed = false
        headerMouseButtonOpen = false
        dropSyntheticMouseUntil = -.greatestFiniteMagnitude
    }
}

struct MoreToolsPopoverView: View {
    @ObservedObject var model: KeyboardState
    @Environment(\.colorScheme) private var colorScheme
    let onDismiss: @MainActor () -> Void

    private var ink: Color {
        Color(white: colorScheme == .dark ? 0.94 : 0.12)
    }

    private var tileFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.045)
    }

    private var tileBorder: Color {
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)
    }

    private var activeFill: Color { Color.accentColor.opacity(0.16) }
    private var activeBorder: Color { Color.accentColor.opacity(0.34) }

    private func isActive(_ id: String) -> Bool {
        let p = model.prefs
        return model.panel == id
            || (id == "Fn" && model.fn)
            || (id == "滑行" && p.glide && model.canGlide)
            || (id == "声音" && p.sounds)
            || (id == "振动" && p.haptics)
    }

    private func isDisabled(_ id: String) -> Bool {
        (id == "滑行" && !model.canGlide)
            || (id == "简繁" && model.mode != .pinyin)
            || (id == "Fn" && model.board != .full)
    }

    private func menuTitle(for id: String) -> String {
        switch id {
        case "模式": return model.badge
        case "尺寸": return model.size.isEmpty ? "尺寸" : model.size
        case "简繁": return model.prefs.traditional ? "繁体" : "简体"
        default: return id
        }
    }

    private func menuIcon(for id: String) -> String? {
        if let symbol = TopStripLayout.icons[id] { return symbol }
        switch id {
        case "模式": return "globe"
        case "尺寸": return "arrow.up.left.and.arrow.down.right"
        default: return nil
        }
    }

    @ViewBuilder
    private func tile(for id: String) -> some View {
        if let item = model.prefs.shortcuts.first(where: { $0.id == id }) {
            if item.isHold {
                ShortcutButton(model: model, shortcut: item) {
                    shortcutTileContent(title: item.name, isHold: true)
                }
            } else {
                Button {
                    onDismiss()
                    model.shortcutDown?(item, nil)
                } label: {
                    shortcutTileContent(title: item.name, isHold: false)
                }
                .help(item.name + " " + item.description)
                .accessibilityLabel(item.name)
            }
        } else {
            let active = isActive(id)
            let disabled = isDisabled(id)
            let title = menuTitle(for: id)
            Button {
                model.action?(id)
                if !TopStripLayout.keepsMoreMenuOpen(id) && model.strip == .more {
                    onDismiss()
                }
            } label: {
                HStack(spacing: 4) {
                    if let symbol = menuIcon(for: id) {
                        Image(systemName: symbol)
                            .font(.system(size: 13, weight: .medium))
                    }
                    Text(title)
                        .font(.system(size: 13, weight: active ? .semibold : .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .foregroundStyle(active || id == "授权" ? Color.accentColor : ink)
                .background(active ? activeFill : tileFill, in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(active ? activeBorder : tileBorder, lineWidth: 0.5)
                )
                .contentShape(Rectangle())
            }
            .disabled(disabled)
            .opacity(disabled ? 0.42 : 1)
            .help(id == "模式" ? "切换系统输入源 " + model.sourceName : id)
            .accessibilityLabel(title)
        }
    }

    private func shortcutTileContent(title: String, isHold: Bool) -> some View {
        HStack(spacing: 4) {
            if isHold {
                Image(systemName: "hand.tap")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity)
        .frame(height: 36)
        .foregroundStyle(ink)
        .background(tileFill, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(tileBorder, lineWidth: 0.5)
        )
        .contentShape(Rectangle())
    }

    var body: some View {
        GeometryReader { geo in
            let sections = model.moreMenuSections()
            let columns = geo.size.width < MoreMenuSections.twoColumnThreshold ? 2 : 3
            let grid = Array(repeating: GridItem(.flexible(), spacing: 6), count: columns)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 8) {
                    if !sections.overflowTools.isEmpty {
                        LazyVGrid(columns: grid, spacing: 6) {
                            ForEach(sections.overflowTools, id: \.self) { id in
                                tile(for: id)
                            }
                        }
                        Rectangle()
                            .fill(tileBorder)
                            .frame(height: 0.5)
                            .padding(.vertical, 0)
                    }
                    LazyVGrid(columns: grid, spacing: 6) {
                        ForEach(sections.fixedOptions, id: \.self) { id in
                            tile(for: id)
                        }
                    }
                }
                .padding(12)
            }
            .scrollBounceBehavior(.basedOnSize)
            .buttonStyle(.plain)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(colorScheme == .dark
                      ? Color(white: 0.16, opacity: 0.94)
                      : Color(white: 0.97, opacity: 0.96))
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(tileBorder, lineWidth: 0.5)
        )
    }
}
