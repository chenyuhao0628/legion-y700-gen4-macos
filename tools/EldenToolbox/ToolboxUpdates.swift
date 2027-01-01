// SPDX-License-Identifier: BSD-2-Clause-Patent
import AppKit
import CryptoKit
import Foundation

enum EldenAppBundle {
    static var url: URL {
        if let idx = CommandLine.arguments.firstIndex(of: "--bundle-path"),
           idx + 1 < CommandLine.arguments.count {
            return URL(fileURLWithPath: CommandLine.arguments[idx + 1])
        }
        let main = Bundle.main.bundleURL
        if main.lastPathComponent == "Helpers",
           main.deletingLastPathComponent().lastPathComponent == "Contents",
           main.deletingLastPathComponent().deletingLastPathComponent().pathExtension == "app" {
            return main.deletingLastPathComponent().deletingLastPathComponent()
        }
        return main
    }

    static var isHostedByCenter: Bool {
        CommandLine.arguments.contains("--hosted-by-center") || url.lastPathComponent == "EldenCenter.app"
    }
}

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
        let fm = FileManager.default
        let centerAppURL = root.appendingPathComponent("Applications/EldenCenter.app")
        let centerInstalled = fm.isExecutableFile(atPath: centerAppURL.appendingPathComponent("Contents/MacOS/EldenCenter").path)
        let centerCatalogPath = "Applications/EldenCenter.app/\(ComponentPackage.resources)/components.json"

        let candidatePaths: [String]
        if centerInstalled {
            switch code {
            case .toolbox:
                candidatePaths = [
                    centerCatalogPath,
                    "Library/Application Support/org.elden.Toolbox/Receipts/center.json",
                    "Applications/EldenToolbox.app/\(ComponentPackage.resources)/components.json",
                ]
            case .status, .keyboard:
                candidatePaths = [
                    "Library/Application Support/org.elden.Toolbox/Receipts/center.json",
                    centerCatalogPath,
                    "Library/Application Support/org.elden.Toolbox/Receipts/\(code.rawValue).json",
                ]
            default:
                candidatePaths = ["Library/Application Support/org.elden.Toolbox/Receipts/\(code.rawValue).json"]
            }
        } else {
            candidatePaths = [
                code == .toolbox
                    ? "Applications/EldenToolbox.app/\(ComponentPackage.resources)/components.json"
                    : "Library/Application Support/org.elden.Toolbox/Receipts/\(code.rawValue).json"
            ]
        }

        var loaded: ComponentCatalog?
        for rel in candidatePaths {
            if let data = try? Data(contentsOf: root.appendingPathComponent(rel)),
               let decoded = try? decode(data) {
                loaded = decoded
                break
            }
        }
        guard let catalog = loaded else { return }
        tool.catalog = catalog
        if !tool.installed {
            tool.installed = true
            tool.needsRepair = true
            tool.detail = "保留了安装记录，缺少主程序"
        }

        if centerInstalled {
            let hostedInCenterApp = (code == .toolbox || code == .status || code == .keyboard)
                || (code == .unlock && fm.isExecutableFile(atPath: centerAppURL.appendingPathComponent("Contents/Helpers/EldenUnlock").path))
            if code == .toolbox && !ComponentPackage.isIntact(centerAppURL) {
                tool.needsRepair = true
            }
            if !hostedInCenterApp, let digest = catalog.executables?[tool.id] {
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
                if code == .status && path.hasPrefix("Applications/EldenStatus.app/") {
                    continue
                }
                if code == .keyboard && path == "Applications/EldenKeyboard.app/Contents/Resources/Pinyin.txt" {
                    let centerPinyin = centerAppURL.appendingPathComponent("Contents/Resources/Pinyin.txt")
                    if (try? ComponentPackage.verify(centerPinyin, digest: digest)) == nil {
                        tool.needsRepair = true
                        break
                    }
                    continue
                }
                if (try? ComponentPackage.verify(root.appendingPathComponent(path), digest: digest)) == nil {
                    tool.needsRepair = true
                    break
                }
            }
            return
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
        guard let old = tool.catalog else { return tool.requiresRepair ? .repair : .unknown }
        if old.isNewer(than: self) && old.revisions[tool.id] != revisions[tool.id] { return .newer }
        if tool.requiresRepair { return .repair }
        return old.revisions[tool.id] == revisions[tool.id] ? .current : .update
    }
}

