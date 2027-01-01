// SPDX-License-Identifier: BSD-2-Clause-Patent
// Protocol v2 SlotManager: manages slot routing, 3s startup handshake timeout,
// 30s/3-crash rolling circuit breaker fallback to official `org.elden.builtin.*` defaults,
// password/secure-field fallback, and safe mode.
import Foundation

@MainActor
final class SlotManager {
    static let shared = SlotManager()

    private(set) var store: EldenSlotSelectionStore
    private(set) var faultedSlotPlugins: Set<String> = []
    private(set) var secureFieldFallbackActive: Bool = false

    var onFallbackTriggered: ((EldenSlotFallbackNotice) -> Void)?
    var onSecureFieldFallbackChanged: ((Bool) -> Void)?
    var onSlotStateChanged: (() -> Void)?

    private var slotStateFileOverride: URL?
    private var safeModeFlagOverride: URL?
    private var layoutConfigFileOverride: URL?
    private var slotBreakers: [String: PluginCircuitBreaker] = [:]
    private var handshakeTimers: [String: DispatchWorkItem] = [:]

    var slotStateURL: URL { slotStateFileOverride ?? EldenPluginPaths.slotStateFile }
    var safeModeFlagURL: URL { safeModeFlagOverride ?? EldenPluginPaths.safeModeFlagFile }
    var layoutConfigURL: URL { layoutConfigFileOverride ?? EldenPluginPaths.layoutConfigFile }

    init(
        slotStateFileOverride: URL? = nil,
        safeModeFlagOverride: URL? = nil,
        layoutConfigFileOverride: URL? = nil
    ) {
        self.slotStateFileOverride = slotStateFileOverride
        self.safeModeFlagOverride = safeModeFlagOverride
        self.layoutConfigFileOverride = layoutConfigFileOverride
        self.store = EldenSlotSelectionStore.migrateFromV1IfNeeded(
            slotStateURL: slotStateFileOverride ?? EldenPluginPaths.slotStateFile,
            layoutURL: layoutConfigFileOverride ?? EldenPluginPaths.layoutConfigFile
        )
    }

    var isSafeModeActive: Bool {
        store.safeMode || EldenSlotSelectionStore.isSafeModeFlagPresent(at: safeModeFlagURL)
    }

    func reloadStore() {
        store = EldenSlotSelectionStore.migrateFromV1IfNeeded(
            slotStateURL: slotStateURL,
            layoutURL: layoutConfigURL
        )
    }

    func setSafeMode(_ enabled: Bool) {
        store.safeMode = enabled
        if !enabled {
            try? FileManager.default.removeItem(at: safeModeFlagURL)
        }
        try? store.save(to: slotStateURL)
        onSlotStateChanged?()
    }

    func resetAllToDefaults() {
        store.resetAllToDefaults()
        try? FileManager.default.removeItem(at: safeModeFlagURL)
        faultedSlotPlugins.removeAll()
        slotBreakers.removeAll()
        cancelAllHandshakeTimers()
        if secureFieldFallbackActive {
            secureFieldFallbackActive = false
            onSecureFieldFallbackChanged?(false)
        }
        try? store.save(to: slotStateURL)
        onSlotStateChanged?()
    }

    func select(_ pluginId: String, for slot: EldenPluginSlot) {
        clearFault(for: pluginId)
        store.activeSlots[slot.rawValue] = pluginId
        try? store.save(to: slotStateURL)
        onSlotStateChanged?()
    }

    func resolvedProviderId(
        for slot: EldenPluginSlot,
        discovered: [EldenDiscoveredPlugin],
        trustStore: EldenPluginTrustStore
    ) -> String {
        if isSafeModeActive {
            return slot.defaultBuiltinId
        }
        if slot == .slotKeyboard && secureFieldFallbackActive {
            return EldenPluginSlot.slotKeyboard.defaultBuiltinId
        }
        guard let selectedId = store.activeSlots[slot.rawValue],
              !selectedId.isEmpty,
              selectedId != slot.defaultBuiltinId else {
            return slot.defaultBuiltinId
        }
        guard !faultedSlotPlugins.contains(selectedId),
              let plugin = discovered.first(where: { $0.id == selectedId }),
              plugin.manifest.parsedSlot == slot else {
            return slot.defaultBuiltinId
        }
        let eval = trustStore.effectiveTrust(for: plugin)
        guard eval.trust == .approved && eval.enabled else {
            return slot.defaultBuiltinId
        }
        return selectedId
    }

