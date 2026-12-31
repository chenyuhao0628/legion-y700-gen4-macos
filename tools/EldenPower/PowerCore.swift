// SPDX-License-Identifier: BSD-2-Clause-Patent
// EldenPower shared model: sysctl contract, OPP tables, validation and presets.
// Used by both the root daemon (elden-powerd) and the SwiftUI app (EldenPower.app).

import Foundation

public enum PowerLimits {
    // SM8750P TB322FC OPP tables (kHz), lowest -> highest.
    public static let cpu0Opps: [Int] = [
        384000, 556800, 748800, 960000, 1152000, 1363200, 1555200, 1785600,
        1996800, 2227200, 2400000, 2745600, 2918400, 3072000, 3321600, 3532800
    ]
    public static let cpu1Opps: [Int] = [
        1017600, 1209600, 1401600, 1689600, 1958400, 2246400, 2438400, 2649600,
        2745600, 2841600, 3072000, 3321600, 3532800, 3801600, 4089600, 4320000
    ]
    public static let gpuOpps: [Int] = [
        160, 222, 342, 389, 443, 525, 607, 660, 734, 832, 900, 967, 1050, 1100
    ]

    public static let cpu0MaxKhz = cpu0Opps.last!
    public static let cpu1MaxKhz = cpu1Opps.last!
    public static let gpuMaxMhz = gpuOpps.last!

    public static let maxRateLimitUs = 50000
    public static let gpuBusyMin = 300
    public static let gpuBusyMax = 900

    /// Snap a CPU cap/fixed value to the largest OPP not above it. 0 means firmware maximum.
    public static func snapCPU(_ khz: Int, opps: [Int]) -> Int {
        guard khz > 0 else { return 0 }
        if khz >= opps.last! { return 0 }
        var best = opps[0]
        for o in opps where o <= khz { best = o }
        return best
    }

    public static func snapCPU0(_ khz: Int) -> Int { snapCPU(khz, opps: cpu0Opps) }
    public static func snapCPU1(_ khz: Int) -> Int { snapCPU(khz, opps: cpu1Opps) }

    /// Snap a GPU ceiling to an OPP. 0 means no ceiling (fused maximum).
    public static func snapGPU(_ mhz: Int, available: Int = gpuMaxMhz) -> Int {
        guard mhz > 0 else { return 0 }
        let top = max(gpuOpps.first!, min(available, gpuMaxMhz))
        if mhz >= top { return 0 }
        var best = gpuOpps.first!
        for o in gpuOpps where o <= mhz && o <= top { best = o }
        return best
    }

    /// Largest OPP index not above khz; 0 maps to the top OPP.
    public static func displayIndex(for khz: Int, opps: [Int]) -> Int {
        if khz <= 0 { return opps.count - 1 }
        var idx = 0
        for (i, o) in opps.enumerated() where o <= khz { idx = i }
        return idx
    }

    /// Value written for a display index; the top index maps to 0 (firmware maximum).
    public static func value(forDisplayIndex idx: Int, opps: [Int]) -> Int {
        let clamped = max(0, min(idx, opps.count - 1))
        return clamped >= opps.count - 1 ? 0 : opps[clamped]
    }
}

public enum PowerPreset: String, CaseIterable, Identifiable {
    case eco, balanced, aggressive, custom
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .eco: return "省电"
        case .balanced: return "标准"
        case .aggressive: return "激进"
        case .custom: return "自定义"
        }
    }
}

public struct PowerConfig: Codable, Equatable {
    // Master switches
    public var enabled: Bool = true
    public var apply_on_boot: Bool = true
    public var takeover: Bool = true

    // CPU frequency policy (kern.erhai_cpu.*)
    public var cpu_mode: Int = 2                 // 0 boot/default, 1 fixed, 2 schedutil dynamic
    public var cpu0_max_khz: Int = 3072000       // cap0_khz, 0 = firmware maximum
    public var cpu1_max_khz: Int = 3801600       // cap1_khz, 0 = firmware maximum
    public var cpu0_fixed_khz: Int = 0           // fixed0_khz (mode 1), 0 = firmware maximum
    public var cpu1_fixed_khz: Int = 0           // fixed1_khz (mode 1)
    public var cpu0_min_khz: Int = 0             // min0_khz (only on kernels that expose it)
    public var cpu1_min_khz: Int = 0             // min1_khz (only on kernels that expose it)

