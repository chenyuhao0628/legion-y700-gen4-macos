// SPDX-License-Identifier: BSD-2-Clause-Patent
import Foundation
import CryptoKit
import SwiftUI

enum SpeechFailure: String, LocalizedError {
    case missing = "请先下载语音包"
    case corrupt = "校验失败，请重新下载"
    case microphone = "请允许麦克风访问"
    case capture = "麦克风不可用"
    case silence = "未听清，请重试"
    case model = "无法加载语音包"
    case focus = "请重新点选输入框"
    case timeout = "录音已超时"
    case access = "请开启辅助功能"
    var errorDescription: String? { rawValue }
}

struct SpeechPack: Identifiable {
    let file: String
    let languages: [String]
    let bytes: Int
    let download: Int
    let sha256: String
    var id: String { file }
    static let vad = all.first { $0.file == "silero_vad.onnx" }!
    static let lid = all.first { $0.file == "tinylid.bin" }!
    static let models = all.filter { !$0.languages.isEmpty }
    static let recommended = [vad, lid, model("zh-Hans")!, model("en")!]
    static let directory = URL.applicationSupportDirectory.appending(path: "Elden/TinyASR/c2e03f26")
    static func model(_ code: String) -> Self? { models.first { $0.languages.contains(code) } }
    static func required(_ code: String) -> [Self] {
        if code == "auto" { return recommended }
        guard let model = model(code) else { return [] }
        return [vad, model]
    }
    static func name(_ code: String) -> String {
        switch code {
        case "auto": return "中英文自动识别"
        case "zh-Hans": return "中文（简体）"
        case "zh-Hant": return "中文（繁體）"
        case "yue": return "粤语"
        default:
            let name = Locale(identifier: "zh_CN").localizedString(forIdentifier: code) ?? code
            return code.count > 3 ? "\(name) · \(code)" : name
        }
    }
    var title: String {
        if self.id == Self.vad.id { return "语音活动检测" }
        if self.id == Self.lid.id { return "语言识别" }
        if languages.count > 4 { return Self.name(languages[0]) + "等 " + String(languages.count) + " 项" }
        return languages.map(Self.name).joined(separator: "、")
    }
    func url(_ root: URL) -> URL { root.appending(path: file) }
    func installed(_ root: URL) -> Bool {
        (try? url(root).resourceValues(forKeys: [.fileSizeKey]).fileSize) == bytes
    }
    func verify(_ data: Data) throws {
        guard data.count == bytes,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256
        else { throw SpeechFailure.corrupt }
    }
    func read(_ root: URL) throws -> Data {
        guard installed(root) else { throw SpeechFailure.missing }
        let data = try Data(contentsOf: url(root))
        try verify(data)
        return data
    }
    // gzread also accepts responses transparently decompressed by a proxy.
    func install(_ source: URL, root: URL) throws {
        guard let stream = gzopen(source.path, "rb") else { throw SpeechFailure.corrupt }
        defer { gzclose(stream) }
        var data = Data(count: bytes)
        let count = data.withUnsafeMutableBytes { gzread(stream, $0.baseAddress, UInt32(bytes)) }
        guard count == bytes, gzgetc(stream) == -1, gzeof(stream) != 0 else { throw SpeechFailure.corrupt }
        try verify(data)
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try data.write(to: url(root), options: .atomic)
    }
    var downloadURLs: [URL] {
        let hosts = ["https://elden.0v0.live/downloads/tinyasr/\(sha256)/",
                     "https://dkaraush.github.io/tinyasr/models/",
                     "https://raw.githubusercontent.com/dkaraush/tinyasr/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/models/"]
        return hosts.compactMap { URL(string: $0 + file + ".gz") }
    }
    func fetch(root: URL, downloadFile: (URLRequest) async throws -> (URL, URLResponse) = {
        try await URLSession.shared.download(for: $0)
    }) async throws {
        let sources = downloadURLs
        for source in sources {
            try Task.checkCancellation()
            do {
                var request = URLRequest(url: source)
                // Limit idle time on fallback-capable sources, not total transfer time.
                if source != sources.last { request.timeoutInterval = 15 }
                let (temp, response) = try await downloadFile(request)
                defer { try? FileManager.default.removeItem(at: temp) }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                try install(temp, root: root)
                return
            } catch {
                try Task.checkCancellation()
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                if source == sources.last { throw error }
            }
        }
    }
}

@MainActor final class SpeechDownloads: ObservableObject {
    static let shared = SpeechDownloads()
    @Published private(set) var installed = Set<String>()
    @Published private(set) var status = ""
    @Published private(set) var busy = false
    private var job: Task<Void, Never>?
    init() { refresh() }
    func refresh() {
        installed = Set(SpeechPack.all.filter { $0.installed(SpeechPack.directory) }.map(\.id))
    }
    func ready(_ code: String) -> Bool {
        let packs = SpeechPack.required(code)
        return !packs.isEmpty && packs.allSatisfy { installed.contains($0.id) }
    }
    func cancel() { job?.cancel() }
    func download(_ packs: [SpeechPack], repair: Bool = false) {
        guard !busy else { return }
        busy = true
        job = Task {
            defer { busy = false; job = nil; refresh() }
            do {
                for (i, pack) in packs.enumerated() {
                    try Task.checkCancellation()
                    status = "\(i+1)/\(packs.count) · " + pack.title
                    if !repair && pack.installed(SpeechPack.directory) { continue }
                    try await pack.fetch(root: SpeechPack.directory)
                    refresh()
                }
                status = "下载完成"
            } catch {
                status = Task.isCancelled || error is CancellationError ? "已取消" : "下载失败 · " + error.localizedDescription
            }
        }
    }
}

struct SpeechPackPicker: View {
    @Binding var language: String
    @ObservedObject private var store = SpeechDownloads.shared
    @State private var extra = "yue"
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("推荐下载中文和英文 · 约 76 MB").font(.headline)
            Text("按住录音，松开后在本机识别。自动模式每次选择一种语言。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                let ready = store.ready("auto")
                Button(ready ? "重新下载中英文" : "下载中英文") {
                    store.download(SpeechPack.recommended, repair: ready)
                }.disabled(store.busy)
                if store.busy {
                    ProgressView().controlSize(.small)
                    Button("取消下载") { store.cancel() }
                }
                Text(store.status).font(.caption).lineLimit(2)
            }
            HStack {
                Picker("更多语言", selection: $extra) {
                    ForEach(SpeechPack.models) { pack in
                        ForEach(pack.languages, id: \.self) { code in
                            Text(SpeechPack.name(code) + (store.ready(code) ? " ✓" : "")).tag(code)
                        }
                    }
                }
                if let model = SpeechPack.model(extra) {
                    let ready = store.ready(extra)
                    Button((ready ? "重新下载" : "下载") + " · \(model.download / 1_000_000) MB") {
                        store.download(SpeechPack.required(extra), repair: ready)
                    }.disabled(store.busy)
                }
            }
            Picker("识别语言", selection: $language) {
                let options = ["auto"] + SpeechPack.models.flatMap(\.languages)
                ForEach(options.filter { store.ready($0) || language == $0 }, id: \.self) { code in
                    Text(SpeechPack.name(code) + (store.ready(code) ? "" : "（未下载）")).tag(code)
                }
            }
            if !store.ready(language) {
                Text("请下载所需语音包，或选择已下载的语言。").font(.caption).foregroundStyle(.secondary)
            }
        }.onAppear { store.refresh() }
    }
}
