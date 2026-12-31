// SPDX-License-Identifier: BSD-2-Clause-Patent
import SwiftUI

extension KeyboardState {
    enum HoldEvent { case gesture(Bool), activate, disappear }

    func handleHold(_ shortcut: Shortcut, button: UUID, event: HoldEvent) {
        let owner = shortcutPress.owner
        switch event {
        case .activate:
            if owner == .accessibility(button) {
                shortcutPress.finish()
            } else if case .gesture = owner {
                return
            } else {
                shortcutDown?(shortcut, .accessibility(button))
            }
        case .gesture(true):
            guard owner == nil else { return }
            shortcutDown?(shortcut, .gesture(button))
        case .gesture(false):
            if owner == .gesture(button) { shortcutPress.stop() }
        case .disappear:
            if owner == .gesture(button) || owner == .accessibility(button) { shortcutPress.stop() }
        }
    }
}

struct ShortcutButton<Content: View>: View {
    @ObservedObject var model: KeyboardState
    let shortcut: Shortcut
    @ViewBuilder let content: () -> Content
    @State private var buttonID = UUID()
    @GestureState private var holding = false

    private var isSystemDictation: Bool {
        shortcut.isVoice && model.prefs.resolvedVoiceEngine == .systemDictation
    }

    private var helpText: String {
        if shortcut.isVoice {
            switch model.prefs.resolvedVoiceEngine {
            case .tinyASR: return "按住使用 TinyASR 本机识别"
            case .systemDictation:
                return model.systemDictationActive ? "点按结束系统听写" : "点按开始系统听写"
            case .doubao:
                return "豆包语音 " + (shortcut.isHold ? "按住 " : "点按 ") + shortcut.description
            }
        }
        return shortcut.name + " " + (shortcut.isHold ? "按住 " : "点按 ") + shortcut.description
    }

    private var accessibilityTitle: String {
        if isSystemDictation {
            return model.systemDictationActive ? "结束听写" : "听写"
        }
        return (shortcut.isHold ? "按住" : "") + shortcut.name
    }

    private var holdButton: some View {
        let activated = model.shortcutPress.owner == .accessibility(buttonID)
        let fill: Color = holding || activated ? Color.accentColor.opacity(0.28) : .clear
        let drag = DragGesture(minimumDistance: 0).updating($holding) { value, held, _ in
            held = hypot(value.translation.width, value.translation.height) < 20
        }
        .onEnded { value in
            guard model.shortcutPress.owner == .gesture(buttonID),
                  hypot(value.translation.width, value.translation.height) < 20 else { return }
            model.shortcutPress.finish()
        }
        return content().contentShape(Rectangle())
            .background(fill, in: RoundedRectangle(cornerRadius: 9))
            .simultaneousGesture(drag)
            .onChange(of: holding) { _, pressed in
                model.handleHold(shortcut, button: buttonID, event: .gesture(pressed))
            }
            .onDisappear { model.handleHold(shortcut, button: buttonID, event: .disappear) }
            .help(helpText)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityValue(Text(activated ? "已按住" : "已松开"))
            .accessibilityHint(Text(activated ? "再次激活以松开" : "激活以按住，再次激活以松开"))
            .accessibilityAction {
                model.handleHold(shortcut, button: buttonID, event: .activate)
            }
    }

