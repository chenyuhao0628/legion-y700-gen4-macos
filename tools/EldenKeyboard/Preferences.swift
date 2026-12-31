import Carbon
// SPDX-License-Identifier: BSD-2-Clause-Patent
import SwiftUI

enum TypingMode: String, Codable, CaseIterable {
    case system = "系统"
    case pinyin = "中文"
    case english = "英文"

    static func resolve(id: String, language: String) -> Self {
        let name = id.lowercased()
        if name.contains("pinyin") || name.hasSuffix(".itabc") { return .pinyin }
        if name.hasPrefix("com.apple.keylayout.") &&
            (language.hasPrefix("en") || ["com.apple.keylayout.abc", "com.apple.keylayout.us"].contains(name)) {
            return .english
        }
        return .system
    }
}
enum Board: String, Codable, CaseIterable {
    case full = "完整键盘"
    case touch = "触屏全拼"
    case nine = "九宫格"
    case digits = "数字"
    case symbols = "符号"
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

struct Preferences: Codable, Equatable {
    static let tools = [
        "模式", "键盘", "表情", "选择", "复制", "粘贴", "全选", "撤销", "尺寸", "声音", "振动", "Fn", "关闭标签", "剪切", "重做", "简繁", "滑行", "设置",
    ]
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

    func toolbarLayouts(compact: Bool) -> [Board] {
        // Hiding the tab leaves the current layout and its return path intact.
        guard self[showsTool: Board.nine.rawValue] else { return board == qwerty ? [] : [qwerty] }
        return compact ? [board == .nine ? qwerty : .nine] : [qwerty, .nine]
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
    }
    var letters = Board.full
    // Optional so existing Typing.v2 preferences decode without a migration.
    private var lastQwerty: Board?
    var qwerty: Board { (letters == .touch || (letters == .nine && lastQwerty == .touch)) ? .touch : .full }
    var board = Board.full {
        didSet {
            if board == .nine && (letters == .touch || letters == .full) { lastQwerty = letters }
            if board == .touch || board == .full || board == .nine { letters = board }
        }
    }
    var traditional = false, punctuation = true, glide = true, autoSpace = true
    var numberRow = false, spaceCursor = true, alternate = true
    var delay = 0.38
    var fuzzy = Set<String>()
    var sounds = UserDefaults.standard.object(forKey: "KeySounds") as? Bool ?? true
    var haptics = UserDefaults.standard.object(forKey: "KeyHaptics") as? Bool ?? true
    var auto = UserDefaults.standard.object(forKey: "AutoShowOnFocus") as? Bool ?? true
    // Switching temporarily to numbers or symbols should not move the keys.
    var usesNineSize: Bool {
        board == .nine || ((board == .digits || board == .symbols) && letters == .nine)
    }
    var supportsGlide: Bool { board == .full || board == .touch }
}

@MainActor final class KeyboardState: ObservableObject {
    private static func loadPreferences() -> Preferences {
        var p = savedPreferences()
        p.addStarterKeys()
        return p
    }
    private static func savedPreferences() -> Preferences {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: "Typing.v2"),
           let prefs = try? JSONDecoder().decode(Preferences.self, from: data) { return prefs }
        guard let data = defaults.data(forKey: "Typing.v1"),
              var old = try? JSONDecoder().decode(Preferences.self, from: data) else { return Preferences() }
        // Move only the unchanged default toolbar. Preserve a user's pinned actions.
        if old.order == Preferences.tools && old.hidden == Preferences.oldHidden {
            old.hidden = Preferences().hidden
        }
        return old
    }
    // A preview has its own output and does not persist layout changes.
    @Published var previewText: String?
    @Published var shortcutNotice: String?
    @Published var settingsTab = 0
    @Published var editing: Shortcut?
    let shortcutPress = ShortcutPress()
    var shortcutDown: ((Shortcut, ShortcutPress.Owner?) -> Void)?
    var showPad: ((Bool) -> Void)?
    var showMore: (@MainActor (Bool) -> Void)?
    @Published var spellings = [String]()
    @Published var spelling: String?
    var filterSpelling: ((String?) -> Void)?
    enum Strip { case normal, layouts, more }
    @Published var strip = Strip.normal {
        didSet {
            if oldValue != strip, (oldValue == .more) != (strip == .more) {
                showMore?(strip == .more)
            }
        }
    }
    @Published var prefs = KeyboardState.loadPreferences() {
        didSet {
            defer { changed?(oldValue) }
            guard previewText == nil else { return }
            let defaults = UserDefaults.standard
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
        return sourceMode
    }
    var usesNineSize: Bool { !secure && prefs.usesNineSize }
    var showsNumberPad: Bool { board == .digits && prefs.letters == .nine && panel.isEmpty }
    var showsLayoutSwitch: Bool {
        !secure && strip != .layouts && raw.isEmpty && panel.isEmpty
    }
    var showsMoreButton: Bool {
        !secure && panel != "快捷键" && previewText == nil && !(usesNineSize && !raw.isEmpty)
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
    var board: Board { secure ? .full : prefs.board }
    @Published private(set) var pageSize = 5
    @Published private(set) var toolbarWidth: CGFloat = 0
    func updatePageSize(for width: CGFloat) {
        let count = width < 420 ? 2 : width < 610 ? 3 : width < 710 ? 4 : 5
        if count != pageSize {
            page = page * pageSize / count
            pageSize = count
        }
        updateToolbarWidth(max(0, width - 40))
    }
    func updateToolbarWidth(_ width: CGFloat) {
        let clamped = max(0, width.rounded())
        if toolbarWidth != clamped {
            toolbarWidth = clamped
        }
    }
    func toolbarLayouts(for stripWidth: CGFloat? = nil) -> [Board] {
        guard showsLayoutSwitch else { return [] }
        let width = stripWidth ?? toolbarWidth
        let compact = TopStripLayout.shouldUseCompactLayouts(
            stripWidth: width, pageSize: pageSize, needsAccess: needsAccess, isPreview: previewText != nil
        )
        return prefs.toolbarLayouts(compact: compact)
    }
    func topStripLayout(for stripWidth: CGFloat? = nil) -> TopStripLayout {
        let width = stripWidth ?? toolbarWidth
        let layouts = toolbarLayouts(for: width)
        return TopStripLayout.compute(
            availableWidth: width,
            prefs: prefs,
            badge: badge,
            sizeTitle: size,
            showsMoreButton: showsMoreButton,
            showsLayoutSwitch: showsLayoutSwitch,
            layoutCount: layouts.count,
            showsVoice: showsLayoutSwitch && prefs[showsTool: Shortcut.voice.id],
            needsAccess: needsAccess,
            isPreview: previewText != nil
        )
    }
    func moreMenuSections(for stripWidth: CGFloat? = nil) -> MoreMenuSections {
        let layout = topStripLayout(for: stripWidth)
        return MoreMenuSections.build(overflowTools: layout.overflowTools, usesNineSize: usesNineSize)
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
    @ViewBuilder func tool(_ id: String) -> some View {
        let p = model.prefs
        let title = (id == "模式"
                ? model.badge
                : id == "尺寸" ? model.size : id == "简繁" ? (p.traditional ? "繁" : "简") : id)
        let active =
            model.panel == id || (id == "Fn" && model.fn) || (id == "滑行" && p.glide && model.canGlide)
            || (id == "声音" && p.sounds) || (id == "振动" && p.haptics)
        if let item = p.shortcuts.first(where: { $0.id == id }) {
            ShortcutButton(model: model, shortcut: item) {
                Text(item.name).font(.system(size: 14, weight: .medium)).lineLimit(1).truncationMode(.tail)
                    .padding(.horizontal, 5)
                    .frame(minWidth: TopStripLayout.minToolWidth, minHeight: 32)
            }
        } else {
            Button {
                model.action?(id)
            } label: {
                Group {
                    if let symbol = TopStripLayout.icons[id] {
                        Image(systemName: symbol).font(.system(size: 16, weight: .medium))
                    } else {
                        Text(title).font(.system(size: 14, weight: .medium)).lineLimit(1).padding(.horizontal, 5)
                    }
                }
                .frame(minWidth: TopStripLayout.minToolWidth, minHeight: 32)
                .foregroundStyle(active || id == "授权" ? Color.accentColor : ink)
                .background(active ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
            }.help(id == "模式" ? "切换系统输入源 " + model.sourceName : id).accessibilityLabel(title)
                .disabled(
                    (id == "滑行" && !model.canGlide) || (id == "简繁" && model.mode != .pinyin)
                        || (id == "Fn" && model.board != .full))
        }
    }
    private func layoutSwitch(_ layouts: [Board]) -> some View {
        HStack(spacing: 2) {
            ForEach(layouts, id: \.self) { layout in
                let selected = model.board == layout || (layout == .nine && model.showsNumberPad)
                Button {
                    if model.board != layout { model.action?(layout.rawValue) }
                } label: {
                    Text(layout == .touch ? "全拼" : layout == .full ? "全键盘" : "九宫格")
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                        .frame(width: 58, height: 30)
                        .foregroundStyle(selected ? Color.accentColor : ink)
                        .background(selected ? Color.accentColor.opacity(0.16) : .clear,
                                    in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }.help(layout.rawValue)
                    .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.padding(2).background(toolBackground, in: RoundedRectangle(cornerRadius: 10))
            .fixedSize()
    }

    var body: some View {
        GeometryReader { geo in
            let stripWidth = geo.size.width > 0 ? geo.size.width : model.toolbarWidth
            let layouts = model.toolbarLayouts(for: stripWidth)
            let layout = model.topStripLayout(for: stripWidth)
            HStack(spacing: TopStripLayout.itemSpacing) {
                if model.showsMoreButton {
                    Button {
                        model.strip = model.strip == .normal ? .more : .normal
                    } label: {
                        Image(systemName: model.strip == .layouts ? "chevron.backward" : "ellipsis")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: TopStripLayout.moreButtonWidth, height: 34)
                            .foregroundStyle(model.strip == .more ? Color.accentColor : ink)
                            .background(model.strip == .more ? Color.accentColor.opacity(0.14) : .clear,
                                        in: RoundedRectangle(cornerRadius: 9))
                            .contentShape(Rectangle())
                    }
                    .help(model.strip == .layouts ? "返回" : (model.strip == .more ? "收起更多" : "更多"))
                    .accessibilityLabel(model.strip == .layouts ? "返回" : "更多")
                    Divider().frame(height: 18)
                }
                if model.showsLayoutSwitch {
                    if !layouts.isEmpty { layoutSwitch(layouts) }
                    if model.prefs[showsTool: Shortcut.voice.id] {
                        ShortcutButton(model: model, shortcut: model.prefs.voiceShortcut) {
                            HStack(spacing: 3) {
                                if !model.usesNineSize { Image(systemName: "mic.fill") }
                                Text(model.prefs.voiceButtonTitle)
                            }.font(.system(size: 13, weight: .medium))
                                .frame(width: TopStripLayout.voiceButtonWidth, height: 32)
                                .background(toolBackground, in: RoundedRectangle(cornerRadius: 9))
                        }
                    }
                    Button { model.action?("快捷键") } label: {
                        Text("快捷键").font(.system(size: 13, weight: .medium))
                            .frame(width: TopStripLayout.shortcutButtonWidth, height: 32)
                            .background(toolBackground, in: RoundedRectangle(cornerRadius: 9))
                            .contentShape(Rectangle())
                    }.help("打开组合快捷键")
                }
                if model.secure {
                    Image(systemName: "lock.fill").foregroundStyle(.secondary)
                    Text("安全输入")
                    Spacer(minLength: 0)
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
                } else if model.strip == .layouts {
                    ForEach(Board.allCases, id: \.self) { layout in
                        Button {
                            model.action?(layout.rawValue)
                        } label: {
                            Text(model.usesNineSize && layout == .touch ? "全拼" :
                                 model.usesNineSize && layout == .full ? "完整" : layout.rawValue)
                                .lineLimit(1).minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity, minHeight: 34)
                                .foregroundStyle(layout == model.board ? Color.accentColor : ink)
                                .background(layout == model.board ? Color.accentColor.opacity(0.15) : .clear,
                                            in: RoundedRectangle(cornerRadius: 10))
                                .contentShape(Rectangle())
                        }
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
                    Spacer(minLength: 0)
                    Text(previewHint)
                        .foregroundStyle(model.usesNineSize ? ink : Color.secondary).lineLimit(1).minimumScaleFactor(0.8)
                } else {
                    if model.needsAccess { tool("授权") }
                    if layout.visibleTools.isEmpty {
                        Spacer(minLength: 0)
                    } else {
                        HStack(spacing: TopStripLayout.toolSpacing) {
                            ForEach(layout.visibleTools, id: \.self) { id in
                                tool(id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: 34)
                    }
                }
                Divider().frame(height: 18)
                if model.previewText == nil {
                    tool("收起")
                } else {
                    Button { model.action?("退出试打") } label: {
                        Text("退出").frame(width: TopStripLayout.exitPreviewWidth, height: 32).contentShape(Rectangle())
                    }.help("退出试打").accessibilityLabel("退出试打")
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(ink)
            .padding(.horizontal, TopStripLayout.horizontalPadding)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
            .animation(reduce ? nil : .easeOut(duration: 0.13), value: model.raw.isEmpty)
            .animation(reduce ? nil : .easeOut(duration: 0.13), value: model.strip)
        }
    }

    private var previewHint: String {
        if model.showsNumberPad { return model.pageSize == 2 ? "数字" : "数字键盘" }
        if model.board == .nine { return model.pageSize == 2 ? "试打" : "64426 → 你好" }
        if model.board == .full { return "nihao → 你好" }
        return "点「九宫格」返回"
    }
}

struct KeyboardSettings: View {
    @ObservedObject var model: KeyboardState

    private func toolbarToggle(_ id: String, title: String? = nil) -> some View {
        Toggle(title ?? id, isOn: $model.prefs[showsTool: id]).toggleStyle(.checkbox)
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
                }.labelsHidden().pickerStyle(.segmented).frame(width: 420).padding()
            } else {
                Text("试打配置 · 仅本次预览有效").padding()
            }
            Form {
                switch model.settingsTab {
                case 0:
                    Section("输入") {
                        LabeledContent("系统输入源") {
                            Button(model.sourceName) { model.action?("模式") }.help("切换系统输入源")
                        }
                        Picker("默认布局", selection: $model.prefs.board) {
                            ForEach(Board.allCases, id: \.self) { Text($0.rawValue) }
                        }
                        Toggle("触屏全拼显示数字行", isOn: $model.prefs.numberRow).disabled(model.board != .touch)
                        Toggle("聚焦输入框时自动显示", isOn: $model.prefs.auto)
                        HStack {
                            Button("打开辅助功能设置…") { model.action?("授权") }
                            Spacer()
                            Button(model.restarting ? "正在重启…" : "重启输入法", systemImage: "arrow.clockwise") {
                                model.action?("重启输入法")
                            }
                            .disabled(model.restarting)
                            .help("重新启动触控键盘并检查辅助功能权限，保留当前设置")
                        }
                        Text("拖动顶栏或键盘外侧横条移动位置，拖动四角调节宽高。内置文字和表情上屏需辅助功能权限，外接键盘始终使用系统输入源。").foregroundStyle(.secondary)
                    }
                    Section("按键反馈") {
                        Toggle("按键音", isOn: $model.prefs.sounds)
                        Toggle("触感反馈", isOn: $model.prefs.haptics)
                    }
                case 1:
                    Section("手势") {
                        Toggle("滑行输入", isOn: $model.prefs.glide).disabled(!model.canGlide)
                        Toggle("英文滑行选词后添加空格", isOn: $model.prefs.autoSpace).disabled(
                            model.mode != .english || !model.canGlide || !model.prefs.glide)
                        Toggle("在空格键上横滑移动光标", isOn: $model.prefs.spaceCursor)
                        Text("在中文或英文的完整、触屏布局上连续划过字母，再点选候选。按住修饰键或长按出符号后不会触发滑行。").foregroundStyle(.secondary)
                    }
                    Section("长按") {
                        Toggle("长按输入键角符号", isOn: $model.prefs.alternate)
                        Slider(value: $model.prefs.delay, in: 0.25...0.8, step: 0.05) {
                            Text("等待 \(Int((model.prefs.delay*1000).rounded())) 毫秒")
                        }.disabled(!model.prefs.alternate)
                    }
                case 2:
                    Section("内置拼音") {
                        Toggle("输出繁体中文", isOn: $model.prefs.traditional)
                        Toggle("使用中文标点", isOn: $model.prefs.punctuation)
                        Text("全拼用数字选词。九宫格用 2–9 输入拼音，点左侧读音筛选，回车输入数字原文。空格选当前页首词。").foregroundStyle(.secondary)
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
                    Section("顶栏入口") {
                        toolbarToggle(Board.nine.rawValue)
                        toolbarToggle(Shortcut.voice.id, title: model.prefs.voiceButtonTitle)
                        Text("取消勾选只隐藏入口，保留当前布局和语音快捷键。").foregroundStyle(.secondary)
                    }
                    Section {
                        Button("添加组合快捷键…", systemImage: "plus") { model.editing = Shortcut() }
                        Text("按以下顺序在顶栏显示，放不下的按钮自动收进「更多」菜单。也可从菜单栏右键打开设置。").foregroundStyle(.secondary)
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
            }.formStyle(.grouped)
        }.frame(minWidth: 480, idealWidth: 540, minHeight: 410, idealHeight: 510)
            .sheet(item: $model.editing) { shortcut in ShortcutEditor(model: model, draft: shortcut) }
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

enum PanelSizePreset: Int, CaseIterable {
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

    func size(for vf: CGSize, nine: Bool) -> CGSize {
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

struct PanelSizing {
    var preset: PanelSizePreset
    var custom: CGSize?
    var usingCustom: Bool
    var title: String { usingCustom && custom != nil ? "自定" : preset.title }

    init(nine: Bool, defaults: UserDefaults = .standard) {
        let prefix = nine ? "NineKey" : ""
        preset = PanelSizePreset(rawValue: defaults.object(forKey: prefix + "PanelSize") as? Int ?? 1) ?? .standard
        custom = defaults.string(forKey: prefix + "CustomPanelSize").map(NSSizeFromString)
        usingCustom = defaults.bool(forKey: prefix + "UsesCustomSize") && custom != nil
    }

    func save(nine: Bool, defaults: UserDefaults = .standard) {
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

enum KeyboardGeometry {
    enum Corner: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
        var left: Bool { self == .topLeft || self == .bottomLeft }
        var top: Bool { self == .topLeft || self == .topRight }
    }

    static func resized(_ frame: CGRect, corner: Corner, delta: CGPoint, in limit: CGRect,
                        nine: Bool = false, previewHeight: CGFloat = 0) -> CGRect {
        let requested = CGSize(width: frame.width + (corner.left ? -delta.x : delta.x),
                               height: frame.height + (corner.top ? delta.y : -delta.y))
        let fitted = fit(requested, in: limit.size, nine: nine, previewHeight: previewHeight)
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
                    previewHeight: CGFloat = 0) -> CGSize {
        CGSize(
            width: min(available.width, max(nine ? 384 : 530, size.width.rounded())),
            height: min(max(1, available.height - 2 * gripSize.height),
                        max((nine ? 300 : 240) + previewHeight, size.height.rounded())))
    }

    static func moved(_ frame: CGRect, delta: CGPoint, in limit: CGRect) -> CGPoint {
        let maxX = max(limit.minX, limit.maxX - frame.width)
        let maxY = max(limit.minY, limit.maxY - frame.height)
        return CGPoint(
            x: max(limit.minX, min(frame.minX + delta.x, maxX)),
            y: max(limit.minY, min(frame.minY + delta.y, maxY))
        )
    }

    static func morePanelFrame(size: CGSize, anchor: CGRect, keyboard: CGRect, in limit: CGRect) -> CGRect {
        let width = min(max(1, size.width), max(1, limit.width))
        let height = min(max(1, size.height), max(1, limit.height))
        let maxX = max(limit.minX, limit.maxX - width)
        let maxY = max(limit.minY, limit.maxY - height)
        let x = max(limit.minX, min(anchor.minX, maxX))
        let aboveY = keyboard.maxY + 8
        let preferredY = (aboveY + height <= limit.maxY) ? aboveY : (anchor.minY - 6 - height)
        let y = max(limit.minY, min(preferredY, maxY))
        return CGRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
    }

    static func frame(size: CGSize, bottomCenter: CGPoint, in limit: CGRect) -> CGRect {
        CGRect(x: max(limit.minX, min(bottomCenter.x - size.width / 2, limit.maxX - size.width)),
               y: max(limit.minY, min(bottomCenter.y, limit.maxY - size.height)),
               width: size.width, height: size.height)
    }
}
