// SPDX-License-Identifier: BSD-2-Clause-Patent
// elden-refreshd — Lightweight root LaunchDaemon for seamless adaptive refresh rate
// on Lenovo Legion Y700 Gen 4 (TB322FC / elden, CSOT PP8807HB1-1 unified-pclk 60/90/120/144/165 Hz).
// Zero subprocess forks on hot path: cached IOKit handles (IOHIDSystem HIDIdleTime,
// NativeGopDisplay, AppleSmartBattery) + event-gated state file writes + adaptive poll cadence.

import Foundation
import IOKit

private let kConfigPath        = "/Users/Shared/elden-refresh.json"
private let kHintPath          = "/Users/Shared/elden-refresh-hint.json"
private let kStatePath         = "/Users/Shared/elden-refresh-state.json"
private let kWsGlobalPlistPath = "/Library/Preferences/com.apple.windowserver.displays.plist"
private let kWsDisplayDomain   = "com.apple.windowserver.displays" as CFString

struct RefreshConfig: Codable {
    var mode: String = "auto"         // "auto" | "60" | "90" | "120" | "144" | "165"
    var power_profile = "balanced"
    var daily_hz: Int = 120           // 90 or 120
    var idle_drop: Bool = true        // drop to 60 Hz after idle_sec
    var idle_sec: Double = 4.0        // seconds of HID idle before dropping to 60 Hz on AC
    var battery_idle_sec: Double = 2.5 // faster static reading drop to 60 Hz when unplugged
    var game_hz: Int = 165            // 144 or 165
    var low_power_hz: Int = 60        // Hz when Low Power Mode is active or battery <= 20%
    var thermal_cap: Bool = true      // step down auto Hz under sustained thermal pressure (saves 0.9-1.7 W)
    var battery_smart: Bool = true    // unplugged adaptive ceiling (<=40%) & faster idle drop
    var game_apps: [String] = [
        "steam", "moonlight", "dolphin", "ppsspp", "retroarch", "pcsx2",
        "crossover", "whisky", "minecraft", "genshin", "starrail", "wuthering",
        "ryujinx", "citra", "openemu", "geforcenow", "parsec", "chiaki", "rpcs3",
        "xcode", "blender", "unity"
    ]

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = RefreshConfig()
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? d.mode
        let profile = try c.decodeIfPresent(String.self,forKey:.power_profile) ?? d.power_profile
        power_profile = (PowerPreset(rawValue:profile) ?? .balanced).rawValue
        daily_hz = try c.decodeIfPresent(Int.self, forKey: .daily_hz) ?? d.daily_hz
        idle_drop = try c.decodeIfPresent(Bool.self, forKey: .idle_drop) ?? d.idle_drop
        idle_sec = try c.decodeIfPresent(Double.self, forKey: .idle_sec) ?? d.idle_sec
        battery_idle_sec = try c.decodeIfPresent(Double.self, forKey: .battery_idle_sec) ?? d.battery_idle_sec
        game_hz = try c.decodeIfPresent(Int.self, forKey: .game_hz) ?? d.game_hz
        low_power_hz = try c.decodeIfPresent(Int.self, forKey: .low_power_hz) ?? d.low_power_hz
        thermal_cap = try c.decodeIfPresent(Bool.self, forKey: .thermal_cap) ?? d.thermal_cap
        battery_smart = try c.decodeIfPresent(Bool.self, forKey: .battery_smart) ?? d.battery_smart
        game_apps = try c.decodeIfPresent([String].self, forKey: .game_apps) ?? d.game_apps
    }
}

struct RefreshHint: Codable {
    var front_bundle: String = ""
    var front_name: String = ""
    var fullscreen: Bool = false
    var low_power: Bool = false
    var updated_at: Double = 0
}

struct RefreshState: Codable {
    var active_hz: Int
    var mode_index: Int
    var config_mode: String
    var reason: String
    var idle_sec: Double
    var low_power: Bool
    var power_profile: String
    var power_note: String
    var display_on: Bool
    var updated_at: Double
}

struct RefreshStateKey: Equatable {
    var active_hz: Int
    var mode_index: Int
    var config_mode: String
    var reason: String
    var low_power: Bool
    var power_profile: String
    var power_note: String
    var display_on: Bool
}

// DPU mode index table matching boards/elden/board.toml (CSOT PP8807HB1-1 same-pclk modes)
private func modeIndex(forHz hz: Int) -> Int32 {
    switch hz {
    case 120: return 0
    case 165: return 1
    case 144: return 2
    case 90:  return 3
    case 60:  return 4
    default:  return 0
    }
}

