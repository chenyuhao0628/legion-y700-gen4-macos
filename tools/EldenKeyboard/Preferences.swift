import Carbon
// SPDX-License-Identifier: BSD-2-Clause-Patent
import SwiftUI

/// Explicit preference suite so standalone `.app` and bare `Contents/Helpers/elden-kbd-worker`
/// share identical user settings (layout, T9, shortcuts, AutoShowOnFocus) without loss.
let kEldenKeyboardSuiteName = "org.elden.EldenKeyboard"
let kEldenKeyboardDefaults: UserDefaults = UserDefaults(suiteName: kEldenKeyboardSuiteName) ?? .standard

enum TypingMode: String, Codable, CaseIterable {
    case system = "系统"
    case pinyin = "中文"
    case english = "英文"

    // Language alone does not identify the physical ANSI punctuation keys.
    static func usesUSKeys(_ id: String) -> Bool {
        ["com.apple.keylayout.abc", "com.apple.keylayout.us"].contains(id.lowercased())
    }

    static func resolve(id: String, language: String) -> Self {
        let name = id.lowercased()
        if name.contains("pinyin") || name.hasSuffix(".itabc") { return .pinyin }
        if name.hasPrefix("com.apple.keylayout.") &&
            (language.hasPrefix("en") || usesUSKeys(name)) {
            return .english
        }
        return .system
    }
}
enum Board: String, Codable, CaseIterable {
    case full = "完整键盘"
    case touch = "触屏全拼"
    case nine = "九宫格"
    case split = "双拇指分体键盘"
    case digits = "数字"
    case symbols = "符号"

    static let mainLayouts: [Board] = [.full, .touch, .nine, .split]

    var shortTitle: String {
        switch self {
        case .full: return "全键盘"
        case .touch: return "全拼"
        case .nine: return "九宫格"
        case .split: return "分体"
        case .digits: return "数字"
        case .symbols: return "符号"
        }
    }
}

enum FullKeyboardStyle: String, Codable, CaseIterable, Sendable {
    case standard = "标准 MacBook"
    case centered = "平板居中（倒 T 方向键）"
}

enum TouchLayoutStyle: String, Codable, CaseIterable, Sendable {
    case classic = "经典铺满"
    case phone = "手机比例 + 底部栏"
}

enum SymbolPanelStyle: String, Codable, CaseIterable, Sendable {
    case classic = "经典分页"
    case sidebar = "左侧分类栏"
}

enum SelectionPadStyle: String, Codable, CaseIterable, Sendable {
    case classic = "经典文字"
    case icons = "图标 + 标注"
}
enum KeyboardTransparency {
    static let key = "Transparency"
    static let range = 0.0...85.0

    static func clamp(_ percent: Double) -> Double {
        min(range.upperBound, max(range.lowerBound, percent))
    }

    static func opacity(_ percent: Double) -> CGFloat {
        (100 - clamp(percent)) / 100
    }
}

struct Shortcut: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var name = ""
    var key = "S"
    var command = true, shift = false, option = false, control = false
    var hold: Bool?
    var isHold: Bool { hold == true }
    var isVoice: Bool { id == Self.voice.id }
    static let voice = Shortcut(id: "豆包语音", name: "语音", key: "Z", command: false, control: true, hold: true)
    static let starters = [
        Shortcut(name: "复制", key: "C"), Shortcut(name: "粘贴", key: "V"), Shortcut(name: "剪切", key: "X"),
        Shortcut(name: "全选", key: "A"), Shortcut(name: "撤销", key: "Z"), Shortcut(name: "重做", key: "Z", shift: true),
        Shortcut(name: "查找", key: "F"), Shortcut(name: "保存", key: "S"), Shortcut(name: "切换应用", key: "Tab"),
        Shortcut(name: "新建标签", key: "T"), Shortcut(name: "关闭标签", key: "W"), Shortcut(name: "截取选区", key: "4", shift: true)
    ]
    var flags: CGEventFlags {
        var f = CGEventFlags()
        if command { f.insert(.maskCommand) }
        if shift { f.insert(.maskShift) }
        if option { f.insert(.maskAlternate) }
        if control { f.insert(.maskControl) }
        return f
    }
    var description: String {
        (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "") + key
    }
}

struct MoreItem: Codable, Equatable, Identifiable {
    var id: String
    var enabled: Bool
}

struct ChinItem: Codable, Equatable, Identifiable {
    enum Side: String, Codable, CaseIterable {
        case left = "左"
        case right = "右"
    }
    var id: String
    var side: Side
    var enabled: Bool
}

struct Preferences: Codable, Equatable {
    static let legacyTools = [
        "模式", "键盘", "表情", "选择", "复制", "粘贴", "全选", "撤销", "尺寸", "声音", "振动", "Fn", "关闭标签", "剪切", "重做", "简繁", "滑行", "设置",
    ]
    static let tools = legacyTools.filter { $0 != "键盘" }
    var order = tools
    static let oldHidden: Set<String> = ["剪切", "重做", "简繁", "滑行"]
    var hidden = oldHidden.union(["设置", "声音", "振动", "尺寸", "Fn"])
    var shortcuts = [Shortcut]()
    var voice: Shortcut?
    var localVoice: Bool?
    var speechLanguage: String?
    var voiceShortcut: Shortcut { localVoice == true ? .voice : voice ?? .voice }
    var voiceButtonTitle: String { voiceShortcut.isHold ? "按住说" : "语音" }
    private var addedStarters: Bool?

    // Fixed entries share the existing hidden set but never enter the scrollable
    // order. Both are visible in older preferences without rewriting that order.
    subscript(showsTool id: String) -> Bool {
        get { !hidden.contains(id) }
        set {
            if newValue { hidden.remove(id) } else { hidden.insert(id) }
        }
    }

    var customTopBar: Bool?
    var effectiveCustomTopBar: Bool {
        get { customTopBar == true }
        set { customTopBar = newValue }
    }

    var pinnedLayouts: [Board]?
    static let allMoreTools: [(id: String, title: String, symbol: String)] = [
        ("快捷栏设置", "快捷栏自定义", "slider.horizontal.3"),
        ("声音", "按键音", "speaker.wave.2"),
        ("振动", "触感反馈", "waveform"),
        ("自动弹", "聚焦自动显示", "sparkles"),
        ("切换避让", "窗口避让模式", WindowAvoidanceTool.symbol),
        ("原生中文", "全拼原生输入法", "character.textbox"),
        ("数字行", "全拼数字行", "number"),
        ("切换全键盘风格", "全键盘居中 / 标准", "keyboard"),
        ("Fn", "功能键 Fn", "fn"),
        ("尺寸", "尺寸档位", "arrow.up.left.and.arrow.down.right"),
    ]
    static let defaultMoreItems: [MoreItem] = allMoreTools.map { MoreItem(id: $0.id, enabled: true) }
    var moreItems: [MoreItem]?

    var effectiveMoreItems: [MoreItem] {
        get {
            guard let items = moreItems else { return Self.defaultMoreItems }
            let known = Set(Self.allMoreTools.map(\.id))
            var valid = items.filter { known.contains($0.id) }
            let existing = Set(valid.map(\.id))
            for meta in Self.allMoreTools where !existing.contains(meta.id) {
                valid.append(MoreItem(id: meta.id, enabled: true))
            }
            return valid
        }
        set { moreItems = newValue }
    }

    func moreTitle(for id: String) -> String {
        Self.allMoreTools.first { $0.id == id }?.title ?? id
    }

    func moreSymbol(for id: String) -> String {
        Self.allMoreTools.first { $0.id == id }?.symbol ?? "slider.horizontal.3"
    }

    mutating func setMoreItemEnabled(_ id: String, _ enabled: Bool) {
        var items = effectiveMoreItems
        if let i = items.firstIndex(where: { $0.id == id }) {
            items[i].enabled = enabled
            effectiveMoreItems = items
        }
    }

    mutating func moveMoreItem(_ id: String, by delta: Int) {
        var items = effectiveMoreItems
        guard let idx = items.firstIndex(where: { $0.id == id }),
              items.indices.contains(idx + delta) else { return }
        items.swapAt(idx, idx + delta)
        effectiveMoreItems = items
    }

    /// Feature/setting toggles belong in the More strip (`…`) & Settings, never in shortcut toolbars.
    static let nonShortcutTools: Set<String> = ["声音", "振动", "滑行", "简繁", "尺寸", "Fn", "设置"]

    /// Middle scrollable toolbar items (pure shortcut/action tools + pinned custom shortcuts).
    var middleToolOrder: [String] {
        order.filter { !Self.nonShortcutTools.contains($0) }
    }

    var visibleMiddleTools: [String] {
        middleToolOrder.filter { self[showsTool: $0] }
    }

    mutating func moveMiddleTool(_ id: String, by delta: Int) {
        let visible = middleToolOrder
        guard let vi = visible.firstIndex(of: id), visible.indices.contains(vi + delta),
              let a = order.firstIndex(of: id),
              let b = order.firstIndex(of: visible[vi + delta]) else { return }
        order.swapAt(a, b)
    }

    /// Customizable top-bar fixed entry zones (Left & Right independent ordered lists).
    static let topLayoutsID = "布局切换"
    static let allTopEntries: [String] = [
        topLayoutsID,
        Shortcut.voice.id,
        "快捷键",
        WindowAvoidanceTool.id,
        "收起",
        "授权",
    ]
    var topLeftEntries: [String]?
    var topRightEntries: [String]?

    var effectiveTopLeft: [String] {
        get {
            let valid = Set(Self.allTopEntries)
            if let left = topLeftEntries { return left.filter { valid.contains($0) } }
            var list = [Self.topLayoutsID]
            if self[showsTool: Shortcut.voice.id] { list.append(Shortcut.voice.id) }
            if self[showsTool: "快捷键"] { list.append("快捷键") }
            return list
        }
        set { topLeftEntries = newValue }
    }

    var effectiveTopRight: [String] {
        get {
            let valid = Set(Self.allTopEntries)
            if let right = topRightEntries { return right.filter { valid.contains($0) } }
            var list = [String]()
            if showsAccessBadge { list.append("授权") }
            if effectiveWindowAvoidanceButton { list.append(WindowAvoidanceTool.id) }
            if self[showsTool: "收起"] { list.append("收起") }
            return list
        }
        set { topRightEntries = newValue }
    }

    func topEntries(on side: ChinItem.Side) -> [String] {
        side == .left ? effectiveTopLeft : effectiveTopRight
    }

    func topHas(_ id: String, on side: ChinItem.Side) -> Bool {
        topEntries(on: side).contains(id)
    }

    mutating func setTopEntry(_ id: String, on side: ChinItem.Side, enabled: Bool) {
        guard Self.allTopEntries.contains(id) else { return }
        if topLeftEntries == nil { topLeftEntries = effectiveTopLeft }
        if topRightEntries == nil { topRightEntries = effectiveTopRight }
        var left = topLeftEntries ?? []
        var right = topRightEntries ?? []
        if enabled {
            if side == .left {
                right.removeAll { $0 == id }
                if !left.contains(id) { left.append(id) }
            } else {
                left.removeAll { $0 == id }
                if !right.contains(id) { right.append(id) }
            }
        } else {
            if side == .left { left.removeAll { $0 == id } }
            else { right.removeAll { $0 == id } }
        }
        topLeftEntries = left
        topRightEntries = right
        let anywhere = left.contains(id) || right.contains(id)
        if id == "授权" {
            showsAccessBadge = anywhere
        } else if id == WindowAvoidanceTool.id {
            effectiveWindowAvoidanceButton = anywhere
        } else if id != Self.topLayoutsID {
            self[showsTool: id] = anywhere
        }
    }

    mutating func moveTopEntry(_ id: String, on side: ChinItem.Side, by delta: Int) {
        if topLeftEntries == nil { topLeftEntries = effectiveTopLeft }
        if topRightEntries == nil { topRightEntries = effectiveTopRight }
        var list = side == .left ? (topLeftEntries ?? []) : (topRightEntries ?? [])
        guard let idx = list.firstIndex(of: id), list.indices.contains(idx + delta) else { return }
        list.swapAt(idx, idx + delta)
        if side == .left { topLeftEntries = list } else { topRightEntries = list }
    }

    mutating func swapTopEntrySide(_ id: String, from side: ChinItem.Side) {
        setTopEntry(id, on: side == .left ? .right : .left, enabled: true)
    }

    func topEntryTitle(for id: String) -> String {
        switch id {
        case Self.topLayoutsID: return "布局快速切换"
        case Shortcut.voice.id: return voiceButtonTitle + "（语音）"
        case "快捷键": return "快捷键面板"
        case WindowAvoidanceTool.id: return WindowAvoidanceTool.id
        case "收起": return "收起键盘"
        case "授权": return "未授权提醒锁图标"
        default: return id
        }
    }

    /// Non-scrolling bottom bar capacity for phone-style Touch layout.
    static let maxChinTotal = 8
    static let defaultChinLeft: [String] = ["中/英", "表情"]
    static let defaultChinRight: [String] = ["切换全拼尺寸"]
    static let allChinTools: [(id: String, title: String, left: Bool)] = [
        ("中/英", "中/英（地球仪）", true),
        ("表情", "表情", true),
        (Shortcut.voice.id, "按住说（语音）", false),
        ("切换全拼尺寸", "小/大尺寸切换", false),
        (WindowAvoidanceTool.id, WindowAvoidanceTool.id, false),
        ("快捷键", "快捷键", false),
        ("收起", "收起键盘", false),
        ("复制", "复制", false),
        ("粘贴", "粘贴", false),
        ("撤销", "撤销", false),
        ("重做", "重做", false),
        ("剪切", "剪切", false),
        ("全选", "全选", false),
        ("选择", "选择", false),
        ("关闭标签", "关闭标签", false),
        ("模式", "模式（切换输入源）", true),
    ]
    var chinTools: [String]?
    var chinItems: [ChinItem]?
    var chinLeft: [String]?
    var chinRight: [String]?

    var chinCatalogIDs: [String] {
        var ids = Self.allChinTools.map(\.id)
        for sc in shortcuts where order.contains(sc.id) && !ids.contains(sc.id) {
            ids.append(sc.id)
        }
        return ids
    }

    var enabledLeftChinIDs: [String] {
        get {
            let valid = Set(chinCatalogIDs)
            if let left = chinLeft { return left.filter { valid.contains($0) } }
            if let items = chinItems { return items.filter { $0.enabled && $0.side == .left && valid.contains($0.id) }.map(\.id) }
            if let legacy = chinTools {
                return legacy.filter { id in valid.contains(id) && Self.allChinTools.first { $0.id == id }?.left == true }
            }
            return Self.defaultChinLeft
        }
        set { chinLeft = newValue }
    }

