// SPDX-License-Identifier: BSD-2-Clause-Patent
// Native macOS AppKit + WKWebView shell for Lenovo Legion Y700 Gen 4 (TB322FC / elden) Wizard.
import AppKit
import Foundation
import WebKit

final class WizardAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    private var window: NSWindow!
    private var webView: WKWebView!
    private var backendProcess: Process?
    private var backendURL: URL?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        setupMainMenu()
        setupWindow()
        launchBackendAndLoad()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopBackend()
    }

    // MARK: - Native macOS Menu Bar (enables Cmd+C/V/X/A/Q/W/R)
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 Y700 四代安装向导", action: #selector(showAboutPanel), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "隐藏 Y700 四代安装向导", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "全部显示", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "退出 Y700 四代安装向导", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // Edit menu (critical for Cmd+C / Cmd+V inside WKWebView inputs)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // View menu
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "显示")
        viewMenu.addItem(withTitle: "重新载入界面", action: #selector(reloadWebView), keyEquivalent: "r")
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        // Window menu
        let winItem = NSMenuItem()
        let winMenu = NSMenu(title: "窗口")
        winMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        winMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        winItem.submenu = winMenu
        mainMenu.addItem(winItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = winMenu
    }

    @objc private func showAboutPanel() {
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Y700 四代安装向导",
            .applicationVersion: "1.0.5",
            .credits: NSAttributedString(
                string: "联想拯救者 Y700 四代（TB322FC / elden）原生 macOS 与多系统图形安装向导\n开源协议：BSD-2-Clause-Patent",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]
            ),
        ])
    }

    @objc private func reloadWebView() {
        if let u = backendURL {
            webView.load(URLRequest(url: u))
        }
    }

    // MARK: - Native Window + Vibrancy + WKWebView
    private func setupWindow() {
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 740),
            styleMask: style,
            backing: .buffered,
            defer: false
        )
        window.title = "Y700 四代安装向导"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.minSize = NSSize(width: 880, height: 600)
        window.delegate = self
        window.center()

        // Backing vibrancy view so translucent macOS sidebar blends with desktop wallpaper
        let backdrop = NSVisualEffectView(frame: window.contentView!.bounds)
        backdrop.autoresizingMask = [.width, .height]
        backdrop.material = .sidebar
        backdrop.blendingMode = .behindWindow
        backdrop.state = .followsWindowActiveState

        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "eldenNative")
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")

        webView = WKWebView(frame: backdrop.bounds, configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")

        let loadingHTML = """
        <!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="color-scheme" content="light dark">
        <style>
          body { margin:0; height:100vh; display:grid; place-items:center; font-family:-apple-system,"PingFang SC",sans-serif;
                 background:transparent; color: CanvasText; }
          .box { text-align:center; opacity:.82; font-size:13.5px; }
        </style></head>
        <body><div class="box">正在启动 Y700 四代安装向导…</div></body></html>
        """
        webView.loadHTMLString(loadingHTML, baseURL: nil)

        backdrop.addSubview(webView)
        window.contentView = backdrop
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: - Locate Repo & Spawn Localhost Backend
    private func locateRepoRoot() -> URL? {
        let fm = FileManager.default
        if let envRoot = ProcessInfo.processInfo.environment["ELDEN_REPO_ROOT"], !envRoot.isEmpty {
            let u = URL(fileURLWithPath: envRoot)
            if fm.fileExists(atPath: u.appendingPathComponent("elden_gui.py").path) {
                return u
            }
        }
        if let resURL = Bundle.main.resourceURL {
            let bundledRepo = resURL.appendingPathComponent("elden-repo")
            if fm.fileExists(atPath: bundledRepo.appendingPathComponent("elden_gui.py").path) {
                return bundledRepo
            }
        }
        var cur = Bundle.main.bundleURL.deletingLastPathComponent()
        for _ in 0..<8 {
            if fm.fileExists(atPath: cur.appendingPathComponent("elden_gui.py").path) {
                return cur
            }
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path { break }
            cur = parent
        }
        if let plistRoot = Bundle.main.object(forInfoDictionaryKey: "EldenRepoRoot") as? String, !plistRoot.isEmpty {
            let u = URL(fileURLWithPath: plistRoot)
            if fm.fileExists(atPath: u.appendingPathComponent("elden_gui.py").path) {
                return u
            }
        }
        return nil
    }

    private func pythonSupportsTomllib(_ path: String, isBundled: Bool) -> Bool {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: path) else { return false }
        // Avoid triggering the macOS Xcode CLT install popup when /usr/bin/python3 is an uninstalled stub
        if path == "/usr/bin/python3" &&
           !fm.isExecutableFile(atPath: "/Library/Developer/CommandLineTools/usr/bin/python3") {
            return false
        }
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: path)
        probe.arguments = ["-c", "import tomllib"]
        if isBundled {
            var penv = ProcessInfo.processInfo.environment
            penv["PYTHONNOUSERSITE"] = "1"
            probe.environment = penv
        }
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        do {
            try probe.run()
            probe.waitUntilExit()
            return probe.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func findPython3(envPath: String) -> (path: String, isBundled: Bool)? {
        let fm = FileManager.default
        var candidates: [(String, Bool)] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append((resURL.appendingPathComponent("python/bin/python3").path, true))
        }
        let homeDir = fm.homeDirectoryForCurrentUser.path
        candidates.append(("/opt/elden/python/bin/python3", false))
        candidates.append((homeDir + "/Library/Application Support/Elden/runtime/python/bin/python3", false))

        for dir in ["/opt/homebrew/bin", "/usr/local/bin"] {
            for bin in ["python3.14", "python3.13", "python3.12", "python3.11", "python3"] {
                candidates.append(("\(dir)/\(bin)", false))
            }
        }
        for ver in ["3.14", "3.13", "3.12", "3.11"] {
            candidates.append(("/Library/Frameworks/Python.framework/Versions/\(ver)/bin/python3", false))
        }
        for dir in envPath.split(separator: ":") {
            let d = String(dir)
            if d.isEmpty { continue }
            for bin in ["python3.14", "python3.13", "python3.12", "python3.11", "python3"] {
                candidates.append(("\(d)/\(bin)", false))
            }
        }

        var seen = Set<String>()
        for (raw, isBundled) in candidates {
            guard fm.isExecutableFile(atPath: raw) else { continue }
            let resolved = URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
            if seen.contains(resolved) { continue }
            seen.insert(resolved)
            if pythonSupportsTomllib(raw, isBundled: isBundled) {
                return (raw, isBundled)
            }
        }
        return nil
    }

    private func launchBackendAndLoad() {
        guard let repoRoot = locateRepoRoot() else {
            showFatalAlert(
                title: "找不到向导脚本 elden_gui.py",
                detail: "请确保 EldenWizard.app 位于 legion-y700-gen4-macos 仓库目录内，或重新运行 tools/EldenWizard/build_elden_wizard.sh。"
            )
            return
        }

        let proc = Process()
        var env = ProcessInfo.processInfo.environment
        var pathParts: [String] = []
        if let resBin = Bundle.main.resourceURL?.appendingPathComponent("bin").path {
            pathParts.append(resBin)
        }
        pathParts.append("/opt/homebrew/bin:/opt/homebrew/sbin:/opt/homebrew/opt/e2fsprogs/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        if let existing = env["PATH"], !existing.isEmpty {
            pathParts.append(existing)
        }
        let mergedPath = pathParts.joined(separator: ":")

        guard let (py, isBundled) = findPython3(envPath: mergedPath) else {
            showFatalAlert(
                title: "未找到 Python 3.11+ 运行环境",
                detail: "Y700 四代安装向导需要 Python 3.11 或更高版本（内置 tomllib 标准库），当前 Mac 仅检测到旧版系统 Python（3.9）。\n\n推荐以下任一方式解决：\n1. 从 GitHub Releases 重新下载最新版 EldenWizard-macOS-arm64.zip（已内置独立 Python 3.14，开箱即用）\n2. 在终端执行：brew install python\n3. 或在仓库目录执行：python3 scripts/elden_runtime.py ensure"
            )
            return
        }

        let pyBinDir = URL(fileURLWithPath: py).deletingLastPathComponent().path
        env["PATH"] = "\(pyBinDir):\(mergedPath)"
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        if isBundled {
            env["PYTHONNOUSERSITE"] = "1"
        }

        proc.executableURL = URL(fileURLWithPath: py)
        proc.arguments = [
            repoRoot.appendingPathComponent("elden_gui.py").path,
            "--no-browser",
            "--port", "0",
            "--ready-line",
        ]
        proc.currentDirectoryURL = repoRoot
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            showFatalAlert(title: "无法启动本地向导服务", detail: error.localizedDescription)
            return
        }
        backendProcess = proc

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let handle = outPipe.fileHandleForReading
            var buf = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buf.append(chunk)
                if let str = String(data: buf, encoding: .utf8),
                   let nl = str.firstIndex(of: "\n") {
                    let line = String(str[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if line.hasPrefix("ELDEN_GUI_READY ") {
                        let urlStr = String(line.dropFirst("ELDEN_GUI_READY ".count)).trimmingCharacters(in: .whitespaces)
                        if let u = URL(string: urlStr) {
                            DispatchQueue.main.async {
                                self?.backendURL = u
                                self?.webView.load(URLRequest(url: u))
                            }
                            return
                        }
                    }
                    break
                }
            }
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errMsg = String(data: errData, encoding: .utf8) ?? "后台服务未能返回就绪地址。"
            DispatchQueue.main.async {
                self?.showFatalAlert(title: "向导后台启动失败", detail: errMsg)
            }
        }
    }

    private func stopBackend() {
        guard let proc = backendProcess, proc.isRunning else { return }
        proc.terminate()
        let deadline = Date().addingTimeInterval(1.5)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
        }
        backendProcess = nil
    }

    private func showFatalAlert(title: String, detail: String) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "关闭")
        alert.beginSheetModal(for: window) { _ in
            NSApp.terminate(nil)
        }
    }

    // MARK: - JS <-> Native Bridge (NSOpenPanel Sheet, Finder, Window Drag)
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }

        switch type {
        case "startDrag":
            if let ev = NSApp.currentEvent {
                window.performDrag(with: ev)
            }
        case "zoomWindow":
            window.performZoom(nil)
        case "openFolder":
            if let path = body["path"] as? String, !path.isEmpty {
                let u = URL(fileURLWithPath: path)
                NSWorkspace.shared.open(u)
            }
        case "pickPath":
            let reqId = (body["reqId"] as? String) ?? ""
            let kind = (body["kind"] as? String) ?? "file"
            presentNativeOpenPanel(reqId: reqId, isDir: kind == "dir")
        default:
            break
        }
    }

    private func presentNativeOpenPanel(reqId: String, isDir: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !isDir
        panel.canChooseDirectories = isDir
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = false
        panel.prompt = "选取"
        panel.message = isDir ? "请选择文件夹" : "请选择文件"

        panel.beginSheetModal(for: window) { [weak self] resp in
            let chosen = (resp == .OK) ? (panel.url?.path ?? "") : ""
            let payload: [String: Any] = ["path": chosen, "cancelled": resp != .OK]
            guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                  let jsonStr = String(data: jsonData, encoding: .utf8),
                  let reqData = try? JSONSerialization.data(withJSONObject: [reqId]),
                  let reqArr = String(data: reqData, encoding: .utf8) else { return }
            let js = "window.__eldenNativeCallback && window.__eldenNativeCallback((\(reqArr))[0], \(jsonStr));"
            self?.webView.evaluateJavaScript(js, completionHandler: nil)
        }
    }
}

let app = NSApplication.shared
let delegate = WizardAppDelegate()
app.delegate = delegate
app.run()