    var body: some View {
        Group {
            if shortcut.isHold {
                holdButton
            } else if isSystemDictation {
                Button { model.shortcutDown?(shortcut, nil) } label: { content().contentShape(Rectangle()) }
                    .help(helpText)
                    .accessibilityValue(Text(model.systemDictationActive ? "听写进行中" : "空闲"))
                    .accessibilityHint(Text(model.systemDictationActive ? "点按结束 macOS 系统听写" : "点按开始 macOS 系统听写"))
            } else {
                Button { model.shortcutDown?(shortcut, nil) } label: { content().contentShape(Rectangle()) }
                    .help(helpText)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityTitle)
    }
}

struct ShortcutPad: View {
    @ObservedObject var model: KeyboardState
    var body: some View {
        GeometryReader { geo in
            let columns = min(6, max(3, Int(geo.size.width / 128)))
            let rows = (12 + columns - 1) / columns
            let height = max(52, min(112, (geo.size.height - 16 - CGFloat(rows - 1) * 8) / CGFloat(rows)))
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 8) {
                    ForEach(model.prefs.shortcuts) { item in
                        ShortcutButton(model: model, shortcut: item) {
                            VStack(spacing: 3) {
                                Text(item.name).font(.system(size: 16, weight: .medium))
                                Text((item.isHold ? "按住 " : "") + item.description)
                                    .font(.system(size: 13)).foregroundStyle(.secondary)
                            }
                            .lineLimit(1).minimumScaleFactor(0.7).padding(.horizontal, 5)
                            .frame(maxWidth: .infinity).frame(height: height)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.10)))
                        }
                    }
                }.padding(8)
            }.scrollBounceBehavior(.basedOnSize)
            .overlay {
                if model.prefs.shortcuts.isEmpty { Text("点上方「添加」创建快捷键") }
            }
        }
    }
}

struct ShortcutConfiguration: View {
    @ObservedObject var model: KeyboardState
    var body: some View {
        Section("语音输入") {
            Picker("语音引擎", selection: Binding(get: { model.prefs.resolvedVoiceEngine },
                                              set: { model.prefs.resolvedVoiceEngine = $0 })) {
                Text("豆包").tag(VoiceEngine.doubao)
                Text("本机识别").tag(VoiceEngine.tinyASR)
                Text("系统听写").tag(VoiceEngine.systemDictation)
            }.pickerStyle(.segmented)
            switch model.prefs.resolvedVoiceEngine {
            case .tinyASR:
                SpeechPackPicker(language: Binding(get: { model.prefs.speechLanguage ?? "auto" },
                                                  set: { model.prefs.speechLanguage = $0 }))
            case .systemDictation:
                HStack {
                    Text("点按开始或结束，沿用 macOS 听写设置且不切换输入法。")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("打开系统听写设置…") { model.action?("听写设置") }
                }
            case .doubao:
                let voice = model.prefs.voiceShortcut
                HStack {
                    Text((voice.isHold ? "按住说话" : "点按触发") + "   " + voice.description)
                    Spacer()
                    Button("配置语音…") { model.editing = voice }
                }
                Text("仅顶栏「语音」自动切换到豆包。下方按钮直接作用于当前应用。").foregroundStyle(.secondary)
            }
        }
        Section("快捷键面板") {
            Button("添加组合快捷键…", systemImage: "plus") { model.editing = Shortcut() }
            Text("勾选可同时显示在顶栏。拖动面板上下滚动，点击箭头调整按钮顺序。").foregroundStyle(.secondary)
            ForEach(model.prefs.shortcuts) { item in
                HStack {
                    Toggle(item.name, isOn: Binding(
                        get: { model.prefs.order.contains(item.id) && !model.prefs.hidden.contains(item.id) },
                        set: { pinned in
                            var p = model.prefs
                            if pinned {
                                if !p.order.contains(item.id) { p.order.insert(item.id, at: 0) }
                                p.hidden.remove(item.id)
                            } else { p.hidden.insert(item.id) }
                            model.prefs = p
                        }
                    )).toggleStyle(.checkbox).lineLimit(1)
                    Text((item.isHold ? "按住 " : "") + item.description).foregroundStyle(.secondary)
                    Spacer()
                    Button("编辑") { model.editing = item }
                    ForEach([-1, 1], id: \.self) { delta in
                        let i = model.prefs.shortcuts.firstIndex(of: item) ?? 0
                        Button {
                            model.prefs.shortcuts.swapAt(i, i + delta)
                        } label: { Image(systemName: delta < 0 ? "chevron.up" : "chevron.down") }
                        .disabled(!model.prefs.shortcuts.indices.contains(i + delta))
                    }
                    Button(role: .destructive) { model.prefs.removeShortcut(item.id) } label: {
                        Image(systemName: "trash")
                    }.help("删除快捷键")
                }
            }
        }
    }
}