private func hz(forModeIndex idx: Int32) -> Int {
    switch idx {
    case 0: return 120
    case 1: return 165
    case 2: return 144
    case 3: return 90
    case 4: return 60
    default: return 120
    }
}

private func readSysctlInt32(_ name: String) -> Int32? {
    var val: Int32 = 0
    var sz = MemoryLayout<Int32>.size
    guard sysctlbyname(name, &val, &sz, nil, 0) == 0 else { return nil }
    return val
}

private func writeSysctlInt32(_ name: String, _ newVal: Int32) -> Bool {
    var v = newVal
    return sysctlbyname(name, nil, nil, &v, MemoryLayout<Int32>.size) == 0
}

private func readSysctlString(_ name: String) -> String? {
    var sz = 0
    guard sysctlbyname(name, nil, &sz, nil, 0) == 0, sz > 0 else { return nil }
    var buf = [CChar](repeating: 0, count: sz)
    guard sysctlbyname(name, &buf, &sz, nil, 0) == 0 else { return nil }
    return String(cString: buf)
}

/// Reusable IOKit service handle cache to avoid repeated IOServiceGetMatchingService IPC on hot ticks.
private final class CachedIOService {
    private let className: String
    private var service: io_service_t = IO_OBJECT_NULL

    init(_ className: String) {
        self.className = className
    }

    deinit {
        invalidate()
    }

    func invalidate() {
        if service != IO_OBJECT_NULL {
            IOObjectRelease(service)
            service = IO_OBJECT_NULL
        }
    }

    private func ensure() -> io_service_t {
        if service == IO_OBJECT_NULL {
            service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(className))
        }
        return service
    }

    func property(_ key: CFString) -> AnyObject? {
        for attempt in 0..<2 {
            let s = ensure()
            guard s != IO_OBJECT_NULL else { return nil }
            if let prop = IORegistryEntryCreateCFProperty(s, key, kCFAllocatorDefault, 0)?.takeRetainedValue() {
                return prop
            }
            if attempt == 0 { invalidate() }
        }
        return nil
    }

    func properties() -> [String: Any]? {
        for attempt in 0..<2 {
            let s = ensure()
            guard s != IO_OBJECT_NULL else { return nil }
            var propsRef: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(s, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let dict = propsRef?.takeRetainedValue() as? [String: Any] {
                return dict
            }
            if attempt == 0 { invalidate() }
        }
        return nil
    }
}

private let gHidService = CachedIOService("IOHIDSystem")
private let gGopService = CachedIOService("NativeGopDisplay")
private let gBattService = CachedIOService("AppleSmartBattery")
private let gThermalService = CachedIOService("Sm8750Thermal")

private func hidIdleSeconds() -> Double {
    guard let prop = gHidService.property("HIDIdleTime" as CFString) else { return 0 }
    if let n = prop as? NSNumber {
        return Double(n.uint64Value) / 1_000_000_000.0
    }
    return 0
}

private func isDisplayOn() -> Bool {
    if let prop = gGopService.property("sm8750-display-power" as CFString) {
        if let b = prop as? Bool { return b }
        if let n = prop as? NSNumber { return n.intValue != 0 }
    }
    return true
}

private func panelDisplayUUID() -> String? {
    if let s = gGopService.property("IOMFBUUID" as CFString) as? String, !s.isEmpty {
        return s
    }
    return nil
}

// MARK: - Dynamic Lockscreen Display-Config Sync (Zero-Hardcoding)
// WindowServer writes user resolution/scale/rotation changes to DisplayAnyUserSets,
// but leaves global DisplaySets and root's ByHost DisplaySets stale (e.g. legacy 120Hz or 1x).
// Mirroring DisplayAnyUserSets dynamically via CFPreferences keeps loginwindow matched to
// whatever resolution/rotation the user picks in System Settings with 0 steady-state writes.

private func intField(_ dict: [String: Any], _ key: String) -> Int? {
    if let n = dict[key] as? NSNumber { return n.intValue }
    if let i = dict[key] as? Int { return i }
    return nil
}

private func displayInfoValid(_ info: [String: Any]) -> Bool {
    guard let w = intField(info, "Wide"), let h = intField(info, "High"),
          let s = intField(info, "Scale"), let hz = intField(info, "Hz") else { return false }
    return w >= 320 && h >= 320 && s >= 1 && hz >= 30
}

