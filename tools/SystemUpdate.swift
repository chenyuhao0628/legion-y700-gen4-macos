// SPDX-License-Identifier: BSD-2-Clause-Patent
import AppKit
import Foundation
import SwiftUI

struct SystemRelease: Decodable, Sendable {
    let releaseTag: String
    let isPrerelease: Bool?
    let mirrorMode: String?
    let activeMirrorLabel: String?
    let sumsSha256: String
    let installedSumsSha256: String?
    let pendingRestart: Bool
    let updateAvailable: Bool
    let updateBlocker: String?
    let otaRevision: String?
    let menuRepairAvailable: Bool?

    func initialSource(for requested: UpdateSource) -> UpdateSource {
        guard requested != .configured else { return .configured }
        return mirrorMode.flatMap(UpdateSource.init(rawValue:)) ?? requested
    }

    func blocker(expectedUpdater: String?) -> String? {
        if pendingRestart { return nil }
        if let updateBlocker { return updateBlocker }
        if let expectedUpdater, expectedUpdater != otaRevision {
            return "系统与机内更新工具的版本尚未同步，请稍后重新检查组件更新。"
        }
        return nil
    }

    static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let release = try? decoder.decode(Self.self, from: data),
              release.sumsSha256.wholeMatch(of: #/[0-9a-f]{64}/#) != nil else {
            throw UpdateError("更新工具返回的版本信息不完整，请先在工具箱更新「机内 OTA 更新工具」。")
        }
        return release
    }
}

struct UpdateError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum UpdateSource: String, CaseIterable, Sendable, Identifiable {
    case configured, official, direct

    var id: String { rawValue }

    static let preferences = UserDefaults(suiteName: "org.elden.Updates")!
    static let key = "releaseSource"
    static let prereleaseKey = "includePrerelease"
    static var selected: Self {
        get { Self(rawValue: preferences.string(forKey: key) ?? "") ?? .configured }
        set { preferences.set(newValue.rawValue, forKey: key) }
    }
    static var includePrerelease: Bool {
        get { preferences.bool(forKey: prereleaseKey) }
        set { preferences.set(newValue, forKey: prereleaseKey) }
    }
    var title: String {
        switch self {
        case .configured: return "自动择优"
        case .official: return "官网公益站"
        case .direct: return "GitHub 直连"
        }
    }
    var arguments: [String] { self == .configured ? [] : ["--mirror", rawValue] }

    struct Failure: LocalizedError {
        let source: UpdateSource
        let errorDescription: String?
        init(_ source: UpdateSource, _ message: String) {
            self.source = source
            errorDescription = message
        }
        var alternative: UpdateSource { source == .official ? .direct : .official }
    }

    @MainActor
    private static func confirm(_ error: Failure) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "\(error.source.title)下载失败，换源重试？"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "切换到\(error.alternative.title)")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    @MainActor
    func retrying<T: Sendable>(ask: ((Failure) -> Bool)? = nil, _ operation: (Self) async throws -> T) async throws -> T {
        do { return try await operation(self) }
        catch let error as Failure {
            guard (ask ?? Self.confirm)(error) else { throw CancellationError() }
            return try await operation(error.alternative)
        }
    }
}

// MARK: - Structured Progress Protocol & Diagnostics

struct OtaProgressEvent: Decodable, Sendable, Equatable {
    static let linePrefix = "@@ELDEN_OTA_JSON@@ "

    let kind: String
    let step: Int?
    let total: Int?
    let stage: String?
    let title: String?
    let detail: String?
    let percent: Double?
    let file: String?
    let done: Int64?
    let speedBps: Int64?
    let code: Int?
    let mode: String?
    let message: String?
    let releaseTag: String?

    enum CodingKeys: String, CodingKey {
        case kind, step, total, stage, title, detail, percent, file, done, code, mode, message
        case speedBps = "speed_bps"
        case releaseTag = "release_tag"
    }

    static func parse(line: String) -> OtaProgressEvent? {
        guard let range = line.range(of: linePrefix) else { return nil }
        let jsonText = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = jsonText.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(OtaProgressEvent.self, from: data)
    }

    static func humanFileLabel(for filename: String) -> String {
        let lower = filename.lowercased()
        if lower.contains("prebuilt-boot") { return "启动与引导预编译包" }
        if lower.contains("prebuilt-kernel") { return "内核与驱动预编译包" }
        if lower.contains("prebuilt-userland") { return "图形与系统组件包" }
        if lower.contains("prebuilt-manifest") || lower.contains("prebuilt-sha256") { return "系统版本校验清单" }
        if lower.contains("toolkit-") { return "EldenCenter 配套软件套件" }
        if lower.contains("sha256sums") { return "组件校验清单" }
        if lower.contains("onepluspad-2pro") { return "上游驱动补丁源码包" }
        if lower.contains("kernelcache") || lower.contains("desktop_collection") { return "macOS 驱动符号索引" }
        return filename
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let b = max(bytes, 0)
        if b < 1024 { return "\(b) B" }
        if b < 1024 * 1024 { return String(format: "%.1f KB", Double(b) / 1024.0) }
        return String(format: "%.1f MB", Double(b) / (1024.0 * 1024.0))
    }

    static func formatSpeed(_ bps: Int64) -> String {
        guard bps > 0 else { return "" }
        if bps < 1024 * 1024 { return String(format: "%.0f KB/s", Double(bps) / 1024.0) }
        return String(format: "%.1f MB/s", Double(bps) / (1024.0 * 1024.0))
    }
}

enum OtaErrorAction: Equatable, Sendable {
    case switchMirror(UpdateSource)
    case enablePrerelease
    case retryApplyOnly
    case retryFull
}

struct OtaErrorDiagnosis: Equatable, Sendable {
    let title: String
    let explanation: String
    let suggestion: String
    let rawDetail: String
    let primaryAction: OtaErrorAction