    var enabledRightChinIDs: [String] {
        get {
            let valid = Set(chinCatalogIDs)
            if let right = chinRight { return right.filter { valid.contains($0) } }
            if let items = chinItems { return items.filter { $0.enabled && $0.side == .right && valid.contains($0.id) }.map(\.id) }
            if let legacy = chinTools {
                return legacy.filter { id in valid.contains(id) && Self.allChinTools.first { $0.id == id }?.left == false }
            }
            return Self.defaultChinRight
        }
        set { chinRight = newValue }
    }

    var chinTotalCount: Int {
        enabledLeftChinIDs.count + enabledRightChinIDs.count
    }

    func chinIDs(on side: ChinItem.Side) -> [String] {
        side == .left ? enabledLeftChinIDs : enabledRightChinIDs
    }

    func chinHas(_ id: String, on side: ChinItem.Side) -> Bool {
        chinIDs(on: side).contains(id)
    }

    func canAddChinTool(_ id: String, on side: ChinItem.Side) -> Bool {
        chinHas(id, on: side) || chinTotalCount < Self.maxChinTotal
    }

    mutating func setChinTool(_ id: String, on side: ChinItem.Side, enabled: Bool) {
        if chinLeft == nil { chinLeft = enabledLeftChinIDs }
        if chinRight == nil { chinRight = enabledRightChinIDs }
        var list = side == .left ? (chinLeft ?? []) : (chinRight ?? [])
        if enabled {
            guard !list.contains(id), canAddChinTool(id, on: side) else { return }
            list.append(id)
        } else {
            list.removeAll { $0 == id }
        }
        if side == .left { chinLeft = list } else { chinRight = list }
    }

    mutating func moveChinTool(_ id: String, on side: ChinItem.Side, by delta: Int) {
        if chinLeft == nil { chinLeft = enabledLeftChinIDs }
        if chinRight == nil { chinRight = enabledRightChinIDs }
        var list = side == .left ? (chinLeft ?? []) : (chinRight ?? [])
        guard let idx = list.firstIndex(of: id), list.indices.contains(idx + delta) else { return }
        list.swapAt(idx, idx + delta)
        if side == .left { chinLeft = list } else { chinRight = list }
    }

    func chinTitle(for id: String) -> String {
        if id == Shortcut.voice.id { return voiceButtonTitle + "（语音）" }
        if let meta = Self.allChinTools.first(where: { $0.id == id }) { return meta.title }
        if let sc = shortcuts.first(where: { $0.id == id }) { return sc.name + "   " + sc.description }
        return id
    }

    func showsPinnedLayout(_ layout: Board) -> Bool {
        if let pinned = pinnedLayouts {
            return pinned.contains(layout)
        }
        return layout == qwerty || (layout == .nine && self[showsTool: Board.nine.rawValue])
    }

    mutating func setPinnedLayout(_ layout: Board, shown: Bool) {
        var current = pinnedLayouts ?? Board.mainLayouts.filter { showsPinnedLayout($0) }
        current = current.filter { Board.mainLayouts.contains($0) }
        if shown {
            if !current.contains(layout) {
                current.append(layout)
                current.sort {
                    (Board.mainLayouts.firstIndex(of: $0) ?? 0) < (Board.mainLayouts.firstIndex(of: $1) ?? 0)
                }
            }
        } else {
            current.removeAll { $0 == layout }
        }
        pinnedLayouts = current
        if layout == .nine { self[showsTool: Board.nine.rawValue] = shown }
    }

    func toolbarLayouts(compact: Bool) -> [Board] {
        if let pinned = pinnedLayouts {
            let valid = pinned.filter { Board.mainLayouts.contains($0) }
            if valid.isEmpty { return [] }
            if !compact || valid.count <= 2 { return valid }
            if let idx = valid.firstIndex(of: board) {
                let next = valid[(idx + 1) % valid.count]
                return [valid[idx], next]
            }
            return Array(valid.prefix(2))
        }
        guard self[showsTool: Board.nine.rawValue] else { return board == qwerty ? [] : [qwerty] }
        if compact && board == .touch { return [.touch, .nine] }
        return compact ? [board == .nine ? qwerty : .nine] : [qwerty, .nine]
    }

    mutating func migrateToolbar() {
        order.removeAll { $0 == "键盘" }
        hidden.remove("键盘")
        hidden.remove(Board.nine.rawValue)
    }

    mutating func selectLayout(_ layout: Board, splitInput: Board? = nil) {
        if layout == .digits || layout == .symbols {
            selectPage(layout)
            return
        }
        board = layout
        if layout == .split, let splitInput { selectPage(splitInput) }
    }

    mutating func addStarterKeys() {
        guard addedStarters != true else { return }
        let existing = Set(shortcuts.map(\.description))
        shortcuts += Shortcut.starters.filter { !existing.contains($0.description) }
        addedStarters = true
    }

    mutating func saveShortcut(_ item: Shortcut) {
        if item.isVoice { voice = item }
        else if let i = shortcuts.firstIndex(where: { $0.id == item.id }) { shortcuts[i] = item }
        else {
            shortcuts.insert(item, at: 0)
            order.insert(item.id, at: 0)
        }
    }

    mutating func removeShortcut(_ id: String) {
        order.removeAll { $0 == id }
        hidden.remove(id)
        shortcuts.removeAll { $0.id == id }
        chinLeft?.removeAll { $0 == id }
        chinRight?.removeAll { $0 == id }
        chinItems?.removeAll { $0.id == id }
        chinTools?.removeAll { $0 == id }
    }
    // Split is a layout. Its keys change pages without changing the layout picker.
    private var splitInput: Board?
    private var splitPage: Board?
    var split: Bool { board == .split }
    var activeLetters: Board { split ? (splitInput == .nine ? .nine : .touch) : letters }
    var activeBoard: Board { split ? (splitPage ?? activeLetters) : board }

    mutating func selectPage(_ page: Board) {
        guard split else { board = page; return }
        switch page {
        case .touch, .nine:
            splitInput = page
            splitPage = nil
        case .digits, .symbols:
            splitPage = page
        case .full, .split:
            board = page
        }
    }

    var letters = Board.full
    // Optional so existing Typing.v2 preferences decode without a migration.
    private var lastQwerty: Board?
    var qwerty: Board { (letters == .touch || (letters == .nine && lastQwerty == .touch)) ? .touch : .full }
    var board = Board.full {
        didSet {
            splitPage = nil
            if board == .nine && (letters == .touch || letters == .full) { lastQwerty = letters }
            if board == .touch || board == .full || board == .nine { letters = board }
        }
    }
    var traditional = false, punctuation = true, glide = true, autoSpace = true
    var builtinPinyin: Bool?
    var usesBuiltinPinyin: Bool { builtinPinyin == true }
    var numberRow = false, spaceCursor = true, alternate = true
    var delay = 0.38
    var fuzzy = Set<String>()
    var sounds = kEldenKeyboardDefaults.object(forKey: "KeySounds") as? Bool ?? true
    var haptics = kEldenKeyboardDefaults.object(forKey: "KeyHaptics") as? Bool ?? true
    var auto = kEldenKeyboardDefaults.object(forKey: "AutoShowOnFocus") as? Bool ?? true
    var fullStyle: FullKeyboardStyle?
    var touchStyle: TouchLayoutStyle?
    var symbolStyle: SymbolPanelStyle?
    var selectionStyle: SelectionPadStyle?
    var showAccessBadge: Bool?
    var windowAvoidance: WindowAvoidanceMode?
    var windowAvoidanceButton: Bool?
    var expandWindowOnHide: Bool?
    var effectiveFullStyle: FullKeyboardStyle {
        get { fullStyle ?? .standard }
        set { fullStyle = newValue }
    }
    var effectiveTouchStyle: TouchLayoutStyle {
        get { touchStyle ?? .classic }
        set { touchStyle = newValue }
    }
    var effectiveSymbolStyle: SymbolPanelStyle {
        get { symbolStyle ?? .classic }
        set { symbolStyle = newValue }
    }
    var effectiveSelectionStyle: SelectionPadStyle {
        get { selectionStyle ?? .classic }
        set { selectionStyle = newValue }
    }
    var showsAccessBadge: Bool {
        get { showAccessBadge == true }
        set { showAccessBadge = newValue }
    }
    var effectiveWindowAvoidance: WindowAvoidanceMode {
        get { windowAvoidance ?? .off }
        set { windowAvoidance = newValue }
    }
    var effectiveWindowAvoidanceButton: Bool {
        get { windowAvoidanceButton ?? (effectiveWindowAvoidance != .off) }
        set { windowAvoidanceButton = newValue }
    }
    var effectiveExpandWindowOnHide: Bool {
        get { expandWindowOnHide ?? true }
        set { expandWindowOnHide = newValue }
    }
    // Keep number/symbol pages distinct for each originating keyboard.
    var geometryBase: String { (split ? "split." : "single.") + activeLetters.rawValue }
    var geometryLayout: String {
        let page = activeBoard == .digits || activeBoard == .symbols ? "." + activeBoard.rawValue : ""
        return geometryBase + page
    }

    // New number/symbol pages inherit the sizing constraints of their source.
    var usesNineSize: Bool {
        activeBoard == .nine || ((activeBoard == .digits || activeBoard == .symbols) && activeLetters == .nine)
    }
    var usesTouchSize: Bool {
        !split && effectiveTouchStyle == .phone
            && (activeBoard == .touch || ((activeBoard == .digits || activeBoard == .symbols) && activeLetters == .touch))
    }
    var supportsGlide: Bool { activeBoard == .full || activeBoard == .touch }
}

@MainActor final class KeyboardState: ObservableObject {
    private static func loadPreferences() -> Preferences {
        var p = savedPreferences()
        p.migrateToolbar()
        p.addStarterKeys()
        return p
    }
    private static func savedPreferences() -> Preferences {
        let defaults = kEldenKeyboardDefaults
        if let data = defaults.data(forKey: "Typing.v2"),
           let prefs = try? JSONDecoder().decode(Preferences.self, from: data) { return prefs }
        guard let data = defaults.data(forKey: "Typing.v1"),
              var old = try? JSONDecoder().decode(Preferences.self, from: data) else { return Preferences() }
        // Move only the unchanged default toolbar. Preserve a user's pinned actions.
        if old.order == Preferences.legacyTools && old.hidden == Preferences.oldHidden {
            old.hidden = Preferences().hidden
        }
        return old
    }
    // A preview has its own output and does not persist layout changes.
    @Published var previewText: String?
    @Published var shortcutNotice: String?
    @Published var packSnapshot: KeyboardPackSnapshot = KeyboardPackRegistry.loadSnapshot()
    private var lastAppliedLayoutSlotId: String? = nil
    @Published var activeCustomLayoutId: String? = nil {
        didSet {
            if oldValue != activeCustomLayoutId {
                customLayoutChanged?()
            }
        }
    }
    var themeChanged: ((LoadedTheme) -> Void)?
    var geometryChanged: (() -> Void)?
    var geometryLayout: String {
        if secure { return prefs.split ? "split.secure" : "single." + Board.full.rawValue }
        if let id = activeCustomLayoutId, !prefs.split { return "custom." + id }
        return prefs.geometryLayout
    }
    var customLayoutChanged: (() -> Void)?
    var contentPacksChanged: ((KeyboardPackSnapshot) -> Void)?
    private var lastAppliedLexiconId: String = KeyboardLexiconPackSpec.defaultId
    private var lastAppliedSymbolsId: String = KeyboardSymbolsPackSpec.defaultId
    var activeTheme: LoadedTheme { packSnapshot.activeTheme }
    var activeCustomLayout: KeyboardLayoutSpec? {
        guard !secure, let cid = activeCustomLayoutId else { return nil }
        return packSnapshot.customGridLayouts().first(where: { $0.id == cid })?.spec
    }
    // A single value follows the keyboard across layouts, including panel rebuilds.
    @Published var transparency = KeyboardTransparency.clamp(
        UserDefaults.standard.object(forKey: KeyboardTransparency.key) as? Double
            ?? kEldenKeyboardDefaults.object(forKey: KeyboardTransparency.key) as? Double
            ?? 0
    ) {
        didSet {
            if previewText == nil {
                UserDefaults.standard.set(transparency, forKey: KeyboardTransparency.key)
                kEldenKeyboardDefaults.set(transparency, forKey: KeyboardTransparency.key)
            }
            refreshOpacity?(transparency)
        }
    }
    var refreshOpacity: ((Double) -> Void)?
    @Published var settingsTab = 0
    @Published var editing: Shortcut?
    let shortcutPress = ShortcutPress()
    var shortcutDown: ((Shortcut, ShortcutPress.Owner?) -> Void)?
    var showPad: ((Bool) -> Void)?
    @Published var spellings = [String]()
    @Published var spelling: String?
    var filterSpelling: ((String?) -> Void)?
    enum Strip { case normal, more }
    @Published var strip = Strip.normal
    @Published var manuallyShown = false
    private(set) var symbolsFromDigits = false
    @Published var prefs = KeyboardState.loadPreferences() {
        didSet {
            // Capture both layout-menu and key transitions before rebuilding the canvas.
            if prefs.activeBoard != oldValue.activeBoard {
                symbolsFromDigits = oldValue.activeBoard == .digits && prefs.activeBoard == .symbols
            }
            defer { changed?(oldValue) }
            guard previewText == nil else { return }
            let defaults = kEldenKeyboardDefaults
            defaults.set(try? JSONEncoder().encode(prefs), forKey: "Typing.v2")
            defaults.set(prefs.auto, forKey: "AutoShowOnFocus")
            defaults.set(prefs.sounds, forKey: "KeySounds")
            defaults.set(prefs.haptics, forKey: "KeyHaptics")
        }
    }
    @Published var raw = ""
    private(set) var nineKeyOwner: pid_t?
    @Published private(set) var restartDigits = false
    @Published var choices = [Suggestion]()
    @Published var page = 0
    @Published var panel = "" {
        didSet { if oldValue != panel { showPad?(panel == "快捷键") } }
    }
    @Published var secure = false
    @Published var needsAccess = false
    @Published var touchCompact = false
    @Published var windowFitted = false
    @Published var commitHint: String?
    @Published var fn = false
    @Published var size = ""
    @Published var loading = true
    @Published var restarting = false
    var keys = [String: CGKeyCode]()
    var changed: ((Preferences) -> Void)?
    var action: ((String) -> Void)?
    var pick: ((Int) -> Void)?
    @Published var sourceMode = TypingMode.system
    @Published var sourceName = "系统"
    var mode: TypingMode {
        if secure { return .system }
        if board == .nine || (previewText != nil && board == .full) { return .pinyin }
        if sourceMode == .pinyin && !prefs.usesBuiltinPinyin && !packSnapshot.hasCustomImeProvider { return .system }
        return sourceMode
    }
    var usesNineSize: Bool { !secure && prefs.usesNineSize }
    var usesTouchSize: Bool { !secure && prefs.usesTouchSize }
    var showsNumberPad: Bool { board == .digits && prefs.activeLetters == .nine && panel.isEmpty }
    var showsLayoutSwitch: Bool {
        !secure && strip == .normal && raw.isEmpty && panel.isEmpty
    }
    var canGlide: Bool { mode != .system && prefs.supportsGlide }
    var badge: String {
        if board == .nine || (previewText != nil && board == .full) { return prefs.traditional ? "繁" : "中" }
        switch sourceMode {
        case .english: return "EN"
        case .pinyin: return prefs.traditional ? "繁" : "中"
        case .system: return String(sourceName.prefix(3))
        }
    }
    var board: Board { secure ? .full : prefs.activeBoard }
    // The single-window T9 preview needs its own output area and exit button.
    var layouts: [Board] {
        packSnapshot.enabledBoards(includeSplit: previewText == nil)
    }