    // GPU (machdep.sm8750_gpu_*)
    public var gpu_max_mhz: Int = 967            // 0 = no ceiling
    public var gpu_min_mhz: Int = 0              // optional, only on kernels that expose it
    public var gpu_busy_target: Int = 0          // optional, 0 = kernel default (750)
    public var gpu_boost: Bool = false           // optional machdep.sm8750_gpu_boost

    // Boost / turbo behaviour
    public var all_clusters: Bool = false        // allow utility/background work on Prime cluster
    public var interactive_floor_mode: Int = 1   // 0 off, 1 UI/AboveUI/RT, 2 legacy non-bg/util
    public var up_rate_limit_us: Int = 0         // min rising OPP interval, 0 = hw floor
    public var down_rate_limit_us: Int = 1000    // min active lowering interval, 0 = hw floor
    public var thermal_smooth: Bool = true       // damped 85 C thermal envelope

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PowerConfig()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        apply_on_boot = try c.decodeIfPresent(Bool.self, forKey: .apply_on_boot) ?? d.apply_on_boot
        takeover = try c.decodeIfPresent(Bool.self, forKey: .takeover) ?? d.takeover
        cpu_mode = try c.decodeIfPresent(Int.self, forKey: .cpu_mode) ?? d.cpu_mode
        cpu0_max_khz = try c.decodeIfPresent(Int.self, forKey: .cpu0_max_khz) ?? d.cpu0_max_khz
        cpu1_max_khz = try c.decodeIfPresent(Int.self, forKey: .cpu1_max_khz) ?? d.cpu1_max_khz
        cpu0_fixed_khz = try c.decodeIfPresent(Int.self, forKey: .cpu0_fixed_khz) ?? d.cpu0_fixed_khz
        cpu1_fixed_khz = try c.decodeIfPresent(Int.self, forKey: .cpu1_fixed_khz) ?? d.cpu1_fixed_khz
        cpu0_min_khz = try c.decodeIfPresent(Int.self, forKey: .cpu0_min_khz) ?? d.cpu0_min_khz
        cpu1_min_khz = try c.decodeIfPresent(Int.self, forKey: .cpu1_min_khz) ?? d.cpu1_min_khz
        gpu_max_mhz = try c.decodeIfPresent(Int.self, forKey: .gpu_max_mhz) ?? d.gpu_max_mhz
        gpu_min_mhz = try c.decodeIfPresent(Int.self, forKey: .gpu_min_mhz) ?? d.gpu_min_mhz
        gpu_busy_target = try c.decodeIfPresent(Int.self, forKey: .gpu_busy_target) ?? d.gpu_busy_target
        gpu_boost = try c.decodeIfPresent(Bool.self, forKey: .gpu_boost) ?? d.gpu_boost
        all_clusters = try c.decodeIfPresent(Bool.self, forKey: .all_clusters) ?? d.all_clusters
        interactive_floor_mode = try c.decodeIfPresent(Int.self, forKey: .interactive_floor_mode) ?? d.interactive_floor_mode
        up_rate_limit_us = try c.decodeIfPresent(Int.self, forKey: .up_rate_limit_us) ?? d.up_rate_limit_us
        down_rate_limit_us = try c.decodeIfPresent(Int.self, forKey: .down_rate_limit_us) ?? d.down_rate_limit_us
        thermal_smooth = try c.decodeIfPresent(Bool.self, forKey: .thermal_smooth) ?? d.thermal_smooth
    }

    public static func preset(_ p: PowerPreset) -> PowerConfig {
        var c = PowerConfig()
        switch p {
        case .eco:
            c.cpu0_max_khz = 1996800
            c.cpu1_max_khz = 2246400
            c.gpu_max_mhz = 525
            c.all_clusters = false
            c.interactive_floor_mode = 1
            c.up_rate_limit_us = 0
            c.down_rate_limit_us = 1000
            c.thermal_smooth = true
        case .balanced:
            c.cpu0_max_khz = 3072000
            c.cpu1_max_khz = 3801600
            c.gpu_max_mhz = 967
            c.all_clusters = false
            c.interactive_floor_mode = 1
            c.up_rate_limit_us = 0
            c.down_rate_limit_us = 1000
            c.thermal_smooth = true
        case .aggressive:
            c.cpu0_max_khz = 0
            c.cpu1_max_khz = 0
            c.gpu_max_mhz = 0
            c.all_clusters = true
            c.interactive_floor_mode = 2
            c.up_rate_limit_us = 0
            c.down_rate_limit_us = 20000
            c.thermal_smooth = false
        case .custom:
            break
        }
        c.cpu_mode = 2
        c.cpu0_fixed_khz = 0
        c.cpu1_fixed_khz = 0
        return c
    }

    public mutating func applyPreset(_ p: PowerPreset) {
        guard p != .custom else { return }
        let keepEnabled = enabled, keepBoot = apply_on_boot, keepTakeover = takeover
        let keepMin0 = cpu0_min_khz, keepMin1 = cpu1_min_khz
        let keepGpuMin = gpu_min_mhz, keepGpuBusy = gpu_busy_target, keepGpuBoost = gpu_boost
        self = PowerConfig.preset(p)
        enabled = keepEnabled
        apply_on_boot = keepBoot
        takeover = keepTakeover
        cpu0_min_khz = keepMin0
        cpu1_min_khz = keepMin1
        gpu_min_mhz = keepGpuMin
        gpu_busy_target = keepGpuBusy
        gpu_boost = keepGpuBoost
    }

    /// Which preset matches the current frequency/boost fields, or .custom.
    public var matchedPreset: PowerPreset {
        for p in [PowerPreset.eco, .balanced, .aggressive] {
            let ref = PowerConfig.preset(p)
            if cpu_mode == ref.cpu_mode &&
               cpu0_max_khz == ref.cpu0_max_khz && cpu1_max_khz == ref.cpu1_max_khz &&
               gpu_max_mhz == ref.gpu_max_mhz &&
               all_clusters == ref.all_clusters &&
               interactive_floor_mode == ref.interactive_floor_mode &&
               up_rate_limit_us == ref.up_rate_limit_us &&
               down_rate_limit_us == ref.down_rate_limit_us &&
               thermal_smooth == ref.thermal_smooth {
                return p
            }
        }
        return .custom
    }
}