private func displayInfoMatches(_ a: [String: Any], _ b: [String: Any]) -> Bool {
    for key in ["Wide", "High", "Scale", "Hz", "Depth"] {
        if intField(a, key) != intField(b, key) { return false }
    }
    return true
}

private func findSinglePanelEntry(in sets: [String: Any], uuid: String) -> (configIdx: Int, entry: [String: Any])? {
    guard let configs = sets["Configs"] as? [[String: Any]] else { return nil }
    for (idx, cfg) in configs.enumerated() {
        guard let dcs = cfg["DisplayConfig"] as? [[String: Any]], dcs.count == 1,
              let dc = dcs.first,
              (dc["UUID"] as? String) == uuid else { continue }
        return (idx, dc)
    }
    return nil
}

private func displaySetsMatchesTarget(_ existing: [String: Any]?, uuid: String, targetInfo: [String: Any], targetRotation: Int) -> Bool {
    guard let existing,
          let found = findSinglePanelEntry(in: existing, uuid: uuid),
          let cur = found.entry["CurrentInfo"] as? [String: Any],
          let unm = found.entry["UnmirrorInfo"] as? [String: Any],
          let rot = intField(found.entry, "Rotation") else { return false }
    return rot == targetRotation && displayInfoMatches(cur, targetInfo) && displayInfoMatches(unm, targetInfo)
}

private func buildSyncedDisplaySets(base: [String: Any]?, sourceAnyUserSets: [String: Any], uuid: String, targetInfo: [String: Any], targetRotation: Int) -> [String: Any] {
    var result = base ?? sourceAnyUserSets
    var configs = (result["Configs"] as? [[String: Any]]) ?? []
    var updated = false
    for idx in configs.indices {
        guard var dcs = configs[idx]["DisplayConfig"] as? [[String: Any]],
              dcs.count == 1,
              (dcs[0]["UUID"] as? String) == uuid else { continue }
        var entry = dcs[0]
        entry["CurrentInfo"] = targetInfo
        entry["UnmirrorInfo"] = targetInfo
        entry["Rotation"] = targetRotation
        dcs[0] = entry
        configs[idx]["DisplayConfig"] = dcs
        updated = true
        break
    }
    if !updated, let srcFound = findSinglePanelEntry(in: sourceAnyUserSets, uuid: uuid) {
        var entry = srcFound.entry
        entry["CurrentInfo"] = targetInfo
        entry["UnmirrorInfo"] = targetInfo
        entry["Rotation"] = targetRotation
        configs.append([
            "ConfigVersion": 1,
            "DisplayConfig": [entry]
        ])
    }
    result["Configs"] = configs
    if result["Version"] == nil {
        result["Version"] = sourceAnyUserSets["Version"] ?? 2
    }
    if result["Underscan"] == nil, let u = sourceAnyUserSets["Underscan"] {
        result["Underscan"] = u
    }
    return result
}