    func reloadPacks() {
        let snap = KeyboardPackRegistry.loadSnapshot()
        packSnapshot = snap
        if let cid = activeCustomLayoutId,
           !snap.customGridLayouts().contains(where: { $0.id == cid }) {
            activeCustomLayoutId = nil
        }
        let allowedBoards = snap.enabledBoards(includeSplit: previewText == nil)
        if !allowedBoards.contains(prefs.board), let fallback = allowedBoards.first {
            prefs.board = fallback
        }
        if let layoutSlotId = snap.activeLayoutId, layoutSlotId != lastAppliedLayoutSlotId {
            lastAppliedLayoutSlotId = layoutSlotId
            if let layout = snap.layouts.first(where: { $0.id == layoutSlotId }) {
                if layout.spec.isCustomGrid {
                    activeCustomLayoutId = layout.id
                    if prefs.board != .full { prefs.selectLayout(.full) }
                } else if let firstRaw = layout.spec.mappedBoards?.first,
                          let targetBoard = Board(rawValue: firstRaw) {
                    activeCustomLayoutId = nil
                    prefs.board = targetBoard
                }
            }
        } else if snap.activeLayoutId == nil {
            lastAppliedLayoutSlotId = nil
        }
        let lexChanged = snap.activeLexiconId != lastAppliedLexiconId
        let symChanged = snap.activeSymbolsId != lastAppliedSymbolsId
        lastAppliedLexiconId = snap.activeLexiconId
        lastAppliedSymbolsId = snap.activeSymbolsId
        if lexChanged || symChanged {
            contentPacksChanged?(snap)
        }
        themeChanged?(snap.activeTheme)
    }

    var packShortcuts: [Shortcut] {
        guard !packSnapshot.safeMode,
              let items = packSnapshot.activeShortcutsPack?.spec.shortcuts,
              !items.isEmpty else {
            return []
        }
        return items.enumerated().map { idx, item in
            Shortcut(
                id: "pack:\(packSnapshot.activeShortcutsId):\(idx)",
                name: item.name,
                key: item.key,
                command: item.command ?? false,
                shift: item.shift ?? false,
                option: item.option ?? false,
                control: item.control ?? false,
                hold: item.hold
            )
        }
    }

    func selectTheme(_ themeId: String) {
        if previewText == nil {
            KeyboardPackRegistry.saveActiveTheme(themeId, postNotification: true)
        }
        let snap = KeyboardPackRegistry.loadSnapshot()
        let updated = KeyboardPackSnapshot(
            themes: snap.themes,
            layouts: snap.layouts,
            activeThemeId: snap.themes.contains(where: { $0.id == themeId }) ? themeId : KeyboardThemeSpec.defaultGlassId,
            enabledLayoutIds: snap.enabledLayoutIds,
            safeMode: snap.safeMode,
            activeLayoutId: snap.activeLayoutId,
            lexiconPacks: snap.lexiconPacks,
            symbolPacks: snap.symbolPacks,
            shortcutPacks: snap.shortcutPacks,
            activeLexiconId: snap.activeLexiconId,
            activeSymbolsId: snap.activeSymbolsId,
            activeShortcutsId: snap.activeShortcutsId,
            activeImeProviderId: snap.activeImeProviderId,
            activeVoiceProviderId: snap.activeVoiceProviderId
        )
        packSnapshot = updated
        themeChanged?(updated.activeTheme)
    }

    @discardableResult
    func setLayoutPackEnabled(_ layoutId: String, enabled: Bool) -> Bool {
        var ids = packSnapshot.enabledLayoutIds
        if enabled {
            if !ids.contains(layoutId) { ids.append(layoutId) }
        } else {
            guard ids.count > 1 || !ids.contains(layoutId) else { return false }
            ids.removeAll { $0 == layoutId }
        }
        let finalIds: [String]
        if previewText == nil {
            finalIds = KeyboardPackRegistry.saveEnabledLayouts(ids, postNotification: false)
        } else {
            finalIds = ids.isEmpty ? [KeyboardLayoutSpec.defaultFullId] : ids
        }
        let updated = KeyboardPackSnapshot(
            themes: packSnapshot.themes,
            layouts: packSnapshot.layouts,
            activeThemeId: packSnapshot.activeThemeId,
            enabledLayoutIds: finalIds,
            safeMode: packSnapshot.safeMode,
            activeLayoutId: packSnapshot.activeLayoutId,
            lexiconPacks: packSnapshot.lexiconPacks,
            symbolPacks: packSnapshot.symbolPacks,
            shortcutPacks: packSnapshot.shortcutPacks,
            activeLexiconId: packSnapshot.activeLexiconId,
            activeSymbolsId: packSnapshot.activeSymbolsId,
            activeShortcutsId: packSnapshot.activeShortcutsId,
            activeImeProviderId: packSnapshot.activeImeProviderId,
            activeVoiceProviderId: packSnapshot.activeVoiceProviderId
        )
        packSnapshot = updated
        if let cid = activeCustomLayoutId,
           !updated.customGridLayouts().contains(where: { $0.id == cid }) {
            activeCustomLayoutId = nil
        }
        let allowedBoards = updated.enabledBoards(includeSplit: previewText == nil)
        if !allowedBoards.contains(prefs.board), let fallback = allowedBoards.first {
            prefs.board = fallback
        }
        return true
    }

    func resetPacksToDefault() {
        if previewText == nil {
            KeyboardPackRegistry.resetKeyboardPacksToDefault(postNotification: false)
        }
        activeCustomLayoutId = nil
        reloadPacks()
    }
    @Published private(set) var pageSize = 5
    func updatePageSize(for width: CGFloat) {
        let count = width < 420 ? 2 : width < 610 ? 3 : width < 710 ? 4 : 5
        if count != pageSize {
            page = page * pageSize / count
            pageSize = count
        }
    }
    // A key-up can arrive before the asynchronous focus probe sees the new app.
    func appendDigit(_ digit: Int, owner: pid_t?, lexicon: Lexicon?) {
        guard board == .nine, (2...9).contains(digit) else { return }
        if owner != nineKeyOwner || restartDigits { clear() }
        guard raw.count < 30 else { return }
        nineKeyOwner = owner
        raw += String(digit)
        refreshDigits(lexicon: lexicon)
    }

    func refreshDigits(lexicon: Lexicon?, spelling: String? = nil) {
        page = 0
        commitHint = nil
        self.spelling = spelling
        spellings = lexicon?.spellings(for: raw) ?? []
        choices = lexicon?.lookupDigits(raw, spelling: spelling, traditional: prefs.traditional) ?? []
        restartDigits = !raw.isEmpty && choices.isEmpty && spellings.isEmpty
            && lexicon?.canContinueDigits(raw) == false
        if raw.isEmpty { nineKeyOwner = nil }
    }

    func focusChanged(to pid: pid_t, attaching: Bool) {
        if attaching && board == .nine && nineKeyOwner == pid { return }
        clear()
    }

    func clear() {
        nineKeyOwner = nil
        if restartDigits { restartDigits = false }
        if commitHint != nil { commitHint = nil }
        if !spellings.isEmpty { spellings = [] }
        if spelling != nil { spelling = nil }
        if !raw.isEmpty { raw = "" }
        if !choices.isEmpty { choices = [] }
        if page != 0 { page = 0 }
    }
}

// Both presentations share one pinned menu. The two split choices still use
// the same default layout and remember their own input mode.
struct LayoutMenu: View {
    @ObservedObject var model: KeyboardState

