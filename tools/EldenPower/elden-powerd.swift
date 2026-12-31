// SPDX-License-Identifier: BSD-2-Clause-Patent
// elden-powerd — root LaunchDaemon that owns CPU/GPU frequency and boost policy on
// Lenovo Legion Y700 Gen 4 (TB322FC / SM8750P, macOS). It can take over from the
// stock elden-refreshd power loop so custom settings are not overwritten.

import Foundation
import IOKit
import Darwin

private let kEnv = ProcessInfo.processInfo.environment
private let kConfigPath = kEnv["ELDEN_POWER_CONFIG_PATH"] ?? "/Users/Shared/elden-power.json"
private let kStatePath  = kEnv["ELDEN_POWER_STATE_PATH"] ?? "/Users/Shared/elden-power-state.json"
private let kBootMarker = kEnv["ELDEN_POWER_BOOT_MARKER"] ?? "/var/run/elden-powerd.boot"
private let kDryRun = kEnv["ELDEN_POWER_DRY_RUN"] == "1"
private let kRefreshLabel = "org.elden.refreshd"
private let kRefreshPlist = "/Library/LaunchDaemons/org.elden.refreshd.plist"

private let kCpuModeKey = "kern.erhai_cpu.mode"
private let kFixed0Key = "kern.erhai_cpu.fixed0_khz"
private let kFixed1Key = "kern.erhai_cpu.fixed1_khz"
private let kCap0Key = "kern.erhai_cpu.cap0_khz"
private let kCap1Key = "kern.erhai_cpu.cap1_khz"
private let kMin0Key = "kern.erhai_cpu.min0_khz"
private let kMin1Key = "kern.erhai_cpu.min1_khz"
private let kAllClustersKey = "kern.erhai_cpu.all_clusters"
private let kFloorModeKey = "kern.erhai_cpu.interactive_floor_mode"
private let kUpRateKey = "kern.erhai_cpu.up_rate_limit_us"
private let kDownRateKey = "kern.erhai_cpu.down_rate_limit_us"
private let kThermalSmoothKey = "kern.erhai_cpu.thermal_smooth"
private let kGpuMaxKey = "machdep.sm8750_gpu_max_mhz"
private let kGpuMinKey = "machdep.sm8750_gpu_min_mhz"
private let kGpuBusyKey = "machdep.sm8750_gpu_busy_target"
private let kGpuBoostKey = "machdep.sm8750_gpu_boost"
private let kGpuAvailKey = "machdep.sm8750_gpu_max_available_mhz"
private let kGpuBusyStatsKey = "machdep.sm8750_gpu_busy"

private let allKnownKeys: [String] = [
    kCpuModeKey, kFixed0Key, kFixed1Key, kCap0Key, kCap1Key, kMin0Key, kMin1Key,
    kAllClustersKey, kFloorModeKey, kUpRateKey, kDownRateKey, kThermalSmoothKey,
    kGpuMaxKey, kGpuMinKey, kGpuBusyKey, kGpuBoostKey
]

// MARK: - Sysctl helpers

private func readSysctlInt32(_ name: String) -> Int32? {
    var val: Int32 = 0
    var sz = MemoryLayout<Int32>.size
    guard sysctlbyname(name, &val, &sz, nil, 0) == 0 else { return nil }
    return val
}

private func writeSysctlInt32(_ name: String, _ newVal: Int32) -> Int32 {
    var v = newVal
    errno = 0
    if sysctlbyname(name, nil, nil, &v, MemoryLayout<Int32>.size) == 0 { return 0 }
    return errno == 0 ? EIO : errno
}

private func readSysctlString(_ name: String) -> String? {
    var sz = 0
    guard sysctlbyname(name, nil, &sz, nil, 0) == 0, sz > 0 else { return nil }
    var buf = [CChar](repeating: 0, count: sz + 1)
    guard sysctlbyname(name, &buf, &sz, nil, 0) == 0 else { return nil }
    return String(cString: buf)
}

private func errnoText(_ e: Int32) -> String {
    switch e {
    case EPERM, EACCES: return "无权限"
    case EINVAL: return "参数无效"
    case EOPNOTSUPP: return "内核不支持"
    case ENOENT: return "节点不存在"
    default: return "errno \(e)"
    }
}

// MARK: - IOKit helpers