    static func diagnose(
        exitCode: Int32,
        rawMessage: String,
        currentSource: UpdateSource,
        stagedReady: Bool
    ) -> OtaErrorDiagnosis {
        let clean = stripAnsi(rawMessage).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = clean.lowercased()

        if lower.contains("user canceled") || lower.contains("(-128)") || lower.contains("用户已取消") {
            if stagedReady {
                return OtaErrorDiagnosis(
                    title: "已取消管理员授权",
                    explanation: "新的系统启动文件已在本地组装并校验完成，尚未写入系统，当前平板未受任何影响。",
                    suggestion: "点击下方「重新授权写入」即可直接完成最后一步，无需重新下载。",
                    rawDetail: clean.isEmpty ? "管理员认证对话框被取消 (-128)" : clean,
                    primaryAction: .retryApplyOnly
                )
            }
            return OtaErrorDiagnosis(
                title: "已取消更新",
                explanation: "更新操作已在写入前安全中止，平板当前系统未做任何修改。",
                suggestion: "随时可以点击「重新尝试」继续更新。",
                rawDetail: clean,
                primaryAction: .retryFull
            )
        }

        if lower.contains("export-scan") {
            let legacySudo = lower.contains("sudo")
            return OtaErrorDiagnosis(
                title: "未能读取本机装机记录",
                explanation: legacySudo
                    ? "旧版更新工具需要在终端输入密码，系统更新窗口无法接收。"
                    : "未能从启动分区读取装机记录，系统盘校验已暂停。",
                suggestion: legacySudo
                    ? "请先在「组件与自启」更新机内 OTA 更新工具，再重新检查系统更新。"
                    : "请点「重新尝试」并在系统弹窗中确认授权。如果仍然失败，请复制报错与日志。",
                rawDetail: clean,
                primaryAction: .retryFull
            )
        }

        if exitCode == 69
            || lower.contains("timed out")
            || lower.contains("timeout")
            || lower.contains("下载失败")
            || lower.contains("速率过慢")
            || lower.contains("connection reset")
            || lower.contains("ssl")
            || lower.contains("http error")
            || lower.contains("urlopen error")
            || lower.contains("nodename nor servname") {
            let alt: UpdateSource = currentSource == .official ? .direct : .official
            return OtaErrorDiagnosis(
                title: "网络下载失败或连接中断",
                explanation: "从「\(currentSource.title)」拉取更新文件时出现超时、限速或连接中断，尚未改动本机系统。",
                suggestion: "建议一键切换到「\(alt.title)」重试；也可检查 Wi-Fi 或代理后重试。",
                rawDetail: clean.isEmpty ? "下载阶段退出码 \(exitCode)" : clean,
                primaryAction: .switchMirror(alt)
            )
        }

        if lower.contains("battery") || lower.contains("电量") {
            return OtaErrorDiagnosis(
                title: "电量不足，已安全拦截写入",
                explanation: "为防止刷写启动区中途断电，机内更新要求平板电量不低于 50%。",
                suggestion: "请接上充电器充至 50% 以上，再点下方按钮直接继续写入（无需重新下载）。",
                rawDetail: clean,
                primaryAction: stagedReady ? .retryApplyOnly : .retryFull
            )
        }

        if lower.contains("save-scan") || lower.contains("装机记录") || lower.contains("disk.json") || lower.contains("root-inventory") {
            return OtaErrorDiagnosis(
                title: "缺少本机系统盘装机记录",
                explanation: "机内无盘更新需要本机首次装机时保存的磁盘结构指纹，当前未在平板中找到。",
                suggestion: "请从当时装机的电脑取回本机装机记录，或使用电脑端 EldenWizard 执行一次修复/同步后再试。",
                rawDetail: clean,
                primaryAction: .retryFull
            )
        }

        if lower.contains("data-seed mismatch") || lower.contains("指纹") || lower.contains("root uuid") {
            return OtaErrorDiagnosis(
                title: "系统盘指纹校验拦截（已保护本机）",
                explanation: "组装结果与本机实际 APFS 系统盘容量或标识不一致，门禁已主动阻止写入，避免无法开机。",
                suggestion: "请展开下方日志并复制给开发者排查，或使用电脑端向导重新校准装机记录。",
                rawDetail: clean,
                primaryAction: .retryFull
            )
        }

        if lower.contains("已有系统") || lower.contains("正在进行") {
            return OtaErrorDiagnosis(
                title: "已有另一个更新正在运行",
                explanation: "检测到后台已有系统或组件更新任务持有文件锁，为避免冲突已停止本次任务。",
                suggestion: "请等待另一更新结束后，再点击「重新尝试」。",
                rawDetail: clean,
                primaryAction: .retryFull
            )
        }

        if lower.contains("sha-256") || lower.contains("校验失败") || lower.contains("校验不符") {
            let alt: UpdateSource = currentSource == .official ? .direct : .official
            return OtaErrorDiagnosis(
                title: "文件完整性校验未通过",
                explanation: "下载到的文件摘要与官方发布清单不一致，已自动丢弃未写入，避免损坏系统。",
                suggestion: "通常是镜像缓存未刷新或网络传输截断所致，建议切换到「\(alt.title)」重试。",
                rawDetail: clean,
                primaryAction: .switchMirror(alt)
            )
        }

        if lower.contains("已写入") && lower.contains("重启") {
            return OtaErrorDiagnosis(
                title: "系统已写入，请先重启",
                explanation: "本机已写入待生效的新系统启动文件，重启前不允许重复覆盖。",
                suggestion: "请先重启平板，进入新系统后再检查更新。",
                rawDetail: clean,
                primaryAction: .retryFull
            )
        }

        return OtaErrorDiagnosis(
            title: "更新未能完成",
            explanation: stagedReady
                ? "系统包已在本地组装完成，但在最终写入启动区阶段返回错误（原系统与回滚槽位保持安全）。"
                : "在准备或组装系统更新包时遇到错误，本机系统尚未做任何修改。",
            suggestion: "请查看下方具体报错与完整日志，可点击「复制报错与日志」便于定位，或直接重试。",
            rawDetail: clean.isEmpty ? "更新进程异常退出（退出码 \(exitCode)）" : clean,
            primaryAction: stagedReady ? .retryApplyOnly : .retryFull
        )
    }

    static func stripAnsi(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{001B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
    }
}

// MARK: - ViewModel & Execution Engine

private struct OtaStepItem: Identifiable {
    let id: Int
    let title: String
    let subtitle: String
}

private struct OtaDownloadState: Equatable {
    let filename: String
    let friendlyLabel: String
    let doneBytes: Int64
    let totalBytes: Int64
    let speedBps: Int64

    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(doneBytes) / Double(totalBytes), 0), 1)
    }
}

private final class LockedLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func appendAndDrainLines(_ chunk: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
        var lines: [String] = []
        while let sep = data.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let slice = data[..<sep]
            data.removeSubrange(...sep)
            if !slice.isEmpty {
                lines.append(String(decoding: slice, as: UTF8.self))
            }
        }
        return lines
    }

    func drainRemainder() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !data.isEmpty else { return nil }
        let tail = String(decoding: data, as: UTF8.self)
        data.removeAll()
        return tail
    }
}