private func syncLockscreenDisplayConfigIfNeeded() -> Bool {
    guard let uuid = panelDisplayUUID() else { return false }
    CFPreferencesSynchronize(kWsDisplayDomain, kCFPreferencesAnyUser, kCFPreferencesCurrentHost)
    guard let anyUserSets = CFPreferencesCopyValue(
        "DisplayAnyUserSets" as CFString,
        kWsDisplayDomain,
        kCFPreferencesAnyUser,
        kCFPreferencesCurrentHost
    ) as? [String: Any],
    let srcFound = findSinglePanelEntry(in: anyUserSets, uuid: uuid),
    let targetInfo = srcFound.entry["CurrentInfo"] as? [String: Any],
    displayInfoValid(targetInfo),
    let targetRotation = intField(srcFound.entry, "Rotation") else {
        return false
    }

    var wroteAny = false

    // 1. Sync global /Library/Preferences/com.apple.windowserver.displays.plist -> DisplaySets
    let globalSets = CFPreferencesCopyValue(
        "DisplaySets" as CFString,
        kWsDisplayDomain,
        kCFPreferencesAnyUser,
        kCFPreferencesCurrentHost
    ) as? [String: Any]
    if !displaySetsMatchesTarget(globalSets, uuid: uuid, targetInfo: targetInfo, targetRotation: targetRotation) {
        let synced = buildSyncedDisplaySets(
            base: globalSets,
            sourceAnyUserSets: anyUserSets,
            uuid: uuid,
            targetInfo: targetInfo,
            targetRotation: targetRotation
        )
        CFPreferencesSetValue(
            "DisplaySets" as CFString,
            synced as CFDictionary,
            kWsDisplayDomain,
            kCFPreferencesAnyUser,
            kCFPreferencesCurrentHost
        )
        CFPreferencesSynchronize(kWsDisplayDomain, kCFPreferencesAnyUser, kCFPreferencesCurrentHost)
        wroteAny = true
    }

    // 2. Sync root's ByHost DisplaySets (loginwindow runs as UID 0)
    CFPreferencesSynchronize(kWsDisplayDomain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
    let rootSets = CFPreferencesCopyValue(
        "DisplaySets" as CFString,
        kWsDisplayDomain,
        kCFPreferencesCurrentUser,
        kCFPreferencesCurrentHost
    ) as? [String: Any]
    if !displaySetsMatchesTarget(rootSets, uuid: uuid, targetInfo: targetInfo, targetRotation: targetRotation) {
        let synced = buildSyncedDisplaySets(
            base: rootSets,
            sourceAnyUserSets: anyUserSets,
            uuid: uuid,
            targetInfo: targetInfo,
            targetRotation: targetRotation
        )
        CFPreferencesSetValue(
            "DisplaySets" as CFString,
            synced as CFDictionary,
            kWsDisplayDomain,
            kCFPreferencesCurrentUser,
            kCFPreferencesCurrentHost
        )
        CFPreferencesSynchronize(kWsDisplayDomain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        wroteAny = true
    }

    return wroteAny
}

struct BatteryReading {
    var externalConnected: Bool = true
    var percent: Int = 100
    var isLow: Bool { !externalConnected && percent <= 20 }
}

struct ThermalReading {
    var cpuC: Double?
    var gpuC: Double?
    var validState = false
    var thermalState: Int = 0
    var xoC: Double = 0
    var skinC: Double = 0
}

// The GUI may select only a preset. Never accept sysctl names, frequencies or
// thermal trips from the shared JSON. Hardware DVFS and thermal limits stay on.
enum PowerPreset: String {
    case eco, balanced, performance

    // Enter warm / hot on either sensor. Values are tuning points, not safety limits.
    var thresholds: [(chip:Double,skin:Double)] {
        switch self {
        case .eco: return [(64,41),(74,45)]
        case .balanced: return [(70,43),(78,46)]
        case .performance: return [(76,45),(82,48)]
        }
    }

    func limits(_ stage: Int) -> ClockLimits {
        let table: [ClockLimits]
        switch self {
        case .eco: table = [.init(2227200,2649600,660), .init(1996800,2246400,525), .init(1555200,1958400,443)]
        case .balanced: table = [.init(3072000,3801600,967), .init(2745600,3283200,832), .init(2227200,2649600,660)]
        case .performance: table = [.init(0,0,0), .init(3321600,3801600,967), .init(2400000,2841600,734)]
        }
        return table[stage]
    }
}

struct ClockLimits: Equatable {
    let cpu0, cpu1, gpu: Int32
    init(_ a:Int32, _ b:Int32, _ g:Int32) { cpu0 = a; cpu1 = b; gpu = g }
    var summary: String {
        if cpu0 == 0 { return "上限由系统调度" }
        return String(format:"上限  CPU %.2f / %.2f GHz   GPU %d MHz",
                      Double(cpu0)/1e6,Double(cpu1)/1e6,gpu)
    }

    func apply(read:(String)->Int32? = readSysctlInt32,
               write:(String,Int32)->Bool = writeSysctlInt32) -> Bool {
        let keys = ["kern.erhai_cpu.cap0_khz","kern.erhai_cpu.cap1_khz","machdep.sm8750_gpu_max_mhz"]
        let targets = [cpu0,cpu1,gpu]
        let old = keys.compactMap(read)
        guard old.count == keys.count else { return false }
        var changed: [Int] = []
        for i in keys.indices where old[i] != targets[i] {
            if write(keys[i],targets[i]) { changed.append(i) }
            guard changed.last == i, read(keys[i]) == targets[i] else {
                for j in changed.reversed() { _ = write(keys[j],old[j]) }
                return false
            }
        }
        return true
    }
}

struct PowerCurve {
    private(set) var stage = 0
    private var cooledAt: Double?
    private var previous: PowerPreset?

    mutating func evaluate(_ request:PowerPreset, _ r:ThermalReading, low:Bool, now:Double) -> (ClockLimits,String) {
        guard let cpu = r.cpuC, let gpu = r.gpuC, r.validState,
              [cpu,gpu,r.skinC].allSatisfy({ $0.isFinite && $0 > 0 && $0 < 150 }) else {
            stage = 2
            cooledAt = nil
            return (PowerPreset.eco.limits(2),"测温异常")
        }
        let chip = max(cpu,gpu)
        let preset: PowerPreset = low ? .eco : request
        let curve = preset.thresholds
        var demand = min(2,max(0,r.thermalState))
        for (i,t) in curve.enumerated() where chip >= t.chip || r.skinC >= t.skin {
            demand = max(demand,i+1)
        }
        if demand >= stage || previous != preset {
            stage = demand
            cooledAt = nil
        } else {
            let t = curve[stage-1]
            if chip <= t.chip - 4 && r.skinC <= t.skin - 2 {
                if cooledAt == nil { cooledAt = now }
                if let since = cooledAt, now - since >= 10 {
                    stage -= 1
                    cooledAt = nil
                }
            } else { cooledAt = nil }
        }
        previous = preset
        if r.thermalState >= 2 { return (PowerPreset.eco.limits(2),"过热保护") }
        let label = low && request != .eco ? "低电量" : ["常温","温热","高温"][stage]
        return (preset.limits(stage),label)
    }
}

enum ThermalVrrTier: Int, Equatable {
    case normal = 0
    case warm = 1   // thermal-state >= 1 or XO/skin >= 44 C -> game 120 Hz, daily 90 Hz
    case hot = 2    // thermal-state >= 2 or XO >= 50 C or skin >= 48 C -> game 90 Hz, daily 60 Hz
}

struct ThermalVrrTracker {
    static let exitDwellSec: Double = 10.0
    private(set) var tier: ThermalVrrTier = .normal
    private var coolSince: Double? = nil

    mutating func update(_ r: ThermalReading, now: Double) -> ThermalVrrTier {
        let hotEnter = r.thermalState >= 2 || r.xoC >= 50.0 || r.skinC >= 48.0
        let warmEnter = r.thermalState >= 1 || r.xoC >= 44.0 || r.skinC >= 44.0

        if hotEnter {
            tier = .hot
            coolSince = nil
            return tier
        }

        switch tier {
        case .normal:
            if warmEnter {
                tier = .warm
                coolSince = nil
            }
        case .warm:
            let warmExitOk = r.thermalState == 0 && r.xoC <= 41.0 && r.skinC <= 41.0
            if warmExitOk {
                if let start = coolSince, now >= start {
                    if now - start >= Self.exitDwellSec {
                        tier = .normal
                        coolSince = nil
                    }
                } else {
                    coolSince = now
                }
            } else {
                coolSince = nil
            }
        case .hot:
            let hotExitOk = r.thermalState <= 1 && r.xoC <= 47.0 && r.skinC <= 45.0
            if hotExitOk {
                if let start = coolSince, now >= start {
                    if now - start >= Self.exitDwellSec {
                        tier = .warm
                        coolSince = nil
                    }
                } else {
                    coolSince = now
                }
            } else {
                coolSince = nil
            }
        }
        return tier
    }
}

struct RefreshDecision: Equatable {
    var targetHz: Int
    var reason: String
    var idleDropped: Bool
    var fixedOverride: Bool
}

private func resolveRefreshDecision(
    cfg: RefreshConfig,
    idle: Double,
    lowPowerMode: Bool,
    battery: BatteryReading,
    isGame: Bool,
    thermalTier: ThermalVrrTier
) -> RefreshDecision {
    switch cfg.mode {
    case "60":
        return RefreshDecision(targetHz: 60, reason: "手动省电", idleDropped: false, fixedOverride: true)
    case "90":
        return RefreshDecision(targetHz: 90, reason: "手动均衡", idleDropped: false, fixedOverride: true)
    case "120":
        return RefreshDecision(targetHz: 120, reason: "手动流畅", idleDropped: false, fixedOverride: true)
    case "144":
        return RefreshDecision(targetHz: 144, reason: "手动高刷", idleDropped: false, fixedOverride: true)
    case "165":
        return RefreshDecision(targetHz: 165, reason: "手动游戏", idleDropped: false, fixedOverride: true)
    default: // "auto"
        let lowPwr = lowPowerMode || battery.isLow
        if lowPwr {
            return RefreshDecision(
                targetHz: cfg.low_power_hz,
                reason: lowPowerMode ? "自动 · 低电量模式" : "自动 · 电量偏低",
                idleDropped: false,
                fixedOverride: true
            )
        }

        let unpluggedSmart = cfg.battery_smart && !battery.externalConnected
        let midLowBattery = unpluggedSmart && battery.percent <= 40

        if isGame {
            var hz = (cfg.game_hz == 144) ? 144 : 165
            var reason = "自动 · 游戏加速"
            if midLowBattery && hz > 120 {
                hz = 120
                reason = "自动 · 电池均衡"
            }
            if cfg.thermal_cap {
                if thermalTier == .hot && hz > 90 {
                    hz = 90
                    reason = "自动 · 高温保护"
                } else if thermalTier == .warm && hz > 120 {
                    hz = 120
                    reason = "自动 · 温控降刷"
                }
            }
            return RefreshDecision(targetHz: hz, reason: reason, idleDropped: false, fixedOverride: true)
        }

        var activeDaily = (cfg.daily_hz == 90) ? 90 : 120
        var activeReason = "自动 · 日常交互"
        if midLowBattery && activeDaily > 90 {
            activeDaily = 90
            activeReason = "自动 · 电池均衡"
        }
        if cfg.thermal_cap {
            if thermalTier == .hot && activeDaily > 60 {
                activeDaily = 60
                activeReason = "自动 · 高温保护"
            } else if thermalTier == .warm && activeDaily > 90 {
                activeDaily = 90
                activeReason = "自动 · 温控降刷"
            }
        }

        if activeDaily <= 60 {
            return RefreshDecision(targetHz: 60, reason: activeReason, idleDropped: false, fixedOverride: true)
        }

        let baseIdle = max(1.5, cfg.idle_sec)
        let battIdle = max(1.5, cfg.battery_idle_sec)
        let idleThreshold = unpluggedSmart ? min(baseIdle, battIdle) : baseIdle
        if cfg.idle_drop && idle >= idleThreshold {
            return RefreshDecision(
                targetHz: 60,
                reason: unpluggedSmart ? "自动 · 离电静置省电" : "自动 · 静置省电",
                idleDropped: true,
                fixedOverride: false
            )
        }
        return RefreshDecision(targetHz: activeDaily, reason: activeReason, idleDropped: false, fixedOverride: false)
    }
}

private func readBatteryReading() -> BatteryReading {
    var out = BatteryReading()
    if let extProp = gBattService.property("ExternalConnected" as CFString) {
        if let b = extProp as? Bool { out.externalConnected = b }
        else if let n = extProp as? NSNumber { out.externalConnected = n.intValue != 0 }
    }
    if let pctProp = gBattService.property("CurrentCapacity" as CFString) as? NSNumber {
        out.percent = pctProp.intValue
    }
    return out
}

private func readThermalReading() -> ThermalReading {
    var out = ThermalReading()
    guard let data = gThermalService.properties() else { return out }
    func number(_ key:String) -> Double? { (data[key] as? NSNumber)?.doubleValue }
    out.cpuC = number("hottest-cpu-deci-c").map { $0 / 10 }
    out.gpuC = number("gpu-temp-deci-c").map { $0 / 10 }
    if let ts = data["thermal-state"] as? NSNumber, (0...3).contains(ts.intValue) {
        out.thermalState = ts.intValue
        out.validState = true
    }
    out.xoC = (number("xo-mC") ?? 0) / 1000
    out.skinC = (number("skin-mC") ?? 0) / 1000
    return out
}

private func isKernelLowPowerMode() -> Bool {
    if let policy = readSysctlString("machdep.sm8750_policy"), policy.contains("Low Power Mode 1") {
        return true
    }
    return false
}

private func fileMtime(_ path: String) -> TimeInterval {
    var st = stat()
    guard stat(path, &st) == 0 else { return 0 }
    return Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) * 1e-9
}

private func loadJSON<T: Decodable>(_ type: T.Type, path: String) -> T? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    return try? JSONDecoder().decode(T.self, from: data)
}

