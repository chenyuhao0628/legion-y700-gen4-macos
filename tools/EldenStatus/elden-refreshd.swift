// SPDX-License-Identifier: BSD-2-Clause-Patent
// elden-refreshd — Lightweight root LaunchDaemon for seamless adaptive refresh rate
// on Lenovo Legion Y700 Gen 4 (TB322FC / elden, CSOT PP8807HB1-1 unified-pclk 60/90/120/144/165 Hz).
// Zero subprocess forks on hot path: cached IOKit handles (IOHIDSystem HIDIdleTime,
// NativeGopDisplay, AppleSmartBattery) + event-gated state file writes + adaptive poll cadence.

import Foundation
import IOKit
import Darwin

private let kConfigPath        = "/Users/Shared/elden-refresh.json"
private let kHintPath          = "/Users/Shared/elden-refresh-hint.json"
private let kStatePath         = "/Users/Shared/elden-refresh-state.json"
private let kWsGlobalPlistPath = "/Library/Preferences/com.apple.windowserver.displays.plist"
private let kWsDisplayDomain   = "com.apple.windowserver.displays" as CFString

enum WifiLowLatencyMode: String, Codable, Equatable {
    case auto
    case on
    case off
}

struct ExperimentalToggleState: Codable, Equatable {
    var available: Bool
    var enabled: Bool
    var busy: Bool
    var ok: Bool
}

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
    var wifi_low_latency: Bool = false // legacy bool preserved for backwards compatibility
    var wifi_low_latency_mode: String = WifiLowLatencyMode.auto.rawValue // "auto" | "on" | "off"
    var dpu_ext_vig: Bool? = nil      // optional override for machdep.sm8750_dpu_ext_vig
    var dpu_yuv: Bool? = nil          // optional override for machdep.sm8750_dpu_yuv
    var wifi_tso: Bool? = nil         // optional override for machdep.sm8750_wifi_tso
    var wifi_lro: Bool? = nil         // optional override for machdep.sm8750_wifi_lro
    var game_apps: [String] = [
        "steam", "moonlight", "dolphin", "ppsspp", "retroarch", "pcsx2",
        "crossover", "whisky", "minecraft", "genshin", "starrail", "wuthering",
        "ryujinx", "citra", "openemu", "geforcenow", "parsec", "chiaki", "rpcs3",
        "xcode", "blender", "unity"
    ]

    var resolvedWifiLowLatencyMode: WifiLowLatencyMode {
        WifiLowLatencyMode(rawValue: wifi_low_latency_mode) ?? (wifi_low_latency ? .on : .auto)
    }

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
        let decodedLegacyWifi = try c.decodeIfPresent(Bool.self, forKey: .wifi_low_latency)
        let decodedModeRaw = try c.decodeIfPresent(String.self, forKey: .wifi_low_latency_mode)
        if let raw = decodedModeRaw, let valid = WifiLowLatencyMode(rawValue: raw) {
            wifi_low_latency_mode = valid.rawValue
            wifi_low_latency = decodedLegacyWifi ?? (valid == .on)
        } else if let legacy = decodedLegacyWifi {
            wifi_low_latency = legacy
            wifi_low_latency_mode = legacy ? WifiLowLatencyMode.on.rawValue : WifiLowLatencyMode.auto.rawValue
        } else {
            wifi_low_latency = d.wifi_low_latency
            wifi_low_latency_mode = d.wifi_low_latency_mode
        }
        dpu_ext_vig = try c.decodeIfPresent(Bool.self, forKey: .dpu_ext_vig)
        dpu_yuv = try c.decodeIfPresent(Bool.self, forKey: .dpu_yuv)
        wifi_tso = try c.decodeIfPresent(Bool.self, forKey: .wifi_tso)
        wifi_lro = try c.decodeIfPresent(Bool.self, forKey: .wifi_lro)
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
    var idle_dropped: Bool
    var idle_sec: Double
    var low_power: Bool
    var power_profile: String
    var power_note: String
    var wifi_low_latency: Bool
    var wifi_low_latency_mode: String
    var wifi_low_latency_reason: String
    var wifi_low_latency_dispatched: Bool
    var wifi_low_latency_ok: Bool
    var experimental: [String: ExperimentalToggleState]
    var display_on: Bool
    var updated_at: Double
}

struct RefreshStateKey: Equatable {
    var active_hz: Int
    var mode_index: Int
    var config_mode: String
    var reason: String
    var idle_dropped: Bool
    var low_power: Bool
    var power_profile: String
    var power_note: String
    var wifi_low_latency: Bool
    var wifi_low_latency_mode: String
    var wifi_low_latency_reason: String
    var wifi_low_latency_dispatched: Bool
    var wifi_low_latency_ok: Bool
    var experimental: [String: ExperimentalToggleState]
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

func readSysctlInt32(_ name: String) -> Int32? {
    var val: Int32 = 0
    var sz = MemoryLayout<Int32>.size
    guard sysctlbyname(name, &val, &sz, nil, 0) == 0 else { return nil }
    return val
}

func writeSysctlInt32(_ name: String, _ newVal: Int32) -> Bool {
    var v = newVal
    return sysctlbyname(name, nil, nil, &v, MemoryLayout<Int32>.size) == 0
}

func writeSysctlInt32WithErrno(_ name: String, _ newVal: Int32) -> Int32 {
    var v = newVal
    errno = 0
    if sysctlbyname(name, nil, nil, &v, MemoryLayout<Int32>.size) == 0 {
        return 0
    }
    return errno != 0 ? errno : EIO
}

struct NetTrafficCounters: Equatable {
    var packets: UInt64
    var bytes: UInt64
}

func readInterfaceCounters(_ ifName: String = "en0") -> NetTrafficCounters? {
    var head: UnsafeMutablePointer<ifaddrs>? = nil
    guard getifaddrs(&head) == 0, let first = head else { return nil }
    defer { freeifaddrs(first) }
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = cursor {
        let addr = cur.pointee
        if let namePtr = addr.ifa_name,
           String(cString: namePtr) == ifName,
           let sa = addr.ifa_addr, sa.pointee.sa_family == UInt8(AF_LINK),
           let dataPtr = addr.ifa_data {
            let d = dataPtr.assumingMemoryBound(to: if_data.self).pointee
            return NetTrafficCounters(
                packets: UInt64(d.ifi_ipackets) &+ UInt64(d.ifi_opackets),
                bytes: UInt64(d.ifi_ibytes) &+ UInt64(d.ifi_obytes)
            )
        }
        cursor = addr.ifa_next
    }
    return nil
}

/// Reusable IOKit service handle cache to avoid repeated IOServiceGetMatchingService IPC on hot ticks.
private final class CachedIOService {
    private let className: String
    private let filter: ((io_service_t) -> Bool)?
    private var service: io_service_t = IO_OBJECT_NULL