@MainActor
private final class OtaUpdateViewModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case pendingRestart
        case ready
        case running
        case awaitingAuth
        case succeeded(title: String, detail: String)
        case failed(OtaErrorDiagnosis)
    }

    @Published var phase: Phase = .idle
    @Published var release: SystemRelease?
    @Published var selectedSource: UpdateSource = UpdateSource.selected
    @Published var activeMirrorLabel: String = ""
    @Published var mirrorNotice: String?
    @Published var includePrerelease: Bool = UpdateSource.includePrerelease
    @Published var updateUefi: Bool = false
    @Published var repairMenuMode: Bool = false

    @Published var currentStep: Int = 0
    @Published var totalSteps: Int = 5
    @Published var overallPercent: Double = 0
    @Published var stageHeadline: String = "正在连接更新源…"
    @Published var stageDetail: String = "正在核对最新版本与本机状态"
    @Published var activeDownload: OtaDownloadState?
    @Published var warnings: [String] = []
    @Published var logs: [String] = []
    @Published var showLogs: Bool = false
    @Published var copiedToast: Bool = false
    @Published var isAtomicWriteLocked: Bool = false

    private var expectedUpdater: String?
    private var completionHandler: ((SystemRelease?) -> Void)?
    private var activeProcess: Process?
    private var activeTask: Task<Void, Never>?
    private var statusTailTimer: Timer?
    private var statusFilePath: String?
    private var statusFileOffset: UInt64 = 0
    private var stagedReady: Bool = false
    private var lastStructuredError: (code: Int, message: String)?
    private var isCancelling: Bool = false

    private nonisolated static let executable = "/usr/local/bin/elden-self-update"

    var workDirPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent("Library/Caches/EldenSelfUpdate")
    }

    var steps: [OtaStepItem] {
        if repairMenuMode {
            return [
                OtaStepItem(id: 1, title: "下载并校验启动菜单", subtitle: "拉取与本机匹配的 UniXNU.efi"),
                OtaStepItem(id: 2, title: "管理员授权并写入", subtitle: "原子更新启动区菜单程序"),
            ]
        }
        return [
            OtaStepItem(id: 1, title: "收集本机硬件固件", subtitle: "读取本机 10 份专有固件"),
            OtaStepItem(id: 2, title: "核对本机装机记录", subtitle: "核对系统盘容量与标识"),
            OtaStepItem(id: 3, title: "下载预编译与驱动补丁", subtitle: "实时校验 SHA-256 完整性"),
            OtaStepItem(id: 4, title: "本地组装并门禁校验", subtitle: "无盘构建 BOOT.BIN 并核对全量切片"),
            OtaStepItem(id: 5, title: "授权写入并同步组件", subtitle: "保留回滚槽位并同步 EldenCenter"),
        ]
    }

    var canCancel: Bool {
        switch phase {
        case .running:
            return !isAtomicWriteLocked
        default:
            return false
        }
    }

    var isBusy: Bool {
        switch phase {
        case .checking, .running, .awaitingAuth:
            return true
        default:
            return false
        }
    }

    func startCheck(source: UpdateSource = .selected, expectedUpdater: String?, finished: @escaping (SystemRelease?) -> Void) {
        if isBusy {
            finished(nil)
            return
        }
        self.expectedUpdater = expectedUpdater
        self.completionHandler = finished
        self.release = nil
        self.selectedSource = source
        self.includePrerelease = UpdateSource.includePrerelease
        self.repairMenuMode = false
        self.stagedReady = false
        self.isAtomicWriteLocked = false
        self.warnings = []
        self.logs = []
        self.activeDownload = nil
        self.activeMirrorLabel = ""
        self.mirrorNotice = nil
        self.lastStructuredError = nil
        self.overallPercent = 0
        self.currentStep = 0
        self.phase = .checking
        self.stageHeadline = "正在检查系统更新…"
        self.stageDetail = selectedSource == .configured
            ? "正在自动测速公益站与多路加速源，并获取最新版本清单…"
            : "正在从「\(selectedSource.title)」获取最新发布清单"

        activeTask?.cancel()
        activeTask = Task { [weak self, includePrerelease] in
            await self?.performCheck(source: source, includePrerelease: includePrerelease)
        }
    }

    func setIncludePrerelease(_ enabled: Bool) {
        UpdateSource.includePrerelease = enabled
        includePrerelease = enabled
        guard !isBusy else { return }
        startCheck(expectedUpdater: expectedUpdater) { _ in }
    }

    private func performCheck(source: UpdateSource, includePrerelease: Bool) async {
        SystemUpdate.setChecking(true)
        var checked: SystemRelease?
        defer {
            SystemUpdate.setChecking(false)
            completionHandler?(checked)
            completionHandler = nil
        }

        guard FileManager.default.isExecutableFile(atPath: Self.executable),
              FileManager.default.isExecutableFile(atPath: "/usr/local/bin/elden-ota") else {
            let diag = OtaErrorDiagnosis(
                title: "缺少机内 OTA 更新工具",
                explanation: "当前系统未安装或缺少 /usr/local/bin/elden-self-update 与 elden-ota。",
                suggestion: "请先在 EldenCenter / 工具箱的「组件与自启」中点击「一键对齐」补齐更新工具。",
                rawDetail: "Missing /usr/local/bin/elden-self-update or /usr/local/bin/elden-ota",
                primaryAction: .retryFull
            )
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                phase = .failed(diag)
            }
            return
        }

        do {
            var checkArgs = ["--check-only"] + source.arguments
            if source == .configured {
                checkArgs.append("--auto-mirror")
            }
            if includePrerelease {
                checkArgs.append("--include-prerelease")
            }
            let data = try await SystemUpdate.runQuickCommand(Self.executable, checkArgs)
            let decoded = try SystemRelease.decode(data)
            if let reason = decoded.blocker(expectedUpdater: expectedUpdater) {
                let needsPrerelease = !includePrerelease && (
                    reason.contains("测试版")
                    || reason.contains("Pre-release")
                    || (decoded.isPrerelease != true && reason.contains("尚未同步"))
                    || (decoded.isPrerelease != true && reason.contains("对齐机内 OTA"))
                )
                let diag = OtaErrorDiagnosis(
                    title: needsPrerelease ? "本机组件高于当前正式版" : "暂无法开始系统更新",
                    explanation: needsPrerelease
                        ? "当前检测的是正式版通道（\(decoded.releaseTag)），但本机已安装更新的测试版组件。开启「接收测试版（Pre-release）」即可检测对应的测试版系统更新。"
                        : reason,
                    suggestion: needsPrerelease
                        ? "点击下方「开启测试版通道并检查」或勾选「接收测试版（Pre-release）」即可继续。"
                        : "请先完成前置条件后重新检查。",
                    rawDetail: reason,
                    primaryAction: needsPrerelease ? .enablePrerelease : .retryFull
                )
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    phase = .failed(diag)
                }
                return
            }
            checked = decoded
            self.release = decoded
            selectedSource = decoded.initialSource(for: source)
            if let label = decoded.activeMirrorLabel, !label.isEmpty {
                self.activeMirrorLabel = label
            } else if let modeStr = decoded.mirrorMode, let resolved = UpdateSource(rawValue: modeStr) {
                self.activeMirrorLabel = resolved.title
            }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                if decoded.pendingRestart {
                    phase = .pendingRestart
                } else if !decoded.updateAvailable {
                    phase = .upToDate
                } else {
                    phase = .ready
                }
            }
        } catch let err as UpdateSource.Failure {
            let diag = OtaErrorDiagnosis.diagnose(
                exitCode: 69,
                rawMessage: err.localizedDescription,
                currentSource: err.source,
                stagedReady: false
            )
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                phase = .failed(diag)
            }
        } catch {
            let diag = OtaErrorDiagnosis.diagnose(
                exitCode: 1,
                rawMessage: error.localizedDescription,
                currentSource: source,
                stagedReady: false
            )
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                phase = .failed(diag)
            }
        }
    }

    func beginInstall(repairMenu: Bool = false) {
        guard let release else { return }
        repairMenuMode = repairMenu
        totalSteps = repairMenu ? 2 : 5
        currentStep = 1
        overallPercent = 4
        stagedReady = false
        isAtomicWriteLocked = false
        isCancelling = false
        warnings = []
        logs = []
        activeDownload = nil
        activeMirrorLabel = ""
        lastStructuredError = nil
        stageHeadline = repairMenu ? "准备修复启动菜单…" : "开始准备系统更新…"
        stageDetail = "正在准备本机校验与下载…"

        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            phase = .running
        }

        let chosenSource = selectedSource
        let wantUefi = updateUefi
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.runStageThenApply(release: release, source: chosenSource, updateUefi: wantUefi, repairMenu: repairMenu)
        }
    }

    func retryWithSource(_ source: UpdateSource) {
        if release == nil {
            startCheck(source: source, expectedUpdater: expectedUpdater) { _ in }
        } else {
            selectedSource = source
            beginInstall(repairMenu: repairMenuMode)
        }
    }

    func retryApplyStagedOnly() {
        guard stagedReady else {
            beginInstall(repairMenu: repairMenuMode)
            return
        }
        isCancelling = false
        lastStructuredError = nil
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            guard let self else { return }
            await runPrivilegedApply(source: selectedSource)
        }
    }

    func cancelActiveOperation() {
        guard canCancel else { return }
        isCancelling = true
        appendLog("[用户操作] 已请求中止本次更新…")
        if let proc = activeProcess, proc.isRunning {
            proc.terminate()
        }
        activeTask?.cancel()
        let diag = OtaErrorDiagnosis(
            title: "已取消更新",
            explanation: "本次更新已在写入启动区前安全停止，平板当前系统未做任何更改。",
            suggestion: "随时可以点击「重新尝试」再次开始。",
            rawDetail: "用户手动取消了下载或组装阶段",
            primaryAction: .retryFull
        )
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            activeDownload = nil
            phase = .failed(diag)
        }
    }

    func resetIfIdleOrChecking() {
        if phase == .checking {
            activeTask?.cancel()
            activeTask = nil
            SystemUpdate.setChecking(false)
            phase = .idle
        }
    }
    func copyLogsToClipboard() {
        var text = logs.joined(separator: "\n")
        if case let .failed(diag) = phase {
            text = "=== 报错摘要 ===\n\(diag.title)\n\(diag.rawDetail)\n\n=== 详细日志 ===\n\(text)"
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        withAnimation(.easeInOut(duration: 0.2)) { copiedToast = true }
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.2)) { self.copiedToast = false }
            }
        }
    }

    func triggerSystemRestart() {
        Task.detached {
            let script = "tell application \"System Events\" to restart"
            _ = try? await SystemUpdate.runQuickCommand("/usr/bin/osascript", ["-e", script])
        }
    }

    private func runStageThenApply(
        release: SystemRelease,
        source: UpdateSource,
        updateUefi: Bool,
        repairMenu: Bool
    ) async {
        var args = [
            "--work-dir", workDirPath,
            "--expected-sums-sha256", release.sumsSha256,
            "--no-save-mirror",
            "--gui-progress",
            "--stage-only",
        ] + source.arguments
        if source == .configured {
            args.append("--auto-mirror")
        }
        if release.releaseTag.wholeMatch(of: #/v[0-9]+(?:\.[0-9]+)*-elden/#) != nil {
            args += ["--release-tag", release.releaseTag]
        }
        if repairMenu {
            args.append("--repair-menu")
        } else if updateUefi {
            args.append("--update-uefi")
        }

        appendLog("▶ 阶段一（本机校验与下载）：\(Self.executable) \(args.joined(separator: " "))")

        let exitCode = await runStreamingProcess(executable: Self.executable, arguments: args)
        if isCancelling || Task.isCancelled { return }

        guard exitCode == 0 else {
            let detail = lastStructuredError?.message ?? logs.suffix(8).joined(separator: "\n")
            let diag = OtaErrorDiagnosis.diagnose(
                exitCode: exitCode,
                rawMessage: detail,
                currentSource: source,
                stagedReady: false
            )
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                activeDownload = nil
                phase = .failed(diag)
            }
            return
        }

        stagedReady = true
        await runPrivilegedApply(source: source)
    }

    private func runPrivilegedApply(source: UpdateSource) async {
        let statusURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("elden-ota-status-\(UUID().uuidString).jsonl")
        FileManager.default.createFile(
            atPath: statusURL.path,
            contents: Data(),
            attributes: [.posixPermissions: 0o644]
        )
        statusFilePath = statusURL.path
        statusFileOffset = 0

        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            activeDownload = nil
            currentStep = totalSteps
            overallPercent = max(overallPercent, repairMenuMode ? 65 : 80)
            stageHeadline = "等待管理员授权写入启动区"
            stageDetail = "系统包已校验就绪，请在弹出的系统认证窗中输入密码或触控确认…"
            phase = .awaitingAuth
        }
        appendLog("▶ 阶段二（管理员授权原子写入）：等待系统授权对话框确认…")
        startStatusTailTimer()

        defer {
            stopStatusTailTimer()
            if let path = statusFilePath {
                try? FileManager.default.removeItem(atPath: path)
            }
            statusFilePath = nil
        }

        let currentUser = NSUserName()
        var applyArgs = [
            Self.executable,
            "--work-dir", workDirPath,
            "--apply-staged",
            "--gui-progress",
            "--status-file", statusURL.path,
            "--no-save-mirror",
        ] + source.arguments
        if source == .configured {
            applyArgs.append("--auto-mirror")
        }
        if repairMenuMode {
            applyArgs.append("--repair-menu")
        }

        let autoEnv = source == .configured ? " ELDEN_OTA_AUTO_MIRROR=1" : ""
        let envPrefix = "SUDO_USER=\(Self.shellQuote(currentUser)) ELDEN_OTA_GUI_PROGRESS=1\(autoEnv) ELDEN_OTA_STATUS_FILE=\(Self.shellQuote(statusURL.path))"
        let shellCmd = "\(envPrefix) " + applyArgs.map(Self.shellQuote).joined(separator: " ") + " 2>&1"
        let appleScript = "do shell script \"\(Self.appleScriptEscape(shellCmd))\" with administrator privileges"

        let result = await Task.detached { () -> (Int32, String) in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", appleScript]
            proc.standardInput = FileHandle.nullDevice
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                return (proc.terminationStatus, String(decoding: data, as: UTF8.self))
            } catch {
                return (1, error.localizedDescription)
            }
        }.value

        drainStatusFile()
        isAtomicWriteLocked = false

        let rawOutput = OtaErrorDiagnosis.stripAnsi(result.1).trimmingCharacters(in: .whitespacesAndNewlines)
        for line in rawOutput.split(separator: "\n", omittingEmptySubsequences: true) {
            let text = String(line)
            if let event = OtaProgressEvent.parse(line: text) {
                applyProgressEvent(event)
            } else {
                appendLog(text)
            }
        }

        if result.0 == 0 {
            let title = repairMenuMode ? "3K 触控启动菜单已修复" : "系统更新已安全写入"
            let detail = repairMenuMode
                ? "新的启动菜单程序已通过校验并写入，重启后生效。"
                : "已保留上一版 BOOT.PREV.BIN 自动回滚槽位。重启平板即可进入 \(release?.releaseTag ?? "新系统")。"
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                overallPercent = 100
                activeDownload = nil
                phase = .succeeded(title: title, detail: detail)
            }
        } else {
            let errText = lastStructuredError?.message ?? (rawOutput.isEmpty ? "授权写入失败（退出码 \(result.0)）" : rawOutput)
            let diag = OtaErrorDiagnosis.diagnose(
                exitCode: result.0,
                rawMessage: errText,
                currentSource: source,
                stagedReady: stagedReady
            )
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                activeDownload = nil
                phase = .failed(diag)
            }
        }
    }

    private func runStreamingProcess(executable: String, arguments: [String]) async -> Int32 {
        await withCheckedContinuation { continuation in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = arguments
            var env = ProcessInfo.processInfo.environment
            env["ELDEN_OTA_GUI_PROGRESS"] = "1"
            env["PYTHONUNBUFFERED"] = "1"
            proc.environment = env
            proc.standardInput = FileHandle.nullDevice

            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            self.activeProcess = proc

            let lineBuffer = LockedLineBuffer()

            let flushLines: @Sendable (Data) -> Void = { [weak self] chunk in
                let extracted = lineBuffer.appendAndDrainLines(chunk)
                if !extracted.isEmpty {
                    Task { @MainActor [weak self] in
                        for line in extracted {
                            self?.handleProcessLine(line)
                        }
                    }
                }
            }

            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                flushLines(data)
            }

            proc.terminationHandler = { [weak self] finished in
                pipe.fileHandleForReading.readabilityHandler = nil
                let rest = pipe.fileHandleForReading.readDataToEndOfFile()
                if !rest.isEmpty {
                    flushLines(rest)
                }
                let tail = lineBuffer.drainRemainder()

                Task { @MainActor [weak self] in
                    if let tail { self?.handleProcessLine(tail) }
                    self?.activeProcess = nil
                    continuation.resume(returning: finished.terminationStatus)
                }
            }

            do {
                try proc.run()
            } catch {
                self.activeProcess = nil
                self.appendLog("无法启动更新进程：\(error.localizedDescription)")
                continuation.resume(returning: 1)
            }
        }
    }

    private func handleProcessLine(_ rawLine: String) {
        if let event = OtaProgressEvent.parse(line: rawLine) {
            applyProgressEvent(event)
            return
        }
        let cleaned = OtaErrorDiagnosis.stripAnsi(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        appendLog(cleaned)

        // Provide transparent sub-detail updates during long assembly commands
        if cleaned.contains("macho-inventory") || cleaned.contains("Mach-O") {
            stageDetail = "正在扫描并校验系统 Mach-O 可执行切片…"
            overallPercent = max(overallPercent, 72)
        } else if cleaned.contains("Packing BOOT.BIN") || cleaned.contains("BOOT.BIN") {
            stageDetail = "正在封装系统启动文件 BOOT.BIN…"
            overallPercent = max(overallPercent, 75)
        } else if cleaned.contains("verify_release") {
            stageDetail = "正在执行启动前安全门禁校验…"
            overallPercent = max(overallPercent, 77)
        }
    }

    private func applyProgressEvent(_ event: OtaProgressEvent) {
        switch event.kind {
        case "step":
            if phase == .awaitingAuth {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    phase = .running
                    isAtomicWriteLocked = true
                }
            }
            withAnimation(.easeInOut(duration: 0.25)) {
                if let s = event.step { currentStep = s }
                if let t = event.total, t > 0 { totalSteps = t }
                if let title = event.title { stageHeadline = title }
                if let detail = event.detail { stageDetail = detail }
                if let pct = event.percent { overallPercent = max(overallPercent, min(pct, 99)) }
                if event.stage != "download" && event.stage != "toolkit" {
                    activeDownload = nil
                }
            }
            if let title = event.title, let detail = event.detail {
                appendLog("[\(currentStep)/\(totalSteps)] \(title)：\(detail)")
            }

        case "download":
            guard let file = event.file else { return }
            let done = event.done ?? 0
            let total = Int64(event.total ?? 0)
            let speed = event.speedBps ?? 0
            let dl = OtaDownloadState(
                filename: file,
                friendlyLabel: OtaProgressEvent.humanFileLabel(for: file),
                doneBytes: done,
                totalBytes: total,
                speedBps: speed
            )
            withAnimation(.easeOut(duration: 0.16)) {
                activeDownload = dl
                if phase == .awaitingAuth {
                    phase = .running
                    isAtomicWriteLocked = true
                }
                if total > 0 {
                    if currentStep <= 3 && !repairMenuMode {
                        let mapped = 22.0 + dl.fraction * 36.0
                        overallPercent = max(overallPercent, min(mapped, 58.0))
                    } else if currentStep == 5 && !repairMenuMode {
                        let mapped = 92.0 + dl.fraction * 6.0
                        overallPercent = max(overallPercent, min(mapped, 98.0))
                    } else if repairMenuMode {
                        let mapped = 20.0 + dl.fraction * 35.0
                        overallPercent = max(overallPercent, min(mapped, 55.0))
                    }
                }
            }

        case "staged":
            stagedReady = true
            withAnimation(.easeInOut(duration: 0.25)) {
                activeDownload = nil
                if let pct = event.percent { overallPercent = max(overallPercent, pct) }
                if let detail = event.detail { stageDetail = detail }
            }
            appendLog("✅ 本地准备与校验通过，准备进入授权写入阶段")

        case "mirror":
            withAnimation(.easeInOut(duration: 0.2)) {
                if let label = event.title, !label.isEmpty {
                    activeMirrorLabel = label
                }
                if let detail = event.detail, !detail.isEmpty {
                    mirrorNotice = detail
                    appendLog("🌐 \(detail)")
                }
            }

        case "warn":
            if let msg = event.message, !warnings.contains(msg) {
                warnings.append(msg)
                appendLog("⚠️ \(msg)")
            }

        case "error":
            let code = event.code ?? 1
            let msg = event.message ?? "未知错误"
            lastStructuredError = (code, msg)
            appendLog("❌ \(msg)")

        case "done":
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                overallPercent = 100
                activeDownload = nil
            }
            if let detail = event.detail {
                appendLog("✅ \(detail)")
            }

        default:
            break
        }
    }

    private func startStatusTailTimer() {
        stopStatusTailTimer()
        statusTailTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.drainStatusFile()
            }
        }
    }

    private func stopStatusTailTimer() {
        statusTailTimer?.invalidate()
        statusTailTimer = nil
    }

    private func drainStatusFile() {
        guard let path = statusFilePath,
              let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: statusFileOffset)
            let data = handle.readDataToEndOfFile()
            guard !data.isEmpty else { return }
            statusFileOffset += UInt64(data.count)
            let chunk = String(decoding: data, as: UTF8.self)
            for raw in chunk.split(separator: "\n", omittingEmptySubsequences: true) {
                if let event = OtaProgressEvent.parse(line: String(raw)) {
                    applyProgressEvent(event)
                }
            }
        } catch {
            return
        }
    }

    private func appendLog(_ line: String) {
        logs.append(line)
        if logs.count > 400 {
            logs.removeFirst(logs.count - 400)
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func appleScriptEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

// MARK: - Animated Native SwiftUI Views

private final class EmblemAnimationState: ObservableObject {
    @Published var rotating = false
    @Published var pulsing = false
    @Published var bounced = false
}

private struct AnimatedEmblem: View {
    enum Style { case working, awaitingAuth, ready, success, error }
    let style: Style

    @StateObject private var anim = EmblemAnimationState()

    var body: some View {
        ZStack {
            Circle()
                .fill(accentColor.opacity(anim.pulsing ? 0.18 : 0.08))
                .frame(width: 58, height: 58)
                .scaleEffect(anim.pulsing ? 1.08 : 0.94)

            if style == .working || style == .awaitingAuth {
                Circle()
                    .trim(from: 0.08, to: 0.78)
                    .stroke(
                        AngularGradient(
                            gradient: Gradient(colors: [accentColor.opacity(0.1), accentColor]),
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: 3, lineCap: .round)
                    )
                    .frame(width: 52, height: 52)
                    .rotationEffect(.degrees(anim.rotating ? 360 : 0))
            } else {
                Circle()
                    .stroke(accentColor.opacity(0.35), lineWidth: 2)
                    .frame(width: 52, height: 52)
            }

            Image(systemName: symbolName)
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(accentColor)
                .scaleEffect(anim.bounced ? 1.0 : 0.72)
        }
        .frame(width: 60, height: 60)
        .onAppear { startAnimations() }
        .onChange(of: style) { _, _ in startAnimations() }
    }

    private var accentColor: Color {
        switch style {
        case .working, .ready: return .accentColor
        case .awaitingAuth: return .orange
        case .success: return .green
        case .error: return .red
        }
    }

    private var symbolName: String {
        switch style {
        case .working: return "arrow.down.circle.fill"
        case .awaitingAuth: return "lock.shield.fill"
        case .ready: return "sparkles"
        case .success: return "checkmark.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private func startAnimations() {
        anim.bounced = false
        withAnimation(.spring(response: 0.42, dampingFraction: 0.62)) {
            anim.bounced = true
        }
        if style == .working || style == .awaitingAuth {
            anim.rotating = false
            anim.pulsing = false
            withAnimation(.linear(duration: 1.25).repeatForever(autoreverses: false)) {
                anim.rotating = true
            }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                anim.pulsing = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.25)) {
                anim.rotating = false
                anim.pulsing = false
            }
        }
    }
}

private struct SmoothProgressBar: View {
    let fraction: Double
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.1))
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [tint.opacity(0.85), tint],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(geo.size.width * min(max(fraction, 0.02), 1.0), 8))
                    .animation(.easeOut(duration: 0.22), value: fraction)
            }
        }
        .frame(height: 8)
    }
}

