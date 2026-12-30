// SPDX-License-Identifier: BSD-2-Clause-Patent
// elden-shader-warmup — Clean-room, low-priority, 2-strike crash-quarantined Metal/CoreImage/WindowServer
// pipeline cache warmup & wake cache preloader for Legion Y700 Gen 4 (TB322FC / elden / TurnipMetal).
//
// Design adapted from tiann/iDroid (docs/gpu/pipeline-precompile.md, #3853, #5366, #5145/#5402)
// for Apple's native TurnipMetal + MTLCompilerService stack:
//   1. Narrow cache key: hashes only TurnipMetal.bundle/Contents/Resources/compiler.identity
//      + macOS build version (kernel-only BOOT.BIN OTA updates never trigger a re-warm).
//   2. 2-strike crash quarantine (#3853): writes `current` before each warmup stage and removes it
//      after; a single interrupted/crashed run records strike 1 and allows one retry, while a
//      second crash on the same stage writes it to `quarantine` permanently until
//      `--reset-quarantine` or a compiler identity change.
//   3. Topology & wide-color coverage (#5366): pre-warms triangle, line, point topologies and
//      BGRA10_XR/RGBA16F wide-color pipelines in addition to framebuffer-fetch, compute, CoreImage,
//      and WindowServer glass materials.
//   4. Wake cache preload (#5145/#5402): `--preload-caches` issues bounded F_RDADVISE +
//      MADV_WILLNEED hints on the user's hottest Metal shader cache files after wake.
//   5. Throttled execution: runs at nice 10 + QOS_CLASS_BACKGROUND so foreground frames
//      and user compiles always take precedence.
//   6. Zero proprietary blobs: exercises only public Metal, CoreImage, and AppKit APIs.

import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import CryptoKit
import Darwin
import Foundation
import Metal

// MARK: - Narrow Cache Key & Crash-Quarantine Ledger (Unit-Testable Core)

enum DesktopWarmup {
    static let stage = "coreimage.rounded-p3"
    // Admit at most one small offscreen pass after the standard stages. An
    // in-flight driver compile is synchronous and must run to completion.
    static func allowed(elapsed: Double, lowPower: Bool, thermal: ProcessInfo.ThermalState) -> Bool {
        elapsed < 5.0 && !lowPower && (thermal == .nominal || thermal == .fair)
    }
}

struct WarmupState: Codable, Equatable {
    var cacheKey: String
    var completedAt: Double
    var completedStages: [String]
    var skippedStages: [String]
}

struct WarmupProgress: Equatable {
    var state: String   // idle | running | done | stopped
    var done: Int
    var total: Int
    var skipped: Int

    var line: String { "\(state) \(done) \(total) \(skipped)\n" }
}

struct CrashRecoveryResult: Equatable {
    var stage: String
    var strikes: Int
    var quarantined: Bool
}

struct ShaderWarmupLedger {
    static let defaultMaxCrashStrikes = 2

    let dir: URL
    let maxCrashStrikes: Int

    init(dir: URL, maxCrashStrikes: Int = defaultMaxCrashStrikes) {
        self.dir = dir
        self.maxCrashStrikes = max(1, maxCrashStrikes)
    }

    var stateURL: URL { dir.appendingPathComponent("state.json") }
    var attemptedKeyURL: URL { dir.appendingPathComponent("attempted_key") }
    var currentURL: URL { dir.appendingPathComponent("current") }
    var strikesURL: URL { dir.appendingPathComponent("crash_strikes.json") }
    var quarantineURL: URL { dir.appendingPathComponent("quarantine") }
    var progressURL: URL { dir.appendingPathComponent("progress") }
    var forceURL: URL { dir.appendingPathComponent("force") }
    var lockURL: URL { dir.appendingPathComponent("run.lock") }