struct AlignmentPlan {
    let changes: [ToolRecord]
    let newer: [ToolRecord]

    init(_ snapshot: ToolboxSnapshot, target: ComponentCatalog) {
        self.init(snapshot.tools, target: target, initializeCenter: snapshot.system.initializeCenter,
                  centerInstalled: snapshot.legacyResidue.unifiedCenterInstalled)
    }

    init(_ tools: [ToolRecord], target: ComponentCatalog, initializeCenter: Bool = false, centerInstalled: Bool = false) {
        let selected = tools.filter { tool in
            switch target.status(for: tool) {
            case .missing: return initializeCenter || tool.code == .toolbox || (!centerInstalled && tool.code == .ota)
            case .repair, .update, .unknown: return true
            case .current: return initializeCenter && tool.code == .status
            case .newer: return false
            }
        }
        // Replace the running app only after its installer has finished all other work.
        changes = selected.filter { $0.code != .toolbox } + selected.filter { $0.code == .toolbox }
        newer = tools.filter { target.status(for: $0) == .newer }
    }

    var summary: String {
        var parts = [String]()
        for (verb, tools) in [("安装", changes.filter { !$0.installed }),
                              ("修复", changes.filter { $0.installed && $0.requiresRepair }),
                              ("更新", changes.filter { $0.installed && !$0.requiresRepair })] where !tools.isEmpty {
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
        let size: Int?
    }
    struct Index: Decodable {
        let releases: [OfficialRelease]

        static func load(read: (URL) async throws -> Data) async throws -> Self {
            try JSONDecoder().decode(Self.self, from: try await read(OfficialRelease.indexURL))
        }

        func release(_ tag: String) throws -> OfficialRelease {
            guard let found = releases.first(where: { $0.tag == tag }) else {
                throw UpdateError("官网镜像尚未同步 \(tag)。")
            }
            return found
        }
    }
    static let origin = "https://elden.0v0.live"
    static let indexURL = URL(string: origin + "/api/v1/downloads/manifest")!
    let tag: String
    let assets: [Asset]?
    var prerelease: Bool?
    var published: String?
    var draft: Bool?

    func asset(_ name: String, tag requested: String? = nil, digest expected: String? = nil) throws -> (URL, String) {
        guard tag.wholeMatch(of: #/v[0-9]+(?:\.[0-9]+)*-elden/#) != nil,
              requested == nil || requested == tag,
              let asset = assets?.first(where: { $0.name == name }),
              let size = asset.size, (1...(2 << 30)).contains(size),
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
        guard let size = assets?.first(where: { $0.name == name })?.size, (1...(2 << 30)).contains(size) else {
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

    static func latest(matchingTag: String) async throws -> Self {
        try await Index.load(read: ComponentPackage.readMetadata).release(matchingTag)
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
    var centerZipDigest: String? = nil
    var source: UpdateSource = .direct
    var activeMirrorLabel: String? = nil

    static func bundled(in app: URL = EldenAppBundle.url) -> Self? {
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

    private static func centerZipName(_ tag: String) -> String {
        "EldenCenter-\(tag)-macos-arm64.zip"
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
        let centerSuffix = "  " + centerZipName(catalog.tag)
        let centerMatches = lines.filter { $0.hasSuffix(centerSuffix) }
        let centerDigest: String?
        if centerMatches.count == 1,
           let d = centerMatches.first?.dropLast(centerSuffix.count),
           d.wholeMatch(of: #/[a-f0-9]{64}/#) != nil {
            centerDigest = String(d)
        } else {
            centerDigest = nil
        }
        return Self(catalog: catalog, zipDigest: String(digest), centerZipDigest: centerDigest)
    }

    private static let mirrors = ["https://hk.gh-proxy.org/", "https://gh-proxy.org/", "https://wget.la/"]

    private static func mirrorDisplayName(for url: URL) -> String {
        guard let host = url.host?.lowercased() else { return "自动择优" }
        if host.contains("0v0.live") { return "官网公益站" }
        if host == "github.com" { return "GitHub 直连" }
        return "加速源（\(host)）"
    }

    private static func fetch<T>(_ url: URL, preferDirect: Bool = true, load: (URL) async throws -> T) async throws -> T {
        let proxyURLs = mirrors.compactMap { URL(string: $0 + url.absoluteString) }
        let sources = preferDirect ? ([url] + proxyURLs) : (proxyURLs + [url])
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
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw UpdateError("无法获取组件更新清单。")
        }
        return data
    }

    static func latest(selection: UpdateSource, includePrerelease: Bool = UpdateSource.includePrerelease) async throws -> Self {
        // Metadata check only reads remote manifests into memory and writes nothing to
        // ~/Library/Caches/EldenSelfUpdate, so it must not acquire the exclusive download lock
        // (otherwise toggling Pre-release collides with elden-self-update --check-only).
        do {
            return try await resolveLatestMultiSource(selection: selection, includePrerelease: includePrerelease, read: readMetadata)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw UpdateSource.Failure(selection, error.localizedDescription)
        }
    }

    struct ReleaseAsset: Decodable { let name: String; let digest: String? }
    struct ReleaseInfo: Decodable {
        let tag_name: String
        let draft: Bool?
        let prerelease: Bool?
        let published_at: String?
        let assets: [ReleaseAsset]

        private static func version(_ tag: String) -> [Int] {
            var parts = tag.dropFirst().dropLast(6).split(separator: ".").compactMap { Int($0) }
            while parts.last == 0 { parts.removeLast() }
            return parts
        }

        // An intervening stable hotfix must not hide the newer preview from
        // users who opted in. Match the website and the OTA system picker.
        static func includingPreviews(_ list: [Self]) -> Self? {
            let published = list.filter {
                $0.draft != true && $0.tag_name.wholeMatch(of: #/v[0-9]+(?:\.[0-9]+)*-elden/#) != nil
            }.sorted { ($0.published_at ?? "") > ($1.published_at ?? "") }
            let stable = published.first { $0.prerelease != true }
            return published.first { item in
                guard item.prerelease == true else { return false }
                guard let stable else { return true }
                return version(stable.tag_name).lexicographicallyPrecedes(version(item.tag_name))
            } ?? stable
        }

        // Mirror rows are hints only. The returned release and its digests always come from GitHub.
        static func publicRelease(
            mirror: OfficialRelease.Index?, read: (URL) async throws -> Data
        ) async throws -> Self? {
            let url = URL(string: api.absoluteString + "?per_page=10")!
            guard let page = try await metadata([Self].self, url: url, read: read) else { return nil }
            let current = includingPreviews(page)
            guard let mirror else { return current }
            let hints = mirror.releases.compactMap { row -> Self? in
                guard let preview = row.prerelease else { return nil }
                return Self(tag_name: row.tag, draft: row.draft, prerelease: preview, published_at: row.published, assets: [])
            }
            guard let tag = includingPreviews(hints)?.tag_name,
                  !page.contains(where: { $0.tag_name == tag }) else { return current }
            if let current, version(tag).lexicographicallyPrecedes(version(current.tag_name)) { return current }

            let detailURL = api.appendingPathComponent("tags/\(tag)")
            guard let detail = try await metadata(Self.self, url: detailURL, read: read),
                  detail.tag_name == tag, detail.draft != true else { return current }
            return includingPreviews([detail] + page)
        }
    }

    private static let api = URL(string: "https://api.github.com/repos/chenyuhao0628/legion-y700-gen4-macos/releases")!

    private static func metadata<T: Decodable>(
        _ type: T.Type, url: URL, read: (URL) async throws -> Data
    ) async throws -> T? {
        do {
            return try JSONDecoder().decode(type, from: try await read(url))
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
            return nil
        }
    }

    static func resolveLatestMultiSource(
        selection: UpdateSource, includePrerelease: Bool, read: (URL) async throws -> Data
    ) async throws -> Self {
        let mirror = selection == .direct ? nil : try await metadata(
            OfficialRelease.Index.self, url: OfficialRelease.indexURL, read: read
        )
        let releaseInfo: ReleaseInfo?
        if includePrerelease {
            releaseInfo = try await ReleaseInfo.publicRelease(mirror: mirror, read: read)
        } else {
            releaseInfo = try await metadata(ReleaseInfo.self, url: api.appendingPathComponent("latest"), read: read)
        }

        guard let info = releaseInfo,
              let digest = info.assets.first(where: { $0.name == "SHA256SUMS.txt" })?.digest else {
            // API unreachable/rate-limited: try direct latest if formal release
            if !includePrerelease {
                let direct = releases.appendingPathComponent("latest/download/SHA256SUMS.txt")
                var pkg = try parseRelease(await read(direct))
                pkg.source = .direct
                pkg.activeMirrorLabel = "GitHub 直连"
                return pkg
            }
            throw UpdateError("无法连接 GitHub API 获取版本摘要，已自动保留本机内置组件清单。")
        }

        func verified(_ url: URL, sourceKind: UpdateSource) async throws -> Self {
            let data = try await read(url)
            guard "sha256:" + sha256(data) == digest else {
                throw UpdateError("组件清单与官方摘要不一致。")
            }
            var package = try parseRelease(data)
            guard package.catalog.tag == info.tag_name else {
                throw UpdateError("组件清单版本不匹配。")
            }
            package.source = sourceKind
            package.activeMirrorLabel = mirrorDisplayName(for: url)
            return package
        }

        let pinned = releases.appendingPathComponent("download/\(info.tag_name)/SHA256SUMS.txt")
        var errors: [String] = []

        func tryOfficial() async -> Self? {
            do {
                let index = selection == .direct ? try await OfficialRelease.Index.load(read: read) : mirror
                guard let release = try index?.release(info.tag_name) else { return nil }
                let (url, sha) = try release.asset("SHA256SUMS.txt", tag: info.tag_name)
                guard "sha256:" + sha == digest else { return nil }
                return try await verified(url, sourceKind: .official)
            } catch {
                errors.append("官网公益站: \(error.localizedDescription)")
                return nil
            }
        }

        func tryMirrors(preferDirect: Bool) async -> Self? {
            do {
                return try await fetch(pinned, preferDirect: preferDirect) { url in
                    let kind: UpdateSource = (url.host == "github.com") ? .direct : .configured
                    return try await verified(url, sourceKind: kind)
                }
            } catch {
                errors.append("加速源/直连: \(error.localizedDescription)")
                return nil
            }
        }

        if selection == .direct {
            if let pkg = try? await verified(pinned, sourceKind: .direct) { return pkg }
            if let pkg = await tryOfficial() { return pkg }
            if let pkg = await tryMirrors(preferDirect: false) { return pkg }
        } else {
            // .configured ("自动择优") and .official ("官网公益站"):
            // Try official mirror first (if it carries this tag), then seamlessly fail over across 3 proxies + GitHub direct.
            if let pkg = await tryOfficial() { return pkg }
            if let pkg = await tryMirrors(preferDirect: false) { return pkg }
        }

        throw UpdateError("所有下载源均暂不可用（\(errors.joined(separator: "；"))）。")
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func verify(_ file: URL, digest: String) throws {
        guard try sha256(Data(contentsOf: file, options: .mappedIfSafe)) == digest else {
            throw UpdateError("工具箱校验失败，请重新检查组件更新。")
        }
    }

    private func download(to directory: URL, preferCenter: Bool) async throws -> URL {
        let useCenter = preferCenter && centerZipDigest != nil
        let name = useCenter ? Self.centerZipName(catalog.tag) : Self.zipName(catalog.tag)
        guard let digest = useCenter ? centerZipDigest : zipDigest else {
            throw UpdateError("内置工具箱校验失败，请重新下载。")
        }
        let url = Self.releases.appendingPathComponent("download/\(catalog.tag)/\(name)")
        func verified(_ sourceURL: URL) async throws -> URL {
            let (file, response) = try await URLSession.shared.download(for: URLRequest(url: sourceURL, timeoutInterval: 45))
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
        let zip: URL = try await DownloadSlot.transfer(source) {
            if source == .direct {
                if let file = try? await verified(url) { return file }
                if let index = try? await OfficialRelease.latest(matchingTag: catalog.tag),
                   let file = try? await index.downloadZip(name, tag: catalog.tag, digest: digest) {
                    return file
                }
                return try await Self.fetch(url, preferDirect: false, load: verified)
            }
            // .configured ("自动择优") / .official ("官网公益站"):
            // Try official mirror first (if it carries this tag/asset), then auto-failover across 3 proxies + direct.
            if let index = try? await OfficialRelease.latest(matchingTag: catalog.tag),
               let file = try? await index.downloadZip(name, tag: catalog.tag, digest: digest) {
                return file
            }
            return try await Self.fetch(url, preferDirect: false, load: verified)
        }
        defer { try? FileManager.default.removeItem(at: zip) }
        return try unpack(zip, into: directory, appName: useCenter ? "EldenCenter.app" : "EldenToolbox.app")
    }

    func unpack(_ zip: URL, into directory: URL, appName: String = "EldenToolbox.app") throws -> URL {
        let app = directory.appendingPathComponent(appName)
        let result = ToolboxScanner.runCapture("/usr/bin/ditto", ["-x", "-k", zip.path, directory.path], timeoutSec: 60)
        guard result.0 == 0, Self.bundled(in: app)?.catalog == catalog else {
            throw UpdateError("解压失败或组件版本与清单不一致。")
        }
        return app
    }

    static func isIntact(_ app: URL) -> Bool {
        ToolboxScanner.runCapture("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path], timeoutSec: 30).0 == 0
    }

    static func command(script: String, codes: [ToolCode], installed: Bool, uninstall: Bool, unifiedCenter: Bool = false) -> String {
        let action = uninstall ? "uninstall" : (installed ? "update" : "install")
        let quoted = script.replacingOccurrences(of: "'", with: "'\\''")
        let items: [String]
        if unifiedCenter && !uninstall {
            let centerHosted: Set<ToolCode> = [.toolbox, .status, .keyboard]
            var nonCenter: [String] = []
            var needsCenter = false
            for code in codes {
                if centerHosted.contains(code) {
                    needsCenter = true
                } else {
                    nonCenter.append(code.rawValue)
                }
            }
            if needsCenter { nonCenter.append("center") }
            items = nonCenter
        } else {
            items = codes.map(\.rawValue)
        }
        return "/bin/bash '\(quoted)' --yes --\(action) \(items.joined(separator: ","))"
    }

    static func shouldUseUnifiedCenter(
        hostedByCenter: Bool,
        centerZipDigest: String?,
        bundledHasCenter: Bool = false,
        codes: [ToolCode],
        uninstall: Bool,
        aligning: Bool
    ) -> Bool {
        if uninstall { return false }
        if hostedByCenter { return true }
        guard centerZipDigest != nil || bundledHasCenter else { return false }
        let centerHosted: Set<ToolCode> = [.toolbox, .status, .keyboard]
        return aligning || codes.contains(where: { centerHosted.contains($0) })
    }

    static let legacyInstallerMessage = "此版本的工具包无法保留现有自启设置并修复后台服务。请下载新版 EldenCenter，打开「组件与自启」重试。"

    static func supportsRepair(_ script: String) -> Bool {
        guard let source = try? String(contentsOfFile: script, encoding: .utf8) else { return false }
        return source.contains("--install|--repair|--update)")
    }

    static func planShellCommand(
        script: String,
        tools: [ToolRecord],
        uninstall: Bool,
        unifiedCenter: Bool = false,
        initializeCenter: Bool = false
    ) throws -> String {
        if uninstall {
            return command(script: script, codes: tools.map(\.code), installed: false, uninstall: true)
        }
        let hosted: Set<ToolCode> = [.toolbox, .status, .keyboard]
        let center = tools.filter { unifiedCenter && hosted.contains($0.code) }
        var batches: [String: [String]] = [:]
        for tool in tools where !unifiedCenter || !hosted.contains(tool.code) {
            let action = !tool.installed ? "install" : (tool.requiresRepair ? "repair" : "update")
            batches[action, default: []].append(tool.id)
        }

        // One invocation lets the script finish all batches before reporting service failures.
        // Replacing the host must come last, including mixed install/repair/update plans.
        var actions = ["install", "repair", "update"]
        if !center.isEmpty {
            let repair = center.contains { !$0.installed || $0.requiresRepair }
            let action = initializeCenter ? "install" : (repair ? "repair" : "update")
            batches[action, default: []].append("center")
            actions.removeAll { $0 == action }
            actions.append(action)
        }
        let quoted = script.replacingOccurrences(of: "'", with: "'\\''")
        let prefix = "/bin/bash '\(quoted)' --yes"
        let flags = actions.compactMap { action -> String? in
            guard let items = batches[action] else { return nil }
            return "--\(action) \(items.joined(separator: ","))"
        }
        if !supportsRepair(script) {
            guard batches["repair"] == nil else { throw UpdateError(legacyInstallerMessage) }
            return flags.map { prefix + " " + $0 }.joined(separator: " && ")
        }
        return prefix + " " + flags.joined(separator: " ")
    }

    func apply(_ tools: [ToolRecord], uninstall: Bool = false, aligning: Bool = false, initializeCenter: Bool = false) async throws {
        guard !tools.isEmpty else { return }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let codes = tools.map(\.code)
        var app = EldenAppBundle.url
        let bundledHasCenter = FileManager.default.isExecutableFile(
            atPath: app.appendingPathComponent(Self.resources + "/EldenCenter/EldenCenter.app/Contents/MacOS/EldenCenter").path
        )
        let unifiedCenter = Self.shouldUseUnifiedCenter(
            hostedByCenter: EldenAppBundle.isHostedByCenter,
            centerZipDigest: centerZipDigest,
            bundledHasCenter: bundledHasCenter,
            codes: codes,
            uninstall: uninstall,
            aligning: aligning
        )
        let migratingFromLegacy = unifiedCenter && !EldenAppBundle.isHostedByCenter
        let embedded = Self.bundled(in: app)?.catalog
        let outdated = !uninstall && tools.contains { embedded?.revisions[$0.id] != catalog.revisions[$0.id] }
        let needsMigrationDownload = migratingFromLegacy && (centerZipDigest != nil || !bundledHasCenter)
        if needsMigrationDownload || outdated || embedded == nil || !Self.isIntact(app) {
            app = try await download(to: temp, preferCenter: unifiedCenter)
            guard Self.isIntact(app) else { throw UpdateError("下载的工具箱签名校验失败。") }
        }
        let script = app.appendingPathComponent(Self.resources + "/install_elden_toolkit.sh")
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw UpdateError("找不到工具箱内置安装脚本。")
        }
        let centerInstalledOnDisk = FileManager.default.fileExists(atPath: "/Applications/EldenCenter.app")
        let command = try Self.planShellCommand(
            script: script.path,
            tools: tools,
            uninstall: uninstall,
            unifiedCenter: unifiedCenter,
            initializeCenter: initializeCenter || !centerInstalledOnDisk
        )
        let (ok, message) = ToolboxScanner.runAdminScript(shellCommand: command)
        if !ok { throw UpdateError(message) }
    }
}
