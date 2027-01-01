// SPDX-License-Identifier: BSD-2-Clause-Patent
// Protocol v2.1 Scene Automation Engine (`automation.profile`).
// Evaluates reversible condition->action rules against focus, display, power, and clock context
// with strict allowlisting, deduplication, 2s per-rule cooldown, and safe-mode bypass.
import Foundation

struct AutomationTrigger: Codable, Equatable, Sendable {
    let frontAppBundles: [String]?
    let externalDisplayConnected: Bool?
    let onACPower: Bool?
    let hourStart: Int?
    let hourEnd: Int?

    enum CodingKeys: String, CodingKey {
        case frontAppBundles = "front_app_bundles"
        case externalDisplayConnected = "external_display_connected"
        case onACPower = "on_ac_power"
        case hourStart = "hour_start"
        case hourEnd = "hour_end"
    }

    func matches(_ ctx: AutomationContext) -> Bool {
        if let bundles = frontAppBundles, !bundles.isEmpty {
            let current = (ctx.frontBundleId ?? "").lowercased()
            let hit = bundles.contains { pattern in
                let p = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return !p.isEmpty && (current == p || current.hasPrefix(p))
            }
            if !hit { return false }
        }
        if let ext = externalDisplayConnected, ext != ctx.externalDisplayConnected {
            return false
        }
        if let ac = onACPower, ac != ctx.onACPower {
            return false
        }
        if let hs = hourStart, let he = hourEnd, (0...23).contains(hs), (0...23).contains(he) {
            let h = ctx.hourOfDay
            if hs <= he {
                if h < hs || h > he { return false }
            } else {
                // Overnight window (e.g. 22..6)
                if h < hs && h > he { return false }
            }
        }
        return true
    }
}

struct AutomationAction: Codable, Equatable, Sendable {
    let op: String
    let value: String
}

struct AutomationRule: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let trigger: AutomationTrigger
    let actions: [AutomationAction]
}

struct AutomationProfileSpec: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String?
    let rules: [AutomationRule]

    static let defaultId = "org.elden.builtin.automation.default"
    static let defaultProfile = AutomationProfileSpec(
        id: defaultId,
        name: "手动模式（无自动规则）",
        description: "默认不自动切换刷新率、性能档位或外观主题。",
        rules: []
    )
}

struct AutomationContext: Equatable, Sendable {
    let frontBundleId: String?
    let externalDisplayConnected: Bool
    let onACPower: Bool
    let hourOfDay: Int
}

struct AutomationPackRegistry {
    struct LoadedProfile: Identifiable, Equatable, Sendable {
        let spec: AutomationProfileSpec
        let source: EldenPluginSource
        var id: String { spec.id }
    }

    static func loadProfiles(
        builtinDir: URL = EldenPluginPaths.builtinPluginsDir,
        adminDir: URL = EldenPluginPaths.adminPluginsDir,
        userDir: URL = EldenPluginPaths.userPluginsDir,
        safeMode: Bool = false
    ) -> [LoadedProfile] {
        var byId: [String: LoadedProfile] = [AutomationProfileSpec.defaultId: LoadedProfile(spec: .defaultProfile, source: .builtin)]
        var order: [String] = [AutomationProfileSpec.defaultId]
        let discovered = EldenPluginDiscovery.enabledPacks(
            builtinDir: builtinDir, adminDir: adminDir, userDir: userDir
        )
        let decoder = JSONDecoder()
        for plugin in discovered where !plugin.manifest.parsedKind.executesCode && plugin.manifest.parsedSlot == .automationProfile {
            if safeMode && plugin.source != .builtin { continue }
            guard let url = plugin.payloadURL,
                  let data = try? Data(contentsOf: url),
                  let spec = try? decoder.decode(AutomationProfileSpec.self, from: data),
                  !spec.id.isEmpty else { continue }
            if byId[spec.id] == nil { order.append(spec.id) }
            byId[spec.id] = LoadedProfile(spec: spec, source: plugin.source)
        }
        return order.compactMap { byId[$0] }
    }

    static func activeProfile(
        builtinDir: URL = EldenPluginPaths.builtinPluginsDir,
        adminDir: URL = EldenPluginPaths.adminPluginsDir,
        userDir: URL = EldenPluginPaths.userPluginsDir,
        slotStateURL: URL = EldenPluginPaths.slotStateFile,
        safeModeFlagURL: URL = EldenPluginPaths.safeModeFlagFile
    ) -> LoadedProfile {
        let store = EldenSlotSelectionStore.load(from: slotStateURL)
        let safeMode = store.safeMode || EldenSlotSelectionStore.isSafeModeFlagPresent(at: safeModeFlagURL)
        let profiles = loadProfiles(builtinDir: builtinDir, adminDir: adminDir, userDir: userDir, safeMode: safeMode)
        if safeMode {
            return LoadedProfile(spec: .defaultProfile, source: .builtin)
        }
        if let selected = store.activeSlots[EldenPluginSlot.automationProfile.rawValue],
           let found = profiles.first(where: { $0.id == selected }) {
            return found
        }
        return profiles.first ?? LoadedProfile(spec: .defaultProfile, source: .builtin)
    }
}

final class AutomationEvaluator {
    static let allowedOps: Set<String> = [
        "refresh.set",
        "performance.set",
        "charge_limit.set",
        "wifi_low_latency.set",
        "sleep_save.set",
        "brightness.set",
        "volume.set",
        "center.theme.set",
        "keyboard.theme.set",
    ]

    private var lastMatchedRuleIds: Set<String> = []
    private var lastFiredAt: [String: TimeInterval] = [:]
    let cooldownSeconds: TimeInterval

    init(cooldownSeconds: TimeInterval = 2.0) {
        self.cooldownSeconds = max(0.0, cooldownSeconds)
    }

    func reset() {
        lastMatchedRuleIds.removeAll()
        lastFiredAt.removeAll()
    }

    /// Evaluates active profile rules against current context.
    /// Returns only safe, allowlisted actions from newly matched rules respecting cooldown.
    func evaluate(
        profile: AutomationProfileSpec,
        context: AutomationContext,
        safeMode: Bool,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> [AutomationAction] {
        guard !safeMode, !profile.rules.isEmpty else {
            lastMatchedRuleIds.removeAll()
            return []
        }
        var activeIds = Set<String>()
        var emitted: [AutomationAction] = []
        for rule in profile.rules where rule.trigger.matches(context) {
            activeIds.insert(rule.id)
            // Fire only on rising edge (newly matching) and after cooldown expires.
            if lastMatchedRuleIds.contains(rule.id) { continue }
            if let prev = lastFiredAt[rule.id], (now - prev) < cooldownSeconds { continue }
            lastFiredAt[rule.id] = now
            for action in rule.actions {
                let op = action.op.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let val = action.value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard Self.allowedOps.contains(op), !val.isEmpty, val.count <= 128 else { continue }
                emitted.append(AutomationAction(op: op, value: val))
            }
        }
        lastMatchedRuleIds = activeIds
        return emitted
    }
}
