// SPDX-License-Identifier: BSD-2-Clause-Patent
// EldenPower.app — standalone SwiftUI control panel for CPU/GPU frequency and boost policy.

import SwiftUI
import AppKit
import Darwin

private let kConfigPath = "/Users/Shared/elden-power.json"
private let kStatePath  = "/Users/Shared/elden-power-state.json"
private let accent = Color(red: 0.0, green: 0.48, blue: 1.0)

private func fileMtime(_ path: String) -> TimeInterval {
    var st = stat()
    guard stat(path, &st) == 0 else { return 0 }
    return Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) * 1e-9
}

final class PowerModel: ObservableObject {
    @Published var cfg: PowerConfig {
        didSet {
            if !loading && oldValue != cfg { scheduleSave() }
        }
    }
    @Published var state: PowerState?
    @Published var daemonAlive = false
    @Published var saveError: String?

    private var loading = false
    private var saveWork: DispatchWorkItem?
    private var lastSavedAt: TimeInterval = 0
    private var lastConfigMtime: TimeInterval = -1
    private var timer: Timer?

    init() {
        if let data = try? Data(contentsOf: URL(fileURLWithPath: kConfigPath)),
           let loaded = try? JSONDecoder().decode(PowerConfig.self, from: data) {
            loading = true
            cfg = loaded
            loading = false
            lastConfigMtime = fileMtime(kConfigPath)
        } else {
            cfg = PowerConfig()
            loading = true
            saveNow()
            loading = false
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.poll()
        }
        if let t = timer { RunLoop.main.add(t, forMode: .common) }
        poll()
    }

    deinit { timer?.invalidate() }

    func poll() {
        if let data = try? Data(contentsOf: URL(fileURLWithPath: kStatePath)),
           let st = try? JSONDecoder().decode(PowerState.self, from: data) {
            state = st
            daemonAlive = st.running && (Date().timeIntervalSince1970 - st.updated_at) < 4.0
        } else {
            daemonAlive = false
        }
        // Pick up external edits (e.g. the daemon clearing enabled at boot) without fighting our own saves.
        let m = fileMtime(kConfigPath)
        if m != lastConfigMtime && Date().timeIntervalSince1970 - lastSavedAt > 1.5 {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: kConfigPath)),
               let loaded = try? JSONDecoder().decode(PowerConfig.self, from: data) {
                loading = true
                cfg = loaded
                loading = false
                lastConfigMtime = m
            }
        }
    }

    func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    func saveNow() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try enc.encode(cfg)
            try data.write(to: URL(fileURLWithPath: kConfigPath))
            chmod(kConfigPath, 0o666)
            saveError = nil
            lastSavedAt = Date().timeIntervalSince1970
            lastConfigMtime = fileMtime(kConfigPath)
        } catch {
            saveError = "写入配置失败：\(error.localizedDescription)"
        }
    }

    func applyPreset(_ p: PowerPreset) {
        var c = cfg
        c.applyPreset(p)
        cfg = c
    }

    func enableNow() {
        var c = cfg
        c.enabled = true
        cfg = c
        saveNow()
    }

    func refreshNow() {
        poll()
    }
}

// MARK: - App entry

@main
struct EldenPowerApp: App {
    @StateObject private var model = PowerModel()

    var body: some Scene {
        WindowGroup("EldenPower 性能调校") {
            ContentView()
                .environmentObject(model)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 470, height: 860)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

// MARK: - Formatting helpers

private func fmtGHz(_ khz: Int) -> String {
    guard khz > 0 else { return "—" }
    return String(format: "%.2f GHz", Double(khz) / 1_000_000)
}

private func fmtCap(_ khz: Int) -> String {
    guard khz > 0 else { return "最高" }
    return String(format: "%.2f GHz", Double(khz) / 1_000_000)
}

private func fmtMHz(_ mhz: Int) -> String {
    guard mhz > 0 else { return "—" }
    return "\(mhz) MHz"
}

private func fmtTemp(_ c: Double) -> String {
    guard c > 0 else { return "—" }
    return String(format: "%.1f°C", c)
}

// MARK: - Views

struct ContentView: View {
    @EnvironmentObject var model: PowerModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HeaderView()
                StatusCard()
                ModeCard()
                CPUClusterCard(cluster: 0)
                CPUClusterCard(cluster: 1)
                GPUCard()
                BoostCard()
                TakeoverCard()
                FooterCard()
            }
            .padding(16)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 450, idealWidth: 470, minHeight: 600)
    }
}