private func saveState(_ state: RefreshState) {
    guard let data = try? JSONEncoder().encode(state) else { return }
    let tmp = kStatePath + ".tmp"
    let url = URL(fileURLWithPath: tmp)
    if (try? data.write(to: url, options: .atomic)) != nil {
        chmod(tmp, 0o644)
        rename(tmp, kStatePath)
    }
}

private func ensureDefaultConfig() {
    if !FileManager.default.fileExists(atPath: kConfigPath) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(RefreshConfig()) {
            try? data.write(to: URL(fileURLWithPath: kConfigPath))
            chmod(kConfigPath, 0o666)
        }
    }
    // Ensure non-root GUI user (EldenStatus.app) can update config inside sticky /Users/Shared
    chmod(kConfigPath, 0o666)
}

/// Adaptive sleep interval (microseconds) to keep wakeups minimal while preserving <=100 ms touch ramp-up.
private func nextPollIntervalUs(displayOn: Bool, mode: String, idleDropped: Bool, fixedOverride: Bool) -> useconds_t {
    if !displayOn { return 1_000_000 }       // 1.0 s while display is off (10x fewer wakeups)
    if mode != "auto" { return 500_000 }     // 500 ms in manual fixed-Hz mode
    if fixedOverride { return 500_000 }      // 500 ms while locked by Low Power Mode or game app
    if idleDropped { return 100_000 }        // 100 ms fast HIDIdleTime check for instant ramp-up on touch
    return 250_000                           // 250 ms while active at daily Hz awaiting idle_sec
}