private func serviceProperties(_ className: String) -> [String: Any]? {
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(className))
    guard svc != IO_OBJECT_NULL else { return nil }
    defer { IOObjectRelease(svc) }
    var propsRef: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(svc, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
          let dict = propsRef?.takeRetainedValue() as? [String: Any] else { return nil }
    return dict
}

private func number(_ dict: [String: Any]?, _ key: String) -> Double? {
    guard let v = dict?[key] else { return nil }
    if let n = v as? NSNumber { return n.doubleValue }
    if let i = v as? Int { return Double(i) }
    return nil
}

// MARK: - File helpers

private func fileMtime(_ path: String) -> TimeInterval {
    var st = stat()
    guard stat(path, &st) == 0 else { return 0 }
    return Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) * 1e-9
}

private func loadConfig() -> PowerConfig? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: kConfigPath)) else { return nil }
    return try? JSONDecoder().decode(PowerConfig.self, from: data)
}

private func saveConfig(_ cfg: PowerConfig) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? enc.encode(cfg) else { return }
    // Non-atomic write avoids sticky /Users/Shared rename restrictions for the GUI user.
    if (try? data.write(to: URL(fileURLWithPath: kConfigPath))) != nil {
        chmod(kConfigPath, 0o666)
    }
}

private func ensureConfig() -> PowerConfig {
    if let cfg = loadConfig() {
        chmod(kConfigPath, 0o666)
        return cfg
    }
    let cfg = PowerConfig()
    saveConfig(cfg)
    return cfg
}

private func saveState(_ state: PowerState) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? enc.encode(state) else { return }
    let tmp = kStatePath + ".tmp"
    if (try? data.write(to: URL(fileURLWithPath: tmp), options: .atomic)) != nil {
        chmod(tmp, 0o644)
        rename(tmp, kStatePath)
    }
}

// MARK: - Launchctl / takeover

@discardableResult
private func runLaunchctl(_ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    } catch {
        return -1
    }
}

private func refreshdLoaded() -> Bool {
    runLaunchctl(["print", "system/\(kRefreshLabel)"]) == 0
}

private func stopRefreshd() {
    if kDryRun { return }
    if refreshdLoaded() {
        runLaunchctl(["bootout", "system/\(kRefreshLabel)"])
    }
    runLaunchctl(["disable", "system/\(kRefreshLabel)"])
}

private func restoreRefreshd() {
    if kDryRun { return }
    runLaunchctl(["enable", "system/\(kRefreshLabel)"])
    if !refreshdLoaded(), FileManager.default.fileExists(atPath: kRefreshPlist) {
        runLaunchctl(["bootstrap", "system", kRefreshPlist])
    }
}

// MARK: - Hardware support probe

private struct Support {
    var min0 = false
    var min1 = false
    var gpuMin = false
    var gpuBusy = false
    var gpuBoost = false
    var gpuAvailable = 1100
    var cpu0Max = PowerLimits.cpu0MaxKhz
    var cpu1Max = PowerLimits.cpu1MaxKhz
}

private func probeSupport() -> Support {
    var s = Support()
    s.min0 = readSysctlInt32(kMin0Key) != nil
    s.min1 = readSysctlInt32(kMin1Key) != nil
    s.gpuMin = readSysctlInt32(kGpuMinKey) != nil
    s.gpuBusy = readSysctlInt32(kGpuBusyKey) != nil
    s.gpuBoost = readSysctlInt32(kGpuBoostKey) != nil
    if let avail = readSysctlInt32(kGpuAvailKey), avail > 0 { s.gpuAvailable = Int(avail) }
    let props = serviceProperties("Sm8750Thermal")
    if let m0 = number(props, "cpu0-max-khz"), m0 > 0 { s.cpu0Max = Int(m0) }
    if let m1 = number(props, "cpu1-max-khz"), m1 > 0 { s.cpu1Max = Int(m1) }
    return s
}

private func captureInitial() -> [String: Int32] {
    var out: [String: Int32] = [:]
    for key in allKnownKeys {
        if let v = readSysctlInt32(key) { out[key] = v }
    }
    return out
}

private func restoreInitial(_ initial: [String: Int32]) {
    if kDryRun { return }
    for (key, target) in initial {
        guard let cur = readSysctlInt32(key), cur != target else { continue }
        _ = writeSysctlInt32(key, target)
    }
}

