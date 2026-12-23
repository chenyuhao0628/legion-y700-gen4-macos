// SPDX-License-Identifier: BSD-2-Clause-Patent
// elden-refreshd — Lightweight root LaunchDaemon for seamless adaptive refresh rate
// on Lenovo Legion Y700 Gen 4 (TB322FC / elden, CSOT PP8807HB1-1 unified-pclk 60/90/120/144/165 Hz).
// Zero subprocess forks on hot path: pure IOKit (IOHIDSystem HIDIdleTime, NativeGopDisplay,
// AppleSmartBattery) + sysctl (machdep.sm8750_dpu_mode, machdep.sm8750_policy).

import Foundation
import IOKit

private let kConfigPath = "/Users/Shared/elden-refresh.json"
private let kHintPath   = "/Users/Shared/elden-refresh-hint.json"
private let kStatePath  = "/Users/Shared/elden-refresh-state.json"

struct RefreshConfig: Codable {
    var mode: String = "auto"         // "auto" | "60" | "90" | "120" | "144" | "165"
    var daily_hz: Int = 120           // 90 or 120
    var idle_drop: Bool = true        // drop to 60 Hz after idle_sec
    var idle_sec: Double = 4.0        // seconds of HID idle before dropping to 60 Hz
    var game_hz: Int = 165            // 144 or 165
    var low_power_hz: Int = 60        // Hz when Low Power Mode is active or battery <= 20%
    var game_apps: [String] = [
        "steam", "moonlight", "dolphin", "ppsspp", "retroarch", "pcsx2",
        "crossover", "whisky", "minecraft", "genshin", "starrail", "wuthering",
        "ryujinx", "citra", "openemu", "geforcenow", "parsec", "chiaki", "rpcs3",
        "xcode", "blender", "unity"
    ]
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
    var display_on: Bool
    var updated_at: Double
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

private func hidIdleSeconds() -> Double {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
    guard service != IO_OBJECT_NULL else { return 0 }
    defer { IOObjectRelease(service) }
    guard let prop = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
        return 0
    }
    if let n = prop as? NSNumber {
        return Double(n.uint64Value) / 1_000_000_000.0
    }
    return 0
}

private func isDisplayOn() -> Bool {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NativeGopDisplay"))
    guard service != IO_OBJECT_NULL else { return true }
    defer { IOObjectRelease(service) }
    if let prop = IORegistryEntryCreateCFProperty(service, "sm8750-display-power" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() {
        if let b = prop as? Bool { return b }
        if let n = prop as? NSNumber { return n.intValue != 0 }
    }
    return true
}

private func readBatteryLow() -> Bool {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard service != IO_OBJECT_NULL else { return false }
    defer { IOObjectRelease(service) }
    var propsRef: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
          let dict = propsRef?.takeRetainedValue() as? [String: Any] else {
        return false
    }
    let ext = (dict["ExternalConnected"] as? Bool) ?? ((dict["ExternalConnected"] as? NSNumber)?.intValue != 0)
    let pct = (dict["CurrentCapacity"] as? NSNumber)?.intValue ?? 100
    return !ext && pct <= 20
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

// MARK: - Main Loop

ensureDefaultConfig()

var cfg = loadJSON(RefreshConfig.self, path: kConfigPath) ?? RefreshConfig()
var hint = loadJSON(RefreshHint.self, path: kHintPath) ?? RefreshHint()
var cfgMtime = fileMtime(kConfigPath)
var hintMtime = fileMtime(kHintPath)

var lastAppliedMode: Int32 = readSysctlInt32("machdep.sm8750_dpu_mode") ?? 1
var lastReason = "启动"
var lastStateWrite: TimeInterval = 0
var lastPowerCheck: TimeInterval = 0
var cachedLowPower = false
var cachedBattLow = false

while true {
    let now = Date().timeIntervalSince1970

    let cm = fileMtime(kConfigPath)
    if cm != cfgMtime {
        cfgMtime = cm
        if let loaded = loadJSON(RefreshConfig.self, path: kConfigPath) {
            cfg = loaded
        }
    }

    let hm = fileMtime(kHintPath)
    if hm != hintMtime {
        hintMtime = hm
        if let loaded = loadJSON(RefreshHint.self, path: kHintPath) {
            hint = loaded
        }
    }

    if now - lastPowerCheck >= 1.5 {
        lastPowerCheck = now
        cachedLowPower = isKernelLowPowerMode() || hint.low_power
        cachedBattLow = readBatteryLow()
    }

    let dispOn = isDisplayOn()
    let idle = hidIdleSeconds()

    if dispOn {
        var targetHz = 120
        var reason = "日常交互"

        switch cfg.mode {
        case "60":
            targetHz = 60; reason = "手动省电"
        case "90":
            targetHz = 90; reason = "手动均衡"
        case "120":
            targetHz = 120; reason = "手动流畅"
        case "144":
            targetHz = 144; reason = "手动高刷"
        case "165":
            targetHz = 165; reason = "手动游戏"
        default: // "auto"
            let lowPwr = cachedLowPower || cachedBattLow
            let hay = (hint.front_bundle + " " + hint.front_name).lowercased()
            let isGame = !hay.trimmingCharacters(in: .whitespaces).isEmpty &&
                         cfg.game_apps.contains(where: { !($0.isEmpty) && hay.contains($0.lowercased()) })
            let idleThreshold = max(1.5, cfg.idle_sec)

            if lowPwr {
                targetHz = cfg.low_power_hz
                reason = cachedLowPower ? "自动 · 低电量模式" : "自动 · 电量偏低"
            } else if isGame {
                targetHz = cfg.game_hz
                reason = "自动 · 游戏加速"
            } else if cfg.idle_drop && idle >= idleThreshold {
                targetHz = 60
                reason = "自动 · 静置省电"
            } else {
                targetHz = (cfg.daily_hz == 90) ? 90 : 120
                reason = "自动 · 日常交互"
            }
        }

        let targetIdx = modeIndex(forHz: targetHz)
        let curIdx = readSysctlInt32("machdep.sm8750_dpu_mode") ?? lastAppliedMode
        if curIdx != targetIdx {
            if writeSysctlInt32("machdep.sm8750_dpu_mode", targetIdx) {
                lastAppliedMode = targetIdx
                lastReason = reason
                saveState(RefreshState(
                    active_hz: hz(forModeIndex: targetIdx),
                    mode_index: Int(targetIdx),
                    config_mode: cfg.mode,
                    reason: reason,
                    idle_sec: idle,
                    low_power: cachedLowPower || cachedBattLow,
                    display_on: true,
                    updated_at: now
                ))
                lastStateWrite = now
            }
        } else if reason != lastReason || (now - lastStateWrite) >= 1.5 {
            lastAppliedMode = curIdx
            lastReason = reason
            saveState(RefreshState(
                active_hz: hz(forModeIndex: curIdx),
                mode_index: Int(curIdx),
                config_mode: cfg.mode,
                reason: reason,
                idle_sec: idle,
                low_power: cachedLowPower || cachedBattLow,
                display_on: true,
                updated_at: now
            ))
            lastStateWrite = now
        }
    }

    usleep(100_000) // 100 ms poll: instant wake on touch, < 0.05% CPU
}