    // MARK: - Handshake Timeout & 30s/3-Crash Circuit Breaker

    func beginHandshakeTimer(
        for pluginId: String,
        pluginName: String,
        slot: EldenPluginSlot,
        timeoutSeconds: TimeInterval = 3.0,
        onTrip: @escaping (EldenSlotFallbackNotice) -> Void
    ) {
        handshakeTimers.removeValue(forKey: pluginId)?.cancel()
        let secs = max(0.05, timeoutSeconds)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.handshakeTimers.removeValue(forKey: pluginId) != nil else { return }
            let label = secs >= 1.0 ? "\(Int(secs.rounded())) 秒" : String(format: "%.2f 秒", secs)
            let reason = "启动超时（超过 \(label)未完成握手），已自动回退官方默认"
            let notice = self.tripFallback(pluginId: pluginId, pluginName: pluginName, slot: slot, reason: reason)
            onTrip(notice)
        }
        handshakeTimers[pluginId] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + secs, execute: work)
    }

    func markHandshakeCompleted(for pluginId: String) {
        handshakeTimers.removeValue(forKey: pluginId)?.cancel()
    }

    func cancelAllHandshakeTimers() {
        for (_, work) in handshakeTimers {
            work.cancel()
        }
        handshakeTimers.removeAll()
    }

    func recordSlotCrash(
        pluginId: String,
        pluginName: String,
        slot: EldenPluginSlot,
        exitCode: Int32,
        at now: TimeInterval
    ) -> EldenSlotFallbackNotice? {
        markHandshakeCompleted(for: pluginId)
        var breaker = slotBreakers[pluginId] ?? PluginCircuitBreaker(maxCrashes: 3, windowSeconds: 30.0)
        let tripped = breaker.recordCrash(at: now)
        slotBreakers[pluginId] = breaker
        guard tripped else { return nil }
        let reason = "30 秒内异常退出达到 3 次（退出码 \(exitCode)），已自动回退官方默认"
        return tripFallback(pluginId: pluginId, pluginName: pluginName, slot: slot, reason: reason)
    }

    @discardableResult
    func tripFallback(
        pluginId: String,
        pluginName: String,
        slot: EldenPluginSlot,
        reason: String
    ) -> EldenSlotFallbackNotice {
        markHandshakeCompleted(for: pluginId)
        faultedSlotPlugins.insert(pluginId)
        store.activeSlots[slot.rawValue] = slot.defaultBuiltinId
        let notice = EldenSlotFallbackNotice(
            slot: slot.rawValue,
            failedPluginId: pluginId,
            failedPluginName: pluginName,
            fallbackId: slot.defaultBuiltinId,
            reason: reason,
            timestamp: Date().timeIntervalSince1970
        )
        store.lastFallbackNotice = notice
        try? store.save(to: slotStateURL)
        onFallbackTriggered?(notice)
        onSlotStateChanged?()
        return notice
    }

    func clearFault(for pluginId: String) {
        faultedSlotPlugins.remove(pluginId)
        slotBreakers[pluginId]?.reset()
    }

    // MARK: - Password / Secure Field Fallback

    @discardableResult
    func updateSecureFieldState(
        isSecure: Bool,
        activeKeyboardPlugin: EldenDiscoveredPlugin?,
        trustStore: EldenPluginTrustStore
    ) -> Bool {
        let shouldFallback: Bool
        if isSecure,
           let plugin = activeKeyboardPlugin,
           plugin.source != .builtin,
           plugin.manifest.parsedKind == .slotProvider,
           !trustStore.isSecureFieldExplicitlyApproved(for: plugin) {
            shouldFallback = true
        } else {
            shouldFallback = false
        }
        if shouldFallback != secureFieldFallbackActive {
            secureFieldFallbackActive = shouldFallback
            onSecureFieldFallbackChanged?(shouldFallback)
            onSlotStateChanged?()
        }
        return secureFieldFallbackActive
    }
}