    static func computeCacheKey(compilerIdentityData: Data?, osBuild: String) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("elden-shader-warmup-v2\n".utf8))
        if let id = compilerIdentityData, !id.isEmpty {
            hasher.update(data: id)
        } else {
            hasher.update(data: Data("no-compiler-identity".utf8))
        }
        hasher.update(data: Data("\n".utf8))
        hasher.update(data: Data(osBuild.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func ensureDir() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func loadState() -> WarmupState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(WarmupState.self, from: data)
    }

    func saveState(_ state: WarmupState) throws {
        try ensureDir()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(state)
        try data.write(to: stateURL, options: .atomic)
    }

    func loadQuarantine() -> Set<String> {
        guard let text = try? String(contentsOf: quarantineURL, encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    func appendQuarantine(_ stage: String) throws {
        try ensureDir()
        var set = loadQuarantine()
        set.insert(stage)
        let body = set.sorted().joined(separator: "\n") + "\n"
        try body.write(to: quarantineURL, atomically: true, encoding: .utf8)
    }

    func loadAttemptedKey() -> String? {
        guard let raw = try? String(contentsOf: attemptedKeyURL, encoding: .utf8) else { return nil }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    func saveAttemptedKey(_ key: String) throws {
        try ensureDir()
        try (key + "\n").write(to: attemptedKeyURL, atomically: true, encoding: .utf8)
    }

    func loadCrashStrikes() -> [String: Int] {
        guard let data = try? Data(contentsOf: strikesURL),
              let decoded = try? JSONDecoder().decode([String: Int].self, from: data) else {
            return [:]
        }
        return decoded.filter { !$0.key.isEmpty && $0.value > 0 }
    }

    func saveCrashStrikes(_ strikes: [String: Int]) throws {
        try ensureDir()
        if strikes.isEmpty {
            try? FileManager.default.removeItem(at: strikesURL)
            return
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(strikes)
        try data.write(to: strikesURL, options: .atomic)
    }

    func clearCrashStrike(for stage: String) {
        var strikes = loadCrashStrikes()
        guard strikes.removeValue(forKey: stage) != nil else { return }
        try? saveCrashStrikes(strikes)
    }

    func clearQuarantine() {
        try? FileManager.default.removeItem(at: quarantineURL)
        try? FileManager.default.removeItem(at: strikesURL)
        try? FileManager.default.removeItem(at: currentURL)
    }

    /// Acquire a non-blocking exclusive advisory lock on `run.lock` so a concurrent invocation
    /// never treats another active warmup process's `current` marker as a crash.
    func tryAcquireRunLock() throws -> Int32? {
        try ensureDir()
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            close(fd)
            if err == EWOULDBLOCK || err == EAGAIN {
                return nil
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        return fd
    }

    func releaseRunLock(_ fd: Int32) {
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    /// Explicit `--reset-quarantine`: clear quarantine/crash markers AND remove `state.json`
    /// so subsequent normal runs re-warm previously skipped stages without needing `--force`.
    @discardableResult
    func resetQuarantine() -> Bool {
        guard let lockFD = (try? tryAcquireRunLock()) ?? nil else { return false }
        defer { releaseRunLock(lockFD) }
        clearQuarantine()
        try? FileManager.default.removeItem(at: stateURL)
        return true
    }

    /// 2-strike crash recovery (iDroid #3853): if a previous process ended while executing
    /// a stage, `current` remains on disk. Increment its strike count BEFORE removing `current`;
    /// allow one retry on strike 1 (protects against an unrelated reboot/SIGTERM), and permanently
    /// quarantine on strike >= `maxCrashStrikes`.
    @discardableResult
    func recoverCrashMarker() throws -> CrashRecoveryResult? {
        guard let raw = try? String(contentsOf: currentURL, encoding: .utf8) else { return nil }
        let stage = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stage.isEmpty else {
            try? FileManager.default.removeItem(at: currentURL)
            return nil
        }
        var strikes = loadCrashStrikes()
        let count = (strikes[stage] ?? 0) + 1
        let quarantined = count >= maxCrashStrikes
        if quarantined {
            try appendQuarantine(stage)
            strikes.removeValue(forKey: stage)
        } else {
            strikes[stage] = count
        }
        try saveCrashStrikes(strikes)
        try? FileManager.default.removeItem(at: currentURL)
        return CrashRecoveryResult(stage: stage, strikes: count, quarantined: quarantined)
    }

    func beginStage(_ stage: String) throws {
        try ensureDir()
        try (stage + "\n").write(to: currentURL, atomically: true, encoding: .utf8)
    }

    func endStage() {
        try? FileManager.default.removeItem(at: currentURL)
    }

    func writeProgress(_ progress: WarmupProgress) {
        try? ensureDir()
        try? progress.line.write(to: progressURL, atomically: true, encoding: .utf8)
    }

    func shouldRun(cacheKey: String, forceFlag: Bool) -> Bool {
        if forceFlag || FileManager.default.fileExists(atPath: forceURL.path) {
            return true
        }
        guard let prev = loadState() else { return true }
        return prev.cacheKey != cacheKey
    }

    func consumeForceFile() {
        try? FileManager.default.removeItem(at: forceURL)
    }

    func runAll(
        cacheKey: String,
        stages: [String],
        force: Bool,
        now: () -> Double = { Date().timeIntervalSince1970 },
        execute: (String) throws -> Bool
    ) throws -> (ran: Bool, completed: [String], skipped: [String], quarantined: String?, recovery: CrashRecoveryResult?) {
        guard let lockFD = try tryAcquireRunLock() else {
            let prev = loadState()
            return (false, prev?.completedStages ?? [], prev?.skippedStages ?? [], nil, nil)
        }
        defer { releaseRunLock(lockFD) }

        let prev = loadState()
        let lastAttemptedKey = loadAttemptedKey() ?? prev?.cacheKey
        if let lastAttemptedKey, lastAttemptedKey != cacheKey {
            // Compiler identity changed since the last attempt: clear old quarantine once so
            // the updated compiler retries previously failing stages. Persist `attempted_key`
            // BEFORE recoverCrashMarker() and stage execution so a crash on the first run
            // after an upgrade is tracked on the second run instead of retrying forever.
            clearQuarantine()
        }
        if lastAttemptedKey != cacheKey {
            try saveAttemptedKey(cacheKey)
        }
        let recovery = try recoverCrashMarker()
        let newlyQuarantined = recovery?.quarantined == true ? recovery?.stage : nil
        guard shouldRun(cacheKey: cacheKey, forceFlag: force) else {
            let done = prev?.completedStages.count ?? 0
            let skipped = prev?.skippedStages.count ?? 0
            writeProgress(WarmupProgress(state: "idle", done: done, total: done + skipped, skipped: skipped))
            return (false, prev?.completedStages ?? [], prev?.skippedStages ?? [], newlyQuarantined, recovery)
        }

        let quarantinedSet = loadQuarantine()
        var completed: [String] = []
        var skipped: [String] = []
        writeProgress(WarmupProgress(state: "running", done: 0, total: stages.count, skipped: 0))

        for stage in stages {
            if quarantinedSet.contains(stage) {
                skipped.append(stage)
                writeProgress(WarmupProgress(state: "running", done: completed.count, total: stages.count, skipped: skipped.count))
                continue
            }
            try beginStage(stage)
            var ok = false
            do {
                ok = try execute(stage)
            } catch {
                ok = false
            }
            endStage()
            if ok {
                clearCrashStrike(for: stage)
                completed.append(stage)
            } else {
                skipped.append(stage)
            }
            writeProgress(WarmupProgress(state: "running", done: completed.count, total: stages.count, skipped: skipped.count))
        }

        consumeForceFile()
        try saveState(WarmupState(
            cacheKey: cacheKey,
            completedAt: now(),
            completedStages: completed,
            skippedStages: skipped
        ))
        writeProgress(WarmupProgress(state: "done", done: completed.count, total: stages.count, skipped: skipped.count))
        return (true, completed, skipped, newlyQuarantined, recovery)
    }
}

struct ShaderCachePreloader {
    struct PreloadStats: Equatable {
        var files: Int = 0
        var bytes: Int64 = 0
    }

    static let defaultMaxTotalBytes: Int64 = 32 * 1024 * 1024
    static let defaultMaxFileBytes: Int64 = 16 * 1024 * 1024
    static let defaultMaxFiles = 64
    static let mmapThresholdBytes: Int64 = 4 * 1024 * 1024

    static func defaultMetalCacheRoots() -> [URL] {
        var roots: [URL] = []
        let len = confstr(_CS_DARWIN_USER_CACHE_DIR, nil, 0)
        if len > 0 {
            var buf = [CChar](repeating: 0, count: len)
            if confstr(_CS_DARWIN_USER_CACHE_DIR, &buf, len) > 0 {
                let userCache = URL(fileURLWithPath: String(cString: buf), isDirectory: true)
                roots.append(userCache.appendingPathComponent("com.apple.metal", isDirectory: true))
                roots.append(userCache.appendingPathComponent("com.apple.metalfe", isDirectory: true))
            }
        }
        let homeCaches = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches", isDirectory: true)
        roots.append(homeCaches.appendingPathComponent("com.apple.metal", isDirectory: true))
        roots.append(homeCaches.appendingPathComponent("org.elden.shader-warmup", isDirectory: true))
        return roots
    }

    /// Enumerate regular, non-symlink cache files sorted newest-modified first, bounded by
    /// file size, total byte budget, and file count (iDroid #5145/#5402 wake preload).
    static func candidateFiles(
        in roots: [URL],
        maxTotalBytes: Int64 = defaultMaxTotalBytes,
        maxFileBytes: Int64 = defaultMaxFileBytes,
        maxFiles: Int = defaultMaxFiles
    ) -> [(url: URL, size: Int64)] {
        guard maxTotalBytes > 0, maxFileBytes > 0, maxFiles > 0 else { return [] }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        var seen = Set<String>()
        var found: [(url: URL, size: Int64, mtime: Double)] = []

        for root in roots {
            let resolvedRoot = root.standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resolvedRoot.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            // Reject symlink root directories.
            var rootStat = stat()
            guard lstat(resolvedRoot.path, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else {
                continue
            }
            guard let en = fm.enumerator(
                at: resolvedRoot,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            for case let fileURL as URL in en {
                let path = fileURL.path
                guard seen.insert(path).inserted else { continue }
                guard let vals = try? fileURL.resourceValues(forKeys: Set(keys)),
                      vals.isSymbolicLink != true,
                      vals.isRegularFile == true,
                      let sz = vals.fileSize, sz > 0 else { continue }
                let size64 = Int64(sz)
                guard size64 <= maxFileBytes else { continue }
                let mtime = vals.contentModificationDate?.timeIntervalSince1970 ?? 0
                found.append((url: fileURL, size: size64, mtime: mtime))
            }
        }

        found.sort { a, b in
            if a.mtime != b.mtime { return a.mtime > b.mtime }
            return a.url.path < b.url.path
        }

        var selected: [(url: URL, size: Int64)] = []
        var totalBytes: Int64 = 0
        for item in found {
            if selected.count >= maxFiles { break }
            if totalBytes + item.size > maxTotalBytes { continue }
            selected.append((url: item.url, size: item.size))
            totalBytes += item.size
        }
        return selected
    }

    @discardableResult
    static func preload(
        roots: [URL] = defaultMetalCacheRoots(),
        maxTotalBytes: Int64 = defaultMaxTotalBytes,
        maxFileBytes: Int64 = defaultMaxFileBytes,
        maxFiles: Int = defaultMaxFiles
    ) -> PreloadStats {
        let items = candidateFiles(
            in: roots,
            maxTotalBytes: maxTotalBytes,
            maxFileBytes: maxFileBytes,
            maxFiles: maxFiles
        )
        var stats = PreloadStats()
        for item in items {
            let remaining = maxTotalBytes - stats.bytes
            guard remaining > 0 else { break }
            let fd = open(item.url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_size > 0,
                  Int64(st.st_size) <= maxFileBytes else { continue }
            let size = Int64(st.st_size)
            guard size <= remaining else { continue }
            var rad = radvisory(ra_offset: 0, ra_count: Int32(min(size, Int64(Int32.max))))
            _ = fcntl(fd, F_RDADVISE, &rad)
            if size <= mmapThresholdBytes {
                if let ptr = mmap(nil, Int(size), PROT_READ, MAP_PRIVATE, fd, 0), ptr != MAP_FAILED {
                    _ = madvise(ptr, Int(size), MADV_WILLNEED)
                    _ = munmap(ptr, Int(size))
                }
            }
            stats.files += 1
            stats.bytes += size
        }
        return stats
    }
}

// MARK: - Main Entrypoint

private let kCompilerIdentityPath = "/System/Library/Extensions/TurnipMetal.bundle/Contents/Resources/compiler.identity"

private func readOsBuildVersion() -> String {
    var sz = 0
    guard sysctlbyname("kern.osversion", nil, &sz, nil, 0) == 0, sz > 0 else { return "unknown" }
    var buf = [CChar](repeating: 0, count: sz)
    guard sysctlbyname("kern.osversion", &buf, &sz, nil, 0) == 0 else { return "unknown" }
    return String(cString: buf)
}

private func isOnConsoleAquaSession() -> Bool {
    guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    let onConsole = dict[kCGSessionOnConsoleKey as String] as? Bool ?? false
    let loginDone = dict[kCGSessionLoginDoneKey as String] as? Bool ?? false
    return onConsole && loginDone
}

private func warmMetalRender(device: MTLDevice, includeFramebufferFetch: Bool) -> Bool {
    let source: String
    if includeFramebufferFetch {
        source = """
        #include <metal_stdlib>
        using namespace metal;
        struct VOut { float4 pos [[position]]; float2 uv; };
        vertex VOut vs_main(uint vid [[vertex_id]]) {
            float2 p[3] = { float2(-1,-1), float2(3,-1), float2(-1,3) };
            VOut o; o.pos = float4(p[vid], 0, 1); o.uv = p[vid] * 0.5 + 0.5; return o;
        }
        fragment half4 fs_fetch(VOut in [[stage_in]], half4 dst [[color(0)]]) {
            half4 src = half4(half(in.uv.x), half(in.uv.y), 0.5h, 0.5h);
            return src * 0.5h + dst * 0.5h;
        }
        """
    } else {
        source = """
        #include <metal_stdlib>
        using namespace metal;
        struct VOut { float4 pos [[position]]; float2 uv; };
        vertex VOut vs_main(uint vid [[vertex_id]]) {
            float2 p[3] = { float2(-1,-1), float2(3,-1), float2(-1,3) };
            VOut o; o.pos = float4(p[vid], 0, 1); o.uv = p[vid] * 0.5 + 0.5; return o;
        }
        fragment half4 fs_plain(VOut in [[stage_in]]) {
            return half4(half(in.uv.x), half(in.uv.y), 0.25h, 1.0h);
        }
        """
    }
    guard let lib = try? device.makeLibrary(source: source, options: nil),
          let vs = lib.makeFunction(name: "vs_main"),
          let fs = lib.makeFunction(name: includeFramebufferFetch ? "fs_fetch" : "fs_plain") else {
        return false
    }
    let desc = MTLRenderPipelineDescriptor()
    desc.vertexFunction = vs
    desc.fragmentFunction = fs
    desc.colorAttachments[0].pixelFormat = .bgra8Unorm
    desc.colorAttachments[0].isBlendingEnabled = !includeFramebufferFetch
    desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
    desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
    guard let pso = try? device.makeRenderPipelineState(descriptor: desc),
          let queue = device.makeCommandQueue() else { return false }
    let tdesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 64, height: 64, mipmapped: false)
    tdesc.usage = [.renderTarget, .shaderRead]
    tdesc.storageMode = .private
    guard let tex = device.makeTexture(descriptor: tdesc),
          let cb = queue.makeCommandBuffer() else { return false }
    let rp = MTLRenderPassDescriptor()
    rp.colorAttachments[0].texture = tex
    rp.colorAttachments[0].loadAction = .clear
    rp.colorAttachments[0].storeAction = .store
    guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return false }
    enc.setRenderPipelineState(pso)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()
    return cb.status == .completed
}

private func warmMetalPrimitiveTopologies(device: MTLDevice) -> Bool {
    // Pre-warm LINE and POINT primitive topologies (iDroid #5366) to avoid synchronous
    // encode-time pipeline creation stalls on first UI vector/particle draw.
    let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct VLine {
        float4 pos [[position]];
        half4 color;
    };
    struct VPoint {
        float4 pos [[position]];
        float pointSize [[point_size]];
        half4 color;
    };
    vertex VLine vs_line(uint vid [[vertex_id]]) {
        float2 p[4] = { float2(-0.5,-0.5), float2(0.5,-0.5), float2(-0.5,0.5), float2(0.5,0.5) };
        VLine o;
        o.pos = float4(p[vid & 3], 0, 1);
        o.color = half4(0.8h, 0.6h, 0.4h, 0.75h);
        return o;
    }
    vertex VPoint vs_point(uint vid [[vertex_id]]) {
        float2 p[4] = { float2(-0.5,-0.5), float2(0.5,-0.5), float2(-0.5,0.5), float2(0.5,0.5) };
        VPoint o;
        o.pos = float4(p[vid & 3], 0, 1);
        o.pointSize = 2.0;
        o.color = half4(0.4h, 0.7h, 0.9h, 0.75h);
        return o;
    }
    fragment half4 fs_prim(VLine in [[stage_in]]) {
        return in.color;
    }
    """
    guard let lib = try? device.makeLibrary(source: source, options: nil),
          let vsLine = lib.makeFunction(name: "vs_line"),
          let vsPoint = lib.makeFunction(name: "vs_point"),
          let fs = lib.makeFunction(name: "fs_prim"),
          let queue = device.makeCommandQueue() else { return false }

    let tdesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 64, height: 64, mipmapped: false)
    tdesc.usage = [.renderTarget, .shaderRead]
    tdesc.storageMode = .private
    guard let tex = device.makeTexture(descriptor: tdesc) else { return false }

    var psos: [(MTLRenderPipelineState, MTLPrimitiveType, Int)] = []
    for (vs, primType, count) in [
        (vsLine, MTLPrimitiveType.line, 4),
        (vsPoint, MTLPrimitiveType.point, 4),
    ] {
        for blend in [false, true] {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vs
            desc.fragmentFunction = fs
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            desc.colorAttachments[0].isBlendingEnabled = blend
            desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            guard let pso = try? device.makeRenderPipelineState(descriptor: desc) else { return false }
            psos.append((pso, primType, count))
        }
    }

    guard let cb = queue.makeCommandBuffer() else { return false }
    let rp = MTLRenderPassDescriptor()
    rp.colorAttachments[0].texture = tex
    rp.colorAttachments[0].loadAction = .clear
    rp.colorAttachments[0].storeAction = .store
    guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return false }
    for (pso, primType, count) in psos {
        enc.setRenderPipelineState(pso)
        enc.drawPrimitives(type: primType, vertexStart: 0, vertexCount: count)
    }
    enc.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()
    return cb.status == .completed
}

private func warmMetalWideColor(device: MTLDevice) -> Bool {
    // Pre-warm wide-color XR10 / RGBA16F render pipelines used by CoreAnimation glass & EDR layers.
    let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct VOut { float4 pos [[position]]; float2 uv; };
    vertex VOut vs_xr(uint vid [[vertex_id]]) {
        float2 p[3] = { float2(-1,-1), float2(3,-1), float2(-1,3) };
        VOut o; o.pos = float4(p[vid], 0, 1); o.uv = p[vid] * 0.5 + 0.5; return o;
    }
    fragment half4 fs_xr(VOut in [[stage_in]]) {
        return half4(half(in.uv.x), half(in.uv.y), 0.5h, 0.85h);
    }
    """
    guard let lib = try? device.makeLibrary(source: source, options: nil),
          let vs = lib.makeFunction(name: "vs_xr"),
          let fs = lib.makeFunction(name: "fs_xr"),
          let queue = device.makeCommandQueue() else { return false }

    var anySucceeded = false
    for fmt in [MTLPixelFormat.bgra10_xr, MTLPixelFormat.rgba16Float] {
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vs
        desc.fragmentFunction = fs
        desc.colorAttachments[0].pixelFormat = fmt
        desc.colorAttachments[0].isBlendingEnabled = true
        desc.colorAttachments[0].sourceRGBBlendFactor = .one
        desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        guard let pso = try? device.makeRenderPipelineState(descriptor: desc) else { continue }
        let tdesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: 64, height: 64, mipmapped: false)
        tdesc.usage = [.renderTarget, .shaderRead]
        tdesc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: tdesc),
              let cb = queue.makeCommandBuffer() else { continue }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = tex
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { continue }
        enc.setRenderPipelineState(pso)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if cb.status == .completed { anySucceeded = true }
    }
    return anySucceeded
}

private func warmMetalCompute(device: MTLDevice) -> Bool {
    let source = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void cs_blur(texture2d<half, access::read> src [[texture(0)]],
                        texture2d<half, access::write> dst [[texture(1)]],
                        uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
        half4 acc = src.read(gid) * 0.5h;
        acc += src.read(uint2(min(gid.x + 1, src.get_width() - 1), gid.y)) * 0.25h;
        acc += src.read(uint2(gid.x, min(gid.y + 1, src.get_height() - 1))) * 0.25h;
        dst.write(acc, gid);
    }
    """
    guard let lib = try? device.makeLibrary(source: source, options: nil),
          let fn = lib.makeFunction(name: "cs_blur"),
          let pso = try? device.makeComputePipelineState(function: fn),
          let queue = device.makeCommandQueue() else { return false }
    let tdesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 64, height: 64, mipmapped: false)
    tdesc.usage = [.shaderRead, .shaderWrite]
    tdesc.storageMode = .private
    guard let src = device.makeTexture(descriptor: tdesc),
          let dst = device.makeTexture(descriptor: tdesc),
          let cb = queue.makeCommandBuffer(),
          let enc = cb.makeComputeCommandEncoder() else { return false }
    enc.setComputePipelineState(pso)
    enc.setTexture(src, index: 0)
    enc.setTexture(dst, index: 1)
    enc.dispatchThreads(MTLSize(width: 64, height: 64, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
    enc.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()
    return cb.status == .completed
}

private func warmCoreImage(device: MTLDevice) -> Bool {
    let ctx = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
    let base = CIImage(color: CIColor(red: 0.2, green: 0.4, blue: 0.7, alpha: 0.9))
        .cropped(to: CGRect(x: 0, y: 0, width: 128, height: 128))
    let blurred = base.applyingGaussianBlur(sigma: 12.0)
        .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.85)])
        .cropped(to: CGRect(x: 0, y: 0, width: 128, height: 128))
    let scaled = blurred.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 0.5])
    let composited = scaled.composited(over: base).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
    return ctx.createCGImage(composited, from: composited.extent) != nil
}

private func warmDesktopComposition(device: MTLDevice) -> Bool {
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
          let p3 = CGColorSpace(name: CGColorSpace.displayP3) else { return false }
    // Non-uniform BGRA rows exercise texture sampling during fractional scaling.
    let bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
    var bytes = Data(capacity: 96 * 96 * 4)
    let blue = Data(Array(repeating: [UInt8(180), 90, 40, 255], count: 96).joined())
    let amber = Data(Array(repeating: [UInt8(60), 130, 210, 255], count: 96).joined())
    for row in 0..<96 { bytes.append(row % 12 < 6 ? blue : amber) }
    let source = CIImage(bitmapData: bytes, bytesPerRow: 96 * 4, size: CGSize(width: 96, height: 96),
                         format: .BGRA8, colorSpace: srgb)
    let background = source.transformed(by: CGAffineTransform(scaleX: 2.0/3.0, y: 2.0/3.0))
        .clampedToExtent().applyingGaussianBlur(sigma: 4).cropped(to: bounds)
    let overlay = CIFilter.roundedRectangleGenerator()
    overlay.extent = bounds.insetBy(dx: 4, dy: 4)
    overlay.radius = 10
    overlay.color = CIColor(red: 1, green: 1, blue: 1, alpha: 0.35)
    guard let glass = overlay.outputImage else { return false }
    let ctx = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
    return ctx.createCGImage(glass.composited(over: background), from: bounds,
                             format: .BGRA8, colorSpace: p3, deferred: false) != nil
}

@MainActor
private func warmWindowServerMaterials() -> Bool {
    guard isOnConsoleAquaSession() else { return false }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let materials: [NSVisualEffectView.Material] = [
        .hudWindow, .popover, .sidebar, .menu, .sheet, .underWindowBackground, .headerView, .titlebar,
    ]
    let panel = NSPanel(
        contentRect: NSRect(x: 8, y: 8, width: 48, height: 48),
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: false
    )
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.alphaValue = 0.01
    panel.ignoresMouseEvents = true
    panel.hasShadow = false
    panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
    let view = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 48, height: 48))
    view.blendingMode = .behindWindow
    view.state = .active
    panel.contentView = view
    panel.orderFrontRegardless()
    for mat in materials {
        view.material = mat
        view.needsDisplay = true
        panel.displayIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
    }
    panel.orderOut(nil)
    panel.close()
    return true
}

private func defaultCacheDir() -> URL {
    let home = FileManager.default.homeDirectoryForCurrentUser
    return home.appendingPathComponent("Library/Caches/org.elden.shader-warmup", isDirectory: true)
}

private func printUsage() {
    print("""
    elden-shader-warmup — Low-priority, 2-strike crash-quarantined Metal/CoreImage/WindowServer cache warmup

    Usage:
      elden-shader-warmup [--force] [--status] [--reset-quarantine] [--dry-run] [--preload-caches [--max-bytes <N>]] [--cache-dir <dir>]
    """)
}

@main
struct EldenShaderWarmupMain {
    @MainActor
    static func main() {
        var force = false
        var statusOnly = false
        var resetQuarantine = false
        var dryRun = false
        var preloadOnly = false
        var preloadMaxBytes = ShaderCachePreloader.defaultMaxTotalBytes
        var cacheDir = defaultCacheDir()

        let args = Array(CommandLine.arguments.dropFirst())
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--force": force = true
            case "--status": statusOnly = true
            case "--reset-quarantine": resetQuarantine = true
            case "--dry-run": dryRun = true
            case "--preload-caches": preloadOnly = true
            case "--max-bytes":
                guard i + 1 < args.count, let parsed = Int64(args[i + 1]), parsed > 0 else {
                    fputs("ERROR: --max-bytes requires a positive integer\n", stderr); exit(2)
                }
                i += 1
                preloadMaxBytes = parsed
            case "--cache-dir":
                guard i + 1 < args.count else { fputs("ERROR: --cache-dir requires a path\n", stderr); exit(2) }
                i += 1
                cacheDir = URL(fileURLWithPath: args[i], isDirectory: true)
            case "-h", "--help":
                printUsage()
                exit(0)
            default:
                fputs("ERROR: unknown argument: \(args[i])\n", stderr)
                exit(2)
            }
            i += 1
        }

        // Throttle priority like iDroid precompile thread (nice 10 + background QoS).
        _ = setpriority(PRIO_PROCESS, 0, 10)
        pthread_set_qos_class_self_np(preloadOnly ? QOS_CLASS_UTILITY : QOS_CLASS_BACKGROUND, 0)

        if preloadOnly {
            let t0 = Date().timeIntervalSince1970
            let stats = ShaderCachePreloader.preload(maxTotalBytes: preloadMaxBytes)
            let ms = (Date().timeIntervalSince1970 - t0) * 1000.0
            print(String(format: "preload-caches: %d files (%.2f MiB) advised in %.1f ms",
                         stats.files, Double(stats.bytes) / (1024.0 * 1024.0), ms))
            exit(0)
        }

        let idData = try? Data(contentsOf: URL(fileURLWithPath: kCompilerIdentityPath))
        let osBuild = readOsBuildVersion()
        let cacheKey = ShaderWarmupLedger.computeCacheKey(compilerIdentityData: idData, osBuild: osBuild)
        let ledger = ShaderWarmupLedger(dir: cacheDir)

        if resetQuarantine {
            if ledger.resetQuarantine() {
                print("quarantine cleared in \(cacheDir.path)")
            } else {
                fputs("WARN: shader warmup already running; skipped --reset-quarantine\n", stderr)
            }
        }
        if statusOnly {
            let st = ledger.loadState()
            let q = ledger.loadQuarantine().sorted()
            let strikes = ledger.loadCrashStrikes()
            let strikeDesc = strikes.keys.sorted().map { "\($0):\(strikes[$0] ?? 0)" }.joined(separator: ",")
            let prog = (try? String(contentsOf: ledger.progressURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "none"
            print("cache_key=\(cacheKey)")
            print("warm=\(st?.cacheKey == cacheKey ? "yes" : "no")")
            print("progress=\(prog)")
            print("strikes=\(strikeDesc.isEmpty ? "none" : strikeDesc)")
            print("quarantine=\(q.isEmpty ? "none" : q.joined(separator: ","))")
            exit(0)
        }

        let stages = [
            "metal.default-render",
            "metal.framebuffer-fetch",
            "metal.primitive-topologies",
            "metal.wide-color-xr10",
            "metal.compute-blur",
            "coreimage.blur-chain",
            "windowserver.glass-materials",
            DesktopWarmup.stage,
        ]
        if dryRun {
            let needed = ledger.shouldRun(cacheKey: cacheKey, forceFlag: force)
            print("dry-run: cache_key=\(cacheKey.prefix(16)) needed=\(needed) stages=\(stages.joined(separator: ","))")
            exit(0)
        }

        guard let device = MTLCreateSystemDefaultDevice() else {
            fputs("WARN: no Metal device available\n", stderr)
            exit(0)
        }

        let process = ProcessInfo.processInfo
        let t0 = process.systemUptime
        do {
            let res = try ledger.runAll(cacheKey: cacheKey, stages: stages, force: force) { stage in
                // Yield briefly between stages so interactive frames never queue behind warmup.
                usleep(25_000)
                switch stage {
                case "metal.default-render": return warmMetalRender(device: device, includeFramebufferFetch: false)
                case "metal.framebuffer-fetch": return warmMetalRender(device: device, includeFramebufferFetch: true)
                case "metal.primitive-topologies": return warmMetalPrimitiveTopologies(device: device)
                case "metal.wide-color-xr10": return warmMetalWideColor(device: device)
                case "metal.compute-blur": return warmMetalCompute(device: device)
                case "coreimage.blur-chain": return warmCoreImage(device: device)
                case "windowserver.glass-materials": return warmWindowServerMaterials()
                case DesktopWarmup.stage:
                    guard DesktopWarmup.allowed(elapsed: process.systemUptime - t0,
                                               lowPower: process.isLowPowerModeEnabled,
                                               thermal: process.thermalState) else { return false }
                    return warmDesktopComposition(device: device)
                default: return false
                }
            }
            let elapsed = process.systemUptime - t0
            if let rec = res.recovery {
                if rec.quarantined {
                    print("quarantined prior crashed stage (strike \(rec.strikes)): \(rec.stage)")
                } else if res.ran {
                    print("retrying prior interrupted stage (strike \(rec.strikes)): \(rec.stage)")
                } else {
                    print("recorded prior interrupted stage (strike \(rec.strikes), already warm): \(rec.stage)")
                }
            }
            if !res.ran {
                print(String(format: "shader-warmup: already warm (key %@), 0 compiled in %.3fs", String(cacheKey.prefix(12)), elapsed))
            } else {
                print(String(format: "shader-warmup: %d/%d warmed (%d skipped) in %.2fs (key %@)",
                             res.completed.count, stages.count, res.skipped.count, elapsed, String(cacheKey.prefix(12))))
            }
        } catch {
            fputs("ERROR: shader warmup failed: \(error)\n", stderr)
            exit(1)
        }
    }
}
