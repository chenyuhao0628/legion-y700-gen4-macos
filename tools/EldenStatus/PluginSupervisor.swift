// SPDX-License-Identifier: BSD-2-Clause-Patent
// Stage 3 Out-of-Process PluginSupervisor & Local Unix Domain Socket JSON-RPC Broker for EldenStatus.app.
// - Zero in-process dlopen: community plugins run in isolated child processes.
// - Local AF_UNIX socket (0600, current UID verified via getpeereid) + per-launch cryptographic token.
// - Strict capability enforcement (telemetry.read, ui.statusbar, ui.card, ui.overlay, input.insert_text).
// - 1.5s RPC action timeout with graceful UI degradation + 3 crashes / 60s circuit breaker.
import AppKit
import Carbon
import Darwin
import Foundation
import Security

/// Reusable rolling-window circuit breaker (3 unexpected exits within 60s -> faulted).
struct PluginCircuitBreaker {
    let maxCrashes: Int
    let windowSeconds: TimeInterval
    private var crashTimestamps: [TimeInterval] = []
    private(set) var faulted: Bool = false

    init(maxCrashes: Int = 3, windowSeconds: TimeInterval = 60.0) {
        self.maxCrashes = maxCrashes
        self.windowSeconds = windowSeconds
    }

    mutating func recordCrash(at now: TimeInterval) -> Bool {
        crashTimestamps = crashTimestamps.filter { now - $0 <= windowSeconds }
        crashTimestamps.append(now)
        if crashTimestamps.count >= maxCrashes {
            faulted = true
            return true
        }
        return false
    }

    mutating func reset() {
        crashTimestamps.removeAll()
        faulted = false
    }
}

/// Lightweight monotonic token bucket used for high-frequency Broker v2 input streams.
struct PluginTokenBucket {
    let capacity: Double
    let refillPerSecond: Double
    private var tokens: Double
    private var lastRefill: TimeInterval

    init(capacity: Double, refillPerSecond: Double, initialTime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.capacity = capacity
        self.refillPerSecond = refillPerSecond
        self.tokens = capacity
        self.lastRefill = initialTime
    }

    mutating func consume(at now: TimeInterval, cost: Double = 1.0) -> Bool {
        if now > lastRefill {
            let elapsed = now - lastRefill
            tokens = min(capacity, tokens + elapsed * refillPerSecond)
            lastRefill = now
        }
        guard tokens >= cost else { return false }
        tokens -= cost
        return true
    }
}

/// Non-activating translucent HUD pill rendered by host on behalf of plugins with `ui.overlay`
/// and SlotManager non-intrusive fallback notices. Respects active `overlay.theme` and routes
/// to a third-party `slot.overlay.hud` provider when active and not in safe mode.
@MainActor
final class PluginOverlayHUD {
    static let shared = PluginOverlayHUD()
    var activeOverlayThemeProvider: (() -> OverlayThemeSpec)?
    private var panel: NSPanel?
    private var dismissTask: DispatchWorkItem?

    func show(_ spec: EldenPluginOverlaySpec, routeToProvider: Bool = true) {
        guard !Self.isSessionLockedOrOffConsole() else { return }
        if routeToProvider, !PluginSupervisor.shared.slotManager.isSafeModeActive,
           PluginSupervisor.shared.dispatchSlotEvent(
               slot: .slotOverlayHud,
               event: "slot.overlay.hud.show",
               params: [
                   "title": spec.title,
                   "subtitle": spec.subtitle ?? "",
                   "symbol": spec.symbol ?? "",
                   "duration_ms": spec.durationMs ?? 1800,
               ]
           ) {
            return
        }
        let theme = activeOverlayThemeProvider?() ?? CenterOverlayPackRegistry.activeOverlayTheme().spec
        dismissTask?.cancel()
        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 260, height: 64),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .statusBar
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
            panel = p
        }
        guard let panel else { return }

        let corner = theme.clampedCornerRadius
        let container: NSView
        if theme.material == "solid" {
            let solid = NSView()
            solid.wantsLayer = true
            solid.layer?.cornerRadius = corner
            solid.layer?.masksToBounds = true
            solid.layer?.backgroundColor = (theme.background ?? .gray(0.08, 0.92)).nsColor.cgColor
            if let br = theme.borderColor {
                solid.layer?.borderColor = br.nsColor.cgColor
                solid.layer?.borderWidth = 0.75
            }
            container = solid
        } else {
            let vfx = NSVisualEffectView()
            vfx.material = (theme.material == "frosted") ? .underWindowBackground : .hudWindow
            vfx.blendingMode = .behindWindow
            vfx.state = .active
            vfx.wantsLayer = true
            vfx.layer?.cornerRadius = corner
            vfx.layer?.masksToBounds = true
            if let bg = theme.background {
                vfx.layer?.backgroundColor = bg.nsColor.cgColor
            }
            if let br = theme.borderColor {
                vfx.layer?.borderColor = br.nsColor.cgColor
                vfx.layer?.borderWidth = 0.75
            }
            container = vfx
        }

        let isLightGlass = (theme.material == "glass" && theme.background == nil)
        let titleLbl = NSTextField(labelWithString: String(spec.title.prefix(48)))
        titleLbl.font = .systemFont(ofSize: theme.style == "card" ? 15 : 14, weight: .semibold)
        titleLbl.textColor = isLightGlass ? .labelColor : theme.titleColor.nsColor

        var textStackViews: [NSView] = [titleLbl]
        if let sub = spec.subtitle, !sub.isEmpty {
            let subLbl = NSTextField(labelWithString: String(sub.prefix(80)))
            subLbl.font = .systemFont(ofSize: 11.5)
            subLbl.textColor = isLightGlass ? .secondaryLabelColor : theme.subtitleColor.nsColor
            textStackViews.append(subLbl)
        }
        let textStack = NSStackView(views: textStackViews)
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2

        var rowViews: [NSView] = []
        if let sym = spec.symbol, !sym.isEmpty,
           let img = NSImage(systemSymbolName: sym, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: theme.style == "card" ? 24 : 20, weight: .medium)) {
            img.isTemplate = true
            let iv = NSImageView(image: img)
            iv.contentTintColor = isLightGlass ? .controlAccentColor : theme.accentColor.nsColor
            rowViews.append(iv)
        }
        rowViews.append(textStack)
        let row = NSStackView(views: rowViews)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        switch theme.style {
        case "card":
            row.edgeInsets = NSEdgeInsets(top: 18, left: 22, bottom: 18, right: 22)
        case "bottom_bar":
            row.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        default:
            row.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        }
        row.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            row.topAnchor.constraint(equalTo: container.topAnchor),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        panel.contentView = container
        let fitting = row.fittingSize
        let size = NSSize(width: max(180, min(380, fitting.width)), height: max(42, fitting.height))
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let vf = screen.visibleFrame
            let origin: NSPoint
            switch theme.style {
            case "card":
                origin = NSPoint(x: vf.midX - size.width / 2, y: vf.midY - size.height / 2)
            case "bottom_bar":
                origin = NSPoint(x: vf.midX - size.width / 2, y: vf.minY + 36)
            default:
                origin = NSPoint(x: vf.midX - size.width / 2, y: vf.maxY - size.height - 56)
            }
            panel.setFrame(NSRect(origin: origin, size: size), display: true)
        }
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()

        let durationSec = Double(min(5000, max(500, spec.durationMs ?? theme.clampedDurationMs))) / 1000.0
        let task = DispatchWorkItem { [weak self] in
            self?.panel?.orderOut(nil)
        }
        dismissTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + durationSec, execute: task)
    }

    static func isSessionLockedOrOffConsole() -> Bool {
        guard let s = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        let onConsole = (s[kCGSessionOnConsoleKey as String] as? Bool) ?? false
        let loginDone = (s[kCGSessionLoginDoneKey as String] as? Bool) ?? false
        let locked = (s["CGSSessionScreenIsLocked"] as? Bool) ?? false
        return (!onConsole) || (!loginDone) || locked
    }
}

/// Manages out-of-process plugin lifecycles, Unix Domain Socket broker, capability gating,
/// and declarative UI state published to EldenStatus.
@MainActor
final class PluginSupervisor {
    static let shared = PluginSupervisor()

    struct RenderedPluginCard: Equatable {
        let pluginId: String
        let pluginName: String
        let spec: EldenPluginCardSpec
        let degradedNote: String?
    }

    struct RenderedPluginPanel: Equatable {
        let pluginId: String
        let pluginName: String
        let spec: EldenPluginPanelSpec
        let degradedNote: String?
    }

    struct FaultedPluginBanner: Equatable {
        let pluginId: String
        let pluginName: String
        let reason: String
    }

    private final class ManagedPlugin {
        let plugin: EldenDiscoveredPlugin
        let capabilities: Set<EldenPluginCapability>
        var process: Process?
        var token: String = ""
        var clientFD: Int32 = -1
        var state: EldenPluginRuntimeState = .stopped
        var breaker = PluginCircuitBreaker(maxCrashes: 3, windowSeconds: 60.0)
        var faultReason: String?
        var statusBarSegment: EldenPluginStatusBarSegment?
        var menubarItem: EldenPluginMenubarItem?
        var cardSpec: EldenPluginCardSpec?
        var panelSpec: EldenPluginPanelSpec?
        var diagnosticChecks: [EldenPluginDiagnosticCheck] = []
        var degradedNote: String?
        var lastHeartbeatAt: TimeInterval?
        var lastResetNonce: TimeInterval?
        var lastOverlayAt: TimeInterval = -.infinity
        var lastInputAt: TimeInterval = -.infinity
        var lastHapticAt: TimeInterval = -.infinity
        var lastControlAt: TimeInterval = -.infinity
        var lastMenubarAt: TimeInterval = -.infinity
        var pendingActionTimers: [String: DispatchWorkItem] = [:]
        var intentionallyStopped = false
        var handshakeCompleted = false
        var subscribedFocus = false
        var subscribedDisplay = false
        var keyBucket = PluginTokenBucket(capacity: 12, refillPerSecond: 60)
        var pointerBucket = PluginTokenBucket(capacity: 40, refillPerSecond: 240)
        var hapticBucket = PluginTokenBucket(capacity: 8, refillPerSecond: 8)

