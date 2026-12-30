// SPDX-License-Identifier: BSD-2-Clause-Patent
import AppKit
import CryptoKit
import Foundation

struct ComponentCatalog: Decodable, Equatable, Sendable {
    let tag: String
    let built: Int
    let revisions: [String: String]
    var executables: [String: String]?
    var helpers: [String: [String: String]]?

    static func decode(_ data: Data) throws -> Self {
        let catalog = try JSONDecoder().decode(Self.self, from: data)
        guard catalog.tag.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9._-]*/#) != nil,
              catalog.built > 0,
              ToolCode.allCases.allSatisfy({ code in
                  catalog.revisions[code.rawValue]?.wholeMatch(of: #/[a-f0-9]{64}/#) != nil
              }) else {
            throw UpdateError("组件清单不完整，请重新下载工具箱。")
        }
        return catalog
    }

    static func inspect(_ tool: inout ToolRecord, root: URL = URL(fileURLWithPath: "/")) {
        let code = tool.code
        let path = code == .toolbox
            ? "Applications/EldenToolbox.app/\(ComponentPackage.resources)/components.json"
            : "Library/Application Support/org.elden.Toolbox/Receipts/\(code.rawValue).json"
        guard let catalog = try? decode(Data(contentsOf: root.appendingPathComponent(path))) else { return }
        tool.catalog = catalog
        if !tool.installed {
            tool.installed = true
            tool.needsRepair = true
            tool.detail = "保留了安装记录，缺少主程序"
        }
        if code == .toolbox && !ComponentPackage.isIntact(root.appendingPathComponent(tool.primaryPath)) {
            tool.needsRepair = true
        }
        // A desktop sync or manual app replacement can leave an older receipt behind.
        if let digest = catalog.executables?[tool.id] {
            var file = root.appendingPathComponent(tool.primaryPath)
            if code.appPath != nil {
                let name = file.deletingPathExtension().lastPathComponent
                file.appendPathComponent("Contents/MacOS/\(name)")
            }
            if (try? ComponentPackage.verify(file, digest: digest)) == nil {
                tool.needsRepair = true
            }
        }
        for (path, digest) in catalog.helpers?[tool.id] ?? [:] {
            if (try? ComponentPackage.verify(root.appendingPathComponent(path), digest: digest)) == nil {
                tool.needsRepair = true
                break
            }
        }
    }