    private func option(_ title: String, _ board: Board, input: Board? = nil) -> some View {
        let selected = model.activeCustomLayoutId == nil && (board == .split
            ? model.prefs.split && input == model.prefs.activeBoard
            : model.prefs.activeBoard == board && (!model.prefs.split || board == .digits || board == .symbols))
        return Button {
            model.activeCustomLayoutId = nil
            model.prefs.selectLayout(board, splitInput: input)
        } label: {
            if selected { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
    }

    var body: some View {
        Menu("布局") {
            ForEach(model.layouts, id: \.self) { board in
                if board == .split {
                    option("分体全拼", .split, input: .touch)
                    option("分体九键", .split, input: .nine)
                } else {
                    option(board.rawValue, board)
                }
            }
            let customLayouts = model.packSnapshot.customGridLayouts()
            if !customLayouts.isEmpty {
                Divider()
                ForEach(customLayouts) { layout in
                    Button {
                        model.activeCustomLayoutId = layout.id
                        model.prefs.selectLayout(.full)
                    } label: {
                        if model.activeCustomLayoutId == layout.id {
                            Label(layout.spec.name, systemImage: "checkmark")
                        } else {
                            Text(layout.spec.name)
                        }
                    }
                }
            }
        }
        .menuStyle(.borderlessButton)
        .font(.system(size: 14, weight: .medium))
        .frame(width: 60, height: 34)
        .contentShape(Rectangle())
        .help("切换键盘布局")
    }
}

struct TopStrip: View {
    @ObservedObject var model: KeyboardState
    @Environment(\.accessibilityReduceMotion) var reduce
    @Environment(\.colorScheme) private var colorScheme
    // The nine-key panel has its own neutral background inside the glass.
    // Its toolbar must follow that background rather than the window behind it.
    private var ink: Color {
        guard model.usesNineSize else { return .primary }
        return Color(white: colorScheme == .dark ? 0.95 : 0.10)
    }
    private var toolBackground: Color { model.usesNineSize ? .clear : .primary.opacity(0.055) }
    let icons = [
        "键盘": "keyboard", "表情": "face.smiling", "选择": "selection.pin.in.out", "复制": "doc.on.doc",
        "粘贴": "doc.on.clipboard", "全选": "text.badge.checkmark", "撤销": "arrow.uturn.backward",
        "重做": "arrow.uturn.forward", "关闭标签": "xmark.rectangle", "剪切": "scissors", "滑行": "scribble", "设置": "gearshape",
        "收起": "keyboard.chevron.compact.down", "授权": "lock.open", "取消": "xmark.circle", "声音": "speaker.wave.2",
        "振动": "waveform", WindowAvoidanceTool.id: WindowAvoidanceTool.symbol,
    ]
    @ViewBuilder func tool(_ id: String) -> some View {
        let p = model.prefs
        let title = (id == "模式"
                ? model.badge
                : id == "尺寸" ? model.size : id == "简繁" ? (p.traditional ? "繁" : "简") : id)
        let active =
            model.panel == id || (id == "Fn" && model.fn) || (id == "滑行" && p.glide && model.canGlide)
            || (id == "声音" && p.sounds) || (id == "振动" && p.haptics)
            || (id == WindowAvoidanceTool.id && model.windowFitted)
        if let item = p.shortcuts.first(where: { $0.id == id }) {
            ShortcutButton(model: model, shortcut: item) {
                Text(item.name).font(.system(size: 14, weight: .medium)).padding(.horizontal, 5)
                    .frame(minWidth: 36, minHeight: 32)
            }
        } else {
            Button {
                model.action?(id)
            } label: {
                Group {
                    if let symbol = icons[id] {
                        Image(systemName: symbol).font(.system(size: 16, weight: .medium))
                    } else {
                        Text(title).font(.system(size: 14, weight: .medium)).lineLimit(1).padding(.horizontal, 5)
                    }
                }
                .frame(minWidth: 36, minHeight: 32)
                .foregroundStyle(active || id == "授权" ? Color.accentColor : ink)
                .background(active ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
            }.help(
                id == "模式" ? "切换系统输入源 · " + model.sourceName
                    : id == WindowAvoidanceTool.id ? (model.windowFitted ? "恢复前台窗口" : "将前台窗口适配到键盘上方")
                    : id
            ).accessibilityLabel(title)
                .disabled(
                    (id == "滑行" && !model.canGlide) || (id == "简繁" && model.mode != .pinyin)
                        || (id == "Fn" && model.board != .full))
        }
    }

    private func layoutSwitch(_ layouts: [Board]) -> some View {
        let visible = layouts.filter { model.previewText == nil || $0 != .split }
        let customGrids = model.packSnapshot.customGridLayouts()
        return HStack(spacing: 2) {
            ForEach(visible, id: \.self) { layout in
                let selected = model.activeCustomLayoutId == nil && (
                    (layout == .split && model.prefs.split)
                    || (!model.prefs.split && (
                        model.board == layout
                        || (layout == .nine && model.showsNumberPad)
                        || ((model.board == .digits || model.board == .symbols) && model.prefs.activeLetters == layout)
                    ))
                )
                Button {
                    model.activeCustomLayoutId = nil
                    if layout == .split {
                        model.prefs.selectLayout(.split)
                    } else if model.board != layout || model.prefs.split {
                        model.action?(layout.rawValue)
                    } else if layout == .touch && model.prefs.effectiveTouchStyle == .phone {
                        model.action?("切换全拼尺寸")
                    }
                } label: {
                    Text(layout.shortTitle)
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                        .lineLimit(1)
                        .padding(.horizontal, 9)
                        .frame(minWidth: 46, minHeight: 30)
                        .foregroundStyle(selected ? Color.accentColor : ink)
                        .background(selected ? Color.accentColor.opacity(0.16) : .clear,
                                    in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }.help(layout == .touch && model.board == .touch && model.prefs.effectiveTouchStyle == .phone
                       ? "再次点击切换手机小尺寸 / 标准尺寸" : layout.rawValue)
                    .accessibilityAddTraits(selected ? .isSelected : [])
            }
            if !customGrids.isEmpty && !model.prefs.split {
                Menu {
                    ForEach(customGrids) { item in
                        Button {
                            model.activeCustomLayoutId = item.id
                        } label: {
                            if model.activeCustomLayoutId == item.id {
                                Label(item.spec.name, systemImage: "checkmark")
                            } else {
                                Text(item.spec.name)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 28, height: 30)
                        .foregroundStyle(model.activeCustomLayoutId != nil ? Color.accentColor : ink)
                        .background(model.activeCustomLayoutId != nil ? Color.accentColor.opacity(0.16) : .clear,
                                    in: RoundedRectangle(cornerRadius: 8))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .help("扩展自定义布局")
            }
        }.padding(2).background(toolBackground, in: RoundedRectangle(cornerRadius: 10))
            .fixedSize()
    }

    @ViewBuilder private func topEntry(_ id: String) -> some View {
        switch id {
        case Preferences.topLayoutsID:
            let layouts = model.prefs.toolbarLayouts(compact: model.pageSize == 2 && model.previewText == nil)
            if !layouts.isEmpty || !model.packSnapshot.customGridLayouts().isEmpty { layoutSwitch(layouts) }
        case Shortcut.voice.id:
            ShortcutButton(model: model, shortcut: model.prefs.voiceShortcut) {
                HStack(spacing: 3) {
                    if !model.usesNineSize { Image(systemName: "mic.fill") }
                    Text(model.prefs.voiceButtonTitle)
                }.font(.system(size: 13, weight: .medium))
                    .frame(width: 62, height: 32)
                    .background(toolBackground, in: RoundedRectangle(cornerRadius: 9))
            }
        case "快捷键":
            Button { model.action?("快捷键") } label: {
                Text("快捷键").font(.system(size: 13, weight: .medium))
                    .frame(width: 50, height: 32)
                    .background(toolBackground, in: RoundedRectangle(cornerRadius: 9))
                    .contentShape(Rectangle())
            }.help("打开组合快捷键")
        case "授权":
            if model.needsAccess { tool("授权") }
        case WindowAvoidanceTool.id:
            if model.previewText == nil { tool(WindowAvoidanceTool.id) }
        case "收起":
            if model.previewText == nil { tool("收起") }
        default:
            EmptyView()
        }
    }

    @ViewBuilder private func moreEntry(_ id: String) -> some View {
        switch id {
        case "设置":
            morePill("设置", symbol: "gearshape", active: false) { model.action?("设置") }
        case "快捷栏设置":
            morePill("快捷栏", symbol: "slider.horizontal.3", active: false) { model.action?("快捷栏设置") }
        case "声音":
            morePill("声音", symbol: "speaker.wave.2", active: model.prefs.sounds) { model.action?("声音") }
        case "振动":
            morePill("振动", symbol: "waveform", active: model.prefs.haptics) { model.action?("振动") }
        case "自动弹":
            morePill("自动弹", symbol: "sparkles", active: model.prefs.auto) { model.action?("自动弹") }
        case "切换避让":
            morePill("避让:" + model.prefs.effectiveWindowAvoidance.rawValue,
                     symbol: WindowAvoidanceTool.symbol,
                     active: model.prefs.effectiveWindowAvoidance != .off) { model.action?("切换避让") }
        case "原生中文":
            morePill("原生中", symbol: "character.textbox", active: !model.prefs.usesBuiltinPinyin) {
                model.action?("原生中文")
            }
        case "数字行":
            if model.board == .touch {
                morePill("数字行", symbol: "number", active: model.prefs.numberRow) { model.action?("数字行") }
            }
        case "切换全键盘风格":
            if model.board == .full {
                morePill(model.prefs.effectiveFullStyle == .centered ? "居中" : "标准",
                         symbol: "keyboard",
                         active: false) { model.action?("切换全键盘风格") }
            }
        case "Fn":
            if model.board == .full {
                morePill("Fn", symbol: "fn", active: model.fn) { model.action?("Fn") }
            }
        case "尺寸":
            morePill("尺寸:" + model.size, symbol: "arrow.up.left.and.arrow.down.right", active: false) {
                model.action?("尺寸")
            }
        default:
            EmptyView()
        }
    }

    private func morePill(_ title: String, symbol: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                Text(title).font(.system(size: 12.5, weight: active ? .semibold : .medium)).lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .foregroundStyle(active ? Color.accentColor : ink)
            .background(active ? Color.accentColor.opacity(0.15) : toolBackground,
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
    }
    var body: some View {
        HStack(spacing: 4) {
            if !model.secure && model.panel != "快捷键" && model.previewText == nil && !(model.usesNineSize && !model.raw.isEmpty) {
                Button {
                    model.strip = model.strip == .normal ? .more : .normal
                } label: {
                    Image(systemName: model.strip == .normal ? "ellipsis" : "chevron.backward")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 36, height: 34).contentShape(Rectangle())
                }.help(model.strip == .normal ? "更多" : "返回")
                Divider().frame(height: 18)
            }
            if model.showsLayoutSwitch {
                if model.prefs.effectiveCustomTopBar {
                    ForEach(model.prefs.effectiveTopLeft, id: \.self) { id in
                        topEntry(id)
                    }
                } else {
                    LayoutMenu(model: model)
                    if model.prefs[showsTool: Shortcut.voice.id] {
                        ShortcutButton(model: model, shortcut: model.prefs.voiceShortcut) {
                            HStack(spacing: 3) {
                                if !model.usesNineSize { Image(systemName: "mic.fill") }
                                Text(model.prefs.voiceButtonTitle)
                            }.font(.system(size: 13, weight: .medium))
                                .frame(width: 62, height: 32)
                                .background(toolBackground, in: RoundedRectangle(cornerRadius: 9))
                        }
                    }
                    Button { model.action?("快捷键") } label: {
                        Text("快捷键").font(.system(size: 13, weight: .medium))
                            .frame(width: 50, height: 32)
                            .background(toolBackground, in: RoundedRectangle(cornerRadius: 9))
                            .contentShape(Rectangle())
                    }.help("打开组合快捷键")
                }
            }
            if model.secure {
                Image(systemName: "lock.fill").foregroundStyle(.secondary)
                Text("安全输入")
                Spacer()
                tool("尺寸")
            } else if model.panel == "快捷键" {
                Button { model.action?("返回") } label: {
                    Label("返回", systemImage: "chevron.backward").frame(minHeight: 34)
                }
                Spacer(minLength: 2)
                Text(model.shortcutNotice ?? "快捷键").font(.headline).lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 2)
                Button("添加") { model.action?("添加快捷键") }.frame(minWidth: 42, minHeight: 34)
                Button("配置") { model.action?("配置快捷键") }.frame(minWidth: 42, minHeight: 34)
            } else if model.strip == .more {
                if model.prefs.effectiveCustomTopBar {
                    morePill("设置", symbol: "gearshape", active: false) { model.action?("设置") }
                    Divider().frame(height: 18)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(model.prefs.effectiveMoreItems.filter(\.enabled)) { item in
                                moreEntry(item.id)
                            }
                        }.fixedSize()
                    }.frame(height: 34)
                } else {
                    Button { model.action?("设置") } label: {
                        Label("设置", systemImage: "gearshape").frame(height: 34).padding(.horizontal, 8)
                            .contentShape(Rectangle())
                    }
                    Divider().frame(height: 18)
                    tool("尺寸")
                    tool("声音")
                    tool("振动")
                    if !model.usesNineSize { tool("Fn") }
                    Spacer(minLength: 0)
                }
            } else if !model.raw.isEmpty {
                if let hint = model.commitHint {
                    Text(hint).font(.caption).lineLimit(2).frame(width: 80)
                } else if model.board == .nine {
                    Menu(model.spelling ?? model.spellings.first ?? "拼音") {
                        Button("全部读音") { model.filterSpelling?(nil) }
                        ForEach(model.spellings, id: \.self) { reading in
                            Button(reading) { model.filterSpelling?(reading) }
                        }
                        Divider()
                        Button("输入原始数字") { model.action?("原文") }
                    }.menuStyle(.borderlessButton).frame(width: 80, height: 34).help("按读音选字")
                } else {
                    Button(model.raw) { model.action?("原文") }.foregroundStyle(Color.accentColor)
                        .lineLimit(1).truncationMode(.head).frame(maxWidth: 120).help("输入原文")
                }
                Divider().frame(height: 20)
                if model.loading {
                    ProgressView().controlSize(.small)
                } else if model.choices.isEmpty {
                    Text(model.restartDigits ? "请重输或退格" : "继续拼写").foregroundStyle(.secondary)
                }
                ForEach(0..<model.pageSize, id: \.self) { n in
                    let i = model.page * model.pageSize + n
                    if model.choices.indices.contains(i) {
                        Button {
                            model.pick?(i)
                        } label: {
                            HStack(spacing: 3) {
                                if model.board != .nine {
                                    Text(String(n + 1)).font(.caption2).foregroundStyle(.secondary)
                                }
                                Text(model.choices[i].text).truncationMode(.middle).font(
                                    .system(size: 17, weight: n == 0 ? .semibold : .regular)
                                ).lineLimit(1).minimumScaleFactor(0.65)
                            }.padding(.horizontal, 5).frame(minWidth: 38, minHeight: 32)
                                .background(
                                    n == 0 ? Color.accentColor.opacity(0.14) : .clear,
                                    in: RoundedRectangle(cornerRadius: 9)
                                )
                                .contentShape(Rectangle())
                        }
                    }
                }
                Spacer(minLength: 0)
                Button {
                    model.page -= 1
                } label: {
                    Image(systemName: "chevron.left").frame(width: 30, height: 32)
                }.disabled(model.page == 0)
                Button {
                    model.page += 1
                } label: {
                    Image(systemName: "chevron.right").frame(width: 30, height: 32)
                }.disabled((model.page + 1) * model.pageSize >= model.choices.count)
                // The nine-key pad already has a dedicated cancel key.
                if model.board != .nine { tool("取消") }
            } else if model.showsLayoutSwitch, let notice = model.shortcutNotice {
                Text(notice).font(.system(size: 12)).foregroundStyle(.secondary)
                    .lineLimit(2).minimumScaleFactor(0.8).frame(maxWidth: .infinity)
            } else if model.previewText != nil {
                Spacer()
                Text(previewHint)
                    .foregroundStyle(model.usesNineSize ? ink : Color.secondary).lineLimit(1).minimumScaleFactor(0.8)
            } else {
                if !model.prefs.effectiveCustomTopBar && model.needsAccess { tool("授权") }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        let tools = model.prefs.effectiveCustomTopBar
                            ? model.prefs.visibleMiddleTools
                            : model.prefs.order.filter { model.prefs[showsTool: $0] }
                        ForEach(tools, id: \.self) { id in
                            tool(id)
                        }
                    }.fixedSize()
                }.frame(height: 34)
            }
            if model.previewText != nil {
                Divider().frame(height: 18)
                Button { model.action?("退出试打") } label: {
                    Text("退出").frame(width: 40, height: 32).contentShape(Rectangle())
                }.help("退出试打").accessibilityLabel("退出试打")
            } else if model.prefs.effectiveCustomTopBar && model.showsLayoutSwitch {
                let rightEntries = model.prefs.effectiveTopRight
                if !rightEntries.isEmpty {
                    Divider().frame(height: 18)
                    ForEach(rightEntries, id: \.self) { id in
                        topEntry(id)
                    }
                }
            } else {
                if !model.prefs.effectiveCustomTopBar && !model.secure && model.raw.isEmpty
                    && model.strip == .normal && model.panel != "快捷键"
                    && model.prefs.effectiveWindowAvoidanceButton
                {
                    Divider().frame(height: 18)
                    tool(WindowAvoidanceTool.id)
                }
                if !model.prefs.effectiveCustomTopBar || model.prefs[showsTool: "收起"] {
                    Divider().frame(height: 18)
                    tool("收起")
                }
            }
        }.buttonStyle(.plain).foregroundStyle(ink).padding(.horizontal, 6)
            .animation(reduce ? nil : .easeOut(duration: 0.13), value: model.raw.isEmpty)
            .animation(reduce ? nil : .easeOut(duration: 0.13), value: model.strip)
    }

    private var previewHint: String {
        if model.showsNumberPad { return model.pageSize == 2 ? "数字" : "数字键盘" }
        if model.board == .nine { return model.pageSize == 2 ? "试打" : "64426 → 你好" }
        if model.board == .full { return "nihao → 你好" }
        return "点「返回」回到键盘"
    }
}

struct KeyboardSettings: View {
    @ObservedObject var model: KeyboardState
    @State private var toolbarZone = ToolbarEditZone.topFixed
    @State private var topSide = ChinItem.Side.left
    @State private var chinSide = ChinItem.Side.left

    private func toolbarToggle(_ id: String, title: String? = nil) -> some View {
        Toggle(title ?? id, isOn: $model.prefs[showsTool: id]).toggleStyle(.checkbox)
    }

    private func boardSubtitle(_ board: Board) -> String {
        switch board {
        case .full: return "6 行 Mac 全键"
        case .touch: return "26 键全拼"
        case .nine: return "单手九键拼音"
        case .split: return "左右分体双翼"
        default: return board.rawValue
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.previewText == nil {
                Picker("设置", selection: $model.settingsTab) {
                    Text("键盘").tag(0)
                    Text("书写").tag(1)
                    Text("中文").tag(2)
                    Text("快捷栏").tag(3)
                    Text("快捷键").tag(4)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 440).padding(.top, 14).padding(.bottom, 10)
            } else {
                Text("试打配置 · 仅本次预览有效").padding()
            }
            if model.previewText == nil && model.settingsTab == 3 && model.prefs.effectiveCustomTopBar {
                VStack(spacing: 8) {
                    ToolbarVisualPreview(model: model, zone: $toolbarZone, topSide: $topSide, chinSide: $chinSide)
                    Picker("区域", selection: $toolbarZone) {
                        ForEach(ToolbarEditZone.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented)
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 8)
            }
            Form {
                switch model.settingsTab {
                case 0:
                    Section("键盘布局") {
                        let cards = Board.mainLayouts.filter { model.layouts.contains($0) }
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                            ForEach(cards, id: \.self) { layout in
                                let isSelected = model.activeCustomLayoutId == nil && (layout == .split
                                    ? model.prefs.split
                                    : (!model.prefs.split && (model.prefs.board == layout || model.prefs.letters == layout)))
                                BoardChoiceCard(
                                    board: layout,
                                    subtitle: boardSubtitle(layout),
                                    selected: isSelected,
                                    fullStyle: model.prefs.effectiveFullStyle,
                                    numberRow: model.prefs.numberRow
                                ) {
                                    model.activeCustomLayoutId = nil
                                    model.prefs.selectLayout(layout)
                                }
                            }
                        }
                        .padding(.vertical, 3)

                        let customGrids = model.packSnapshot.customGridLayouts()
                        if !customGrids.isEmpty && !model.prefs.split {
                            LabeledContent("扩展自定义网格") {
                                Picker("扩展自定义网格", selection: Binding(
                                    get: { model.activeCustomLayoutId ?? "" },
                                    set: { model.activeCustomLayoutId = $0.isEmpty ? nil : $0 }
                                )) {
                                    Text("使用内置布局").tag("")
                                    ForEach(customGrids) { item in
                                        Text(item.spec.name).tag(item.id)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: 220)
                            }
                        }

                        if model.prefs.split {
                            LabeledContent("分体输入模式") {
                                Picker("分体输入模式", selection: Binding(
                                    get: { model.prefs.activeLetters == .nine ? Board.nine : .touch },
                                    set: { model.prefs.selectLayout(.split, splitInput: $0) }
                                )) {
                                    Text("分体全拼").tag(Board.touch)
                                    Text("分体九键").tag(Board.nine)
                                }
                                .labelsHidden()
                                .pickerStyle(.segmented)
                                .frame(width: 210)
                            }
                        }
                        if !model.prefs.split && model.prefs.board == .full {
                            HStack(spacing: 10) {
                                FullStyleChoiceCard(
                                    style: .standard,
                                    subtitle: "原版 MacBook 6 行等宽排列（默认）",
                                    selected: model.prefs.effectiveFullStyle == .standard
                                ) {
                                    model.prefs.effectiveFullStyle = .standard
                                }
                                FullStyleChoiceCard(
                                    style: .centered,
                                    subtitle: "上下堆叠倒 T 方向键，空格居中不偏左",
                                    selected: model.prefs.effectiveFullStyle == .centered
                                ) {
                                    model.prefs.effectiveFullStyle = .centered
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        if !model.prefs.split && model.board == .touch {
                            Picker("触屏全拼风格", selection: $model.prefs.effectiveTouchStyle) {
                                ForEach(TouchLayoutStyle.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                            }
                            .pickerStyle(.segmented)
                            Toggle("触屏全拼顶部显示数字行（1–0）", isOn: $model.prefs.numberRow)
                        }
                        Picker("符号面板风格", selection: $model.prefs.effectiveSymbolStyle) {
                            ForEach(SymbolPanelStyle.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        Picker("选择面板风格", selection: $model.prefs.effectiveSelectionStyle) {
                            ForEach(SelectionPadStyle.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        LabeledContent("系统输入源") {
                            Button(model.sourceName) { model.action?("模式") }.help("切换系统输入源")
                        }
                        Toggle("聚焦输入框时自动显示", isOn: $model.prefs.auto)
                    }
                    Section("键盘透明度") {
                        TransparencyInlinePreview(model: model)
                        Toggle("关闭键盘透明度（实体不透明）", isOn: Binding(
                            get: { model.transparency == 0 },
                            set: { model.transparency = $0 ? 0 : 25 }
                        ))
                        Slider(value: $model.transparency, in: KeyboardTransparency.range, step: 1) {
                            if model.transparency == 0 {
                                Text("键盘透明度 已关闭（0%）").monospacedDigit()
                            } else {
                                Text("键盘透明度 \(Int(model.transparency.rounded()))%").monospacedDigit()
                            }
                        }
                        .accessibilityValue("\(Int(model.transparency.rounded()))%")
                    }
                    Section("外观皮肤与布局包") {
                        Picker("键盘皮肤", selection: Binding(
                            get: { model.packSnapshot.activeThemeId },
                            set: { model.selectTheme($0) }
                        )) {
                            ForEach(model.packSnapshot.themes) { theme in
                                Text(theme.source == .builtin ? theme.spec.name : "\(theme.spec.name)（扩展）")
                                    .tag(theme.id)
                            }
                        }
                        if let desc = model.activeTheme.spec.description, !desc.isEmpty {
                            Text(desc).font(.caption).foregroundStyle(.secondary)
                        }
                        if model.packSnapshot.safeMode {
                            Text("安全模式已开启，已临时仅显示官方默认皮肤与布局。").font(.caption).foregroundStyle(.orange)
                        }
                        Text("启用的布局（至少保留 1 项）").font(.caption).foregroundStyle(.secondary)
                        ForEach(model.packSnapshot.layouts) { layout in
                            let isOn = model.packSnapshot.enabledLayoutIds.contains(layout.id)
                            let isLast = isOn && model.packSnapshot.enabledLayoutIds.count <= 1
                            Toggle(
                                layout.source == .builtin ? layout.spec.name : "\(layout.spec.name)（扩展）",
                                isOn: Binding(
                                    get: { isOn },
                                    set: { model.setLayoutPackEnabled(layout.id, enabled: $0) }
                                )
                            )
                            .toggleStyle(.checkbox)
                            .disabled(isLast)
                        }
                        Button("重置默认皮肤与布局") {
                            model.resetPacksToDefault()
                        }
                    }
                    Section("窗口适配") {
                        WindowAvoidanceInlinePreview(model: model)
                        Picker("窗口自动避让键盘", selection: $model.prefs.effectiveWindowAvoidance) {
                            ForEach(WindowAvoidanceMode.allCases, id: \.self) { Text($0.rawValue) }
                        }
                        Toggle("显示「适配窗口」顶栏按钮", isOn: $model.prefs.effectiveWindowAvoidanceButton)
                        Toggle("收起键盘时自动充满屏幕", isOn: $model.prefs.effectiveExpandWindowOnHide)
                            .disabled(model.prefs.effectiveWindowAvoidance == .off && !model.prefs.effectiveWindowAvoidanceButton)
                    }
                    Section("按键反馈与权限") {
                        Toggle("按键音", isOn: $model.prefs.sounds)
                        Toggle("触感反馈", isOn: $model.prefs.haptics)
                        HStack {
                            Button("打开系统与App保护覆盖设置…") { model.action?("授权") }
                            Spacer()
                            Button(model.restarting ? "正在重启…" : "重启输入法", systemImage: "arrow.clockwise") {
                                model.action?("重启输入法")
                            }
                            .disabled(model.restarting)
                            .help("重新启动触控键盘并检查系统与App保护覆盖权限，保留当前设置")
                        }
                        Text("拖动键盘四角调节宽高，拖动键盘外侧的横条移动。内置文字和表情上屏需系统与App保护覆盖权限，外接键盘始终使用系统输入源。").foregroundStyle(.secondary)
                    }
                    if model.prefs.split && model.previewText == nil { SplitSettings(model: model) }
                case 1:
                    Section("手势") {
                        WritingGestureInlinePreview(model: model)
                        Toggle("滑行输入", isOn: $model.prefs.glide).disabled(!model.canGlide)
                        Toggle("英文滑行选词后添加空格", isOn: $model.prefs.autoSpace).disabled(
                            model.mode != .english || !model.canGlide || !model.prefs.glide)
                        Toggle("在空格键上横滑移动光标", isOn: $model.prefs.spaceCursor)
                    }
                    Section("长按") {
                        Toggle("长按输入键角符号", isOn: $model.prefs.alternate)
                        Slider(value: $model.prefs.delay, in: 0.25...0.8, step: 0.05) {
                            Text("等待 \(Int((model.prefs.delay*1000).rounded())) 毫秒")
                        }.disabled(!model.prefs.alternate)
                    }
                case 2:
                    Section("内置拼音") {
                        ChineseModeInlinePreview(model: model)
                        Toggle("启用内置离线拼音（替代系统原生拼音）", isOn: Binding(
                            get: { model.prefs.usesBuiltinPinyin },
                            set: { model.prefs.builtinPinyin = $0 }
                        ))
                        Text("默认关闭：全拼与分体键盘直接走 macOS 原生拼音或第三方系统输入法（支持整句、简拼与云联想）。九宫格始终使用内置拼音词库。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Toggle("输出繁体中文", isOn: $model.prefs.traditional)
                        Toggle("使用中文标点", isOn: $model.prefs.punctuation)
                    }
                    Section("模糊拼音") {
                        LazyVGrid(columns: [GridItem(), GridItem()], alignment: .leading, spacing: 12) {
                            ForEach(Lexicon.pairs, id: \.self) { rule in
                                Toggle(
                                    rule.replacingOccurrences(of: "/", with: "  ↔  "),
                                    isOn: Binding(
                                        get: { model.prefs.fuzzy.contains(rule) },
                                        set: {
                                            if $0 {
                                                model.prefs.fuzzy.insert(rule)
                                            } else {
                                                model.prefs.fuzzy.remove(rule)
                                            }
                                        })
                                ).toggleStyle(.checkbox)
                            }
                        }.padding(.vertical, 6)
                    }
                case 4:
                    ShortcutConfiguration(model: model)
                default:
                    Section("自定义快捷栏布局") {
                        Toggle("启用高级自定义顶栏 / 更多栏 / 底部栏", isOn: $model.prefs.effectiveCustomTopBar)
                        Text("默认关闭（保持原有顶栏）；开启后可分别自定义顶栏左右入口、多布局快速切换、更多栏（…）及触屏全拼底部栏。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if model.prefs.effectiveCustomTopBar {
                        switch toolbarZone {
                        case .topFixed:
                            let activeTop = model.prefs.topEntries(on: topSide)
                            let topSideTitle = topSide == .left ? "左侧" : "右侧"
                            let otherSide: ChinItem.Side = topSide == .left ? .right : .left
                            let otherTitle = otherSide == .left ? "左侧" : "右侧"
                            Section {
                                Picker("编辑位置", selection: $topSide) {
                                    Text("顶栏左侧（\(model.prefs.effectiveTopLeft.count)）").tag(ChinItem.Side.left)
                                    Text("顶栏右侧（\(model.prefs.effectiveTopRight.count)）").tag(ChinItem.Side.right)
                                }.labelsHidden().pickerStyle(.segmented).frame(width: 240)
                                if activeTop.isEmpty {
                                    Text("顶栏\(topSideTitle)暂无入口，可从下方列表勾选添加到此侧。")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else {
                                    ForEach(activeTop, id: \.self) { id in
                                        let index = activeTop.firstIndex(of: id) ?? 0
                                        HStack(spacing: 8) {
                                            Text(model.prefs.topEntryTitle(for: id))
                                            Spacer()
                                            Button {
                                                model.prefs.swapTopEntrySide(id, from: topSide)
                                            } label: {
                                                Image(systemName: "arrow.left.arrow.right")
                                            }.help("移到顶栏\(otherTitle)")
                                            ForEach([-1, 1], id: \.self) { direction in
                                                Button {
                                                    model.prefs.moveTopEntry(id, on: topSide, by: direction)
                                                } label: {
                                                    Image(systemName: direction == -1 ? "chevron.up" : "chevron.down")
                                                }
                                                .disabled(!activeTop.indices.contains(index + direction))
                                            }
                                            Button(role: .destructive) {
                                                model.prefs.setTopEntry(id, on: topSide, enabled: false)
                                            } label: {
                                                Image(systemName: "minus.circle")
                                            }
                                        }
                                    }
                                }
                            } header: {
                                Text("顶栏\(topSideTitle) · 已添加")
                            }
                            Section("添加到顶栏\(topSideTitle)") {
                                ForEach(Preferences.allTopEntries, id: \.self) { id in
                                    let onThisSide = model.prefs.topHas(id, on: topSide)
                                    let onOtherSide = model.prefs.topHas(id, on: otherSide)
                                    HStack {
                                        Toggle(model.prefs.topEntryTitle(for: id), isOn: Binding(
                                            get: { onThisSide },
                                            set: { model.prefs.setTopEntry(id, on: topSide, enabled: $0) }
                                        ))
                                        .toggleStyle(.checkbox)
                                        Spacer()
                                        if onOtherSide {
                                            Text("当前在\(otherTitle)").font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                            Section("布局快速切换 · 包含的布局（可多选）") {
                                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                                    ForEach(Board.mainLayouts, id: \.self) { layout in
                                        BoardChoiceCard(
                                            board: layout,
                                            subtitle: "包含「\(layout.shortTitle)」",
                                            selected: model.prefs.showsPinnedLayout(layout),
                                            fullStyle: model.prefs.effectiveFullStyle,
                                            numberRow: model.prefs.numberRow
                                        ) {
                                            model.prefs.setPinnedLayout(layout, shown: !model.prefs.showsPinnedLayout(layout))
                                        }
                                    }
                                }
                                .padding(.vertical, 3)
                            }
                        case .moreStrip:
                            Section("更多栏 (`…`) · 「设置」固定保留，其余可显隐与排序") {
                                ForEach(model.prefs.effectiveMoreItems) { item in
                                    let index = model.prefs.effectiveMoreItems.firstIndex(where: { $0.id == item.id }) ?? 0
                                    HStack(spacing: 8) {
                                        Toggle(isOn: Binding(
                                            get: { item.enabled },
                                            set: { model.prefs.setMoreItemEnabled(item.id, $0) }
                                        )) {
                                            Label(model.prefs.moreTitle(for: item.id), systemImage: model.prefs.moreSymbol(for: item.id))
                                        }.toggleStyle(.checkbox)
                                        Spacer()
                                        ForEach([-1, 1], id: \.self) { direction in
                                            Button {
                                                model.prefs.moveMoreItem(item.id, by: direction)
                                            } label: {
                                                Image(systemName: direction == -1 ? "chevron.up" : "chevron.down")
                                            }
                                            .disabled(!model.prefs.effectiveMoreItems.indices.contains(index + direction))
                                        }
                                    }
                                }
                            }
                        case .bottomChin:
                            let activeList = model.prefs.chinIDs(on: chinSide)
                            let sideTitle = chinSide == .left ? "左侧" : "右侧"
                            let totalCount = model.prefs.chinTotalCount
                            let isFull = totalCount >= Preferences.maxChinTotal
                            Section {
                                HStack(spacing: 10) {
                                    Picker("编辑位置", selection: $chinSide) {
                                        Text("底部左侧（\(model.prefs.enabledLeftChinIDs.count)）").tag(ChinItem.Side.left)
                                        Text("底部右侧（\(model.prefs.enabledRightChinIDs.count)）").tag(ChinItem.Side.right)
                                    }.labelsHidden().pickerStyle(.segmented).frame(width: 240)
                                    Spacer()
                                    VStack(alignment: .trailing, spacing: 2) {
                                        Text("左+右总计 \(totalCount) / \(Preferences.maxChinTotal) 个")
                                            .font(.caption)
                                            .foregroundStyle(isFull ? Color.orange : Color.secondary)
                                        ProgressView(value: Double(min(totalCount, Preferences.maxChinTotal)),
                                                     total: Double(Preferences.maxChinTotal))
                                            .frame(width: 96)
                                            .tint(isFull ? Color.orange : Color.accentColor)
                                    }
                                }
                                if activeList.isEmpty {
                                    Text("底部\(sideTitle)暂无按钮（在触屏全拼选择「手机比例 + 底部栏」时生效）。")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else {
                                    ForEach(activeList, id: \.self) { id in
                                        let index = activeList.firstIndex(of: id) ?? 0
                                        HStack(spacing: 8) {
                                            Text(model.prefs.chinTitle(for: id))
                                            Spacer()
                                            ForEach([-1, 1], id: \.self) { direction in
                                                Button {
                                                    model.prefs.moveChinTool(id, on: chinSide, by: direction)
                                                } label: {
                                                    Image(systemName: direction == -1 ? "chevron.up" : "chevron.down")
                                                }
                                                .disabled(!activeList.indices.contains(index + direction))
                                            }
                                            Button(role: .destructive) {
                                                model.prefs.setChinTool(id, on: chinSide, enabled: false)
                                            } label: {
                                                Image(systemName: "minus.circle")
                                            }
                                        }
                                    }
                                }
                            } header: {
                                Text("底部\(sideTitle) · 已添加（从左到右排列）")
                            }
                            Section("添加到底部\(sideTitle)（与中间工具共用快捷键池，左右可重复）") {
                                Button("添加组合快捷键…", systemImage: "plus") { model.editing = Shortcut() }
                                ForEach(model.prefs.chinCatalogIDs, id: \.self) { id in
                                    let added = model.prefs.chinHas(id, on: chinSide)
                                    let fits = model.prefs.canAddChinTool(id, on: chinSide)
                                    let custom = model.prefs.shortcuts.first { $0.id == id }
                                    HStack {
                                        Toggle(model.prefs.chinTitle(for: id), isOn: Binding(
                                            get: { added },
                                            set: { model.prefs.setChinTool(id, on: chinSide, enabled: $0) }
                                        ))
                                        .toggleStyle(.checkbox)
                                        .disabled(!added && !fits)
                                        Spacer()
                                        if !added && !fits {
                                            Text("已达上限").font(.caption2).foregroundStyle(.secondary)
                                        }
                                        if let custom {
                                            Button("编辑") { model.editing = custom }
                                        }
                                    }
                                }
                            }
                        case .topMiddle:
                            let middleList = model.prefs.middleToolOrder
                            Section("顶栏中间 · 滚动快捷按钮与排序") {
                                Button("添加组合快捷键…", systemImage: "plus") { model.editing = Shortcut() }
                                ForEach(middleList, id: \.self) { id in
                                    let custom = model.prefs.shortcuts.first { $0.id == id }
                                    let index = middleList.firstIndex(of: id) ?? 0
                                    HStack {
                                        toolbarToggle(id, title: custom.map { $0.name + "   " + $0.description })
                                        Spacer()
                                        if let custom {
                                            Button("编辑") { model.editing = custom }
                                            Button(role: .destructive) {
                                                var p = model.prefs
                                                p.removeShortcut(id)
                                                model.prefs = p
                                            } label: {
                                                Image(systemName: "trash")
                                            }
                                        }
                                        ForEach([-1, 1], id: \.self) { direction in
                                            Button {
                                                model.prefs.moveMiddleTool(id, by: direction)
                                            } label: {
                                                Image(systemName: direction == -1 ? "chevron.up" : "chevron.down")
                                            }
                                            .disabled(!middleList.indices.contains(index + direction))
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        Section("顶栏入口") {
                            toolbarToggle(Shortcut.voice.id, title: model.prefs.voiceButtonTitle)
                            Text("取消勾选只隐藏语音入口，保留语音快捷键。").foregroundStyle(.secondary)
                        }
                        Section {
                            Button("添加组合快捷键…", systemImage: "plus") { model.editing = Shortcut() }
                            Text("按以下顺序显示，超出宽度时可横向滚动。也可从菜单栏右键打开设置。").foregroundStyle(.secondary)
                        }
                        Section {
                            ForEach(model.prefs.order, id: \.self) { id in
                                let custom = model.prefs.shortcuts.first { $0.id == id }
                                HStack {
                                    toolbarToggle(id, title: custom.map { $0.name + "   " + $0.description })
                                    Spacer()
                                    if let custom {
                                        Button("编辑") { model.editing = custom }
                                        Button(role: .destructive) {
                                            var p = model.prefs
                                            p.removeShortcut(id)
                                            model.prefs = p
                                        } label: {
                                            Image(systemName: "trash")
                                        }
                                    }
                                    ForEach([-1, 1], id: \.self) { direction in
                                        let index = model.prefs.order.firstIndex(of: id) ?? 0
                                        Button {
                                            model.prefs.order.swapAt(index, index + direction)
                                        } label: {
                                            Image(systemName: direction == -1 ? "chevron.up" : "chevron.down")
                                        }
                                        .disabled(!model.prefs.order.indices.contains(index + direction))
                                    }
                                }
                            }
                        }
                    }
                }
            }.formStyle(.grouped)
        }.frame(minWidth: 520, idealWidth: 600, minHeight: 480, idealHeight: 600)
            .sheet(item: $model.editing) { shortcut in ShortcutEditor(model: model, draft: shortcut) }
    }
}

private enum ToolbarEditZone: Int, CaseIterable {
    case topFixed = 0
    case topMiddle = 1
    case moreStrip = 2
    case bottomChin = 3

    var title: String {
        switch self {
        case .topFixed: return "顶栏入口"
        case .topMiddle: return "中间工具"
        case .moreStrip: return "更多栏 (…)"
        case .bottomChin: return "底部栏"
        }
    }
}

private struct MiniBoardGlyph: View {
    let board: Board
    var fullStyle: FullKeyboardStyle = .standard
    var numberRow: Bool = false

    var body: some View {
        VStack(spacing: 2.5) {
            switch board {
            case .full:
                HStack(spacing: 1.5) {
                    ForEach(0..<10, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.14)).frame(height: 4.5)
                    }
                }
                ForEach(0..<3, id: \.self) { r in
                    HStack(spacing: 1.5) {
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.18))
                            .frame(width: fullStyle == .centered ? CGFloat(10 + r * 2) : CGFloat(7 + r * 2), height: 6)
                        ForEach(0..<8, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.16)).frame(height: 6)
                        }
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.20))
                            .frame(width: fullStyle == .centered ? 10 : 14, height: 6)
                    }
                }
                HStack(spacing: 1.5) {
                    RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.16))
                        .frame(width: fullStyle == .centered ? 22 : 18, height: 6.5)
                    RoundedRectangle(cornerRadius: 1.5).fill(Color.accentColor.opacity(0.40)).frame(height: 6.5)
                    if fullStyle == .centered {
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.16)).frame(width: 9, height: 6.5)
                        HStack(spacing: 1) {
                            RoundedRectangle(cornerRadius: 1).fill(Color.primary.opacity(0.22)).frame(width: 4, height: 6.5)
                            VStack(spacing: 1) {
                                RoundedRectangle(cornerRadius: 0.8).fill(Color.accentColor.opacity(0.55)).frame(width: 4, height: 2.8)
                                RoundedRectangle(cornerRadius: 0.8).fill(Color.accentColor.opacity(0.55)).frame(width: 4, height: 2.8)
                            }
                            RoundedRectangle(cornerRadius: 1).fill(Color.primary.opacity(0.22)).frame(width: 4, height: 6.5)
                        }
                    } else {
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.16)).frame(width: 10, height: 6.5)
                        ForEach(0..<4, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 1).fill(Color.primary.opacity(0.24)).frame(width: 4, height: 6.5)
                        }
                    }
                }
            case .touch:
                if numberRow {
                    HStack(spacing: 1.5) {
                        ForEach(0..<10, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.14)).frame(height: 4.5)
                        }
                    }
                }
                HStack(spacing: 1.5) {
                    ForEach(0..<10, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.16)).frame(height: 6.5)
                    }
                }
                HStack(spacing: 1.5) {
                    Spacer(minLength: 4)
                    ForEach(0..<9, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.16)).frame(height: 6.5)
                    }
                    Spacer(minLength: 4)
                }
                HStack(spacing: 1.5) {
                    RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.20)).frame(width: 11, height: 6.5)
                    ForEach(0..<7, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.16)).frame(height: 6.5)
                    }
                    RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.20)).frame(width: 11, height: 6.5)
                }
                HStack(spacing: 1.5) {
                    RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.18)).frame(width: 20, height: 6.5)
                    RoundedRectangle(cornerRadius: 1.5).fill(Color.accentColor.opacity(0.40)).frame(height: 6.5)
                    RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.22)).frame(width: 20, height: 6.5)
                }
            case .split:
                HStack(spacing: 12) {
                    ForEach(0..<2, id: \.self) { wing in
                        VStack(spacing: 2) {
                            ForEach(0..<3, id: \.self) { _ in
                                HStack(spacing: 1.5) {
                                    ForEach(0..<4, id: \.self) { _ in
                                        RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.18)).frame(height: 7)
                                    }
                                }
                            }
                            HStack(spacing: 1.5) {
                                if wing == 0 {
                                    RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.16)).frame(width: 9, height: 7)
                                    RoundedRectangle(cornerRadius: 1.5).fill(Color.accentColor.opacity(0.42)).frame(height: 7)
                                } else {
                                    RoundedRectangle(cornerRadius: 1.5).fill(Color.accentColor.opacity(0.42)).frame(height: 7)
                                    RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.22)).frame(width: 9, height: 7)
                                }
                            }
                        }
                        .padding(3)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                    }
                }
            default:
                ForEach(0..<4, id: \.self) { r in
                    HStack(spacing: 2) {
                        ForEach(0..<3, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 2)
                                .fill(r == 3 ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.16))
                                .frame(height: 7.5)
                        }
                        RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.22)).frame(width: 12, height: 7.5)
                    }
                }
            }
        }
        .padding(5)
        .frame(maxWidth: .infinity)
        .frame(height: 52)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
    }
}