// MARK: - Main Loop

ensureDefaultConfig()

var cfg = loadJSON(RefreshConfig.self, path: kConfigPath) ?? RefreshConfig()
var hint = loadJSON(RefreshHint.self, path: kHintPath) ?? RefreshHint()
var cfgMtime = fileMtime(kConfigPath)
var hintMtime = fileMtime(kHintPath)
var wsPlistMtime: TimeInterval = -1   // force initial check on daemon startup
var lastWsSyncCheck: TimeInterval = 0
var wsConvergedChecks: Int = 0

var lastAppliedMode: Int32 = readSysctlInt32("machdep.sm8750_dpu_mode") ?? 1
var lastWrittenKey: RefreshStateKey? = nil
var lastMetaCheck: TimeInterval = 0
var lastPowerCheck: TimeInterval = 0
var lastModeSync: TimeInterval = 0
var cachedLowPower = false
var cachedBattery = BatteryReading()
var cachedDisplayOn = true
var cachedIsGame = false
var cachedIdleDropped = false
var powerCurve = PowerCurve()
var powerNote = "等待温度"
var thermalTracker = ThermalVrrTracker()
var cachedThermalTier: ThermalVrrTier = .normal

func recomputeIsGame(_ cfg: RefreshConfig, _ hint: RefreshHint) -> Bool {
    let hay = (hint.front_bundle + " " + hint.front_name).lowercased()
    guard !hay.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
    return cfg.game_apps.contains(where: { !$0.isEmpty && hay.contains($0.lowercased()) })
}
cachedIsGame = recomputeIsGame(cfg, hint)