        init(plugin: EldenDiscoveredPlugin) {
            self.plugin = plugin
            self.capabilities = Set(plugin.manifest.parsedCapabilities)
        }
    }

    /// Callback invoked on main actor whenever plugin UI (status bar / cards / fault banners) updates.
    var onUIUpdated: (() -> Void)?

    /// Provider returning latest host telemetry JSON dictionary without re-polling IOKit.
    var telemetryProvider: (() -> [String: Any])?

    /// Optional custom haptic executor (defaults to `/usr/local/bin/elden-haptic` with NSHapticFeedback fallback).
    var hapticHandler: ((EldenPluginHapticRequest) -> Bool)?

    /// Host callback executing vetted allowlisted `system.control` actions.
    var systemControlHandler: ((EldenPluginSystemControlRequest) -> Result<Void, EldenPluginSystemControlGate.GateError>)?

    /// Broker v2 hooks (overridable for headless unit testing without TCC).
    var keyEventHandler: ((EldenPluginKeyEventRequest) -> Bool)?
    var pointerEventHandler: ((EldenPluginPointerEventRequest) -> Bool)?
    var focusProvider: (() -> EldenFocusObservation)?
    var displayProvider: (() -> EldenDisplayObservation)?
    private var lastBuiltinRotation: Int?

    /// SlotManager dependency & optional test override for the 3.0s startup handshake timeout.
    var slotManager: SlotManager = .shared
    var slotHandshakeTimeoutOverride: TimeInterval?

    /// Custom directory overrides for unit testing.
    var builtinDirOverride: URL?
    var adminDirOverride: URL?
    var userDirOverride: URL?
    var trustStateFileOverride: URL?
    var runtimeSnapshotFileOverride: URL?
    var socketURLOverride: URL?

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var clientSources: [Int32: DispatchSourceRead] = [:]
    private var clientBuffers: [Int32: Data] = [:]
    private var clientAuthTimers: [Int32: DispatchWorkItem] = [:]
    private var clientPluginByFD: [Int32: String] = [:]
    private var pendingImeRequests: [String: (fd: Int32, callerReqId: String?, rawLength: Int, timer: DispatchWorkItem)] = [:]
    private var imeReqSeq: UInt64 = 0
    private static let maxClientConnections = 32
    private var managed: [String: ManagedPlugin] = [:]
    private var discoveredAll: [EldenDiscoveredPlugin] = []
    private var started = false
    private var pendingUIUpdateWork: DispatchWorkItem?
    private var pendingSnapshotWork: DispatchWorkItem?
    private var lastPublishedPlugins: [String: EldenPluginRuntimeEntry] = [:]
    private let socketQueue = DispatchQueue(label: "org.elden.PluginBroker", qos: .utility)

    var socketURL: URL { socketURLOverride ?? EldenPluginPaths.brokerSocketFile }
    private var trustFileURL: URL { trustStateFileOverride ?? EldenPluginPaths.trustStateFile }
    private var runtimeFileURL: URL { runtimeSnapshotFileOverride ?? EldenPluginPaths.runtimeSnapshotFile }

    // MARK: - Public UI Queries

    var statusBarSegments: [(pluginId: String, segment: EldenPluginStatusBarSegment)] {
        managed.values
            .filter { $0.state == .running && $0.capabilities.contains(.uiStatusbar) }
            .sorted { $0.plugin.id < $1.plugin.id }
            .compactMap { m in
                guard let seg = m.statusBarSegment, !seg.sanitizedText.isEmpty else { return nil }
                return (m.plugin.id, seg)
            }
    }

    var menubarItems: [(pluginId: String, item: EldenPluginMenubarItem)] {
        managed.values
            .filter { $0.state == .running && $0.capabilities.contains(.uiStatusbar) }
            .sorted { $0.plugin.id < $1.plugin.id }
            .compactMap { m in
                guard let item = m.menubarItem, !item.sanitizedText.isEmpty || item.sanitizedSymbol != nil else { return nil }
                return (m.plugin.id, item)
            }
    }

    var diagnosticChecksByPlugin: [(pluginId: String, pluginName: String, checks: [EldenPluginDiagnosticCheck])] {
        managed.values
            .filter { $0.state == .running && $0.capabilities.contains(.diagnosticsRead) && !$0.diagnosticChecks.isEmpty }
            .sorted { $0.plugin.id < $1.plugin.id }
            .map { ($0.plugin.id, $0.plugin.manifest.name, $0.diagnosticChecks) }
    }

    func cards(for placement: EldenPluginPlacement) -> [RenderedPluginCard] {
        managed.values
            .filter { $0.state == .running && $0.capabilities.contains(.uiCard) }
            .sorted { $0.plugin.id < $1.plugin.id }
            .compactMap { m in
                guard let spec = m.cardSpec, spec.resolvedPlacement == placement else { return nil }
                return RenderedPluginCard(
                    pluginId: m.plugin.id,
                    pluginName: m.plugin.manifest.name,
                    spec: spec,
                    degradedNote: m.degradedNote
                )
            }
    }

    var panels: [RenderedPluginPanel] {
        managed.values
            .filter { $0.state == .running && $0.capabilities.contains(.uiPanel) }
            .sorted { $0.plugin.id < $1.plugin.id }
            .compactMap { m in
                guard let spec = m.panelSpec else { return nil }
                return RenderedPluginPanel(
                    pluginId: m.plugin.id,
                    pluginName: m.plugin.manifest.name,
                    spec: spec,
                    degradedNote: m.degradedNote
                )
            }
    }

    func panel(for pluginId: String) -> RenderedPluginPanel? {
        panels.first { $0.pluginId == pluginId }
    }

    var faultedBanners: [FaultedPluginBanner] {
        managed.values
            .filter { $0.state == .faulted }
            .sorted { $0.plugin.id < $1.plugin.id }
            .map {
                FaultedPluginBanner(
                    pluginId: $0.plugin.id,
                    pluginName: $0.plugin.manifest.name,
                    reason: $0.faultReason ?? "插件多次异常已自动停用"
                )
            }
    }