public struct PowerState: Codable, Equatable {
    public var running: Bool = false
    public var enabled: Bool = false
    public var takeover_active: Bool = false
    public var error: String = ""
    public var updated_at: Double = 0

    public var cpu_mode: Int = 0
    public var cpu0_cap_khz: Int = 0
    public var cpu1_cap_khz: Int = 0
    public var cpu0_fixed_khz: Int = 0
    public var cpu1_fixed_khz: Int = 0
    public var cpu0_min_khz: Int = 0
    public var cpu1_min_khz: Int = 0
    public var cpu0_current_khz: Int = 0
    public var cpu1_current_khz: Int = 0
    public var cpu0_max_khz: Int = 3532800
    public var cpu1_max_khz: Int = 4320000

    public var gpu_max_mhz: Int = 0
    public var gpu_min_mhz: Int = 0
    public var gpu_busy_target: Int = 0
    public var gpu_boost: Int = 0
    public var gpu_available_mhz: Int = 1100
    public var gpu_current_mhz: Int = 0

    public var all_clusters: Int = 0
    public var interactive_floor_mode: Int = 0
    public var up_rate_limit_us: Int = 0
    public var down_rate_limit_us: Int = 0
    public var thermal_smooth: Int = 0

    public var cpu0_temp_c: Double = 0
    public var cpu1_temp_c: Double = 0
    public var gpu_temp_c: Double = 0
    public var skin_temp_c: Double = 0
    public var thermal_state: Int = 0

    public var battery_percent: Int = 0
    public var battery_external: Bool = false

