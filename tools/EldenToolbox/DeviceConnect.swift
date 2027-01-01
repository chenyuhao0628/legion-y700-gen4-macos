// SPDX-License-Identifier: BSD-2-Clause-Patent
import AppKit
import Security
import SwiftUI

enum TabletInspection {
    // The website indexes base releases only. Never upload local build suffixes.
    static func releaseTag(_ raw: String) -> String? {
        guard let match = raw.wholeMatch(of: #/(v[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}-elden)(?:-[A-Za-z0-9][A-Za-z0-9._-]*)?/#)
        else { return nil }
        return String(match.1)
    }

    static func capacityGB(_ bytes: Int) -> Int? {
        let gb = Double(bytes) / 1_000_000_000
        let tiers = [256, 512, 1024]
        return tiers.first { abs(gb - Double($0)) < Double($0) * 0.15 }
    }

    static func drivers(_ text: String) -> [String: String] {
        var result = [String: String]()
        for m in text.matches(of: #/org\.erhai\.driver\.([A-Za-z0-9]{1,40})\s+\(([0-9]+(?:\.[0-9]+){0,5})\)/#) {
            if result.count < 48 && m.2.count <= 32 { result[String(m.1)] = String(m.2) }
        }
        return result
    }
}

struct LinkSecret: Codable, Equatable {
    let token: String
    var region = ""
    var sharing = false
    var bound = false
    var pendingStop = false
    static func make() throws -> Self {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw UpdateError("无法创建设备凭证。")
        }
        let token = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return Self(token: token)
    }
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "live.0v0.elden.toolbox",
            kSecAttrAccount as String: "device-v1",
        ]
    }
    static func load() throws -> Self? {
        var q = query
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
            let value = try? JSONDecoder().decode(Self.self, from: data)
        else { throw UpdateError("无法读取设备授权，请检查钥匙串访问权限。") }
        return value
    }
    func save() throws {
        let data = try JSONEncoder().encode(self)
        let changes = [kSecValueData as String: data]
        var status = SecItemUpdate(Self.query as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            var q = Self.query
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw UpdateError("无法保存授权，请检查钥匙串。") }
    }

    // Only a successful transfer can retire the removal it initiated.
    mutating func prepareTransfer() -> Bool {
        let created = sharing && !pendingStop
        pendingStop = pendingStop || sharing
        sharing = false
        region = ""
        return created
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

enum EldenHardware {
    static func format(_ bytes: [UInt8]) throws -> String {
        guard bytes.count == 32, Set(bytes).count > 1 else { throw UpdateError("无效的硬件摘要。") }
        return "sm8750-v1-" + bytes.map { String(format: "%02x", $0) }.joined()
    }
}

enum Connection {
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.timeoutIntervalForRequest = 15
        return URLSession(configuration: c, delegate: NoRedirect(), delegateQueue: nil)
    }()
    struct Response: Decodable {
        var code, handle, challenge, label, error: String?
        var ok, pending, bound, transfer: Bool?
    }
    static func send(_ route: String, _ body: [String: Any], token: String? = nil) async throws -> Response {
        var req = URLRequest(url: URL(string: "https://elden.0v0.live/api/v1/toolbox/" + route)!)
        req.httpMethod = "POST"
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw UpdateError("官网暂不可用。") }
        return try decode(data, status: http.statusCode)
    }

    static func decode(_ data: Data, status: Int) throws -> Response {
        // A gateway, expired handle or rejected challenge can also return 401.
        // No HTTP response authorizes discarding the local credential or a pending stop.
        if status == 401 { throw UpdateError("授权验证失败，请重新连接。") }
        if status == 410 { throw UpdateError("配对码已失效，请重新配对。") }
        guard data.count < 8192,
            let reply = try? JSONDecoder().decode(Response.self, from: data)
        else { throw UpdateError("官网暂不可用。") }
        guard status == 200 else { throw UpdateError(reply.error ?? "连接失败，请稍后再试。") }
        return reply
    }

    static func approval(_ reply: Response) throws -> (challenge: String, label: String)? {
        if reply.error != nil { throw UpdateError("配对未获批准，请重新配对。") }
        if reply.pending == true { return nil }
        guard let challenge = reply.challenge, !challenge.isEmpty, let raw = reply.label else {
            throw UpdateError("配对响应不完整，请重新配对。")
        }
        let blocked = CharacterSet.controlCharacters.union(.newlines)
        let clean = String(raw.unicodeScalars.filter { !blocked.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { throw UpdateError("无法核对配对账户，请重新配对。") }
        // Keep the account ID at the end of a long nickname.
        let label = clean.count <= 64 ? clean : String(clean.prefix(47)) + "…" + clean.suffix(16)
        return (challenge, label)
    }

    static func manifest() -> (tag: String, kernel: String?)? {
        let file = URL(fileURLWithPath: "/opt/erhai/share/elden/prebuilt-manifest.json")
        guard let data = try? Data(contentsOf: file),
            let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            info["board"] as? String == "elden", (info["model"] as? String)?.split(separator: " ").last == "TB322FC",
            let raw = info["release_tag"] as? String, let tag = TabletInspection.releaseTag(raw)
        else { return nil }
        let archives = info["archives"] as? [String: [String: Any]]
        let digest = archives?["kernel"]?["sha256"] as? String
        return (tag, digest?.wholeMatch(of: #/[a-f0-9]{64}/#) != nil ? digest : nil)
    }
    static func hardware() throws -> String {
        var hash = [UInt8](repeating: 0, count: 32)
        var count = hash.count
        guard sysctlbyname("machdep.elden_hardware_v1", &hash, &count, nil, 0) == 0,
            count == 32, Set(hash).count > 1
        else {
            throw UpdateError("当前内核未提供硬件摘要，无法关联设备。请先更新系统。")
        }
        return try EldenHardware.format(hash)
    }
    @MainActor static func desktop(_ snap: ToolboxSnapshot) throws -> (tag: String, kernel: String?) {
        guard let installed = manifest(), snap.system.espLeaseReady,
            !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").isEmpty
        else {
            throw UpdateError("未核实 Elden 系统、ESP 服务或桌面状态，本次不同步。")
        }
        return installed
    }
    @MainActor static func report(_ snap: ToolboxSnapshot, _ link: LinkSecret) async throws -> [String: Any] {
        let installed = try desktop(snap)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var revisions: [String: String] = [:]
        revisions["kernel"] = installed.kernel
        for t in snap.tools where t.installed {
            if let rev = t.catalog?.revisions[t.code.rawValue] { revisions[t.code.rawValue] = rev }
        }
        let url = URL(fileURLWithPath: "/opt/erhai/share/elden/install.json")
        let receipt = (try? Data(contentsOf: url)).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }
        var fields: [String: Any] = ["installation": NSNull(), "mode": NSNull(), "capacity": NSNull()]
        if let id = receipt?["session"] as? String, UUID(uuidString: id) != nil,
            let mode = receipt?["mode"] as? String,
            ["install", "update", "reinstall-macos", "deep-clean-install"].contains(mode)
        {
            fields["installation"] = id.lowercased()
            fields["mode"] = mode
            if link.sharing, let target = receipt?["target"] as? String,
                let version = TabletInspection.releaseTag(target)
            {
                fields["receiptVersion"] = version
            }
        }
        if let bytes = receipt?["capacity"] as? Int, let tier = TabletInspection.capacityGB(bytes) {
            fields["capacity"] = tier
        }
        let (status, loaded) = await Task.detached {
            ToolboxScanner.runCapture("/usr/sbin/kextstat", ["-l"])
        }.value
        if status == 0 { fields["drivers"] = TabletInspection.drivers(loaded) }
        fields.merge([
            "hardware": try hardware(), "model": "TB322FC", "version": installed.tag, "desktop": true,
            "macos": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "components": revisions, "region": link.sharing ? link.region : "", "stats": link.sharing,
            "event": UUID().uuidString.lowercased(),
            "observed": Int64(Date().timeIntervalSince1970 * 1000),
        ]) { _, new in new }
        return fields
    }
}

struct DeviceConnect: View {
    let snap: ToolboxSnapshot
    @ObservedObject private var session = DeviceSession.shared
    private let areas = [
        ("east-asia", "东亚"), ("south-asia", "南亚"), ("se-asia", "东南亚"), ("west-asia", "西亚与中亚"),
        ("north-asia", "北亚"), ("europe", "欧洲"), ("africa", "非洲"), ("north-america", "北美洲"),
        ("south-america", "南美洲"), ("oceania", "大洋洲"),
    ]
    var body: some View {
        let link = session.link
        let busy = session.busy
        Form {
            Section("设备数据") {
                Text("Y700 四代 · " + (Connection.manifest()?.tag ?? "尚未核实系统版本"))
                Text("自愿分享站点专用硬件摘要、容量、系统和驱动包版本、组件修订及安装或升级事件（含目标版本）。匿名汇总长期保留，可与已同意上传的本次安装诊断关联。原始硬件 ID 不离开设备。")
                    .foregroundStyle(.secondary)
                if link?.sharing == true {
                    Text("已参与统计 · " + (areas.first { $0.0 == link?.region }?.1 ?? "未提供大区"))
                    Button("停止分享") { session.run { try await session.share(false, snap) } }.disabled(busy)
                } else {
                    Picker("大区（选填）", selection: $session.region) {
                        Text("不提供").tag("")
                        ForEach(areas, id: \.0) { Text($0.1).tag($0.0) }
                    }.disabled(busy)
                    if link?.pendingStop == true {
                        Button("重试移除统计记录") { session.run { try await session.share(false, snap) } }.disabled(busy)
                    }
                    Button("同意参与统计（无需登录）") { session.run { try await session.share(true, snap) } }.disabled(busy)
                }
            }
            Section("我的设备") {
                Text("绑定后另向个人账户同步设备与版本信息。打开此页时同步，授权有效期 90 天。")
                if let current = link, current.bound {
                    Button("解除账户绑定") {
                        session.run {
                            _ = try await Connection.send("disconnect", [:], token: current.token)
                            try session.update(current) { $0.bound = false }
                            session.status = "已解绑，统计偏好未更改。"
                        }
                    }.disabled(busy)
                }
                Button(link?.bound == true ? "切换账户" : "连接 Elden 账户") { session.run { try await session.pair(snap) } }.disabled(busy)
                if let link, link.bound || link.sharing {
                    Button("立即同步") { session.run { try await session.sync(link, snap) } }.disabled(busy)
                }
                if !session.code.isEmpty {
                    Text(session.code).font(.title.monospaced()).textSelection(.enabled)
                    Link("在官网输入配对码", destination: URL(string: "https://elden.0v0.live/account/hardware")!)
                    Button("取消配对") { session.cancelPairing() }
                }
                if !session.status.isEmpty { Text(session.status).foregroundStyle(.secondary) }
            }
        }.formStyle(.grouped).navigationTitle("我的设备")
            .task { session.open(snap) }
    }
}

// Navigation can recreate the view while a request is still in flight.
@MainActor
final class DeviceSession: ObservableObject {
    static let shared = DeviceSession(load: LinkSecret.load, save: { try $0.save() })
    private let load: () throws -> LinkSecret?
    private let save: (LinkSecret) throws -> Void

    init(load: @escaping () throws -> LinkSecret?, save: @escaping (LinkSecret) throws -> Void) {
        self.load = load
        self.save = save
    }

    @Published private(set) var link: LinkSecret?
    @Published var code = ""
    @Published var status = ""
    @Published var region = ""
    @Published private(set) var busy = false
    private var operation: Task<Void, Never>?

    func cancelPairing() {
        guard !code.isEmpty else { return }
        code = ""
        operation?.cancel()
    }

    func open(_ snap: ToolboxSnapshot) {
        guard !busy else { return }
        do {
            link = try load()
            region = link?.region ?? ""
            if let link, link.bound || link.sharing { run { try await self.sync(link, snap) } }
        } catch {
            link = nil
            status = error.localizedDescription
        }
    }

    func run(_ task: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        operation = Task {
            defer {
                operation = nil
                busy = false
                code = ""
            }
            do { try await task() } catch {
                link = try? load()
                status = Task.isCancelled ? "已取消。" : error.localizedDescription
            }
        }
    }

    private func current(_ expected: LinkSecret) throws -> LinkSecret {
        guard let value = try load(), value.token == expected.token else {
            throw UpdateError("设备凭证已更改，请重新打开此页。")
        }
        return value
    }

    @discardableResult
    func update(_ expected: LinkSecret, _ change: (inout LinkSecret) -> Void) throws -> LinkSecret {
        let latest = try current(expected)
        var value = latest
        change(&value)
        if value != latest { try save(value) }
        link = value
        if value.sharing || latest.sharing { region = value.region }
        return value
    }

    private func credential(_ snap: ToolboxSnapshot) async throws -> LinkSecret {
        _ = try Connection.desktop(snap)
        let hardware = try Connection.hardware()
        let value: LinkSecret
        if let stored = try load() {
            value = stored
        } else {
            value = try LinkSecret.make()
            try save(value)
        }
        link = value
        _ = try await Connection.send("enroll", ["hardware": hardware], token: value.token)
        return value
    }

    func share(_ enabled: Bool, _ snap: ToolboxSnapshot) async throws {
        if enabled {
            let value = try await credential(snap)
            _ = try await Connection.send("start", [:], token: value.token)
            let saved = try update(value) {
                $0.sharing = true
                $0.pendingStop = false
                $0.region = region
            }
            try await sync(saved, snap)
        } else if let value = link {
            try update(value) {
                $0.sharing = false
                $0.pendingStop = true
                $0.region = ""
            }
            _ = try await Connection.send("stop", [:], token: value.token)
            try update(value) { $0.pendingStop = false }
            status = "已停止分享。"
        }
    }

    func sync(_ value: LinkSecret, _ snap: ToolboxSnapshot) async throws {
        let fields = try await Connection.report(snap, value)
        guard try current(value) == value else { throw UpdateError("设备授权已更改，请重新同步。") }
        let result = try await Connection.send("sync", fields, token: value.token)
        guard result.ok == true else { throw UpdateError("同步未完成。") }
        let saved = try update(value) {
            if $0.bound == value.bound { $0.bound = result.bound == true }
        }
        status = value.bound && !saved.bound ? "账户授权已过期或已撤销。" : "已同步。"
    }

    func confirm(_ value: LinkSecret, transfer: Bool, send: () async throws -> Void) async throws -> LinkSecret {
        var createdStop = false
        if transfer {
            try update(value) { createdStop = $0.prepareTransfer() }
        }
        try await send()
        return try update(value) {
            $0.bound = true
            if createdStop { $0.pendingStop = false }
        }
    }

    func pair(_ snap: ToolboxSnapshot) async throws {
        let value = try await credential(snap)
        let request = try await Connection.send("pair", [:], token: value.token)
        guard let pin = request.code, let handle = request.handle else { throw UpdateError("无法获取配对码。") }
        code = pin
        status = "请在 5 分钟内确认授权。"
        for _ in 0..<60 {
            try await Task.sleep(for: .seconds(5))
            let reply = try await Connection.send("exchange", ["handle": handle], token: value.token)
            try Task.checkCancellation()
            guard let (challenge, label) = try Connection.approval(reply) else { continue }
            code = ""
            let transfer = reply.transfer == true
            let alert = NSAlert()
            alert.messageText = transfer ? "确认将平板转移到新账户？" : "确认关联此账户？"
            alert.informativeText = "账户：\(label)\n" + (transfer ? "原账户将停止接收数据。新账户不继承原记录，统计需重新选择。" : "请核对账户后确认。")
            alert.addButton(withTitle: "确认").keyEquivalent = "\r"
            alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
            guard alert.runModal() == .alertFirstButtonReturn else {
                status = "已取消。"
                return
            }
            let saved = try await confirm(value, transfer: transfer) {
                let reply = try await Connection.send("confirm", ["handle": handle, "challenge": challenge], token: value.token)
                guard reply.ok == true else { throw UpdateError("配对尚未确认，请重试。") }
            }
            try await sync(saved, snap)
            return
        }
        throw UpdateError("配对已过期，请重试。")
    }
}
