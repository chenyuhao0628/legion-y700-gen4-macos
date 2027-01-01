// SPDX-License-Identifier: BSD-2-Clause-Patent
// System scanner, non-prompting TCC permission probe runner, and safe action dispatcher for EldenToolbox.app.
import AppKit
import Darwin
import Foundation

enum ToolboxScanner {
    static let unlockSocketPath = "/var/run/org.elden.unlock.sock"

    private static func fileExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    private static func isExecutable(_ path: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: path)
    }

    static func runCapture(_ launchPath: String, _ args: [String], timeoutSec: TimeInterval = 2.0) -> (Int32, String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchPath)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
        } catch {
            return (-1, "")
        }
        let timeout = DispatchWorkItem {
            guard proc.isRunning else { return }
            proc.terminate()
            usleep(50_000)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSec, execute: timeout)
        // Drain while the child is alive. launchctl output can exceed the pipe capacity.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        timeout.cancel()
        let out = String(data: data, encoding: .utf8) ?? ""
        return (proc.terminationStatus, out)
    }

    private static func isProcessRunning(exactName: String) -> Bool {
        let (rc, _) = runCapture("/usr/bin/pgrep", ["-a", "-x", exactName], timeoutSec: 1.5)
        return rc == 0
    }

    private static func isExecutableRunning(fullPath: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: fullPath)
        let (rc, _) = runCapture("/usr/bin/pgrep", ["-a", "-f", "^\(escaped)( |$)"], timeoutSec: 1.5)
        return rc == 0
    }

    private static func probeAppPermissions(appBundlePath: String, executablePath: String) -> AppPermissionProbe? {
        guard fileExists(appBundlePath), isExecutable(executablePath) else { return nil }
        // Launch via LaunchServices (`open -n -g -W`) so macOS attributes TCC responsibility
        // strictly to the target app bundle instead of inheriting EldenToolbox as responsible parent.
        let tmpDir: String = {
            let candidate = NSTemporaryDirectory()
            // Avoid root-only /var/folders/zz/... when invoked via sudo/launchctl so LaunchServices child can write.
            if candidate.contains("/var/folders/zz/") { return "/tmp/" }
            return candidate.hasSuffix("/") ? candidate : candidate + "/"
        }()
        let tmpPath = tmpDir + "elden-probe-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: tmpPath) }
        // Note: fast-exiting probe helpers (~30 ms) often exit before `open -W` attaches kevent(),
        // causing `open` to exit non-zero (ESRCH) even though the probe JSON file was written cleanly.
        // Always read the output file regardless of `open`'s exit status, with a short flush poll.
        _ = runCapture(
            "/usr/bin/open",
            ["-n", "-g", "-W", appBundlePath, "--args", "--probe-permissions-file", tmpPath],
            timeoutSec: 6.0
        )
        for attempt in 0..<20 {
            if let text = try? String(contentsOfFile: tmpPath, encoding: .utf8),
               let probe = PermissionEvaluator.parseProbeJSON(text) {
                return probe
            }
            if attempt < 19 {
                usleep(50_000)
            }
        }
        return nil
    }

    private static func queryUnlockDaemonStatus() -> UnlockDaemonSnapshot? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var one: Int32 = 1
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        addr.sun_len = UInt8(size)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: unlockSocketPath.utf8)
        }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
        }
        guard connected == 0 else { return nil }
        let req = Array("{\"cmd\":\"status\"}\n".utf8)
        let written = req.withUnsafeBytes { write(fd, $0.baseAddress!, req.count) }
        guard written == req.count else { return nil }

        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 2048)
        while data.count < 16384 {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            data.append(contentsOf: chunk.prefix(n))
            if chunk.prefix(n).contains(10) { break }
        }
        return try? JSONDecoder().decode(UnlockDaemonSnapshot.self, from: data)
    }

    private static func readSysctlInt(_ name: String) -> Int {
        var val: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &val, &size, nil, 0) == 0 else { return 0 }
        return Int(val)
    }

    private static func detectSudoPamEnabled() -> Bool {
        guard let text = try? String(contentsOfFile: "/etc/pam.d/sudo_local", encoding: .utf8) else {
            return false
        }
        return text.split(separator: "\n").contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return !trimmed.hasPrefix("#") && trimmed.contains("pam_elden.so")
        }
    }

    private static func detectAdminAnyActive() -> Bool {
        let rights = [
            "system.privilege.admin",
            "system.install.software",
            "system.preferences",
            "com.apple.desktopservices",
        ]
        for r in rights {
            let (rc, out) = runCapture("/usr/bin/security", ["authorizationdb", "read", r], timeoutSec: 1.5)
            if rc == 0 && (out.contains("org.elden.admin.") || out.contains("org.elden.EldenUnlock.admin.")) {
                return true
            }
        }
        return false
    }

    static func installer(in app: URL) -> String? {
        let embedded = app.appendingPathComponent(ComponentPackage.resources + "/install_elden_toolkit.sh")
        if fileExists(embedded.path) { return embedded.path }
        let parent = app.deletingLastPathComponent()
        let tools = parent.deletingLastPathComponent()
        guard parent.lastPathComponent == "EldenToolbox", tools.lastPathComponent == "tools" else { return nil }
        let script = tools.appendingPathComponent("install_elden_toolkit.sh").path
        return fileExists(script) ? script : nil
    }

    static func agentDisabled(_ label: String, overrides: String) -> Bool {
        overrides.contains("\"\(label)\" => disabled") || overrides.contains("\"\(label)\" => true")
    }

    static func agentEnabled(_ label: String, in directory: String, overrides: String) -> Bool {
        fileExists("\(directory)/\(label).plist") && !agentDisabled(label, overrides: overrides)
    }

    private static func readRotationState() -> (Int?, Bool?) {
        var deg: Int?
        var locked: Bool?
        if isExecutable("/opt/erhai/libexec/sm8750-rotated") {
            let (rc, out) = runCapture("/opt/erhai/libexec/sm8750-rotated", ["--probe"], timeoutSec: 1.5)
            if rc == 0 {
                if let range = out.range(of: #"(?:rot|rotation)[=: ]+(0|90|180|270)"#, options: .regularExpression) {
                    let digits = out[range].filter(\.isNumber)
                    deg = Int(digits)
                }
            }
            let (lrc, lout) = runCapture("/usr/bin/defaults", ["read", "org.erhai.sm8750-rotated", "Locked"], timeoutSec: 1.0)
            if lrc == 0 {
                let trimmed = lout.trimmingCharacters(in: .whitespacesAndNewlines)
                locked = (trimmed == "1" || trimmed.lowercased() == "true")
            } else {
                locked = false
            }
        }
        return (deg, locked)
    }

    static let receipts = "/Library/Application Support/org.elden.Toolbox/Receipts"

    enum BootAgentState { case enabled, disabled, missing }

    static func bootAgentState(overrides: String, exists: (String) -> Bool = fileExists) -> BootAgentState {
        let builtIn = exists("/Library/LaunchAgents/org.erhai.boot-healthy.plist")
            || exists("/System/Library/LaunchAgents/org.erhai.boot-healthy.plist")
        let installed = exists("/Library/LaunchAgents/org.elden.boot-healthy.plist")
        let optedOut = agentDisabled("org.elden.boot-healthy", overrides: overrides)
        if builtIn && !agentDisabled("org.erhai.boot-healthy", overrides: overrides) { return .enabled }
        if installed && !optedOut { return .enabled }
        if builtIn || optedOut || exists("\(receipts)/org.elden.boot-healthy.no-autostart") { return .disabled }
        return .missing
    }

    static func daemonHealth(_ service: SystemDaemon, overrides: String) -> SystemDaemon.Health {
        let label = service.rawValue
        let (rc, output) = runCapture("/bin/launchctl", ["print", "system/" + label])
        return service.health(
            overrides: overrides, status: rc, output: output,
            plistExists: fileExists("/Library/LaunchDaemons/\(label).plist"),
            optedOut: fileExists("\(receipts)/\(label).no-autostart")
        )
    }

    static func scan() -> ToolboxSnapshot {
        let home = NSHomeDirectory()
        let userAgents = "\(home)/Library/LaunchAgents"

        let centerAppPath = "/Applications/EldenCenter.app"
        let centerInstalled = isExecutable("\(centerAppPath)/Contents/MacOS/EldenCenter")
        let hostAppPath = centerInstalled ? centerAppPath : "/Applications/EldenStatus.app"
        let hostExecPath = centerInstalled
            ? "\(centerAppPath)/Contents/MacOS/EldenCenter"
            : "/Applications/EldenStatus.app/Contents/MacOS/EldenStatus"

        let toolboxInstalled = isExecutable("\(centerAppPath)/Contents/Helpers/EldenCenter") ||
            isExecutable("/Applications/EldenToolbox.app/Contents/MacOS/EldenToolbox")
        let statusInstalled = centerInstalled || fileExists("/Applications/EldenStatus.app")
        let padPath = "/Applications/EldenStatus.app/Contents/PlugIns/EldenPad.app"
        let padWorkerPath = "\(hostAppPath)/Contents/Helpers/elden-pad-worker"
        let kbdWorkerPath = "\(hostAppPath)/Contents/Helpers/elden-kbd-worker"
        let unlockUIHostedByCenter = isExecutable("\(centerAppPath)/Contents/Helpers/EldenUnlock")
        let padHostedByStatus = isExecutable(padWorkerPath)
        let keyboardHostedByStatus = isExecutable(kbdWorkerPath)
        let padInstalled = padHostedByStatus || fileExists(padPath)
        let keyboardInstalled = keyboardHostedByStatus || fileExists("/Applications/EldenKeyboard.app")
        let unlockStandaloneInstalled = fileExists("/Applications/EldenUnlock.app")
        let unlockAppInstalled = unlockUIHostedByCenter || unlockStandaloneInstalled
        let unlockPluginInstalled = fileExists("/Library/Security/SecurityAgentPlugins/EldenUnlockPlugin.bundle")
        let adminBundleInstalled = fileExists("/Library/Security/SecurityAgentPlugins/EldenAdmin.bundle")
        let unlockCtlInstalled = isExecutable("/usr/local/bin/elden-unlock-ctl")
        let unlockPamInstalled = fileExists("/Library/Security/EldenUnlock/pam_elden.so")
        // Do not treat EldenCenter's bundled UI helper alone as an installed unlock system component (Pitfall #172).
        let unlockInstalled = unlockPluginInstalled || adminBundleInstalled || unlockCtlInstalled || unlockStandaloneInstalled
        let refreshdInstalled = isExecutable("/usr/local/bin/elden-refreshd")
        let npudInstalled = isExecutable("/usr/local/bin/elden-npud")
        let powerkeyInstalled = isExecutable("/usr/local/libexec/elden-powerkey-sleep")
        let otaInstalled = fileExists("/usr/local/bin/elden-ota") || fileExists("/usr/local/bin/elden-self-update")
        let otaReady = isExecutable("/usr/local/bin/elden-ota") && isExecutable("/usr/local/bin/elden-self-update")
            && fileExists("/opt/elden/repo/tools/EldenOta/elden-self-update.py")
            && fileExists("/opt/elden/repo/scripts/elden_wizard/releases.py")
            && isExecutable("/opt/elden/python/bin/python3")
        let hapticsInstalled = isExecutable("/usr/local/bin/elden-haptic")

        let statusRunning = isExecutableRunning(fullPath: "\(centerAppPath)/Contents/MacOS/EldenCenter") || isProcessRunning(exactName: "EldenStatus")
        let keyboardRunning = isProcessRunning(exactName: "elden-kbd-worker") || isProcessRunning(exactName: "EldenKeyboard")

        let userOverrides = runCapture("/bin/launchctl", ["print-disabled", "gui/\(getuid())"]).1
        let systemOverrides = runCapture("/bin/launchctl", ["print-disabled", "system"]).1
        let centerAgentOn = agentEnabled("org.elden.EldenCenter", in: userAgents, overrides: userOverrides)
        let legacyStatusAgentOn = agentEnabled("org.elden.EldenStatus", in: userAgents, overrides: userOverrides)
        let statusAgentOn = centerInstalled ? centerAgentOn : legacyStatusAgentOn
        let keyboardAgentOn = agentEnabled("org.elden.EldenKeyboard", in: userAgents, overrides: userOverrides)
        let refresh = daemonHealth(.refresh, overrides: systemOverrides)
        let npu = daemonHealth(.npu, overrides: systemOverrides)
        let powerKey = daemonHealth(.powerKey, overrides: systemOverrides)
        var unlock = daemonHealth(.unlock, overrides: systemOverrides)
        let unlockSnap = unlock == .running ? queryUnlockDaemonStatus() : nil
        if unlock == .running && unlockSnap?.ok != true { unlock = .noReply }

        let bootAgent = bootAgentState(overrides: userOverrides)

        var stalledBtm: [String] = []
        if statusInstalled && statusAgentOn && !statusRunning { stalledBtm.append(centerInstalled ? "EldenCenter" : "EldenStatus") }
        if keyboardInstalled && keyboardAgentOn && !keyboardRunning { stalledBtm.append("EldenKeyboard") }
        var missingDaemonPlists: [String] = []
        var disabledDaemons: [String] = []
        let health: [(String, SystemDaemon.Health, Bool)] = [
            ("elden-refreshd", refresh, statusInstalled && refreshdInstalled),
            ("elden-npud", npu, statusInstalled && npudInstalled),
            ("elden-unlockd", unlock, unlockInstalled),
            ("elden-powerkey-sleep", powerKey, powerkeyInstalled),
        ]
        for (name, state, installed) in health where installed {
            switch state {
            case .running: break
            case .disabled: disabledDaemons.append(name)
            case .unregistered: missingDaemonPlists.append(name)
            default: stalledBtm.append(name)
            }
        }

        // The Face directory is readable only by the daemon.
        let faceInstalled = unlockSnap?.faceAvailable == true
        let kbProbe = (!keyboardHostedByStatus && keyboardInstalled)
            ? probeAppPermissions(
                appBundlePath: "/Applications/EldenKeyboard.app",
                executablePath: "/Applications/EldenKeyboard.app/Contents/MacOS/EldenKeyboard"
            )
            : nil
        let stProbe = statusInstalled
            ? probeAppPermissions(
                appBundlePath: hostAppPath,
                executablePath: hostExecPath
            )
            : nil
        let padProbe = (!padHostedByStatus && fileExists(padPath))
            ? probeAppPermissions(
                appBundlePath: padPath,
                executablePath: "\(padPath)/Contents/MacOS/EldenPad"
            )
            : nil

        let sudoOn = detectSudoPamEnabled()
        let adminActive = adminBundleInstalled && detectAdminAnyActive()

        let evalInput = PermissionEvaluationInput(
            centerAppInstalled: centerInstalled,
            keyboardInstalled: keyboardInstalled,
            keyboardHostedByStatus: keyboardHostedByStatus,
            keyboardProbe: kbProbe,
            statusInstalled: statusInstalled,
            statusProbe: stProbe,
            padInstalled: padInstalled,
            padHostedByStatus: padHostedByStatus,
            padProbe: padProbe,
            unlockInstalled: unlockInstalled,
            unlockPluginInstalled: unlockPluginInstalled,
            unlockDaemonRunning: unlock == .running,
            unlockDaemonPlistExists: unlock != .unregistered,
            unlockDaemonDisabled: unlock == .disabled,
            unlockStatus: unlockSnap,
            sudoPamEnabled: sudoOn,
            adminBundleInstalled: adminBundleInstalled,
            adminAnyActive: adminActive,
            faceComponentInstalled: faceInstalled,
            btmStalledLabels: stalledBtm,
            missingDaemonPlistLabels: missingDaemonPlists,
            disabledDaemonLabels: disabledDaemons
        )
        let permissions = PermissionEvaluator.evaluate(evalInput)

        var tools: [ToolRecord] = [
            ToolRecord(
                code: .toolbox,
                installed: toolboxInstalled,
                running: Bundle.main.bundlePath == ToolCode.toolbox.appPath || EldenAppBundle.isHostedByCenter,
                autostartEnabled: false,
                detail: centerInstalled ? "已整合至 EldenCenter.app" : (toolboxInstalled ? "已安装到应用程序" : "正在从外部目录运行"),
                primaryPath: centerInstalled ? centerAppPath : "/Applications/EldenToolbox.app",
                extras: [centerInstalled ? "统一控制中心" : "独立管理中心"]
            ),
            ToolRecord(
                code: .status,
                installed: statusInstalled,
                running: statusRunning,
                autostartEnabled: statusAgentOn,
                detail: statusInstalled
                    ? "菜单栏：\(statusRunning ? "运行中" : "未启动") · 刷新率：\(refresh.rawValue) · NPU 服务：\(npu.rawValue)"
                    : "未安装",
                primaryPath: centerInstalled ? centerAppPath : "/Applications/EldenStatus.app",
                extras: [
                    statusAgentOn ? "登录自启：开" : "登录自启：关",
                    padInstalled ? "含 EldenPad 触控板" : "未含触控板",
                ],
                needsRepair: !padInstalled || !refreshdInstalled || !npudInstalled,
                services: [.refresh: refresh, .npu: npu]
            ),
            ToolRecord(
                code: .keyboard,
                installed: keyboardInstalled,
                running: keyboardRunning,
                autostartEnabled: keyboardHostedByStatus ? statusAgentOn : keyboardAgentOn,
                detail: keyboardInstalled ? (keyboardRunning ? "运行中（内核虚拟 HID）" : "已安装，按需启动") : "未安装",
                primaryPath: (centerInstalled && keyboardHostedByStatus) ? centerAppPath : "/Applications/EldenKeyboard.app",
                extras: [keyboardHostedByStatus
                    ? (centerInstalled ? "由 EldenCenter 统一托管" : "由 EldenStatus 统一托管")
                    : (keyboardAgentOn ? "登录自启：开" : "登录自启：关")],
                autostartManagedByHost: keyboardHostedByStatus
            ),
            ToolRecord(
                code: .unlock,
                installed: unlockInstalled,
                running: unlock == .running,
                autostartEnabled: unlock != .disabled && unlock != .unregistered,
                detail: {
                    if !unlockInstalled { return "未安装" }
                    if unlock != .running { return "解锁服务：\(unlock.rawValue)" }
                    if unlockSnap?.authdbEnabled == true {
                        return "已接管系统锁屏" + (faceInstalled ? " · 含离线人脸组件" : "")
                    }
                    return "已安装但尚未接管系统锁屏（当前仍走原生）"
                }(),
                primaryPath: unlockUIHostedByCenter ? centerAppPath : "/Applications/EldenUnlock.app",
                extras: [
                    unlockSnap?.pinEnabled == true ? "PIN：已设" : "PIN：未设",
                    unlockSnap?.patternEnabled == true ? "手势：已设" : "手势：未设",
                    faceInstalled ? (unlockSnap?.faceEnrolled == true ? "人脸：已录入" : "人脸：未录入")
                                  : (unlockSnap?.faceAvailable == false ? "无离线人脸组件" : "人脸：待检测"),
                ],
                needsRepair: unlockInstalled && (!unlockAppInstalled || !unlockPluginInstalled || !adminBundleInstalled || !unlockCtlInstalled || !unlockPamInstalled),
                services: [.unlock: unlock]
            ),
            ToolRecord(
                code: .powerkey,
                installed: powerkeyInstalled,
                running: powerKey == .running,
                autostartEnabled: powerKey != .disabled && powerKey != .unregistered,
                detail: powerkeyInstalled ? "电源键服务：\(powerKey.rawValue)" : "未安装",
                primaryPath: "/usr/local/libexec/elden-powerkey-sleep",
                extras: [],
                services: [.powerKey: powerKey]
            ),
            ToolRecord(
                code: .ota,
                installed: otaInstalled,
                running: false,
                autostartEnabled: bootAgent == .enabled,
                detail: otaReady ? "已安装机内更新工具" : (otaInstalled ? "需补齐更新脚本或运行环境" : "未安装"),
                primaryPath: "/usr/local/bin/elden-ota",
                extras: [bootAgent == .enabled ? "自动回滚保护：开" : "自动回滚保护：未开启"],
                needsRepair: otaInstalled && !otaReady,
                bootAgentMissing: bootAgent == .missing,
                bootAgentDisabled: bootAgent == .disabled
            ),
            ToolRecord(
                code: .haptics,
                installed: hapticsInstalled,
                running: false,
                autostartEnabled: false,
                detail: hapticsInstalled ? "免 sudo 命令行已就绪（按需调用，无常驻）" : "未安装",
                primaryPath: "/usr/local/bin/elden-haptic",
                extras: ["无后台进程"]
            ),
        ]

        for index in tools.indices {
            ComponentCatalog.inspect(&tools[index])
        }

        let (_, sipOut) = runCapture("/usr/bin/csrutil", ["status"], timeoutSec: 1.5)
        let sipLine = sipOut.split(separator: "\n").first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "未知"
        let (rotDeg, rotLocked) = readRotationState()
        let (_, espOut) = runCapture("/usr/sbin/ioreg", ["-rc", "EldenEspDisk", "-d", "1"], timeoutSec: 1.5)
        let espReady = espOut.contains("EldenEspDisk")
        let deviceIdentity: DeviceIdentityStatus
        let identityAutoHealedPendingReboot: Bool
        if espReady {
            let (_, peOut) = runCapture("/usr/sbin/ioreg", ["-rd1", "-c", "IOPlatformExpertDevice"], timeoutSec: 1.5)
            deviceIdentity = DeviceIdentityInspector.evaluate(espLeaseReady: espReady, platformExpertOutput: peOut)
            identityAutoHealedPendingReboot = (deviceIdentity == .missing) && isIdentityAutoHealedThisBoot()
        } else {
            deviceIdentity = .notApplicable
            identityAutoHealedPendingReboot = false
        }
        let appBundleURL = EldenAppBundle.url
        let runningBundlePath = appBundleURL.standardizedFileURL.path
        let ensureOtaPath = resolveEnsureIdentityOtaPath(appBundleURL: appBundleURL)
        let centerInstallIssue = detectCenterInstallIssue(
            hostedByCenter: EldenAppBundle.isHostedByCenter,
            runningBundlePath: runningBundlePath,
            centerInstalled: centerInstalled
        )

        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        let restorePath = fileExists("/Library/Application Support/org.elden.EldenUnlock/restore_authdb.sh")
            ? "/Library/Application Support/org.elden.EldenUnlock/restore_authdb.sh" : nil
        let bundleBlackbox = appBundleURL.appendingPathComponent("Contents/Resources/collect_blackbox_logs.sh").path
        let blackboxPath = Bundle.main.path(forResource: "collect_blackbox_logs", ofType: "sh")
            ?? (fileExists(bundleBlackbox) ? bundleBlackbox : nil)

        let sys = SystemHealthSnapshot(
            macOSVersion: osVer,
            sipSummary: sipLine,
            powerkeyDeferMs: readSysctlInt("machdep.sm8750_policy_sleep_defer"),
            rotationDegrees: rotDeg,
            rotationLocked: rotLocked,
            espLeaseReady: espReady,
            toolkitScriptPath: installer(in: appBundleURL),
            blackboxScriptPath: blackboxPath,
            restoreAuthDbPath: restorePath,
            powerkeyProtocol: readSysctlInt("machdep.sm8750_policy_sleep_protocol"),
            secureTokenStatus: deviceIdentity == .present ? secureTokenStatusThisBoot() : nil,
            deviceIdentity: deviceIdentity,
            identityAutoHealedPendingReboot: identityAutoHealedPendingReboot,
            ensureIdentityOtaPath: ensureOtaPath,
            runningBundlePath: runningBundlePath,
            centerInstallIssue: centerInstallIssue,
            initializeCenter: (centerInstalled || EldenAppBundle.isHostedByCenter)
                && !fileExists("\(receipts)/center.json") && !refreshdInstalled
        )

        var legacyErhaiApps: [String] = []
        if fileExists("/Applications/ErhaiOSK.app") { legacyErhaiApps.append("废弃旧包 ErhaiOSK.app") }
        if fileExists("/Applications/ErhaiStatus.app") { legacyErhaiApps.append("废弃旧包 ErhaiStatus.app") }

        let legacyResidue = LegacyResidueInfo(
            hostedByStatus: keyboardHostedByStatus || padHostedByStatus,
            unifiedCenterInstalled: centerInstalled,
            legacyStatusApp: centerInstalled && fileExists("/Applications/EldenStatus.app"),
            legacyStatusAgent: centerInstalled && legacyStatusAgentOn,
            legacyToolboxApp: centerInstalled && fileExists("/Applications/EldenToolbox.app"),
            legacyUnlockApp: centerInstalled && unlockUIHostedByCenter && fileExists("/Applications/EldenUnlock.app"),
            legacyKeyboardApp: fileExists("/Applications/EldenKeyboard.app"),
            legacyKeyboardAgent: keyboardAgentOn,
            legacyKeyboardRunning: isProcessRunning(exactName: "EldenKeyboard"),
            legacyPadApp: fileExists("/Applications/EldenPad.app") || fileExists(padPath),
            legacyErhaiApps: legacyErhaiApps
        )

        return ToolboxSnapshot(
            scannedAt: Date(),
            tools: tools,
            permissions: permissions,
            unlockStatus: unlockSnap,
            system: sys,
            legacyResidue: legacyResidue
        )
    }

    // MARK: - Actions

    static func openPermission(_ item: PermissionItem, completion: @escaping @MainActor () -> Void = {}) {
        guard item.status != .granted else {
            openTarget(item.target)
            return
        }
        let activeHostApp = fileExists("/Applications/EldenCenter.app")
            ? "/Applications/EldenCenter.app"
            : "/Applications/EldenStatus.app"
        switch item.id {
        case "status_accessibility":
            DispatchQueue.global(qos: .userInitiated).async {
                if fileExists(activeHostApp) {
                    _ = runCapture("/usr/bin/open", ["-n", "-g", "-W", activeHostApp, "--args", "--request-accessibility-only"], timeoutSec: 3.0)
                }
                Task { @MainActor in
                    openTarget(.accessibility)
                    completion()
                }
            }
        case "kb_accessibility":
            DispatchQueue.global(qos: .userInitiated).async {
                let kbApp = "/Applications/EldenKeyboard.app"
                if fileExists(kbApp) {
                    _ = runCapture("/usr/bin/open", ["-n", "-g", "-W", kbApp, "--args", "--request-accessibility-only"], timeoutSec: 3.0)
                }
                Task { @MainActor in
                    openTarget(.accessibility)
                    completion()
                }
            }
        case "pad_post_event":
            DispatchQueue.global(qos: .userInitiated).async {
                let padApp = "/Applications/EldenStatus.app/Contents/PlugIns/EldenPad.app"
                if fileExists(padApp) {
                    _ = runCapture("/usr/bin/open", ["-n", "-g", "-W", padApp, "--args", "--request-accessibility-only"], timeoutSec: 3.0)
                }
                Task { @MainActor in
                    openTarget(.accessibility)
                    completion()
                }
            }
        case "status_input_monitoring":
            DispatchQueue.global(qos: .userInitiated).async {
                if fileExists(activeHostApp) {
                    _ = runCapture("/usr/bin/open", ["-n", "-g", "-W", activeHostApp, "--args", "--request-input-monitoring-only"], timeoutSec: 3.0)
                }
                Task { @MainActor in
                    openTarget(.inputMonitoring)
                    completion()
                }
            }
        case "status_automation":
            DispatchQueue.global(qos: .userInitiated).async {
                let statusApp = activeHostApp
                var result = ""
                if fileExists(statusApp) {
                    let token = "elden-auto-\(UUID().uuidString)"
                    let tmpPath = NSTemporaryDirectory() + "\(token).txt"
                    defer { try? FileManager.default.removeItem(atPath: tmpPath) }
                    _ = runCapture("/usr/bin/open", ["-n", "-g", "-W", statusApp, "--args", "--request-automation-file", tmpPath], timeoutSec: 60.0)
                    let readState: () -> String = {
                        (try? String(contentsOfFile: tmpPath, encoding: .utf8))?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    }
                    result = readState()
                    // On macOS 27, `open -W` may return early before the helper exits.
                    // Wait briefly for the handshake marker ("asking"), then up to 60s for user consent.
                    if result.isEmpty {
                        let startDeadline = Date().addingTimeInterval(2.0)
                        while Date() < startDeadline {
                            usleep(100_000)
                            result = readState()
                            if !result.isEmpty { break }
                        }
                    }
                    if result == "asking" {
                        let promptDeadline = Date().addingTimeInterval(60.0)
                        while Date() < promptDeadline {
                            usleep(200_000)
                            result = readState()
                            if result != "asking" { break }
                            let (rc, _) = runCapture("/usr/bin/pgrep", ["-f", token], timeoutSec: 1.0)
                            if rc != 0 {
                                result = readState()
                                break
                            }
                        }
                    }
                }
                let granted = (result == "granted")
                Task { @MainActor in
                    if !granted {
                        openTarget(.automation)
                    }
                    completion()
                }
            }
        default:
            openTarget(item.target)
            Task { @MainActor in completion() }
        }
    }

    static func evaluateCenterInstallIssue(
        hostedByCenter: Bool,
        runningBundlePath: String,
        centerInstalled: Bool,
        centerBinaryUid: uid_t?,
        centerBinaryMode: mode_t?,
        centerReceiptExists: Bool = true,
        refreshdExists: Bool = true
    ) -> CenterInstallIssue? {
        if hostedByCenter && runningBundlePath != "/Applications/EldenCenter.app" {
            return .runningOutsideApplications(path: runningBundlePath)
        }
        if centerInstalled {
            guard let uid = centerBinaryUid, let mode = centerBinaryMode,
                  uid == 0, (mode & 0o022) == 0 else {
                return .manuallyDraggedNotRootOwned
            }
            if !centerReceiptExists && !refreshdExists {
                return .factoryPreinstalledUninitialized
            }
        }
        return nil
    }

    private static func detectCenterInstallIssue(
        hostedByCenter: Bool,
        runningBundlePath: String,
        centerInstalled: Bool
    ) -> CenterInstallIssue? {
        var uid: uid_t?
        var mode: mode_t?
        if centerInstalled {
            let candidates = [
                "/Applications/EldenCenter.app/Contents/Helpers/EldenUnlock",
                "/Applications/EldenCenter.app/Contents/MacOS/EldenCenter",
            ]
            for path in candidates where isExecutable(path) {
                var st = stat()
                if lstat(path, &st) == 0 {
                    uid = st.st_uid
                    mode = st.st_mode
                    break
                }
            }
        }
        let centerReceiptExists = fileExists("/Library/Application Support/org.elden.Toolbox/Receipts/center.json")
        let refreshdExists = isExecutable("/usr/local/bin/elden-refreshd")
        return evaluateCenterInstallIssue(
            hostedByCenter: hostedByCenter,
            runningBundlePath: runningBundlePath,
            centerInstalled: centerInstalled,
            centerBinaryUid: uid,
            centerBinaryMode: mode,
            centerReceiptExists: centerReceiptExists,
            refreshdExists: refreshdExists
        )
    }

    static func openTarget(_ target: SettingsTarget) {
        switch target {
        case .unlockApp:
            if isExecutable("/Applications/EldenCenter.app/Contents/Helpers/EldenUnlock") {
                if !isExecutableRunning(fullPath: "/Applications/EldenCenter.app/Contents/MacOS/EldenCenter") && !EldenAppBundle.isHostedByCenter {
                    let centerURL = URL(fileURLWithPath: "/Applications/EldenCenter.app")
                    NSWorkspace.shared.openApplication(at: centerURL, configuration: NSWorkspace.OpenConfiguration())
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        DistributedNotificationCenter.default().postNotificationName(
                            Notification.Name("org.elden.EldenCenter.openUnlockUI"),
                            object: nil,
                            userInfo: nil,
                            deliverImmediately: true
                        )
                    }
                } else {
                    DistributedNotificationCenter.default().postNotificationName(
                        Notification.Name("org.elden.EldenCenter.openUnlockUI"),
                        object: nil,
                        userInfo: nil,
                        deliverImmediately: true
                    )
                }
                return
            }
            let url = URL(fileURLWithPath: "/Applications/EldenUnlock.app")
            if FileManager.default.fileExists(atPath: url.path) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }
        case .keyboardRequestAccessibility:
            let kbApp = "/Applications/EldenKeyboard.app"
            if fileExists(kbApp) {
                // Launch via LaunchServices so TCC attributes the prompt to EldenKeyboard, not EldenToolbox.
                _ = runCapture("/usr/bin/open", ["-n", "-g", "-W", kbApp, "--args", "--request-accessibility-only"], timeoutSec: 3.0)
            }
            if let str = target.systemSettingsURLString, let url = URL(string: str) {
                NSWorkspace.shared.open(url)
            }
        default:
            if let str = target.systemSettingsURLString, let url = URL(string: str) {
                NSWorkspace.shared.open(url)
            }
        }
    }

    static func openKeyboard() {
        let workerPaths = [
            "/Applications/EldenCenter.app/Contents/Helpers/elden-kbd-worker",
            EldenAppBundle.url.appendingPathComponent("Contents/Helpers/elden-kbd-worker").path,
            "/Applications/EldenStatus.app/Contents/Helpers/elden-kbd-worker",
        ]
        if workerPaths.contains(where: isExecutable) {
            DistributedNotificationCenter.default().postNotificationName(
                NSNotification.Name("org.elden.EldenKeyboard.toggle"),
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            return
        }
        launchApp("/Applications/EldenKeyboard.app")
    }

    static func openStatusCenter() {
        let centerInstalled = isExecutable("/Applications/EldenCenter.app/Contents/MacOS/EldenCenter")
        if centerInstalled || EldenAppBundle.isHostedByCenter {
            if EldenAppBundle.isHostedByCenter || isExecutableRunning(fullPath: "/Applications/EldenCenter.app/Contents/MacOS/EldenCenter") {
                DistributedNotificationCenter.default().postNotificationName(
                    NSNotification.Name("org.elden.EldenStatus.toggle"),
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
            } else {
                launchApp("/Applications/EldenCenter.app")
            }
            return
        }
        if isProcessRunning(exactName: "EldenStatus") {
            DistributedNotificationCenter.default().postNotificationName(
                NSNotification.Name("org.elden.EldenStatus.toggle"),
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        } else {
            launchApp("/Applications/EldenStatus.app")
        }
    }

    static func openTool(_ code: ToolCode) {
        switch code {
        case .status:
            openStatusCenter()
        case .keyboard:
            openKeyboard()
        case .unlock:
            openTarget(.unlockApp)
        default:
            if let app = code.appPath {
                launchApp(app)
            }
        }
    }

    static func revealInFinder(_ path: String) {
        guard fileExists(path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    static func launchApp(_ path: String) {
        guard fileExists(path) else { return }
        if path == "/Applications/EldenKeyboard.app",
           !NSRunningApplication.runningApplications(withBundleIdentifier: "org.elden.EldenKeyboard").isEmpty {
            DistributedNotificationCenter.default().post(
                name: Notification.Name("org.elden.EldenKeyboard.toggle"), object: nil)
            return
        }
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: NSWorkspace.OpenConfiguration())
    }

    struct UserAutostartSpec: Equatable, Sendable {
        let label: String
        let execPath: String
        let extraArgs: [String]
        let displayName: String
    }

    static func resolveUserAutostartSpec(
        tool: ToolCode,
        centerInstalled: Bool,
        keyboardHosted: Bool
    ) -> UserAutostartSpec? {
        switch tool {
        case .status:
            if centerInstalled {
                return UserAutostartSpec(
                    label: "org.elden.EldenCenter",
                    execPath: "/Applications/EldenCenter.app/Contents/MacOS/EldenCenter",
                    extraArgs: ["--background"],
                    displayName: "EldenCenter"
                )
            }
            return UserAutostartSpec(
                label: "org.elden.EldenStatus",
                execPath: "/Applications/EldenStatus.app/Contents/MacOS/EldenStatus",
                extraArgs: [],
                displayName: "EldenStatus 状态中心"
            )
        case .keyboard:
            guard !keyboardHosted else { return nil }
            return UserAutostartSpec(
                label: "org.elden.EldenKeyboard",
                execPath: "/Applications/EldenKeyboard.app/Contents/MacOS/EldenKeyboard",
                extraArgs: [],
                displayName: "EldenKeyboard 悬浮键盘"
            )
        default:
            return nil
        }
    }

    static func autostartOnCommand(script: String, service: SystemDaemon?) -> String {
        let quoted = script.replacingOccurrences(of: "'", with: "'\\''")
        return "/bin/bash '\(quoted)' --yes --autostart-on \(service?.installerItem ?? "ota")"
    }

    static func enableSystemDaemon(service: SystemDaemon?, scriptPath: String) -> (Bool, String) {
        if (service == .refresh || service == .npu) && !ComponentPackage.supportsRepair(scriptPath) {
            return (false, ComponentPackage.legacyInstallerMessage)
        }
        let cmd = autostartOnCommand(script: scriptPath, service: service)
        let (ok, message) = runAdminScript(shellCommand: cmd)
        guard ok else { return (false, message) }
        guard let service else {
            let overrides = runCapture("/bin/launchctl", ["print-disabled", "gui/\(getuid())"]).1
            let enabled = bootAgentState(overrides: overrides) == .enabled
            return (enabled, enabled ? "已开启启动健康检查。" : "启动健康检查尚未启用。")
        }
        let overrides = runCapture("/bin/launchctl", ["print-disabled", "system"]).1
        var state = daemonHealth(service, overrides: overrides)
        if service == .unlock && state == .running && queryUnlockDaemonStatus()?.ok != true { state = .noReply }
        guard state == .running else {
            return (false, "\(service.displayName)服务\(state.rawValue)，请在「登录项与扩展」允许后台运行后重试。")
        }
        return (true, "已开启\(service.displayName)后台服务。")
    }

    static func setUserAutostart(tool: ToolCode, enable: Bool) -> (Bool, String) {
        let centerInstalled = isExecutable("/Applications/EldenCenter.app/Contents/MacOS/EldenCenter")
        let keyboardHosted = isExecutable("/Applications/EldenCenter.app/Contents/Helpers/elden-kbd-worker")
            || isExecutable("/Applications/EldenStatus.app/Contents/Helpers/elden-kbd-worker")
        if tool == .keyboard && keyboardHosted {
            return (false, "悬浮键盘已由宿主统一托管，请在状态中心控制登录自启。")
        }
        guard let spec = resolveUserAutostartSpec(
            tool: tool,
            centerInstalled: centerInstalled,
            keyboardHosted: keyboardHosted
        ) else {
            return (false, "该组件不支持用户级自启切换。")
        }
        if enable && !isExecutable(spec.execPath) {
            return (false, "未找到已安装的 \(spec.displayName)。")
        }
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(spec.label).plist")
        let preserveLiveProcess = (spec.label == "org.elden.EldenCenter" && EldenAppBundle.isHostedByCenter)
        do {
            try updateUserAgent(
                label: spec.label,
                execPath: spec.execPath,
                extraArgs: spec.extraArgs,
                plist: plist,
                enable: enable,
                preserveLiveProcess: preserveLiveProcess
            ) {
                runCapture("/bin/launchctl", $0, timeoutSec: 3)
            }
            return (true, "已为 \(spec.displayName) \(enable ? "开启" : "关闭")登录自启。")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    static func updateUserAgent(
        label: String, execPath: String, extraArgs: [String] = [], plist: URL, enable: Bool,
        preserveLiveProcess: Bool = false,
        launchctl: ([String]) -> (Int32, String)
    ) throws {
        let domain = "gui/\(getuid())"
        let service = "\(domain)/\(label)"
        let fm = FileManager.default
        let previous = fm.fileExists(atPath: plist.path) ? try Data(contentsOf: plist) : nil

        @discardableResult
        func run(_ args: [String]) throws -> String {
            let (rc, output) = launchctl(args)
            if rc == 0 { return output }
            let message = output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(domain: "launchctl", code: Int(rc), userInfo: [
                NSLocalizedDescriptionKey: "launchctl \(args[0]) 失败（\(rc)） \(message)"
            ])
        }

        let loaded: Bool
        do {
            try run(["print", service])
            loaded = true
        } catch let error as NSError where error.code == 113 {
            // launchctl print returns 113 when this service is not loaded.
            loaded = false
        }
        let overrides = try run(["print-disabled", domain])
        let wasDisabled = overrides.contains("\"\(label)\" => disabled") ||
            overrides.contains("\"\(label)\" => true")
        var changedOverride = false
        var changedFile = false
        do {
            if enable {
                let spec: [String: Any] = [
                    "Label": label, "ProgramArguments": [execPath] + extraArgs,
                    "RunAtLoad": true, "KeepAlive": false, "LimitLoadToSessionType": "Aqua",
                ]
                let data = try PropertyListSerialization.data(fromPropertyList: spec, format: .xml, options: 0)
                try fm.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: plist, options: .atomic)
                changedFile = true
                try run(["enable", service])
                changedOverride = wasDisabled
                if !preserveLiveProcess {
                    try run(loaded ? ["kickstart", "-k", service] : ["bootstrap", domain, plist.path])
                }
            } else {
                try run(["disable", service])
                changedOverride = !wasDisabled
                if previous != nil {
                    try fm.removeItem(at: plist)
                    changedFile = true
                }
                if loaded && !preserveLiveProcess { try run(["bootout", service]) }
            }
        } catch let cause {
            var errors = [cause.localizedDescription]
            if changedFile {
                do {
                    if let previous {
                        try previous.write(to: plist, options: .atomic)
                    } else {
                        try fm.removeItem(at: plist)
                    }
                } catch {
                    errors.append("恢复自启文件失败 \(error.localizedDescription)")
                }
            }
            if changedOverride {
                do {
                    try run([wasDisabled ? "disable" : "enable", service])
                } catch {
                    errors.append("恢复自启状态失败 \(error.localizedDescription)")
                }
            }
            throw NSError(domain: "EldenToolbox", code: 1, userInfo: [
                NSLocalizedDescriptionKey: errors.joined(separator: "\n")
            ])
        }
    }

    static func setDisplayRotation(_ deg: Int) -> (Bool, String) {
        let bin = "/opt/erhai/libexec/sm8750-rotated"
        guard isExecutable(bin) else { return (false, "未找到屏幕旋转控制工具（仅实机支持）。") }
        let (rc, out) = runCapture(bin, ["--set", String(deg)], timeoutSec: 3.0)
        return rc == 0 ? (true, "已切换内屏方向至 \(deg)°。") : (false, out.isEmpty ? "旋转切换失败。" : out)
    }

    static func setRotationLocked(_ locked: Bool) -> (Bool, String) {
        let (rc, _) = runCapture("/usr/bin/defaults", ["write", "org.erhai.sm8750-rotated", "Locked", "-bool", locked ? "true" : "false"], timeoutSec: 2.0)
        _ = runCapture("/usr/bin/notifyutil", ["-p", "org.erhai.sm8750-rotated.prefs"], timeoutSec: 2.0)
        return rc == 0 ? (true, locked ? "已锁定当前屏幕方向。" : "已恢复自动旋转。") : (false, "写入旋转锁定配置失败。")
    }

    /// Cleans up redundant standalone legacy apps & LaunchAgents once EldenStatus hosts workers.
    /// Crucial macOS order: reset legacy TCC entries BEFORE deleting .app bundles to avoid OSStatus -10814 orphans.
    static func cleanupLegacyStandaloneApps() -> LegacyCleanupResult {
        let home = NSHomeDirectory()
        let uid = getuid()
        let fm = FileManager.default
        var cleaned: [String] = []
        var manualTcc: [String] = []

        let centerInstalled = isExecutable("/Applications/EldenCenter.app/Contents/MacOS/EldenCenter")
        let unlockHosted = isExecutable("/Applications/EldenCenter.app/Contents/Helpers/EldenUnlock")

        let legacyKbApp = "/Applications/EldenKeyboard.app"
        let legacyPadApp = "/Applications/EldenPad.app"
        let legacyNestedPad = "/Applications/EldenStatus.app/Contents/PlugIns/EldenPad.app"
        let legacyStatusApp = "/Applications/EldenStatus.app"
        let legacyToolboxApp = "/Applications/EldenToolbox.app"
        let legacyUnlockApp = "/Applications/EldenUnlock.app"
        let legacyErhaiOsk = "/Applications/ErhaiOSK.app"
        let legacyErhaiStatus = "/Applications/ErhaiStatus.app"
        let userKbPlist = "\(home)/Library/LaunchAgents/org.elden.EldenKeyboard.plist"
        let sysKbPlist = "/Library/LaunchAgents/org.elden.EldenKeyboard.plist"

        func tryResetAll(bundleId: String, label: String) {
            let (rc, _) = runCapture("/usr/bin/tccutil", ["reset", "All", bundleId], timeoutSec: 5.0)
            if rc == 0 {
                cleaned.append("\(label) 旧权限")
            } else {
                manualTcc.append(label)
            }
        }

        // 1. Reset TCC BEFORE removing bundles so LaunchServices can still resolve their bundle IDs.
        if fileExists(legacyKbApp) || fileExists(userKbPlist) || fileExists(sysKbPlist) || isProcessRunning(exactName: "EldenKeyboard") {
            tryResetAll(bundleId: "org.elden.EldenKeyboard", label: "EldenKeyboard")
        }
        if fileExists(legacyPadApp) || fileExists(legacyNestedPad) {
            tryResetAll(bundleId: "org.elden.EldenPad", label: "EldenPad")
        }
        if fileExists(legacyErhaiOsk) {
            tryResetAll(bundleId: "org.erhai.osk", label: "ErhaiOSK")
        }
        if fileExists(legacyErhaiStatus) {
            tryResetAll(bundleId: "org.erhai.status", label: "ErhaiStatus")
        }
        if centerInstalled {
            if fileExists(legacyStatusApp) { tryResetAll(bundleId: "org.elden.EldenStatus", label: "EldenStatus") }
            if fileExists(legacyToolboxApp) { tryResetAll(bundleId: "org.elden.EldenToolbox", label: "EldenToolbox") }
            if unlockHosted && fileExists(legacyUnlockApp) { tryResetAll(bundleId: "org.elden.EldenUnlock", label: "EldenUnlock") }
        }

        // 2. Disable legacy LaunchAgents cleanly (Pitfall #59 BTM-safe: bootout + disable without unlinking plist)
        //    and stop standalone legacy processes while preserving user keyboard preferences.
        var agentsToDisable = ["org.elden.EldenKeyboard", "org.erhai.osk", "org.erhai.status"]
        if centerInstalled { agentsToDisable.append("org.elden.EldenStatus") }
        for label in agentsToDisable {
            _ = runCapture("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"], timeoutSec: 5.0)
            let (disRc, _) = runCapture("/bin/launchctl", ["disable", "gui/\(uid)/\(label)"], timeoutSec: 5.0)
            if disRc == 0 && fileExists("\(home)/Library/LaunchAgents/\(label).plist") {
                cleaned.append("\(label) 旧自启（已禁用）")
            }
        }
        _ = runCapture("/usr/bin/pkill", ["-x", "EldenKeyboard"], timeoutSec: 3.0)
        _ = runCapture("/usr/bin/pkill", ["-x", "EldenPad"], timeoutSec: 3.0)
        if centerInstalled {
            _ = runCapture("/usr/bin/pkill", ["-x", "EldenStatus"], timeoutSec: 3.0)
        }

        // 3. Remove redundant .app bundles (preserve ~/Library/Preferences/org.elden.EldenKeyboard.plist).
        var removalCandidates = [legacyKbApp, legacyPadApp, legacyNestedPad, legacyErhaiOsk, legacyErhaiStatus]
        if centerInstalled {
            removalCandidates.append(contentsOf: [legacyStatusApp, legacyToolboxApp])
            if unlockHosted { removalCandidates.append(legacyUnlockApp) }
        }
        var rootRemovals: [String] = []
        for path in removalCandidates where fileExists(path) {
            if (try? fm.removeItem(atPath: path)) != nil {
                cleaned.append(URL(fileURLWithPath: path).lastPathComponent)
            } else {
                rootRemovals.append(path)
            }
        }
        if !rootRemovals.isEmpty {
            let quoted = rootRemovals.map { "'\($0)'" }.joined(separator: " ")
            let (admOk, admOut) = runAdminScript(shellCommand: "rm -rf \(quoted)")
            if admOk {
                for p in rootRemovals { cleaned.append(URL(fileURLWithPath: p).lastPathComponent) }
            } else {
                return LegacyCleanupResult(
                    ok: false,
                    cleanedItems: cleaned,
                    manualTccRemovals: manualTcc,
                    message: "移除旧组件需要管理员权限：\(admOut)"
                )
            }
        }

        // 4. Ensure unified single-permission host & managed keyboard worker are active
        //    WITHOUT force-killing an already-running EldenCenter (which is elden-center-ui's parent).
        let hostAgent = centerInstalled ? "org.elden.EldenCenter" : "org.elden.EldenStatus"
        let hostRunning = centerInstalled
            ? isExecutableRunning(fullPath: "/Applications/EldenCenter.app/Contents/MacOS/EldenCenter")
            : isProcessRunning(exactName: "EldenStatus")
        if hostRunning {
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name("org.elden.EldenKeyboard.requestRestart"),
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        } else {
            _ = runCapture("/bin/launchctl", ["kickstart", "gui/\(uid)/\(hostAgent)"], timeoutSec: 5.0)
        }

        let summary = cleaned.isEmpty ? "未发现需要移除的旧组件文件。" : "已清理：\(cleaned.joined(separator: "、"))（已保留个人键盘设置）。"
        if !manualTcc.isEmpty {
            return LegacyCleanupResult(
                ok: true,
                cleanedItems: cleaned,
                manualTccRemovals: manualTcc,
                message: "\(summary) 以下旧权限记录需按引导手动点「-」移除：\(manualTcc.joined(separator: "、"))。"
            )
        }
        return LegacyCleanupResult(ok: true, cleanedItems: cleaned, manualTccRemovals: [], message: summary)
    }

    static func resetTccPermission(service: String, bundleId: String) -> (Bool, String) {
        let allowedServices: Set<String> = ["Accessibility", "ListenEvent", "AppleEvents", "Camera", "PostEvent"]
        guard allowedServices.contains(service),
              bundleId.hasPrefix("org.elden."),
              bundleId.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else {
            return (false, "不支持重置该权限项。")
        }
        let (rc, out) = runCapture("/usr/bin/tccutil", ["reset", service, bundleId], timeoutSec: 5.0)
        if rc == 0 {
            return (true, "已清掉 \(bundleId) 的旧 \(service) 授权记录；请前往系统设置重新开启开关（如列表未出现可点「在访达中显示」拖入）。")
        }
        // System-level TCC services may require administrator privileges on some macOS builds.
        let (admOk, admOut) = runAdminScript(shellCommand: "/usr/bin/tccutil reset \(service) \(bundleId)")
        if admOk {
            return (true, "已清掉 \(bundleId) 的旧 \(service) 授权记录；请前往系统设置重新开启开关。")
        }
        let detail = admOut.isEmpty ? out.trimmingCharacters(in: .whitespacesAndNewlines) : admOut
        return (false, detail.isEmpty ? "重置旧授权记录失败。" : detail)
    }

    private static func currentBootMarker(_ markerPath: String) -> [String: Any]? {
        guard let raw = try? Data(contentsOf: URL(fileURLWithPath: markerPath)),
              let obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
              let markerBoot = obj["boot_session_uuid"] as? String, !markerBoot.isEmpty else {
            return nil
        }
        var size: Int = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buf, &size, nil, 0) == 0 else { return nil }
        let curBoot = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
        return curBoot == markerBoot ? obj : nil
    }

    static func isIdentityAutoHealedThisBoot(markerPath: String = "/Users/Shared/elden-identity-autohealed.json") -> Bool {
        currentBootMarker(markerPath)?["pending_reboot"] as? Bool == true
    }

    static func secureTokenStatusThisBoot(markerPath: String = "/Users/Shared/elden-secure-token-healed.json") -> String? {
        switch currentBootMarker(markerPath)?["status"] as? String {
        case "cleaning": return "正在修复"
        case "pending_login": return "等待重新登录后复核"
        case "healthy": return "已通过卷所有者核验"
        case "failed": return "检查失败，请查看排障指南第 7.4 节"
        default: return nil
        }
    }

    static func resolveEnsureIdentityOtaPath(appBundleURL: URL = EldenAppBundle.url) -> String? {
        let candidates = [
            "/usr/local/bin/elden-ota",
            appBundleURL.appendingPathComponent(ComponentPackage.resources + "/EldenOta/elden-ota").path,
        ]
        for path in candidates where isExecutable(path) {
            let (_, helpOut) = runCapture(path, ["--help"], timeoutSec: 2.0)
            if helpOut.contains("ensure-identity") {
                return path
            }
        }
        return nil
    }

    static func ensureDeviceIdentity(otaPath: String) -> (Bool, String) {
        guard isExecutable(otaPath), !otaPath.contains("'") else {
            return (false, "找不到支持 ensure-identity 的 elden-ota 工具，请先在「组件与自启」页更新工具箱组件。")
        }
        return runAdminScript(shellCommand: "'\(otaPath)' ensure-identity")
    }

    static func runAdminScript(shellCommand: String) -> (Bool, String) {
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        let (rc, out) = runCapture("/usr/bin/osascript", ["-e", script], timeoutSec: 90.0)
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if rc == 0 { return (true, trimmed.isEmpty ? "执行成功。" : trimmed) }
        if trimmed.contains("User canceled") || trimmed.contains("-128") {
            return (false, "已取消管理员授权。")
        }
        return (false, trimmed.isEmpty ? "命令执行失败（退出码 \(rc)）。" : trimmed)
    }
}