// MARK: - Apply policy

private func clampInt(_ v: Int, _ lo: Int, _ hi: Int) -> Int {
    return max(lo, min(hi, v))
}

private func setRequired(_ key: String, _ value: Int, _ errs: inout [String]) -> Bool {
    guard let cur = readSysctlInt32(key) else {
        errs.append("\(key) 不可用")
        return false
    }
    let target = Int32(clamping: value)
    if cur == target { return true }
    let e = writeSysctlInt32(key, target)
    if e == 0, readSysctlInt32(key) == target { return true }
    errs.append("\(key) 写入失败(\(errnoText(e)))")
    return false
}

private func setOptional(_ key: String, _ value: Int, _ errs: inout [String]) -> Bool {
    guard let cur = readSysctlInt32(key) else { return false }
    let target = Int32(clamping: value)
    if cur == target { return true }
    let e = writeSysctlInt32(key, target)
    if e == 0, readSysctlInt32(key) == target { return true }
    errs.append("\(key) 写入失败(\(errnoText(e)))")
    return false
}

private func applyConfig(_ cfg: PowerConfig, _ sup: Support) -> String {
    if kDryRun { return "" }
    var errs: [String] = []

    let cap0 = PowerLimits.snapCPU0(cfg.cpu0_max_khz)
    let cap1 = PowerLimits.snapCPU1(cfg.cpu1_max_khz)
    let fixed0 = PowerLimits.snapCPU0(cfg.cpu0_fixed_khz)
    let fixed1 = PowerLimits.snapCPU1(cfg.cpu1_fixed_khz)

    // 1. Write fixed/caps first so a mode switch never sees stale ceilings.
    _ = setRequired(kFixed0Key, fixed0, &errs)
    _ = setRequired(kFixed1Key, fixed1, &errs)
    _ = setRequired(kCap0Key, cap0, &errs)
    _ = setRequired(kCap1Key, cap1, &errs)

    if sup.min0 {
        var min0 = PowerLimits.snapCPU0(cfg.cpu0_min_khz)
        if cap0 != 0 && min0 != 0 && min0 > cap0 { min0 = cap0 }
        _ = setOptional(kMin0Key, min0, &errs)
    }
    if sup.min1 {
        var min1 = PowerLimits.snapCPU1(cfg.cpu1_min_khz)
        if cap1 != 0 && min1 != 0 && min1 > cap1 { min1 = cap1 }
        _ = setOptional(kMin1Key, min1, &errs)
    }

    // 2. Boost / turbo behaviour.
    _ = setRequired(kAllClustersKey, cfg.all_clusters ? 1 : 0, &errs)
    _ = setRequired(kFloorModeKey, clampInt(cfg.interactive_floor_mode, 0, 2), &errs)
    _ = setRequired(kUpRateKey, clampInt(cfg.up_rate_limit_us, 0, PowerLimits.maxRateLimitUs), &errs)
    _ = setRequired(kDownRateKey, clampInt(cfg.down_rate_limit_us, 0, PowerLimits.maxRateLimitUs), &errs)
    _ = setRequired(kThermalSmoothKey, cfg.thermal_smooth ? 1 : 0, &errs)

    // 3. GPU ceiling and optional GPU knobs.
    let gpuMax = PowerLimits.snapGPU(cfg.gpu_max_mhz, available: sup.gpuAvailable)
    _ = setRequired(kGpuMaxKey, gpuMax, &errs)

    if sup.gpuMin {
        var gmin = cfg.gpu_min_mhz > 0 ? PowerLimits.snapGPU(cfg.gpu_min_mhz, available: sup.gpuAvailable) : 0
        let capForMin = gpuMax == 0 ? sup.gpuAvailable : gpuMax
        if gmin > capForMin { gmin = capForMin }
        _ = setOptional(kGpuMinKey, gmin, &errs)
    }
    if sup.gpuBusy {
        let bt = cfg.gpu_busy_target == 0 ? 0 : clampInt(cfg.gpu_busy_target, PowerLimits.gpuBusyMin, PowerLimits.gpuBusyMax)
        _ = setOptional(kGpuBusyKey, bt, &errs)
    }
    if sup.gpuBoost {
        let want: Int32 = cfg.gpu_boost ? 1 : 0
        if let cur = readSysctlInt32(kGpuBoostKey), cur != want {
            let e = writeSysctlInt32(kGpuBoostKey, want)
            if e != 0 {
                if cfg.gpu_boost && (e == EPERM || e == EACCES) {
                    errs.append("GPU Boost 不可用（需要启动参数 sm8750-gpu-boost=1）")
                } else {
                    errs.append("\(kGpuBoostKey) 写入失败(\(errnoText(e)))")
                }
            }
        }
    }

    // 4. CPU mode last: 0 boot/default, 1 fixed, 2 schedutil dynamic.
    let mode = clampInt(cfg.cpu_mode, 0, 2)
    if !setRequired(kCpuModeKey, mode, &errs), mode == 2 {
        errs.append("动态调度未就绪，已保留内核当前模式")
    }

    return errs.joined(separator: "；")
}