private struct OtaUpdateSheetView: View {
    @ObservedObject var vm: OtaUpdateViewModel
    let closeWindow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerSection

            Divider()

            Group {
                switch vm.phase {
                case .idle, .checking:
                    checkingBody
                case .upToDate:
                    upToDateBody
                case .pendingRestart:
                    pendingRestartBody
                case .ready:
                    readyBody
                case .running, .awaitingAuth:
                    runningBody
                case let .succeeded(title, detail):
                    succeededBody(title: title, detail: detail)
                case let .failed(diag):
                    failedBody(diag)
                }
            }
            .transition(.opacity.combined(with: .move(edge: .bottom)))

            if !vm.logs.isEmpty {
                logDrawer
            }
        }
        .padding(22)
        .frame(width: 560)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: vm.phase)
        .animation(.easeInOut(duration: 0.22), value: vm.showLogs)
    }

    private var headerSection: some View {
        HStack(spacing: 14) {
            AnimatedEmblem(style: emblemStyle)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(headerTitle)
                        .font(.system(size: 17, weight: .semibold))
                    if let tag = vm.release?.releaseTag, !tag.isEmpty, tag != "latest" {
                        Text(tag)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                    if vm.release?.isPrerelease == true {
                        Text("测试版")
                            .font(.system(size: 10.5, weight: .semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                HStack(spacing: 8) {
                    Text(headerSubtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    if let sums = vm.release?.sumsSha256 {
                        Text("· #\(sums.prefix(8))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            Spacer()
        }
    }

    private var emblemStyle: AnimatedEmblem.Style {
        switch vm.phase {
        case .idle, .checking, .running: return .working
        case .awaitingAuth: return .awaitingAuth
        case .ready: return .ready
        case .upToDate, .pendingRestart, .succeeded: return .success
        case .failed: return .error
        }
    }

    private var headerTitle: String {
        switch vm.phase {
        case .idle, .checking: return "正在检查系统更新"
        case .upToDate: return "当前系统已是最新版本"
        case .pendingRestart: return "新系统已写入，重启生效"
        case .ready: return vm.release?.installedSumsSha256 == nil ? "发现系统更新（缺少本机版本记录）" : "发现新的系统更新"
        case .running: return vm.repairMenuMode ? "正在修复 3K 触控启动菜单" : "正在安装系统更新"
        case .awaitingAuth: return "需要管理员授权写入"
        case let .succeeded(title, _): return title
        case let .failed(diag): return diag.title
        }
    }

    private var headerSubtitle: String {
        let liveSource = vm.activeMirrorLabel.isEmpty ? vm.selectedSource.title : "\(vm.selectedSource.title) · 当前：\(vm.activeMirrorLabel)"
        switch vm.phase {
        case .checking: return "下载策略：\(liveSource)"
        case .running, .awaitingAuth: return "\(liveSource) · 多源自动兜底，无需终端"
        default: return vm.activeMirrorLabel.isEmpty
            ? "联想拯救者 Y700 四代 · 机内原子更新（自动保留回滚槽位）"
            : "当前优选源：\(vm.activeMirrorLabel) · 自动保留回滚槽位"
        }
    }

    private var checkingBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(vm.stageDetail)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            ProgressView()
                .progressViewStyle(.linear)
            HStack {
                Spacer()
                Button("取消") { closeWindow() }
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private var upToDateBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                    .font(.system(size: 18))
                Text("当前运行的系统内核、驱动与图形组件已与最新发布一致。")
                    .font(.system(size: 13))
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))

            if vm.release?.menuRepairAvailable == true {
                VStack(alignment: .leading, spacing: 6) {
                    Text("启动菜单修复（可选）")
                        .font(.system(size: 12, weight: .semibold))
                    Text("如果开机菜单点选 Android 没有反应，可单独重装匹配当前版本的触控启动菜单，不影响系统数据。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
            }

            prereleaseToggleRow

            HStack {
                if vm.release?.menuRepairAvailable == true {
                    Button("单独修复启动菜单") { vm.beginInstall(repairMenu: true) }
                }
                Spacer()
                Button("完成") { closeWindow() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var pendingRestartBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("系统更新已经成功写入启动区，重启平板即可生效。重启前不会重复覆盖当前更新。")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("稍后手动重启") { closeWindow() }
                Button("立即重启") { vm.triggerSystemRestart() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var readyBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("下载源")
                        .font(.system(size: 13, weight: .medium))
                    Spacer()
                    Picker("", selection: $vm.selectedSource) {
                        ForEach(UpdateSource.allCases) { src in
                            Text(src.title).tag(src)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 260)
                }

                Toggle(isOn: $vm.updateUefi) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("同时更新 3K 触控启动菜单")
                            .font(.system(size: 13))
                        Text("同步升级 UniXNU 启动选单与触控固件（安全原子替换）")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.checkbox)

                prereleaseToggleRow
            }
            .padding(14)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))

            HStack(spacing: 8) {
                Image(systemName: "shield.checkered")
                    .foregroundStyle(Color.accentColor)
                Text("首次读取装机记录时可能需要管理员授权。更新包校验通过后，会单独请求写入授权并保留上一版用于回滚。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("稍后") { closeWindow() }
                    .keyboardShortcut(.cancelAction)
                Button("开始下载并更新") { vm.beginInstall(repairMenu: false) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var runningBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Overall progress bar
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(vm.stageHeadline)
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text("\(Int(vm.overallPercent.rounded()))%")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(vm.phase == .awaitingAuth ? .orange : Color.accentColor)
                }
                SmoothProgressBar(
                    fraction: vm.overallPercent / 100.0,
                    tint: vm.phase == .awaitingAuth ? .orange : .accentColor
                )
                Text(vm.stageDetail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            // Live byte-level download progress card
            if let dl = vm.activeDownload {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: "arrow.down.doc.fill")
                            .foregroundStyle(Color.accentColor)
                        Text(dl.friendlyLabel)
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        let speedText = OtaProgressEvent.formatSpeed(dl.speedBps)
                        if !speedText.isEmpty {
                            Text(speedText)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(Color.accentColor)
                        }
                    }

                    SmoothProgressBar(fraction: dl.fraction, tint: .blue)

                    HStack {
                        Text(dl.filename)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if dl.totalBytes > 0 {
                            Text("\(OtaProgressEvent.formatBytes(dl.doneBytes)) / \(OtaProgressEvent.formatBytes(dl.totalBytes)) (\(Int((dl.fraction * 100).rounded()))%)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        } else {
                            Text(OtaProgressEvent.formatBytes(dl.doneBytes))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(12)
                .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // Step-by-step progress rail
            VStack(alignment: .leading, spacing: 8) {
                ForEach(vm.steps) { step in
                    stepRow(step)
                }
            }
            .padding(12)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))

            if let notice = vm.mirrorNotice, !notice.isEmpty {
                Label(notice, systemImage: "network")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
            }

            if !vm.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(vm.warnings, id: \.self) { warn in
                        Label(warn, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.orange)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            HStack {
                if vm.isAtomicWriteLocked || vm.phase == .awaitingAuth {
                    Label("正在安全写入系统启动区，请勿中断或强制关机", systemImage: "lock.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button("取消更新") { vm.cancelActiveOperation() }
                    .disabled(!vm.canCancel)
            }
        }
    }

    private func stepRow(_ step: OtaStepItem) -> some View {
        let done = vm.currentStep > step.id || vm.overallPercent >= 100
        let active = vm.currentStep == step.id && vm.overallPercent < 100
        return HStack(spacing: 10) {
            ZStack {
                if done {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.system(size: 15))
                } else if active {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Circle()
                        .stroke(Color.secondary.opacity(0.4), lineWidth: 1.5)
                        .frame(width: 13, height: 13)
                }
            }
            .frame(width: 18, height: 18)

            VStack(alignment: .leading, spacing: 1) {
                Text(step.title)
                    .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                    .foregroundStyle(done ? .primary : (active ? .primary : .secondary))
                if active {
                    Text(step.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if done {
                Text("完成")
                    .font(.system(size: 11))
                    .foregroundStyle(.green)
            } else if active {
                Text(vm.phase == .awaitingAuth ? "待授权" : "进行中")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(vm.phase == .awaitingAuth ? .orange : Color.accentColor)
            }
        }
    }

    private func succeededBody(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.system(size: 20))
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                    Text(detail)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.green.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))

            if let notice = vm.mirrorNotice, !notice.isEmpty {
                Label(notice, systemImage: "network")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
            }

            if !vm.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(vm.warnings, id: \.self) { warn in
                        Label(warn, systemImage: "info.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.orange)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            HStack {
                Spacer()
                Button("稍后手动重启") { closeWindow() }
                Button("立即重启") { vm.triggerSystemRestart() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func failedBody(_ diag: OtaErrorDiagnosis) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(diag.explanation)
                    .font(.system(size: 13))
                Text("建议处理：\(diag.suggestion)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))

            if !diag.rawDetail.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("原始报错详情")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    ScrollView {
                        Text(diag.rawDetail)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 84)
                }
                .padding(10)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
            }

            prereleaseToggleRow
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))

            HStack(spacing: 8) {
                Button(vm.copiedToast ? "已复制 ✓" : "复制报错与日志") {
                    vm.copyLogsToClipboard()
                }
                Spacer()
                Button("关闭") { closeWindow() }
                switch diag.primaryAction {
                case let .switchMirror(alt):
                    Button("切换到\(alt.title)重试") { vm.retryWithSource(alt) }
                        .buttonStyle(.borderedProminent)
                case .enablePrerelease:
                    Button("开启测试版通道并检查") { vm.setIncludePrerelease(true) }
                        .buttonStyle(.borderedProminent)
                case .retryApplyOnly:
                    Button("重新授权写入（免重下）") { vm.retryApplyStagedOnly() }
                        .buttonStyle(.borderedProminent)
                case .retryFull:
                    Button("重新尝试") { vm.retryWithSource(vm.selectedSource) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private var prereleaseToggleRow: some View {
        Toggle(
            isOn: Binding(
                get: { vm.includePrerelease },
                set: { vm.setIncludePrerelease($0) }
            )
        ) {
            VStack(alignment: .leading, spacing: 2) {
                Text("接收测试版（Pre-release）")
                    .font(.system(size: 12.5))
                Text("默认仅检测正式版；开启后可尝鲜尚未转正的预发布版本")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.checkbox)
    }

    private var logDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { vm.showLogs.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: vm.showLogs ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                        Text("实时详情日志（\(vm.logs.count) 行）")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                Spacer()

                if vm.showLogs {
                    Button(vm.copiedToast ? "已复制 ✓" : "复制日志") {
                        vm.copyLogsToClipboard()
                    }
                    .font(.system(size: 11))
                    .buttonStyle(.link)
                }
            }

            if vm.showLogs {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(vm.logs.enumerated()), id: \.offset) { idx, line in
                                Text(line)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(lineColor(line))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(idx)
                            }
                        }
                        .padding(8)
                    }
                    .frame(height: 150)
                    .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                    .onChange(of: vm.logs.count) { _, newCount in
                        if newCount > 0 {
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(newCount - 1, anchor: .bottom)
                            }
                        }
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func lineColor(_ line: String) -> Color {
        if line.contains("❌") || line.contains("FAIL") || line.contains("ERROR") { return .red }
        if line.contains("⚠️") || line.contains("[WARN]") { return .orange }
        if line.contains("✅") || line.contains("PASS") { return .green }
        return .primary
    }
}

// MARK: - Singleton Native Window Controller

@MainActor
private final class OtaUpdateWindowController: NSObject, NSWindowDelegate {
    static let shared = OtaUpdateWindowController()

    private let viewModel = OtaUpdateViewModel()
    private var window: NSWindow?
    var isVisible: Bool { window?.isVisible == true }

    func presentAndCheck(expectedUpdater: String?, finished: @escaping (SystemRelease?) -> Void) {
        let win = ensureWindow()
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        viewModel.startCheck(expectedUpdater: expectedUpdater, finished: finished)
    }

    private func ensureWindow() -> NSWindow {
        if let existing = window {
            return existing
        }
        let rootView = OtaUpdateSheetView(vm: viewModel) { [weak self] in
            self?.window?.performClose(nil)
        }
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.preferredContentSize]

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 320),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "系统更新"
        win.titlebarAppearsTransparent = false
        win.isReleasedWhenClosed = false
        win.contentViewController = hosting
        win.delegate = self
        win.center()
        self.window = win
        return win
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if viewModel.isAtomicWriteLocked || viewModel.phase == .awaitingAuth {
            NSSound.beep()
            return false
        }
        if viewModel.canCancel {
            viewModel.cancelActiveOperation()
        } else {
            viewModel.resetIfIdleOrChecking()
        }
        return true
    }
}

// MARK: - Public Entrypoint (Preserved Signature)

@MainActor
enum SystemUpdate {
    private(set) static var checking = false
    static var isWindowOpen: Bool { OtaUpdateWindowController.shared.isVisible }

    // Both pipes must drain while the child is running. Diagnostics can exceed
    // the pipe capacity, and successful --check-only stdout is one JSON object.
    private nonisolated static func drain(_ pipe: Pipe) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: pipe.fileHandleForReading.readDataToEndOfFile())
            }
        }
    }

    nonisolated static func runQuickCommand(_ path: String, _ arguments: [String]) async throws -> Data {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        task.standardInput = FileHandle.nullDevice
        let output = Pipe(), errors = Pipe()
        task.standardOutput = output
        task.standardError = errors
        try task.run()
        async let stdout = drain(output)
        async let stderr = drain(errors)
        let (data, diagnostics) = await (stdout, stderr)
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            let message = String(decoding: (diagnostics.isEmpty ? data : diagnostics).suffix(800), as: UTF8.self)
            if task.terminationStatus == 69 && arguments.contains("--check-only") {
                let mode = message.split(whereSeparator: \.isNewline).last?.split(separator: ":").first
                throw UpdateSource.Failure(mode.flatMap { UpdateSource(rawValue: String($0)) } ?? .configured, message)
            }
            throw UpdateError(message)
        }
        return data
    }

    fileprivate static func setChecking(_ value: Bool) {
        checking = value
    }

    static func check(expectedUpdater: String? = nil, finished: @escaping (SystemRelease?) -> Void = { _ in }) {
        guard !checking else { finished(nil); return }
        OtaUpdateWindowController.shared.presentAndCheck(expectedUpdater: expectedUpdater, finished: finished)
    }
}
