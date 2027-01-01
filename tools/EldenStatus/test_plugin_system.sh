#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Host unit tests for Stage 3 EldenPluginContract & PluginSupervisor (discovery, trust store,
# namespace protection, input security gate, circuit breaker, and live Unix socket JSON-RPC broker).
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/test_main.swift" <<'SWIFT'
import AppKit
import Darwin
import Foundation

func assertEq<T: Equatable>(_ a: T, _ b: T, _ msg: String = "", file: StaticString = #file, line: UInt = #line) {
    if a != b {
        fputs("FAIL \(file):\(line): \(a) != \(b) \(msg)\n", stderr)
        exit(1)
    }
}

func assertTrue(_ cond: Bool, _ msg: String = "", file: StaticString = #file, line: UInt = #line) {
    if !cond {
        fputs("FAIL \(file):\(line): \(msg)\n", stderr)
        exit(1)
    }
}

func makePlugin(root: URL, folder: String, id: String, caps: [String], entry: String = "run.sh", script: String = "#!/bin/sh\nsleep 10\n") -> URL {
    let dir = root.appendingPathComponent(folder, isDirectory: true)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let manifest: [String: Any] = [
        "id": id,
        "name": "Test \(folder)",
        "version": "1.0.0",
        "author": "Tester",
        "entrypoint": entry,
        "capabilities": caps,
        "ui_placement": "home",
    ]
    let mData = try! JSONSerialization.data(withJSONObject: manifest, options: .prettyPrinted)
    try! mData.write(to: dir.appendingPathComponent("manifest.json"))
    let entryURL = dir.appendingPathComponent(entry)
    try! script.write(to: entryURL, atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: entryURL.path)
    return dir
}

func connectUnixSocket(_ path: String) -> Int32 {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    assertTrue(fd >= 0, "socket() failed")
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: maxLen + 1) { dst in
            _ = strncpy(dst, path, maxLen)
            dst[maxLen] = 0
        }
    }
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    assertEq(rc, 0, "connect() failed errno=\(errno)")
    return fd
}

func readJSONLine(_ fd: Int32, timeout: TimeInterval = 3.0) -> [String: Any] {
    var buf = Data()
    var byte: UInt8 = 0
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        let n = Darwin.read(fd, &byte, 1)
        if n == 1 {
            if byte == 0x0A { break }
            buf.append(byte)
        } else {
            usleep(5_000)
        }
    }
    return (try? JSONSerialization.jsonObject(with: buf) as? [String: Any]) ?? [:]
}

func rpcCall(_ fd: Int32, _ payload: [String: Any]) -> [String: Any] {
    var data = try! JSONSerialization.data(withJSONObject: payload)
    data.append(0x0A)
    data.withUnsafeBytes { raw in
        _ = Darwin.write(fd, raw.baseAddress!, data.count)
    }
    return readJSONLine(fd)
}

func makeZipPack(at zipURL: URL, script: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    p.arguments = ["-c", script, zipURL.path]
    let errPipe = Pipe()
    p.standardError = errPipe
    try! p.run()
    p.waitUntilExit()
    if p.terminationStatus != 0 {
        let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        fputs("FAIL python zipfile helper: \(err)\n", stderr)
        exit(1)
    }
}