// MARK: - Telemetry

private func parseGpuBusyStats() -> [Int: Int] {
    guard let s = readSysctlString(kGpuBusyStatsKey) else { return [:] }
    guard let range = s.range(of: "ms_at_mhz") else { return [:] }
    var out: [Int: Int] = [:]
    for token in s[range.upperBound...].split(separator: " ") {
        let parts = token.split(separator: ":")
        guard parts.count == 2, let mhz = Int(parts[0]), let ms = Int(parts[1]) else { continue }
        out[mhz] = ms
    }
    return out
}

private struct TelemetryCache {
    var prevGpuBusy: [Int: Int] = [:]
    var gpuCurrent = 0
}

private func collectState(cfg: PowerConfig, enabled: Bool, takeoverActive: Bool,
                          error: String, support: Support,
                          cache: inout TelemetryCache) -> PowerState {
    var st = PowerState()
    st.running = true
    st.enabled = enabled
    st.takeover_active = takeoverActive
    st.error = error
    st.updated_at = Date().timeIntervalSince1970

    st.cpu_mode = Int(readSysctlInt32(kCpuModeKey) ?? 0)
    st.cpu0_cap_khz = Int(readSysctlInt32(kCap0Key) ?? 0)
    st.cpu1_cap_khz = Int(readSysctlInt32(kCap1Key) ?? 0)
    st.cpu0_fixed_khz = Int(readSysctlInt32(kFixed0Key) ?? 0)
    st.cpu1_fixed_khz = Int(readSysctlInt32(kFixed1Key) ?? 0)
    st.cpu0_min_khz = Int(readSysctlInt32(kMin0Key) ?? 0)
    st.cpu1_min_khz = Int(readSysctlInt32(kMin1Key) ?? 0)
    st.gpu_max_mhz = Int(readSysctlInt32(kGpuMaxKey) ?? 0)
    st.gpu_min_mhz = Int(readSysctlInt32(kGpuMinKey) ?? 0)
    st.gpu_busy_target = Int(readSysctlInt32(kGpuBusyKey) ?? 0)
    st.gpu_boost = Int(readSysctlInt32(kGpuBoostKey) ?? 0)
    st.gpu_available_mhz = support.gpuAvailable
    st.cpu0_max_khz = support.cpu0Max
    st.cpu1_max_khz = support.cpu1Max
    st.all_clusters = Int(readSysctlInt32(kAllClustersKey) ?? 0)
    st.interactive_floor_mode = Int(readSysctlInt32(kFloorModeKey) ?? 0)
    st.up_rate_limit_us = Int(readSysctlInt32(kUpRateKey) ?? 0)
    st.down_rate_limit_us = Int(readSysctlInt32(kDownRateKey) ?? 0)
    st.thermal_smooth = Int(readSysctlInt32(kThermalSmoothKey) ?? 0)

    let props = serviceProperties("Sm8750Thermal")
    st.cpu0_current_khz = Int(number(props, "cpu0-current-khz") ?? number(props, "cpu0-target-khz") ?? 0)
    st.cpu1_current_khz = Int(number(props, "cpu1-current-khz") ?? number(props, "cpu1-target-khz") ?? 0)
    st.cpu0_temp_c = (number(props, "cpu0-temp-deci-c") ?? 0) / 10
    st.cpu1_temp_c = (number(props, "cpu1-temp-deci-c") ?? 0) / 10
    st.gpu_temp_c = (number(props, "gpu-temp-deci-c") ?? 0) / 10
    st.skin_temp_c = (number(props, "skin-mC") ?? 0) / 1000
    st.thermal_state = Int(number(props, "thermal-state") ?? 0)

    let batt = serviceProperties("AppleSmartBattery")
    st.battery_percent = Int(number(batt, "CurrentCapacity") ?? 0)
    if let ext = batt?["ExternalConnected"] as? NSNumber { st.battery_external = ext.boolValue }

    st.supported_min = support.min0 || support.min1
    st.supported_gpu_min = support.gpuMin
    st.supported_gpu_busy = support.gpuBusy
    st.supported_gpu_boost = support.gpuBoost

    // Approximate current GPU frequency from the frame-weighted residency counters.
    let busy = parseGpuBusyStats()
    if !busy.isEmpty {
        var bestMhz = cache.gpuCurrent
        var bestDelta = 0
        for (mhz, ms) in busy {
            let prev = cache.prevGpuBusy[mhz] ?? ms
            let delta = ms - prev
            if delta > bestDelta {
                bestDelta = delta
                bestMhz = mhz
            }
        }
        if bestDelta > 0 { cache.gpuCurrent = bestMhz }
        cache.prevGpuBusy = busy
    }
    st.gpu_current_mhz = cache.gpuCurrent
    return st
}