    var pendingCount: Int {
        let store = EldenPluginTrustStore.load(from: trustFileURL)
        return discoveredAll.filter { store.effectiveTrust(for: $0).trust == .pending }.count
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        // Never allow a dying plugin socket to terminate the host via SIGPIPE.
        Darwin.signal(SIGPIPE, SIG_IGN)
        let display = displayProvider?() ?? Self.collectCurrentDisplayObservation()
        lastBuiltinRotation = display.displays.first(where: \.isBuiltin)?.rotationDeg
        ensurePluginDirectories()
        startSocketServer()
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleReloadNotification(_:)),
            name: EldenPluginPaths.reloadNotificationName,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleOpenPanelNotification(_:)),
            name: EldenPluginPaths.openPanelNotificationName,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleReloadNotification(_:)),
            name: EldenPluginPaths.reloadSlotsNotificationName,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleReloadNotification(_:)),
            name: EldenPluginPaths.safeModeNotificationName,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleInlineActionNotification(_:)),
            name: EldenPluginPaths.inlineActionNotificationName,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleVoiceEventNotification(_:)),
            name: EldenPluginPaths.voiceEventNotificationName,
            object: nil
        )
        reloadPlugins()
    }

    func stopAll() {
        started = false
        pendingUIUpdateWork?.cancel()
        pendingUIUpdateWork = nil
        pendingSnapshotWork?.cancel()
        pendingSnapshotWork = nil
        DistributedNotificationCenter.default().removeObserver(
            self, name: EldenPluginPaths.reloadNotificationName, object: nil
        )
        DistributedNotificationCenter.default().removeObserver(
            self, name: EldenPluginPaths.openPanelNotificationName, object: nil
        )
        DistributedNotificationCenter.default().removeObserver(
            self, name: EldenPluginPaths.reloadSlotsNotificationName, object: nil
        )
        DistributedNotificationCenter.default().removeObserver(
            self, name: EldenPluginPaths.safeModeNotificationName, object: nil
        )
        DistributedNotificationCenter.default().removeObserver(
            self, name: EldenPluginPaths.inlineActionNotificationName, object: nil
        )
        DistributedNotificationCenter.default().removeObserver(
            self, name: EldenPluginPaths.voiceEventNotificationName, object: nil
        )
        for (_, pending) in pendingImeRequests { pending.timer.cancel() }
        pendingImeRequests.removeAll()
        slotManager.cancelAllHandshakeTimers()
        for m in managed.values {
            stopManagedPlugin(m, clearUI: true)
        }
        managed.removeAll()
        stopSocketServer()
    }

    /// Coalesces rapid plugin UI pushes so a chatty plugin can never starve MainActor or stall scrolling.
    private func scheduleUIUpdate(immediate: Bool = false) {
        if immediate {
            pendingUIUpdateWork?.cancel()
            pendingUIUpdateWork = nil
            onUIUpdated?()
            return
        }
        guard pendingUIUpdateWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingUIUpdateWork = nil
            self.onUIUpdated?()
        }
        pendingUIUpdateWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func scheduleRuntimeSnapshot(immediate: Bool = false) {
        if immediate {
            pendingSnapshotWork?.cancel()
            pendingSnapshotWork = nil
            writeRuntimeSnapshot()
            return
        }
        guard pendingSnapshotWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingSnapshotWork = nil
            self.writeRuntimeSnapshot()
        }
        pendingSnapshotWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    @objc private func handleReloadNotification(_ note: Notification) {
        reloadPlugins()
    }

    func reloadPlugins() {
        slotManager.reloadStore()
        let discovered = EldenPluginDiscovery.discoverAll(
            builtinDir: builtinDirOverride ?? EldenPluginPaths.builtinPluginsDir,
            adminDir: adminDirOverride ?? EldenPluginPaths.adminPluginsDir,
            userDir: userDirOverride ?? EldenPluginPaths.userPluginsDir
        )
        discoveredAll = discovered
        let store = EldenPluginTrustStore.load(from: trustFileURL)
        let activeIds = Set(discovered.map(\.id))
        let safeMode = slotManager.isSafeModeActive

        // Stop plugins removed from disk.
        for (id, m) in managed where !activeIds.contains(id) {
            slotManager.markHandshakeCompleted(for: id)
            slotManager.clearFault(for: id)
            stopManagedPlugin(m, clearUI: true)
            managed.removeValue(forKey: id)
        }

        for plugin in discovered {
            let eval = store.effectiveTrust(for: plugin)
            let existing = managed[plugin.id]

            // If manifest/files changed, restart cleanly under new validation.
            if let ex = existing, ex.plugin.manifestDigest != plugin.manifestDigest ||
                ex.plugin.directoryURL != plugin.directoryURL || ex.plugin.source != plugin.source {
                slotManager.markHandshakeCompleted(for: plugin.id)
                stopManagedPlugin(ex, clearUI: true)
                managed.removeValue(forKey: plugin.id)
            }

            let entry = managed[plugin.id] ?? ManagedPlugin(plugin: plugin)
            managed[plugin.id] = entry

            // Layer 1 declarative packs (`theme_pack` / `layout_pack`) never execute code or spawn processes.
            if !plugin.manifest.parsedKind.executesCode {
                stopManagedPlugin(entry, clearUI: true)
                if safeMode && plugin.source != .builtin {
                    entry.state = .disabled
                    entry.faultReason = "安全模式已启用（仅使用官方默认样式）"
                } else if !eval.enabled {
                    entry.state = .disabled
                    entry.faultReason = nil
                } else {
                    entry.state = .running
                    entry.faultReason = nil
                }
                continue
            }

            if eval.trust != .approved {
                stopManagedPlugin(entry, clearUI: true)
                entry.state = .pendingApproval
                entry.faultReason = eval.reason
                continue
            }
            if !eval.enabled {
                stopManagedPlugin(entry, clearUI: true)
                entry.state = .disabled
                entry.faultReason = nil
                entry.breaker.reset()
                slotManager.clearFault(for: plugin.id)
                continue
            }

            if safeMode && plugin.source != .builtin {
                slotManager.markHandshakeCompleted(for: plugin.id)
                stopManagedPlugin(entry, clearUI: true)
                entry.state = .disabled
                entry.faultReason = "安全模式已启用（仅运行官方默认）"
                continue
            }

            // Deterministic fault reset via trust-store `resetNonce` (eliminates UI toggle timing races).
            let storeNonce = store.records[plugin.id]?.resetNonce
            if let storeNonce, storeNonce != entry.lastResetNonce {
                entry.lastResetNonce = storeNonce
                if entry.state == .faulted || slotManager.faultedSlotPlugins.contains(plugin.id) {
                    entry.breaker.reset()
                    slotManager.clearFault(for: plugin.id)
                    entry.faultReason = nil
                    entry.degradedNote = nil
                    entry.state = .stopped
                }
            }

            if entry.state == .faulted || slotManager.faultedSlotPlugins.contains(plugin.id) {
                // Keep faulted until explicitly reset via resetFaultAndRestart or resetNonce.
                entry.state = .faulted
                continue
            }

            // Layer 3 slot providers only run when actively selected by SlotManager.
            if plugin.manifest.parsedKind == .slotProvider, let slot = plugin.manifest.parsedSlot {
                let activeId = slotManager.resolvedProviderId(for: slot, discovered: discovered, trustStore: store)
                if activeId != plugin.id {
                    slotManager.markHandshakeCompleted(for: plugin.id)
                    stopManagedPlugin(entry, clearUI: true)
                    entry.state = .stopped
                    entry.faultReason = nil
                    continue
                }
            }

            if entry.process?.isRunning != true {
                spawnPlugin(entry)
            }
        }
        scheduleRuntimeSnapshot(immediate: true)
        scheduleUIUpdate(immediate: true)
    }

    func resetFaultAndRestart(pluginId: String) {
        guard let entry = managed[pluginId] else { return }
        entry.breaker.reset()
        slotManager.clearFault(for: pluginId)
        entry.faultReason = nil
        entry.degradedNote = nil
        entry.state = .stopped
        if entry.plugin.manifest.parsedKind == .slotProvider, let slot = entry.plugin.manifest.parsedSlot {
            slotManager.select(pluginId, for: slot)
        }
        reloadPlugins()
    }

    /// Sends a user interaction from a declarative UI widget (`ui.card`) to the plugin with a 1.5s timeout.
    func dispatchUIAction(pluginId: String, actionId: String, value: Any?) {
        guard let entry = managed[pluginId], entry.state == .running, entry.clientFD >= 0 else { return }
        let reqId = UUID().uuidString
        var params: [String: Any] = ["action_id": actionId]
        if let v = value { params["value"] = v }
        let msg: [String: Any] = [
            "id": reqId,
            "event": "ui.action",
            "params": params,
        ]
        sendJSON(msg, to: entry.clientFD)

        // 1.5s timeout: gracefully degrade card status without ever blocking host UI.
        let timer = DispatchWorkItem { [weak self, weak entry] in
            guard let self, let entry else { return }
            guard entry.pendingActionTimers.removeValue(forKey: reqId) != nil else { return }
            entry.degradedNote = "插件响应超时（>1.5s），已降级占位"
            self.scheduleUIUpdate()
        }
        entry.pendingActionTimers[reqId] = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: timer)
    }

    var discoveredPlugins: [EldenDiscoveredPlugin] {
        discoveredAll
    }

    func activeSlotProviderId(for slot: EldenPluginSlot) -> String {
        let store = EldenPluginTrustStore.load(from: trustFileURL)
        return slotManager.resolvedProviderId(for: slot, discovered: discoveredAll, trustStore: store)
    }

    private func connectedProvider(for slot: EldenPluginSlot) -> ManagedPlugin? {
        let id = activeSlotProviderId(for: slot)
        guard id != slot.defaultBuiltinId, let entry = managed[id],
              entry.state == .running, entry.clientFD >= 0 else { return nil }
        return entry
    }

    @discardableResult
    func dispatchSlotEvent(slot: EldenPluginSlot, event: String, params: [String: Any] = [:]) -> Bool {
        guard let entry = connectedProvider(for: slot) else { return false }
        sendJSON(["event": event, "params": params], to: entry.clientFD)
        return true
    }

    /// Broadcasts latest telemetry snapshot to connected plugins that declared `telemetry.read`.
    func broadcastTelemetry(_ snapshotDict: [String: Any]) {
        let payload: [String: Any] = ["event": "telemetry.update", "params": snapshotDict]
        for entry in managed.values where entry.state == .running && entry.clientFD >= 0 && entry.capabilities.contains(.telemetryRead) {
            sendJSON(payload, to: entry.clientFD)
        }
    }

    /// Broadcasts read-only focus observation (never text content) and enforces password-field fallback.
    func broadcastFocus(_ obs: EldenFocusObservation) {
        let trustStore = EldenPluginTrustStore.load(from: trustFileURL)
        let activeKeyboardId = slotManager.store.activeSlots[EldenPluginSlot.slotKeyboard.rawValue]
        let activeKeyboardPlugin = activeKeyboardId.flatMap { id in discoveredAll.first(where: { $0.id == id }) }
        _ = slotManager.updateSecureFieldState(
            isSecure: obs.secureInput,
            activeKeyboardPlugin: activeKeyboardPlugin,
            trustStore: trustStore
        )
        let payload: [String: Any] = ["event": "focus.changed", "params": obs.toDictionary()]
        for entry in managed.values where entry.state == .running && entry.clientFD >= 0 && entry.capabilities.contains(.focusObserve) && entry.subscribedFocus {
            sendJSON(payload, to: entry.clientFD)
        }
    }

    /// Broadcasts display layout and orientation changes to subscribed `display.observe` plugins.
    func broadcastDisplay(_ obs: EldenDisplayObservation) {
        if let rotation = obs.displays.first(where: \.isBuiltin)?.rotationDeg, rotation != lastBuiltinRotation {
            lastBuiltinRotation = rotation
            dispatchSlotEvent(slot: .slotOverlayRotation, event: "slot.overlay.rotation.show",
                              params: ["rotation_deg": rotation])
        }
        let payload: [String: Any] = ["event": "display.changed", "params": obs.toDictionary()]
        for entry in managed.values where entry.state == .running && entry.clientFD >= 0 && entry.capabilities.contains(.displayObserve) && entry.subscribedDisplay {
            sendJSON(payload, to: entry.clientFD)
        }
    }

    static func collectCurrentFocusObservation() -> EldenFocusObservation {
        let secure = IsSecureEventInputEnabled()
        let bundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        return EldenFocusObservation(
            inTextField: secure,
            secureInput: secure,
            appBundleId: bundleId,
            rectX: nil,
            rectY: nil,
            rectW: nil,
            rectH: nil
        )
    }

    static func collectCurrentDisplayObservation() -> EldenDisplayObservation {
        let mainId = CGMainDisplayID()
        let items: [EldenDisplayInfo] = NSScreen.screens.compactMap { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let did = num.uint32Value
            let bounds = CGDisplayBounds(did)
            let rot = Int(CGDisplayRotation(did).rounded())
            return EldenDisplayInfo(
                displayId: did,
                width: Int(bounds.width.rounded()),
                height: Int(bounds.height.rounded()),
                scale: Double(screen.backingScaleFactor),
                rotationDeg: ((rot % 360) + 360) % 360,
                isBuiltin: CGDisplayIsBuiltin(did) != 0,
                isMain: did == mainId
            )
        }
        return EldenDisplayObservation(displays: items)
    }

    // MARK: - Subprocess Management

    private func ensurePluginDirectories() {
        try? FileManager.default.createDirectory(at: EldenPluginPaths.userPluginsDir, withIntermediateDirectories: true)
    }

    private func randomTokenHex() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func spawnPlugin(_ entry: ManagedPlugin) {
        guard let entryURL = entry.plugin.entrypointURL else { return }
        stopManagedPlugin(entry, clearUI: false)
        entry.intentionallyStopped = false
        entry.handshakeCompleted = false
        entry.subscribedFocus = false
        entry.subscribedDisplay = false
        entry.token = randomTokenHex()
        entry.degradedNote = nil
        entry.faultReason = nil

        let proc = Process()
        proc.executableURL = entryURL
        proc.arguments = entry.plugin.manifest.args ?? []
        proc.currentDirectoryURL = entry.plugin.directoryURL

        var env = ProcessInfo.processInfo.environment
        if FileManager.default.isExecutableFile(atPath: "/opt/elden/python/bin/python3") {
            env["PATH"] = "/opt/elden/python/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        }
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["ELDEN_BROKER_SOCK"] = socketURL.path
        env["ELDEN_PLUGIN_ID"] = entry.plugin.id
        env["ELDEN_PLUGIN_TOKEN"] = entry.token
        env["ELDEN_PLUGIN_DIR"] = entry.plugin.directoryURL.path
        env["ELDEN_HOST_PID"] = String(getpid())
        env["ELDEN_PLUGIN_API_VERSION"] = "2"
        env["ELDEN_PLUGIN_SLOT"] = entry.plugin.manifest.slot ?? ""
        proc.environment = env
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        proc.terminationHandler = { [weak self, weak entry] terminated in
            Task { @MainActor in
                guard let self, let entry, entry.process === terminated else { return }
                entry.process = nil
                entry.handshakeCompleted = false
                self.slotManager.markHandshakeCompleted(for: entry.plugin.id)
                self.closeClientFD(entry.clientFD)
                entry.clientFD = -1
                for (_, t) in entry.pendingActionTimers { t.cancel() }
                entry.pendingActionTimers.removeAll()

                if entry.intentionallyStopped {
                    entry.state = .stopped
                    self.scheduleRuntimeSnapshot()
                    self.scheduleUIUpdate()
                    return
                }

                let now = ProcessInfo.processInfo.systemUptime
                if entry.plugin.manifest.parsedKind == .slotProvider,
                   let slot = entry.plugin.manifest.parsedSlot {
                    if let notice = self.slotManager.recordSlotCrash(
                        pluginId: entry.plugin.id,
                        pluginName: entry.plugin.manifest.name,
                        slot: slot,
                        exitCode: terminated.terminationStatus,
                        at: now
                    ) {
                        entry.state = .faulted
                        entry.statusBarSegment = nil
                        entry.cardSpec = nil
                        entry.panelSpec = nil
                        entry.faultReason = notice.reason
                        NSLog("[PluginSupervisor] slot plugin %@ faulted: %@", entry.plugin.id, notice.reason)
                    } else {
                        entry.state = .stopped
                        entry.degradedNote = "插槽插件异常退出，正在重试…"
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak entry] in
                            guard let self, let entry, self.started, !entry.intentionallyStopped,
                                  !self.slotManager.faultedSlotPlugins.contains(entry.plugin.id),
                                  !self.slotManager.isSafeModeActive else { return }
                            if entry.process?.isRunning != true {
                                let store = EldenPluginTrustStore.load(from: self.trustFileURL)
                                let activeId = self.slotManager.resolvedProviderId(
                                    for: slot, discovered: self.discoveredAll, trustStore: store
                                )
                                if activeId == entry.plugin.id {
                                    self.reloadPlugins()
                                }
                            }
                        }
                    }
                    self.scheduleRuntimeSnapshot()
                    self.scheduleUIUpdate()
                    return
                }

                let tripped = entry.breaker.recordCrash(at: now)
                if tripped {
                    entry.state = .faulted
                    entry.statusBarSegment = nil
                    entry.cardSpec = nil
                    entry.panelSpec = nil
                    entry.faultReason = "60 秒内异常退出达到 3 次（退出码 \(terminated.terminationStatus)），已自动熔断停用"
                    NSLog("[PluginSupervisor] plugin %@ faulted: %@", entry.plugin.id, entry.faultReason ?? "")
                } else {
                    entry.state = .stopped
                    entry.degradedNote = "插件异常退出，正在重试…"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self, weak entry] in
                        guard let self, let entry, self.started, !entry.intentionallyStopped, !entry.breaker.faulted else { return }
                        if entry.process?.isRunning != true {
                            self.reloadPlugins()
                        }
                    }
                }
                self.scheduleRuntimeSnapshot()
                self.scheduleUIUpdate()
            }
        }

        do {
            try proc.run()
            entry.process = proc
            entry.state = .running
            entry.lastHeartbeatAt = Date().timeIntervalSince1970
            if entry.plugin.manifest.parsedKind == .slotProvider,
               let slot = entry.plugin.manifest.parsedSlot {
                let timeout = slotHandshakeTimeoutOverride ?? 3.0
                slotManager.beginHandshakeTimer(
                    for: entry.plugin.id,
                    pluginName: entry.plugin.manifest.name,
                    slot: slot,
                    timeoutSeconds: timeout
                ) { [weak self, weak entry] notice in
                    guard let self, let entry else { return }
                    self.stopManagedPlugin(entry, clearUI: true)
                    entry.state = .faulted
                    entry.faultReason = notice.reason
                    NSLog("[PluginSupervisor] slot plugin %@ handshake timed out: %@", entry.plugin.id, notice.reason)
                    self.scheduleRuntimeSnapshot(immediate: true)
                    self.scheduleUIUpdate(immediate: true)
                }
            }
        } catch {
            entry.state = .faulted
            entry.faultReason = "启动失败：\(error.localizedDescription)"
            NSLog("[PluginSupervisor] failed to launch %@: %@", entry.plugin.id, error.localizedDescription)
        }
    }

    private func stopManagedPlugin(_ entry: ManagedPlugin, clearUI: Bool) {
        entry.intentionallyStopped = true
        entry.token = ""
        entry.handshakeCompleted = false
        entry.subscribedFocus = false
        entry.subscribedDisplay = false
        slotManager.markHandshakeCompleted(for: entry.plugin.id)
        for (_, t) in entry.pendingActionTimers { t.cancel() }
        entry.pendingActionTimers.removeAll()
        if entry.clientFD >= 0 {
            closeClientFD(entry.clientFD)
            entry.clientFD = -1
        }
        if let proc = entry.process {
            entry.process = nil
            if proc.isRunning {
                let pid = proc.processIdentifier
                proc.terminate()
                // Fallback SIGKILL after 1.0s if a hung/stubborn plugin ignores SIGTERM.
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
                    if proc.isRunning {
                        _ = Darwin.kill(pid, SIGKILL)
                    }
                }
            }
        }
        if clearUI {
            entry.statusBarSegment = nil
            entry.menubarItem = nil
            entry.cardSpec = nil
            entry.panelSpec = nil
            entry.diagnosticChecks = []
            entry.degradedNote = nil
        }
    }

    // MARK: - Local Unix Domain Socket Server (0600, Current UID Only)

    private func startSocketServer() {
        stopSocketServer()
        let path = socketURL.path
        try? FileManager.default.createDirectory(at: socketURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        unlink(path)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            NSLog("[PluginSupervisor] socket() failed: %d", errno)
            return
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard path.utf8.count <= maxLen else {
            Darwin.close(fd)
            NSLog("[PluginSupervisor] socket path too long: %@", path)
            return
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen + 1) { dst in
                _ = strncpy(dst, path, maxLen)
                dst[maxLen] = 0
            }
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0 else {
            NSLog("[PluginSupervisor] bind(%@) failed: %d", path, errno)
            Darwin.close(fd)
            return
        }
        // Strictly restrict socket permissions to owner-only (0600).
        chmod(path, 0o600)
        guard Darwin.listen(fd, 16) == 0 else {
            NSLog("[PluginSupervisor] listen() failed: %d", errno)
            Darwin.close(fd)
            unlink(path)
            return
        }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        listenFD = fd

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: socketQueue)
        src.setEventHandler { [weak self] in
            self?.acceptPendingClients()
        }
        src.setCancelHandler {
            Darwin.close(fd)
        }
        acceptSource = src
        src.resume()
    }

    private func stopSocketServer() {
        for fd in Array(clientSources.keys) {
            closeClientFD(fd)
        }
        if let src = acceptSource {
            acceptSource = nil
            src.cancel()
        }
        listenFD = -1
        unlink(socketURL.path)
    }

    nonisolated private func acceptPendingClients() {
        Task { @MainActor in
            guard self.listenFD >= 0 else { return }
            while true {
                var clientAddr = sockaddr_un()
                var addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
                let cfd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.accept(self.listenFD, sa, &addrLen)
                    }
                }
                if cfd < 0 { break }
                // Enforce current-UID peer identity via kernel getpeereid.
                var peerUID: uid_t = uid_t.max
                var peerGID: gid_t = gid_t.max
                guard Darwin.getpeereid(cfd, &peerUID, &peerGID) == 0, peerUID == getuid() else {
                    Darwin.close(cfd)
                    continue
                }
                // Guard against FD exhaustion from buggy/hostile local scripts.
                guard self.clientSources.count < Self.maxClientConnections else {
                    Darwin.close(cfd)
                    continue
                }
                var noSigPipe: Int32 = 1
                _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                _ = fcntl(cfd, F_SETFL, O_NONBLOCK)
                self.attachClientFD(cfd)
            }
        }
    }

    private func attachClientFD(_ cfd: Int32) {
        clientBuffers[cfd] = Data()
        let src = DispatchSource.makeReadSource(fileDescriptor: cfd, queue: socketQueue)
        src.setEventHandler { [weak self] in
            var buf = [UInt8](repeating: 0, count: 4096)
            let n = Darwin.read(cfd, &buf, buf.count)
            if n <= 0 {
                Task { @MainActor in self?.closeClientFD(cfd) }
                return
            }
            let chunk = Data(buf[0..<n])
            Task { @MainActor in self?.consumeClientData(chunk, fd: cfd) }
        }
        src.setCancelHandler {
            Darwin.close(cfd)
        }
        clientSources[cfd] = src
        src.resume()
        // Drop unauthenticated slow-loris connections that fail to complete `hello` within 5s.
        let authTimeout = DispatchWorkItem { [weak self] in
            guard let self, self.clientPluginByFD[cfd] == nil else { return }
            self.closeClientFD(cfd)
        }
        clientAuthTimers[cfd] = authTimeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: authTimeout)
    }

    private func closeClientFD(_ fd: Int32) {
        guard fd >= 0 else { return }
        let staleImeKeys = pendingImeRequests.compactMap { (key, val) in val.fd == fd ? key : nil }
        for key in staleImeKeys {
            pendingImeRequests.removeValue(forKey: key)?.timer.cancel()
        }
        clientAuthTimers.removeValue(forKey: fd)?.cancel()
        clientBuffers.removeValue(forKey: fd)
        if let pid = clientPluginByFD.removeValue(forKey: fd), let entry = managed[pid], entry.clientFD == fd {
            entry.clientFD = -1
        }
        if let src = clientSources.removeValue(forKey: fd) {
            src.cancel()
        }
    }

    private func consumeClientData(_ chunk: Data, fd: Int32) {
        guard var buf = clientBuffers[fd] else { return }
        buf.append(chunk)
        // Guard against unbounded line flood from buggy plugin (64 KiB cap).
        if buf.count > 65_536 {
            closeClientFD(fd)
            return
        }
        while let nl = buf.firstIndex(of: 0x0A) {
            let lineData = buf.subdata(in: buf.startIndex..<nl)
            buf.removeSubrange(buf.startIndex...nl)
            if !lineData.isEmpty {
                handleLine(lineData, fd: fd)
            }
        }
        clientBuffers[fd] = buf
    }

    private func sendJSON(_ obj: [String: Any], to fd: Int32) {
        guard fd >= 0,
              var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0A)
        let written = data.withUnsafeBytes { raw -> ssize_t in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.write(fd, base, data.count)
        }
        if written < 0 && (errno == EPIPE || errno == ECONNRESET || errno == EBADF) {
            closeClientFD(fd)
        }
    }

    private func reply(id: String?, ok: Bool, result: Any? = nil, error: String? = nil, to fd: Int32) {
        var resp: [String: Any] = ["ok": ok]
        if let id { resp["id"] = id }
        if let result { resp["result"] = result }
        if let error { resp["error"] = error }
        sendJSON(resp, to: fd)
    }

    private func handleLine(_ data: Data, fd: Int32) {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            reply(id: nil, ok: false, error: "invalid_json", to: fd)
            return
        }
        let reqId = obj["id"] as? String

        // Handle plugin acknowledgement to host-initiated `ime.compose` or `ui.action` (clears timeout).
        if obj["method"] == nil, let reqId, let pluginId = clientPluginByFD[fd], let entry = managed[pluginId] {
            if let pending = pendingImeRequests.removeValue(forKey: reqId) {
                pending.timer.cancel()
                if (obj["ok"] as? Bool) == true,
                   let res = obj["result"] as? [String: Any],
                   let rawCands = res["candidates"],
                   let listData = try? JSONSerialization.data(withJSONObject: rawCands),
                   let decoded = try? JSONDecoder().decode([EldenPluginImeCandidate].self, from: listData) {
                    let clean = EldenPluginImeGate.sanitizeCandidates(decoded, rawLength: pending.rawLength)
                    let payload = clean.map { c -> [String: Any] in
                        var d: [String: Any] = ["text": c.text, "consumed": c.consumed]
                        if let comment = c.comment { d["comment"] = comment }
                        return d
                    }
                    reply(id: pending.callerReqId, ok: true, result: ["candidates": payload], to: pending.fd)
                } else {
                    reply(id: pending.callerReqId, ok: false, error: (obj["error"] as? String) ?? "ime_error", to: pending.fd)
                }
                return
            }
            if let timer = entry.pendingActionTimers.removeValue(forKey: reqId) {
                timer.cancel()
                let hadDegraded = (entry.degradedNote != nil)
                entry.degradedNote = nil
                entry.lastHeartbeatAt = Date().timeIntervalSince1970
                if hadDegraded { scheduleUIUpdate() }
            }
            return
        }

        guard let method = obj["method"] as? String else {
            reply(id: reqId, ok: false, error: "missing_method", to: fd)
            return
        }
        let params = (obj["params"] as? [String: Any]) ?? [:]

        // 0. Direct same-UID host proxy for `ime.compose` (from elden-kbd-worker).
        // Physical isolation: always blocked when secure event input is active or caller flags secure.
        if method == "ime.compose" && clientPluginByFD[fd] == nil {
            let callerSecure = (params["secure"] as? Bool) ?? false
            let raw = (params["raw"] as? String) ?? ""
            if IsSecureEventInputEnabled() || callerSecure {
                reply(id: reqId, ok: false, error: "ime_blocked_secure_input", to: fd)
                return
            }
            guard EldenPluginImeGate.validateRequest(raw: raw, isSecureField: false) else {
                reply(id: reqId, ok: false, error: "invalid_ime_request", to: fd)
                return
            }
            let activeId = activeSlotProviderId(for: .slotKeyboardIme)
            guard !slotManager.isSafeModeActive,
                  activeId != EldenPluginSlot.slotKeyboardIme.defaultBuiltinId,
                  let provider = managed[activeId],
                  provider.state == .running,
                  provider.capabilities.contains(.imeCompose),
                  provider.clientFD >= 0 else {
                reply(id: reqId, ok: false, error: "no_ime_provider", to: fd)
                return
            }
            imeReqSeq &+= 1
            let forwardId = "ime-req-\(imeReqSeq)"
            let timer = DispatchWorkItem { [weak self] in
                guard let self, let pending = self.pendingImeRequests.removeValue(forKey: forwardId) else { return }
                self.reply(id: pending.callerReqId, ok: false, error: "ime_timeout", to: pending.fd)
            }
            pendingImeRequests[forwardId] = (fd: fd, callerReqId: reqId, rawLength: raw.count, timer: timer)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: timer)
            sendJSON([
                "id": forwardId,
                "event": "ime.compose",
                "params": [
                    "raw": raw,
                    "nine_key": (params["nine_key"] as? Bool) ?? false,
                    "traditional": (params["traditional"] as? Bool) ?? false,
                    "secure": false,
                ],
            ], to: provider.clientFD)
            return
        }

        // 1. Handshake authentication (`hello`)
        if method == "hello" {
            guard let pluginId = params["plugin_id"] as? String,
                  let token = params["token"] as? String,
                  let entry = managed[pluginId],
                  !entry.token.isEmpty,
                  Self.constantTimeEquals(entry.token, token) else {
                reply(id: reqId, ok: false, error: "unauthorized", to: fd)
                closeClientFD(fd)
                return
            }
            if entry.clientFD >= 0 && entry.clientFD != fd {
                closeClientFD(entry.clientFD)
            }
            clientAuthTimers.removeValue(forKey: fd)?.cancel()
            entry.clientFD = fd
            entry.token = ""
            entry.handshakeCompleted = true
            entry.lastHeartbeatAt = Date().timeIntervalSince1970
            clientPluginByFD[fd] = pluginId
            slotManager.markHandshakeCompleted(for: pluginId)
            reply(id: reqId, ok: true, result: [
                "host_version": EldenPluginPaths.hostVersion,
                "api_version": 2,
                "capabilities": entry.capabilities.map(\.rawValue).sorted(),
                "slot": entry.plugin.manifest.slot ?? "",
                "safe_mode": slotManager.isSafeModeActive,
            ], to: fd)
            scheduleRuntimeSnapshot()
            return
        }

        // All subsequent calls MUST belong to an authenticated plugin session.
        guard let pluginId = clientPluginByFD[fd], let entry = managed[pluginId] else {
            reply(id: reqId, ok: false, error: "not_authenticated", to: fd)
            return
        }
        entry.lastHeartbeatAt = Date().timeIntervalSince1970

        switch method {
        case "telemetry.get":
            guard entry.capabilities.contains(.telemetryRead) else {
                reply(id: reqId, ok: false, error: "capability_denied:telemetry.read", to: fd)
                return
            }
            let snap = telemetryProvider?() ?? [:]
            reply(id: reqId, ok: true, result: snap, to: fd)

        case "ui.statusbar.set":
            guard entry.capabilities.contains(.uiStatusbar) else {
                reply(id: reqId, ok: false, error: "capability_denied:ui.statusbar", to: fd)
                return
            }
            let newSeg: EldenPluginStatusBarSegment?
            if let text = params["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let sym = params["symbol"] as? String
                newSeg = EldenPluginStatusBarSegment(text: text, symbol: sym)
            } else {
                newSeg = nil
            }
            if entry.statusBarSegment != newSeg {
                entry.statusBarSegment = newSeg
                scheduleRuntimeSnapshot()
                scheduleUIUpdate()
            }
            reply(id: reqId, ok: true, to: fd)

        case "ui.card.set":
            guard entry.capabilities.contains(.uiCard) else {
                reply(id: reqId, ok: false, error: "capability_denied:ui.card", to: fd)
                return
            }
            let newSpec: EldenPluginCardSpec?
            if params.isEmpty {
                newSpec = nil
            } else if let pData = try? JSONSerialization.data(withJSONObject: params),
                      let decoded = try? JSONDecoder().decode(EldenPluginCardSpec.self, from: pData) {
                newSpec = Self.sanitizeCardSpec(decoded)
            } else {
                reply(id: reqId, ok: false, error: "invalid_card_schema", to: fd)
                return
            }
            let changed = (entry.cardSpec != newSpec) || (entry.degradedNote != nil)
            entry.cardSpec = newSpec
            entry.degradedNote = nil
            if changed {
                scheduleRuntimeSnapshot()
                scheduleUIUpdate()
            }
            reply(id: reqId, ok: true, to: fd)

        case "ui.overlay.show":
            guard entry.capabilities.contains(.uiOverlay) else {
                reply(id: reqId, ok: false, error: "capability_denied:ui.overlay", to: fd)
                return
            }
            let nowMono = ProcessInfo.processInfo.systemUptime
            guard nowMono - entry.lastOverlayAt >= 0.5 else {
                reply(id: reqId, ok: false, error: "rate_limited", to: fd)
                return
            }
            if let pData = try? JSONSerialization.data(withJSONObject: params),
               let spec = try? JSONDecoder().decode(EldenPluginOverlaySpec.self, from: pData) {
                entry.lastOverlayAt = nowMono
                let builtinRotation = entry.plugin.id == EldenPluginSlot.slotOverlayRotation.defaultBuiltinId
                if !builtinRotation || connectedProvider(for: .slotOverlayRotation) == nil {
                    PluginOverlayHUD.shared.show(spec, routeToProvider: entry.plugin.manifest.parsedSlot != .slotOverlayHud)
                }
                reply(id: reqId, ok: true, to: fd)
            } else {
                reply(id: reqId, ok: false, error: "invalid_overlay_schema", to: fd)
            }

        case "ui.panel.set", "ui.set_panel":
            guard entry.capabilities.contains(.uiPanel) else {
                reply(id: reqId, ok: false, error: "capability_denied:ui.panel", to: fd)
                return
            }
            let newSpec: EldenPluginPanelSpec?
            if params.isEmpty {
                newSpec = nil
            } else if let pData = try? JSONSerialization.data(withJSONObject: params),
                      let decoded = try? JSONDecoder().decode(EldenPluginPanelSpec.self, from: pData) {
                newSpec = Self.sanitizePanelSpec(decoded)
            } else {
                reply(id: reqId, ok: false, error: "invalid_panel_schema", to: fd)
                return
            }
            let changed = (entry.panelSpec != newSpec) || (entry.degradedNote != nil)
            entry.panelSpec = newSpec
            entry.degradedNote = nil
            if changed {
                scheduleRuntimeSnapshot()
                scheduleUIUpdate()
            }
            reply(id: reqId, ok: true, to: fd)

        case "ui.menubar.set", "ui.set_menubar":
            guard entry.capabilities.contains(.uiStatusbar) else {
                reply(id: reqId, ok: false, error: "capability_denied:ui.statusbar", to: fd)
                return
            }
            if params.isEmpty {
                if entry.menubarItem != nil {
                    entry.menubarItem = nil
                    scheduleRuntimeSnapshot()
                    scheduleUIUpdate()
                }
                reply(id: reqId, ok: true, to: fd)
                return
            }
            let nowMono = ProcessInfo.processInfo.systemUptime
            guard nowMono - entry.lastMenubarAt >= 0.5 else {
                reply(id: reqId, ok: false, error: "rate_limited", to: fd)
                return
            }
            guard let pData = try? JSONSerialization.data(withJSONObject: params),
                  let decoded = try? JSONDecoder().decode(EldenPluginMenubarItem.self, from: pData) else {
                reply(id: reqId, ok: false, error: "invalid_menubar_schema", to: fd)
                return
            }
            entry.lastMenubarAt = nowMono
            if entry.menubarItem != decoded {
                entry.menubarItem = decoded
                scheduleRuntimeSnapshot()
                scheduleUIUpdate()
            }
            reply(id: reqId, ok: true, to: fd)

        case "diagnostics.report":
            guard entry.capabilities.contains(.diagnosticsRead) else {
                reply(id: reqId, ok: false, error: "capability_denied:diagnostics.read", to: fd)
                return
            }
            guard let rawChecks = params["checks"],
                  let cData = try? JSONSerialization.data(withJSONObject: rawChecks),
                  let decoded = try? JSONDecoder().decode([EldenPluginDiagnosticCheck].self, from: cData) else {
                reply(id: reqId, ok: false, error: "invalid_diagnostics_schema", to: fd)
                return
            }
            let sanitized = decoded.prefix(8).map { ch in
                EldenPluginDiagnosticCheck(
                    id: String(ch.id.prefix(64)),
                    title: String(ch.title.prefix(64)),
                    status: ch.normalizedStatus,
                    detail: String(ch.detail.prefix(160))
                )
            }
            if entry.diagnosticChecks != sanitized {
                entry.diagnosticChecks = sanitized
                scheduleRuntimeSnapshot()
            }
            reply(id: reqId, ok: true, result: ["count": sanitized.count], to: fd)

        case "hardware.haptic.pulse":
            guard entry.capabilities.contains(.hardwareHaptic) else {
                reply(id: reqId, ok: false, error: "capability_denied:hardware.haptic", to: fd)
                return
            }
            let nowMono = ProcessInfo.processInfo.systemUptime
            guard entry.hapticBucket.consume(at: nowMono) else {
                reply(id: reqId, ok: false, error: "rate_limited", to: fd)
                return
            }
            guard let preset = EldenPluginHapticsGate.validate(preset: params["preset"] as? String) else {
                reply(id: reqId, ok: false, error: "invalid_haptic_preset", to: fd)
                return
            }
            let mappedWave: String
            switch preset {
            case "confirm": mappedWave = "medium"
            case "warn": mappedWave = "heavy"
            default: mappedWave = "light"
            }
            let req = EldenPluginHapticRequest(wave: mappedWave, motor: "both", gain: 0)
            let ok = hapticHandler?(req) ?? Self.triggerDefaultHaptic(req)
            reply(id: reqId, ok: ok, result: ["preset": preset], error: ok ? nil : "haptic_unavailable", to: fd)

        case "hardware.haptic.trigger":
            guard entry.capabilities.contains(.hardwareHaptic) else {
                reply(id: reqId, ok: false, error: "capability_denied:hardware.haptic", to: fd)
                return
            }
            let nowMono = ProcessInfo.processInfo.systemUptime
            guard nowMono - entry.lastHapticAt >= 0.15 else {
                reply(id: reqId, ok: false, error: "rate_limited", to: fd)
                return
            }
            let wave = params["wave"] as? String
            let motor = params["motor"] as? String
            let gain = params["gain"] as? Int
            switch EldenPluginHapticGate.validate(wave: wave, motor: motor, gain: gain) {
            case .failure(let err):
                reply(id: reqId, ok: false, error: err.code, to: fd)
            case .success(let req):
                entry.lastHapticAt = nowMono
                let ok = hapticHandler?(req) ?? Self.triggerDefaultHaptic(req)
                reply(id: reqId, ok: ok, result: ["wave": req.wave, "motor": req.motor], error: ok ? nil : "haptic_unavailable", to: fd)
            }

        case "system.control.invoke":
            guard entry.capabilities.contains(.systemControl) else {
                reply(id: reqId, ok: false, error: "capability_denied:system.control", to: fd)
                return
            }
            let nowMono = ProcessInfo.processInfo.systemUptime
            guard nowMono - entry.lastControlAt >= 0.25 else {
                reply(id: reqId, ok: false, error: "rate_limited", to: fd)
                return
            }
            guard let action = params["action"] as? String else {
                reply(id: reqId, ok: false, error: "missing_action", to: fd)
                return
            }
            let sessionLocked = PluginOverlayHUD.isSessionLockedOrOffConsole()
            switch EldenPluginSystemControlGate.validate(
                action: action,
                value: params["value"],
                sessionOnConsole: !sessionLocked,
                screenLocked: sessionLocked
            ) {
            case .failure(let err):
                reply(id: reqId, ok: false, error: err.code, to: fd)
            case .success(let req):
                guard let handler = systemControlHandler else {
                    reply(id: reqId, ok: false, error: "control_handler_unavailable", to: fd)
                    return
                }
                entry.lastControlAt = nowMono
                switch handler(req) {
                case .success:
                    reply(id: reqId, ok: true, result: ["action": action], to: fd)
                case .failure(let err):
                    reply(id: reqId, ok: false, error: err.code, to: fd)
                }
            }

        case "input.insert_text":
            guard entry.capabilities.contains(.inputInsertText) else {
                reply(id: reqId, ok: false, error: "capability_denied:input.insert_text", to: fd)
                return
            }
            let nowMono = ProcessInfo.processInfo.systemUptime
            guard nowMono - entry.lastInputAt >= 0.2 else {
                reply(id: reqId, ok: false, error: "rate_limited", to: fd)
                return
            }
            guard let rawText = params["text"] as? String else {
                reply(id: reqId, ok: false, error: "missing_text", to: fd)
                return
            }
            let sessionLocked = PluginOverlayHUD.isSessionLockedOrOffConsole()
            let secureInput = IsSecureEventInputEnabled()
            let modsHeld = !CGEventSource.flagsState(.combinedSessionState)
                .intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty
            switch EldenPluginInputGate.sanitizeAndValidate(
                text: rawText,
                sessionOnConsole: !sessionLocked,
                screenLocked: sessionLocked,
                secureEventInputEnabled: secureInput,
                modifierKeysHeld: modsHeld
            ) {
            case .failure(let err):
                reply(id: reqId, ok: false, error: err.code, to: fd)
            case .success(let cleaned):
                guard AXIsProcessTrusted() || CGPreflightPostEventAccess() else {
                    reply(id: reqId, ok: false, error: "host_missing_accessibility", to: fd)
                    return
                }
                entry.lastInputAt = nowMono
                Self.postPlainUnicodeText(cleaned)
                reply(id: reqId, ok: true, result: ["inserted_chars": cleaned.count], to: fd)
            }

        case "input.key_event":
            guard entry.capabilities.contains(.inputKeyEvent) else {
                reply(id: reqId, ok: false, error: "capability_denied:input.key_event", to: fd)
                return
            }
            let nowMono = ProcessInfo.processInfo.systemUptime
            guard entry.keyBucket.consume(at: nowMono) else {
                reply(id: reqId, ok: false, error: "rate_limited", to: fd)
                return
            }
            let trustStore = EldenPluginTrustStore.load(from: trustFileURL)
            let isActiveKeyboard: Bool
            if entry.plugin.manifest.parsedKind == .slotProvider && entry.plugin.manifest.parsedSlot == .slotKeyboard {
                let resolved = slotManager.resolvedProviderId(for: .slotKeyboard, discovered: discoveredAll, trustStore: trustStore)
                isActiveKeyboard = (resolved == entry.plugin.id)
            } else {
                isActiveKeyboard = false
            }
            let sessionLocked = PluginOverlayHUD.isSessionLockedOrOffConsole()
            let focusObs = focusProvider?() ?? Self.collectCurrentFocusObservation()
            let secureInput = IsSecureEventInputEnabled()
            let secureApproved = trustStore.isSecureFieldExplicitlyApproved(for: entry.plugin)
            let keyCode = (params["key_code"] as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.intValue }
            switch EldenPluginKeyEventGate.validate(
                keyCode: keyCode,
                eventType: params["event_type"] as? String,
                modifiers: params["modifiers"] as? [String],
                unicode: params["unicode"] as? String,
                sessionOnConsole: !sessionLocked,
                screenLocked: sessionLocked,
                isActiveKeyboardSlot: isActiveKeyboard,
                secureEventInputEnabled: secureInput,
                focusIsSecureField: focusObs.secureInput,
                secureFieldExplicitlyApproved: secureApproved
            ) {
            case .failure(let err):
                if err.code == "input_blocked_secure_input_fallback" {
                    _ = slotManager.updateSecureFieldState(
                        isSecure: true,
                        activeKeyboardPlugin: entry.plugin,
                        trustStore: trustStore
                    )
                }
                reply(id: reqId, ok: false, error: err.code, to: fd)
            case .success(let req):
                if let custom = keyEventHandler {
                    let ok = custom(req)
                    reply(id: reqId, ok: ok, result: ["key_code": Int(req.keyCode), "event_type": req.eventType], error: ok ? nil : "key_event_failed", to: fd)
                } else {
                    guard AXIsProcessTrusted() || CGPreflightPostEventAccess() else {
                        reply(id: reqId, ok: false, error: "host_missing_accessibility", to: fd)
                        return
                    }
                    Self.postDefaultKeyEvent(req)
                    reply(id: reqId, ok: true, result: ["key_code": Int(req.keyCode), "event_type": req.eventType], to: fd)
                }
            }

        case "input.pointer_event":
            guard entry.capabilities.contains(.inputPointerEvent) else {
                reply(id: reqId, ok: false, error: "capability_denied:input.pointer_event", to: fd)
                return
            }
            let nowMono = ProcessInfo.processInfo.systemUptime
            guard entry.pointerBucket.consume(at: nowMono) else {
                reply(id: reqId, ok: false, error: "rate_limited", to: fd)
                return
            }
            let trustStore = EldenPluginTrustStore.load(from: trustFileURL)
            let isActiveTrackpad: Bool
            if entry.plugin.manifest.parsedKind == .slotProvider && entry.plugin.manifest.parsedSlot == .slotTrackpad {
                let resolved = slotManager.resolvedProviderId(for: .slotTrackpad, discovered: discoveredAll, trustStore: trustStore)
                isActiveTrackpad = (resolved == entry.plugin.id)
            } else {
                isActiveTrackpad = false
            }
            let sessionLocked = PluginOverlayHUD.isSessionLockedOrOffConsole()
            func numOpt(_ key: String) -> Double? {
                guard let n = params[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
                return n.doubleValue
            }
            let displayId = (params["display_id"] as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : UInt32(clamping: $0.intValue) }
            switch EldenPluginPointerEventGate.validate(
                kind: params["kind"] as? String,
                dx: numOpt("dx"),
                dy: numOpt("dy"),
                x: numOpt("x"),
                y: numOpt("y"),
                scrollDx: numOpt("scroll_dx"),
                scrollDy: numOpt("scroll_dy"),
                displayId: displayId,
                gesture: params["gesture"] as? String,
                sessionOnConsole: !sessionLocked,
                screenLocked: sessionLocked,
                isActiveTrackpadSlot: isActiveTrackpad
            ) {
            case .failure(let err):
                reply(id: reqId, ok: false, error: err.code, to: fd)
            case .success(let req):
                if let custom = pointerEventHandler {
                    let ok = custom(req)
                    reply(id: reqId, ok: ok, result: ["kind": req.kind], error: ok ? nil : "pointer_event_failed", to: fd)
                } else {
                    guard AXIsProcessTrusted() || CGPreflightPostEventAccess() else {
                        reply(id: reqId, ok: false, error: "host_missing_accessibility", to: fd)
                        return
                    }
                    Self.postDefaultPointerEvent(req)
                    reply(id: reqId, ok: true, result: ["kind": req.kind], to: fd)
                }
            }

        case "focus.get":
            guard entry.capabilities.contains(.focusObserve) else {
                reply(id: reqId, ok: false, error: "capability_denied:focus.observe", to: fd)
                return
            }
            let obs = focusProvider?() ?? Self.collectCurrentFocusObservation()
            reply(id: reqId, ok: true, result: obs.toDictionary(), to: fd)

        case "focus.subscribe":
            guard entry.capabilities.contains(.focusObserve) else {
                reply(id: reqId, ok: false, error: "capability_denied:focus.observe", to: fd)
                return
            }
            entry.subscribedFocus = true
            let obs = focusProvider?() ?? Self.collectCurrentFocusObservation()
            reply(id: reqId, ok: true, result: obs.toDictionary(), to: fd)

        case "focus.unsubscribe":
            guard entry.capabilities.contains(.focusObserve) else {
                reply(id: reqId, ok: false, error: "capability_denied:focus.observe", to: fd)
                return
            }
            entry.subscribedFocus = false
            reply(id: reqId, ok: true, to: fd)

        case "display.get":
            guard entry.capabilities.contains(.displayObserve) else {
                reply(id: reqId, ok: false, error: "capability_denied:display.observe", to: fd)
                return
            }
            let obs = displayProvider?() ?? Self.collectCurrentDisplayObservation()
            reply(id: reqId, ok: true, result: obs.toDictionary(), to: fd)

        case "display.subscribe":
            guard entry.capabilities.contains(.displayObserve) else {
                reply(id: reqId, ok: false, error: "capability_denied:display.observe", to: fd)
                return
            }
            entry.subscribedDisplay = true
            let obs = displayProvider?() ?? Self.collectCurrentDisplayObservation()
            reply(id: reqId, ok: true, result: obs.toDictionary(), to: fd)

        case "display.unsubscribe":
            guard entry.capabilities.contains(.displayObserve) else {
                reply(id: reqId, ok: false, error: "capability_denied:display.observe", to: fd)
                return
            }
            entry.subscribedDisplay = false
            reply(id: reqId, ok: true, to: fd)

        case "slot.state":
            reply(id: reqId, ok: true, result: [
                "safe_mode": slotManager.isSafeModeActive,
                "active_slots": slotManager.store.activeSlots,
                "secure_field_fallback": slotManager.secureFieldFallbackActive,
            ], to: fd)

        default:
            reply(id: reqId, ok: false, error: "unknown_method", to: fd)
        }
    }

    private static func sanitizeUIItem(_ item: EldenPluginUIItem) -> EldenPluginUIItem {
        func clip(_ s: String?, _ limit: Int) -> String? {
            guard let s else { return nil }
            let clean = s.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: " ")
            return clean.count <= limit ? clean : String(clean.prefix(limit))
        }
        let cleanSeries: [Double]? = item.series.map { raw in
            Array(raw.filter(\.isFinite).prefix(32))
        }
        let cleanGrid: [EldenPluginGridButton]? = item.gridButtons.map { raw in
            Array(raw.prefix(8).map { btn in
                EldenPluginGridButton(
                    id: clip(btn.id, 64) ?? "",
                    title: clip(btn.title, 20) ?? "",
                    symbol: clip(btn.symbol, 48),
                    active: btn.active,
                    tone: clip(btn.tone, 16)
                )
            })
        }
        return EldenPluginUIItem(
            kind: item.kind,
            id: clip(item.id, 64),
            title: clip(item.title, 64),
            subtitle: clip(item.subtitle, 120),
            symbol: clip(item.symbol, 48),
            value: clip(item.value, 64),
            boolValue: item.boolValue,
            intValue: item.intValue,
            doubleValue: item.doubleValue.flatMap { $0.isFinite ? $0 : nil },
            minValue: item.minValue.flatMap { $0.isFinite ? $0 : nil },
            maxValue: item.maxValue.flatMap { $0.isFinite ? $0 : nil },
            series: cleanSeries,
            gridButtons: cleanGrid,
            options: item.options.map { Array($0.prefix(5).compactMap { clip($0, 24) }) },
            buttonTitle: clip(item.buttonTitle, 24),
            tone: clip(item.tone, 16)
        )
    }

    /// Clamps card item counts and field string lengths at the broker boundary to prevent UI DoS.
    private static func sanitizeCardSpec(_ spec: EldenPluginCardSpec) -> EldenPluginCardSpec {
        func clip(_ s: String?, _ limit: Int) -> String? {
            guard let s else { return nil }
            let clean = s.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: " ")
            return clean.count <= limit ? clean : String(clean.prefix(limit))
        }
        let items = spec.items.prefix(12).map { sanitizeUIItem($0) }
        return EldenPluginCardSpec(
            title: clip(spec.title, 48) ?? "插件卡片",
            symbol: clip(spec.symbol, 48),
            placement: spec.placement,
            tileSize: spec.resolvedTileSize.rawValue,
            items: items
        )
    }

    private static func sanitizePanelSpec(_ spec: EldenPluginPanelSpec) -> EldenPluginPanelSpec {
        func clip(_ s: String?, _ limit: Int) -> String? {
            guard let s else { return nil }
            let clean = s.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: " ")
            return clean.count <= limit ? clean : String(clean.prefix(limit))
        }
        let sanitizedItems: [EldenPluginUIItem]? = spec.items.map { rawItems in
            rawItems.prefix(16).map { sanitizeUIItem($0) }
        }
        return EldenPluginPanelSpec(
            title: clip(spec.title, 28) ?? "插件面板",
            subtitle: clip(spec.subtitle, 64),
            symbol: clip(spec.symbol, 48),
            mode: spec.resolvedMode.rawValue,
            embed: spec.resolvedEmbedMode,
            buttonTitle: clip(spec.buttonTitle, 20),
            items: sanitizedItems,
            spec: spec.spec.map { sanitizeCardSpec($0) }
        )
    }

    private static func postDefaultKeyEvent(_ req: EldenPluginKeyEventRequest) {
        let src = CGEventSource(stateID: .hidSystemState)
        var flags = CGEventFlags()
        for m in req.modifiers {
            switch m {
            case "shift": flags.insert(.maskShift)
            case "control": flags.insert(.maskControl)
            case "option": flags.insert(.maskAlternate)
            case "command": flags.insert(.maskCommand)
            case "fn": flags.insert(.maskSecondaryFn)
            case "caps": flags.insert(.maskAlphaShift)
            default: break
            }
        }
        func post(down: Bool) {
            guard let ev = CGEvent(keyboardEventSource: src, virtualKey: req.keyCode, keyDown: down) else { return }
            ev.flags = flags
            if let uni = req.unicode, !uni.isEmpty {
                var utf16 = Array(uni.utf16)
                ev.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            }
            ev.post(tap: .cghidEventTap)
        }
        switch req.eventType {
        case "down": post(down: true)
        case "up": post(down: false)
        default:
            post(down: true)
            post(down: false)
        }
    }

    private static func postDefaultPointerEvent(_ req: EldenPluginPointerEventRequest) {
        let src = CGEventSource(stateID: .hidSystemState)
        let current = CGEvent(source: nil)?.location ?? .zero
        var target = current
        if req.kind == "move_abs", let x = req.x, let y = req.y {
            var origin = CGPoint.zero
            if let did = req.displayId {
                origin = CGDisplayBounds(did).origin
            }
            target = CGPoint(x: origin.x + x, y: origin.y + y)
        } else {
            target = CGPoint(x: current.x + req.dx, y: current.y + req.dy)
        }
        switch req.kind {
        case "move_rel", "move_abs":
            CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: target, mouseButton: .left)?.post(tap: .cghidEventTap)
        case "left_down":
            CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: target, mouseButton: .left)?.post(tap: .cghidEventTap)
        case "left_up":
            CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: target, mouseButton: .left)?.post(tap: .cghidEventTap)
        case "right_down":
            CGEvent(mouseEventSource: src, mouseType: .rightMouseDown, mouseCursorPosition: target, mouseButton: .right)?.post(tap: .cghidEventTap)
        case "right_up":
            CGEvent(mouseEventSource: src, mouseType: .rightMouseUp, mouseCursorPosition: target, mouseButton: .right)?.post(tap: .cghidEventTap)
        case "click":
            CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: target, mouseButton: .left)?.post(tap: .cghidEventTap)
            CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: target, mouseButton: .left)?.post(tap: .cghidEventTap)
        case "double_click":
            for clickState in Int64(1)...Int64(2) {
                let d = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: target, mouseButton: .left)
                d?.setIntegerValueField(.mouseEventClickState, value: clickState)
                d?.post(tap: .cghidEventTap)
                let u = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: target, mouseButton: .left)
                u?.setIntegerValueField(.mouseEventClickState, value: clickState)
                u?.post(tap: .cghidEventTap)
            }
        case "scroll":
            let ev = CGEvent(
                scrollWheelEvent2Source: src,
                units: .pixel,
                wheelCount: 2,
                wheel1: Int32(req.scrollDy.rounded()),
                wheel2: Int32(req.scrollDx.rounded()),
                wheel3: 0
            )
            ev?.post(tap: .cghidEventTap)
        default:
            break
        }
    }

    private static func triggerDefaultHaptic(_ req: EldenPluginHapticRequest) -> Bool {
        let bin = "/usr/local/bin/elden-haptic"
        if FileManager.default.isExecutableFile(atPath: bin) {
            var args = ["pulse", req.wave, "--motor", req.motor]
            if req.gain > 0 {
                args += ["--gain", String(req.gain)]
            }
            DispatchQueue.global(qos: .userInteractive).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: bin)
                p.arguments = args
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try? p.run()
                p.waitUntilExit()
            }
            return true
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        return true
    }

    @objc private func handleOpenPanelNotification(_ note: Notification) {
        guard let pluginId = note.object as? String, !pluginId.isEmpty else { return }
        openPluginPanel(pluginId: pluginId)
    }

    @objc private func handleInlineActionNotification(_ note: Notification) {
        let info = note.userInfo
        let pluginId = (info?["plugin_id"] as? String) ?? ""
        let actionId = (info?["action_id"] as? String) ?? ""
        if !pluginId.isEmpty && !actionId.isEmpty {
            dispatchUIAction(pluginId: pluginId, actionId: actionId, value: info?["value"])
            return
        }
        if let jsonStr = note.object as? String,
           let data = jsonStr.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let pid = obj["plugin_id"] as? String,
           let aid = obj["action_id"] as? String {
            dispatchUIAction(pluginId: pid, actionId: aid, value: obj["value"])
        }
    }

    @objc private func handleVoiceEventNotification(_ note: Notification) {
        let action = (note.object as? String) ?? "trigger"
        _ = dispatchSlotEvent(slot: .slotVoice, event: "slot.voice.trigger", params: ["action": action])
    }

    func openPluginPanel(pluginId: String) {
        guard let entry = managed[pluginId],
              entry.state == .running,
              entry.capabilities.contains(.uiPanel),
              entry.clientFD >= 0 else { return }
        sendJSON(["event": "ui.panel.open", "params": ["plugin_id": pluginId]], to: entry.clientFD)
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8), bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    /// Inserts plain Unicode characters without any Cmd/Ctrl/Option modifiers.
    private static func postPlainUnicodeText(_ text: String) {
        let utf16 = Array(text.utf16)
        guard !utf16.isEmpty else { return }
        let src = CGEventSource(stateID: .hidSystemState)
        // Chunk in <= 16 UTF-16 code units per CGEvent for broad app compatibility.
        var offset = 0
        while offset < utf16.count {
            let end = min(utf16.count, offset + 16)
            var slice = Array(utf16[offset..<end])
            if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                down.flags = []
                up.flags = []
                down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            offset = end
        }
    }

    // MARK: - Runtime Snapshot Persistence (for EldenToolbox UI)

    private func writeRuntimeSnapshot() {
        var entries: [String: EldenPluginRuntimeEntry] = [:]
        for plugin in discoveredAll {
            if let m = managed[plugin.id] {
                entries[plugin.id] = EldenPluginRuntimeEntry(
                    id: plugin.id,
                    state: m.state,
                    pid: m.process?.isRunning == true ? m.process?.processIdentifier : nil,
                    faultReason: m.faultReason,
                    statusBarText: m.statusBarSegment?.sanitizedText,
                    cardTitle: m.cardSpec?.title,
                    panelTitle: m.panelSpec?.title,
                    panelSubtitle: m.panelSpec?.subtitle,
                    panelSymbol: m.panelSpec?.symbol,
                    panelMode: m.panelSpec?.resolvedMode.rawValue,
                    panelEmbedMode: m.panelSpec?.resolvedEmbedMode,
                    panelSpec: m.panelSpec?.spec,
                    menubarItem: m.menubarItem,
                    diagnosticChecks: m.diagnosticChecks.isEmpty ? nil : m.diagnosticChecks,
                    lastHeartbeatAt: m.lastHeartbeatAt
                )
            }
        }
        let snap = EldenPluginRuntimeSnapshot(
            updatedAt: Date().timeIntervalSince1970,
            socketPath: socketURL.path,
            plugins: entries
        )
        let dir = runtimeFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            try JSONEncoder().encode(snap).write(to: runtimeFileURL, options: .atomic)
            let changed = entries.count != lastPublishedPlugins.count || entries.contains { id, entry in
                let prior = lastPublishedPlugins[id]
                return prior?.state != entry.state || prior?.panelTitle != entry.panelTitle || prior?.faultReason != entry.faultReason
            }
            lastPublishedPlugins = entries
            if changed && runtimeSnapshotFileOverride == nil {
                DistributedNotificationCenter.default().postNotificationName(
                    EldenPluginPaths.runtimeChangedNotificationName, object: nil, userInfo: nil, deliverImmediately: true)
            }
        } catch {
            NSLog("[PluginSupervisor] runtime snapshot: %@", error.localizedDescription)
        }
    }
}