private struct BoardChoiceCard: View {
    let board: Board
    let subtitle: String
    let selected: Bool
    var fullStyle: FullKeyboardStyle = .standard
    var numberRow: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                MiniBoardGlyph(board: board, fullStyle: fullStyle, numberRow: numberRow)
                HStack(spacing: 4) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.55))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(board.rawValue)
                            .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .background(selected ? Color.accentColor.opacity(0.11) : Color.primary.opacity(0.03),
                        in: RoundedRectangle(cornerRadius: 11))
            .overlay(
                RoundedRectangle(cornerRadius: 11)
                    .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.12),
                                  lineWidth: selected ? 1.6 : 0.8)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct FullStyleChoiceCard: View {
    let style: FullKeyboardStyle
    let subtitle: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                MiniBoardGlyph(board: .full, fullStyle: style)
                    .frame(width: 92)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.55))
                        Text(style == .centered ? "平板居中" : "标准 MacBook")
                            .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                            .foregroundStyle(.primary)
                    }
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .background(selected ? Color.accentColor.opacity(0.11) : Color.primary.opacity(0.03),
                        in: RoundedRectangle(cornerRadius: 11))
            .overlay(
                RoundedRectangle(cornerRadius: 11)
                    .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.12),
                                  lineWidth: selected ? 1.6 : 0.8)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct ToolbarVisualPreview: View {
    @ObservedObject var model: KeyboardState
    @Binding var zone: ToolbarEditZone
    @Binding var topSide: ChinItem.Side
    @Binding var chinSide: ChinItem.Side

    private static let previewIcons: [String: String] = [
        "键盘": "keyboard", "表情": "face.smiling", "选择": "selection.pin.in.out", "复制": "doc.on.doc",
        "粘贴": "doc.on.clipboard", "全选": "text.badge.checkmark", "撤销": "arrow.uturn.backward",
        "重做": "arrow.uturn.forward", "关闭标签": "xmark.rectangle", "剪切": "scissors", "滑行": "scribble",
        "设置": "gearshape", "声音": "speaker.wave.2", "振动": "waveform",
        "中/英": "globe", "切换全拼尺寸": "arrow.down.right.and.arrow.up.left",
        Shortcut.voice.id: "mic.fill",
        WindowAvoidanceTool.id: WindowAvoidanceTool.symbol, "快捷键": "command",
        "收起": "keyboard.chevron.compact.down",
    ]

    private func zoneBox<Content: View>(_ target: ToolbarEditZone, @ViewBuilder content: () -> Content) -> some View {
        let active = zone == target
        return content()
            .padding(.horizontal, 6)
            .padding(.vertical, 3.5)
            .background(active ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04),
                        in: RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(active ? Color.accentColor : Color.primary.opacity(0.10),
                                  lineWidth: active ? 1.5 : 0.6)
            )
            .contentShape(Rectangle())
            .onTapGesture { zone = target }
    }

    @ViewBuilder private func miniIcon(_ id: String) -> some View {
        if let sym = Self.previewIcons[id] {
            Image(systemName: sym).font(.system(size: 11, weight: .medium))
        } else {
            let label = id == "模式" ? model.badge : (model.prefs.shortcuts.first { $0.id == id }?.name ?? id)
            Text(String(label.prefix(2))).font(.system(size: 10, weight: .medium)).lineLimit(1)
        }
    }

    @ViewBuilder private func miniTopEntry(_ id: String, layouts: [Board]) -> some View {
        switch id {
        case Preferences.topLayoutsID:
            if !layouts.isEmpty {
                HStack(spacing: 2) {
                    ForEach(layouts, id: \.self) { layout in
                        Text(layout.shortTitle)
                            .font(.system(size: 10, weight: layout == model.board ? .semibold : .regular))
                            .lineLimit(1).fixedSize()
                            .padding(.horizontal, 4.5).padding(.vertical, 2)
                            .background(layout == model.board ? Color.accentColor.opacity(0.22) : .clear,
                                        in: RoundedRectangle(cornerRadius: 4))
                    }
                }
            }
        case Shortcut.voice.id:
            Image(systemName: "mic.fill").font(.system(size: 10))
        case "快捷键":
            Text("快捷键").font(.system(size: 10)).fixedSize()
        case "授权":
            Image(systemName: "lock.open").font(.system(size: 10)).foregroundStyle(Color.accentColor)
        case WindowAvoidanceTool.id:
            Image(systemName: WindowAvoidanceTool.symbol).font(.system(size: 10.5))
        case "收起":
            Image(systemName: "keyboard.chevron.compact.down").font(.system(size: 10.5))
        default:
            EmptyView()
        }
    }

    var body: some View {
        let layouts = model.prefs.toolbarLayouts(compact: false)
        let topLeft = model.prefs.effectiveTopLeft
        let topRight = model.prefs.effectiveTopRight
        let middleTools = model.prefs.visibleMiddleTools
        let enabledMore = model.prefs.effectiveMoreItems.filter(\.enabled)
        let leftChin = model.prefs.enabledLeftChinIDs
        let rightChin = model.prefs.enabledRightChinIDs

        VStack(spacing: 6) {
            HStack(spacing: 5) {
                zoneBox(.moreStrip) {
                    Image(systemName: zone == .moreStrip ? "chevron.backward" : "ellipsis")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(zone == .moreStrip ? Color.accentColor : .primary)
                        .frame(width: 16, height: 16)
                }
                if zone == .moreStrip {
                    zoneBox(.moreStrip) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 5) {
                                HStack(spacing: 3) {
                                    Image(systemName: "gearshape").font(.system(size: 9.5, weight: .medium))
                                    Text("设置").font(.system(size: 10, weight: .medium)).lineLimit(1)
                                }
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                                ForEach(enabledMore) { item in
                                    HStack(spacing: 3) {
                                        Image(systemName: model.prefs.moreSymbol(for: item.id)).font(.system(size: 9.5, weight: .medium))
                                        Text(item.id == "快捷栏设置" ? "快捷栏" :
                                             item.id == "切换避让" ? "避让" :
                                             item.id == "切换全键盘风格" ? "风格" :
                                             item.id == "原生中文" ? "原生中" : item.id)
                                            .font(.system(size: 10, weight: .medium)).lineLimit(1)
                                    }
                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 16)
                    }
                } else {
                    let topLeftActive = zone == .topFixed && topSide == .left
                    let topRightActive = zone == .topFixed && topSide == .right
                    HStack(spacing: 4) {
                        if topLeft.isEmpty {
                            Text("左区空").font(.system(size: 10)).foregroundStyle(.secondary)
                        } else {
                            ForEach(topLeft, id: \.self) { id in miniTopEntry(id, layouts: layouts) }
                        }
                    }
                    .fixedSize()
                    .padding(.horizontal, 6).padding(.vertical, 3.5)
                    .background(topLeftActive ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04),
                                in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(topLeftActive ? Color.accentColor : Color.primary.opacity(0.10),
                                      lineWidth: topLeftActive ? 1.5 : 0.6))
                    .contentShape(Rectangle())
                    .onTapGesture { zone = .topFixed; topSide = .left }

                    zoneBox(.topMiddle) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                if middleTools.isEmpty {
                                    Text("无工具").font(.system(size: 10)).foregroundStyle(.secondary)
                                } else {
                                    ForEach(middleTools, id: \.self) { id in miniIcon(id) }
                                }
                            }
                            .frame(minHeight: 16)
                        }
                        .frame(maxWidth: .infinity)
                    }

                    HStack(spacing: 5) {
                        if topRight.isEmpty {
                            Text("右区空").font(.system(size: 10)).foregroundStyle(.secondary)
                        } else {
                            ForEach(topRight, id: \.self) { id in miniTopEntry(id, layouts: layouts) }
                        }
                    }
                    .fixedSize()
                    .padding(.horizontal, 6).padding(.vertical, 3.5)
                    .background(topRightActive ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04),
                                in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(topRightActive ? Color.accentColor : Color.primary.opacity(0.10),
                                      lineWidth: topRightActive ? 1.5 : 0.6))
                    .contentShape(Rectangle())
                    .onTapGesture { zone = .topFixed; topSide = .right }
                }
            }

            HStack(spacing: 8) {
                let leftActive = zone == .bottomChin && chinSide == .left
                let rightActive = zone == .bottomChin && chinSide == .right
                HStack(spacing: 8) {
                    if leftChin.isEmpty {
                        Text("左侧空").font(.system(size: 10)).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(leftChin.enumerated()), id: \.offset) { _, id in miniIcon(id) }
                    }
                }
                .padding(.horizontal, 6).padding(.vertical, 3.5).frame(minHeight: 22)
                .background(leftActive ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04),
                            in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(leftActive ? Color.accentColor : Color.primary.opacity(0.10),
                                  lineWidth: leftActive ? 1.5 : 0.6))
                .contentShape(Rectangle())
                .onTapGesture { zone = .bottomChin; chinSide = .left }

                Spacer(minLength: 6)
                Text("底部栏 · \(model.prefs.chinTotalCount)/\(Preferences.maxChinTotal)")
                    .font(.system(size: 9.5)).foregroundStyle(.tertiary)
                Spacer(minLength: 6)

                HStack(spacing: 8) {
                    if rightChin.isEmpty {
                        Text("右侧空").font(.system(size: 10)).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(rightChin.enumerated()), id: \.offset) { _, id in miniIcon(id) }
                    }
                }
                .padding(.horizontal, 6).padding(.vertical, 3.5).frame(minHeight: 22)
                .background(rightActive ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04),
                            in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(rightActive ? Color.accentColor : Color.primary.opacity(0.10),
                                  lineWidth: rightActive ? 1.5 : 0.6))
                .contentShape(Rectangle())
                .onTapGesture { zone = .bottomChin; chinSide = .right }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.8))
    }
}