    func isNewer(than other: Self) -> Bool {
        // A rebuild of an older release can have a later packaging timestamp.
        if let lhs = tag.prefixMatch(of: #/^v[0-9]+\.[0-9]+\.[0-9]+/#),
           let rhs = other.tag.prefixMatch(of: #/^v[0-9]+\.[0-9]+\.[0-9]+/#),
           lhs.output != rhs.output {
            return String(lhs.output).compare(String(rhs.output), options: .numeric) == .orderedDescending
        }
        return built > other.built
    }

    func status(for tool: ToolRecord) -> ComponentStatus {
        guard tool.installed else { return .missing }
        guard let old = tool.catalog else { return tool.needsRepair ? .repair : .unknown }
        if old.isNewer(than: self) && old.revisions[tool.id] != revisions[tool.id] { return .newer }
        if tool.needsRepair { return .repair }
        return old.revisions[tool.id] == revisions[tool.id] ? .current : .update
    }
}

struct AlignmentPlan {
    let changes: [ToolRecord]
    let newer: [ToolRecord]

    init(_ tools: [ToolRecord], target: ComponentCatalog) {
        let selected = tools.filter { tool in
            switch target.status(for: tool) {
            case .missing: return tool.code == .toolbox || tool.code == .ota
            case .repair, .update, .unknown: return true
            case .current, .newer: return false
            }
        }
        // Replace the running app only after its installer has finished all other work.
        changes = selected.filter { $0.code != .toolbox } + selected.filter { $0.code == .toolbox }
        newer = tools.filter { target.status(for: $0) == .newer }
    }

    var summary: String {
        var parts = [String]()
        for (verb, tools) in [("安装", changes.filter { !$0.installed }),
                              ("修复", changes.filter { $0.installed && $0.needsRepair }),
                              ("更新", changes.filter { $0.installed && !$0.needsRepair })] where !tools.isEmpty {
            parts.append(verb + " " + tools.map(\.code.displayName).joined(separator: "、"))
        }
        if !newer.isEmpty {
            parts.append("保留较新版本 " + newer.map(\.code.displayName).joined(separator: "、"))
        }
        return parts.joined(separator: "。")
    }
}

enum ComponentStatus {
    case missing, current, newer, update, repair, unknown

    var action: String? {
        switch self {
        case .missing: return "安装…"
        case .update: return "更新…"
        case .repair: return "修复…"
        case .unknown: return "更新…"
        case .current, .newer: return nil
        }
    }

    func label(online: Bool) -> String {
        switch self {
        case .missing: return "可安装"
        case .current: return online ? "已是最新" : "与内置版本一致"
        case .newer: return "本机版本较新"
        case .update: return "有可用更新"
        case .repair: return "组件不完整"
        case .unknown: return "缺少版本记录"
        }
    }
}

struct OfficialRelease: Decodable {
    struct Asset: Decodable {
        let name: String
        let path: String?
        let sha256: String?
        let size: Int
    }
    struct Index: Decodable { let releases: [OfficialRelease] }
    static let origin = "https://elden.0v0.live"
    let tag: String
    let assets: [Asset]

    func asset(_ name: String, tag requested: String? = nil, digest expected: String? = nil) throws -> (URL, String) {
        guard tag.wholeMatch(of: #/v[0-9]+(?:\.[0-9]+)*-elden/#) != nil,
              requested == nil || requested == tag,
              let asset = assets.first(where: { $0.name == name }),
              let sha = asset.sha256, sha.wholeMatch(of: #/[a-f0-9]{64}/#) != nil,
              expected == nil || expected == sha,
              let path = asset.path, path == "/downloads/\(tag)/\(sha)/\(name)",
              let url = URL(string: Self.origin + path) else {
            throw UpdateError("官网镜像尚未同步所需版本，或文件摘要与发布清单不符。")
        }
        return (url, sha)
    }

    // Sequential ranges avoid long-lived CDN connections. Never append an
    // unbounded 200 response or a range from another version.
    func downloadZip(_ name: String, tag: String, digest: String) async throws -> URL {
        let (url, _) = try asset(name, tag: tag, digest: digest)
        guard let size = assets.first(where: { $0.name == name })?.size, (1...(2 << 30)).contains(size) else {
            throw UpdateError("官网工具箱大小异常。")
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".zip")
        try Data().write(to: file, options: .withoutOverwriting)
        do {
            let output = try FileHandle(forWritingTo: file)
            defer { try? output.close() }
            let block = 4 << 20
            for start in stride(from: 0, to: size, by: block) {
                let end = min(start + block, size) - 1
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
                request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                let (part, response): (URL, URLResponse)
                do {
                    (part, response) = try await URLSession.shared.download(for: request)
                } catch let error as URLError where error.code == .networkConnectionLost {
                    // Retry just this range once on a dropped connection, on the same origin.
                    (part, response) = try await URLSession.shared.download(for: request)
                }
                defer { try? FileManager.default.removeItem(at: part) }
                guard let http = response as? HTTPURLResponse, http.statusCode == 206,
                      http.value(forHTTPHeaderField: "Content-Range") == "bytes \(start)-\(end)/\(size)" else {
                    throw UpdateError("官网镜像返回的工具箱分段不匹配。")
                }
                let bytes = try Data(contentsOf: part, options: .mappedIfSafe)
                guard bytes.count == end - start + 1 else { throw UpdateError("工具箱分段下载不完整。") }
                try output.write(contentsOf: bytes)
            }
            try ComponentPackage.verify(file, digest: digest)
            return file
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    static func latest() async throws -> Self {
        let data = try await ComponentPackage.readMetadata(URL(string: origin + "/api/v1/downloads/manifest")!)
        guard let release = try JSONDecoder().decode(Index.self, from: data).releases.first else {
            throw UpdateError("官网镜像暂时没有可用版本。")
        }
        return release
    }
}

// flock is shared with elden-self-update, including checks launched from EldenStatus.
struct DownloadSlot {
    static var path: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/EldenSelfUpdate/.download.lock")
    }
    static func acquire(_ file: URL = path) throws -> Int32 {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw UpdateError("无法打开更新下载锁。") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw UpdateError("已有系统或组件更新正在进行，请等待完成。")
        }
        return fd
    }

    static func transfer<T: Sendable>(_ source: UpdateSource, _ operation: () async throws -> T) async throws -> T {
        let fd = try acquire()
        defer { close(fd) }
        do { return try await operation() }
        catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch { throw UpdateSource.Failure(source, error.localizedDescription) }
    }
}

struct ComponentPackage: Sendable {
    static let resources = "Contents/Resources/Toolkit/tools"
    private static let releases = URL(string: "https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases")!
    let catalog: ComponentCatalog
    let zipDigest: String?
    var source: UpdateSource = .direct

    static func bundled(in app: URL = Bundle.main.bundleURL) -> Self? {
        let tools = app.appendingPathComponent(resources)
        guard FileManager.default.fileExists(atPath: tools.appendingPathComponent("install_elden_toolkit.sh").path),
              let data = try? Data(contentsOf: tools.appendingPathComponent("components.json")),
              let catalog = try? ComponentCatalog.decode(data)
        else { return nil }
        return Self(catalog: catalog, zipDigest: nil)
    }

    private static func zipName(_ tag: String) -> String {
        "EldenToolbox-\(tag)-macos-arm64.zip"
    }

    static func parseRelease(_ data: Data) throws -> Self {
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        let prefix = "# elden-components-v1 "
        let rows = lines.filter { $0.hasPrefix(prefix) }
        guard rows.count == 1, let row = rows.first else {
            throw UpdateError("线上发布包缺少组件版本记录。")
        }
        let catalog = try ComponentCatalog.decode(Data(row.dropFirst(prefix.count).utf8))
        let suffix = "  " + zipName(catalog.tag)
        let matches = lines.filter { $0.hasSuffix(suffix) }
        guard matches.count == 1, let digest = matches.first?.dropLast(suffix.count),
              digest.wholeMatch(of: #/[a-f0-9]{64}/#) != nil else {
            throw UpdateError("线上发布包缺少匹配的工具箱校验值。")
        }
        return Self(catalog: catalog, zipDigest: String(digest))
    }

    private static let mirrors = ["https://gh-proxy.org/", "https://wget.la/", "https://hk.gh-proxy.org/"]

    private static func fetch<T>(_ url: URL, load: (URL) async throws -> T) async throws -> T {
        let sources = [url] + mirrors.compactMap { URL(string: $0 + url.absoluteString) }
        var lastError: Error = UpdateError("没有可用的下载源。")
        for source in sources {
            try Task.checkCancellation()
            do {
                return try await load(source)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    fileprivate static func readMetadata(_ url: URL) async throws -> Data {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw UpdateError("无法获取组件更新清单。")
        }
        return data
    }

    // Both the selected source and the approved alternative failed. The
    // third-party proxy list requires separate consent, outside the file lock.
    @MainActor
    private static func withSources<T: Sendable>(
        _ preferred: UpdateSource,
        primary: (UpdateSource) async throws -> T,
        fallback: () async throws -> T
    ) async throws -> T {
        do {
            return try await preferred.retrying { source in
                try await DownloadSlot.transfer(source) { try await primary(source) }
            }
        } catch let error as UpdateSource.Failure {
            let alert = NSAlert()
            alert.messageText = "两个下载源都失败了，尝试备用线路？"
            alert.informativeText = error.localizedDescription + "\n将依次尝试 GitHub 指定版本和 " +
                mirrors.compactMap { URL(string: $0)?.host }.joined(separator: "、") + "。"
            alert.addButton(withTitle: "尝试备用线路")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
            return try await DownloadSlot.transfer(.direct, fallback)
        }
    }

    static func latest(selection: UpdateSource) async throws -> Self {
        let preferred = selection == .official ? UpdateSource.official : .direct
        return try await withSources(preferred) { source in
            if source == .official {
                let index = try await OfficialRelease.latest()
                return try await mirroredRelease(index: index, read: readMetadata)
            }
            let direct = releases.appendingPathComponent("latest/download/SHA256SUMS.txt")
            return try parseRelease(await readMetadata(direct))
        } fallback: {
            try await mirroredRelease(read: readMetadata)
        }
    }

    static func mirroredRelease(index: OfficialRelease? = nil, read: (URL) async throws -> Data) async throws -> Self {
        // The installer runs with admin rights. Anchor mirrored metadata in GitHub's release digest.
        struct Release: Decodable {
            struct Asset: Decodable { let name: String; let digest: String? }
            let tag_name: String
            let assets: [Asset]
        }
        let api = URL(string: "https://api.github.com/repos/chenyuhao0628/legion-y700-gen4-macos/releases/latest")!
        let info = try JSONDecoder().decode(Release.self, from: try await read(api))
        guard let digest = info.assets.first(where: { $0.name == "SHA256SUMS.txt" })?.digest else {
            throw UpdateError("官方发布记录缺少组件清单摘要。")
        }
        func verified(_ source: URL) async throws -> Self {
            let data = try await read(source)
            guard "sha256:" + sha256(data) == digest else { throw UpdateError("组件清单与官方摘要不一致。") }
            let package = try parseRelease(data)
            guard package.catalog.tag == info.tag_name else { throw UpdateError("组件清单版本不匹配。") }
            return package
        }
        if let index {
            let (url, sha) = try index.asset("SHA256SUMS.txt", tag: info.tag_name)
            guard "sha256:" + sha == digest else { throw UpdateError("官网组件清单与官方摘要不一致。") }
            var package = try await verified(url)
            package.source = .official
            return package
        }
        let pinned = releases.appendingPathComponent("download/\(info.tag_name)/SHA256SUMS.txt")
        return try await fetch(pinned, load: verified)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func verify(_ file: URL, digest: String) throws {
        guard try sha256(Data(contentsOf: file, options: .mappedIfSafe)) == digest else {
            throw UpdateError("工具箱校验失败，请重新检查组件更新。")
        }
    }

    private func download(to directory: URL, digest: String) async throws -> URL {
        let name = Self.zipName(catalog.tag)
        let url = Self.releases.appendingPathComponent("download/\(catalog.tag)/\(name)")
        func verified(_ source: URL) async throws -> URL {
            let (file, response) = try await URLSession.shared.download(for: URLRequest(url: source, timeoutInterval: 30))
            do {
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw UpdateError("工具箱下载失败，请稍后重试。")
                }
                try Self.verify(file, digest: digest)
                return file
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
        }
        let zip = try await Self.withSources(source) { selected in
            if selected == .official {
                let index = try await OfficialRelease.latest()
                return try await index.downloadZip(name, tag: catalog.tag, digest: digest)
            }
            return try await verified(url)
        } fallback: {
            try await Self.fetch(url, load: verified)
        }
        defer { try? FileManager.default.removeItem(at: zip) }
        return try unpack(zip, into: directory)
    }

    func unpack(_ zip: URL, into directory: URL) throws -> URL {
        let app = directory.appendingPathComponent("EldenToolbox.app")
        let result = ToolboxScanner.runCapture("/usr/bin/ditto", ["-x", "-k", zip.path, directory.path], timeoutSec: 60)
        guard result.0 == 0, Self.bundled(in: app)?.catalog == catalog else {
            throw UpdateError("解压失败或组件版本与清单不一致。")
        }
        return app
    }

    static func isIntact(_ app: URL) -> Bool {
        ToolboxScanner.runCapture("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path], timeoutSec: 30).0 == 0
    }

    static func command(script: String, codes: [ToolCode], installed: Bool, uninstall: Bool) -> String {
        let action = uninstall ? "uninstall" : (installed ? "update" : "install")
        let quoted = script.replacingOccurrences(of: "'", with: "'\\''")
        return "/bin/bash '\(quoted)' --yes --\(action) \(codes.map(\.rawValue).joined(separator: ","))"
    }

    func apply(_ tools: [ToolRecord], uninstall: Bool = false, aligning: Bool = false) async throws {
        guard let first = tools.first else { return }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        var app = Bundle.main.bundleURL
        let embedded = Self.bundled(in: app)?.catalog
        let outdated = !uninstall && tools.contains { embedded?.revisions[$0.id] != catalog.revisions[$0.id] }
        if outdated || embedded == nil || !Self.isIntact(app) {
            guard let zipDigest else { throw UpdateError("内置工具箱校验失败，请重新下载。") }
            app = try await download(to: temp, digest: zipDigest)
            guard Self.isIntact(app) else { throw UpdateError("下载的工具箱签名校验失败。") }
        }
        let script = app.appendingPathComponent(Self.resources + "/install_elden_toolkit.sh")
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw UpdateError("找不到工具箱内置安装脚本。")
        }
        let command = Self.command(script: script.path, codes: tools.map(\.code),
                                   installed: aligning || first.installed, uninstall: uninstall)
        let (ok, message) = ToolboxScanner.runAdminScript(shellCommand: command)
        if !ok { throw UpdateError(message) }
    }
}