// MARK: - Main

private var gTerminate: sig_atomic_t = 0
private func handleTerminate(_ sig: Int32) { gTerminate = 1 }

@main
enum PowerDaemonMain {
    static func main() {
        signal(SIGTERM, handleTerminate)
        signal(SIGINT, handleTerminate)
        signal(SIGHUP, handleTerminate)

        var cfg = ensureConfig()
        let bootEpoch = Int(Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime)
        let marker = (try? String(contentsOfFile: kBootMarker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstStartThisBoot = marker != "\(bootEpoch)"
        if firstStartThisBoot {
            if !cfg.apply_on_boot {
                cfg.enabled = false
                saveConfig(cfg)
            }
            try? "\(bootEpoch)".write(toFile: kBootMarker, atomically: true, encoding: .utf8)
        }

        let initial = captureInitial()
        let support = probeSupport()
        var takeoverActive = false
        var lastApplied: PowerConfig? = nil
        var lastApplyAt = -Double.infinity
        var lastStateAt = -Double.infinity
        var lastConfigMtime = fileMtime(kConfigPath)
        var lastTakeoverCheck = -Double.infinity
        var error = ""
        var cache = TelemetryCache()

        while gTerminate == 0 {
            let now = Date().timeIntervalSince1970
            let mtime = fileMtime(kConfigPath)
            if mtime != lastConfigMtime {
                if let loaded = loadConfig() {
                    cfg = loaded
                    lastConfigMtime = mtime
                }
            }

            if !cfg.enabled {
                if takeoverActive {
                    restoreRefreshd()
                    takeoverActive = false
                }
                if lastApplied != nil {
                    restoreInitial(initial)
                    lastApplied = nil
                }
                error = ""
            } else {
                if cfg.takeover && !takeoverActive {
                    stopRefreshd()
                    takeoverActive = true
                    usleep(300_000) // let refreshd's exit restore finish before we apply
                } else if !cfg.takeover && takeoverActive {
                    restoreRefreshd()
                    takeoverActive = false
                }
                if takeoverActive && now - lastTakeoverCheck >= 10.0 {
                    lastTakeoverCheck = now
                    if !kDryRun && refreshdLoaded() {
                        stopRefreshd()
                        usleep(200_000)
                    }
                }
                if lastApplied != cfg || now - lastApplyAt >= 1.0 {
                    error = applyConfig(cfg, support)
                    lastApplied = cfg
                    lastApplyAt = now
                }
            }

            if now - lastStateAt >= 0.5 {
                let st = collectState(cfg: cfg, enabled: cfg.enabled, takeoverActive: takeoverActive,
                                      error: error, support: support, cache: &cache)
                saveState(st)
                lastStateAt = now
            }
            usleep(200_000)
        }

        if takeoverActive { restoreRefreshd() }
        if lastApplied != nil { restoreInitial(initial) }
        var st = collectState(cfg: cfg, enabled: false, takeoverActive: false, error: "",
                              support: support, cache: &cache)
        st.running = false
        saveState(st)
    }
}