private struct ChineseModeInlinePreview: View {
    @ObservedObject var model: KeyboardState

    var body: some View {
        let native = !model.prefs.usesBuiltinPinyin
        HStack(spacing: 12) {
            VStack(spacing: 3) {
                HStack(spacing: 3) {
                    Text(native ? "系统候选" : "内置栏")
                        .font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Color.accentColor)
                    Spacer(minLength: 0)
                    Text(model.prefs.traditional ? "繁" : "简")
                        .font(.system(size: 8.5, weight: .semibold)).padding(.horizontal, 3)
                        .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 3))
                }
                HStack(spacing: 3) {
                    Text("1 你好").font(.system(size: 9, weight: .medium))
                        .padding(.horizontal, 4).padding(.vertical, 1.5)
                        .background(Color.accentColor.opacity(0.22), in: RoundedRectangle(cornerRadius: 3))
                    Text("2 拟好").font(.system(size: 9)).foregroundStyle(.secondary)
                }
            }
            .padding(6).frame(width: 96, height: 46)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.7))

            VStack(alignment: .leading, spacing: 2) {
                Text(native ? "全拼直走 macOS 原生候选框" : "全拼使用键盘内置候选栏")
                    .font(.system(size: 13, weight: .semibold))
                Text(native
                     ? "支持系统简拼与智能联想，九宫格仍保留独立内置拼音。"
                     : "支持滑行输入与模糊音，顶栏直接显示大号候选词。")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }
}