while true {
    let now = Date().timeIntervalSince1970

    // Throttle filesystem stat() and display-power checks: 1 Hz while dark/idle-dropped, 2 Hz while active.
    let metaPeriod = (cachedDisplayOn && !cachedIdleDropped) ? 0.5 : 1.0
    if now - lastMetaCheck >= metaPeriod || lastWrittenKey == nil {
        lastMetaCheck = now
        let cm = fileMtime(kConfigPath)
        if cm != cfgMtime {
            if let loaded = loadJSON(RefreshConfig.self, path: kConfigPath) {
                cfgMtime = cm
                if cfg.power_profile != loaded.power_profile { lastPowerCheck = 0 }
                cfg = loaded
                cachedIsGame = recomputeIsGame(cfg, hint)
            }
        }

        let hm = fileMtime(kHintPath)
        if hm != hintMtime {
            hintMtime = hm
            if let loaded = loadJSON(RefreshHint.self, path: kHintPath) {
                hint = loaded
                cachedIsGame = recomputeIsGame(cfg, hint)
            }
        }

        cachedDisplayOn = isDisplayOn()

        // Pitfall #42: fast 2.0 s cfprefsd convergence after startup or plist change; once 3 clean
        // checks pass, relax steady-state re-check to 30 s while display is on (0 XPC wakeups while dark).
        if cachedDisplayOn {
            let wm = fileMtime(kWsGlobalPlistPath)
            if wm != wsPlistMtime {
                wsConvergedChecks = 0
            }
            let dueFast = (wsConvergedChecks < 3) && ((now - lastWsSyncCheck) >= 2.0)
            let dueSteady = (now - lastWsSyncCheck) >= 30.0
            if wm != wsPlistMtime || dueFast || dueSteady {
                lastWsSyncCheck = now
                wsPlistMtime = wm
                if syncLockscreenDisplayConfigIfNeeded() {
                    wsPlistMtime = fileMtime(kWsGlobalPlistPath)
                    wsConvergedChecks = 0
                } else {
                    wsConvergedChecks = min(wsConvergedChecks + 1, 3)
                }
            }
        }
    }

    let uptime = ProcessInfo.processInfo.systemUptime
    if uptime - lastPowerCheck >= 2.0 || lastWrittenKey == nil || lastPowerCheck == 0 {
        lastPowerCheck = uptime
        cachedLowPower = isKernelLowPowerMode() || hint.low_power
        cachedBattery = readBatteryReading()
        let reading = readThermalReading()
        let preset = PowerPreset(rawValue:cfg.power_profile) ?? .balanced
        let (limits,reason) = powerCurve.evaluate(preset,reading,low:cachedLowPower || cachedBattery.isLow,now:uptime)
        powerNote = limits.apply() ? reason + " · " + limits.summary : "频率上限未生效，正在重试"
        if cfg.thermal_cap {
            cachedThermalTier = thermalTracker.update(reading, now: now)
        } else {
            thermalTracker = ThermalVrrTracker()
            cachedThermalTier = .normal
        }
    }

    var sleepUs: useconds_t = 1_000_000

    if cachedDisplayOn {
        let lowPwrFlag = cachedLowPower || cachedBattery.isLow
        let needIdle = (cfg.mode == "auto" && cfg.idle_drop && !lowPwrFlag && !cachedIsGame &&
                        !(cfg.thermal_cap && cachedThermalTier == .hot))
        let idle = needIdle ? hidIdleSeconds() : 0.0

        let decision = resolveRefreshDecision(
            cfg: cfg,
            idle: idle,
            lowPowerMode: cachedLowPower,
            battery: cachedBattery,
            isGame: cachedIsGame,
            thermalTier: cachedThermalTier
        )
        cachedIdleDropped = decision.idleDropped

        let targetIdx = modeIndex(forHz: decision.targetHz)
        // Re-read kernel sysctl only when switching or periodically (every 2 s) to detect external changes.
        if targetIdx != lastAppliedMode || (now - lastModeSync) >= 2.0 {
            lastModeSync = now
            let curIdx = readSysctlInt32("machdep.sm8750_dpu_mode") ?? lastAppliedMode
            if curIdx != targetIdx {
                if writeSysctlInt32("machdep.sm8750_dpu_mode", targetIdx) {
                    lastAppliedMode = targetIdx
                } else {
                    lastAppliedMode = curIdx
                }
            } else {
                lastAppliedMode = curIdx
            }
        }

        let key = RefreshStateKey(
            active_hz: hz(forModeIndex: lastAppliedMode),
            mode_index: Int(lastAppliedMode),
            config_mode: cfg.mode,
            reason: decision.reason,
            low_power: lowPwrFlag,
            power_profile: cfg.power_profile,
            power_note: powerNote,
            display_on: true
        )
        // Event-gated write: zero steady-state APFS disk churn when refresh state is unchanged.
        if key != lastWrittenKey {
            saveState(RefreshState(
                active_hz: key.active_hz,
                mode_index: key.mode_index,
                config_mode: key.config_mode,
                reason: key.reason,
                idle_sec: idle,
                low_power: key.low_power,
                power_profile: key.power_profile,
                power_note: key.power_note,
                display_on: true,
                updated_at: now
            ))
            lastWrittenKey = key
        }

        sleepUs = nextPollIntervalUs(
            displayOn: true,
            mode: cfg.mode,
            idleDropped: decision.idleDropped,
            fixedOverride: decision.fixedOverride
        )
    } else {
        cachedIdleDropped = false
        let lowPwrFlag = cachedLowPower || cachedBattery.isLow
        let key = RefreshStateKey(
            active_hz: hz(forModeIndex: lastAppliedMode),
            mode_index: Int(lastAppliedMode),
            config_mode: cfg.mode,
            reason: "息屏休眠",
            low_power: lowPwrFlag,
            power_profile: cfg.power_profile,
            power_note: powerNote,
            display_on: false
        )
        if key != lastWrittenKey {
            saveState(RefreshState(
                active_hz: key.active_hz,
                mode_index: key.mode_index,
                config_mode: key.config_mode,
                reason: key.reason,
                idle_sec: 0,
                low_power: key.low_power,
                power_profile: key.power_profile,
                power_note: key.power_note,
                display_on: false,
                updated_at: now
            ))
            lastWrittenKey = key
        }
        sleepUs = 1_000_000
    }

    usleep(sleepUs)
}