struct HeaderView: View {
    @EnvironmentObject var model: PowerModel

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("EldenPower")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                Text("Legion Y700 · 自定义功耗与频率释放")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(model.daemonAlive ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(model.daemonAlive ? "调校服务在线" : "调校服务离线")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("", isOn: $model.cfg.enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(accent)
            }
        }
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06))
        )
    }
}

struct CardTitle: View {
    let title: String
    let subtitle: String?
    var trailing: String? = nil

    init(_ title: String, subtitle: String? = nil, trailing: String? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }
}

struct Metric: View {
    let title: String
    let value: String
    let sub: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value)
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(sub).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct StatusCard: View {
    @EnvironmentObject var model: PowerModel

    var body: some View {
        let st = model.state
        Card {
            HStack {
                Text("实时状态").font(.headline)
                Spacer()
                if let err = st?.error, !err.isEmpty {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                } else if let st {
                    Text(st.enabled ? (st.takeover_active ? "已接管" : "自定义中") : "已停用")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                Metric(title: "CPU 0 · 性能核",
                       value: fmtGHz(st?.cpu0_current_khz ?? 0),
                       sub: "上限 \(fmtCap(st?.cpu0_cap_khz ?? 0))")
                Metric(title: "CPU 1 · 超大核",
                       value: fmtGHz(st?.cpu1_current_khz ?? 0),
                       sub: "上限 \(fmtCap(st?.cpu1_cap_khz ?? 0))")
                Metric(title: "GPU · Adreno 830",
                       value: fmtMHz(st?.gpu_current_mhz ?? 0),
                       sub: "上限 \(st?.gpu_max_mhz == 0 ? "最高" : fmtMHz(st?.gpu_max_mhz ?? 0))")
                Metric(title: "CPU 温度",
                       value: fmtTemp(st?.cpu1_temp_c ?? 0),
                       sub: "Cluster0 \(fmtTemp(st?.cpu0_temp_c ?? 0))")
                Metric(title: "GPU / 机身",
                       value: fmtTemp(st?.gpu_temp_c ?? 0),
                       sub: "机身 \(fmtTemp(st?.skin_temp_c ?? 0))")
                Metric(title: "电池",
                       value: st.map { "\($0.battery_percent)%" } ?? "—",
                       sub: (st?.battery_external ?? false) ? "外接供电" : "电池供电")
            }
        }
    }
}

struct ModeCard: View {
    @EnvironmentObject var model: PowerModel

    var body: some View {
        Card {
            CardTitle("CPU 频率模式", subtitle: "动态调度 / 定频锁定 / 固件默认")
            Picker("", selection: $model.cfg.cpu_mode) {
                Text("动态调度").tag(2)
                Text("定频锁定").tag(1)
                Text("固件默认").tag(0)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(modeNote)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var modeNote: String {
        switch model.cfg.cpu_mode {
        case 2: return "动态调度：按负载在 OPP 间自动升降频，最大频率由下方滑杆限制。"
        case 1: return "定频锁定：两个集群分别锁定在固定频率，不再自动升降频。"
        default: return "固件默认：交给内核启动策略；GPU 上限与 Boost 设置仍会生效。"
        }
    }
}

struct FrequencySlider: View {
    let title: String
    @Binding var value: Int
    let opps: [Int]
    let divisor: Int
    let unit: String

    private var indexBinding: Binding<Double> {
        Binding(
            get: { Double(PowerLimits.displayIndex(for: value, opps: opps)) },
            set: { value = PowerLimits.value(forDisplayIndex: Int($0.rounded()), opps: opps) }
        )
    }

    private var shownIndex: Int {
        PowerLimits.displayIndex(for: value, opps: opps)
    }

    private var shownValue: Int {
        opps[max(0, min(shownIndex, opps.count - 1))] / divisor
    }

    private var isTop: Bool { shownIndex >= opps.count - 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(isTop ? "\(shownValue) \(unit)（最高）" : "\(shownValue) \(unit)")
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(accent)
            }
            Slider(value: indexBinding, in: 0...Double(max(1, opps.count - 1)), step: 1)
                .tint(accent)
            HStack {
                Text("\(opps.first! / divisor) \(unit)").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Text("\(opps.last! / divisor) \(unit)").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

struct CPUClusterCard: View {
    let cluster: Int
    @EnvironmentObject var model: PowerModel

    private var opps: [Int] { cluster == 0 ? PowerLimits.cpu0Opps : PowerLimits.cpu1Opps }
    private var maxBinding: Binding<Int> {
        cluster == 0 ? $model.cfg.cpu0_max_khz : $model.cfg.cpu1_max_khz
    }
    private var fixedBinding: Binding<Int> {
        cluster == 0 ? $model.cfg.cpu0_fixed_khz : $model.cfg.cpu1_fixed_khz
    }
    private var minBinding: Binding<Int> {
        cluster == 0 ? $model.cfg.cpu0_min_khz : $model.cfg.cpu1_min_khz
    }
    private var title: String { cluster == 0 ? "CPU Cluster 0 · 6× 性能核" : "CPU Cluster 1 · 2× 超大核" }
    private var currentKhz: Int {
        (cluster == 0 ? model.state?.cpu0_current_khz : model.state?.cpu1_current_khz) ?? 0
    }
    private var capKhz: Int {
        (cluster == 0 ? model.state?.cpu0_cap_khz : model.state?.cpu1_cap_khz) ?? 0
    }
    private var maxOppKhz: Int { opps.last! }
    private var supportedMin: Bool { model.state?.supported_min ?? false }

    var body: some View {
        Card {
            CardTitle(title, trailing: "\(fmtGHz(currentKhz)) / \(fmtCap(capKhz))")
            FrequencySlider(title: "最大频率", value: maxBinding, opps: opps, divisor: 1000, unit: "MHz")
            if model.cfg.cpu_mode == 1 {
                FrequencySlider(title: "固定频率", value: fixedBinding, opps: opps, divisor: 1000, unit: "MHz")
                Text("定频模式：内核会把该集群锁定在所选 OPP。")
                    .font(.caption2).foregroundStyle(.secondary)
            } else if supportedMin {
                FrequencySlider(title: "最小频率", value: minBinding, opps: opps, divisor: 1000, unit: "MHz")
            } else {
                HStack {
                    Text("最小频率").font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    Text("内核未提供 min 节点").font(.caption).foregroundStyle(.secondary)
                }
                Text("当前内核只支持上限与定频；需要锁低频可切到「定频锁定」，或用 Boost 区的「交互保底」。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

struct GPUCard: View {
    @EnvironmentObject var model: PowerModel

    private var maxBinding: Binding<Int> { $model.cfg.gpu_max_mhz }
    private var minBinding: Binding<Int> { $model.cfg.gpu_min_mhz }

    private var busyBinding: Binding<Double> {
        Binding(
            get: { Double(model.cfg.gpu_busy_target == 0 ? 750 : model.cfg.gpu_busy_target) },
            set: {
                let v = Int($0.rounded())
                model.cfg.gpu_busy_target = (v == 750) ? 0 : v
            }
        )
    }

    var body: some View {
        let st = model.state
        Card {
            CardTitle("GPU · Adreno 830",
                      trailing: "\(fmtMHz(st?.gpu_current_mhz ?? 0)) / \((st?.gpu_max_mhz ?? 0) == 0 ? "最高" : fmtMHz(st?.gpu_max_mhz ?? 0))")
            FrequencySlider(title: "最大频率", value: maxBinding, opps: PowerLimits.gpuOpps, divisor: 1, unit: "MHz")
            if st?.supported_gpu_min == true {
                FrequencySlider(title: "最小频率", value: minBinding, opps: PowerLimits.gpuOpps, divisor: 1, unit: "MHz")
            } else {
                HStack {
                    Text("最小频率").font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    Text("内核未提供 gpu_min 节点").font(.caption).foregroundStyle(.secondary)
                }
            }
            if st?.supported_gpu_boost ?? true {
                Toggle(isOn: $model.cfg.gpu_boost) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("GPU Boost 输入加速")
                        Text("开启后允许输入/触摸触发的 GPU 升频（需启动参数 sm8750-gpu-boost=1）")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .tint(accent)
            }
            if st?.supported_gpu_busy == true {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("GPU DCVS 忙时目标").font(.subheadline)
                        Spacer()
                        Text("\(Int(busyBinding.wrappedValue))‰").font(.subheadline).monospacedDigit().foregroundStyle(accent)
                    }
                    Slider(value: busyBinding, in: 300...900, step: 10).tint(accent)
                    Text("数值越低越早升频（默认 750）。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct BoostCard: View {
    @EnvironmentObject var model: PowerModel

    private var presetBinding: Binding<PowerPreset> {
        Binding(
            get: { model.cfg.matchedPreset },
            set: { p in if p != .custom { model.applyPreset(p) } }
        )
    }

    private var upBinding: Binding<Double> {
        Binding(
            get: { Double(model.cfg.up_rate_limit_us) / 1000.0 },
            set: { model.cfg.up_rate_limit_us = Int(($0 * 1000).rounded()) }
        )
    }
    private var downBinding: Binding<Double> {
        Binding(
            get: { Double(model.cfg.down_rate_limit_us) / 1000.0 },
            set: { model.cfg.down_rate_limit_us = Int(($0 * 1000).rounded()) }
        )
    }

    var body: some View {
        Card {
            CardTitle("Boost / 睿频方式", subtitle: "决定升频积极性与高频保持时间")
            Picker("", selection: presetBinding) {
                ForEach(PowerPreset.allCases) { p in
                    Text(p.title).tag(p)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Toggle(isOn: $model.cfg.all_clusters) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("全核加速（all_clusters）")
                    Text("允许后台与工具线程使用超大核；关闭时后台任务留在 6× 性能核。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .tint(accent)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("交互保底（interactive_floor_mode）").font(.subheadline)
                    Spacer()
                }
                Picker("", selection: $model.cfg.interactive_floor_mode) {
                    Text("关闭").tag(0)
                    Text("仅前台").tag(1)
                    Text("全部非后台").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text("前台交互时抬升频率的保底策略；0 最省电，2 最积极。")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("升频间隔").font(.subheadline)
                    Spacer()
                    Text("\(Int(upBinding.wrappedValue)) ms").font(.subheadline).monospacedDigit().foregroundStyle(accent)
                }
                Slider(value: upBinding, in: 0...50, step: 1).tint(accent)
                Text("两次升频之间的最小间隔；0 = 硬件最快（45 µs），越大升频越保守。")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("降频间隔").font(.subheadline)
                    Spacer()
                    Text("\(Int(downBinding.wrappedValue)) ms").font(.subheadline).monospacedDigit().foregroundStyle(accent)
                }
                Slider(value: downBinding, in: 0...50, step: 1).tint(accent)
                Text("活跃时降频的最小间隔；越大越保持高频（0 = 硬件最快，默认 1 ms）。")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            Toggle(isOn: $model.cfg.thermal_smooth) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("热控平滑（thermal_smooth）")
                    Text("开启后使用阻尼包络，减少温度锯齿；85°C 热保护仍然有效。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .tint(accent)
        }
    }
}

struct TakeoverCard: View {
    @EnvironmentObject var model: PowerModel

    var body: some View {
        Card {
            CardTitle("接管与自启")
            Toggle(isOn: $model.cfg.takeover) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("接管原控制（停止 elden-refreshd）")
                    Text("开启后由本工具独占功耗控制；关闭则恢复原控制服务，其策略可能覆盖当前设置。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .tint(accent)

            Toggle(isOn: $model.cfg.apply_on_boot) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("开机后应用当前设置")
                    Text("关闭后，重启不会自动套用，需在打开本工具后手动启用。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .tint(accent)

            HStack(spacing: 8) {
                Button {
                    model.enableNow()
                } label: {
                    Label("立即应用", systemImage: "bolt.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)

                Button {
                    model.applyPreset(.balanced)
                    model.enableNow()
                } label: {
                    Label("恢复标准", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.bordered)

                Button {
                    model.refreshNow()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.regular)
        }
    }
}

struct FooterCard: View {
    @EnvironmentObject var model: PowerModel

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: model.daemonAlive ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(model.daemonAlive ? Color.green : Color.orange)
                    Text(model.daemonAlive ? "elden-powerd 正在运行" : "未检测到 elden-powerd")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("配置：\(kConfigPath)").font(.caption2).foregroundStyle(.secondary)
                }
                if !model.daemonAlive {
                    Text("请在终端执行：sudo bash tools/EldenPower/install_elden_power.sh，安装并启动调校服务。")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let e = model.saveError {
                    Text(e).font(.caption).foregroundStyle(.red)
                }
                Text("频率/上限为 0 表示固件最大值。热保护由内核继续生效，本工具不会关闭 85°C 热控。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}