private struct WritingGestureInlinePreview: View {
    @ObservedObject var model: KeyboardState

    var body: some View {
        HStack(spacing: 12) {
            VStack(spacing: 3) {
                HStack(spacing: 4) {
                    Image(systemName: "scribble.variable").font(.system(size: 13, weight: .medium))
                        .foregroundStyle(model.prefs.glide ? Color.accentColor : .secondary)
                    Image(systemName: "arrow.left.and.right").font(.system(size: 11, weight: .medium))
                        .foregroundStyle(model.prefs.spaceCursor ? Color.accentColor : .secondary)
                }
                RoundedRectangle(cornerRadius: 3)
                    .fill(model.prefs.spaceCursor ? Color.accentColor.opacity(0.28) : Color.primary.opacity(0.12))
                    .frame(width: 56, height: 9)
            }
            .padding(6).frame(width: 78, height: 46)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.7))

            VStack(alignment: .leading, spacing: 2) {
                Text("触控手势与长按").font(.system(size: 13, weight: .semibold))
                Text("滑行输入\(model.prefs.glide ? "已开启" : "已关闭") · 空格横滑移光标\(model.prefs.spaceCursor ? "已开启" : "已关闭") · 长按 \(Int((model.prefs.delay * 1000).rounded()))ms")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }
}

private struct WindowAvoidanceInlinePreview: View {
    @ObservedObject var model: KeyboardState

    var body: some View {
        let p = model.prefs
        let avoids = p.effectiveWindowAvoidance != .off
        HStack(spacing: 12) {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.primary.opacity(0.06))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.8))
                VStack(spacing: 2) {
                    Rectangle().fill(Color.primary.opacity(0.15)).frame(height: 2.5)
                    RoundedRectangle(cornerRadius: 2.5)
                        .fill(Color.accentColor.opacity(avoids ? 0.25 : 0.12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 2.5)
                                .strokeBorder(Color.accentColor.opacity(avoids ? 0.85 : 0.35), lineWidth: 0.9)
                        )
                        .overlay(
                            Image(systemName: p.effectiveExpandWindowOnHide && avoids ? "arrow.up.and.down" : "macwindow")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                        )
                        .frame(height: avoids ? 26 : 40)
                    if avoids {
                        RoundedRectangle(cornerRadius: 2.5)
                            .fill(Color.primary.opacity(0.22))
                            .frame(height: 15)
                    }
                }
                .padding(3)
                if !avoids {
                    RoundedRectangle(cornerRadius: 2.5)
                        .fill(Color.primary.opacity(0.32))
                        .frame(height: 15)
                        .padding(3)
                }
            }
            .frame(width: 40, height: 54)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(avoids ? "自动避让：\(p.effectiveWindowAvoidance.rawValue)" : "自动避让已关闭")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(avoids ? .primary : .secondary)
                    if avoids || p.effectiveWindowAvoidanceButton {
                        Text(p.effectiveExpandWindowOnHide ? "收起充满屏幕" : "收起恢复原尺寸")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                Text(avoids
                     ? "弹键盘时自动把前台窗口贴合到键盘上方，收起时自动还原；也可点顶栏按钮手动触发。"
                     : p.effectiveWindowAvoidanceButton
                       ? "不会自动缩放窗口，可随时点击顶栏「适配窗口」按钮一键把窗口贴合到键盘上方。"
                       : "默认关闭，不自动缩放窗口；开启自动避让或显示顶栏按钮后即可启用。")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }
}

private struct TransparencyInlinePreview: View {
    @ObservedObject var model: KeyboardState

    var body: some View {
        let percent = Int(model.transparency.rounded())
        let alpha = KeyboardTransparency.opacity(model.transparency)
        let opacityPercent = Int((alpha * 100).rounded())

        HStack(spacing: 12) {
            ZStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 3) {
                        Circle().fill(Color.accentColor.opacity(0.65)).frame(width: 5, height: 5)
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.28)).frame(width: 44, height: 3.5)
                    }
                    RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.22)).frame(width: 66, height: 3.5)
                    Text("ABC 123 文稿").font(.system(size: 8.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.primary.opacity(0.65))
                    RoundedRectangle(cornerRadius: 1.5).fill(Color.accentColor.opacity(0.32)).frame(width: 58, height: 3.5)
                }
                .padding(5).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(
                    LinearGradient(
                        colors: [Color.accentColor.opacity(0.14), Color.primary.opacity(0.06)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 7)
                )

                VStack(spacing: 2.5) {
                    Capsule().fill(Color(white: 0.14))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.85), lineWidth: 0.6))
                        .frame(width: 26, height: 4.5)
                    VStack(spacing: 2) {
                        HStack(spacing: 2) {
                            ForEach(0..<6, id: \.self) { _ in
                                RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.26)).frame(height: 5.5)
                            }
                        }
                        HStack(spacing: 2) {
                            RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.22)).frame(width: 14, height: 5.5)
                            RoundedRectangle(cornerRadius: 1.5).fill(Color.accentColor.opacity(0.55)).frame(height: 5.5)
                            RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.26)).frame(width: 14, height: 5.5)
                        }
                    }
                    .padding(4)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.7))
                    .opacity(Double(alpha))
                }
                .padding(.horizontal, 5).padding(.bottom, 4)
            }
            .frame(width: 82, height: 60)
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.7))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(percent == 0 ? "键盘透明度 · 0%（原版玻璃）" : "键盘透明度 · \(percent)%")
                        .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                    Text("不透明度 \(opacityPercent)%")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(Color.accentColor).monospacedDigit()
                }
                Text("所有布局与分体双翼共用同一透明度；顶部拖动横杆始终保持 100% 不透明。")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }
}

private struct ShortcutEditor: View {
    @ObservedObject var model: KeyboardState
    @State var draft: Shortcut
    @FocusState private var naming: Bool
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(draft.isVoice ? "豆包语音快捷键" : "组合快捷键").font(.headline)
            if draft.isVoice {
                Text("请与豆包输入法的设置保持一致。按住适用于长按说话，点按适用于单次触发的免按模式。").foregroundStyle(.secondary)
            } else {
                HStack {
                    TextField("按钮名称（留空使用组合键）", text: $draft.name).textFieldStyle(.roundedBorder).focused($naming)
                    if model.previewText == nil {
                        Button {
                            naming = true
                            model.action?("输入名称")
                        } label: { Image(systemName: "keyboard") }.help("显示或隐藏触控键盘")
                    }
                }
            }
            Picker("触发方式", selection: Binding(get: { draft.isHold }, set: { draft.hold = $0 })) {
                Text("点按一次").tag(false)
                Text("按住，松开结束").tag(true)
            }.pickerStyle(.segmented)
            HStack {
                Toggle("⌃ Ctrl", isOn: $draft.control)
                Toggle("⌥ Opt", isOn: $draft.option)
                Toggle("⇧ Shift", isOn: $draft.shift)
                Toggle("⌘ Cmd", isOn: $draft.command)
                Picker("按键", selection: $draft.key) {
                    ForEach(model.keys.keys.sorted(), id: \.self) { Text($0) }
                }.labelsHidden().frame(width: 105)
            }.toggleStyle(.button)
            HStack {
                Text(draft.description).foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    var p = model.prefs
                    draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if draft.name.isEmpty { draft.name = draft.description }
                    p.saveShortcut(draft)
                    model.prefs = p
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(
                    model.keys[draft.key] == nil)
            }
        }.padding(22).frame(width: 470).onDisappear {
            if model.previewText == nil { model.action?("结束命名") }
        }
    }
}

enum PanelSizePreset: Int, CaseIterable, Codable {
    case compact = 0
    case standard = 1
    case wide = 2

    var title: String {
        switch self {
        case .compact:  return "紧凑"
        case .standard: return "标准"
        case .wide:     return "宽屏"
        }
    }

    func size(for vf: CGSize, nine: Bool, touch: Bool = false, numberRow: Bool = false) -> CGSize {
        if nine {
            // Four rows with three letter columns and a narrower editing column.
            // Scale the keypad as a unit, before adding the optional scratchpad.
            let maxHeight: CGFloat
            switch self {
            case .compact: maxHeight = min(350, vf.height * 0.44)
            case .standard: maxHeight = min(400, vf.height * 0.50)
            case .wide: maxHeight = min(450, vf.height * 0.56)
            }
            let ratio: CGFloat = 1.12
            let height = min(maxHeight, (vf.width - 16) / ratio)
            return CGSize(width: height * ratio, height: height)
        }
        if touch {
            let isPortrait = vf.height > vf.width
            if self == .compact {
                return NSSize(width: min(vf.width - 16, 416),
                              height: min(vf.height * 0.38, 286) + (numberRow ? 34 : 0))
            }
            if isPortrait {
                switch self {
                case .compact:
                    return NSSize(width: min(vf.width - 16, 416),
                                  height: min(vf.height * 0.38, 286) + (numberRow ? 34 : 0))
                case .standard:
                    return NSSize(width: min(vf.width - 16, 746),
                                  height: min(vf.height * 0.40, 314) + (numberRow ? 40 : 0))
                case .wide:
                    return NSSize(width: min(vf.width - 12, 750),
                                  height: min(vf.height * 0.44, 344) + (numberRow ? 44 : 0))
                }
            }
            switch self {
            case .compact:
                return NSSize(width: min(vf.width - 16, 416),
                              height: min(vf.height * 0.38, 286) + (numberRow ? 34 : 0))
            case .standard:
                return NSSize(width: min(vf.width - 28, 860),
                              height: min(vf.height * 0.43, 296) + (numberRow ? 38 : 0))
            case .wide:
                return NSSize(width: min(vf.width - 20, 1020),
                              height: min(vf.height * 0.46, 326) + (numberRow ? 42 : 0))
            }
        }
        switch self {
        case .compact:
            return NSSize(width: min(vf.width - 32, 740), height: min(vf.height * 0.36, 300))
        case .standard:
            return NSSize(width: min(vf.width - 28, 920), height: min(vf.height * 0.41, 350))
        case .wide:
            return NSSize(width: min(vf.width - 20, 1140), height: min(vf.height * 0.45, 390))
        }
    }
}

