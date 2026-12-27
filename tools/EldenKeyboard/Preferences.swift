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
    case digits = "数字"
    case symbols = "符号"
}
struct Shortcut: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var name = ""
    var key = "S"
    var command = true, shift = false, option = false, control = false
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
    var letters = Board.full
    var board = Board.full { didSet { if board == .touch || board == .full { letters = board } } }
    var traditional = false, punctuation = true, glide = true, autoSpace = true
    var numberRow = false, spaceCursor = true, alternate = true
    var delay = 0.38
    var fuzzy = Set<String>()
    var sounds = UserDefaults.standard.object(forKey: "KeySounds") as? Bool ?? true
    var haptics = UserDefaults.standard.object(forKey: "KeyHaptics") as? Bool ?? true
    var auto = UserDefaults.standard.object(forKey: "AutoShowOnFocus") as? Bool ?? true
    var supportsGlide: Bool { board == .full || board == .touch }
}

@MainActor final class KeyboardState: ObservableObject {
    private static func loadPreferences() -> Preferences {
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
    enum Strip { case normal, layouts, more }
    @Published var strip = Strip.normal
    @Published var prefs = KeyboardState.loadPreferences() {
        didSet {
            let defaults = UserDefaults.standard
            defaults.set(try? JSONEncoder().encode(prefs), forKey: "Typing.v2")
            defaults.set(prefs.auto, forKey: "AutoShowOnFocus")
            defaults.set(prefs.sounds, forKey: "KeySounds")
            defaults.set(prefs.haptics, forKey: "KeyHaptics")
            changed?(oldValue)
        }
    }
    @Published var raw = ""
    @Published var choices = [Suggestion]()
    @Published var page = 0
    @Published var panel = ""
    @Published var secure = false
    @Published var needsAccess = false
    @Published var requiresPosting = false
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
    var mode: TypingMode { secure ? .system : sourceMode }
    var canGlide: Bool { mode != .system && prefs.supportsGlide }
    var badge: String {
        switch sourceMode {
        case .english: return "EN"
        case .pinyin: return prefs.traditional ? "繁" : "中"
        case .system: return String(sourceName.prefix(3))
        }
    }
    var board: Board { secure ? .full : prefs.board }
    @Published private(set) var pageSize = 5
    func updatePageSize(for width: CGFloat) {
        let count = width < 610 ? 3 : width < 710 ? 4 : 5
        if count != pageSize {
            page = page * pageSize / count
            pageSize = count
        }
    }
    func clear() {
        if !raw.isEmpty { raw = "" }
        if !choices.isEmpty { choices = [] }
        if page != 0 { page = 0 }
    }
}

struct TopStrip: View {
    @ObservedObject var model: KeyboardState
    @Environment(\.accessibilityReduceMotion) var reduce
    let icons = [
        "键盘": "keyboard", "表情": "face.smiling", "选择": "selection.pin.in.out", "复制": "doc.on.doc",
        "粘贴": "doc.on.clipboard", "全选": "text.badge.checkmark", "撤销": "arrow.uturn.backward",
        "重做": "arrow.uturn.forward", "关闭标签": "xmark.rectangle", "剪切": "scissors", "滑行": "scribble", "设置": "gearshape",
        "收起": "keyboard.chevron.compact.down", "授权": "lock.open", "取消": "xmark.circle", "声音": "speaker.wave.2",
        "振动": "waveform",
    ]
    func tool(_ id: String) -> some View {
        let p = model.prefs
        let item = p.shortcuts.first { $0.id == id }
        let title =
            item?.name
            ?? (id == "模式"
                ? model.badge
                : id == "尺寸" ? model.size : id == "简繁" ? (p.traditional ? "繁" : "简") : id)
        let active =
            model.panel == id || (id == "Fn" && model.fn) || (id == "滑行" && p.glide && model.canGlide)
            || (id == "声音" && p.sounds) || (id == "振动" && p.haptics)
        return Button {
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
            .foregroundStyle(active || id == "授权" ? Color.accentColor : Color.primary)
            .background(active ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }.help(item.map { $0.name + " " + $0.description } ?? (id == "模式" ? "切换系统输入源 · " + model.sourceName : id)).accessibilityLabel(title)
            .disabled(
                (id == "滑行" && !model.canGlide) || (id == "简繁" && model.mode != .pinyin)
                    || (id == "Fn" && model.board != .full))
    }
    var body: some View {
        HStack(spacing: 4) {
            if !model.secure {
                Button {
                    model.strip = model.strip == .normal ? .more : .normal
                } label: {
                    Image(systemName: model.strip == .normal ? "ellipsis" : "chevron.backward")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 36, height: 34).contentShape(Rectangle())
                }.help(model.strip == .normal ? "更多" : "返回")
                Divider().frame(height: 18)
            }
            if model.secure {
                Image(systemName: "lock.fill").foregroundStyle(.secondary)
                Text("安全输入")
                Spacer()
                tool("尺寸")
            } else if model.strip == .layouts {
                ForEach(Board.allCases, id: \.self) { layout in
                    Button {
                        model.action?(layout.rawValue)
                    } label: {
                        Text(layout.rawValue).lineLimit(1).minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .foregroundStyle(layout == model.board ? Color.accentColor : Color.primary)
                            .background(layout == model.board ? Color.accentColor.opacity(0.15) : .clear,
                                        in: RoundedRectangle(cornerRadius: 10))
                            .contentShape(Rectangle())
                    }
                }
            } else if model.strip == .more {
                Button { model.action?("设置") } label: {
                    Label("设置", systemImage: "gearshape").frame(height: 34).padding(.horizontal, 8)
                        .contentShape(Rectangle())
                }
                Divider().frame(height: 18)
                tool("尺寸")
                tool("声音")
                tool("振动")
                tool("Fn")
                tool("键盘")
                Spacer(minLength: 0)
            } else if !model.raw.isEmpty {
                if model.requiresPosting {
                    Button("授权上屏") { model.action?("授权") }.foregroundStyle(Color.accentColor)
                        .fixedSize().help("在系统设置的辅助功能中允许 EldenKeyboard 输入文字")
                }
                Button(model.raw) { model.action?("原文") }.foregroundStyle(Color.accentColor)
                    .lineLimit(1).truncationMode(.head).frame(maxWidth: 120).help("输入原文")
                Divider().frame(height: 20)
                if model.loading {
                    ProgressView().controlSize(.small)
                } else if model.choices.isEmpty {
                    Text("继续拼写").foregroundStyle(.secondary)
                }
                ForEach(0..<model.pageSize, id: \.self) { n in
                    let i = model.page * model.pageSize + n
                    if model.choices.indices.contains(i) {
                        Button {
                            model.pick?(i)
                        } label: {
                            HStack(spacing: 3) {
                                Text(String(n + 1)).font(.caption2).foregroundStyle(.secondary)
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
                tool("取消")
            } else {
                if model.needsAccess { tool("授权") }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(model.prefs.order.filter { !model.prefs.hidden.contains($0) }, id: \.self) { id in
                            tool(id)
                        }
                    }.fixedSize()
                }.frame(height: 34)
            }
            Divider().frame(height: 18)
            tool("收起")
        }.buttonStyle(.plain).padding(.horizontal, 6)
            .animation(reduce ? nil : .easeOut(duration: 0.13), value: model.raw.isEmpty)
            .animation(reduce ? nil : .easeOut(duration: 0.13), value: model.strip)
    }
}

struct KeyboardSettings: View {
    @ObservedObject var model: KeyboardState
    @State private var tab = 0
    @State private var editing: Shortcut?
    var body: some View {
        VStack(spacing: 0) {
            Picker("设置", selection: $tab) {
                Text("键盘").tag(0)
                Text("书写").tag(1)
                Text("中文").tag(2)
                Text("快捷栏").tag(3)
            }.labelsHidden().pickerStyle(.segmented).frame(width: 360).padding()
            Form {
                switch tab {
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
                        Text("拖动键盘四角调节宽高，拖动键盘外侧的横条移动。内置文字和表情上屏需辅助功能权限，外接键盘始终使用系统输入源。").foregroundStyle(.secondary)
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
                        Text("中文模式下生效。空格选当前页首词，数字选词，回车输入拼音原文，Esc 取消。").foregroundStyle(.secondary)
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
                default:
                    Section {
                        Button("添加组合快捷键…", systemImage: "plus") { editing = Shortcut() }
                        Text("按以下顺序显示，超出宽度时可横向滚动。也可从菜单栏右键打开设置。").foregroundStyle(.secondary)
                    }
                    Section {
                        ForEach(model.prefs.order, id: \.self) { id in
                            let custom = model.prefs.shortcuts.first { $0.id == id }
                            HStack {
                                Toggle(
                                    custom.map { $0.name + "   " + $0.description } ?? id,
                                    isOn: Binding(
                                        get: { !model.prefs.hidden.contains(id) },
                                        set: {
                                            if $0 {
                                                model.prefs.hidden.remove(id)
                                            } else {
                                                model.prefs.hidden.insert(id)
                                            }
                                        })
                                ).toggleStyle(.checkbox)
                                Spacer()
                                if let custom {
                                    Button("编辑") { editing = custom }
                                    Button(role: .destructive) {
                                        var p = model.prefs
                                        p.order.removeAll { $0 == id }
                                        p.hidden.remove(id)
                                        p.shortcuts.removeAll { $0.id == id }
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
            .sheet(item: $editing) { shortcut in ShortcutEditor(model: model, draft: shortcut) }
    }
}

private struct ShortcutEditor: View {
    @ObservedObject var model: KeyboardState
    @State var draft: Shortcut
    @FocusState private var naming: Bool
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("组合快捷键").font(.headline)
            HStack {
                TextField("顶栏名称", text: $draft.name).textFieldStyle(.roundedBorder).focused($naming)
                Button {
                    naming = true
                    model.action?("输入名称")
                } label: {
                    Image(systemName: "keyboard")
                }.help("显示或隐藏触控键盘")
            }
            HStack {
                Toggle("⌃", isOn: $draft.control)
                Toggle("⌥", isOn: $draft.option)
                Toggle("⇧", isOn: $draft.shift)
                Toggle("⌘", isOn: $draft.command)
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
                    if let i = p.shortcuts.firstIndex(where: { $0.id == draft.id }) {
                        p.shortcuts[i] = draft
                    } else {
                        p.shortcuts.append(draft)
                        p.order.insert(draft.id, at: 0)
                    }
                    model.prefs = p
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(
                    draft.flags.isEmpty || draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(22).frame(width: 390).onDisappear { model.action?("结束命名") }
    }
}

enum KeyboardGeometry {
    enum Corner: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
        var left: Bool { self == .topLeft || self == .bottomLeft }
        var top: Bool { self == .topLeft || self == .topRight }
    }

    static func resized(_ frame: CGRect, corner: Corner, delta: CGPoint, in limit: CGRect) -> CGRect {
        let requested = CGSize(width: frame.width + (corner.left ? -delta.x : delta.x),
                               height: frame.height + (corner.top ? delta.y : -delta.y))
        let fitted = fit(requested, in: limit.size)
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

    static func fit(_ size: CGSize, in available: CGSize) -> CGSize {
        CGSize(
            width: min(available.width, max(530, size.width.rounded())),
            height: min(max(1, available.height - 2 * gripSize.height), max(240, size.height.rounded())))
    }
}