    init(_ className: String, filter: ((io_service_t) -> Bool)? = nil) {
        self.className = className
        self.filter = filter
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
            if let filter {
                var iter: io_iterator_t = IO_OBJECT_NULL
                if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iter) == KERN_SUCCESS {
                    defer { IOObjectRelease(iter) }
                    while true {
                        let cand = IOIteratorNext(iter)
                        if cand == IO_OBJECT_NULL { break }
                        if filter(cand) {
                            service = cand
                            break
                        }
                        IOObjectRelease(cand)
                    }
                }
            } else {
                service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(className))
            }
        }
        return service
    }

    func property(_ key: CFString, optional: Bool = false) -> AnyObject? {
        for attempt in 0..<2 {
            let s = ensure()
            guard s != IO_OBJECT_NULL else { return nil }
            if let prop = IORegistryEntryCreateCFProperty(s, key, kCFAllocatorDefault, 0)?.takeRetainedValue() {
                return prop
            }
            if optional { return nil }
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
private let gGopService = CachedIOService("NativeGopDisplay") { svc in
    if let role = IORegistryEntryCreateCFProperty(svc, "NativeGopDisplayRole" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
       role == "external" {
        return false
    }
    if let ext = IORegistryEntryCreateCFProperty(svc, "external" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() {
        if let b = ext as? Bool, b { return false }
        if let n = ext as? NSNumber, n.intValue != 0 { return false }
    }
    return true
}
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

private func displayInfoMatches(_ a: [String: Any], _ b: [String: Any], checkOrigin: Bool = false) -> Bool {
    let keys = checkOrigin
        ? ["Wide", "High", "Scale", "Hz", "Depth", "OriginX", "OriginY"]
        : ["Wide", "High", "Scale", "Hz", "Depth"]
    for key in keys {
        if intField(a, key) != intField(b, key) { return false }
    }
    return true
}

private func isValidRotation(_ rot: Int) -> Bool {
    return rot == 0 || rot == 90 || rot == 180 || rot == 270
}

private func topologyKey(for dcs: [[String: Any]]) -> String? {
    var uuids: [String] = []
    uuids.reserveCapacity(dcs.count)
    for dc in dcs {
        guard let u = dc["UUID"] as? String, !u.isEmpty else { return nil }
        uuids.append(u.uppercased())
    }
    guard !uuids.isEmpty else { return nil }
    return uuids.sorted().joined(separator: ",")
}

private struct SyncedTopologyConfig {
    let key: String
    let configVersion: Any
    let displayConfigs: [[String: Any]]
}

private func normalizedDisplayConfigs(_ dcs: [[String: Any]]) -> [[String: Any]]? {
    guard !dcs.isEmpty else { return nil }
    var out: [[String: Any]] = []
    out.reserveCapacity(dcs.count)
    for var entry in dcs {
        guard let u = entry["UUID"] as? String, !u.isEmpty,
              let targetInfo = entry["CurrentInfo"] as? [String: Any],
              displayInfoValid(targetInfo),
              let rot = intField(entry, "Rotation"),
              isValidRotation(rot) else {
            return nil
        }
        // Single-panel config keeps UnmirrorInfo aligned with CurrentInfo so loginwindow never falls back to 1x/stale Hz.
        // Multi-display configs preserve each display's own CurrentInfo, UnmirrorInfo, OriginX/Y, and Rotation verbatim.
        if dcs.count == 1 {
            entry["UnmirrorInfo"] = targetInfo
        }
        out.append(entry)
    }
    return out
}

private func extractTargetTopologies(from anyUserSets: [String: Any], panelUuid: String) -> [SyncedTopologyConfig] {
    guard let configs = anyUserSets["Configs"] as? [[String: Any]] else { return [] }
    let panelUpper = panelUuid.uppercased()
    var byKey: [String: SyncedTopologyConfig] = [:]
    var order: [String] = []
    for cfg in configs {
        guard let rawDcs = cfg["DisplayConfig"] as? [[String: Any]],
              let key = topologyKey(for: rawDcs),
              rawDcs.contains(where: { ($0["UUID"] as? String)?.uppercased() == panelUpper }),
              let normDcs = normalizedDisplayConfigs(rawDcs) else {
            continue
        }
        if byKey[key] == nil {
            order.append(key)
        }
        // Later entries in DisplayAnyUserSets reflect more recent WindowServer updates for the same topology.
        byKey[key] = SyncedTopologyConfig(
            key: key,
            configVersion: cfg["ConfigVersion"] ?? 1,
            displayConfigs: normDcs
        )
    }
    return order.compactMap { byKey[$0] }
}

private func displayConfigArraysMatch(_ a: [[String: Any]], _ b: [[String: Any]]) -> Bool {
    guard a.count == b.count else { return false }
    let multi = a.count > 1
    var mapA: [String: [String: Any]] = [:]
    for dc in a {
        guard let u = dc["UUID"] as? String else { return false }
        mapA[u.uppercased()] = dc
    }
    for dcB in b {
        guard let u = dcB["UUID"] as? String,
              let dcA = mapA[u.uppercased()],
              let rotA = intField(dcA, "Rotation"),
              let rotB = intField(dcB, "Rotation"),
              rotA == rotB,
              let curA = dcA["CurrentInfo"] as? [String: Any],
              let curB = dcB["CurrentInfo"] as? [String: Any],
              displayInfoMatches(curA, curB, checkOrigin: multi) else {
            return false
        }
        if !multi {
            guard let unmA = dcA["UnmirrorInfo"] as? [String: Any],
                  let unmB = dcB["UnmirrorInfo"] as? [String: Any],
                  displayInfoMatches(unmA, unmB, checkOrigin: false) else {
                return false
            }
        }
    }
    return true
}

private func displaySetsMatchesTargets(_ existing: [String: Any]?, targets: [SyncedTopologyConfig]) -> Bool {
    guard let existing,
          let configs = existing["Configs"] as? [[String: Any]],
          !targets.isEmpty else { return false }
    var existingByKey: [String: [[String: Any]]] = [:]
    for cfg in configs {
        guard let dcs = cfg["DisplayConfig"] as? [[String: Any]],
              let key = topologyKey(for: dcs) else { continue }
        existingByKey[key] = dcs
    }
    for target in targets {
        guard let curDcs = existingByKey[target.key],
              displayConfigArraysMatch(curDcs, target.displayConfigs) else {
            return false
        }
    }
    return true
}

private func buildSyncedDisplaySets(base: [String: Any]?, sourceAnyUserSets: [String: Any], targets: [SyncedTopologyConfig]) -> [String: Any] {
    var result = base ?? sourceAnyUserSets
    var configs = (result["Configs"] as? [[String: Any]]) ?? []
    for target in targets {
        var matchedIndices: [Int] = []
        for idx in configs.indices {
            if let dcs = configs[idx]["DisplayConfig"] as? [[String: Any]],
               topologyKey(for: dcs) == target.key {
                matchedIndices.append(idx)
            }
        }
        if let lastIdx = matchedIndices.last {
            configs[lastIdx]["DisplayConfig"] = target.displayConfigs
            if configs[lastIdx]["ConfigVersion"] == nil {
                configs[lastIdx]["ConfigVersion"] = target.configVersion
            }
            // Also keep earlier duplicate entries for the same topology aligned so loginwindow cannot pick a stale portrait entry.
            for idx in matchedIndices.dropLast() {
                configs[idx]["DisplayConfig"] = target.displayConfigs
            }
        } else {
            configs.append([
                "ConfigVersion": target.configVersion,
                "DisplayConfig": target.displayConfigs
            ])
        }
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
    CFPreferencesSynchronize(kWsDisplayDomain, kCFPreferencesAnyUser, kCFPreferencesAnyHost)
    guard let anyUserSets = CFPreferencesCopyValue(
        "DisplayAnyUserSets" as CFString,
        kWsDisplayDomain,
        kCFPreferencesAnyUser,
        kCFPreferencesAnyHost
    ) as? [String: Any] else {
        return false
    }
    let targets = extractTargetTopologies(from: anyUserSets, panelUuid: uuid)
    guard !targets.isEmpty else { return false }

    var wroteAny = false

    // 1. Sync global /Library/Preferences/com.apple.windowserver.displays.plist -> DisplaySets
    // NOTE: macOS cfprefsd requires kCFPreferencesAnyUser + kCFPreferencesAnyHost to persist /Library/Preferences/*.plist.
    let globalSets = CFPreferencesCopyValue(
        "DisplaySets" as CFString,
        kWsDisplayDomain,
        kCFPreferencesAnyUser,
        kCFPreferencesAnyHost
    ) as? [String: Any]
    if !displaySetsMatchesTargets(globalSets, targets: targets) {
        let synced = buildSyncedDisplaySets(
            base: globalSets,
            sourceAnyUserSets: anyUserSets,
            targets: targets
        )
        CFPreferencesSetValue(
            "DisplaySets" as CFString,
            synced as CFDictionary,
            kWsDisplayDomain,
            kCFPreferencesAnyUser,
            kCFPreferencesAnyHost
        )
        CFPreferencesSynchronize(kWsDisplayDomain, kCFPreferencesAnyUser, kCFPreferencesAnyHost)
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
    if !displaySetsMatchesTargets(rootSets, targets: targets) {
        let synced = buildSyncedDisplaySets(
            base: rootSets,
            sourceAnyUserSets: anyUserSets,
            targets: targets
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
    private(set) var externalConnected = true
    private(set) var percent = 100
    private(set) var isLow = false
    private(set) var isMidLow = false

    // A one-point gauge bounce must not toggle both the clocks and WindowServer.
    mutating func update(external: Bool?, capacity: Int?) {
        if let external { externalConnected = external }
        if let capacity, (0...100).contains(capacity) { percent = capacity }
        isLow = !externalConnected && percent <= (isLow ? 21 : 20)
        isMidLow = !externalConnected && percent <= (isMidLow ? 41 : 40)
    }
}

struct ThermalReading {
    var cpuC: Double?
    var gpuC: Double?
    var validState = false
    var thermalState: Int = 0
    var rawState: Int?
    var xoC: Double = 0
    var skinC: Double = 0
}

// The GUI may select only a preset. Never accept sysctl names, frequencies or
// thermal trips from the shared JSON. Hardware DVFS and thermal limits stay on.
enum PowerPreset: String {
    case eco, balanced, performance

    // Enter warm / hot on either sensor (skin = stock quiet-therm 0x14b). Values are tuning points, not safety limits.
    var thresholds: [(chip:Double,skin:Double)] {
        switch self {
        case .eco: return [(64,41),(74,45)]
        case .balanced: return [(72,44),(80,47)]
        case .performance: return [(86,48),(96,50)]
        }
    }

    // Admit the kernel's 200 ms CPU and 300 ms GPU touch floors before the first
    // event. DVFS still idles freely; no userspace timer or per-gesture writes.
    static let ecoDisplayLimits = ClockLimits(2400000,2649600,734)
    // Screen-off keep-alive ceiling: clamp to verified low OPPs (0.96 / 1.21 GHz, GPU 160 MHz)
    // and disable interactive touch/UI boost floor while display is off. Restored immediately on wake.
    static let darkScreenLimits = ClockLimits(960000,1209600,160,interactiveFloorMode:0)
    // Stock ZUXOS Savage (case 300 + gpu_2) chassis-skin steps on quiet-therm (0x14b):
    // 48 C -> GPU cap 900 MHz (keep Savage v2 active floors & damping);
    // >= 50 C -> GPU cap 660 MHz (release active floors so chassis can cool, keep smooth damping & DCVS).
    static let perfWarmSkinLimits = ClockLimits(
        3072000,3801600,900,thermalProfile:1,allClusters:1,
        min0Khz:1785600,min1Khz:2246400,downRateLimitUs:20000,gpuMinMhz:525,gpuBusyTarget:550
    )
    static let perfHotSkinLimits = ClockLimits(
        2400000,3283200,660,thermalProfile:1,allClusters:1,
        min0Khz:0,min1Khz:0,downRateLimitUs:20000,gpuMinMhz:0,gpuBusyTarget:550
    )

    func limits(_ stage: Int) -> ClockLimits {
        let table: [ClockLimits]
        switch self {
        case .eco: table = [.init(2227200,2649600,660), .init(1996800,2246400,525), .init(1555200,1958400,443)]
        case .balanced: table = [.init(3072000,3801600,967), .init(2745600,3283200,832), .init(2227200,2649600,660)]
        // Savage performance mode enables kernel thermal_profile=1 (98 C passive / 101 C brake / 15 ms fast poll / tight release),
        // all_clusters=1 (unlocks both 4.32 GHz Prime cores), 20 ms active down-rate damping, moderate active CPU/GPU floors
        // (1.79 / 2.25 GHz, GPU 525 MHz — idle still drops freely), and aggressive GPU DCVS (BusyTarget 550) while releasing caps.
        case .performance:
            return .init(0,0,0,thermalProfile:1,allClusters:1,min0Khz:1785600,min1Khz:2246400,
                         downRateLimitUs:20000,gpuMinMhz:525,gpuBusyTarget:550)
        }
        return table[stage]
    }
}

struct ClockLimits: Equatable {
    static let sysctlKeys = ["kern.erhai_cpu.cap0_khz","kern.erhai_cpu.cap1_khz","machdep.sm8750_gpu_max_mhz"]
    static let cpuCapKeys = ["kern.erhai_cpu.cap0_khz","kern.erhai_cpu.cap1_khz"]
    static let thermalProfileKey = "kern.erhai_cpu.thermal_profile"
    static let allClustersKey = "kern.erhai_cpu.all_clusters"
    static let min0Key = "kern.erhai_cpu.min0_khz"
    static let min1Key = "kern.erhai_cpu.min1_khz"
    static let downRateLimitKey = "kern.erhai_cpu.down_rate_limit_us"
    static let interactiveFloorKey = "kern.erhai_cpu.interactive_floor_mode"
    static let gpuMinKey = "machdep.sm8750_gpu_min_mhz"
    static let gpuBusyTargetKey = "machdep.sm8750_gpu_busy_target"
    static let defaultDownRateLimitUs: Int32 = 1000
    static let defaultInteractiveFloorMode: Int32 = 1
    static let defaultGpuBusyTarget: Int32 = 750
    let cpu0, cpu1, gpu: Int32
    let thermalProfile: Int32
    let allClusters: Int32
    let min0Khz: Int32
    let min1Khz: Int32
    let downRateLimitUs: Int32
    let interactiveFloorMode: Int32
    let gpuMinMhz: Int32
    let gpuBusyTarget: Int32
    init(_ a:Int32, _ b:Int32, _ g:Int32, thermalProfile: Int32 = 0, allClusters: Int32 = 0,
         min0Khz: Int32 = 0, min1Khz: Int32 = 0, downRateLimitUs: Int32 = ClockLimits.defaultDownRateLimitUs,
         interactiveFloorMode: Int32 = ClockLimits.defaultInteractiveFloorMode,
         gpuMinMhz: Int32 = 0, gpuBusyTarget: Int32 = ClockLimits.defaultGpuBusyTarget) {
        cpu0 = a; cpu1 = b; gpu = g; self.thermalProfile = thermalProfile; self.allClusters = allClusters
        self.min0Khz = min0Khz; self.min1Khz = min1Khz; self.downRateLimitUs = downRateLimitUs
        self.interactiveFloorMode = interactiveFloorMode
        self.gpuMinMhz = gpuMinMhz; self.gpuBusyTarget = gpuBusyTarget
    }
    var summary: String {
        if cpu0 == 0 {
            return thermalProfile != 0 ? "野兽满血 (98°C/101°C急刹)" : "上限由系统调度"
        }
        return String(format:"上限  CPU %.2f / %.2f GHz   GPU %d MHz",
                      Double(cpu0)/1e6,Double(cpu1)/1e6,gpu)
    }

    func apply(read:(String)->Int32? = readSysctlInt32,
               write:(String,Int32)->Bool = writeSysctlInt32) -> Bool {
        let keys = Self.sysctlKeys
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
        // Best-effort sync of optional Savage kernel knobs (gracefully skipped on older kernels without them).
        let optionalPairs: [(String, Int32)] = [
            (Self.thermalProfileKey, thermalProfile),
            (Self.allClustersKey, allClusters),
            (Self.min0Key, min0Khz),
            (Self.min1Key, min1Khz),
            (Self.downRateLimitKey, downRateLimitUs),
            (Self.interactiveFloorKey, interactiveFloorMode),
            (Self.gpuMinKey, gpuMinMhz),
            (Self.gpuBusyTargetKey, gpuBusyTarget),
        ]
        for (key, target) in optionalPairs {
            if let cur = read(key), cur != target {
                _ = write(key, target)
            }
        }
        return true
    }

    /// Restore CPU caps (0 = firmware maximum), Savage kernel knobs, and initial GPU cap on exit.
    static func restoreOnExit(initialCaps: [String: Int32] = [:],
                              read: (String) -> Int32? = readSysctlInt32,
                              write: (String, Int32) -> Bool = writeSysctlInt32) {
        let defaults: [(String, Int32)] = [
            (thermalProfileKey, 0),
            (allClustersKey, 0),
            (min0Key, 0),
            (min1Key, 0),
            (downRateLimitKey, defaultDownRateLimitUs),
            (interactiveFloorKey, defaultInteractiveFloorMode),
            (gpuMinKey, 0),
            (gpuBusyTargetKey, defaultGpuBusyTarget),
        ]
        for (key, target) in defaults {
            if let cur = read(key), cur != target {
                _ = write(key, target)
            }
        }
        for key in cpuCapKeys {
            let target = initialCaps[key] ?? 0
            if let cur = read(key), cur != target {
                _ = write(key, target)
            }
        }
        if let initGpu = initialCaps["machdep.sm8750_gpu_max_mhz"],
           let curGpu = read("machdep.sm8750_gpu_max_mhz"),
           curGpu != initGpu {
            _ = write("machdep.sm8750_gpu_max_mhz", initGpu)
        }
    }
}

/// Adaptive policy for `machdep.sm8750_wifi_ps`: eliminates 100-150 ms DTIM wakeup jitter
/// while plugged in, in performance/game contexts, or during active interactive Wi-Fi traffic,
/// then automatically returns to power-save after `quietHoldSec` of idle battery time.
struct WifiLowLatencyPolicy {
    static let activatePps: Double = 12.0        // packets/sec threshold to enter low-latency on battery
    static let activateBps: Double = 32_768.0    // 32 KiB/s threshold to enter low-latency on battery
    static let quietPps: Double = 6.0            // below both thresholds counts as quiet
    static let quietBps: Double = 8_192.0
    static let quietHoldSec: Double = 20.0       // hold low-latency for 20 s after last burst to avoid WMI thrash

    private var prevSample: (counters: NetTrafficCounters, at: Double)? = nil
    private var trafficActive = false
    private var quietSince: Double? = nil

    mutating func evaluate(
        mode: WifiLowLatencyMode,
        displayOn: Bool,
        lowPower: Bool,
        plugged: Bool,
        preset: PowerPreset,
        isGame: Bool,
        counters: NetTrafficCounters?,
        now: Double
    ) -> (desired: Bool, reason: String) {
        // Always track counter deltas so transitions into auto have fresh rate baselines.
        var pps: Double = 0
        var bps: Double = 0
        var haveRate = false
        if let c = counters {
            if let prev = prevSample, now > prev.at {
                let dt = now - prev.at
                if dt >= 0.25, c.packets >= prev.counters.packets, c.bytes >= prev.counters.bytes {
                    pps = Double(c.packets - prev.counters.packets) / dt
                    bps = Double(c.bytes - prev.counters.bytes) / dt
                    haveRate = true
                }
            }
            prevSample = (c, now)
        }

        switch mode {
        case .on:
            trafficActive = false
            quietSince = nil
            return (true, "始终低延迟")
        case .off:
            trafficActive = false
            quietSince = nil
            return (false, "省电优先")
        case .auto:
            if !displayOn {
                trafficActive = false
                quietSince = nil
                return (false, "息屏已自动省电")
            }
            if lowPower {
                trafficActive = false
                quietSince = nil
                return (false, "低电量已自动省电")
            }
            if plugged {
                trafficActive = false
                quietSince = nil
                return (true, "插电自动低延迟")
            }
            if preset == .performance {
                trafficActive = false
                quietSince = nil
                return (true, "性能模式自动低延迟")
            }
            if isGame {
                trafficActive = false
                quietSince = nil
                return (true, "游戏/串流自动低延迟")
            }
            if haveRate {
                if pps >= Self.activatePps || bps >= Self.activateBps {
                    trafficActive = true
                    quietSince = nil
                } else if trafficActive {
                    if pps <= Self.quietPps && bps <= Self.quietBps {
                        if let start = quietSince {
                            if now - start >= Self.quietHoldSec {
                                trafficActive = false
                                quietSince = nil
                            }
                        } else {
                            quietSince = now
                        }
                    } else {
                        quietSince = nil
                    }
                }
            }
            return trafficActive
                ? (true, "网络活跃自动低延迟")
                : (false, "网络空闲自动省电")
        }
    }
}

/// Strictly allowlisted kernel toggle manager for optional display/Wi-Fi sysctls.
/// Probes availability before writing so older kernels degrade cleanly without errors.
struct ExperimentalSysctlController {
    struct Spec {
        let id: String
        let sysctlKey: String
        let restoreOnExit: Bool
    }

    static let specs: [Spec] = [
        Spec(id: "dpu_ext_vig", sysctlKey: "machdep.sm8750_dpu_ext_vig", restoreOnExit: false),
        Spec(id: "dpu_yuv", sysctlKey: "machdep.sm8750_dpu_yuv", restoreOnExit: true),
        Spec(id: "wifi_tso", sysctlKey: "machdep.sm8750_wifi_tso", restoreOnExit: true),
        Spec(id: "wifi_lro", sysctlKey: "machdep.sm8750_wifi_lro", restoreOnExit: true),
    ]

    private var initialValues: [String: Int32] = [:]
    private var managed: Set<String> = []
    private(set) var states: [String: ExperimentalToggleState] = [:]

    mutating func sync(
        config: RefreshConfig,
        read: (String) -> Int32? = readSysctlInt32,
        write: (String, Int32) -> Int32 = writeSysctlInt32WithErrno
    ) {
        let desiredMap: [String: Bool?] = [
            "dpu_ext_vig": config.dpu_ext_vig,
            "dpu_yuv": config.dpu_yuv,
            "wifi_tso": config.wifi_tso,
            "wifi_lro": config.wifi_lro,
        ]
        for spec in Self.specs {
            guard let cur = read(spec.sysctlKey) else {
                states[spec.id] = ExperimentalToggleState(available: false, enabled: false, busy: false, ok: true)
                continue
            }
            if initialValues[spec.id] == nil {
                initialValues[spec.id] = cur
            }
            let desiredOpt = desiredMap[spec.id] ?? nil
            guard let desired = desiredOpt else {
                // No override requested in config: report live kernel state untouched.
                states[spec.id] = ExperimentalToggleState(available: true, enabled: cur != 0, busy: false, ok: true)
                continue
            }
            let target: Int32 = desired ? 1 : 0
            if cur == target {
                managed.insert(spec.id)
                states[spec.id] = ExperimentalToggleState(available: true, enabled: desired, busy: false, ok: true)
                continue
            }
            let rc = write(spec.sysctlKey, target)
            if rc == 0 {
                managed.insert(spec.id)
                let after = read(spec.sysctlKey) ?? target
                states[spec.id] = ExperimentalToggleState(available: true, enabled: after != 0, busy: false, ok: true)
            } else {
                let isBusy = (rc == EBUSY)
                let after = read(spec.sysctlKey) ?? cur
                states[spec.id] = ExperimentalToggleState(available: true, enabled: after != 0, busy: isBusy, ok: false)
            }
        }
    }

    mutating func restoreOnExit(
        read: (String) -> Int32? = readSysctlInt32,
        write: (String, Int32) -> Int32 = writeSysctlInt32WithErrno
    ) {
        for spec in Self.specs where spec.restoreOnExit && managed.contains(spec.id) {
            guard let initVal = initialValues[spec.id] else { continue }
            if let cur = read(spec.sysctlKey), cur == initVal { continue }
            _ = write(spec.sysctlKey, initVal)
        }
        managed.removeAll()
    }
}

/// Controls WCN7851 station 802.11 power-save target (`machdep.sm8750_wifi_ps`).
/// `sysctlPs()` updates `gPsWanted` and the driver's `psTurn()` sends the firmware WMI command
/// asynchronously, so `dispatched` strictly records whether the sysctl target was dispatched
/// rather than guaranteeing firmware acknowledgment. Preserves `awdl0` (AirDrop).
struct WifiLowLatencyController {
    static let sysctlKey = "machdep.sm8750_wifi_ps"
    private(set) var managed = false
    private(set) var initialValue: Int32? = nil
    private(set) var dispatched = false
    private(set) var lastSyncSucceeded = true
    private var failureLogged = false

    mutating func captureInitial(read: (String) -> Int32? = readSysctlInt32) {
        if initialValue == nil {
            initialValue = read(Self.sysctlKey)
        }
    }

    @discardableResult
    mutating func sync(enabled: Bool,
                       read: (String) -> Int32? = readSysctlInt32,
                       write: (String, Int32) -> Bool = writeSysctlInt32) -> Bool {
        // Leave manual CLI sysctl overrides untouched until the user enables the toggle.
        if !enabled && !managed {
            dispatched = false
            lastSyncSucceeded = true
            failureLogged = false
            return true
        }
        guard let cur = read(Self.sysctlKey) else {
            lastSyncSucceeded = false
            if !failureLogged {
                failureLogged = true
                fputs("[elden-refreshd] WARN: failed to read \(Self.sysctlKey) while syncing wifi_low_latency=\(enabled)\n", stderr)
            }
            return false
        }
        if initialValue == nil { initialValue = cur }
        let target: Int32 = enabled ? 0 : 1
        if cur == target {
            managed = enabled
            dispatched = enabled
            lastSyncSucceeded = true
            failureLogged = false
            return true
        }
        guard write(Self.sysctlKey, target) else {
            dispatched = (cur == 0)
            lastSyncSucceeded = false
            if !failureLogged {
                failureLogged = true
                fputs("[elden-refreshd] WARN: failed to write \(Self.sysctlKey)=\(target)\n", stderr)
            }
            return false
        }
        managed = enabled
        dispatched = enabled
        lastSyncSucceeded = true
        failureLogged = false
        return true
    }

    mutating func restoreOnExit(read: (String) -> Int32? = readSysctlInt32,
                                write: (String, Int32) -> Bool = writeSysctlInt32) {
        guard managed, let initVal = initialValue else { return }
        let cur = read(Self.sysctlKey)
        if let cur, cur == initVal {
            managed = false
            dispatched = (initVal == 0)
            lastSyncSucceeded = true
            return
        }
        let ok = write(Self.sysctlKey, initVal)
        managed = false
        if ok {
            dispatched = (initVal == 0)
        } else if let cur {
            dispatched = (cur == 0)
        }
        lastSyncSucceeded = ok
    }
}

struct PowerCurve {
    private(set) var stage = 0
    private var cooledAt: Double?
    private var previous: PowerPreset?
    private var recoveredSamples = 0
    private var lastRecoverySample: Double?

    // Avoid a stale warm label after a short burst. This only affects
    // display hysteresis in performance mode, never the hardware limits.
    private mutating func recovered(_ r: ThermalReading, chip: Double, now: Double) -> Bool {
        guard r.thermalState == 0, r.rawState == 0, chip <= 64,
              r.xoC > 0, r.xoC <= 43, r.skinC <= 47 else {
            recoveredSamples = 0
            return false
        }
        if let last = lastRecoverySample, (2.0...3.5).contains(now - last) {
            recoveredSamples += 1
        } else {
            recoveredSamples = 1
        }
        lastRecoverySample = now
        return recoveredSamples >= 3
    }

    mutating func evaluate(_ request: PowerPreset, _ r: ThermalReading, low: Bool,
                           now: Double, displayOn: Bool = true) -> (ClockLimits, String) {
        guard let cpu = r.cpuC, let gpu = r.gpuC, r.validState,
              [cpu,gpu,r.skinC].allSatisfy({ $0.isFinite && $0 > 0 && $0 < 150 }) else {
            stage = 2
            cooledAt = nil
            recoveredSamples = 0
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
            recoveredSamples = 0
        } else if preset == .performance && stage == 1 && recovered(r,chip:chip,now:now) {
            stage = 0
            cooledAt = nil
            recoveredSamples = 0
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
        // While display is off (screen-off keep-alive), clamp CPU/GPU to verified low dark-screen OPPs
        // (0.96 / 1.21 GHz, GPU 160 MHz, zero active/interactive floors) across ALL presets so background
        // daemon wakeups cannot spike voltage/power; display wake restores the chosen preset on the next tick.
        if !displayOn {
            return (PowerPreset.darkScreenLimits, "息屏节能")
        }
        let label = low && request != .eco ? "低电量" : ["常温","温热","高温"][stage]
        if preset == .performance {
            if stage >= 2 && r.skinC >= curve[1].skin {
                return (PowerPreset.perfHotSkinLimits, "壳温保护")
            }
            if stage >= 1 && r.skinC >= curve[0].skin {
                return (PowerPreset.perfWarmSkinLimits, "壳温稳态")
            }
            return (preset.limits(stage), label)
        }
        if preset == .eco && stage == 0 && !low {
            return (PowerPreset.ecoDisplayLimits,label)
        }
        return (preset.limits(stage),label)
    }
}

enum ThermalVrrTier: Int, Equatable {
    case normal = 0
    case warm = 1   // default: state>=1 / XO>=55 / skin>=45; Savage: XO>=60 / skin>=48
    case hot = 2    // default: state>=2 / XO>=62 / skin>=49; Savage: state>=2 / XO>=64 / skin>=52
}

struct ThermalVrrTracker {
    static let exitDwellSec: Double = 10.0
    private(set) var tier: ThermalVrrTier = .normal
    private var coolSince: Double? = nil

    mutating func update(_ r: ThermalReading, now: Double, savage: Bool = false) -> ThermalVrrTier {
        let hotEnter = savage
            ? (r.thermalState >= 2 || r.xoC >= 64.0 || r.skinC >= 52.0)
            : (r.thermalState >= 2 || r.xoC >= 62.0 || r.skinC >= 49.0)
        let warmEnter = savage
            ? (r.xoC >= 60.0 || r.skinC >= 48.0)
            : (r.thermalState >= 1 || r.xoC >= 55.0 || r.skinC >= 45.0)

        if hotEnter {
            tier = .hot
            coolSince = nil
            return tier
        }

        // Missing ADC properties are decoded as zero. Never count those ticks
        // towards a cool exit, but keep acting on positive pressure readings.
        let canCool = r.validState && r.xoC > 0 && r.skinC > 0
        switch tier {
        case .normal:
            if warmEnter {
                tier = .warm
                coolSince = nil
            }
        case .warm:
            let warmExitOk = savage
                ? (canCool && r.xoC <= 56.0 && r.skinC <= 45.0)
                : (canCool && r.thermalState == 0 && r.xoC <= 51.0 && r.skinC <= 42.0)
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
            let hotExitOk = savage
                ? (canCool && r.thermalState <= 1 && r.xoC <= 60.0 && r.skinC <= 48.0)
                : (canCool && r.thermalState <= 1 && r.xoC <= 58.0 && r.skinC <= 46.0)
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
        let midLowBattery = unpluggedSmart && battery.isMidLow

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

private func sampleBattery(_ battery: inout BatteryReading) {
    let external = gBattService.property("ExternalConnected" as CFString) as? NSNumber
    let capacity = gBattService.property("CurrentCapacity" as CFString) as? NSNumber
    battery.update(external: external?.boolValue, capacity: capacity?.intValue)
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
    out.rawState = (data["thermal-raw-state"] as? NSNumber)?.intValue
    out.xoC = (number("xo-mC") ?? 0) / 1000
    out.skinC = (number("skin-mC") ?? 0) / 1000
    return out
}

private func lowPowerMode(hint: Bool, read: (String) -> Int32? = readSysctlInt32) -> Bool {
    hint || read("machdep.sm8750_policy_lpm") == 1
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

private func removeState(at path: String = kStatePath) {
    unlink(path)
    unlink(path + ".tmp")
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

struct RefreshController {
    private(set) var mode: Int32
    private var lastSync = -Double.infinity

    init(initialMode: Int32) { mode = initialMode }

    // One HID snapshot per tick, even if refresh and sleep are both due.
    static func idleTimes(cfg: RefreshConfig, displayOn: Bool, low: Bool, game: Bool,
                          tier: ThermalVrrTier, sleepDue: Bool, read: () -> Double) -> (panel: Double, sleep: Double) {
        let panelDue = displayOn && cfg.mode == "auto" && cfg.idle_drop && !low && !game &&
            !(cfg.thermal_cap && tier == .hot)
        let idle = (panelDue || sleepDue) ? read() : 0
        return (panelDue ? idle : 0, idle)
    }

    // WindowServer can set a mode independently (including at panel wake).
    mutating func sync(hz: Int, uptime: Double, woke: Bool,
                       read: (String) -> Int32? = readSysctlInt32,
                       write: (String, Int32) -> Bool = writeSysctlInt32) {
        let target = modeIndex(forHz: hz)
        guard target != mode || woke || uptime - lastSync >= 2 else { return }
        let key = "machdep.sm8750_dpu_mode"
        guard let current = read(key) else { return }
        lastSync = uptime
        mode = current
        if current != target && write(key, target) { mode = target }
    }
}

// MARK: - Main Loop

private var gTerminateRequested: sig_atomic_t = 0
private func handleExitSignal(_ sig: Int32) {
    gTerminateRequested = 1
}
signal(SIGTERM, handleExitSignal)
signal(SIGINT, handleExitSignal)

var initialPowerCaps: [String: Int32] = [:]
for key in ClockLimits.sysctlKeys {
    if let val = readSysctlInt32(key) {
        initialPowerCaps[key] = val
    }
}

ensureDefaultConfig()
if !FileManager.default.fileExists(atPath: SleepSettings.url.path),
   let data = try? JSONEncoder().encode(SleepSettings()) {
    try? data.write(to: SleepSettings.url)
}
chmod(SleepSettings.url.path, 0o666)

private let sleepService = SleepService()
private let policyService = CachedIOService("Sm8750Policy")
private let usbHostService = CachedIOService("Sm8750UsbHost")
private let dpService = CachedIOService("Sm8750Dp")

private func dockActive() -> Bool {
    // The policy thread receives role and hotplug changes asynchronously.
    if policyService.property("sm8750-policy-usb-sleep-hold" as CFString) as? Bool != false { return true }
    if usbHostService.property("sm8750-usbhost-role" as CFString) as? String == "host" { return true }
    return dpService.property("HPD" as CFString, optional: true) as? Bool == true
}

private var lastSleepCheck = -Double.infinity
var cfg = loadJSON(RefreshConfig.self, path: kConfigPath) ?? RefreshConfig()
var hint = loadJSON(RefreshHint.self, path: kHintPath) ?? RefreshHint()
var wifiLowLatency = WifiLowLatencyController()
var wifiLowLatencyPolicy = WifiLowLatencyPolicy()
var wifiLowLatencyDesired = false
var wifiLowLatencyReason = "等待网络状态"
wifiLowLatency.captureInitial()
var experimentalCtrl = ExperimentalSysctlController()
experimentalCtrl.sync(config: cfg)
var cfgMtime = fileMtime(kConfigPath)
var hintMtime = fileMtime(kHintPath)
var wsPlistMtime: TimeInterval = -1   // force initial check on daemon startup
var lastWsSyncCheck: TimeInterval = 0
var wsConvergedChecks: Int = 0

var refresh = RefreshController(initialMode: readSysctlInt32("machdep.sm8750_dpu_mode") ?? 1)
var lastWrittenKey: RefreshStateKey? = nil
var lastMetaCheck: TimeInterval = 0
var lastPowerCheck: TimeInterval = 0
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

private let kIdentityAutoHealedMarkerPath = "/Users/Shared/elden-identity-autohealed.json"

private func readBootSessionUUID() -> String? {
    var size: Int = 0
    guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname("kern.bootsessionuuid", &buf, &size, nil, 0) == 0 else { return nil }
    let s = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
    return s.isEmpty ? nil : s
}

private func readIODeviceTreeProperty(path: String, key: String) -> Data? {
    let entry = IORegistryEntryFromPath(kIOMainPortDefault, path)
    guard entry != 0 else { return nil }
    defer { IOObjectRelease(entry) }
    guard let prop = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
        return nil
    }
    if let d = prop as? Data { return d }
    if let n = prop as? NSNumber {
        var v = n.uint32Value.littleEndian
        return Data(bytes: &v, count: 4)
    }
    return nil
}

private func isEldenEspDiskPresent() -> Bool {
    guard let matching = IOServiceMatching("EldenEspDisk") else { return false }
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, matching)
    guard svc != 0 else { return false }
    IOObjectRelease(svc)
    return true
}

private func runBootHealOta(_ args: [String]) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/local/bin/elden-ota")
    process.arguments = args
    process.standardOutput = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
        let status = process.terminationStatus
        if status != 0 {
            fputs("[refreshd] elden-ota \(args[0]) exited \(status)\n", stderr)
        }
        return status
    } catch {
        fputs("[refreshd] Unable to launch elden-ota \(args[0]): \(error)\n", stderr)
        return -1
    }
}

// Exit 75 means the directory has not reissued a verified token yet. Use a
// separate read-only command so even an older OTA binary cannot repeat cleanup.
private func scheduleTokenVerification(_ delays: ArraySlice<Double>) {
    guard let delay = delays.first else { return }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
        if runBootHealOta(["verify-secure-token"]) == 75 {
            scheduleTokenVerification(delays.dropFirst())
        }
    }
}

/// The root OTA journal binds the boot check to the current identity and volume.
/// Restarting refreshd can resume verification without replaying cleanup.
private func scheduleBootSelfHealIfNeeded() {
    guard geteuid() == 0 else { return }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
        guard isEldenEspDiskPresent() else { return }
        let chipId = readIODeviceTreeProperty(path: "IODeviceTree:/chosen", key: "unique-chip-id")
        let hasChipId = (chipId?.count ?? 0) >= 8 && (chipId?.contains(where: { $0 != 0 }) ?? false)
        if !hasChipId {
            // Skip if already auto-healed during this boot session.
            if let raw = try? Data(contentsOf: URL(fileURLWithPath: kIdentityAutoHealedMarkerPath)),
               let obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
               obj["pending_reboot"] as? Bool == true,
               let markerBoot = obj["boot_session_uuid"] as? String,
               let curBoot = readBootSessionUUID(),
               markerBoot == curBoot {
                return
            }
            _ = runBootHealOta(["ensure-identity"])
            return
        }
        if unlink(kIdentityAutoHealedMarkerPath) != 0 && errno != ENOENT {
            fputs("[refreshd] Could not clear pending identity marker (errno=\(errno))\n", stderr)
        }
        if let noEff = readIODeviceTreeProperty(path: "IODeviceTree:/defaults", key: "no-effaceable-storage"),
           noEff.count >= 4 {
            let v = UInt32(noEff[0]) | (UInt32(noEff[1]) << 8) | (UInt32(noEff[2]) << 16) | (UInt32(noEff[3]) << 24)
            if v == 1 && runBootHealOta(["boot-secure-token"]) == 75 {
                scheduleTokenVerification([15, 45, 120, 600])
            }
        }
    }
}

scheduleBootSelfHealIfNeeded()

while gTerminateRequested == 0 {
    let now = Date().timeIntervalSince1970
    let uptime = ProcessInfo.processInfo.systemUptime
    let sleepDue = uptime - lastSleepCheck >= 0.5

    // Share the display probe with sleep policy; stat files at 1 Hz dark/idle, 2 Hz active.
    let metaPeriod = (cachedDisplayOn && !cachedIdleDropped) ? 0.5 : 1.0
    let metaDue = uptime - lastMetaCheck >= metaPeriod || lastWrittenKey == nil
    let wasOn = cachedDisplayOn
    if metaDue || sleepDue { cachedDisplayOn = isDisplayOn() }
    if metaDue {
        lastMetaCheck = uptime
        let cm = fileMtime(kConfigPath)
        if cm != cfgMtime {
            if let loaded = loadJSON(RefreshConfig.self, path: kConfigPath) {
                cfgMtime = cm
                if cfg.power_profile != loaded.power_profile ||
                   cfg.wifi_low_latency != loaded.wifi_low_latency ||
                   cfg.wifi_low_latency_mode != loaded.wifi_low_latency_mode ||
                   cfg.dpu_ext_vig != loaded.dpu_ext_vig ||
                   cfg.dpu_yuv != loaded.dpu_yuv ||
                   cfg.wifi_tso != loaded.wifi_tso ||
                   cfg.wifi_lro != loaded.wifi_lro {
                    lastPowerCheck = 0
                }
                cfg = loaded
                cachedIsGame = recomputeIsGame(cfg, hint)
                experimentalCtrl.sync(config: cfg)
            }
        }

        let hm = fileMtime(kHintPath)
        if hm != hintMtime {
            if let loaded = loadJSON(RefreshHint.self, path: kHintPath) {
                hintMtime = hm
                if hint.low_power != loaded.low_power { lastPowerCheck = 0 }
                hint = loaded
                cachedIsGame = recomputeIsGame(cfg, hint)
            }
        }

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

    if uptime - lastPowerCheck >= 2.0 || lastPowerCheck == 0 || wasOn != cachedDisplayOn {
        lastPowerCheck = uptime
        cachedLowPower = lowPowerMode(hint: hint.low_power)
        sampleBattery(&cachedBattery)
        let reading = readThermalReading()
        let preset = PowerPreset(rawValue:cfg.power_profile) ?? .balanced
        let lowPwrNow = cachedLowPower || cachedBattery.isLow
        let (limits, reason) = powerCurve.evaluate(preset, reading, low: lowPwrNow,
                                                   now: uptime, displayOn: cachedDisplayOn)
        powerNote = limits.apply() ? reason + " · " + limits.summary : "频率上限未生效，正在重试"
        let wifiMode = cfg.resolvedWifiLowLatencyMode
        let wifiDecision = wifiLowLatencyPolicy.evaluate(
            mode: wifiMode,
            displayOn: cachedDisplayOn,
            lowPower: lowPwrNow,
            plugged: cachedBattery.externalConnected,
            preset: preset,
            isGame: cachedIsGame,
            counters: readInterfaceCounters("en0"),
            now: uptime
        )
        wifiLowLatencyDesired = wifiDecision.desired
        wifiLowLatencyReason = wifiDecision.reason
        wifiLowLatency.sync(enabled: wifiDecision.desired)
        experimentalCtrl.sync(config: cfg)
        if cfg.thermal_cap {
            cachedThermalTier = thermalTracker.update(reading, now: uptime, savage: preset == .performance && !lowPwrNow)
        } else {
            thermalTracker = ThermalVrrTracker()
            cachedThermalTier = .normal
        }
    }

    let lowPwrFlag = cachedLowPower || cachedBattery.isLow
    let idleTimes = RefreshController.idleTimes(cfg: cfg, displayOn: cachedDisplayOn, low: lowPwrFlag,
                                                game: cachedIsGame, tier: cachedThermalTier,
                                                sleepDue: sleepDue, read: hidIdleSeconds)
    var sleepUs: useconds_t = 1_000_000

    if cachedDisplayOn {
        let idle = idleTimes.panel
        let decision = resolveRefreshDecision(
            cfg: cfg,
            idle: idle,
            lowPowerMode: cachedLowPower,
            battery: cachedBattery,
            isGame: cachedIsGame,
            thermalTier: cachedThermalTier
        )
        cachedIdleDropped = decision.idleDropped

        refresh.sync(hz: decision.targetHz, uptime: uptime, woke: !wasOn)

        let key = RefreshStateKey(
            active_hz: hz(forModeIndex: refresh.mode),
            mode_index: Int(refresh.mode),
            config_mode: cfg.mode,
            reason: decision.reason,
            idle_dropped: decision.idleDropped,
            low_power: lowPwrFlag,
            power_profile: cfg.power_profile,
            power_note: powerNote,
            wifi_low_latency: wifiLowLatencyDesired,
            wifi_low_latency_mode: cfg.resolvedWifiLowLatencyMode.rawValue,
            wifi_low_latency_reason: wifiLowLatencyReason,
            wifi_low_latency_dispatched: wifiLowLatency.dispatched,
            wifi_low_latency_ok: wifiLowLatency.lastSyncSucceeded,
            experimental: experimentalCtrl.states,
            display_on: true
        )
        // Event-gated write: zero steady-state APFS disk churn when refresh state is unchanged.
        if key != lastWrittenKey {
            saveState(RefreshState(
                active_hz: key.active_hz,
                mode_index: key.mode_index,
                config_mode: key.config_mode,
                reason: key.reason,
                idle_dropped: key.idle_dropped,
                idle_sec: idle,
                low_power: key.low_power,
                power_profile: key.power_profile,
                power_note: key.power_note,
                wifi_low_latency: key.wifi_low_latency,
                wifi_low_latency_mode: key.wifi_low_latency_mode,
                wifi_low_latency_reason: key.wifi_low_latency_reason,
                wifi_low_latency_dispatched: key.wifi_low_latency_dispatched,
                wifi_low_latency_ok: key.wifi_low_latency_ok,
                experimental: key.experimental,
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
        let key = RefreshStateKey(
            active_hz: hz(forModeIndex: refresh.mode),
            mode_index: Int(refresh.mode),
            config_mode: cfg.mode,
            reason: "息屏休眠",
            idle_dropped: false,
            low_power: lowPwrFlag,
            power_profile: cfg.power_profile,
            power_note: powerNote,
            wifi_low_latency: wifiLowLatencyDesired,
            wifi_low_latency_mode: cfg.resolvedWifiLowLatencyMode.rawValue,
            wifi_low_latency_reason: wifiLowLatencyReason,
            wifi_low_latency_dispatched: wifiLowLatency.dispatched,
            wifi_low_latency_ok: wifiLowLatency.lastSyncSucceeded,
            experimental: experimentalCtrl.states,
            display_on: false
        )
        if key != lastWrittenKey {
            saveState(RefreshState(
                active_hz: key.active_hz,
                mode_index: key.mode_index,
                config_mode: key.config_mode,
                reason: key.reason,
                idle_dropped: false,
                idle_sec: 0,
                low_power: key.low_power,
                power_profile: key.power_profile,
                power_note: key.power_note,
                wifi_low_latency: key.wifi_low_latency,
                wifi_low_latency_mode: key.wifi_low_latency_mode,
                wifi_low_latency_reason: key.wifi_low_latency_reason,
                wifi_low_latency_dispatched: key.wifi_low_latency_dispatched,
                wifi_low_latency_ok: key.wifi_low_latency_ok,
                experimental: key.experimental,
                display_on: false,
                updated_at: now
            ))
            lastWrittenKey = key
        }
        sleepUs = 1_000_000
    }

    // Apply the panel decision before slower audio, transfer and dock probes.
    if sleepDue || wasOn != cachedDisplayOn {
        lastSleepCheck = uptime
        func transitionPending() -> Bool {
            let pending = policyService.property("sm8750-policy-power-sleep-pending" as CFString, optional: true) as? NSNumber
            return (pending?.uint64Value ?? 0) != 0 || SleepService.isFusOrUnlockTransitionActive()
        }
        let sample = SleepSample(time: now, uptime: uptime, displayOn: cachedDisplayOn,
            plugged: cachedBattery.externalConnected, percent: cachedBattery.percent,
            idle: idleTimes.sleep, docked: dockActive(), keyPending: transitionPending())
        var lpmChanged = false
        autoreleasepool {
            lpmChanged = sleepService.tick(sample, configVersion: fileMtime(SleepSettings.url.path),
                                           transitionPending: transitionPending, dockActive: dockActive)
        }
        if lpmChanged { lastPowerCheck = 0 }
    }

    usleep(sleepUs)
}

sleepService.stop()
experimentalCtrl.restoreOnExit()
wifiLowLatency.restoreOnExit()
ClockLimits.restoreOnExit(initialCaps: initialPowerCaps)
removeState()
