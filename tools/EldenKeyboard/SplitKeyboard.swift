// SPDX-License-Identifier: BSD-2-Clause-Patent
import SwiftUI

struct SplitSettings: View {
    @ObservedObject var model: KeyboardState
    private var scope: String { model.geometryLayout + "." }
    @State private var right = false
    @State private var revision = 0
    private func dimension(_ key: String, _ fallback: Double) -> Binding<Double> {
        let prefs = kEldenKeyboardDefaults
        let side = right ? "Right" : "Left"
        let name = key.replacingOccurrences(of:"Width",with:side+"Width").replacingOccurrences(of:"Height",with:side+"Height")
        return Binding(get:{
            WingGeometry.value(in: prefs, scope: scope, sideKey: name, commonKey: key) ?? fallback
        },set:{ value in
            prefs.set(value,forKey:scope+name)
            model.geometryChanged?()
            revision += 1
        })
    }
    func slider(_ title:String, _ binding:Binding<Double>, _ limits:ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(width:80,alignment:.leading)
            Slider(value:binding, in:limits, step:1)
            Text("\(Int(binding.wrappedValue.rounded()))%").monospacedDigit().frame(width:52)
        }
    }
    var body:some View {
        Section("分体键盘尺寸") {
            Picker("调整区域",selection:$right) {
                Text("左侧").tag(false)
                Text("右侧").tag(true)
            }.pickerStyle(.segmented)
            let _ = revision
            Group {
                slider("横屏宽度",dimension("LandscapeWidth",36),27...49)
                slider("横屏高度",dimension("LandscapeHeight",43),30...63)
                slider("竖屏宽度",dimension("PortraitWidth",46),36...49)
                slider("竖屏高度",dimension("PortraitHeight",31),22...53)
            }
            Button("恢复两侧默认大小和位置") {
                for orientation in ["Landscape","Portrait"] {
                    for side in ["Left","Right"] {
                        let prefix = scope + orientation + side
                        let portrait = orientation == "Portrait"
                        let prefs = kEldenKeyboardDefaults
                        prefs.set(portrait ? 46 : 36, forKey: prefix+"Width")
                        prefs.set(portrait ? 31 : 43, forKey: prefix+"Height")
                        prefs.set(0, forKey: prefix+"Inset")
                        prefs.set(0, forKey: prefix+"Bottom")
                    }
                }
                model.geometryChanged?()
                revision += 1
            }
        }
    }
}
struct SplitStrip: View {
    @ObservedObject var model: KeyboardState
    let right: Bool
    @State private var toolbar = false
    @Environment(\.colorScheme) private var scheme
    private var fill: Color {
        switch model.activeTheme.spec.material {
        case .transparent:
            return Color(white: scheme == .dark ? 0.08 : 1.0).opacity(0.22)
        case .frosted:
            return Color(white: 0.16).opacity(0.92)
        case .solid:
            return Color(white: 0.96).opacity(0.96)
        case .glass:
            return scheme == .dark ? Color(white: 0.18).opacity(0.86) : Color.white.opacity(0.88)
        }
    }
    private var barBorder: Color {
        let isDark = model.activeTheme.spec.material == .frosted || scheme == .dark
        return isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)
    }
    @ViewBuilder func side(_ right:Bool, width:CGFloat, dismiss: Bool = false) -> some View {
        let strip=TopStrip(model:model)
        HStack(spacing:3) {
            if !model.raw.isEmpty {
                let half=(model.pageSize+1)/2
                if !right {
                    if model.board == .nine {
                        Menu(model.commitHint ?? model.spelling ?? model.spellings.first ?? "拼音") {
                            Button("全部读音") { model.filterSpelling?(nil) }
                            ForEach(model.spellings,id:\.self) { spelling in
                                Button(spelling) { model.filterSpelling?(spelling) }
                            }
                            Button("输入原始数字") { model.action?("原文") }
                        }.menuStyle(.borderlessButton).frame(width:min(92,width*0.32))
                    } else {
                        Button(model.commitHint ?? model.raw){model.action?("原文")}
                            .lineLimit(1).truncationMode(.head).frame(maxWidth:width*0.31).foregroundStyle(Color.accentColor)
                    }
                    if model.choices.isEmpty { Text(model.restartDigits ? "请重输" : "继续拼写").font(.caption) }
                }
                ForEach(0..<model.pageSize,id:\.self){ n in
                    let i=model.page*model.pageSize+n
                    if (n>=half)==right && model.choices.indices.contains(i) {
                        Button {model.pick?(i)} label:{
                            Text(model.choices[i].text).lineLimit(1).minimumScaleFactor(0.62)
                                .font(.system(size:19,weight:n==0 ? .bold:.medium))
                                .frame(maxWidth:.infinity,minHeight:40)
                                .background(Color.accentColor.opacity(n==0 ? 0.18:0.04),in:RoundedRectangle(cornerRadius:9))
                                .contentShape(Rectangle())
                        }
                    }
                }
                if right {
                    Button("‹"){model.page-=1}.disabled(model.page==0).frame(width:32)
                    Button("›"){model.page+=1}.disabled((model.page+1)*model.pageSize>=model.choices.count).frame(width:32)
                    strip.tool("取消")
                }
            } else if !right, model.board == .symbols, let hint = model.commitHint {
                Text(hint).font(.system(size:16,weight:.medium))
            } else if right, let notice = model.shortcutNotice {
                Text(notice).font(.system(size: 14, weight: .medium))
                    .lineLimit(2).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity)
            } else if right {
                Spacer(minLength: 0)
                if model.needsAccess { strip.tool("授权") }
                if width >= 190 { strip.tool("复制") }
                if width >= 150 { strip.tool("粘贴") }
                strip.tool("设置")
                if dismiss { strip.tool("收起") }
            } else {
                Button {toolbar = true} label:{Image(systemName:"ellipsis").frame(width:38,height:36).contentShape(Rectangle())}
                LayoutMenu(model: model)
                if width > 224 { strip.tool("表情") }
                if width > 272 { strip.tool("选择") }
                if width > 324 { strip.tool("撤销") }
                Spacer(minLength:0)

            }
        }
        .padding(.horizontal, 6)
        .frame(width: width, height: 42)
        .background(fill, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(barBorder, lineWidth: 0.5))
    }
    var body:some View {
        GeometryReader { proxy in
            let dismiss = right && (model.manuallyShown || model.secure || !model.prefs.auto || model.needsAccess)
            let width = max(0, proxy.size.width - 12)
            let strip = TopStrip(model:model)
            let wrapsOuter = model.secure || !model.panel.isEmpty || (!right && toolbar && model.raw.isEmpty)
            HStack(spacing: 4) {
                Group {
                    if model.secure {
                        HStack {
                            Label("安全输入", systemImage:"lock.fill")
                            if dismiss { Spacer(minLength: 0); strip.tool("收起") }
                        }
                        .padding(.horizontal, 8)
                    } else if !model.panel.isEmpty {
                        HStack {
                            if !right {
                                Button("返回") { model.action?("返回") }.frame(width:62,height:40)
                                Text(model.shortcutNotice ?? model.panel).lineLimit(1)
                            } else {
                                if model.panel == "快捷键" {
                                    Button("添加"){model.action?("添加快捷键")}
                                    Button("配置"){model.action?("配置快捷键")}
                                }
                                strip.tool("设置")
                                if dismiss { strip.tool("收起") }
                            }
                        }
                        .padding(.horizontal, 6)
                    } else if !right && toolbar && model.raw.isEmpty {
                        HStack {
                            Button {toolbar=false} label:{Image(systemName:"chevron.backward").frame(width:36,height:40).contentShape(Rectangle())}
                            ScrollView(.horizontal,showsIndicators:false) {
                                HStack {
                                    Button("快捷键"){toolbar=false;model.action?("快捷键")}
                                    if model.prefs[showsTool: Shortcut.voice.id] {
                                        ShortcutButton(model:model,shortcut:model.prefs.voiceShortcut) {
                                            Text(model.prefs.voiceButtonTitle).frame(height:38)
                                        }
                                    }
                                    ForEach(model.prefs.order.filter {model.prefs[showsTool:$0]},id:\.self){id in
                                        strip.tool(id)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 6)
                    } else {
                        side(right, width: width, dismiss: dismiss)
                    }
                }
                .frame(width: width, height: 42)
                .background(wrapsOuter ? fill : .clear, in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(wrapsOuter ? barBorder : .clear, lineWidth: 0.5)
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 6)
            .buttonStyle(.plain)
            .font(.system(size: 16, weight: .medium))
        }
    }
}