struct PanelSizing: Codable {
    var preset: PanelSizePreset
    var custom: CGSize?
    var usingCustom: Bool
    var title: String { usingCustom && custom != nil ? "自定" : preset.title }

    init(nine: Bool, defaults: UserDefaults = kEldenKeyboardDefaults) {
        let prefix = nine ? "NineKey" : ""
        preset = PanelSizePreset(rawValue: defaults.object(forKey: prefix + "PanelSize") as? Int ?? 1) ?? .standard
        custom = defaults.string(forKey: prefix + "CustomPanelSize").map(NSSizeFromString)
        usingCustom = defaults.bool(forKey: prefix + "UsesCustomSize") && custom != nil
    }

    func save(nine: Bool, defaults: UserDefaults = kEldenKeyboardDefaults) {
        let prefix = nine ? "NineKey" : ""
        defaults.set(preset.rawValue, forKey: prefix + "PanelSize")
        defaults.set(usingCustom, forKey: prefix + "UsesCustomSize")
        if let custom { defaults.set(NSStringFromSize(custom), forKey: prefix + "CustomPanelSize") }
    }

    mutating func cycle() {
        if usingCustom {
            usingCustom = false
            preset = .compact
        } else if preset == .wide && custom != nil {
            usingCustom = true
        } else {
            preset = PanelSizePreset.allCases[(preset.rawValue + 1) % PanelSizePreset.allCases.count]
        }
    }
}

// Store an unclamped bottom center relative to the visible display origin.
struct PanelPlacement: Codable {
    var sizing: PanelSizing
    var anchor: CGPoint?

    static func key(layout: String, screen: CGRect) -> String {
        "Panel.v1." + (screen.height > screen.width ? "portrait." : "landscape.") + layout
    }

    static func load(_ key: String, nine: Bool, from defaults: UserDefaults) -> Self {
        if let data = defaults.data(forKey: key),
           let value = try? JSONDecoder().decode(Self.self, from: data) { return value }
        return Self(sizing: PanelSizing(nine: nine, defaults: defaults))
    }

    func save(_ key: String, to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: key) }
    }

    mutating func record(_ frame: CGRect, in screen: CGRect, resized: Bool, previewHeight: CGFloat) {
        anchor = CGPoint(x: frame.midX - screen.minX, y: frame.minY - screen.minY)
        if resized {
            sizing.custom = CGSize(width: frame.width, height: frame.height - previewHeight)
            sizing.usingCustom = true
        }
    }

    func frame(size: CGSize, in screen: CGRect) -> CGRect {
        let offset = anchor ?? CGPoint(x: screen.width / 2, y: 14)
        let center = CGPoint(x: screen.minX + offset.x, y: screen.minY + offset.y)
        return KeyboardGeometry.frame(size: size, bottomCenter: center, in: screen.insetBy(dx: 8, dy: 8))
    }
}

enum KeyboardGeometry {
    enum Corner: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
        var left: Bool { self == .topLeft || self == .bottomLeft }
        var top: Bool { self == .topLeft || self == .topRight }
    }

    static func resized(_ frame: CGRect, corner: Corner, delta: CGPoint, in limit: CGRect,
                        nine: Bool = false, touch: Bool = false, previewHeight: CGFloat = 0) -> CGRect {
        let requested = CGSize(width: frame.width + (corner.left ? -delta.x : delta.x),
                               height: frame.height + (corner.top ? delta.y : -delta.y))
        let fitted = fit(requested, in: limit.size, nine: nine, touch: touch, previewHeight: previewHeight)
        let width = min(fitted.width, corner.left ? frame.maxX - limit.minX : limit.maxX - frame.minX)
        let height = min(fitted.height, corner.top ? limit.maxY - frame.minY : frame.maxY - limit.minY)
        return CGRect(x: corner.left ? frame.maxX - width : frame.minX,
                      y: corner.top ? frame.minY : frame.maxY - height, width: width, height: height)
    }

    static let gripSize = CGSize(width: 104, height: 30)

    static func gripFrame(for keyboard: CGRect, in screen: CGRect) -> CGRect {
        let above = keyboard.midY <= screen.midY
        return CGRect(x: keyboard.midX - gripSize.width / 2,
                      y: above ? keyboard.maxY : keyboard.minY - gripSize.height,
                      width: gripSize.width, height: gripSize.height)
    }

    static func fit(_ size: CGSize, in available: CGSize, nine: Bool = false,
                    touch: Bool = false, previewHeight: CGFloat = 0) -> CGSize {
        let minWidth: CGFloat = nine ? 384 : touch ? 360 : 530
        let minHeight: CGFloat = (nine ? 300 : touch ? 210 : 240) + previewHeight
        return CGSize(
            width: min(available.width, max(minWidth, size.width.rounded())),
            height: min(max(1, available.height - 2 * gripSize.height),
                        max(minHeight, size.height.rounded())))
    }

    static func frame(size: CGSize, bottomCenter: CGPoint, in limit: CGRect) -> CGRect {
        CGRect(x: max(limit.minX, min(bottomCenter.x - size.width / 2, limit.maxX - size.width)),
               y: max(limit.minY, min(bottomCenter.y, limit.maxY - size.height)),
               width: size.width, height: size.height)
    }
}

/// Pure phone/tablet 26-key QWERTY geometry (opt-in via TouchLayoutStyle.phone).
enum TouchKeyboardLayout {
    /// Main bottom typing row: [123, 符号, comma, space(centered!), dot, return]
    static let bottomWeights: [CGFloat] = [1.10, 1.00, 0.75, 4.30, 0.95, 1.90]

    static func rowFrames(in bounds: CGRect, hasNumberRow: Bool,
                          leftChinHasGlobe: Bool = true, leftChinCount: Int = 2,
                          rightChinCount: Int = 1) -> [[CGRect]] {
        let compactPhone = bounds.width < 500
        let padX: CGFloat = compactPhone ? 5 : 8
        let padY: CGFloat = compactPhone ? 5 : 7
        let gapX: CGFloat = compactPhone ? 4 : 6
        let gapY: CGFloat = compactPhone ? 6 : 8
        let hasChin = leftChinCount > 0 || rightChinCount > 0
        let chinGap: CGFloat = hasChin ? (compactPhone ? 4 : 5) : 0
        let chinH: CGFloat = hasChin ? (compactPhone ? 30 : 32) : 0
        let sideExtraGap: CGFloat = compactPhone ? 2 : 4
        let availW = max(100, bounds.width - padX * 2)
        let availH = max(80, bounds.height - padY * 2)
        let keysAvailH = max(60, availH - chinH - chinGap)

        let rowWeights: [CGFloat] = hasNumberRow ? [0.76, 1.0, 1.0, 1.0, 1.0] : [1.0, 1.0, 1.0, 1.0]
        let totalRowW = rowWeights.reduce(0, +)
        let usableH = keysAvailH - gapY * CGFloat(rowWeights.count - 1)
        let unitW = (availW - gapX * 9) / 10
        let letterW = floor(unitW)
        let tenRowW = letterW * 10 + gapX * 9
        let blockLeft = padX + floor((availW - tenRowW) / 2)
        let blockRight = blockLeft + tenRowW

        func tenColumnRow(y: CGFloat, h: CGFloat) -> [CGRect] {
            var rects: [CGRect] = []
            rects.reserveCapacity(10)
            var x = blockLeft
            for _ in 0..<10 {
                rects.append(CGRect(x: x, y: y, width: letterW, height: h))
                x += letterW + gapX
            }
            return rects
        }

        var result: [[CGRect]] = []
        var y = padY
        var rowIdx = 0

        func nextRowHeight() -> CGFloat {
            let h = (rowIdx == rowWeights.count - 1)
                ? max(20, padY + keysAvailH - y)
                : floor(usableH * (rowWeights[rowIdx] / totalRowW))
            rowIdx += 1
            return h
        }

        if hasNumberRow {
            let rh = nextRowHeight()
            result.append(tenColumnRow(y: y, h: rh))
            y += rh + gapY
        }

        do {
            let rh = nextRowHeight()
            result.append(tenColumnRow(y: y, h: rh))
            y += rh + gapY
        }

        do {
            let rh = nextRowHeight()
            let nineW = letterW * 9 + gapX * 8
            var x = blockLeft + floor((tenRowW - nineW) / 2)
            var rects: [CGRect] = []
            rects.reserveCapacity(9)
            for _ in 0..<9 {
                rects.append(CGRect(x: x, y: y, width: letterW, height: rh))
                x += letterW + gapX
            }
            result.append(rects)
            y += rh + gapY
        }

        do {
            let rh = nextRowHeight()
            let sevenW = letterW * 7 + gapX * 6
            let sideGap = gapX + sideExtraGap
            let lettersStartX = blockLeft + floor((tenRowW - sevenW) / 2)
            var rects: [CGRect] = []
            rects.reserveCapacity(9)
            rects.append(CGRect(x: blockLeft, y: y, width: max(20, lettersStartX - sideGap - blockLeft), height: rh))
            var x = lettersStartX
            for _ in 0..<7 {
                rects.append(CGRect(x: x, y: y, width: letterW, height: rh))
                x += letterW + gapX
            }
            let bsX = lettersStartX + sevenW + sideGap
            rects.append(CGRect(x: bsX, y: y, width: max(20, blockRight - bsX), height: rh))
            result.append(rects)
            y += rh + gapY
        }

        do {
            let rh = nextRowHeight()
            let totalW = bottomWeights.reduce(0, +)
            let usableW = tenRowW - gapX * CGFloat(bottomWeights.count - 1)
            var x = blockLeft
            var rects: [CGRect] = []
            rects.reserveCapacity(bottomWeights.count)
            for (idx, weight) in bottomWeights.enumerated() {
                let w = (idx == bottomWeights.count - 1)
                    ? max(20, blockRight - x)
                    : floor(usableW * (weight / totalW))
                rects.append(CGRect(x: x, y: y, width: w, height: rh))
                x += w + gapX
            }
            result.append(rects)
            y += rh + chinGap
        }

        if hasChin {
            let actualChinH = max(24, padY + availH - y)
            let defaultIconW: CGFloat = compactPhone ? 42 : 48
            let innerGap: CGFloat = compactPhone ? 6 : 8
            let totalCount = leftChinCount + rightChinCount
            let centerBuffer: CGFloat = (leftChinCount > 0 && rightChinCount > 0) ? innerGap * 2 : 0
            let maxFittedW = floor((tenRowW - innerGap * CGFloat(max(0, totalCount - 1)) - centerBuffer) / CGFloat(max(1, totalCount)))
            let iconW = max(24, min(defaultIconW, maxFittedW))
            var chinRects: [CGRect] = []
            var lx = blockLeft
            for _ in 0..<leftChinCount {
                chinRects.append(CGRect(x: lx, y: y, width: iconW, height: actualChinH))
                lx += iconW + innerGap
            }
            if rightChinCount > 0 {
                let totalRightW = CGFloat(rightChinCount) * iconW + CGFloat(rightChinCount - 1) * innerGap
                var rx = blockRight - totalRightW
                for _ in 0..<rightChinCount {
                    chinRects.append(CGRect(x: rx, y: y, width: iconW, height: actualChinH))
                    rx += iconW + innerGap
                }
            }
            result.append(chinRects)
        }

        return result
    }
}

/// Phone-style vertical left-sidebar symbol panel layout (opt-in via SymbolPanelStyle.sidebar).
struct SymbolPanelLayout {
    let tabRects: [CGRect]
    let itemRects: [CGRect]
    let bottomRects: [CGRect]

    init(in bounds: CGRect, tabCount: Int, itemCount: Int, columns: Int) {
        let compactPhone = bounds.width < 500
        let padX: CGFloat = compactPhone ? 6 : 10
        let padY: CGFloat = compactPhone ? 6 : 7
        let gap: CGFloat = compactPhone ? 4 : 6
        let tabGap: CGFloat = compactPhone ? 3 : 4
        let availW = max(120, bounds.width - padX * 2)
        let availH = max(100, bounds.height - padY * 2)

        let bottomH = max(36, min(48, floor(availH * 0.21)))
        let contentH = max(60, availH - bottomH - gap)
        let sidebarW: CGFloat = compactPhone ? 62 : 84
        let gridX = padX + sidebarW + gap
        let gridW = max(60, availW - sidebarW - gap)

        var tabs: [CGRect] = []
        let nTabs = max(1, tabCount)
        let tabStep = (contentH + tabGap) / CGFloat(nTabs)
        for i in 0..<nTabs {
            let top = floor(CGFloat(i) * tabStep)
            let bottom = (i == nTabs - 1) ? contentH : floor(CGFloat(i + 1) * tabStep) - tabGap
            tabs.append(CGRect(x: padX, y: padY + top, width: sidebarW, height: max(18, bottom - top)))
        }
        self.tabRects = tabs

        let cols = max(1, columns)
        let rows = max(1, (itemCount + cols - 1) / cols)
        let colStep = (gridW + gap) / CGFloat(cols)
        let rowStep = (contentH + gap) / CGFloat(rows)
        var items: [CGRect] = []
        items.reserveCapacity(itemCount)
        for idx in 0..<itemCount {
            let r = idx / cols
            let c = idx % cols
            let x0 = floor(CGFloat(c) * colStep)
            let x1 = (c == cols - 1) ? gridW : floor(CGFloat(c + 1) * colStep) - gap
            let y0 = floor(CGFloat(r) * rowStep)
            let y1 = (r == rows - 1) ? contentH : floor(CGFloat(r + 1) * rowStep) - gap
            items.append(CGRect(x: gridX + x0, y: padY + y0,
                                width: max(16, x1 - x0), height: max(16, y1 - y0)))
        }
        self.itemRects = items

        let botY = padY + contentH + gap
        let actualBotH = max(24, padY + availH - botY)
        var bottom: [CGRect] = [CGRect(x: padX, y: botY, width: sidebarW, height: actualBotH)]
        let rightWeights: [CGFloat] = [1.4, 3.8, 1.5, 1.7]
        let totalW = rightWeights.reduce(0, +)
        let usableW = gridW - gap * CGFloat(rightWeights.count - 1)
        var x = gridX
        for (idx, weight) in rightWeights.enumerated() {
            let w = (idx == rightWeights.count - 1)
                ? max(20, gridX + gridW - x)
                : floor(usableW * (weight / totalW))
            bottom.append(CGRect(x: x, y: botY, width: w, height: actualBotH))
            x += w + gap
        }
        self.bottomRects = bottom
    }
}
