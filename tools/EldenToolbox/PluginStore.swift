// SPDX-License-Identifier: BSD-2-Clause-Patent
import Foundation

struct PluginStore {
    typealias Fetch = @Sendable (URL) async throws -> Data
    struct Listing: Codable, Sendable, Identifiable {
        let feedName: String
        let item: EldenStoreCatalogItem
        var id: String { item.id.lowercased() }
    }

    struct Snapshot: Codable, Sendable {
        var fetchedAt = Date()
        var listings: [Listing] = []
        var failures: [String] = []
    }

    private struct SearchPage: Decodable {
        struct Repository: Decodable { let full_name: String }
        let items: [Repository]
        let total_count: Int
        let incomplete_results: Bool
    }

    enum FetchError: Error { case invalid, rateLimited }
    let cacheDir: URL
    let fetch: Fetch

    init(cacheDir: URL = EldenPluginPaths.userAppSupportDir.appendingPathComponent("StoreCache"),
         fetch: Fetch? = nil) {
        self.cacheDir = cacheDir
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        config.httpAdditionalHeaders = ["User-Agent": "EldenCenter-PluginStore"]
        let session = URLSession(configuration: config)
        self.fetch = fetch ?? { url in
            let (bytes, response) = try await session.bytes(from: url)
            guard let http = response as? HTTPURLResponse, http.url?.scheme == "https" else { throw FetchError.invalid }
            if [403, 429].contains(http.statusCode) { throw FetchError.rateLimited }
            guard http.statusCode == 200 else { throw FetchError.invalid }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 2_097_152 else { throw FetchError.invalid }
                data.append(byte)
            }
            return data
        }
    }

    static func valid(_ item: EldenStoreCatalogItem) -> Bool {
        guard let hash = item.sha256, hash.count == 64, hash.allSatisfy(\.isHexDigit),
              let url = URL(string: item.downloadURL), url.scheme == "https", url.host != nil,
              !item.id.lowercased().hasPrefix(EldenPluginPaths.builtinNamespacePrefix) else { return false }
        let manifest = EldenPluginManifest(apiVersion: 2, id: item.id, name: item.name, version: item.version,
            kind: item.kind, slot: item.slot, payload: "payload.json",
            entrypoint: item.parsedKind.executesCode ? "plugin" : nil,
            capabilities: item.capabilities ?? [], minHostVersion: item.minHostVersion)
        return (try? manifest.validateSchema().get()) != nil && manifest.compatibilityIssue == nil
    }

    static func matches(_ item: EldenStoreCatalogItem, repository: String) -> Bool {
        valid(item) && item.id == "io.github." + repository.lowercased().replacingOccurrences(of: "/", with: ".")
            && item.version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil
            && item.downloadURL == "https://github.com/\(repository)/releases/download/v\(item.version)/plugin.eldenpack"
            && (item.mirrorURLs ?? []).isEmpty
    }

    private func github(previous: Snapshot?) async throws -> Snapshot {
        var names = Set<String>()
        var incomplete = false
        for page in 1...10 {
            try Task.checkCancellation()
            let url = URL(string: "https://api.github.com/search/repositories?q=topic%3Aelden-plugin+is%3Apublic+archived%3Afalse+fork%3Atrue&sort=updated&per_page=100&page=\(page)")!
            let results = try JSONDecoder().decode(SearchPage.self, from: await fetch(url))
            for repo in results.items {
                if repo.full_name.range(of: #"^[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+$"#, options: .regularExpression) != nil {
                    names.insert(repo.full_name)
                }
            }
            incomplete = incomplete || results.incomplete_results || results.total_count > 1000
            if page * 100 >= results.total_count || results.items.isEmpty { break }
        }
        let repositories = names.sorted()
        var result = Snapshot()
        let old = previous?.listings ?? []
        if incomplete {
            result.listings = old.filter { !names.contains($0.feedName) }
            result.failures.append("GitHub 搜索结果不完整")
        }
        for start in stride(from: 0, to: repositories.count, by: 6) {
            try Task.checkCancellation()
            await withTaskGroup(of: (String, EldenStoreCatalogItem?).self) { group in
                for name in repositories[start..<min(start + 6, repositories.count)] {
                    group.addTask {
                        let url = URL(string: "https://github.com/\(name)/releases/latest/download/elden-plugin.json")!
                        guard let data = try? await fetch(url),
                              let item = try? JSONDecoder().decode(EldenStoreCatalogItem.self, from: data),
                              Self.matches(item, repository: name) else { return (name, nil) }
                        return (name, item)
                    }
                }
                for await (name, item) in group {
                    if let item {
                        result.listings.append(Listing(feedName: name, item: item))
                    } else if let last = old.first(where: { $0.feedName == name }) {
                        result.listings.append(last)
                        result.failures.append(name)
                    }
                }
            }
        }
        result.listings.sort { $0.id < $1.id }
        return result
    }

    private func catalog(_ data: Data, name: String) throws -> [Listing] {
        let catalog = try JSONDecoder().decode(EldenStoreCatalog.self, from: data)
        guard catalog.schemaVersion == 2 else { throw FetchError.invalid }
        let items = catalog.items.filter(Self.valid)
        if !catalog.items.isEmpty && items.isEmpty { throw FetchError.invalid }
        return items.map { Listing(feedName: name, item: $0) }
    }

    private func loadFeed(_ feed: EldenPluginFeedSource) async throws -> Snapshot {
        var failure: Error = FetchError.invalid
        for url in EldenPluginFeedURLResolver.feedURLs(feed) {
            try Task.checkCancellation()
            do {
                return Snapshot(listings: try catalog(await fetch(url), name: feed.name))
            } catch {
                failure = error
            }
        }
        throw failure
    }

    private func refresh(_ feed: EldenPluginFeedSource?, force: Bool) async -> Snapshot {
        let key = EldenPluginDiscovery.sha256Hex(of: Data((feed?.url ?? "github-v1").utf8))
        let file = cacheDir.appendingPathComponent(key + ".json")
        let prior = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
        if !force, let prior, Date().timeIntervalSince(prior.fetchedAt) < 1800 { return prior }
        do {
            let result: Snapshot
            if let feed {
                result = try await loadFeed(feed)
            } else {
                result = try await github(previous: prior)
            }
            try Task.checkCancellation()
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            try? JSONEncoder().encode(result).write(to: file, options: .atomic)
            return result
        } catch {
            let name = feed?.name ?? "GitHub"
            let message = (error as? FetchError) == .rateLimited ? name + " 请求限流" : name
            return Snapshot(listings: prior?.listings ?? [], failures: [message])
        }
    }

    func load(_ store: EldenPluginFeedStore, force: Bool) async -> Snapshot {
        let feeds = store.feeds.filter(\.enabled).sorted { $0.isOfficial && !$1.isOfficial }
        let sources: [EldenPluginFeedSource?] = feeds.map(Optional.some) + (store.githubEnabled ? [nil] : [])
        var results = Array(repeating: Snapshot(), count: sources.count)
        await withTaskGroup(of: (Int, Snapshot).self) { group in
            for (index, feed) in sources.enumerated() {
                group.addTask { (index, await refresh(feed, force: force)) }
            }
            for await (index, result) in group { results[index] = result }
        }
        var seen = Set<String>()
        let listings = results.flatMap(\.listings).filter {
            !$0.id.hasPrefix("com.elden.example.") && seen.insert($0.id).inserted
        }
        return Snapshot(listings: listings, failures: results.flatMap(\.failures))
    }
}