    public var supported_min: Bool = false
    public var supported_gpu_min: Bool = false
    public var supported_gpu_busy: Bool = false
    public var supported_gpu_boost: Bool = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PowerState()
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? d.running
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        takeover_active = try c.decodeIfPresent(Bool.self, forKey: .takeover_active) ?? d.takeover_active
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? d.error
        updated_at = try c.decodeIfPresent(Double.self, forKey: .updated_at) ?? d.updated_at
        cpu_mode = try c.decodeIfPresent(Int.self, forKey: .cpu_mode) ?? d.cpu_mode
        cpu0_cap_khz = try c.decodeIfPresent(Int.self, forKey: .cpu0_cap_khz) ?? d.cpu0_cap_khz
        cpu1_cap_khz = try c.decodeIfPresent(Int.self, forKey: .cpu1_cap_khz) ?? d.cpu1_cap_khz
        cpu0_fixed_khz = try c.decodeIfPresent(Int.self, forKey: .cpu0_fixed_khz) ?? d.cpu0_fixed_khz
        cpu1_fixed_khz = try c.decodeIfPresent(Int.self, forKey: .cpu1_fixed_khz) ?? d.cpu1_fixed_khz
        cpu0_min_khz = try c.decodeIfPresent(Int.self, forKey: .cpu0_min_khz) ?? d.cpu0_min_khz
        cpu1_min_khz = try c.decodeIfPresent(Int.self, forKey: .cpu1_min_khz) ?? d.cpu1_min_khz
        cpu0_current_khz = try c.decodeIfPresent(Int.self, forKey: .cpu0_current_khz) ?? d.cpu0_current_khz
        cpu1_current_khz = try c.decodeIfPresent(Int.self, forKey: .cpu1_current_khz) ?? d.cpu1_current_khz
        cpu0_max_khz = try c.decodeIfPresent(Int.self, forKey: .cpu0_max_khz) ?? d.cpu0_max_khz
        cpu1_max_khz = try c.decodeIfPresent(Int.self, forKey: .cpu1_max_khz) ?? d.cpu1_max_khz
        gpu_max_mhz = try c.decodeIfPresent(Int.self, forKey: .gpu_max_mhz) ?? d.gpu_max_mhz
        gpu_min_mhz = try c.decodeIfPresent(Int.self, forKey: .gpu_min_mhz) ?? d.gpu_min_mhz
        gpu_busy_target = try c.decodeIfPresent(Int.self, forKey: .gpu_busy_target) ?? d.gpu_busy_target
        gpu_boost = try c.decodeIfPresent(Int.self, forKey: .gpu_boost) ?? d.gpu_boost
        gpu_available_mhz = try c.decodeIfPresent(Int.self, forKey: .gpu_available_mhz) ?? d.gpu_available_mhz
        gpu_current_mhz = try c.decodeIfPresent(Int.self, forKey: .gpu_current_mhz) ?? d.gpu_current_mhz
        all_clusters = try c.decodeIfPresent(Int.self, forKey: .all_clusters) ?? d.all_clusters
        interactive_floor_mode = try c.decodeIfPresent(Int.self, forKey: .interactive_floor_mode) ?? d.interactive_floor_mode
        up_rate_limit_us = try c.decodeIfPresent(Int.self, forKey: .up_rate_limit_us) ?? d.up_rate_limit_us
        down_rate_limit_us = try c.decodeIfPresent(Int.self, forKey: .down_rate_limit_us) ?? d.down_rate_limit_us
        thermal_smooth = try c.decodeIfPresent(Int.self, forKey: .thermal_smooth) ?? d.thermal_smooth
        cpu0_temp_c = try c.decodeIfPresent(Double.self, forKey: .cpu0_temp_c) ?? d.cpu0_temp_c
        cpu1_temp_c = try c.decodeIfPresent(Double.self, forKey: .cpu1_temp_c) ?? d.cpu1_temp_c
        gpu_temp_c = try c.decodeIfPresent(Double.self, forKey: .gpu_temp_c) ?? d.gpu_temp_c
        skin_temp_c = try c.decodeIfPresent(Double.self, forKey: .skin_temp_c) ?? d.skin_temp_c
        thermal_state = try c.decodeIfPresent(Int.self, forKey: .thermal_state) ?? d.thermal_state
        battery_percent = try c.decodeIfPresent(Int.self, forKey: .battery_percent) ?? d.battery_percent
        battery_external = try c.decodeIfPresent(Bool.self, forKey: .battery_external) ?? d.battery_external
        supported_min = try c.decodeIfPresent(Bool.self, forKey: .supported_min) ?? d.supported_min
        supported_gpu_min = try c.decodeIfPresent(Bool.self, forKey: .supported_gpu_min) ?? d.supported_gpu_min
        supported_gpu_busy = try c.decodeIfPresent(Bool.self, forKey: .supported_gpu_busy) ?? d.supported_gpu_busy
        supported_gpu_boost = try c.decodeIfPresent(Bool.self, forKey: .supported_gpu_boost) ?? d.supported_gpu_boost
    }
}