@main
struct PluginSystemTestRunner {
    static func main() async {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("elden-plugin-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let builtinDir = base.appendingPathComponent("builtin", isDirectory: true)
        let adminDir = base.appendingPathComponent("admin", isDirectory: true)
        let userDir = base.appendingPathComponent("user", isDirectory: true)
        try! FileManager.default.createDirectory(at: builtinDir, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: adminDir, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)

        // 1. Namespace protection & no silent override
        _ = makePlugin(root: builtinDir, folder: "builtin_demo", id: "org.elden.builtin.demo", caps: ["telemetry.read"])
        _ = makePlugin(root: userDir, folder: "spoof_builtin", id: "org.elden.builtin.spoof", caps: ["input.insert_text"])
        _ = makePlugin(root: userDir, folder: "shadow_builtin", id: "org.elden.builtin.demo", caps: ["input.insert_text"])
        _ = makePlugin(root: userDir, folder: "escape_path", id: "com.evil.escape", caps: ["telemetry.read"], entry: "../outside.sh")
        _ = makePlugin(root: userDir, folder: "community_ok", id: "com.community.meter", caps: ["telemetry.read", "ui.statusbar", "ui.card"])

        let discovered = EldenPluginDiscovery.discoverAll(builtinDir: builtinDir, adminDir: adminDir, userDir: userDir)
        let ids = discovered.map(\.id)
        assertEq(ids, ["org.elden.builtin.demo", "com.community.meter"], "namespace & traversal guards")

        // 2. Trust store defaults: builtin=approved+enabled, community=pending, capability upgrade reverts to pending
        var store = EldenPluginTrustStore()
        let builtin = discovered[0]
        let community = discovered[1]
        assertEq(store.effectiveTrust(for: builtin).trust, .approved)
        assertTrue(store.effectiveTrust(for: builtin).enabled)
        assertEq(store.effectiveTrust(for: community).trust, .pending)
        assertTrue(!store.effectiveTrust(for: community).enabled)

        store.approveAndEnable(community)
        assertEq(store.effectiveTrust(for: community).trust, .approved)
        assertTrue(store.effectiveTrust(for: community).enabled)

        // Mutate community manifest to add input.insert_text -> MUST revert to pending
        _ = makePlugin(root: userDir, folder: "community_ok", id: "com.community.meter", caps: ["telemetry.read", "input.insert_text"])
        let rediscovered = EldenPluginDiscovery.discoverAll(builtinDir: builtinDir, adminDir: adminDir, userDir: userDir)
        let escalated = rediscovered.first(where: { $0.id == "com.community.meter" })!
        assertEq(store.effectiveTrust(for: escalated).trust, .pending, "capability escalation must revoke trust")

        // 3. Input security gate: lockscreen + secure password field hard block + control char strip
        if case .failure(let e) = EldenPluginInputGate.sanitizeAndValidate(
            text: "hello", sessionOnConsole: true, screenLocked: true, secureEventInputEnabled: false
        ) {
            assertEq(e.code, "input_blocked_lockscreen")
        } else { assertTrue(false, "expected lockscreen block") }

        if case .failure(let e) = EldenPluginInputGate.sanitizeAndValidate(
            text: "secret", sessionOnConsole: true, screenLocked: false, secureEventInputEnabled: true
        ) {
            assertEq(e.code, "input_blocked_secure_input")
        } else { assertTrue(false, "expected secure input block") }

        if case .failure(let e) = EldenPluginInputGate.sanitizeAndValidate(
            text: "q", sessionOnConsole: true, screenLocked: false, secureEventInputEnabled: false, modifierKeysHeld: true
        ) {
            assertEq(e.code, "modifier_keys_held")
        } else { assertTrue(false, "expected modifier_keys_held block") }

        if case .success(let cleaned) = EldenPluginInputGate.sanitizeAndValidate(
            text: "你好\u{0003}\u{001B}世界\n", sessionOnConsole: true, screenLocked: false, secureEventInputEnabled: false
        ) {
            assertEq(cleaned, "你好世界\n")
        } else { assertTrue(false, "expected sanitized text") }

        // 4. Circuit breaker: 3 crashes within 60s trips faulted
        var cb = PluginCircuitBreaker(maxCrashes: 3, windowSeconds: 60.0)
        assertTrue(!cb.recordCrash(at: 100))
        assertTrue(!cb.recordCrash(at: 120))
        assertTrue(!cb.faulted)
        assertTrue(cb.recordCrash(at: 150))
        assertTrue(cb.faulted)
        cb.reset()
        assertTrue(!cb.faulted)

        // 4b. Popover Layout config: bounds clamping, auto density breakpoint, custom section order
        let customLayout = EldenPopoverLayout(
            density: "auto",
            panelWidth: 999,
            navColumns: 1,
            homeSections: ["plugins", "overview", "invalid_key", "overview"],
            hiddenControls: ["torch"],
            cardCornerRadius: 2,
            cardOpacity: 0.99
        )
        assertEq(customLayout.resolvedWidth, 520, "width clamped to 520")
        assertEq(customLayout.resolvedNavColumns, 1)
        assertEq(customLayout.resolvedHomeSections, ["plugins", "overview"])
        assertEq(customLayout.resolvedCornerRadius, 6, "radius clamped to 6")
        assertTrue(customLayout.isCompact(screenVisibleHeight: 740), "auto density compact on short screen")
        assertTrue(!customLayout.isCompact(screenVisibleHeight: 1000), "auto density comfortable on tall screen")
        let layoutFile = base.appendingPathComponent("layout.json")
        try! customLayout.save(to: layoutFile)
        assertEq(EldenPopoverLayout.load(from: layoutFile), customLayout)

        // 5. End-to-end live Unix Domain Socket broker test with an approved plugin script
        let e2eUserDir = base.appendingPathComponent("e2e_user", isDirectory: true)
        let tokenFile = base.appendingPathComponent("captured_env.txt")
        let sockURL = URL(fileURLWithPath: "/tmp/elden-pt-\(getpid()).sock")
        defer { unlink(sockURL.path) }
        let trustURL = base.appendingPathComponent("trust.json")
        let runtimeURL = base.appendingPathComponent("runtime.json")
        let script = """
        #!/bin/sh
        printf '%s|%s|%s\\n' "$ELDEN_PLUGIN_ID" "$ELDEN_PLUGIN_TOKEN" "$ELDEN_BROKER_SOCK" > '\(tokenFile.path)'
        sleep 15
        """
        _ = makePlugin(root: e2eUserDir, folder: "live_ok", id: "com.test.live", caps: ["telemetry.read", "ui.statusbar", "ui.card"], script: script)
        let e2eFound = EldenPluginDiscovery.discoverAll(builtinDir: adminDir, adminDir: adminDir, userDir: e2eUserDir)
        assertEq(e2eFound.count, 1)
        var e2eStore = EldenPluginTrustStore()
        e2eStore.approveAndEnable(e2eFound[0])
        try! e2eStore.save(to: trustURL)

        await Task { @MainActor in
            let sup = PluginSupervisor.shared
            sup.builtinDirOverride = adminDir
            sup.adminDirOverride = adminDir
            sup.userDirOverride = e2eUserDir
            sup.trustStateFileOverride = trustURL
            sup.runtimeSnapshotFileOverride = runtimeURL
            sup.socketURLOverride = sockURL
            sup.telemetryProvider = { ["battery_percent": 88, "refresh_hz": 120] }
            var uiUpdateCalls = 0
            sup.onUIUpdated = { uiUpdateCalls += 1 }
            sup.start()

            // Wait for plugin script to dump its launch token
            for _ in 0..<40 {
                if FileManager.default.fileExists(atPath: tokenFile.path) { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            let envLine = (try? String(contentsOf: tokenFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parts = envLine.split(separator: "|").map(String.init)
            assertEq(parts.count, 3, "plugin env exported: \(envLine)")
            assertEq(parts[0], "com.test.live")

            // Verify socket permissions are strictly 0600
            var st = stat()
            assertEq(stat(sockURL.path, &st), 0)
            assertEq(st.st_mode & 0o777, 0o600, "socket must be 0600")

            // Run socket RPC off MainActor so supervisor MainActor handlers can execute
            await Task.detached {
                // Bad token must be rejected
                let badFD = connectUnixSocket(sockURL.path)
                let badResp = rpcCall(badFD, ["id": "1", "method": "hello", "params": ["plugin_id": "com.test.live", "token": "wrong"]])
                assertEq(badResp["ok"] as? Bool, false, "bad token rejected")
                Darwin.close(badFD)

                // Valid token handshake + telemetry + statusbar + card + denied capability
                let fd = connectUnixSocket(sockURL.path)
                let hello = rpcCall(fd, ["id": "2", "method": "hello", "params": ["plugin_id": parts[0], "token": parts[1]]])
                assertEq(hello["ok"] as? Bool, true, "valid hello")

                let tel = rpcCall(fd, ["id": "3", "method": "telemetry.get"])
                assertEq(tel["ok"] as? Bool, true)
                let telRes = tel["result"] as? [String: Any]
                assertEq(telRes?["battery_percent"] as? Int, 88)

                let sb = rpcCall(fd, ["id": "4", "method": "ui.statusbar.set", "params": ["text": "Mem 42%"]])
                assertEq(sb["ok"] as? Bool, true)

                let cardParams: [String: Any] = [
                    "title": "测试卡片",
                    "placement": "home",
                    "items": [
                        ["kind": "metric", "title": "负载", "value": "1.20"],
                        ["kind": "toggle", "id": "mode", "title": "自动开关", "bool_value": true]
                    ]
                ]
                let card = rpcCall(fd, ["id": "5", "method": "ui.card.set", "params": cardParams])
                assertEq(card["ok"] as? Bool, true)

                // Spam identical ui.card.set 20 times -> must be deduplicated & coalesced (zero CPU loop)
                for i in 0..<20 {
                    let dup = rpcCall(fd, ["id": "dup-\(i)", "method": "ui.card.set", "params": cardParams])
                    assertEq(dup["ok"] as? Bool, true)
                }

                let denied = rpcCall(fd, ["id": "6", "method": "input.insert_text", "params": ["text": "hack"]])
                assertEq(denied["ok"] as? Bool, false)
                assertEq(denied["error"] as? String, "capability_denied:input.insert_text")
                // Oversized card title & >12 items must be clamped cleanly at broker boundary
                let hugeTitle = String(repeating: "A", count: 200)
                let manyItems = (0..<25).map { ["kind": "note", "title": "item-\($0)"] }
                let hugeResp = rpcCall(fd, ["id": "7", "method": "ui.card.set", "params": [
                    "title": hugeTitle, "placement": "home", "items": manyItems
                ]])
                assertEq(hugeResp["ok"] as? Bool, true)

                // Restore normal card for final assertion
                _ = rpcCall(fd, ["id": "8", "method": "ui.card.set", "params": cardParams])

                // Denied new capabilities (ui.panel, hardware.haptic, system.control) must be rejected when undeclared
                let pDenied = rpcCall(fd, ["id": "9", "method": "ui.panel.set", "params": ["title": "面板"]])
                assertEq(pDenied["ok"] as? Bool, false)
                assertEq(pDenied["error"] as? String, "capability_denied:ui.panel")
                let hDenied = rpcCall(fd, ["id": "10", "method": "hardware.haptic.trigger", "params": ["wave": "light"]])
                assertEq(hDenied["ok"] as? Bool, false)
                assertEq(hDenied["error"] as? String, "capability_denied:hardware.haptic")
                let cDenied = rpcCall(fd, ["id": "11", "method": "system.control.invoke", "params": ["action": "torch.set", "value": 1]])
                assertEq(cDenied["ok"] as? Bool, false)
                assertEq(cDenied["error"] as? String, "capability_denied:system.control")

                // Abruptly close socket and trigger broadcastTelemetry -> host MUST survive without SIGPIPE!
                Darwin.close(fd)
            }.value

            // Wait for 150ms coalesced UI update and verify deduplication + SIGPIPE survival
            try? await Task.sleep(for: .milliseconds(250))
            sup.broadcastTelemetry(["battery_percent": 87])
            assertTrue(uiUpdateCalls <= 4, "coalesced UI updates expected <=4, got \(uiUpdateCalls)")
            assertEq(sup.statusBarSegments.first?.segment.sanitizedText, "Mem 42%")
            assertEq(sup.cards(for: .home).first?.spec.title, "测试卡片")
            assertTrue((sup.cards(for: .home).first?.spec.items.count ?? 0) <= 12)
            sup.stopAll()

            // 6. Pure gate tests for hardware.haptic & system.control (allowlist + lockscreen block)
            switch EldenPluginHapticGate.validate(wave: "medium", motor: "left", gain: 64) {
            case .success(let r):
                assertEq(r.wave, "medium"); assertEq(r.motor, "left"); assertEq(r.gain, 64)
            case .failure(let e):
                assertTrue(false, "unexpected haptic failure: \(e.code)")
            }
            if case .failure(let e) = EldenPluginHapticGate.validate(wave: "nuclear", motor: "both", gain: 10) {
                assertEq(e.code, "invalid_haptic_wave")
            } else { assertTrue(false, "must reject invalid wave") }
            if case .failure(let e) = EldenPluginHapticGate.validate(wave: "light", motor: "both", gain: 200) {
                assertEq(e.code, "invalid_haptic_gain")
            } else { assertTrue(false, "must reject out-of-range gain") }

            if case .failure(let e) = EldenPluginSystemControlGate.validate(action: "torch.set", value: 1, sessionOnConsole: true, screenLocked: true) {
                assertEq(e.code, "control_blocked_lockscreen")
            } else { assertTrue(false, "must block system.control when locked") }
            if case .failure(let e) = EldenPluginSystemControlGate.validate(action: "rm_rf_root", value: true, sessionOnConsole: true, screenLocked: false) {
                assertEq(e.code, "unsupported_control_action")
            } else { assertTrue(false, "must reject non-allowlisted action") }
            if case .success(let req) = EldenPluginSystemControlGate.validate(action: "refresh.set", value: "120", sessionOnConsole: true, screenLocked: false) {
                assertEq(req, .refreshSet(mode: "120"))
            } else { assertTrue(false, "must accept valid refresh.set") }

            // 7. Live broker test for ui.panel + hardware.haptic + system.control when declared & approved
            let fullDir = base.appendingPathComponent("full_caps_user", isDirectory: true)
            let fullEnvOut = base.appendingPathComponent("full_env.txt")
            try! FileManager.default.createDirectory(at: fullDir, withIntermediateDirectories: true)
            let fullScript = "#!/bin/sh\nprintf '%s|%s|%s\\n' \"$ELDEN_PLUGIN_ID\" \"$ELDEN_PLUGIN_TOKEN\" \"$ELDEN_BROKER_SOCK\" > \"\(fullEnvOut.path)\"\nsleep 15\n"
            _ = makePlugin(root: fullDir, folder: "full_plugin", id: "com.test.full", caps: ["ui.panel", "hardware.haptic", "system.control"], script: fullScript)
            let fullDisc = EldenPluginDiscovery.discoverAll(builtinDir: adminDir, adminDir: adminDir, userDir: fullDir)
            var fullStore = EldenPluginTrustStore()
            fullStore.approveAndEnable(fullDisc[0])
            let fullTrustURL = base.appendingPathComponent("full_trust.json")
            try! fullStore.save(to: fullTrustURL)

            let sup2 = PluginSupervisor()
            sup2.builtinDirOverride = adminDir
            sup2.adminDirOverride = adminDir
            sup2.userDirOverride = fullDir
            sup2.trustStateFileOverride = fullTrustURL
            sup2.runtimeSnapshotFileOverride = base.appendingPathComponent("full_runtime.json")
            let sock2 = URL(fileURLWithPath: "/tmp/elden-plugin-full-\(getpid()).sock")
            defer { try? FileManager.default.removeItem(at: sock2) }
            sup2.socketURLOverride = sock2
            var gotHaptic: EldenPluginHapticRequest?
            var gotControl: EldenPluginSystemControlRequest?
            sup2.hapticHandler = { req in gotHaptic = req; return true }
            sup2.systemControlHandler = { req in gotControl = req; return .success(()) }
            sup2.start()

            let dl2 = Date().addingTimeInterval(3.0)
            while !FileManager.default.fileExists(atPath: fullEnvOut.path) && Date() < dl2 {
                try? await Task.sleep(for: .milliseconds(50))
            }
            let p2 = (try! String(contentsOf: fullEnvOut, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|").map(String.init)
            assertEq(p2.count, 3)

            await Task.detached {
                let fd = connectUnixSocket(sock2.path)
                defer { Darwin.close(fd) }
                let h = rpcCall(fd, ["id": "1", "method": "hello", "params": ["plugin_id": p2[0], "token": p2[1]]])
                assertEq(h["ok"] as? Bool, true)
                let ps = rpcCall(fd, ["id": "2", "method": "ui.panel.set", "params": [
                    "title": "独立控制面板", "subtitle": "自定义窗口入口", "symbol": "macwindow", "mode": "window"
                ]])
                assertEq(ps["ok"] as? Bool, true)
                let hp = rpcCall(fd, ["id": "3", "method": "hardware.haptic.trigger", "params": ["wave": "heavy", "motor": "both", "gain": 80]])
                assertEq(hp["ok"] as? Bool, true)
                // Immediate duplicate haptic call must be rate-limited
                let hpRL = rpcCall(fd, ["id": "4", "method": "hardware.haptic.trigger", "params": ["wave": "light"]])
                assertEq(hpRL["ok"] as? Bool, false)
                assertEq(hpRL["error"] as? String, "rate_limited")
                let sc = rpcCall(fd, ["id": "5", "method": "system.control.invoke", "params": ["action": "torch.set", "value": 2]])
                assertEq(sc["ok"] as? Bool, true)
            }.value

            assertEq(sup2.panels.first?.spec.title, "独立控制面板")
            assertEq(gotHaptic, EldenPluginHapticRequest(wave: "heavy", motor: "both", gain: 80))
            assertEq(gotControl, .torchSet(level: 2))
            sup2.stopAll()

            // ===== Protocol v2 Tests =====

            // 8. Manifest v1 backwards-compat & v2 schema validation
            let v1JSON = #"{"id":"com.legacy.v1","name":"V1","version":"1.0.0","entrypoint":"run.sh","capabilities":["telemetry.read"]}"#.data(using: .utf8)!
            let v1Manifest = try! JSONDecoder().decode(EldenPluginManifest.self, from: v1JSON)
            assertEq(v1Manifest.resolvedApiVersion, 1)
            assertEq(v1Manifest.parsedKind, .extensionPlugin)
            assertTrue((try? v1Manifest.validateSchema().get()) != nil)

            let validThemeManifest = EldenPluginManifest(
                apiVersion: 2, id: "com.theme.glass", name: "Glass", version: "1.0.0",
                kind: "theme_pack", slot: "keyboard.theme", payload: "theme.json", capabilities: []
            )
            assertTrue((try? validThemeManifest.validateSchema().get()) != nil)

            let validLayoutManifest = EldenPluginManifest(
                apiVersion: 2, id: "com.layout.split", name: "Split", version: "1.0.0",
                kind: "layout_pack", slot: "keyboard.layout", payload: "layout.json", capabilities: []
            )
            assertTrue((try? validLayoutManifest.validateSchema().get()) != nil)

            let validWidgetManifest = EldenPluginManifest(
                apiVersion: 2, id: "com.widget.demo", name: "Demo", version: "1.0.0",
                kind: "widget", slot: "center.widget", entrypoint: "run.sh", capabilities: ["ui.card"]
            )
            assertTrue((try? validWidgetManifest.validateSchema().get()) != nil)

            let validProviderManifest = EldenPluginManifest(
                apiVersion: 2, id: "com.kbd.custom", name: "Kbd", version: "1.0.0",
                kind: "slot_provider", slot: "slot.keyboard", entrypoint: "run.sh", capabilities: ["input.key_event"]
            )
            assertTrue((try? validProviderManifest.validateSchema().get()) != nil)

            // Reject executable code in lockscreen.theme
            let evilLockExec = EldenPluginManifest(
                apiVersion: 2, id: "com.evil.lock", name: "EvilLock", version: "1.0.0",
                kind: "slot_provider", slot: "lockscreen.theme", entrypoint: "evil.sh", capabilities: []
            )
            if case .failure(let e) = evilLockExec.validateSchema() {
                assertEq(e.code, "executable_plugin_forbidden_for_slot")
            } else { assertTrue(false, "must reject executable in lockscreen.theme") }

            // Reject theme_pack declaring capabilities
            let themeWithCaps = EldenPluginManifest(
                apiVersion: 2, id: "com.evil.theme", name: "EvilTheme", version: "1.0.0",
                kind: "theme_pack", slot: "keyboard.theme", payload: "theme.json", capabilities: ["input.key_event"]
            )
            if case .failure(let e) = themeWithCaps.validateSchema() {
                assertEq(e.code, "declarative_pack_cannot_request_capabilities")
            } else { assertTrue(false, "must reject capabilities in theme_pack") }

            // 9. Declarative pack discovery: auto-approved & payload traversal blocked & zero child process
            let v2UserDir = base.appendingPathComponent("v2_packs_user", isDirectory: true)
            let goodThemeDir = v2UserDir.appendingPathComponent("good_theme", isDirectory: true)
            try! FileManager.default.createDirectory(at: goodThemeDir, withIntermediateDirectories: true)
            try! #"{"api_version":2,"id":"com.theme.good","name":"Good Theme","version":"1.0.0","kind":"theme_pack","slot":"keyboard.theme","payload":"theme.json","capabilities":[]}"#
                .data(using: .utf8)!.write(to: goodThemeDir.appendingPathComponent("manifest.json"))
            try! #"{"material":"glass"}"#.data(using: .utf8)!.write(to: goodThemeDir.appendingPathComponent("theme.json"))

            let badThemeDir = v2UserDir.appendingPathComponent("bad_traversal_theme", isDirectory: true)
            try! FileManager.default.createDirectory(at: badThemeDir, withIntermediateDirectories: true)
            try! #"{"api_version":2,"id":"com.theme.bad","name":"Bad Theme","version":"1.0.0","kind":"theme_pack","slot":"keyboard.theme","payload":"../secret.json","capabilities":[]}"#
                .data(using: .utf8)!.write(to: badThemeDir.appendingPathComponent("manifest.json"))
            try! #"{"secret":true}"#.data(using: .utf8)!.write(to: v2UserDir.appendingPathComponent("secret.json"))

            let v2Found = EldenPluginDiscovery.discoverAll(builtinDir: adminDir, adminDir: adminDir, userDir: v2UserDir)
            assertEq(v2Found.map(\.id), ["com.theme.good"], "payload traversal must be blocked")
            let v2Trust = EldenPluginTrustStore()
            assertEq(v2Trust.effectiveTrust(for: v2Found[0]).trust, .approved, "declarative pack auto-approved")
            assertTrue(v2Trust.effectiveTrust(for: v2Found[0]).enabled)

            let supPack = PluginSupervisor()
            let packRuntimeURL = base.appendingPathComponent("pack_runtime.json")
            let packSock = URL(fileURLWithPath: "/tmp/elden-pack-\(getpid()).sock")
            defer { unlink(packSock.path) }
            supPack.builtinDirOverride = adminDir
            supPack.adminDirOverride = adminDir
            supPack.userDirOverride = v2UserDir
            supPack.trustStateFileOverride = base.appendingPathComponent("pack_trust.json")
            supPack.runtimeSnapshotFileOverride = packRuntimeURL
            supPack.socketURLOverride = packSock
            supPack.slotManager = SlotManager(
                slotStateFileOverride: base.appendingPathComponent("pack_slot.json"),
                safeModeFlagOverride: base.appendingPathComponent("pack_safe.flag"),
                layoutConfigFileOverride: base.appendingPathComponent("pack_layout.json")
            )
            supPack.start()
            let packSnap = EldenPluginRuntimeSnapshot.load(from: packRuntimeURL)
            assertEq(packSnap?.plugins["com.theme.good"]?.state, .running)
            assertEq(packSnap?.plugins["com.theme.good"]?.pid, nil, "declarative pack must never spawn process")
            supPack.stopAll()

            // 10. EldenPackInstaller tests (valid + SHA256 check, Zip-Slip, symlink, builtin spoof)
            let packInstallDst = base.appendingPathComponent("pack_installed", isDirectory: true)
            let goodPackURL = base.appendingPathComponent("good.eldenpack")
            makeZipPack(at: goodPackURL, script: """
            import sys, zipfile
            with zipfile.ZipFile(sys.argv[1], 'w') as z:
                z.writestr('manifest.json', '{"api_version":2,"id":"com.community.clear","name":"Clear","version":"1.0.0","kind":"theme_pack","slot":"keyboard.theme","payload":"theme.json","capabilities":[]}')
                z.writestr('theme.json', '{"material":"transparent"}')
            """)
            let goodSHA = EldenPluginDiscovery.sha256Hex(ofFile: goodPackURL)!
            switch EldenPackInstaller.install(packURL: goodPackURL, destinationDir: packInstallDst, expectedSHA256: goodSHA) {
            case .success(let res):
                assertEq(res.pluginId, "com.community.clear")
                assertEq(res.kind, .themePack)
                assertEq(res.slot, .keyboardTheme)
                assertTrue(FileManager.default.fileExists(atPath: res.installedURL.appendingPathComponent("theme.json").path))
            case .failure(let err):
                assertTrue(false, "expected valid pack install, got \(err)")
            }

            switch EldenPackInstaller.install(packURL: goodPackURL, destinationDir: packInstallDst, expectedSHA256: String(repeating: "0", count: 64)) {
            case .failure(.sha256Mismatch): break
            default: assertTrue(false, "expected sha256Mismatch")
            }

            // The archive must describe the exact item selected by the user, including capabilities.
            let listing = EldenStoreCatalogItem(id: "com.community.clear", name: "Clear", version: "1.0.0",
                author: nil, description: nil, kind: "theme_pack", slot: "keyboard.theme",
                downloadURL: "https://example.com/plugin.eldenpack", mirrorURLs: [], sha256: goodSHA,
                previewURL: nil, capabilities: ["input.key_event"], minHostVersion: nil)
            if case .failure(.invalidManifest) = EldenPackInstaller.install(
                packURL: goodPackURL, destinationDir: packInstallDst, listing: listing) {
            } else { assertTrue(false, "mismatched catalog capabilities must be refused") }
            let oldFile = packInstallDst.appendingPathComponent("com.community.clear/old-version")
            try! Data().write(to: oldFile)
            let replaced = try! EldenPackInstaller.install(packURL: goodPackURL, destinationDir: packInstallDst).get()
            assertEq(replaced.digest, EldenPluginDiscovery.discoverAll(
                builtinDir: adminDir, adminDir: adminDir, userDir: packInstallDst).first?.manifestDigest)
            assertTrue(!FileManager.default.fileExists(atPath: oldFile.path))
            let pendingURL = makePlugin(root: packInstallDst, folder: "pending", id: "org.test.pending", caps: ["ui.panel"])
            let pending = EldenPluginDiscovery.discoverAll(builtinDir: adminDir, adminDir: adminDir, userDir: packInstallDst)
                .first(where: { $0.id == "org.test.pending" })!
            try! EldenPluginDiscovery.prepareApprovedPluginFiles(pending)
            var approved = EldenPluginTrustStore()
            approved.approveAndEnable(pending)
            try! Data("helper".utf8).write(to: pendingURL.appendingPathComponent("sidecar.py"))
            let modified = EldenPluginDiscovery.discoverAll(builtinDir: adminDir, adminDir: adminDir, userDir: packInstallDst)
                .first(where: { $0.id == pending.id })!
            assertEq(approved.effectiveTrust(for: modified).trust, .pending)
            let ts = base.appendingPathComponent("remove-trust.json")
            let ss = base.appendingPathComponent("remove-slots.json")
            var trust = EldenPluginTrustStore()
            trust.approveAndEnable(community)
            try! trust.save(to: ts)
            assertEq(trust.effectiveTrust(for: pending).trust, .pending)
            let selection = EldenSlotSelectionStore(activeSlots: ["keyboard.theme": "keep", "slot.keyboard": pending.id],
                enabledLayouts: [pending.id], enabledWidgets: [pending.id, "keep"], enabledMenubarWidgets: [pending.id])
            try! selection.save(to: ss)
            try! EldenPackInstaller.uninstall(pending, directory: packInstallDst, trustURL: ts, slotURL: ss)
            let cleaned = EldenSlotSelectionStore.load(from: ss)
            assertEq(cleaned.activeSlots, ["keyboard.theme": "keep"])
            assertEq(cleaned.enabledLayouts, [])
            assertEq(cleaned.enabledWidgets, ["keep"])
            assertEq(cleaned.enabledMenubarWidgets, [])
            assertTrue(!FileManager.default.fileExists(atPath: pendingURL.path))
            assertEq(EldenPluginTrustStore.load(from: ts).records.count, 1)
            assertTrue((try? EldenPackInstaller.uninstall(pending, directory: packInstallDst, trustURL: ts, slotURL: ss)) == nil)
            assertTrue((try? EldenPackInstaller.uninstall(builtin, directory: builtinDir, trustURL: ts, slotURL: ss)) == nil)
            for (cap, minimum) in [("unknown", "3.1.0"), ("ui.panel", "9.0.0"), ("input.secure_field", "3.1.0")] {
                let manifest = EldenPluginManifest(id: "test", name: "Test", version: "1", entrypoint: "plugin",
                    capabilities: [cap], minHostVersion: minimum)
                assertTrue(manifest.compatibilityIssue != nil)
            }

            let zipSlipURL = base.appendingPathComponent("zipslip.eldenpack")
            makeZipPack(at: zipSlipURL, script: """
            import sys, zipfile
            with zipfile.ZipFile(sys.argv[1], 'w') as z:
                z.writestr('../escape.txt', 'pwn')
            """)
            switch EldenPackInstaller.install(packURL: zipSlipURL, destinationDir: packInstallDst) {
            case .failure(.zipSlipDetected): break
            default: assertTrue(false, "expected zipSlipDetected")
            }

            let symlinkURL = base.appendingPathComponent("symlink.eldenpack")
            makeZipPack(at: symlinkURL, script: """
            import sys, zipfile, stat
            with zipfile.ZipFile(sys.argv[1], 'w') as z:
                zi = zipfile.ZipInfo('evil_link')
                zi.create_system = 3
                zi.external_attr = (stat.S_IFLNK | 0o777) << 16
                z.writestr(zi, '/etc/passwd')
            """)
            switch EldenPackInstaller.install(packURL: symlinkURL, destinationDir: packInstallDst) {
            case .failure(.symlinkForbidden): break
            default: assertTrue(false, "expected symlinkForbidden")
            }

            let spoofPackURL = base.appendingPathComponent("spoof.eldenpack")
            makeZipPack(at: spoofPackURL, script: """
            import sys, zipfile
            with zipfile.ZipFile(sys.argv[1], 'w') as z:
                z.writestr('manifest.json', '{"api_version":2,"id":"org.elden.builtin.evil","name":"Spoof","version":"1.0.0","kind":"theme_pack","slot":"keyboard.theme","payload":"theme.json","capabilities":[]}')
                z.writestr('theme.json', '{}')
            """)
            switch EldenPackInstaller.install(packURL: spoofPackURL, destinationDir: packInstallDst) {
            case .failure(.builtinNamespaceForbidden): break
            default: assertTrue(false, "expected builtinNamespaceForbidden")
            }

            // 11. Trust store v1 -> v2 migration + input.secure_field explicit opt-in & digest revocation
            let migTrustURL = base.appendingPathComponent("v1_trust.json")
            try! #"{"version":1,"records":{}}"#.data(using: .utf8)!.write(to: migTrustURL)
            let migratedTrust = EldenPluginTrustStore.load(from: migTrustURL)
            assertEq(migratedTrust.version, 2)

            let secKbdDir = base.appendingPathComponent("sec_kbd_user", isDirectory: true)
            let secKbdPkg = secKbdDir.appendingPathComponent("kbd_sec", isDirectory: true)
            try! FileManager.default.createDirectory(at: secKbdPkg, withIntermediateDirectories: true)
            let secManifestV1 = #"{"api_version":2,"id":"com.test.seckbd","name":"SecKbd","version":"1.0.0","kind":"slot_provider","slot":"slot.keyboard","entrypoint":"run.sh","capabilities":["input.key_event","input.secure_field","focus.observe"]}"#
            try! secManifestV1.data(using: .utf8)!.write(to: secKbdPkg.appendingPathComponent("manifest.json"))
            let secEnvOut = base.appendingPathComponent("seckbd_env.txt")
            let secScript = "#!/bin/sh\nprintf '%s|%s\\n' \"$ELDEN_PLUGIN_ID\" \"$ELDEN_PLUGIN_TOKEN\" > \"\(secEnvOut.path)\"\nsleep 15\n"
            try! secScript.write(to: secKbdPkg.appendingPathComponent("run.sh"), atomically: true, encoding: .utf8)
            try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: secKbdPkg.appendingPathComponent("run.sh").path)

            let secFound = EldenPluginDiscovery.discoverAll(builtinDir: adminDir, adminDir: adminDir, userDir: secKbdDir)
            assertEq(secFound.count, 1)
            var secStore = EldenPluginTrustStore()
            secStore.approveAndEnable(secFound[0])
            assertTrue(!secStore.isSecureFieldExplicitlyApproved(for: secFound[0]), "secure_field must default to false")
            assertTrue(secStore.setSecureFieldAllowed(secFound[0], allowed: true))
            assertTrue(secStore.isSecureFieldExplicitlyApproved(for: secFound[0]))
            var disabled = secStore
            disabled.setEnabled(secFound[0], enabled: false)
            disabled.setEnabled(secFound[0], enabled: true)
            assertTrue(!disabled.isSecureFieldExplicitlyApproved(for: secFound[0]))
            // Mutate entrypoint -> digest change must revoke secure_field approval
            try! (secScript + "# changed\n").write(to: secKbdPkg.appendingPathComponent("run.sh"), atomically: true, encoding: .utf8)
            let secMutated = EldenPluginDiscovery.discoverAll(builtinDir: adminDir, adminDir: adminDir, userDir: secKbdDir)[0]
            assertTrue(!secStore.isSecureFieldExplicitlyApproved(for: secMutated), "digest change must revoke secure_field")
            // Restore original script
            try! secScript.write(to: secKbdPkg.appendingPathComponent("run.sh"), atomically: true, encoding: .utf8)

            // 12. SlotManager: v1 layout migration, 30s/3-crash fallback, safe mode, resetAllToDefaults
            let migLayoutURL = base.appendingPathComponent("v1_layout.json")
            try! #"{"hidden_controls":["torch"]}"#.data(using: .utf8)!.write(to: migLayoutURL)
            let sm = SlotManager(
                slotStateFileOverride: base.appendingPathComponent("sm_slot.json"),
                safeModeFlagOverride: base.appendingPathComponent("sm_safe.flag"),
                layoutConfigFileOverride: migLayoutURL
            )
            assertTrue(!sm.store.enabledWidgets.contains("org.elden.builtin.widget.brightness_torch"), "v1 hidden_controls migrated")
            var gotFallback: EldenSlotFallbackNotice?
            sm.onFallbackTriggered = { gotFallback = $0 }
            sm.select("com.test.seckbd", for: .slotKeyboard)
            assertEq(sm.resolvedProviderId(for: .slotKeyboard, discovered: secFound, trustStore: secStore), "com.test.seckbd")
            assertTrue(sm.recordSlotCrash(pluginId: "com.test.seckbd", pluginName: "SecKbd", slot: .slotKeyboard, exitCode: 1, at: 10) == nil)
            assertTrue(sm.recordSlotCrash(pluginId: "com.test.seckbd", pluginName: "SecKbd", slot: .slotKeyboard, exitCode: 1, at: 20) == nil)
            let crashNotice = sm.recordSlotCrash(pluginId: "com.test.seckbd", pluginName: "SecKbd", slot: .slotKeyboard, exitCode: 1, at: 35)
            assertTrue(crashNotice != nil, "3 crashes in 30s must trip fallback")
            assertEq(gotFallback?.fallbackId, EldenPluginSlot.slotKeyboard.defaultBuiltinId)
            assertEq(sm.resolvedProviderId(for: .slotKeyboard, discovered: secFound, trustStore: secStore), EldenPluginSlot.slotKeyboard.defaultBuiltinId)
            sm.select("com.test.seckbd", for: .slotKeyboard)
            sm.setSafeMode(true)
            assertEq(sm.resolvedProviderId(for: .slotKeyboard, discovered: secFound, trustStore: secStore), EldenPluginSlot.slotKeyboard.defaultBuiltinId, "safe mode forces builtin")
            sm.resetAllToDefaults()
            assertTrue(!sm.isSafeModeActive)
            assertTrue(sm.store.activeSlots.isEmpty)

            // 13. SlotManager 3s handshake timeout (fast override 0.25s)
            let hsDir = base.appendingPathComponent("hs_user", isDirectory: true)
            let hsPkg = hsDir.appendingPathComponent("hs_kbd", isDirectory: true)
            try! FileManager.default.createDirectory(at: hsPkg, withIntermediateDirectories: true)
            try! #"{"api_version":2,"id":"com.test.slowkbd","name":"SlowKbd","version":"1.0.0","kind":"slot_provider","slot":"slot.keyboard","entrypoint":"run.sh","capabilities":["input.key_event"]}"#
                .data(using: .utf8)!.write(to: hsPkg.appendingPathComponent("manifest.json"))
            try! "#!/bin/sh\nsleep 15\n".write(to: hsPkg.appendingPathComponent("run.sh"), atomically: true, encoding: .utf8)
            try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: hsPkg.appendingPathComponent("run.sh").path)
            let hsFound = EldenPluginDiscovery.discoverAll(builtinDir: adminDir, adminDir: adminDir, userDir: hsDir)
            var hsStore = EldenPluginTrustStore()
            hsStore.approveAndEnable(hsFound[0])
            let hsTrustURL = base.appendingPathComponent("hs_trust.json")
            try! hsStore.save(to: hsTrustURL)
            let hsSM = SlotManager(
                slotStateFileOverride: base.appendingPathComponent("hs_slot.json"),
                safeModeFlagOverride: base.appendingPathComponent("hs_safe.flag"),
                layoutConfigFileOverride: base.appendingPathComponent("hs_layout.json")
            )
            var hsFallback: EldenSlotFallbackNotice?
            hsSM.onFallbackTriggered = { hsFallback = $0 }
            hsSM.select("com.test.slowkbd", for: .slotKeyboard)
            let supHS = PluginSupervisor()
            let hsSock = URL(fileURLWithPath: "/tmp/elden-hs-\(getpid()).sock")
            defer { unlink(hsSock.path) }
            supHS.builtinDirOverride = adminDir
            supHS.adminDirOverride = adminDir
            supHS.userDirOverride = hsDir
            supHS.trustStateFileOverride = hsTrustURL
            supHS.runtimeSnapshotFileOverride = base.appendingPathComponent("hs_runtime.json")
            supHS.socketURLOverride = hsSock
            supHS.slotManager = hsSM
            supHS.slotHandshakeTimeoutOverride = 0.25
            supHS.start()
            try? await Task.sleep(for: .milliseconds(500))
            assertTrue(hsFallback != nil, "handshake timeout must trigger fallback")
            assertEq(hsFallback?.failedPluginId, "com.test.slowkbd")
            assertEq(hsFallback?.fallbackId, EldenPluginSlot.slotKeyboard.defaultBuiltinId)
            supHS.stopAll()

            // 14. Pure gate tests for extended system.control, key_event, and pointer_event
            if case .failure(let e) = EldenPluginSystemControlGate.validate(action: "brightness.set", value: 0.5, sessionOnConsole: true, screenLocked: true) {
                assertEq(e.code, "control_blocked_lockscreen")
            } else { assertTrue(false, "lockscreen must block brightness.set") }
            assertEq(try? EldenPluginSystemControlGate.validate(action: "brightness.set", value: 1, sessionOnConsole: true, screenLocked: false).get(), .brightnessSet(level: 1.0))
            assertEq(try? EldenPluginSystemControlGate.validate(action: "volume.set", value: 0.4, sessionOnConsole: true, screenLocked: false).get(), .volumeSet(level: 0.4))
            assertEq(try? EldenPluginSystemControlGate.validate(action: "volume.mute", value: true, sessionOnConsole: true, screenLocked: false).get(), .volumeMute(muted: true))
            assertEq(try? EldenPluginSystemControlGate.validate(action: "wifi_low_latency.set", value: "on", sessionOnConsole: true, screenLocked: false).get(), .wifiLowLatencySet(mode: "on"))
            assertEq(try? EldenPluginSystemControlGate.validate(action: "sleep_save.set", value: true, sessionOnConsole: true, screenLocked: false).get(), .sleepSaveSet(enabled: true))
            assertEq(try? EldenPluginSystemControlGate.validate(action: "screen.lock", value: nil, sessionOnConsole: true, screenLocked: false).get(), .screenLock)
            assertEq(try? EldenPluginSystemControlGate.validate(action: "system.sleep", value: nil, sessionOnConsole: true, screenLocked: false).get(), .systemSleep)
            assertEq(try? EldenPluginSystemControlGate.validate(action: "boot.switch_prompt", value: nil, sessionOnConsole: true, screenLocked: false).get(), .bootSwitchPrompt)
            if case .failure(let e) = EldenPluginSystemControlGate.validate(action: "brightness.set", value: true, sessionOnConsole: true, screenLocked: false) {
                assertEq(e.code, "invalid_brightness")
            } else { assertTrue(false, "Bool must not pass numeric brightness.set") }

            if case .failure(let e) = EldenPluginPointerEventGate.validate(kind: "move_rel", dx: Double.nan, dy: 0, x: nil, y: nil, scrollDx: nil, scrollDy: nil, displayId: nil, gesture: nil, sessionOnConsole: true, screenLocked: false, isActiveTrackpadSlot: true) {
                assertEq(e.code, "invalid_pointer_coordinate")
            } else { assertTrue(false, "NaN pointer dx must fail") }
            if case .failure(let e) = EldenPluginPointerEventGate.validate(kind: "click", dx: 0, dy: 0, x: nil, y: nil, scrollDx: nil, scrollDy: nil, displayId: nil, gesture: nil, sessionOnConsole: true, screenLocked: true, isActiveTrackpadSlot: true) {
                assertEq(e.code, "pointer_blocked_lockscreen")
            } else { assertTrue(false, "lockscreen must block pointer_event") }

            // 15. Broker v2 live E2E: key_event + secure_field fallback, pointer_event, focus/display push, UI v2 clamping
            let v2LiveDir = base.appendingPathComponent("v2_live_user", isDirectory: true)
            let kbdPkg = v2LiveDir.appendingPathComponent("live_kbd", isDirectory: true)
            let padPkg = v2LiveDir.appendingPathComponent("live_pad", isDirectory: true)
            try! FileManager.default.createDirectory(at: kbdPkg, withIntermediateDirectories: true)
            try! FileManager.default.createDirectory(at: padPkg, withIntermediateDirectories: true)
            let kbdEnvOut = base.appendingPathComponent("live_kbd_env.txt")
            let padEnvOut = base.appendingPathComponent("live_pad_env.txt")
            try! #"{"api_version":2,"id":"com.test.livekbd","name":"LiveKbd","version":"1.0.0","kind":"slot_provider","slot":"slot.keyboard","entrypoint":"run.sh","capabilities":["input.key_event","input.secure_field","focus.observe","display.observe","ui.card"]}"#
                .data(using: .utf8)!.write(to: kbdPkg.appendingPathComponent("manifest.json"))
            try! "#!/bin/sh\nprintf '%s|%s\\n' \"$ELDEN_PLUGIN_ID\" \"$ELDEN_PLUGIN_TOKEN\" > \"\(kbdEnvOut.path)\"\nsleep 15\n"
                .write(to: kbdPkg.appendingPathComponent("run.sh"), atomically: true, encoding: .utf8)
            try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: kbdPkg.appendingPathComponent("run.sh").path)

            try! #"{"api_version":2,"id":"com.test.livepad","name":"LivePad","version":"1.0.0","kind":"slot_provider","slot":"slot.trackpad","entrypoint":"run.sh","capabilities":["input.pointer_event","system.control"]}"#
                .data(using: .utf8)!.write(to: padPkg.appendingPathComponent("manifest.json"))
            try! "#!/bin/sh\nprintf '%s|%s\\n' \"$ELDEN_PLUGIN_ID\" \"$ELDEN_PLUGIN_TOKEN\" > \"\(padEnvOut.path)\"\nsleep 15\n"
                .write(to: padPkg.appendingPathComponent("run.sh"), atomically: true, encoding: .utf8)
            try! FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: padPkg.appendingPathComponent("run.sh").path)

            let rotationEnv = base.appendingPathComponent("live_rotation_env.txt")
            let rotationPkg = makePlugin(root: v2LiveDir, folder: "live_rotation", id: "com.test.rotation", caps: [],
                                         script: "#!/bin/sh\necho \"$ELDEN_PLUGIN_TOKEN\" > \"\(rotationEnv.path)\"\nsleep 15\n")
            let rotationManifest = EldenPluginManifest(apiVersion: 2, id: "com.test.rotation", name: "Rotation",
                version: "1", kind: "slot_provider", slot: "slot.overlay.rotation", entrypoint: "run.sh")
            try! JSONEncoder().encode(rotationManifest).write(to: rotationPkg.appendingPathComponent("manifest.json"))
            let liveFound = EldenPluginDiscovery.discoverAll(builtinDir: adminDir, adminDir: adminDir, userDir: v2LiveDir)
            assertEq(liveFound.count, 3)
            let liveKbdPlugin = liveFound.first(where: { $0.id == "com.test.livekbd" })!
            let livePadPlugin = liveFound.first(where: { $0.id == "com.test.livepad" })!
            var liveStore = EldenPluginTrustStore()
            liveStore.approveAndEnable(liveKbdPlugin)
            liveStore.approveAndEnable(livePadPlugin)
            liveStore.approveAndEnable(liveFound.first { $0.id == rotationManifest.id }!)
            let liveTrustURL = base.appendingPathComponent("v2_live_trust.json")
            try! liveStore.save(to: liveTrustURL)

            let liveSM = SlotManager(
                slotStateFileOverride: base.appendingPathComponent("v2_live_slot.json"),
                safeModeFlagOverride: base.appendingPathComponent("v2_live_safe.flag"),
                layoutConfigFileOverride: base.appendingPathComponent("v2_live_layout.json")
            )
            liveSM.select("com.test.livekbd", for: .slotKeyboard)
            liveSM.select("com.test.livepad", for: .slotTrackpad)
            liveSM.select(rotationManifest.id, for: .slotOverlayRotation)

            let supV2 = PluginSupervisor()
            let v2Sock = URL(fileURLWithPath: "/tmp/elden-v2-\(getpid()).sock")
            defer { unlink(v2Sock.path) }
            supV2.builtinDirOverride = adminDir
            supV2.adminDirOverride = adminDir
            supV2.userDirOverride = v2LiveDir
            supV2.trustStateFileOverride = liveTrustURL
            supV2.runtimeSnapshotFileOverride = base.appendingPathComponent("v2_live_runtime.json")
            supV2.socketURLOverride = v2Sock
            supV2.slotManager = liveSM
            var focusSecureNow = false
            var keyEvents: [EldenPluginKeyEventRequest] = []
            var ptrEvents: [EldenPluginPointerEventRequest] = []
            var sysControls: [EldenPluginSystemControlRequest] = []
            supV2.focusProvider = {
                EldenFocusObservation(inTextField: true, secureInput: focusSecureNow, appBundleId: "com.apple.Terminal", rectX: 10, rectY: 20, rectW: 200, rectH: 30)
            }
            supV2.displayProvider = {
                EldenDisplayObservation(displays: [EldenDisplayInfo(displayId: 1, width: 1520, height: 950, scale: 2.0, rotationDeg: 0, isBuiltin: true, isMain: true)])
            }
            supV2.keyEventHandler = { keyEvents.append($0); return true }
            supV2.pointerEventHandler = { ptrEvents.append($0); return true }
            supV2.systemControlHandler = { sysControls.append($0); return .success(()) }
            supV2.start()

            let dlV2 = Date().addingTimeInterval(3.0)
            while (!FileManager.default.fileExists(atPath: kbdEnvOut.path) || !FileManager.default.fileExists(atPath: padEnvOut.path)) && Date() < dlV2 {
                try? await Task.sleep(for: .milliseconds(50))
            }
            let kp = (try! String(contentsOf: kbdEnvOut, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|").map(String.init)
            let pp = (try! String(contentsOf: padEnvOut, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|").map(String.init)

            for _ in 0..<40 where !FileManager.default.fileExists(atPath: rotationEnv.path) {
                try? await Task.sleep(for: .milliseconds(50))
            }
            let rotationToken = try! String(contentsOf: rotationEnv, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            let rotationFD = connectUnixSocket(v2Sock.path)
            defer { Darwin.close(rotationFD) }
            let kbdFD = connectUnixSocket(v2Sock.path)
            let padFD = connectUnixSocket(v2Sock.path)
            defer { Darwin.close(kbdFD); Darwin.close(padFD) }

            await Task.detached {
                let rh = rpcCall(rotationFD, ["id": "1", "method": "hello", "params": ["plugin_id": rotationManifest.id, "token": rotationToken]])
                assertEq(rh["ok"] as? Bool, true)
                let kh = rpcCall(kbdFD, ["id": "1", "method": "hello", "params": ["plugin_id": kp[0], "token": kp[1]]])
                assertEq(kh["ok"] as? Bool, true)
                let khRes = kh["result"] as? [String: Any]
                assertEq(khRes?["api_version"] as? Int, 2)
                assertEq(khRes?["slot"] as? String, "slot.keyboard")

                let ph = rpcCall(padFD, ["id": "1", "method": "hello", "params": ["plugin_id": pp[0], "token": pp[1]]])
                assertEq(ph["ok"] as? Bool, true)

                // Normal key event succeeds
                let ke1 = rpcCall(kbdFD, ["id": "2", "method": "input.key_event", "params": ["key_code": 0, "event_type": "tap", "modifiers": ["shift"]]])
                assertEq(ke1["ok"] as? Bool, true)

                // Focus get + subscribe (must contain NO text content)
                let fg = rpcCall(kbdFD, ["id": "3", "method": "focus.subscribe"])
                assertEq(fg["ok"] as? Bool, true)
                let fgRes = fg["result"] as? [String: Any]
                assertEq(fgRes?["in_text_field"] as? Bool, true)
                assertEq(fgRes?["secure_input"] as? Bool, false)
                assertTrue(fgRes?["text"] == nil)

                // Display subscribe
                let dg = rpcCall(kbdFD, ["id": "4", "method": "display.subscribe"])
                assertEq(dg["ok"] as? Bool, true)

                // Trackpad pointer event + extended system.control
                let pe1 = rpcCall(padFD, ["id": "2", "method": "input.pointer_event", "params": ["kind": "move_rel", "dx": 12.5, "dy": -4.0]])
                assertEq(pe1["ok"] as? Bool, true)
                let sc1 = rpcCall(padFD, ["id": "3", "method": "system.control.invoke", "params": ["action": "brightness.set", "value": 0.75]])
                assertEq(sc1["ok"] as? Bool, true)

                // Declarative UI v2 card with oversized series & grid_buttons gets clamped
                let bigSeries = (0..<50).map { Double($0) }
                let bigGrid = (0..<12).map { ["id": "g\($0)", "title": "B\($0)"] }
                let ui2 = rpcCall(kbdFD, ["id": "5", "method": "ui.card.set", "params": [
                    "title": "UIv2", "placement": "home", "tile_size": "2x2",
                    "items": [
                        ["kind": "slider", "id": "br", "title": "亮度", "double_value": 0.6, "min_value": 0.0, "max_value": 1.0],
                        ["kind": "ring", "title": "电量", "double_value": 0.85],
                        ["kind": "sparkline", "title": "功耗", "series": bigSeries],
                        ["kind": "grid", "title": "快捷", "grid_buttons": bigGrid]
                    ]
                ]])
                assertEq(ui2["ok"] as? Bool, true)
            }.value

            // Verify UI v2 clamping
            let v2Card = supV2.cards(for: .home).first?.spec
            assertEq(v2Card?.resolvedTileSize, .large)
            assertEq(v2Card?.items.first(where: { $0.kind == "sparkline" })?.series?.count, 32)
            assertEq(v2Card?.items.first(where: { $0.kind == "grid" })?.gridButtons?.count, 8)
            assertEq(keyEvents.count, 1)
            assertEq(ptrEvents.count, 1)
            assertEq(sysControls, [.brightnessSet(level: 0.75)])

            // Broadcast focus change -> secure_input=true triggers fallback & pushes event to kbdFD
            focusSecureNow = true
            supV2.broadcastFocus(EldenFocusObservation(inTextField: true, secureInput: true, appBundleId: "com.apple.SecurityAgent", rectX: 0, rectY: 0, rectW: 100, rectH: 20))
            assertTrue(liveSM.secureFieldFallbackActive, "secure field must activate fallback")

            // Broadcast display change -> pushes display.changed event to kbdFD
            supV2.broadcastDisplay(EldenDisplayObservation(displays: [EldenDisplayInfo(displayId: 2, width: 950, height: 1520, scale: 2.0, rotationDeg: 90, isBuiltin: true, isMain: true)]))

            await Task.detached {
                let rotation = readJSONLine(rotationFD)
                assertEq(rotation["event"] as? String, "slot.overlay.rotation.show")
                assertEq((rotation["params"] as? [String: Any])?["rotation_deg"] as? Int, 90)
                let ev1 = readJSONLine(kbdFD)
                let ev2 = readJSONLine(kbdFD)
                let eventNames = Set([ev1["event"] as? String ?? "", ev2["event"] as? String ?? ""])
                assertTrue(eventNames.contains("focus.changed"), "expected focus.changed push, got \(eventNames)")
                assertTrue(eventNames.contains("display.changed"), "expected display.changed push, got \(eventNames)")

                // Key event while secure_input=true & NOT explicitly approved MUST fail with fallback code
                let blocked = rpcCall(kbdFD, ["id": "6", "method": "input.key_event", "params": ["key_code": 1, "event_type": "tap"]])
                assertEq(blocked["ok"] as? Bool, false)
                assertTrue((blocked["error"] as? String) == "input_blocked_secure_input_fallback" || (blocked["error"] as? String) == "slot_not_active:slot.keyboard")
            }.value

            // Explicit opt-in for input.secure_field clears fallback and allows key_event in secure field
            _ = liveStore.setSecureFieldAllowed(liveKbdPlugin, allowed: true)
            try! liveStore.save(to: liveTrustURL)
            supV2.broadcastFocus(EldenFocusObservation(inTextField: true, secureInput: true, appBundleId: "com.apple.SecurityAgent", rectX: 0, rectY: 0, rectW: 100, rectH: 20))
            assertTrue(!liveSM.secureFieldFallbackActive, "explicit opt-in disables fallback")
            await Task.detached {
                let focusEv = readJSONLine(kbdFD)
                assertEq(focusEv["event"] as? String, "focus.changed")
                let allowed = rpcCall(kbdFD, ["id": "7", "method": "input.key_event", "params": ["key_code": 1, "event_type": "tap"]])
                assertEq(allowed["ok"] as? Bool, true, "explicitly approved secure_field must succeed")
            }.value

            supV2.stopAll()

            // 16. M2 Live E2E test with bundled Python `plugins/examples/keyboard-slot-demo`
            let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let demoCandidates = [
                repoRoot.appendingPathComponent("plugins/examples/keyboard-slot-demo", isDirectory: true),
                repoRoot.appendingPathComponent("legion-y700-gen4-macos/plugins/examples/keyboard-slot-demo", isDirectory: true),
            ]
            if let demoSrc = demoCandidates.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) }) {
                let demoUserDir = base.appendingPathComponent("m2_demo_user", isDirectory: true)
                let demoDst = demoUserDir.appendingPathComponent("keyboard-slot-demo", isDirectory: true)
                try! FileManager.default.createDirectory(at: demoUserDir, withIntermediateDirectories: true)
                try! FileManager.default.copyItem(at: demoSrc, to: demoDst)

                let demoFound = EldenPluginDiscovery.discoverAll(builtinDir: adminDir, adminDir: adminDir, userDir: demoUserDir)
                assertEq(demoFound.map(\.id), ["com.elden.example.keyboard-slot-demo"])
                var demoStore = EldenPluginTrustStore()
                demoStore.approveAndEnable(demoFound[0])
                let demoTrustURL = base.appendingPathComponent("m2_demo_trust.json")
                try! demoStore.save(to: demoTrustURL)

                let demoSM = SlotManager(
                    slotStateFileOverride: base.appendingPathComponent("m2_demo_slot.json"),
                    safeModeFlagOverride: base.appendingPathComponent("m2_demo_safe.flag"),
                    layoutConfigFileOverride: base.appendingPathComponent("m2_demo_layout.json")
                )
                demoSM.select("com.elden.example.keyboard-slot-demo", for: .slotKeyboard)

                let supDemo = PluginSupervisor()
                let demoSock = URL(fileURLWithPath: "/tmp/elden-m2demo-\(getpid()).sock")
                defer { unlink(demoSock.path) }
                supDemo.builtinDirOverride = adminDir
                supDemo.adminDirOverride = adminDir
                supDemo.userDirOverride = demoUserDir
                supDemo.trustStateFileOverride = demoTrustURL
                supDemo.runtimeSnapshotFileOverride = base.appendingPathComponent("m2_demo_runtime.json")
                supDemo.socketURLOverride = demoSock
                supDemo.slotManager = demoSM
                var demoSecure = false
                var demoKeys: [EldenPluginKeyEventRequest] = []
                supDemo.focusProvider = {
                    EldenFocusObservation(inTextField: true, secureInput: demoSecure, appBundleId: "com.apple.TextEdit", rectX: 0, rectY: 0, rectW: 100, rectH: 20)
                }
                supDemo.keyEventHandler = { demoKeys.append($0); return true }
                supDemo.start()

                // Wait for Python plugin to connect and complete hello handshake
                var dispatched = false
                for _ in 0..<40 {
                    if supDemo.dispatchSlotEvent(slot: .slotKeyboard, event: "slot.keyboard.show") {
                        dispatched = true
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                assertTrue(dispatched, "python keyboard-slot-demo must connect and accept slot.keyboard.show")

                // Wait for plugin to send input.key_event(vk=0) on show
                for _ in 0..<30 {
                    if !demoKeys.isEmpty { break }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                assertTrue(!demoKeys.isEmpty, "python keyboard-slot-demo must inject key_event via Broker v2")
                assertEq(demoKeys[0].keyCode, 0)

                // Password field triggers automatic fallback to official builtin keyboard
                demoSecure = true
                supDemo.broadcastFocus(EldenFocusObservation(inTextField: true, secureInput: true, appBundleId: "com.apple.SecurityAgent", rectX: 0, rectY: 0, rectW: 100, rectH: 20))
                assertTrue(demoSM.secureFieldFallbackActive, "python keyboard slot must fall back in password field")
                assertEq(supDemo.activeSlotProviderId(for: .slotKeyboard), EldenPluginSlot.slotKeyboard.defaultBuiltinId)
                supDemo.stopAll()
            } else {
                assertTrue(false, "missing plugins/examples/keyboard-slot-demo")
            }

            // 17. M3 Bundled center-packs (3), overlay-packs (3), trackpad-packs (5) + CenterOverlayPackRegistry
            let m3RootCandidates = [
                repoRoot.appendingPathComponent("plugins/builtin", isDirectory: true),
                repoRoot.appendingPathComponent("legion-y700-gen4-macos/plugins/builtin", isDirectory: true),
            ]
            guard let builtinPacksRoot = m3RootCandidates.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("center-packs").path) }) else {
                assertTrue(false, "missing plugins/builtin/{center,overlay,trackpad}-packs")
                return
            }
            let centerDisc = EldenPluginDiscovery.discoverAll(builtinDir: builtinPacksRoot.appendingPathComponent("center-packs"), adminDir: adminDir, userDir: adminDir)
            let overlayDisc = EldenPluginDiscovery.discoverAll(builtinDir: builtinPacksRoot.appendingPathComponent("overlay-packs"), adminDir: adminDir, userDir: adminDir)
            let padDisc = EldenPluginDiscovery.discoverAll(builtinDir: builtinPacksRoot.appendingPathComponent("trackpad-packs"), adminDir: adminDir, userDir: adminDir)
            assertEq(centerDisc.count, 3, "expected 3 center themes")
            assertEq(overlayDisc.count, 3, "expected 3 overlay themes")
            assertEq(padDisc.count, 5, "expected 5 trackpad packs (3 themes + 2 gestures)")

            let m3SlotURL = base.appendingPathComponent("m3_slot.json")
            let m3SafeURL = base.appendingPathComponent("m3_safe.flag")
            let m3UserDir = base.appendingPathComponent("m3_user", isDirectory: true)
            let customCenterDir = m3UserDir.appendingPathComponent("my_center_theme", isDirectory: true)
            try! FileManager.default.createDirectory(at: customCenterDir, withIntermediateDirectories: true)
            try! #"{"api_version":2,"id":"com.community.center.neon","name":"NeonCC","version":"1.0.0","kind":"theme_pack","slot":"center.theme","payload":"theme.json","capabilities":[]}"#
                .data(using: .utf8)!.write(to: customCenterDir.appendingPathComponent("manifest.json"))
            var neonCenter = CenterThemeSpec.builtinThemes[1]
            neonCenter = CenterThemeSpec(
                id: "com.community.center.neon", name: "NeonCC", description: "test", material: "solid",
                cardCornerRadius: 16, cardOpacity: 0.9, cardBorderWidth: 1.0, defaultDensity: "compact",
                light: neonCenter.light, dark: neonCenter.dark
            )
            try! JSONEncoder().encode(neonCenter).write(to: customCenterDir.appendingPathComponent("theme.json"))

            CenterOverlayPackRegistry.saveActiveCenterTheme("com.community.center.neon", slotStateURL: m3SlotURL, postNotification: false)
            CenterOverlayPackRegistry.saveActiveOverlayTheme("org.elden.builtin.overlay.theme.bottom_bar", slotStateURL: m3SlotURL, postNotification: false)
            let savedWidgets = CenterOverlayPackRegistry.saveEnabledWidgets(["org.elden.builtin.widget.overview", "org.elden.builtin.widget.refresh"], slotStateURL: m3SlotURL, postNotification: false)
            assertEq(savedWidgets.count, 2)
            assertEq(CenterOverlayPackRegistry.saveEnabledWidgets([], slotStateURL: m3SlotURL, postNotification: false).count, 1)
            _ = CenterOverlayPackRegistry.saveEnabledWidgets(["org.elden.builtin.widget.overview", "org.elden.builtin.widget.refresh"], slotStateURL: m3SlotURL, postNotification: false)

            let activeC = CenterOverlayPackRegistry.activeCenterTheme(
                builtinDir: builtinPacksRoot.appendingPathComponent("center-packs"), adminDir: adminDir, userDir: m3UserDir,
                slotStateURL: m3SlotURL, safeModeFlagURL: m3SafeURL
            )
            assertEq(activeC.id, "com.community.center.neon")
            let activeO = CenterOverlayPackRegistry.activeOverlayTheme(
                builtinDir: builtinPacksRoot.appendingPathComponent("overlay-packs"), adminDir: adminDir, userDir: m3UserDir,
                slotStateURL: m3SlotURL, safeModeFlagURL: m3SafeURL
            )
            assertEq(activeO.id, "org.elden.builtin.overlay.theme.bottom_bar")
            assertEq(CenterOverlayPackRegistry.resolvedEnabledWidgets(slotStateURL: m3SlotURL, safeModeFlagURL: m3SafeURL), ["org.elden.builtin.widget.overview", "org.elden.builtin.widget.refresh"])

            // Safe mode forces builtin glass center, capsule overlay, and all default widgets
            try! Data("1".utf8).write(to: m3SafeURL)
            assertEq(CenterOverlayPackRegistry.activeCenterTheme(
                builtinDir: builtinPacksRoot.appendingPathComponent("center-packs"), adminDir: adminDir, userDir: m3UserDir,
                slotStateURL: m3SlotURL, safeModeFlagURL: m3SafeURL
            ).id, CenterThemeSpec.defaultGlassId)
            assertEq(CenterOverlayPackRegistry.activeOverlayTheme(
                builtinDir: builtinPacksRoot.appendingPathComponent("overlay-packs"), adminDir: adminDir, userDir: m3UserDir,
                slotStateURL: m3SlotURL, safeModeFlagURL: m3SafeURL
            ).id, OverlayThemeSpec.defaultCapsuleId)
            assertEq(CenterOverlayPackRegistry.resolvedEnabledWidgets(slotStateURL: m3SlotURL, safeModeFlagURL: m3SafeURL), EldenSlotSelectionStore.defaultWidgets)
            assertEq(CenterWidgetCatalog.all.count, 8)

            // --- Protocol v2.1 tests: 21 slots, AutomationEvaluator, menubar/diagnostics/haptics/IME proxy ---
            assertEq(EldenPluginSlot.allCases.count, 21)
            assertTrue(EldenPluginCapability(rawValue: "ime.compose") != nil)
            assertTrue(EldenPluginCapability(rawValue: "diagnostics.read") != nil)
            assertTrue(EldenPluginCapability(rawValue: "hardware.haptic") != nil)

            // Built-in automation packs load cleanly
            let autoProfiles = AutomationPackRegistry.loadProfiles(
                builtinDir: builtinPacksRoot.appendingPathComponent("automation-packs"),
                adminDir: adminDir,
                userDir: adminDir,
                safeMode: false
            )
            assertEq(autoProfiles.count, 4)

            // AutomationEvaluator trigger matching, rising-edge dedup, 2s cooldown, allowlist, safe mode
            let evaluator = AutomationEvaluator(cooldownSeconds: 2.0)
            let testProfile = AutomationProfileSpec(
                id: "test.auto",
                name: "Test",
                description: nil,
                rules: [
                    AutomationRule(
                        id: "r_game",
                        name: "Game",
                        trigger: AutomationTrigger(frontAppBundles: ["com.example.game"], externalDisplayConnected: nil, onACPower: true, hourStart: nil, hourEnd: nil),
                        actions: [
                            AutomationAction(op: "refresh.set", value: "165"),
                            AutomationAction(op: "shell.exec", value: "rm -rf /"),
                        ]
                    )
                ]
            )
            let gameCtx = AutomationContext(frontBundleId: "com.example.game", externalDisplayConnected: false, onACPower: true, hourOfDay: 14)
            let idleCtx = AutomationContext(frontBundleId: "com.apple.Finder", externalDisplayConnected: false, onACPower: true, hourOfDay: 14)
            let a1 = evaluator.evaluate(profile: testProfile, context: gameCtx, safeMode: false, now: 10.0)
            assertEq(a1.count, 1)
            assertEq(a1[0].op, "refresh.set")
            assertEq(a1[0].value, "165")
            // Rising-edge dedup: still matching -> no duplicate fire
            assertEq(evaluator.evaluate(profile: testProfile, context: gameCtx, safeMode: false, now: 10.5).count, 0)
            // Exit and re-enter within 2s cooldown -> suppressed
            assertEq(evaluator.evaluate(profile: testProfile, context: idleCtx, safeMode: false, now: 10.6).count, 0)
            assertEq(evaluator.evaluate(profile: testProfile, context: gameCtx, safeMode: false, now: 11.0).count, 0)
            // Exit and re-enter after cooldown -> fires again
            assertEq(evaluator.evaluate(profile: testProfile, context: idleCtx, safeMode: false, now: 11.1).count, 0)
            assertEq(evaluator.evaluate(profile: testProfile, context: gameCtx, safeMode: false, now: 12.5).count, 1)
            // Safe mode disables all automation
            assertEq(evaluator.evaluate(profile: testProfile, context: gameCtx, safeMode: true, now: 20.0).count, 0)

            // Haptics & IME gates
            assertEq(EldenPluginHapticsGate.validate(preset: "CONFIRM"), "confirm")
            assertTrue(EldenPluginHapticsGate.validate(preset: "bogus") == nil)
            assertTrue(!EldenPluginImeGate.validateRequest(raw: "nihk", isSecureField: true))
            assertTrue(EldenPluginImeGate.validateRequest(raw: "nihk", isSecureField: false))

            // Live Broker v2.1 test: ime-shuangpin-demo proxy + inline-monitor-demo (sidebar_inline, menubar, diagnostics)
            let v21Base = base.appendingPathComponent("v21", isDirectory: true)
            let v21User = v21Base.appendingPathComponent("user", isDirectory: true)
            let v21Admin = v21Base.appendingPathComponent("admin", isDirectory: true)
            let v21Builtin = v21Base.appendingPathComponent("builtin", isDirectory: true)
            let v21Trust = v21Base.appendingPathComponent("trust.json")
            let v21Runtime = v21Base.appendingPathComponent("runtime.json")
            let v21SlotFile = v21Base.appendingPathComponent("slot.json")
            let v21SafeFile = v21Base.appendingPathComponent("safe.flag")
            let v21Sock = URL(fileURLWithPath: "/tmp/elden-v21-\(getpid()).sock")
            defer { try? FileManager.default.removeItem(at: v21Sock) }
            try! FileManager.default.createDirectory(at: v21User, withIntermediateDirectories: true)
            try! FileManager.default.createDirectory(at: v21Admin, withIntermediateDirectories: true)
            try! FileManager.default.createDirectory(at: v21Builtin, withIntermediateDirectories: true)

            let examplesRoot = builtinPacksRoot.deletingLastPathComponent().appendingPathComponent("examples", isDirectory: true)
            let imeDemoSrc = examplesRoot.appendingPathComponent("ime-shuangpin-demo", isDirectory: true)
            let inlineDemoSrc = examplesRoot.appendingPathComponent("inline-monitor-demo", isDirectory: true)
            if FileManager.default.fileExists(atPath: imeDemoSrc.path) &&
               FileManager.default.fileExists(atPath: inlineDemoSrc.path) {
                try! FileManager.default.copyItem(at: imeDemoSrc, to: v21User.appendingPathComponent("ime-shuangpin-demo"))
                try! FileManager.default.copyItem(at: inlineDemoSrc, to: v21User.appendingPathComponent("inline-monitor-demo"))
                let discV21 = EldenPluginDiscovery.discoverAll(builtinDir: v21Builtin, adminDir: v21Admin, userDir: v21User)
                assertEq(discV21.count, 2)
                var storeV21 = EldenPluginTrustStore()
                for p in discV21 { storeV21.approveAndEnable(p) }
                try! storeV21.save(to: v21Trust)

                let smV21 = SlotManager(slotStateFileOverride: v21SlotFile, safeModeFlagOverride: v21SafeFile)
                smV21.select("com.elden.example.ime-shuangpin-demo", for: .slotKeyboardIme)

                let supV21 = PluginSupervisor()
                supV21.slotManager = smV21
                supV21.builtinDirOverride = v21Builtin
                supV21.adminDirOverride = v21Admin
                supV21.userDirOverride = v21User
                supV21.trustStateFileOverride = v21Trust
                supV21.runtimeSnapshotFileOverride = v21Runtime
                supV21.socketURLOverride = v21Sock
                supV21.telemetryProvider = { ["battery_percent": 82, "refresh_hz": 120, "cpu_temp_c": 42, "display_power_w": 6.5] }
                supV21.start()

                // Wait for both python demos to connect and publish UI/diagnostics
                let deadline = Date().addingTimeInterval(3.0)
                while Date() < deadline {
                    if !supV21.menubarItems.isEmpty && !supV21.diagnosticChecksByPlugin.isEmpty && !supV21.panels.isEmpty {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                assertEq(supV21.panels.first?.spec.resolvedEmbedMode, "sidebar_inline")
                assertEq(supV21.menubarItems.count, 1)
                assertEq(supV21.diagnosticChecksByPlugin.first?.checks.count, 2)

                // Query ime.compose off MainActor so PluginSupervisor can accept and handle on MainActor
                func queryImeAsync(raw: String, secure: Bool) async -> [String: Any]? {
                    let sockPath = v21Sock.path
                    return await Task.detached {
                        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
                        guard fd >= 0 else { return nil }
                        defer { Darwin.close(fd) }
                        var tv = timeval(tv_sec: 1, tv_usec: 0)
                        Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                        var addr = sockaddr_un()
                        addr.sun_family = sa_family_t(AF_UNIX)
                        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
                            let bytes = Array(sockPath.utf8)
                            for i in 0..<min(bytes.count, buf.count - 1) { buf[i] = bytes[i] }
                        }
                        let rc = withUnsafePointer(to: &addr) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                            }
                        }
                        guard rc == 0 else { return nil }
                        let req: [String: Any] = ["id": "t-ime", "method": "ime.compose", "params": ["raw": raw, "secure": secure]]
                        var payload = try! JSONSerialization.data(withJSONObject: req)
                        payload.append(0x0A)
                        _ = payload.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, payload.count) }
                        var buf = [UInt8](repeating: 0, count: 4096)
                        let n = Darwin.read(fd, &buf, buf.count)
                        guard n > 0 else { return nil }
                        let data = Data(buf[0..<n]).prefix(while: { $0 != 0x0A })
                        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    }.value
                }
                let blockedResp = await queryImeAsync(raw: "nihk", secure: true)
                assertEq(blockedResp?["ok"] as? Bool, false)
                assertEq(blockedResp?["error"] as? String, "ime_blocked_secure_input")

                var okResp: [String: Any]? = nil
                let imeDeadline = Date().addingTimeInterval(3.0)
                while Date() < imeDeadline {
                    let resp = await queryImeAsync(raw: "nihk", secure: false)
                    okResp = resp
                    if (resp?["ok"] as? Bool) == true { break }
                    if (resp?["error"] as? String) != "no_ime_provider" { break }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                if (okResp?["ok"] as? Bool) != true {
                    print("DEBUG okResp: \(String(describing: okResp))")
                }
                assertEq(okResp?["ok"] as? Bool, true)
                let cands = ((okResp?["result"] as? [String: Any])?["candidates"] as? [[String: Any]]) ?? []
                assertTrue(cands.contains(where: { ($0["text"] as? String) == "你好" }))

                supV21.stopAll()
            }
        }.value
        // A real desktop bridge talks to the real Broker. A fixture records the child PID
        // without changing the host's display settings or requesting accessibility permission.
        await Task { @MainActor in
            let fm = FileManager.default
            let root = base.appendingPathComponent("DesktopPlugins")
            let desktop = root.appendingPathComponent(EldenPluginPaths.desktopPrefix + "color")
            let applet = desktop.appendingPathComponent("color.app/Contents/MacOS/applet")
            let childPID = base.appendingPathComponent("color.pid")
            let id = EldenPluginPaths.desktopPrefix + "color"
            try! fm.createDirectory(at: desktop, withIntermediateDirectories: true)
            try! fm.createDirectory(at: applet.deletingLastPathComponent(), withIntermediateDirectories: true)
            let manifest = EldenPluginManifest(apiVersion: 2, id: id, name: "内屏色彩", version: "1.0.0",
                                               kind: "extension", entrypoint: "desktop-plugin", capabilities: ["ui.panel"])
            try! JSONEncoder().encode(manifest).write(to: desktop.appendingPathComponent("manifest.json"))
            try! fm.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[1]), to: desktop.appendingPathComponent("desktop-plugin"))
            let fixture = """
            #!/bin/sh
            test -z "$ELDEN_PLUGIN_TOKEN" || exit 1
            echo $$ > '\(childPID.path)'
            exec /bin/sleep 15
            """
            try! fixture.write(to: applet, atomically: true, encoding: .utf8)
            try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: applet.path)
            let found = EldenPluginDiscovery.discoverAll(builtinDir: adminDir, adminDir: adminDir, userDir: root)
            assertEq(found.map(\.id), [id])
            var trust = EldenPluginTrustStore()
            assertTrue(!trust.effectiveTrust(for: found[0]).enabled)
            let sup = PluginSupervisor.shared
            sup.builtinDirOverride = adminDir
            sup.adminDirOverride = adminDir
            sup.userDirOverride = root
            sup.runtimeSnapshotFileOverride = runtimeURL
            sup.socketURLOverride = sockURL
            sup.trustStateFileOverride = trustURL
            sup.slotManager = SlotManager(slotStateFileOverride: base.appendingPathComponent("desktop-slots.json"),
                                          safeModeFlagOverride: base.appendingPathComponent("desktop-safe"),
                                          layoutConfigFileOverride: base.appendingPathComponent("desktop-layout.json"))
            trust.approveAndEnable(found[0])
            try! trust.save(to: trustURL)
            sup.start()
            defer { sup.stopAll() }
            for _ in 0..<80 where sup.panel(for: id) == nil { try? await Task.sleep(for: .milliseconds(50)) }
            assertEq(sup.panel(for: id)?.spec.title, manifest.name)
            sup.openPluginPanel(pluginId: id)
            for _ in 0..<60 where !fm.fileExists(atPath: childPID.path) { try? await Task.sleep(for: .milliseconds(50)) }
            let pid = Int32(try! String(contentsOf: childPID, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
            assertEq(kill(pid, 0), 0)
            sup.slotManager.setSafeMode(true)
            sup.reloadPlugins()
            assertTrue(sup.panel(for: id) == nil)
            for _ in 0..<60 where kill(pid, 0) == 0 { try? await Task.sleep(for: .milliseconds(50)) }
            assertEq(kill(pid, 0), -1, "desktop applet must stop in safe mode")
            sup.slotManager.setSafeMode(false)
            sup.reloadPlugins()
            for _ in 0..<80 where sup.panel(for: id) == nil { try? await Task.sleep(for: .milliseconds(50)) }
            assertTrue(sup.panel(for: id) != nil)
            trust.setEnabled(found[0], enabled: false)
            try! trust.save(to: trustURL)
            sup.reloadPlugins()
            assertTrue(sup.panel(for: id) == nil)
            print("PASS: desktop bridge, panel launch, child cleanup, safe mode and disable")
        }.value
        print("PASS: Protocol v1+v2+v2.1 plugin discovery, .eldenpack security, automation engine, IME proxy, and Broker v2.1")
    }
}
SWIFT

swiftc -parse-as-library -target arm64-apple-macos15.0 \
  -framework AppKit -framework Carbon -framework Security \
  "$DIR/../EldenPluginContract.swift" "$DIR/CenterOverlayPacks.swift" "$DIR/AutomationEngine.swift" "$DIR/SlotManager.swift" "$DIR/PluginSupervisor.swift" "$TMP/test_main.swift" \
  -o "$TMP/test_plugin_system"
swiftc "$DIR/../EldenDesktopExtras/DesktopPlugin.swift" -o "$TMP/desktop-plugin"
CFFIXED_USER_HOME="$TMP" "$TMP/test_plugin_system" "$TMP/desktop-plugin"
