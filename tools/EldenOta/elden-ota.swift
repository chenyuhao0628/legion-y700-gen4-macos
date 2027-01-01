// SPDX-License-Identifier: BSD-2-Clause-Patent
// elden-ota — Safe on-device BOOT.BIN updater for Lenovo Legion Y700 Gen 4 (TB322FC / elden).
// Uses NativeUfs + EldenEspDisk lease-gated macos_esp (default RO; root arms machdep.elden_esp_rw_lease).
// Strictly NEVER touches sda1..sda15 or sda19; preserves DRID v2 EFI/DARWIN/IDENTITY.BIN byte-for-byte.
//
// Safety invariants:
//   - Parses CommandLine + ADT /chosen/erhai-boot-args and enforces verify_release.py hardware redlines.
//   - Flushes written files with O_RDWR + F_FULLFSYNC (fallback fsync) and verifies SHA-256 with F_NOCACHE.
//   - Renews the RW lease before backup, staging write, and final atomic POSIX rename(tmp, BOOT.BIN).
//   - Backs up previous BOOT.BIN to EFI/DARWIN/BOOT.PREV.BIN (the exact path UEFI DarwinLoader.c
//     auto-boots after 2 failed boots via macos_nvram boot_guard counters or KC load failure).
//   - Clears ErhaiBootMailbox boot-guard attempts after apply/rollback so the new image starts with
//     a clean 2-attempt runway; also exposes `elden-ota clear-attempts` for LoginWindow/Aqua LaunchAgent.
//   - Fails closed on battery telemetry failure (require AC Power or >= 50%; override via --force-battery)
//     and on insufficient free space for BOOT.PREV.BIN backup (override via --allow-no-backup).
//   - Clears com.apple.loginwindow autoLoginUserScreenLocked by default so headless OTA reboots cleanly
//     into desktop; pass --keep-screen-lock to preserve the lock preference.

import CryptoKit
import Darwin
import Foundation
import IOKit

enum OtaError: Error, CustomStringConvertible {
    case usage(String)
    case rootRequired
    case deviceNotFound(String)
    case safetyCheckFailed(String)
    case sysctlFailed(String)
    case commandFailed(String)
    case verificationFailed(String)

    var description: String {
        switch self {
        case .usage(let m): return "Usage error: \(m)"
        case .rootRequired: return "Root privileges required (run with sudo)"
        case .deviceNotFound(let m): return "ESP device error: \(m)"
        case .safetyCheckFailed(let m): return "SAFETY REDLINE BLOCKED: \(m)"
        case .sysctlFailed(let m): return "sysctl error: \(m)"
        case .commandFailed(let m): return "Command failed: \(m)"
        case .verificationFailed(let m): return "Verification failed: \(m)"
        }
    }
}

struct CmdResult {
    let code: Int32
    let out: String
}

func runCmd(_ path: String, _ args: [String]) -> CmdResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do {
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return CmdResult(code: p.terminationStatus, out: String(data: data, encoding: .utf8) ?? "")
    } catch {
        return CmdResult(code: -1, out: error.localizedDescription)
    }
}

func posixErrnoString(_ err: Int32) -> String {
    "errno=\(err) (\(String(cString: strerror(err))))"
}

/// Flush file data and metadata down to physical UFS media via F_FULLFSYNC (with verified fsync fallback).
func fullSyncFile(_ url: URL) throws {
    let fd = Darwin.open(url.path, O_RDWR)
    guard fd >= 0 else {
        throw OtaError.commandFailed("open(O_RDWR) failed for \(url.lastPathComponent): \(posixErrnoString(errno))")
    }
    defer { Darwin.close(fd) }

    if fcntl(fd, F_FULLFSYNC) == 0 {
        return
    }
    let fullErr = errno
    if fullErr == ENOTSUP || fullErr == EINVAL || fullErr == ENOTTY {
        fputs("[WARN] F_FULLFSYNC unsupported on \(url.lastPathComponent) (\(posixErrnoString(fullErr))); falling back to fsync()\n", stderr)
        if Darwin.fsync(fd) == 0 {
            return
        }
        throw OtaError.commandFailed("fsync() failed for \(url.lastPathComponent): \(posixErrnoString(errno))")
    }
    throw OtaError.commandFailed("F_FULLFSYNC failed for \(url.lastPathComponent): \(posixErrnoString(fullErr))")
}

/// Flush directory metadata after rename/create operations on FAT32.
func fullSyncDirectory(_ dirUrl: URL) {
    let fd = Darwin.open(dirUrl.path, O_RDONLY)
    guard fd >= 0 else { return }
    defer { Darwin.close(fd) }
    if fcntl(fd, F_FULLFSYNC) != 0 {
        _ = Darwin.fsync(fd)
    }
}

/// Atomic same-directory replacement via POSIX rename(2) (no delete-then-move disappearance window).
func atomicReplaceFile(from src: URL, to dst: URL) throws {
    if Darwin.rename(src.path, dst.path) != 0 {
        throw OtaError.commandFailed("rename(\(src.lastPathComponent) -> \(dst.lastPathComponent)) failed: \(posixErrnoString(errno))")
    }
    fullSyncDirectory(dst.deletingLastPathComponent())
}

/// Stream SHA-256 over a file; when `noCache` is true, sets F_NOCACHE to bypass VFS/UBC RAM cache.
func sha256Hex(file url: URL, noCache: Bool = false) throws -> String {
    let fd = Darwin.open(url.path, O_RDONLY)
    guard fd >= 0 else {
        throw OtaError.commandFailed("open(O_RDONLY) failed for \(url.lastPathComponent): \(posixErrnoString(errno))")
    }
    defer { Darwin.close(fd) }

    if noCache {
        if fcntl(fd, F_NOCACHE, 1) != 0 {
            fputs("[WARN] fcntl(F_NOCACHE) failed for \(url.lastPathComponent): \(posixErrnoString(errno))\n", stderr)
        }
    }

    var hasher = SHA256()
    let bufSize = 1024 * 1024
    let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 4096)
    defer { buf.deallocate() }

    while true {
        let n = Darwin.read(fd, buf, bufSize)
        if n > 0 {
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buf, count: n))
        } else if n == 0 {
            break
        } else {
            if errno == EINTR { continue }
            throw OtaError.commandFailed("read() failed for \(url.lastPathComponent): \(posixErrnoString(errno))")
        }
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

func readSysctlInt(_ name: String) -> Int32? {
    var val: Int32 = 0
    var sz = MemoryLayout<Int32>.size
    if sysctlbyname(name, &val, &sz, nil, 0) != 0 { return nil }
    return val
}

func writeSysctlInt(_ name: String, _ value: Int32) throws {
    var v = value
    if sysctlbyname(name, nil, nil, &v, MemoryLayout<Int32>.size) != 0 {
        throw OtaError.sysctlFailed("\(name)=\(value) \(posixErrnoString(errno))")
    }
}

func renewEspRwLease(seconds: Int32 = 120) throws {
    try writeSysctlInt("machdep.elden_esp_rw_lease", seconds)
    let rem = readSysctlInt("machdep.elden_esp_rw_lease") ?? 0
    guard rem >= max(10, seconds / 2) else {
        throw OtaError.sysctlFailed("machdep.elden_esp_rw_lease renewal failed (remaining=\(rem)s, requested=\(seconds)s)")
    }
}

struct EspDeviceInfo {
    let bsdName: String
    let firstLba: UInt64
    let blocks: UInt64
    var devPath: String { "/dev/\(bsdName)" }
    var rawDevPath: String { "/dev/r\(bsdName)" }
}

func findEldenEspDevice() throws -> EspDeviceInfo {
    guard let match = IOServiceMatching("EldenEspDisk") else {
        throw OtaError.deviceNotFound("IOServiceMatching(EldenEspDisk) failed")
    }
    var it: io_iterator_t = 0
    let kr = IOServiceGetMatchingServices(kIOMainPortDefault, match, &it)
    guard kr == KERN_SUCCESS else {
        throw OtaError.deviceNotFound("IOServiceGetMatchingServices kr=\(kr)")
    }
    defer { IOObjectRelease(it) }

    let svc = IOIteratorNext(it)
    guard svc != 0 else {
        throw OtaError.deviceNotFound("EldenEspDisk not found in IORegistry (kernel lacks leased ESP support)")
    }
    defer { IOObjectRelease(svc) }

    let firstLba = (IORegistryEntryCreateCFProperty(svc, "EldenEspFirstLba" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.uint64Value ?? 0
    let blocks = (IORegistryEntryCreateCFProperty(svc, "EldenEspBlocks" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.uint64Value ?? 0
    guard firstLba >= 6_000_000 && blocks >= 65_536 else {
        throw OtaError.safetyCheckFailed("Refusing suspicious ESP bounds firstLba=\(firstLba) blocks=\(blocks)")
    }

    // BFS children for IOMedia BSD Name
    var queue: [io_registry_entry_t] = [svc]
    IOObjectRetain(svc)
    var foundBsd: String? = nil
    while !queue.isEmpty && foundBsd == nil {
        let cur = queue.removeFirst()
        defer { IOObjectRelease(cur) }
        if IOObjectConformsTo(cur, "IOMedia") != 0 {
            if let bsd = IORegistryEntryCreateCFProperty(cur, "BSD Name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
               bsd.hasPrefix("disk") {
                foundBsd = bsd
                break
            }
        }
        var childIt: io_iterator_t = 0
        if IORegistryEntryGetChildIterator(cur, kIOServicePlane, &childIt) == KERN_SUCCESS {
            defer { IOObjectRelease(childIt) }
            while true {
                let child = IOIteratorNext(childIt)
                if child == 0 { break }
                queue.append(child)
            }
        }
    }
    while !queue.isEmpty { IOObjectRelease(queue.removeFirst()) }

    guard let bsd = foundBsd else {
        throw OtaError.deviceNotFound("EldenEspDisk has no child IOMedia BSD Name")
    }
    return EspDeviceInfo(bsdName: bsd, firstLba: firstLba, blocks: blocks)
}

func findLiveRootDiskTotalBytes() -> UInt64? {
    guard let match = IOServiceMatching("NativeRamBlock") else { return nil }
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(it) }
    let svc = IOIteratorNext(it)
    guard svc != 0 else { return nil }
    defer { IOObjectRelease(svc) }

    var queue: [io_registry_entry_t] = [svc]
    IOObjectRetain(svc)
    var foundSize: UInt64? = nil
    while !queue.isEmpty && foundSize == nil {
        let cur = queue.removeFirst()
        defer { IOObjectRelease(cur) }
        if IOObjectConformsTo(cur, "IOMedia") != 0 {
            let whole = (IORegistryEntryCreateCFProperty(cur, "Whole" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool) ?? false
            if whole,
               let sz = (IORegistryEntryCreateCFProperty(cur, "Size" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.uint64Value,
               sz > 0 {
                foundSize = sz
                break
            }
        }
        var childIt: io_iterator_t = 0
        if IORegistryEntryGetChildIterator(cur, kIOServicePlane, &childIt) == KERN_SUCCESS {
            defer { IOObjectRelease(childIt) }
            while true {
                let child = IOIteratorNext(childIt)
                if child == 0 { break }
                queue.append(child)
            }
        }
    }
    while !queue.isEmpty { IOObjectRelease(queue.removeFirst()) }
    return foundSize
}

func shngSeed2Prefix(_ logicalBytes: UInt64) -> String {
    var payload = Data("SHNGSEED2".utf8)
    var le = logicalBytes.littleEndian
    withUnsafeBytes(of: &le) { payload.append(contentsOf: $0) }
    return SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined().prefix(8).description
}

func extractEmbeddedDataSeedLogicalBytes(_ data: Data) -> UInt64? {
    guard data.count > 1040 else { return nil }
    let kcLen = Int(readUInt32LE(data, at: 0))
    let adtLen = Int(readUInt32LE(data, at: 4))
    let seedProjLen = Int(readUInt32LE(data, at: 8))
    let trustLen = Int(readUInt32LE(data, at: 12))
    guard kcLen > 0, adtLen > 0, seedProjLen >= 32,
          1040 + kcLen + adtLen + seedProjLen + trustLen == data.count else {
        return nil
    }
    let base = 1040 + kcLen + adtLen
    guard data[base..<(base + 8)] == Data("DBRDISK1".utf8) else { return nil }
    let ver = readUInt32LE(data, at: base + 8)
    let pageSz = readUInt32LE(data, at: base + 12)
    guard ver == 1 && pageSz == 4096 else { return nil }
    return readUInt64LE(data, at: base + 16)
}

func checkBatterySafe(forceBattery: Bool) throws {
    let minBatteryPct = 50
    let r = runCmd("/usr/bin/pmset", ["-g", "batt"])
    if r.code != 0 {
        let msg = "pmset -g batt failed (exit \(r.code)); cannot verify battery safety"
        if forceBattery {
            fputs("[WARN] \(msg) — continuing due to --force-battery\n", stderr)
            return
        }
        throw OtaError.safetyCheckFailed("\(msg) (pass --force-battery to override)")
    }
    if r.out.contains("AC Power") { return }
    if let range = r.out.range(of: #"\d+%"#, options: .regularExpression) {
        let pctStr = r.out[range].dropLast()
        if let pct = Int(pctStr), pct >= minBatteryPct { return }
        let msg = "Battery too low for OTA (\(pctStr)%, require >= \(minBatteryPct)% or AC Power)"
        if forceBattery {
            fputs("[WARN] \(msg) — continuing due to --force-battery\n", stderr)
            return
        }
        throw OtaError.safetyCheckFailed("\(msg) (plug in power or pass --force-battery)")
    }
    let msg = "Could not parse battery percentage from pmset -g batt output"
    if forceBattery {
        fputs("[WARN] \(msg) — continuing due to --force-battery\n", stderr)
        return
    }
    throw OtaError.safetyCheckFailed("\(msg) (pass --force-battery to override)")
}

/// Parse decimal or 0x-prefixed hexadecimal integer strings (matching Python int(s, 0)).
func parseIntAuto(_ raw: String) -> Int? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("0x") || s.hasPrefix("0X") {
        return Int(s.dropFirst(2), radix: 16)
    }
    return Int(s, radix: 10)
}

/// Mirror scripts/verify_release.py::extract_boot_args (CommandLine + ADT /chosen/erhai-boot-args).
func extractBootArgs(from data: Data) -> String? {
    let primaryNeedle = Data("-v sheng-smp=".utf8)
    let fallbackNeedle = Data("sheng-smp=".utf8)
    guard let startRange = data.range(of: primaryNeedle) ?? data.range(of: fallbackNeedle) else {
        return nil
    }
    let start = startRange.lowerBound
    let scanEnd = min(data.endIndex, start + 2048)
    let nulRange = data.range(of: Data([0]), options: [], in: start..<scanEnd)
    let headEnd = nulRange?.lowerBound ?? scanEnd
    let head = String(decoding: data[start..<headEnd], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

    // ADT property encoding: 32-byte NUL-padded name + uint32le length + value bytes.
    var adtKey = Data("erhai-boot-args".utf8)
    adtKey.append(Data(repeating: 0, count: max(0, 32 - adtKey.count)))
    if let kRange = data.range(of: adtKey) {
        let lenOff = kRange.lowerBound + 32
        if lenOff + 4 <= data.endIndex {
            let b0 = UInt32(data[lenOff])
            let b1 = UInt32(data[lenOff + 1]) << 8
            let b2 = UInt32(data[lenOff + 2]) << 16
            let b3 = UInt32(data[lenOff + 3]) << 24
            let valLen = Int(b0 | b1 | b2 | b3)
            let valStart = lenOff + 4
            if valLen > 0 && valLen <= 4096 && valStart + valLen <= data.endIndex {
                var slice = data[valStart..<(valStart + valLen)]
                while let last = slice.last, last == 0 {
                    slice = slice.dropLast()
                }
                let tail = String(decoding: slice, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty {
                    return "\(head) \(tail)"
                }
            }
        }
    }
    return head
}

func containsAscii(_ data: Data, _ needle: String) -> Bool {
    data.range(of: Data(needle.utf8)) != nil
}

func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
    let b0 = UInt32(data[offset])
    let b1 = UInt32(data[offset + 1]) << 8
    let b2 = UInt32(data[offset + 2]) << 16
    let b3 = UInt32(data[offset + 3]) << 24
    return b0 | b1 | b2 | b3
}

func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
    let lo = UInt64(readUInt32LE(data, at: offset))
    let hi = UInt64(readUInt32LE(data, at: offset + 4))
    return lo | (hi << 32)
}

func containsAsciiCaseInsensitive(_ data: Data, _ lowerNeedle: String) -> Bool {
    let bytes = Array(lowerNeedle.utf8)
    guard !bytes.isEmpty && data.count >= bytes.count else { return false }
    let upper = bytes.map { (b: UInt8) -> UInt8 in (b >= 97 && b <= 122) ? (b - 32) : b }
    let n = bytes.count
    return data.withUnsafeBytes { raw in
        guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
        let limit = raw.count - n
        var i = 0
        while i <= limit {
            let c0 = p[i]
            if c0 == bytes[0] || c0 == upper[0] {
                var matched = true
                for j in 1..<n {
                    let cj = p[i + j]
                    if cj != bytes[j] && cj != upper[j] {
                        matched = false
                        break
                    }
                }
                if matched { return true }
            }
            i += 1
        }
        return false
    }
}

/// Extract the concatenated LC_SEGMENT_64 payload for a specific kext inside an MH_FILESET
/// kernelcollection (mirroring verify_release.py Pitfall #73). For synthetic non-MH_FILESET
/// buffers, returns the full buffer; returns nil if an MH_FILESET exists without that entry.
func filesetEntryPayload(_ data: Data, bundleId: String) -> Data? {
    let magic = Data([0xcf, 0xfa, 0xed, 0xfe])
    let scanLimit = min(data.endIndex, 65536)
    var searchStart = data.startIndex
    while searchStart < scanLimit,
          let range = data.range(of: magic, options: [], in: searchStart..<scanLimit) {
        let pos = range.lowerBound
        if pos + 32 <= data.endIndex {
            let ftype = readUInt32LE(data, at: pos + 12)
            let ncmds = Int(readUInt32LE(data, at: pos + 16))
            if ftype == 12 { // MH_FILESET
                var off = pos + 32
                for _ in 0..<ncmds {
                    if off + 8 > data.endIndex { break }
                    let cmd = readUInt32LE(data, at: off)
                    let csz = Int(readUInt32LE(data, at: off + 4))
                    if csz < 8 || off + csz > data.endIndex { break }
                    if cmd == 0x80000035 && off + 32 <= data.endIndex { // LC_FILESET_ENTRY
                        let foff = Int(readUInt64LE(data, at: off + 16))
                        let nameOff = Int(readUInt32LE(data, at: off + 24))
                        let nstart = off + nameOff
                        if nstart < off + csz {
                            let nend = data.range(of: Data([0]), options: [], in: nstart..<(off + csz))?.lowerBound ?? (off + csz)
                            let name = String(decoding: data[nstart..<nend], as: UTF8.self)
                            if name == bundleId && pos + foff + 32 <= data.endIndex {
                                let kpos = pos + foff
                                if readUInt32LE(data, at: kpos) == 0xFEEDFACF {
                                    let n2 = Int(readUInt32LE(data, at: kpos + 16))
                                    var o2 = kpos + 32
                                    var parts = Data()
                                    for _ in 0..<n2 {
                                        if o2 + 8 > data.endIndex { break }
                                        let c2 = readUInt32LE(data, at: o2)
                                        let s2 = Int(readUInt32LE(data, at: o2 + 4))
                                        if s2 < 8 || o2 + s2 > data.endIndex { break }
                                        if c2 == 0x19 && o2 + 56 <= data.endIndex {
                                            let segOff = Int(readUInt64LE(data, at: o2 + 40))
                                            let segSz = Int(readUInt64LE(data, at: o2 + 48))
                                            if segSz > 0 && pos + segOff + segSz <= data.endIndex {
                                                parts.append(data[(pos + segOff)..<(pos + segOff + segSz)])
                                            }
                                        }
                                        o2 += s2
                                    }
                                    return parts
                                }
                            }
                        }
                    }
                    off += csz
                }
                return nil
            }
        }
        searchStart = pos + 4
    }
    return data
}

/// Verify embedded fields[2] second DBRDISK1 Project image carries Sm8750Video-elden and
/// zero OnePlus vpu35_4v.mbn 4 KiB header pages (Pitfall #66).
func verifyEmbeddedProjectImage(_ data: Data) throws {
    guard data.count > 1040 else { return }
    let kcLen = Int(readUInt32LE(data, at: 0))
    let adtLen = Int(readUInt32LE(data, at: 4))
    let seedProjLen = Int(readUInt32LE(data, at: 8))
    let trustLen = Int(readUInt32LE(data, at: 12))
    guard kcLen > 0, adtLen > 0, seedProjLen > 0,
          1040 + kcLen + adtLen + seedProjLen + trustLen == data.count else {
        return
    }
    let base = 1040 + kcLen + adtLen
    let end = base + seedProjLen
    let magic = Data("DBRDISK1".utf8)
    guard seedProjLen >= 32 && data[base..<(base + 8)] == magic else { return }

    var pos = base
    var streams: [(rawRange: Range<Int>, pageRange: Range<Int>, pageSz: Int)] = []
    while pos < end {
        guard pos + 32 <= end else {
            throw OtaError.safetyCheckFailed("PROJECT IMAGE REDLINE (Pitfall #66): truncated DBRDISK1 header")
        }
        guard data[pos..<(pos + 8)] == magic else {
            throw OtaError.safetyCheckFailed("PROJECT IMAGE REDLINE (Pitfall #66): invalid DBRDISK1 magic")
        }
        let ver = readUInt32LE(data, at: pos + 8)
        let pageSz = Int(readUInt32LE(data, at: pos + 12))
        let nExt = Int(readUInt64LE(data, at: pos + 24))
        guard ver == 1 && pageSz == 4096 && nExt <= 65536 else {
            throw OtaError.safetyCheckFailed("PROJECT IMAGE REDLINE (Pitfall #66): invalid DBRDISK1 parameters")
        }
        let tblEnd = pos + 32 + nExt * 16
        guard tblEnd <= end else {
            throw OtaError.safetyCheckFailed("PROJECT IMAGE REDLINE (Pitfall #66): truncated DBRDISK1 extent table")
        }
        var payloadLen = 0
        for i in 0..<nExt {
            let extLen = Int(readUInt64LE(data, at: pos + 32 + i * 16 + 8))
            guard extLen > 0 && extLen % pageSz == 0 else {
                throw OtaError.safetyCheckFailed("PROJECT IMAGE REDLINE (Pitfall #66): unaligned DBRDISK1 extent")
            }
            payloadLen += extLen
        }
        let streamEnd = tblEnd + payloadLen
        guard streamEnd <= end else {
            throw OtaError.safetyCheckFailed("PROJECT IMAGE REDLINE (Pitfall #66): truncated DBRDISK1 payload")
        }
        streams.append((pos..<streamEnd, tblEnd..<streamEnd, pageSz))
        pos = streamEnd
    }
    guard streams.count >= 2 else {
        throw OtaError.safetyCheckFailed("PROJECT IMAGE REDLINE (Pitfall #66): project-image=1 requires second DBRDISK1 stream")
    }
    let proj = streams[1]
    let projRaw = data[proj.rawRange]
    guard containsAscii(projRaw, "Sm8750Video-elden") else {
        throw OtaError.safetyCheckFailed("PROJECT IMAGE REDLINE (Pitfall #66): embedded Project image missing 'Sm8750Video-elden' (rebuild with --rebuild-project)")
    }
    let bannedHead4k = "9231e54078454ae02725b54268ef421ab6669c88d5f922d0085304c00be18b15"
    let zeroPage = Data(repeating: 0, count: 4096)
    var pOff = proj.pageRange.lowerBound
    while pOff + proj.pageSz <= proj.pageRange.upperBound {
        let page = data[pOff..<(pOff + proj.pageSz)]
        if page != zeroPage {
            let digest = SHA256.hash(data: page).map { String(format: "%02x", $0) }.joined()
            if digest == bannedHead4k {
                throw OtaError.safetyCheckFailed("PROJECT IMAGE REDLINE (Pitfall #66): BANNED OnePlus vpu35_4v.mbn 4 KiB header leaked into Project image!")
            }
        }
        pOff += proj.pageSz
    }
}

/// Scope SmartSens marker checks to the Mach-O MH_FILESET kernelcollection payload
/// (excluding appended project.img APFS NOTICE/LICENSE prose); synthetic buffers
/// without an MH_FILESET header fall back to scanning the full buffer.
func kernelPayloadSlice(_ data: Data) -> Data {
    let magic = Data([0xcf, 0xfa, 0xed, 0xfe])
    let scanLimit = min(data.endIndex, 65536)
    var searchStart = data.startIndex
    while searchStart < scanLimit,
          let range = data.range(of: magic, options: [], in: searchStart..<scanLimit) {
        let pos = range.lowerBound
        if pos + 32 <= data.endIndex {
            let ftype = readUInt32LE(data, at: pos + 12)
            let ncmds = Int(readUInt32LE(data, at: pos + 16))
            if ftype == 12 { // MH_FILESET
                var end: UInt64 = 0
                var off = pos + 32
                for _ in 0..<ncmds {
                    if off + 8 > data.endIndex { break }
                    let cmd = readUInt32LE(data, at: off)
                    let csz = Int(readUInt32LE(data, at: off + 4))
                    if csz < 8 { break }
                    if cmd == 0x19 && off + 56 <= data.endIndex { // LC_SEGMENT_64
                        let foff = readUInt64LE(data, at: off + 40)
                        let fsz = readUInt64LE(data, at: off + 48)
                        let (segEnd, overflow) = foff.addingReportingOverflow(fsz)
                        if !overflow && segEnd > end {
                            end = segEnd
                        }
                    }
                    off += csz
                }
                if end > 0 && end <= UInt64(data.endIndex - pos) {
                    return data[data.startIndex..<(pos + Int(end))]
                }
            }
        }
        searchStart = pos + 4
    }
    return data
}

func tokenValues(_ tokens: [String], prefix: String) -> [String] {
    tokens.compactMap { tok in
        guard tok.hasPrefix(prefix) else { return nil }
        return String(tok.dropFirst(prefix.count))
    }
}

/// Validate BOOT.BIN against size, optional SHA-256, banned hardware hazards, boot-args, and marker pairings.
func validateBootBin(_ path: URL, expectedSha: String?, paired: Bool = false) throws -> String {
    let resolved = path.resolvingSymlinksInPath()
    let attrs = try FileManager.default.attributesOfItem(atPath: resolved.path)
    let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
    guard size >= 80 * 1024 * 1024 && size <= 300 * 1024 * 1024 else {
        throw OtaError.safetyCheckFailed("BOOT.BIN size \(size) B outside safe range 80..300 MiB")
    }
    let sha = try sha256Hex(file: resolved)
    if let exp = expectedSha?.lowercased(), !exp.isEmpty, sha != exp {
        throw OtaError.verificationFailed("Input SHA-256 mismatch: got \(sha), expected \(exp)")
    }

    let data = try Data(contentsOf: resolved, options: .mappedIfSafe)
    if !paired && (containsAscii(data, "org.erhai.driver.Sm8750Gunyah") || containsAscii(data, "elden-gh-abi-")) {
        throw OtaError.safetyCheckFailed("Gunyah requires a matched UniXNU.efi and BOOT.BIN transaction")
    }

    // 1. Permanently banned OnePlus hardware-hazard modules / strings
    let banned: [String] = [
        "org.erhai.driver.ErhaiPump",
        "org.erhai.driver.ErhaiPenCharger",
        "org.erhai.driver.ErhaiKeyboard",
        "ErhaiAudio: AW88261",
        "all six AW88261",
        "ErhaiAudio: amp probe bus",
    ]
    for bad in banned {
        if containsAscii(data, bad) {
            throw OtaError.safetyCheckFailed("Banned OnePlus marker '\(bad)' found in \(path.lastPathComponent)")
        }
    }

    // 2. Parse boot-args (CommandLine + ADT /chosen/erhai-boot-args)
    guard let bootArgsStr = extractBootArgs(from: data), !bootArgsStr.isEmpty else {
        throw OtaError.safetyCheckFailed("Could not locate boot-args string ('sheng-smp=') in \(path.lastPathComponent)")
    }
    let tokens = bootArgsStr.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    let tokenSet = Set(tokens)

    // 3. Hardware watchdog boot guard >= 180s
    let guardVals = tokenValues(tokens, prefix: "erhai-boot-guard=")
    guard let guardRaw = guardVals.first, let guardSec = parseIntAuto(guardRaw) else {
        throw OtaError.safetyCheckFailed("Required boot-arg 'erhai-boot-guard=<seconds>' missing or unparseable (32s hardware watchdog hazard!)")
    }
    if guardSec < 180 {
        throw OtaError.safetyCheckFailed("erhai-boot-guard=\(guardSec) is too short (< 180s)")
    } else if guardSec < 300 {
        fputs("[WARN] erhai-boot-guard=\(guardSec) < 300s (may trip on slow post-power-cut APFS fsck)\n", stderr)
    }

    // 4. Touch / Display rotation & flip invariants
    let hasTouch = containsAscii(data, "org.erhai.driver.ErhaiTouch")
    if hasTouch && tokenSet.contains("native-gop-display-builtin=0") {
        throw OtaError.safetyCheckFailed("FORBIDDEN: native-gop-display-builtin=0 breaks ErhaiTouch direct-touch routing")
    }
    let dispRot = tokenValues(tokens, prefix: "native-gop-display-rotate=").first ?? "0"
    let touchRot = tokenValues(tokens, prefix: "erhai-touch-fixed-rotate=").first ?? "0"
    if dispRot != "0" && dispRot != "90" {
        throw OtaError.safetyCheckFailed("FORBIDDEN: unsupported native-gop-display-rotate=\(dispRot) (only 0 or 90)")
    }
    if touchRot != "0" && touchRot != "90" {
        throw OtaError.safetyCheckFailed("FORBIDDEN: unsupported erhai-touch-fixed-rotate=\(touchRot) (only 0 or 90)")
    }
    if hasTouch && dispRot != touchRot {
        throw OtaError.safetyCheckFailed("FORBIDDEN: native-gop-display-rotate=\(dispRot) != erhai-touch-fixed-rotate=\(touchRot)")
    }
    if tokenSet.contains("native-gop-display-flip=1") && dispRot == "90" {
        throw OtaError.safetyCheckFailed("FORBIDDEN: native-gop-display-flip=1 cannot be combined with native-gop-display-rotate=90")
    }

    // 5. USB cold-steps safety: forbid bit 1 (kStepRepeater @fd00) when sm8750-usb=2
    if tokenSet.contains("sm8750-usb=2") {
        let stepVals = tokenValues(tokens, prefix: "sm8750-usb-cold-steps=")
        guard let stepRaw = stepVals.first, let stepVal = parseIntAuto(stepRaw) else {
            throw OtaError.safetyCheckFailed("sm8750-usb=2 requires sm8750-usb-cold-steps (missing/unparseable; use 0x15 to avoid PMIC repeater @fd00)")
        }
        if (stepVal & 0x02) != 0 {
            throw OtaError.safetyCheckFailed("FORBIDDEN: sm8750-usb-cold-steps=\(stepRaw) has bit 1 (kStepRepeater @fd00) set; elden uses PTN3222 @4f (use 0x15)")
        }
        if (stepVal & 0x01) == 0 {
            fputs("[WARN] sm8750-usb-cold-steps=\(stepRaw) omits bit 0 (kStepRails); cold USB may fail (recommended 0x15)\n", stderr)
        }
    }

    // 6. Dual AW88461 audio redlines: marker + mode + elden-audio-atten (>= 53 with hagc=rms, else >= 107)
    let hasAudioDrv = containsAscii(data, "org.erhai.driver.ErhaiAudio") || containsAscii(data, "org.erhai.driver.ErhaiAudioOutput")
    let audioModes = tokenValues(tokens, prefix: "elden-audio=")
    let audioActive = hasAudioDrv || audioModes.contains(where: { $0 != "0" })
    if audioActive {
        guard containsAscii(data, "EldenAw88461:") else {
            throw OtaError.safetyCheckFailed("AUDIO SAFETY REDLINE: 'EldenAw88461:' marker missing in \(path.lastPathComponent)")
        }
        if let amode = audioModes.first, amode != "1" && amode != "2" {
            throw OtaError.safetyCheckFailed("AUDIO SAFETY REDLINE: unsupported elden-audio=\(amode) (must be 1 or 2)")
        } else if audioModes.isEmpty && hasAudioDrv {
            throw OtaError.safetyCheckFailed("AUDIO SAFETY REDLINE: ErhaiAudio present without elden-audio=1 or 2")
        }
        let kcAudioData = kernelPayloadSlice(data)
        let hasHwRmsAgc = containsAscii(kcAudioData, "EldenAw88461: stereo running, hagc=rms")
        let minAtten = hasHwRmsAgc ? 53 : 107
        let floorDesc = hasHwRmsAgc ? "Hardware RMS AGC floor" : "~-9 dB anti-burnout floor"
        let attenVals = tokenValues(tokens, prefix: "elden-audio-atten=")
        if attenVals.count > 1 {
            throw OtaError.safetyCheckFailed("AUDIO SAFETY REDLINE: duplicate elden-audio-atten arguments (\(attenVals.joined(separator: ", ")))")
        }
        guard let attenRaw = attenVals.first, let attenN = parseIntAuto(attenRaw) else {
            throw OtaError.safetyCheckFailed("AUDIO SAFETY REDLINE: missing/unparseable elden-audio-atten (require >= \(minAtten) \(floorDesc))")
        }
        if attenN < minAtten {
            throw OtaError.safetyCheckFailed("AUDIO SAFETY REDLINE: elden-audio-atten=\(attenN) < \(minAtten) (\(floorDesc))!")
        }
        if attenN > 255 {
            throw OtaError.safetyCheckFailed("AUDIO SAFETY REDLINE: elden-audio-atten=\(attenN) > 255 (outside safe range \(minAtten)..255)!")
        }
    }

    // 7. DP-0 read-only FSA4480 & erhai-port-events redline (supports both v0.15.0 elden-dp=1 and v0.17.0 sm8750-dp=1..3)
    let dpVals = tokenValues(tokens, prefix: "elden-dp=")
    let smDpVals = tokenValues(tokens, prefix: "sm8750-dp=")
    if let dp = dpVals.first {
        if dp != "0" && dp != "1" {
            throw OtaError.safetyCheckFailed("DP-0 REDLINE: unsupported elden-dp=\(dp) (only 0 or 1 read-only allowed)")
        }
        if dp == "1" && !containsAscii(data, "EldenDpFsa4480:") {
            throw OtaError.safetyCheckFailed("DP-0 REDLINE: elden-dp=1 requires 'EldenDpFsa4480:' marker")
        }
    }
    if let smdp = smDpVals.first {
        if smdp != "0" && smdp != "1" && smdp != "2" && smdp != "3" {
            throw OtaError.safetyCheckFailed("DP REDLINE: unsupported sm8750-dp=\(smdp) (only 0..3 allowed)")
        }
        if smdp != "0" && !containsAscii(data, "EldenDpFsa4480:") {
            throw OtaError.safetyCheckFailed("DP REDLINE: sm8750-dp=\(smdp) requires 'EldenDpFsa4480:' marker (no WCD9390-USBSS on elden)")
        }
    }
    let peVals = tokenValues(tokens, prefix: "erhai-port-events=")
    if let pe = peVals.first, pe != "0" {
        let dpArgOk = (dpVals.first == "1") || (smDpVals.first == "1" || smDpVals.first == "2" || smDpVals.first == "3")
        let dp0Ok = (pe == "1") && dpArgOk && containsAscii(data, "EldenDpFsa4480:")
        if !dp0Ok {
            throw OtaError.safetyCheckFailed("FORBIDDEN: erhai-port-events=\(pe) requires elden-dp=1 or sm8750-dp=1 + EldenDpFsa4480: marker (no WCD9390-USBSS on elden)")
        }
    }

    // 8. Wave 2 clean-room feature marker pairings
    let wave2Pairs: [(arg: String, marker: String, label: String)] = [
        ("elden-charge-ctrl=", "EldenChargeLimit:", "CHARGE LIMIT"),
        ("elden-haptics=", "EldenHaptics:", "HAPTICS"),
        ("elden-pen=", "EldenPen:", "STYLUS"),
        ("elden-cam-probe=", "EldenCameraC0:", "CAMERA C0"),
    ]
    for pair in wave2Pairs {
        if let val = tokenValues(tokens, prefix: pair.arg).first {
            if val != "0" && val != "1" {
                throw OtaError.safetyCheckFailed("\(pair.label) REDLINE: unsupported \(pair.arg)\(val) (must be 0 or 1)")
            }
            if val == "1" && !containsAscii(data, pair.marker) {
                throw OtaError.safetyCheckFailed("\(pair.label) REDLINE: \(pair.arg)1 requires '\(pair.marker)' marker in \(path.lastPathComponent)")
            }
        }
    }

    // 9. Camera C1-C3 GC08A8 redline (ban unadapted OnePlus SmartSens sensors inside MH_FILESET)
    let hasCamDrv = containsAscii(data, "org.erhai.driver.Sm8750Camera")
    if hasCamDrv {
        let kcData = kernelPayloadSlice(data)
        guard containsAscii(kcData, "EldenCameraGC08A8:") else {
            throw OtaError.safetyCheckFailed("CAMERA REDLINE: org.erhai.driver.Sm8750Camera missing 'EldenCameraGC08A8:' marker")
        }
        for badCam in ["SC820CS", "sc820cs", "SC1300CS", "sc1300cs", "SmartSens"] {
            if containsAscii(kcData, badCam) {
                throw OtaError.safetyCheckFailed("CAMERA REDLINE: banned OnePlus camera sensor marker '\(badCam)' found alongside Sm8750Camera")
            }
        }
    }
    if let ecam = tokenValues(tokens, prefix: "elden-cam=").first {
        if ecam != "0" && ecam != "1" {
            throw OtaError.safetyCheckFailed("CAMERA REDLINE: unsupported elden-cam=\(ecam) (must be 0 or 1)")
        }
        if ecam == "1" {
            if !hasCamDrv {
                throw OtaError.safetyCheckFailed("CAMERA REDLINE: elden-cam=1 requires org.erhai.driver.Sm8750Camera")
            }
            if !containsAscii(data, "EldenCameraGC08A8:") {
                throw OtaError.safetyCheckFailed("CAMERA REDLINE: elden-cam=1 requires 'EldenCameraGC08A8:' marker")
            }
        }
    }
    if let ecamC2 = tokenValues(tokens, prefix: "elden-cam-c2=").first {
        if ecamC2 != "0" && ecamC2 != "1" {
            throw OtaError.safetyCheckFailed("CAMERA C2 REDLINE: unsupported elden-cam-c2=\(ecamC2) (must be 0 or 1)")
        }
        if ecamC2 == "1" {
            if tokenValues(tokens, prefix: "elden-cam=").first != "1" {
                throw OtaError.safetyCheckFailed("CAMERA C2 REDLINE: elden-cam-c2=1 requires elden-cam=1")
            }
            if !hasCamDrv || !containsAscii(data, "EldenCamC2:") {
                throw OtaError.safetyCheckFailed("CAMERA C2 REDLINE: elden-cam-c2=1 requires Sm8750Camera + 'EldenCamC2:' marker")
            }
        }
    }

    // 10. TB322FC rear torch (0x09 2-ch / 500 mA cap) & SDCC2 microSD gates
    let hasTorchDrv = containsAscii(data, "org.erhai.driver.Sm8750Torch")
    if hasTorchDrv && !containsAscii(data, "EldenTorch:") {
        throw OtaError.safetyCheckFailed("TORCH REDLINE: org.erhai.driver.Sm8750Torch missing 'EldenTorch:' marker (require ERHAI_BOARD=elden 0x09 500 mA build)")
    }
    if let tv = tokenValues(tokens, prefix: "sm8750-torch=").first {
        if tv != "0" && tv != "1" && tv != "2" {
            throw OtaError.safetyCheckFailed("TORCH REDLINE: unsupported sm8750-torch=\(tv) (must be 0, 1, or 2)")
        }
        if (tv == "1" || tv == "2") && (!hasTorchDrv || !containsAscii(data, "EldenTorch:")) {
            throw OtaError.safetyCheckFailed("TORCH REDLINE: sm8750-torch=\(tv) requires Sm8750Torch + 'EldenTorch:' marker")
        }
    }
    let sdhcVals = tokenValues(tokens, prefix: "elden-sdhc=")
    if sdhcVals.count > 1 {
        throw OtaError.safetyCheckFailed("SDHC REDLINE: duplicate elden-sdhc arguments")
    }
    if let sv = sdhcVals.first {
        if sv != "0" && sv != "1" && sv != "2" {
            throw OtaError.safetyCheckFailed("SDHC REDLINE: unsupported elden-sdhc=\(sv) (must be 0, 1=RO, or 2=RW)")
        }
        if (sv == "1" || sv == "2") && !containsAscii(data, "EldenSdhc:") {
            throw OtaError.safetyCheckFailed("SDHC REDLINE: elden-sdhc=\(sv) requires 'EldenSdhc:' marker")
        }
    }

    // 11. Pitfall #63/#66: OnePlus panel/backlight board-leak ban & embedded Project image VPU staging
    let kcBoard = kernelPayloadSlice(data)
    if containsAscii(data, "org.erhai.driver.Sm8750Dpu") && containsAscii(kcBoard, "Tianma NT36532") {
        throw OtaError.safetyCheckFailed("DISPLAY BOARD-LEAK REDLINE (Pitfall #63): banned OnePlus panel 'Tianma NT36532' leaked into \(path.lastPathComponent)")
    }
    if containsAscii(data, "org.erhai.driver.Backlight") && containsAsciiCaseInsensitive(kcBoard, "ktz8866") {
        throw OtaError.safetyCheckFailed("BACKLIGHT BOARD-LEAK REDLINE (Pitfall #63): banned OnePlus backlight 'ktz8866' leaked into \(path.lastPathComponent)")
    }
    if tokenSet.contains("project-image=1"),
       let vidRaw = tokenValues(tokens, prefix: "sm8750-video=").first,
       let vidLvl = parseIntAuto(vidRaw), vidLvl >= 3 {
        try verifyEmbeddedProjectImage(data)
    }

    // 12. Pitfall #69: USB PD power-only charger guard (must never route pure wall charger to xHCI UFP fallback)
    if let uh = tokenValues(tokens, prefix: "sm8750-usbhost=").first, uh != "0" {
        if containsAscii(data, "long-edge UFP (fallback)") {
            throw OtaError.safetyCheckFailed("PITFALL #69 USB PD CHARGER GUARD: buggy 'long-edge UFP (fallback)' mux branch present in \(path.lastPathComponent)")
        }
        if containsAscii(data, "sm8750-usbhost-mux-why") {
            for marker in ["UCSI: power-only PD charger", "long-edge device (power-only PD charger)"] {
                if !containsAscii(data, marker) {
                    throw OtaError.safetyCheckFailed("PITFALL #69 USB PD CHARGER GUARD: missing '\(marker)' marker in \(path.lastPathComponent)")
                }
            }
        }
    }

    // 13. Pitfall #72 & #73: upstream v0.17.0+ GPU IFPC ban & canonical sm8750-backlight/sm8750-touch names
    let isV017 = containsAscii(data, "onepluspad-2pro-macos-0.17") || containsAscii(data, "sm8750-dpu-still")
    if isV017 {
        if let ifpcRaw = tokenValues(tokens, prefix: "sm8750-gpu-ifpc=").first,
           let ifpcVal = parseIntAuto(ifpcRaw), ifpcVal != 0 {
            throw OtaError.safetyCheckFailed("FORBIDDEN (Pitfall #72): sm8750-gpu-ifpc=\(ifpcRaw) conflicts with v0.17.0+ 2-ring GPU preemption")
        }
        for (bundleId, svcName) in [
            ("org.erhai.driver.Backlight", "sm8750-backlight"),
            ("org.erhai.driver.ErhaiTouch", "sm8750-touch"),
        ] {
            if containsAscii(data, bundleId),
               let ent = filesetEntryPayload(data, bundleId: bundleId),
               !containsAscii(ent, svcName) {
                throw OtaError.safetyCheckFailed("SERVICE NAME REDLINE (Pitfall #73): \(bundleId) in v0.17.0+ \(path.lastPathComponent) missing canonical setName('\(svcName)')")
            }
        }
    }

    return sha
}

// A stock payload can also split an installed experiment. Check both paths
// for each payload before a standalone update, even after a fallback boot.
func requireStandaloneEsp(_ volume: URL) throws {
    for name in ["EFI/BOOT/BOOTAA64.EFI", "EFI/UNIXNU/UNIXNU.EFI",
                 "EFI/DARWIN/BOOT.BIN", "EFI/UNIXNU/BOOT.BIN"] {
        let file = volume.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: file.path) { continue }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        if containsAscii(data, "elden-gh-abi-") || containsAscii(data, "org.erhai.driver.Sm8750Gunyah") {
            throw OtaError.safetyCheckFailed("Installed Gunyah pair requires a paired update or restore")
        }
    }
}

func withMountedEsp<T>(_ dev: EspDeviceInfo, writable: Bool, body: (URL) throws -> T) throws -> T {
    if writable && geteuid() != 0 { throw OtaError.rootRequired }
    // refreshd and the updater can both run during login. Serialize before the forced unmount.
    let lock = Darwin.open("/var/run/elden-ota-esp.lock", O_RDWR | O_CREAT | O_EXLOCK | O_CLOEXEC, 0o600)
    guard lock >= 0 else { throw OtaError.commandFailed("ESP lock: \(posixErrnoString(errno))") }
    defer { Darwin.close(lock) }
    _ = runCmd("/usr/sbin/diskutil", ["unmount", "force", dev.devPath])

    var leaseArmed = false
    defer {
        if leaseArmed {
            try? writeSysctlInt("machdep.elden_esp_rw_lease", 0)
        }
    }
    if writable {
        leaseArmed = true
        try renewEspRwLease(seconds: 120)
        usleep(250_000) // Allow IOMedia::isWritable() notification to settle
    }

    let mnt = URL(fileURLWithPath: "/private/tmp/elden-ota-esp-\(UUID().uuidString)")
    guard Darwin.mkdir(mnt.path, 0o700) == 0 else {
        throw OtaError.commandFailed("Cannot create a private ESP mount point")
    }
    // Never recursively delete the mount point if an unmount fails.
    defer { _ = Darwin.rmdir(mnt.path) }

    let mArgs = writable
        ? ["mount", "-mountPoint", mnt.path, dev.devPath]
        : ["mount", "readOnly", "-mountPoint", mnt.path, dev.devPath]
    let mRes = runCmd("/usr/sbin/diskutil", mArgs)
    guard mRes.code == 0 else {
        throw OtaError.commandFailed("diskutil \(mArgs.joined(separator: " ")) failed (\(mRes.code)): \(mRes.out)")
    }

    var outVal: T? = nil
    var bodyErr: Error? = nil
    do {
        outVal = try body(mnt)
    } catch {
        bodyErr = error
    }

    if writable {
        // Ensure lease stays valid during final dirty-buffer flush and unmount FAT update.
        try? renewEspRwLease(seconds: 60)
    }
    sync()
    let uRes = runCmd("/usr/sbin/diskutil", ["unmount", dev.devPath])
    if uRes.code != 0 && runCmd("/usr/sbin/diskutil", ["unmount", "force", dev.devPath]).code != 0 {
        throw OtaError.commandFailed("ESP unmount failed. Do not reboot.")
    }

    if writable {
        try writeSysctlInt("machdep.elden_esp_rw_lease", 0)
        guard readSysctlInt("machdep.elden_esp_rw_lease") == 0 else {
            throw OtaError.sysctlFailed("ESP write lease not closed. Do not reboot.")
        }
        leaseArmed = false
        let fsck = runCmd("/sbin/fsck_msdos", ["-n", dev.rawDevPath])
        if fsck.code != 0 {
            throw OtaError.verificationFailed("fsck_msdos -n \(dev.rawDevPath) FAILED (\(fsck.code)):\n\(fsck.out)")
        }
    }
    if let err = bodyErr { throw err }
    return outVal!
}

func finalizeLoginLockAndSync(keepScreenLock: Bool) {
    if !keepScreenLock {
        _ = runCmd("/usr/bin/defaults", ["delete", "/Library/Preferences/com.apple.loginwindow", "autoLoginUserScreenLocked"])
    }
    sync()
}

/// Clear macos_nvram boot-guard attempt counters through ErhaiBootMailbox (matches boot-switch clear-attempts).
@discardableResult
func clearBootGuardAttempts(strict: Bool) throws -> Bool {
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("ErhaiBootMailbox"))
    guard svc != 0 else {
        let msg = "ErhaiBootMailbox kernel service not loaded"
        if strict { throw OtaError.deviceNotFound(msg) }
        fputs("[WARN] \(msg); skipping macos_nvram boot-guard clear-attempts\n", stderr)
        return false
    }
    defer { IOObjectRelease(svc) }
    let kr = IORegistryEntrySetCFProperty(svc, "clear-attempts" as CFString, kCFBooleanTrue)
    guard kr == KERN_SUCCESS else {
        let msg = "ErhaiBootMailbox refused clear-attempts (kr=0x\(String(kr, radix: 16)))"
        if strict { throw OtaError.commandFailed(msg) }
        fputs("[WARN] \(msg)\n", stderr)
        return false
    }
    return true
}

func cmdClearAttempts() throws {
    _ = try clearBootGuardAttempts(strict: true)
    print("PASS: ErhaiBootMailbox cleared macos_nvram boot-guard attempt counters.")
}

func cmdStatus() throws {
    let dev = try findEldenEspDevice()
    let lease = readSysctlInt("machdep.elden_esp_rw_lease") ?? -1
    let mbSvc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("ErhaiBootMailbox"))
    let hasMailbox = (mbSvc != 0)
    if mbSvc != 0 { IOObjectRelease(mbSvc) }
    let fm = FileManager.default
    let healthyAgent = fm.fileExists(atPath: "/System/Library/LaunchAgents/org.erhai.boot-healthy.plist")
        || fm.fileExists(atPath: "/Library/LaunchAgents/org.erhai.boot-healthy.plist")
        || fm.fileExists(atPath: "/Library/LaunchAgents/org.elden.boot-healthy.plist")

    print("EldenEspDisk : \(dev.devPath) (LBA \(dev.firstLba)..\(dev.firstLba + dev.blocks - 1), \((dev.blocks * 4096) >> 20) MiB)")
    print("RW Lease     : \(lease) s (\(lease > 0 ? "RW ARMED" : "LOCKED RO"))")
    print("BootGuard    : ErhaiBootMailbox=\(hasMailbox ? "UP" : "MISSING") | healthy-agent=\(healthyAgent ? "INSTALLED" : "NOT INSTALLED")")
    if let rootBytes = findLiveRootDiskTotalBytes() {
        print("RootDisk     : \(rootBytes >> 20) MiB (\(rootBytes) B) | store-seed=\(shngSeed2Prefix(rootBytes))")
    }
    if hasMailbox && !healthyAgent {
        fputs("[WARN] Neither org.erhai.boot-healthy.plist nor org.elden.boot-healthy.plist found in /Library/LaunchAgents — install one so successful boots clear macos_nvram counters!\n", stderr)
    }
    if geteuid() == 0 {
        try withMountedEsp(dev, writable: false) { mnt in
            let darwin = mnt.appendingPathComponent("EFI/DARWIN")
            let boot = darwin.appendingPathComponent("BOOT.BIN")
            let prev = darwin.appendingPathComponent("BOOT.PREV.BIN")
            let legacyPrev = darwin.appendingPathComponent("BOOT.BIN.prev")
            let id = darwin.appendingPathComponent("IDENTITY.BIN")
            if fm.fileExists(atPath: boot.path) {
                let sz = ((try? fm.attributesOfItem(atPath: boot.path)[.size]) as? NSNumber)?.uint64Value ?? 0
                let h = (try? sha256Hex(file: boot, noCache: true)) ?? "?"
                print("BOOT.BIN     : \(sz) B | sha256=\(h)")
            }
            if fm.fileExists(atPath: prev.path) {
                let h = (try? sha256Hex(file: prev, noCache: true)) ?? "?"
                print("BOOT.PREV.BIN: sha256=\(h) (UEFI auto-rollback active)")
            } else {
                print("BOOT.PREV.BIN: (none)")
            }
            if fm.fileExists(atPath: legacyPrev.path) {
                let h = (try? sha256Hex(file: legacyPrev, noCache: true)) ?? "?"
                print("BOOT.BIN.prev: sha256=\(h) (legacy backup; apply will migrate to BOOT.PREV.BIN)")
            }
            if fm.fileExists(atPath: id.path) {
                let sz = ((try? fm.attributesOfItem(atPath: id.path)[.size]) as? NSNumber)?.uint64Value ?? 0
                let h = (try? sha256Hex(file: id, noCache: true)) ?? "?"
                var validity = ""
                if let raw = try? Data(contentsOf: id) {
                    do {
                        try validateDridV2Identity(raw)
                        validity = " | DRID v2 valid"
                    } catch {
                        validity = " | INVALID (\(error))"
                    }
                }
                print("IDENTITY.BIN : \(sz) B | sha256=\(h)\(validity)")
            } else {
                print("IDENTITY.BIN : MISSING (Apple ID / iCloud requires EFI/DARWIN/IDENTITY.BIN; run 'sudo elden-ota ensure-identity')")
            }
        }
    } else {
        print("(Run with sudo to inspect mounted EFI/DARWIN/BOOT.BIN, BOOT.PREV.BIN & IDENTITY.BIN hashes)")
    }
}

func cmdVerify(_ bootPath: String, expectedSha: String?) throws {
    let srcUrl = URL(fileURLWithPath: bootPath)
    let sha = try validateBootBin(srcUrl, expectedSha: expectedSha)
    print("PASS: \(srcUrl.lastPathComponent) passed all elden-ota hardware & boot-args gates (sha256=\(sha))")
}

struct ApplyOptions {
    let expectedSha: String?
    let doReboot: Bool
    let allowNoBackup: Bool
    let forceBattery: Bool
    let keepScreenLock: Bool
    let repairIdentity: Bool
}

func cmdApply(_ bootPath: String, opts: ApplyOptions) throws {
    guard geteuid() == 0 else { throw OtaError.rootRequired }
    try checkBatterySafe(forceBattery: opts.forceBattery)
    let srcUrl = URL(fileURLWithPath: bootPath).resolvingSymlinksInPath()
    let newSha = try validateBootBin(srcUrl, expectedSha: opts.expectedSha)
    if let liveBytes = findLiveRootDiskTotalBytes() {
        let bootData = try Data(contentsOf: srcUrl, options: .mappedIfSafe)
        if let seedBytes = extractEmbeddedDataSeedLogicalBytes(bootData), seedBytes != liveBytes {
            let bootMib = seedBytes >> 20
            let liveMib = liveBytes >> 20
            throw OtaError.safetyCheckFailed(
                "DATA-SEED MISMATCH: \(srcUrl.lastPathComponent) targets \(bootMib) MiB (seed \(shngSeed2Prefix(seedBytes))) "
                + "but this tablet's live sda19 system disk is \(liveMib) MiB (seed \(shngSeed2Prefix(liveBytes)))! "
                + "Refusing to flash (would trigger NativeRamBlock state 7 / volatile RAM root). "
                + "Update scan/disk.json size_mib to \(liveMib) and re-assemble."
            )
        }
    }
    if opts.repairIdentity {
        try cmdEnsureIdentity(fromFile: nil, forceBattery: opts.forceBattery, updating: true)
    }
    let newSize = ((try? FileManager.default.attributesOfItem(atPath: srcUrl.path)[.size]) as? NSNumber)?.uint64Value ?? 0
    let dev = try findEldenEspDevice()
    print("[1/4] Validated \(srcUrl.lastPathComponent) (sha256=\(newSha.prefix(12))...)")

    try withMountedEsp(dev, writable: true) { mnt in
        try requireStandaloneEsp(mnt)
        let darwin = mnt.appendingPathComponent("EFI/DARWIN")
        let boot = darwin.appendingPathComponent("BOOT.BIN")
        let prev = darwin.appendingPathComponent("BOOT.PREV.BIN")
        let legacyPrev = darwin.appendingPathComponent("BOOT.BIN.prev")
        let prevTmp = darwin.appendingPathComponent("BOOT.PREV.TMP")
        let tmp = darwin.appendingPathComponent("BOOT.BIN.tmp")
        let id = darwin.appendingPathComponent("IDENTITY.BIN")

        let fm = FileManager.default
        let idShaBefore = fm.fileExists(atPath: id.path) ? try sha256Hex(file: id, noCache: true) : nil
        if fm.fileExists(atPath: tmp.path) { try fm.removeItem(at: tmp) }
        if fm.fileExists(atPath: prevTmp.path) { try fm.removeItem(at: prevTmp) }

        if fm.fileExists(atPath: boot.path) {
            let oldSha = try sha256Hex(file: boot, noCache: true)
            let oldSize = ((try? fm.attributesOfItem(atPath: boot.path)[.size]) as? NSNumber)?.uint64Value ?? 0
            if oldSha == newSha {
                print("[2/4] ESP BOOT.BIN already matches \(newSha.prefix(12)) (rewriting cleanly anyway)")
            } else {
                let free = ((try? fm.attributesOfFileSystem(forPath: mnt.path)[.systemFreeSize]) as? NSNumber)?.uint64Value ?? 0
                let prevSize = fm.fileExists(atPath: prev.path)
                    ? (((try? fm.attributesOfItem(atPath: prev.path)[.size]) as? NSNumber)?.uint64Value ?? 0)
                    : 0
                let legacySize = fm.fileExists(atPath: legacyPrev.path)
                    ? (((try? fm.attributesOfItem(atPath: legacyPrev.path)[.size]) as? NSNumber)?.uint64Value ?? 0)
                    : 0
                // Need room for backup + staged BOOT.BIN.tmp + 32 MiB FAT headroom
                let margin: UInt64 = 32 * 1024 * 1024
                let needBackup = oldSize + newSize + margin

                if free >= needBackup {
                    try renewEspRwLease(seconds: 120)
                    try fm.copyItem(at: boot, to: prevTmp)
                    try fullSyncFile(prevTmp)
                    try atomicReplaceFile(from: prevTmp, to: prev)
                    if fm.fileExists(atPath: legacyPrev.path) { try? fm.removeItem(at: legacyPrev) }
                    print("[2/4] Backed up previous BOOT.BIN (\(oldSha.prefix(12))) -> BOOT.PREV.BIN (atomic; UEFI auto-rollback armed)")
                } else if (prevSize + legacySize) > 0 && (free + prevSize + legacySize) >= needBackup {
                    try renewEspRwLease(seconds: 120)
                    if fm.fileExists(atPath: legacyPrev.path) { try fm.removeItem(at: legacyPrev) }
                    if fm.fileExists(atPath: prev.path) { try fm.removeItem(at: prev) }
                    try fm.copyItem(at: boot, to: prev)
                    try fullSyncFile(prev)
                    fullSyncDirectory(darwin)
                    print("[2/4] Backed up previous BOOT.BIN (\(oldSha.prefix(12))) -> BOOT.PREV.BIN (reclaimed old backup)")
                } else {
                    let msg = "Insufficient ESP free space to update BOOT.PREV.BIN (free=\(free >> 20) MiB, reclaimable=\((prevSize + legacySize) >> 20) MiB, need=\(needBackup >> 20) MiB)"
                    if opts.allowNoBackup {
                        fputs("[WARN] \(msg) — skipping backup due to --allow-no-backup (existing BOOT.PREV.BIN may be stale)\n", stderr)
                    } else {
                        throw OtaError.safetyCheckFailed("\(msg); free space on ESP or pass --allow-no-backup")
                    }
                }
            }
        }

        // Renew RW lease before writing staged BOOT.BIN.tmp
        try renewEspRwLease(seconds: 120)
        try fm.copyItem(at: srcUrl, to: tmp)
        try fullSyncFile(tmp)

        let readbackSha = try sha256Hex(file: tmp, noCache: true)
        guard readbackSha == newSha else {
            try? fm.removeItem(at: tmp)
            throw OtaError.verificationFailed("Uncached ESP readback SHA-256 mismatch! got=\(readbackSha) expected=\(newSha)")
        }

        // Renew RW lease immediately prior to atomic POSIX rename(tmp, BOOT.BIN)
        try renewEspRwLease(seconds: 120)
        try atomicReplaceFile(from: tmp, to: boot)

        if let before = idShaBefore {
            let after = try sha256Hex(file: id, noCache: true)
            guard before == after else {
                throw OtaError.verificationFailed("IDENTITY.BIN changed unexpectedly!")
            }
            print("[3/4] Verified BOOT.BIN=\(readbackSha.prefix(12)) (F_FULLFSYNC + F_NOCACHE) & IDENTITY.BIN=\(after.prefix(12)) preserved")
        } else {
            print("[3/4] Verified BOOT.BIN=\(readbackSha.prefix(12)) (F_FULLFSYNC + F_NOCACHE)")
        }
    }

    let cleared = (try? clearBootGuardAttempts(strict: false)) ?? false
    finalizeLoginLockAndSync(keepScreenLock: opts.keepScreenLock)
    let lockNote = opts.keepScreenLock ? "autoLoginUserScreenLocked preserved" : "autoLoginUserScreenLocked cleared"
    let guardNote = cleared ? "boot-guard attempts cleared" : "boot-guard clear skipped"
    print("[4/4] PASS: fsck_msdos -n OK, RW lease revoked (RO), \(guardNote), APFS synced (\(lockNote))!")
    if opts.doReboot {
        print("Rebooting into updated BOOT.BIN now...")
        fflush(stdout)
        _ = runCmd("/sbin/reboot", [])
    }
}

func cmdRollback(doReboot: Bool, forceBattery: Bool, keepScreenLock: Bool) throws {
    guard geteuid() == 0 else { throw OtaError.rootRequired }
    try checkBatterySafe(forceBattery: forceBattery)
    let dev = try findEldenEspDevice()
    try withMountedEsp(dev, writable: true) { mnt in
        try requireStandaloneEsp(mnt)
        let darwin = mnt.appendingPathComponent("EFI/DARWIN")
        let boot = darwin.appendingPathComponent("BOOT.BIN")
        let prevPrimary = darwin.appendingPathComponent("BOOT.PREV.BIN")
        let prevLegacy = darwin.appendingPathComponent("BOOT.BIN.prev")
        let tmp = darwin.appendingPathComponent("BOOT.BIN.tmp")
        let fm = FileManager.default
        let prev: URL
        if fm.fileExists(atPath: prevPrimary.path) {
            prev = prevPrimary
        } else if fm.fileExists(atPath: prevLegacy.path) {
            fputs("[WARN] Using legacy EFI/DARWIN/BOOT.BIN.prev backup (UEFI auto-rollback uses BOOT.PREV.BIN)\n", stderr)
            prev = prevLegacy
        } else {
            throw OtaError.verificationFailed("No EFI/DARWIN/BOOT.PREV.BIN (or legacy BOOT.BIN.prev) backup found on ESP")
        }
        let prevSha = try validateBootBin(prev, expectedSha: nil)
        if fm.fileExists(atPath: tmp.path) { try fm.removeItem(at: tmp) }

        try renewEspRwLease(seconds: 120)
        try fm.copyItem(at: prev, to: tmp)
        try fullSyncFile(tmp)

        let rb = try sha256Hex(file: tmp, noCache: true)
        guard rb == prevSha else {
            try? fm.removeItem(at: tmp)
            throw OtaError.verificationFailed("Uncached rollback readback mismatch (got=\(rb) expected=\(prevSha))")
        }

        try renewEspRwLease(seconds: 120)
        try atomicReplaceFile(from: tmp, to: boot)
        print("Restored \(prev.lastPathComponent) -> BOOT.BIN atomically (sha256=\(prevSha.prefix(12)), F_FULLFSYNC + F_NOCACHE)")
    }
    let cleared = (try? clearBootGuardAttempts(strict: false)) ?? false
    finalizeLoginLockAndSync(keepScreenLock: keepScreenLock)
    let lockNote = keepScreenLock ? "autoLoginUserScreenLocked preserved" : "autoLoginUserScreenLocked cleared"
    let guardNote = cleared ? "boot-guard attempts cleared" : "boot-guard clear skipped"
    print("PASS: Rollback verified with fsck_msdos -n, lease locked RO, \(guardNote) (\(lockNote)).")
    if doReboot { _ = runCmd("/sbin/reboot", []) }
}

let kBannedOplusTouchFwSha256 = "3e3596895975b28459b1937ea35c819b96386b82cbdcc9c61592af8488db702b"

func validateUefiBinary(_ url: URL, expectedSha: String?, paired: Bool = false) throws -> String {
    guard FileManager.default.fileExists(atPath: url.path) else {
        throw OtaError.safetyCheckFailed("UniXNU.efi not found: \(url.path)")
    }
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    guard data.count >= 65536 && data.count <= 2 * 1024 * 1024 else {
        throw OtaError.safetyCheckFailed("Implausible UniXNU.efi size: \(data.count) B (expected 64 KiB..2 MiB)")
    }
    guard data[0] == 0x4D && data[1] == 0x5A else {
        throw OtaError.safetyCheckFailed("UniXNU.efi missing PE/COFF 'MZ' header")
    }
    if !paired && containsAscii(data, "elden-gh-abi-") {
        throw OtaError.safetyCheckFailed("Gunyah requires a matched UniXNU.efi and BOOT.BIN transaction")
    }
    let sha = try sha256Hex(file: url, noCache: false)
    if let exp = expectedSha?.lowercased(), sha != exp {
        throw OtaError.safetyCheckFailed("UniXNU.efi SHA-256 mismatch (got=\(sha) expected=\(exp))")
    }
    return sha
}

func validateTouchFwBinary(_ url: URL) throws -> String {
    guard FileManager.default.fileExists(atPath: url.path) else {
        throw OtaError.safetyCheckFailed("Touch firmware not found: \(url.path)")
    }
    let sz = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.uint64Value ?? 0
    guard sz >= 253952 && sz <= 524288 else {
        throw OtaError.safetyCheckFailed("Unexpected TB322FC touch FW size \(sz) B (expected 253952..524288 B)")
    }
    let sha = try sha256Hex(file: url, noCache: false)
    if sha == kBannedOplusTouchFwSha256 {
        throw OtaError.safetyCheckFailed("REFUSING banned OnePlus touch firmware (\(sha.prefix(12))...)")
    }
    return sha
}

func cmdApplyUefi(_ efiPath: String, expectedSha: String?, touchFwPath: String?, forceBattery: Bool) throws {
    guard geteuid() == 0 else { throw OtaError.rootRequired }
    try checkBatterySafe(forceBattery: forceBattery)
    let efiUrl = URL(fileURLWithPath: efiPath).resolvingSymlinksInPath()
    let efiSha = try validateUefiBinary(efiUrl, expectedSha: expectedSha)
    var touchUrl: URL? = nil
    var touchSha: String? = nil
    if let tp = touchFwPath {
        let u = URL(fileURLWithPath: tp).resolvingSymlinksInPath()
        touchSha = try validateTouchFwBinary(u)
        touchUrl = u
    }
    let dev = try findEldenEspDevice()
    print("[1/3] Validated UniXNU.efi (sha256=\(efiSha.prefix(12))...)" + (touchSha.map { " + touch.bin (\($0.prefix(12))...)" } ?? ""))

    try withMountedEsp(dev, writable: true) { mnt in
        try requireStandaloneEsp(mnt)
        let fm = FileManager.default
        let bootDir = mnt.appendingPathComponent("EFI/BOOT")
        let uxDir = mnt.appendingPathComponent("EFI/UniXNU")
        let idFile = mnt.appendingPathComponent("EFI/DARWIN/IDENTITY.BIN")
        let idBefore = fm.fileExists(atPath: idFile.path) ? try sha256Hex(file: idFile, noCache: true) : nil

        try fm.createDirectory(at: bootDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: uxDir, withIntermediateDirectories: true)

        let bootaa64 = bootDir.appendingPathComponent("BOOTAA64.EFI")
        let bootaa64Prev = bootDir.appendingPathComponent("BOOTAA64.PREV.EFI")
        let unixnuDst = uxDir.appendingPathComponent("UniXNU.efi")

        let currentBoot = fm.fileExists(atPath: bootaa64.path) ? try sha256Hex(file: bootaa64, noCache: true) : nil
        if let currentBoot, currentBoot != efiSha {
            try renewEspRwLease(seconds: 120)
            let ptmp = bootDir.appendingPathComponent("BOOTAA64.PREV.TMP")
            if fm.fileExists(atPath: ptmp.path) { try fm.removeItem(at: ptmp) }
            try fm.copyItem(at: bootaa64, to: ptmp)
            try fullSyncFile(ptmp)
            try atomicReplaceFile(from: ptmp, to: bootaa64Prev)
        }

        for dst in [bootaa64, unixnuDst] {
            if fm.fileExists(atPath: dst.path), try sha256Hex(file: dst, noCache: true) == efiSha { continue }
            try renewEspRwLease(seconds: 120)
            let tmp = dst.appendingPathExtension("tmp")
            if fm.fileExists(atPath: tmp.path) { try fm.removeItem(at: tmp) }
            try fm.copyItem(at: efiUrl, to: tmp)
            try fullSyncFile(tmp)
            let rb = try sha256Hex(file: tmp, noCache: true)
            guard rb == efiSha else {
                try? fm.removeItem(at: tmp)
                throw OtaError.verificationFailed("Uncached readback mismatch for \(dst.lastPathComponent)")
            }
            try atomicReplaceFile(from: tmp, to: dst)
        }

        if let tu = touchUrl, let tsha = touchSha {
            try renewEspRwLease(seconds: 120)
            let tdst = uxDir.appendingPathComponent("touch.bin")
            let ttmp = uxDir.appendingPathComponent("touch.bin.tmp")
            if fm.fileExists(atPath: ttmp.path) { try fm.removeItem(at: ttmp) }
            try fm.copyItem(at: tu, to: ttmp)
            try fullSyncFile(ttmp)
            let rb = try sha256Hex(file: ttmp, noCache: true)
            guard rb == tsha else {
                try? fm.removeItem(at: ttmp)
                throw OtaError.verificationFailed("Uncached readback mismatch for touch.bin")
            }
            try atomicReplaceFile(from: ttmp, to: tdst)
        }

        if let before = idBefore {
            let after = try sha256Hex(file: idFile, noCache: true)
            guard before == after else {
                throw OtaError.verificationFailed("IDENTITY.BIN changed unexpectedly!")
            }
        }
        print("[2/3] Atomically updated BOOTAA64.EFI + UniXNU.efi" + (touchUrl != nil ? " + touch.bin" : ""))
    }
    print("[3/3] PASS: fsck_msdos -n OK, RW lease revoked (RO).")
}

func cmdExportScan(_ outDirPath: String) throws {
    guard geteuid() == 0 else { throw OtaError.rootRequired }
    let outDir = URL(fileURLWithPath: outDirPath)
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    let dev = try findEldenEspDevice()
    var copied: [String] = []
    try withMountedEsp(dev, writable: false) { mnt in
        let fm = FileManager.default
        let scanDir = mnt.appendingPathComponent("EFI/DARWIN/scan")
        for name in ["disk.json", "root-inventory.json", "apple.trustcache"] {
            let src = scanDir.appendingPathComponent(name)
            if fm.fileExists(atPath: src.path) {
                let dst = outDir.appendingPathComponent(name)
                if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
                try fm.copyItem(at: src, to: dst)
                copied.append(name)
            }
        }
        let ver = mnt.appendingPathComponent("EFI/DARWIN/VERSION")
        if fm.fileExists(atPath: ver.path) {
            let dst = outDir.appendingPathComponent("VERSION")
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.copyItem(at: ver, to: dst)
            copied.append("VERSION")
        }
    }
    print("PASS: exported \(copied.count) file(s) from macos_esp (RO) -> \(outDir.path): \(copied.joined(separator: ", "))")
}

func scanDiskBytes(_ scan: [String: Any]) -> UInt64? {
    let mib: UInt64 = 1 << 20
    if let count = scan["size_mib"] as? NSNumber {
        guard let size = UInt64(exactly: count), size > 0, size <= UInt64.max / mib else { return nil }
        return size * mib
    }
    // Older Linux scans store only the APFS extent. The backup GPT occupies the final MiB.
    guard let main = scan["main"] as? [String: Any],
          let offsetNumber = main["offset"] as? NSNumber,
          let sizeNumber = main["size"] as? NSNumber,
          let offset = UInt64(exactly: offsetNumber),
          let size = UInt64(exactly: sizeNumber), size > 0,
          offset <= UInt64.max - mib, size <= UInt64.max - mib - offset else { return nil }
    return offset + size + mib
}

func cmdSaveScan(_ srcDirPath: String, forceBattery: Bool) throws {
    guard geteuid() == 0 else { throw OtaError.rootRequired }
    try checkBatterySafe(forceBattery: forceBattery)
    let srcDir = URL(fileURLWithPath: srcDirPath)
    let fm = FileManager.default
    let required = ["disk.json", "root-inventory.json", "apple.trustcache"]
    for name in required {
        guard fm.fileExists(atPath: srcDir.appendingPathComponent(name).path) else {
            throw OtaError.safetyCheckFailed("Missing required scan file: \(srcDir.appendingPathComponent(name).path)")
        }
    }
    if let liveBytes = findLiveRootDiskTotalBytes() {
        let djUrl = srcDir.appendingPathComponent("disk.json")
        guard let djData = try? Data(contentsOf: djUrl),
              let obj = (try? JSONSerialization.jsonObject(with: djData)) as? [String: Any] else {
            throw OtaError.safetyCheckFailed("Invalid or unreadable JSON: \(djUrl.path)")
        }
        guard let parsedBytes = scanDiskBytes(obj) else {
            throw OtaError.safetyCheckFailed("Cannot determine logical disk size from \(djUrl.path)")
        }
        if parsedBytes != liveBytes {
            throw OtaError.safetyCheckFailed(
                "SCAN DISK-SIZE MISMATCH: \(djUrl.path) targets \(parsedBytes >> 20) MiB (seed \(shngSeed2Prefix(parsedBytes))) "
                + "but this tablet's live sda19 system disk is \(liveBytes >> 20) MiB (seed \(shngSeed2Prefix(liveBytes)))! "
                + "Use the scan from this tablet's matching system disk."
            )
        }
    }
    let dev = try findEldenEspDevice()
    try withMountedEsp(dev, writable: true) { mnt in
        let scanDir = mnt.appendingPathComponent("EFI/DARWIN/scan")
        try fm.createDirectory(at: scanDir, withIntermediateDirectories: true)
        for name in required {
            try renewEspRwLease(seconds: 120)
            let src = srcDir.appendingPathComponent(name)
            let dst = scanDir.appendingPathComponent(name)
            let tmp = scanDir.appendingPathComponent(name + ".tmp")
            if fm.fileExists(atPath: tmp.path) { try fm.removeItem(at: tmp) }
            try fm.copyItem(at: src, to: tmp)
            try fullSyncFile(tmp)
            try atomicReplaceFile(from: tmp, to: dst)
        }
    }
    print("PASS: saved EFI/DARWIN/scan/{disk.json,root-inventory.json,apple.trustcache} to macos_esp (fsck_msdos -n OK).")
}

private let dridMagic = Data([0x44, 0x52, 0x49, 0x44]) // "DRID"
private let dridIdentityBytes = 64
private let dridPlaceholderMac = Data([0x02, 0x50, 0x49, 0x41, 0x4E, 0x01])
private let dridAlphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)

func crc32Ieee(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in data {
        crc ^= UInt32(byte)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? ((crc >> 1) ^ 0xEDB8_8320) : (crc >> 1)
        }
    }
    return crc ^ 0xFFFF_FFFF
}

private func isUpperAsciiAlnum(_ byte: UInt8) -> Bool {
    (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A)
}

private func validateDridCore(_ data: Data) throws {
    let bytes = [UInt8](data)
    guard bytes.count == dridIdentityBytes, Data(bytes.prefix(4)) == dridMagic else {
        throw OtaError.verificationFailed("Not a valid 64-byte DRID identity record")
    }
    let version = UInt16(bytes[4]) | (UInt16(bytes[5]) << 8)
    let reserved = UInt16(bytes[6]) | (UInt16(bytes[7]) << 8)
    guard version == 2, reserved == 0,
          bytes[22..<28].allSatisfy({ $0 == 0 }),
          bytes[55..<60].allSatisfy({ $0 == 0 }) else {
        throw OtaError.verificationFailed("Unsupported DRID version or non-zero reserved bytes")
    }
    let expectedCrc = UInt32(bytes[60])
        | (UInt32(bytes[61]) << 8)
        | (UInt32(bytes[62]) << 16)
        | (UInt32(bytes[63]) << 24)
    let actualCrc = crc32Ieee(Data(bytes.prefix(60)))
    guard expectedCrc == actualCrc else {
        throw OtaError.verificationFailed(
            String(format: "DRID CRC-32 mismatch (got 0x%08x, expected 0x%08x)", actualCrc, expectedCrc)
        )
    }
    let ecid = bytes[8..<16]
    guard ecid.contains(where: { $0 != 0 }) else {
        throw OtaError.verificationFailed("ECID must be 8 non-zero bytes")
    }
    guard bytes[28..<38].allSatisfy(isUpperAsciiAlnum) else {
        throw OtaError.verificationFailed("serial must be 10 uppercase ASCII alphanumeric chars")
    }
    guard bytes[38..<55].allSatisfy(isUpperAsciiAlnum) else {
        throw OtaError.verificationFailed("MLB must be 17 uppercase ASCII alphanumeric chars")
    }
}

private func validDridMac(_ data: Data) -> Bool {
    let mac = data[16..<22]
    return data[16] & 1 == 0 && mac.contains(where: { $0 != 0 }) && mac != dridPlaceholderMac
}

func validateDridV2Identity(_ data: Data) throws {
    try validateDridCore(data)
    guard validDridMac(data) else {
        throw OtaError.verificationFailed("Wi-Fi MAC must be a valid non-placeholder unicast address")
    }
}

private func randomDridMac() -> [UInt8] {
    var mac = [UInt8](repeating: 0, count: 6)
    repeat {
        arc4random_buf(&mac, mac.count)
        mac[0] = (mac[0] | 0x02) & ~0x01
    } while mac.allSatisfy({ $0 == 0 }) || Data(mac) == dridPlaceholderMac
    return mac
}

private func withDridChecksum(_ body: Data) -> Data {
    var crc = crc32Ieee(body).littleEndian
    return body + withUnsafeBytes(of: &crc) { Data($0) }
}

func generateDridV2Identity() -> Data {
    var ecid = [UInt8](repeating: 0, count: 8)
    while ecid.allSatisfy({ $0 == 0 }) {
        arc4random_buf(&ecid, ecid.count)
    }

    func randomToken(_ count: Int) -> [UInt8] {
        var raw = [UInt8](repeating: 0, count: count)
        arc4random_buf(&raw, raw.count)
        // Alphabet has exact length 32, so byte & 0x1F is uniformly distributed with zero bias.
        return raw.map { dridAlphabet[Int($0 & 0x1F)] }
    }

    var body = Data()
    body.reserveCapacity(dridIdentityBytes)
    body.append(dridMagic)
    body.append(contentsOf: [0x02, 0x00, 0x00, 0x00])
    body.append(contentsOf: ecid)
    body.append(contentsOf: randomDridMac())
    body.append(contentsOf: [UInt8](repeating: 0, count: 6))
    body.append(contentsOf: randomToken(10))
    body.append(contentsOf: randomToken(17))
    body.append(contentsOf: [UInt8](repeating: 0, count: 5))
    return withDridChecksum(body)
}

private func writeAtomicallyToEsp(_ data: Data, dst: URL) throws -> String {
    let fm = FileManager.default
    try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
    let tmp = dst.appendingPathExtension("tmp")
    if fm.fileExists(atPath: tmp.path) { try fm.removeItem(at: tmp) }
    try data.write(to: tmp, options: [])
    try fullSyncFile(tmp)
    let expectedSha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    let readbackSha = try sha256Hex(file: tmp, noCache: true)
    guard readbackSha == expectedSha else {
        try? fm.removeItem(at: tmp)
        throw OtaError.verificationFailed("Uncached readback mismatch for \(dst.lastPathComponent)")
    }
    try atomicReplaceFile(from: tmp, to: dst)
    guard try sha256Hex(file: dst, noCache: true) == expectedSha else {
        throw OtaError.verificationFailed("Post-rename readback mismatch for \(dst.lastPathComponent)")
    }
    return readbackSha
}

func cmdVerifyIdentity(_ path: String) throws {
    let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    let data = try Data(contentsOf: url)
    try validateDridV2Identity(data)
    let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    print("PASS: \(url.lastPathComponent) is a valid 64-byte DRID v2 identity (sha256=\(sha.prefix(12)))")
}

private func readIdentityFile(_ url: URL) throws -> Data? {
    do {
        return try Data(contentsOf: url)
    } catch CocoaError.fileReadNoSuchFile {
        return nil
    }
}

private func identityFingerprint(_ data: Data) -> String {
    SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
}

private func sameDridCore(_ a: Data, _ b: Data) -> Bool {
    a[8..<16] == b[8..<16] && a[28..<55] == b[28..<55]
}

private struct EspIdentities {
    let primaryURL: URL
    let backupURL: URL
    let primary: Data?
    let backup: Data?

    init(_ root: URL) throws {
        primaryURL = root.appendingPathComponent("EFI/DARWIN/IDENTITY.BIN")
        backupURL = root.appendingPathComponent("EFI/elden-installer/backup/IDENTITY.BIN")
        primary = try readIdentityFile(primaryURL)
        backup = try readIdentityFile(backupURL)
    }

    // Only a record whose original checksum, version, ECID, serial and MLB all
    // verify can supply identity fields. Never bless damaged data with a new CRC.
    func recover() -> (String, Data)? {
        var repair: Data?
        for (action, record) in [("preserved", primary), ("restored_from_backup", backup)] {
            guard let record, (try? validateDridCore(record)) != nil else { continue }
            if let repair, !sameDridCore(repair, record) { continue }
            if validDridMac(record) { return (action, record) }
            repair = record
        }
        guard let repair else { return nil }
        var body = repair.prefix(60)
        body.replaceSubrange(16..<22, with: randomDridMac())
        return ("repaired_mac", withDridChecksum(body))
    }

    func sync(staged: Data?, updating: Bool) throws -> (String, String) {
        let action: String
        let chosen: Data
        if let (source, recovered) = recover() {
            if let staged, staged != recovered && !(source == "repaired_mac" && sameDridCore(staged, recovered)) {
                throw OtaError.safetyCheckFailed("IDENTITY MISMATCH: --from-file conflicts with the recoverable device identity.")
            }
            action = source
            chosen = staged ?? recovered
        } else if let staged {
            action = "installed_from_file"
            chosen = staged
        } else if primary?.isEmpty == false || backup?.isEmpty == false {
            guard updating else {
                throw OtaError.safetyCheckFailed("Invalid IDENTITY.BIN and no usable backup. Refusing to silently rotate ECID.")
            }
            return ("deferred", "")
        } else {
            action = "generated"
            chosen = generateDridV2Identity()
        }

        try validateDridV2Identity(chosen)
        for record in [primary, backup].compactMap({ $0 }) where !record.isEmpty && record != chosen {
            let archive = backupURL.deletingLastPathComponent()
                .appendingPathComponent("identity-originals/\(identityFingerprint(record)).bin")
            if try readIdentityFile(archive) != record {
                _ = try writeAtomicallyToEsp(record, dst: archive)
            }
        }
        if primary != chosen {
            _ = try writeAtomicallyToEsp(chosen, dst: primaryURL)
        }
        if backup != chosen {
            _ = try writeAtomicallyToEsp(chosen, dst: backupURL)
        }
        return (action, identityFingerprint(chosen))
    }
}

func cmdEnsureIdentity(fromFile: String?, forceBattery: Bool, updating: Bool = false) throws {
    guard geteuid() == 0 else { throw OtaError.rootRequired }
    try checkBatterySafe(forceBattery: forceBattery)
    let staged = try fromFile.map { path in
        let raw = try Data(contentsOf: URL(fileURLWithPath: path).resolvingSymlinksInPath())
        try validateDridV2Identity(raw)
        return raw
    }
    let dev = try findEldenEspDevice()
    // Re-read under the write lease if anything changed or needs repair.
    let synced = try withMountedEsp(dev, writable: false) { root -> String? in
        let files = try EspIdentities(root)
        guard let live = files.primary, live == files.backup, staged == nil || staged == live,
              (try? validateDridV2Identity(live)) != nil else { return nil }
        return identityFingerprint(live)
    }
    let (resultAction, resultSha) = try synced.map { ("preserved", $0) } ?? withMountedEsp(dev, writable: true) { root in
        try renewEspRwLease(seconds: 120)
        return try EspIdentities(root).sync(staged: staged, updating: updating)
    }

    if resultAction == "deferred" {
        fputs("[WARN] 设备身份文件损坏，已保留原件并继续更新系统。\n", stderr)
    } else if resultAction == "preserved" {
        print("PASS: EFI/DARWIN/IDENTITY.BIN already present and valid (preserved, sha256=\(resultSha)).")
    } else {
        preservePrevHardwareUuidForEldenUnlock()
        try writeIdentityAutoHealedMarker(action: resultAction)
        print("PASS: EFI/DARWIN/IDENTITY.BIN written (\(resultAction), sha256=\(resultSha), fsck_msdos -n OK). Reboot for DarwinLoader to apply Serial/MLB/ECID.")
    }
}

private let kIdentityAutoHealedMarkerPath = "/Users/Shared/elden-identity-autohealed.json"
private let kSecureTokenHealedMarkerPath  = "/Users/Shared/elden-secure-token-healed.json"

func currentBootSessionUUID() -> String? {
    var size: Int = 0
    guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname("kern.bootsessionuuid", &buf, &size, nil, 0) == 0 else { return nil }
    let s = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
    return s.isEmpty ? nil : s
}

func writeSharedMarkerJSON(_ path: String, payload: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    let tmp = URL(fileURLWithPath: "\(path).tmp.\(UUID().uuidString)")
    try data.write(to: tmp, options: .withoutOverwriting)
    defer { Darwin.unlink(tmp.path) }
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tmp.path)
    try fullSyncFile(tmp)
    try atomicReplaceFile(from: tmp, to: URL(fileURLWithPath: path))
}

func writeIdentityAutoHealedMarker(action: String) throws {
    guard let bootUUID = currentBootSessionUUID() else {
        throw OtaError.sysctlFailed("Cannot identify current boot for pending IDENTITY.BIN")
    }
    try writeSharedMarkerJSON(kIdentityAutoHealedMarkerPath, payload: [
        "action": action,
        "boot_session_uuid": bootUUID,
        "pending_reboot": true,
        "timestamp": Int(Date().timeIntervalSince1970),
    ])
}

func readDeviceTreeData(path: String, property: String) -> Data? {
    let entry = IORegistryEntryFromPath(kIOMainPortDefault, path)
    guard entry != 0 else { return nil }
    defer { IOObjectRelease(entry) }
    guard let prop = IORegistryEntryCreateCFProperty(entry, property as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
        return nil
    }
    if let d = prop as? Data { return d }
    if let n = prop as? NSNumber {
        var v = n.uint32Value.littleEndian
        return Data(bytes: &v, count: 4)
    }
    return nil
}

func readUniqueChipId() -> Data? {
    guard let data = readDeviceTreeData(path: "IODeviceTree:/chosen", property: "unique-chip-id"),
          data.count >= 8,
          data.contains(where: { $0 != 0 }) else {
        return nil
    }
    return data
}

func hasNoEffaceableStorageFlag() -> Bool {
    guard let data = readDeviceTreeData(path: "IODeviceTree:/defaults", property: "no-effaceable-storage"),
          data.count >= 4 else {
        return false
    }
    let v = UInt32(data[0]) | (UInt32(data[1]) << 8) | (UInt32(data[2]) << 16) | (UInt32(data[3]) << 24)
    return v == 1
}

/// Exact parity with KeyStoreStandIn.cpp deviceKey() + fvValidateBlob() / fvDeviceMac():
///   devKey = SHA256("UniXNU AppleKeyStore v1" || /chosen/unique-chip-id)
///   outerTag = HMAC-SHA256(devKey, "FV-DMAC" || blob[0..<112])[0..<16]
func deriveKeyStoreDeviceKey(uniqueChipId: Data) -> Data {
    var msg = Data("UniXNU AppleKeyStore v1".utf8)
    msg.append(uniqueChipId)
    return Data(SHA256.hash(data: msg))
}

func isSupportedTokenBlob(_ blob: Data, expectedType: UInt32) -> Bool {
    guard blob.count == 128 else { return false }
    let wantMagic: [UInt8] = expectedType == 1 ? [0x45, 0x46, 0x54, 0x31] : [0x45, 0x46, 0x56, 0x31]
    guard Array(blob.prefix(4)) == wantMagic else { return false }
    let blobType = UInt32(blob[4]) | (UInt32(blob[5]) << 8) | (UInt32(blob[6]) << 16) | (UInt32(blob[7]) << 24)
    let blobVer  = UInt32(blob[12]) | (UInt32(blob[13]) << 8) | (UInt32(blob[14]) << 16) | (UInt32(blob[15]) << 24)
    return blobType == expectedType && blobVer == 1
}

func verifyFvDeviceMac(blob: Data, expectedType: UInt32, devKey: Data) -> Bool {
    guard devKey.count == 32, isSupportedTokenBlob(blob, expectedType: expectedType) else { return false }
    var macInput = Data("FV-DMAC".utf8)
    macInput.append(blob.prefix(112))
    let mac = HMAC<SHA256>.authenticationCode(for: macInput, using: SymmetricKey(data: devKey))
    return Data(mac.prefix(16)) == blob.subdata(in: 112..<128)
}

func fvBlobFlags(_ blob: Data) -> UInt32 {
    guard blob.count >= 12 else { return 0 }
    return UInt32(blob[8]) | (UInt32(blob[9]) << 8) | (UInt32(blob[10]) << 16) | (UInt32(blob[11]) << 24)
}

typealias APFSGetUnlockRecordFn = @convention(c) (UnsafePointer<CChar>, UnsafePointer<UInt8>, UnsafeMutablePointer<Unmanaged<CFData>?>) -> Int32
typealias APFSRemoveUnlockRecordFn = @convention(c) (UnsafePointer<CChar>, UnsafePointer<UInt8>) -> Int32

final class APFSUnlockOps {
    let handle: UnsafeMutableRawPointer
    let getUnlockRecord: APFSGetUnlockRecordFn
    let removeUnlockRecord: APFSRemoveUnlockRecordFn

    init?() {
        guard let h = dlopen("/System/Library/PrivateFrameworks/APFS.framework/APFS", RTLD_LAZY) else { return nil }
        guard let gSym = dlsym(h, "APFSVolumeGetUnlockRecord"),
              let rSym = dlsym(h, "APFSVolumeRemoveUnlockRecord") else {
            dlclose(h)
            return nil
        }
        self.handle = h
        self.getUnlockRecord = unsafeBitCast(gSym, to: APFSGetUnlockRecordFn.self)
        self.removeUnlockRecord = unsafeBitCast(rSym, to: APFSRemoveUnlockRecordFn.self)
    }

    deinit { dlclose(handle) }

    func get(bsdName: String, uuid: UUID) throws -> Data {
        var u = uuid.uuid
        var outRef: Unmanaged<CFData>? = nil
        let rc: Int32 = bsdName.withCString { cName in
            withUnsafeBytes(of: &u) { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                return getUnlockRecord(cName, base, &outRef)
            }
        }
        guard rc == 0, let ref = outRef else {
            throw OtaError.commandFailed("Cannot inspect APFS unlock record (rc=\(rc))")
        }
        return ref.takeRetainedValue() as Data
    }

    func remove(bsdName: String, uuid: UUID) -> Int32 {
        var u = uuid.uuid
        return bsdName.withCString { cName in
            withUnsafeBytes(of: &u) { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                return removeUnlockRecord(cName, base)
            }
        }
    }
}

struct DataVolumeSecurityInfo: Equatable {
    let bsdName: String
    let volumeGroupUUID: String
    let fileVaultOff: Bool
}

func isUnencryptedDataVolume(_ fde: CmdResult, _ info: [String: Any]) -> Bool {
    let status = fde.out.trimmingCharacters(in: .whitespacesAndNewlines)
    guard fde.code == 0, status == "FileVault is Off." || status == "FileVault is Off" else { return false }
    guard info["FileVault"] as? Bool == false else { return false }
    let flags = ["Encrypted", "Encryption", "EncryptionThisVolumeProper"].compactMap { info[$0] }
    return !flags.isEmpty && flags.allSatisfy { ($0 as? Bool) == false }
}

func resolveUnencryptedDataVolume() throws -> DataVolumeSecurityInfo {
    let fde = runCmd("/usr/bin/fdesetup", ["status"])
    let info = runCmd("/usr/sbin/diskutil", ["info", "-plist", "/System/Volumes/Data"])
    guard info.code == 0,
          let data = info.out.data(using: .utf8),
          let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
          let bsd = dict["DeviceIdentifier"] as? String, !bsd.isEmpty else {
        throw OtaError.commandFailed("Failed to inspect /System/Volumes/Data via diskutil info -plist")
    }
    let group = dict["APFSVolumeGroupID"] ?? dict["APFSVolumeGroupUUID"] ?? dict["VolumeUUID"]
    guard let groupUUID = group as? String, UUID(uuidString: groupUUID) != nil else {
        throw OtaError.commandFailed("Failed to determine APFS VolumeGroupUUID for /System/Volumes/Data")
    }
    return DataVolumeSecurityInfo(bsdName: bsd, volumeGroupUUID: groupUUID,
                                  fileVaultOff: isUnencryptedDataVolume(fde, dict))
}

func parseDataVolumeLocalCryptoUsers(_ res: CmdResult, localIDs: Set<UUID>) throws -> [UUID] {
    guard res.code == 0,
          let data = res.out.data(using: .utf8),
          let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
          let users = dict["Users"] as? [[String: Any]] else {
        throw OtaError.commandFailed("Cannot enumerate APFS users")
    }
    var out: [UUID] = []
    for u in users {
        guard let uuidStr = u["APFSCryptoUserUUID"] as? String, let parsed = UUID(uuidString: uuidStr) else {
            throw OtaError.commandFailed("Invalid APFS user UUID")
        }
        // diskutil can omit the type. A positive local directory match is required.
        if let type = u["APFSCryptoUserType"] as? String, !type.isEmpty, type != "LocalOpenDirectory" {
            guard !localIDs.contains(parsed) else {
                throw OtaError.commandFailed("Conflicting APFS and directory user types")
            }
            continue
        }
        guard localIDs.contains(parsed), !out.contains(parsed) else {
            throw OtaError.commandFailed("Unresolved or duplicate local APFS user")
        }
        out.append(parsed)
    }
    return out
}

struct LocalHumanUser: Equatable {
    let name: String
    let generatedUUID: UUID
    let hasSecureTokenTag: Bool
    let hasDisabledSecureTokenTag: Bool
}

func listLocalHumanUsers() throws -> [LocalHumanUser] {
    let res = runCmd("/usr/bin/dscl", [".", "-list", "/Users", "UniqueID"])
    guard res.code == 0, !res.out.isEmpty else { throw OtaError.commandFailed("Cannot enumerate local accounts") }
    var out: [LocalHumanUser] = []
    for line in res.out.split(separator: "\n") {
        let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard parts.count == 2, let uid = Int(parts[1]) else {
            throw OtaError.commandFailed("Invalid local account list")
        }
        guard uid >= 500, uid < 65000 else { continue }
        let name = parts[0]
        if name.hasPrefix("_") || name == "nobody" || name == "daemon" { continue }
        let guidRes = runCmd("/usr/bin/dscl", [".", "-read", "/Users/\(name)", "GeneratedUID"])
        let guidStr = guidRes.out
            .replacingOccurrences(of: "GeneratedUID:", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let authRes = runCmd("/usr/bin/dscl", [".", "-read", "/Users/\(name)", "AuthenticationAuthority"])
        guard guidRes.code == 0, let uuid = UUID(uuidString: guidStr),
              !out.contains(where: { $0.generatedUUID == uuid }),
              authRes.code == 0, authRes.out.hasPrefix("AuthenticationAuthority:") else {
            throw OtaError.commandFailed("Incomplete local account metadata")
        }
        let authStr = authRes.out
        out.append(LocalHumanUser(
            name: name,
            generatedUUID: uuid,
            hasSecureTokenTag: authStr.contains(";SecureToken;"),
            hasDisabledSecureTokenTag: authStr.contains(";DisabledTags;SecureToken")
        ))
    }
    return out
}

// The text report associates Volume Owner with the preceding APFS user UUID.
// A recovery key or another account's owner bit cannot prove a local re-grant.
func parseVolumeOwners(_ result: CmdResult) throws -> Set<UUID> {
    guard result.code == 0 else { throw OtaError.commandFailed("Cannot inspect APFS volume owners") }
    var owners = Set<UUID>()
    var current: UUID?
    for line in result.out.split(separator: "\n") {
        let fields = line.split(whereSeparator: \.isWhitespace)
        if let header = fields.first, header.hasPrefix("+") {
            current = fields.last.flatMap { UUID(uuidString: String($0)) }
        } else if let current, fields.suffix(3) == ["Volume", "Owner:", "Yes"] {
            owners.insert(current)
        }
    }
    return owners
}

func readIfPresent(_ url: URL) throws -> Data? {
    do {
        return try Data(contentsOf: url)
    } catch CocoaError.fileReadNoSuchFile {
        return nil
    }
}

struct SecureTokenInspection: Equatable {
    var staleAccess: Data?
    var staleUsers: [LocalHumanUser] = []
    var staleRecords: [UUID: Data] = [:]
    var pendingUsers = Set<UUID>()
    var validOwners = Set<UUID>()

    var needsCleanup: Bool { staleAccess != nil || !staleUsers.isEmpty }
    var healthy: Bool { !needsCleanup && pendingUsers.isEmpty && !validOwners.isEmpty }
}

func inspectSecureToken(users: [LocalHumanUser], apfsList: CmdResult, owners: Set<UUID>,
                        access: Data?, deviceKey: Data, pending: Set<UUID>,
                        getRecord: ((UUID) throws -> Data)?) throws -> SecureTokenInspection {
    guard let getRecord else { throw OtaError.commandFailed("APFS unlock record API unavailable") }
    let ids = try parseDataVolumeLocalCryptoUsers(apfsList, localIDs: Set(users.map(\.generatedUUID)))
    var valid = Set<UUID>()
    var result = SecureTokenInspection()
    for id in ids {
        let blob = try getRecord(id)
        guard isSupportedTokenBlob(blob, expectedType: 2) else {
            throw OtaError.safetyCheckFailed("Unrecognized APFS unlock record")
        }
        if verifyFvDeviceMac(blob: blob, expectedType: 2, devKey: deviceKey) {
            valid.insert(id)
        } else {
            result.staleRecords[id] = blob
        }
    }

    let stale = Set(result.staleRecords.keys)
    let active = users.filter { !$0.hasDisabledSecureTokenTag }
    let activeIDs = Set(active.map(\.generatedUUID))
    let tagged = Set(active.filter(\.hasSecureTokenTag).map(\.generatedUUID))
    result.staleUsers = active.filter { stale.contains($0.generatedUUID) }
    if let access {
        guard let plist = try PropertyListSerialization.propertyList(from: access, options: [], format: nil) as? [String: Any],
              let token = plist["SecureAccessToken"] as? Data,
              isSupportedTokenBlob(token, expectedType: 1) else {
            throw OtaError.safetyCheckFailed("Unrecognized Preboot token")
        }
        if verifyFvDeviceMac(blob: token, expectedType: 1, devKey: deviceKey) {
            if fvBlobFlags(token) == 0 {
                result.validOwners = valid.intersection(tagged).intersection(owners)
            }
        } else if !activeIDs.isEmpty && valid.isEmpty && stale.isSubset(of: activeIDs) {
            // The token is shared. Preserve it if another user still has a valid or protected record.
            result.staleAccess = access
        }
    }
    let expected = pending.union(tagged).union(stale.intersection(activeIDs))
    result.pendingUsers = expected.subtracting(result.validOwners)
    return result
}

func performSecureTokenCleanup(_ inspection: SecureTokenInspection,
                               backup: (Data) throws -> Void,
                               recheck: () throws -> SecureTokenInspection,
                               removeTag: (String) -> Int32,
                               removeRecord: (UUID) throws -> Int32,
                               removeAccess: (Data) throws -> Void,
                               restartDirectory: () -> Int32) throws {
    guard inspection.needsCleanup else { return }
    if let raw = inspection.staleAccess { try backup(raw) }
    guard try recheck() == inspection else {
        throw OtaError.verificationFailed("SecureToken state changed during inspection")
    }
    // Keep the mismatched record as evidence for retries if the tag update fails.
    for user in inspection.staleUsers {
        if user.hasSecureTokenTag && removeTag(user.name) != 0 {
            throw OtaError.commandFailed("Failed to clear stale token tag")
        }
        let rc = try removeRecord(user.generatedUUID)
        guard rc == 0 else {
            throw OtaError.commandFailed("APFSVolumeRemoveUnlockRecord failed (rc=\(rc))")
        }
    }
    if let raw = inspection.staleAccess { try removeAccess(raw) }
    guard restartDirectory() == 0 else {
        throw OtaError.commandFailed("Failed to refresh opendirectoryd")
    }
}

func backupStaleToken(_ data: Data, source: URL, backup: URL) throws {
    try data.write(to: backup, options: .withoutOverwriting)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
    try fullSyncFile(backup)
    guard try Data(contentsOf: backup) == data, try Data(contentsOf: source) == data else {
        throw OtaError.verificationFailed("Token changed or backup verification failed")
    }
}

enum SecureTokenMode { case manual, boot, verify, dryRun }

private let tokenStateURL = URL(fileURLWithPath: "/var/root/elden-secure-token.json")

struct SecureTokenState: Codable {
    enum Phase: String, Codable { case cleaning, pendingLogin = "pending_login", healthy, failed }
    let boot: String
    let identity: String
    var phase: Phase
    var pendingUsers: Set<UUID>

    static func resume(_ previous: SecureTokenState?, mode: SecureTokenMode, boot: String,
                       identity: String) -> (state: SecureTokenState, verifyOnly: Bool, skip: Bool) {
        let prior = previous?.identity == identity ? previous : nil
        let sameBoot = mode == .boot && prior?.boot == boot
        let state = SecureTokenState(boot: boot, identity: identity, phase: .pendingLogin,
                                     pendingUsers: prior?.pendingUsers ?? [])
        return (state, mode == .verify || sameBoot, sameBoot && prior?.phase == .healthy)
    }

    var publicStatus: [String: Any] {
        ["boot_session_uuid": boot, "identity": identity, "status": phase.rawValue,
         "healed": phase == .healthy, "pending_users": pendingUsers.count,
         "timestamp": Int(Date().timeIntervalSince1970)]
    }

    func save() throws {
        // Only the private journal contains account IDs or controls a subsequent repair.
        try JSONEncoder().encode(self).write(to: tokenStateURL, options: .atomic)
        try fullSyncFile(tokenStateURL)
        try writeSharedMarkerJSON(kSecureTokenHealedMarkerPath, payload: publicStatus)
    }
}

/// A boot check may clean once per boot and device/volume identity. Follow-up checks
/// can confirm a re-grant but never repeat a partially completed cleanup.
func cmdHealSecureToken(mode: SecureTokenMode) throws -> Int32 {
    let dryRun = mode == .dryRun
    guard dryRun || geteuid() == 0 else { throw OtaError.rootRequired }
    guard hasNoEffaceableStorageFlag(), let chipId = readUniqueChipId() else {
        print("SKIP: SecureToken requires an active device identity and no-effaceable-storage = 1.")
        return 0
    }
    guard let boot = currentBootSessionUUID() else {
        throw OtaError.sysctlFailed("Cannot identify current boot for SecureToken inspection")
    }
    var lock: Int32 = -1
    defer { if lock >= 0 { Darwin.close(lock) } }
    if !dryRun {
        lock = Darwin.open("/var/run/elden-secure-token.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX) == 0 else {
            throw OtaError.commandFailed("Cannot lock SecureToken inspection")
        }
    }

    let vol = try resolveUnencryptedDataVolume()
    guard vol.fileVaultOff else {
        throw OtaError.safetyCheckFailed("Refusing to modify SecureToken on encrypted/FileVault volume \(vol.bsdName)")
    }
    let identity = SHA256.hash(data: chipId + Data(vol.volumeGroupUUID.utf8)).map { String(format: "%02x", $0) }.joined()
    let previous = try readIfPresent(tokenStateURL).map { try JSONDecoder().decode(SecureTokenState.self, from: $0) }
    let check = SecureTokenState.resume(previous, mode: mode, boot: boot, identity: identity)
    var state = check.state
    if check.skip {
        print("SKIP: SecureToken already verified this boot.")
        return 0
    }

    do {
        let deviceKey = deriveKeyStoreDeviceKey(uniqueChipId: chipId)
        let tokenURL = URL(fileURLWithPath: "/System/Volumes/Preboot/\(vol.volumeGroupUUID)/var/db/secureaccesstoken.plist")
        guard let ops = APFSUnlockOps() else { throw OtaError.commandFailed("APFS unlock record API unavailable") }
        func inspect() throws -> SecureTokenInspection {
            let users = try listLocalHumanUsers()
            let args = ["apfs", "listUsers", "/System/Volumes/Data"]
            return try inspectSecureToken(
                users: users, apfsList: runCmd("/usr/sbin/diskutil", args + ["-plist"]),
                owners: parseVolumeOwners(runCmd("/usr/sbin/diskutil", args)),
                access: readIfPresent(tokenURL), deviceKey: deviceKey, pending: state.pendingUsers,
                getRecord: { try ops.get(bsdName: vol.bsdName, uuid: $0) })
        }

        let inspection = try inspect()
        state.pendingUsers = inspection.pendingUsers
        if inspection.healthy {
            state.phase = .healthy
            if !dryRun { try state.save() }
            print("PASS: SecureToken healthy on \(vol.bsdName) (validUsers=\(inspection.validOwners.count), EFT1/EFV1 and Volume Owner verified).")
            return 0
        }
        if inspection.needsCleanup {
            if dryRun {
                print("WOULD_HEAL: mismatchedAccessToken=\(inspection.staleAccess != nil), staleUnlockRecords=\(inspection.staleUsers.count)")
                return 0
            }
            guard !check.verifyOnly else {
                throw OtaError.verificationFailed("SecureToken mismatch remains after the boot check")
            }
            state.phase = .cleaning
            try state.save()
            try performSecureTokenCleanup(inspection, backup: { raw in
                let backup = URL(fileURLWithPath: "/var/root/secureaccesstoken.plist.bak.\(UUID().uuidString)")
                try backupStaleToken(raw, source: tokenURL, backup: backup)
            }, recheck: {
                guard try resolveUnencryptedDataVolume() == vol else {
                    throw OtaError.safetyCheckFailed("Data volume or encryption state changed during inspection")
                }
                return try inspect()
            }, removeTag: { name in
                runCmd("/usr/bin/dscl", [".", "-delete", "/Users/\(name)", "AuthenticationAuthority", ";SecureToken;"]).code
            }, removeRecord: { id in
                guard try ops.get(bsdName: vol.bsdName, uuid: id) == inspection.staleRecords[id] else {
                    throw OtaError.verificationFailed("APFS record changed during repair")
                }
                return ops.remove(bsdName: vol.bsdName, uuid: id)
            }, removeAccess: { raw in
                guard try Data(contentsOf: tokenURL) == raw else {
                    throw OtaError.verificationFailed("Preboot token changed during repair")
                }
                try FileManager.default.removeItem(at: tokenURL)
            }, restartDirectory: {
                runCmd("/usr/bin/killall", ["opendirectoryd"]).code
            })
        }
        state.phase = .pendingLogin
        if !dryRun { try state.save() }
        print("PENDING: SecureToken awaits login and verified Volume Owner status (pendingUsers=\(state.pendingUsers.count)).")
        return 75
    } catch {
        if !dryRun {
            state.phase = .failed
            do { try state.save() } catch { fputs("ERROR: Cannot record SecureToken failure: \(error)\n", stderr) }
        }
        throw error
    }
}

func cmdSelfTestSecureToken() throws {
    let chipA = Data(repeating: 0xA5, count: 8)
    let chipB = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])
    let keyA = deriveKeyStoreDeviceKey(uniqueChipId: chipA)
    let keyB = deriveKeyStoreDeviceKey(uniqueChipId: chipB)

    func makeBlob(magic: String, type: UInt32, key: Data) -> Data {
        var b = Data(repeating: 0, count: 128)
        b.replaceSubrange(0..<4, with: Data(magic.utf8))
        var t = type.littleEndian
        var v = UInt32(1).littleEndian
        b.replaceSubrange(4..<8, with: Data(bytes: &t, count: 4))
        b.replaceSubrange(12..<16, with: Data(bytes: &v, count: 4))
        var msg = Data("FV-DMAC".utf8)
        msg.append(b.prefix(112))
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: key))
        b.replaceSubrange(112..<128, with: Data(mac.prefix(16)))
        return b
    }

    let eftA = makeBlob(magic: "EFT1", type: 1, key: keyA)
    let efvA = makeBlob(magic: "EFV1", type: 2, key: keyA)
    guard verifyFvDeviceMac(blob: eftA, expectedType: 1, devKey: keyA),
          verifyFvDeviceMac(blob: efvA, expectedType: 2, devKey: keyA),
          !verifyFvDeviceMac(blob: eftA, expectedType: 1, devKey: keyB),
          !verifyFvDeviceMac(blob: efvA, expectedType: 2, devKey: keyB),
          !verifyFvDeviceMac(blob: eftA, expectedType: 2, devKey: keyA),
          !verifyFvDeviceMac(blob: Data(repeating: 0, count: 127), expectedType: 1, devKey: keyA) else {
        throw OtaError.verificationFailed("SecureToken EFT1/EFV1 HMAC self-test failed")
    }
    print("PASS: elden-ota SecureToken EFT1/EFV1 HMAC self-test OK.")

    let account = UUID(), other = UUID()
    let active = LocalHumanUser(name: "fixture", generatedUUID: account, hasSecureTokenTag: true, hasDisabledSecureTokenTag: false)
    let disabled = LocalHumanUser(name: "fixture", generatedUUID: account, hasSecureTokenTag: true, hasDisabledSecureTokenTag: true)
    let cleared = LocalHumanUser(name: "fixture", generatedUUID: account, hasSecureTokenTag: false, hasDisabledSecureTokenTag: false)
    let off = CmdResult(code: 0, out: "FileVault is Off.\n")
    let plain = ["FileVault": false, "Encryption": false]
    let failed = CmdResult(code: 1, out: "")
    func plist(_ value: Any) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
    }
    func list(_ ids: [UUID]) throws -> CmdResult {
        let data = try plist(["Users": ids.map { ["APFSCryptoUserUUID": $0.uuidString] }])
        return CmdResult(code: 0, out: String(decoding: data, as: UTF8.self))
    }
    let one = try list([account]), none = try list([])
    let currentToken = try plist(["SecureAccessToken": eftA])
    let staleToken = try plist(["SecureAccessToken": makeBlob(magic: "EFT1", type: 1, key: keyB)])
    let staleRecord = makeBlob(magic: "EFV1", type: 2, key: keyB)
    let ownerText = "+-- \(account)\n|   Volume Owner: Yes\n+-- \(other)\n    Volume Owner: No\n"
    let owners = try parseVolumeOwners(CmdResult(code: 0, out: ownerText))
    func inspect(_ user: LocalHumanUser, _ rows: CmdResult, _ token: Data?, _ ownerIDs: Set<UUID>,
                 pending: Set<UUID> = [], get: ((UUID) throws -> Data)?) throws -> SecureTokenInspection {
        try inspectSecureToken(users: [user], apfsList: rows, owners: ownerIDs, access: token,
                               deviceKey: keyA, pending: pending, getRecord: get)
    }
    let valid: (UUID) -> Data = { _ in efvA }
    let stale: (UUID) -> Data = { _ in staleRecord }
    guard isUnencryptedDataVolume(off, plain),
          !isUnencryptedDataVolume(failed, plain),
          !isUnencryptedDataVolume(off, [:]),
          !isUnencryptedDataVolume(off, ["FileVault": true, "Encryption": false]),
          !isUnencryptedDataVolume(off, ["FileVault": false, "Encrypted": true]),
          (try? inspect(active, failed, currentToken, [], get: valid)) == nil,
          (try? inspect(active, CmdResult(code: 0, out: "invalid"), currentToken, [], get: valid)) == nil,
          (try? inspect(active, list([other]), currentToken, [], get: valid)) == nil,
          (try? inspect(active, none, currentToken, [], get: nil)) == nil,
          (try? inspect(active, one, currentToken, []) { _ in throw OtaError.commandFailed("fixture") }) == nil,
          (try? inspect(active, one, currentToken, []) { _ in Data() }) == nil,
          (try? inspect(active, one, Data(), [], get: valid)) == nil,
          (try? parseVolumeOwners(failed)) == nil else {
        throw OtaError.verificationFailed("SecureToken incomplete inspection accepted")
    }
    print("PASS: SecureToken inspection failures blocked.")

    let cleanup = try inspect(active, one, staleToken, [], get: stale)
    let waiting = try inspect(cleared, none, nil, [], pending: cleanup.pendingUsers, get: valid)
    let recovered = try inspect(active, one, currentToken, owners, pending: waiting.pendingUsers, get: valid)
    let unresolved = try [
        inspect(active, none, currentToken, [], get: valid),
        inspect(active, none, nil, [], get: valid),
        inspect(disabled, one, staleToken, [], get: stale),
        inspect(cleared, none, nil, [], get: valid),
        inspect(active, one, nil, owners, get: valid),
        inspect(active, one, currentToken, [other], get: valid),
        inspect(active, one, currentToken, owners, pending: [other], get: valid),
        inspect(cleared, one, currentToken, owners, get: valid),
        waiting,
    ]
    guard owners == [account], cleanup.staleUsers == [active], cleanup.staleAccess == staleToken,
          waiting.pendingUsers == [account], unresolved.allSatisfy({ !$0.healthy && !$0.needsCleanup }),
          recovered.healthy, recovered.validOwners == [account] else {
        throw OtaError.verificationFailed("SecureToken re-grant verification failed")
    }
    print("PASS: SecureToken pending login and same-user Volume Owner verified.")

    let steps = ["backup", "recheck", "tag", "record", "access", "restart"]
    for failure in 0...steps.count {
        var calls: [String] = []
        func step(_ name: String) -> Int32 {
            calls.append(name)
            return calls.count == failure + 1 ? 1 : 0
        }
        let applied: Void? = try? performSecureTokenCleanup(cleanup, backup: { _ in
            if step("backup") != 0 { throw OtaError.commandFailed("fixture") }
        }, recheck: {
            step("recheck") == 0 ? cleanup : recovered
        }, removeTag: { _ in step("tag") }, removeRecord: { _ in step("record") }, removeAccess: { _ in
            if step("access") != 0 { throw OtaError.commandFailed("fixture") }
        }, restartDirectory: { step("restart") })
        guard (applied != nil) == (failure == steps.count), calls == Array(steps.prefix(failure + 1)) else {
            throw OtaError.verificationFailed("SecureToken cleanup failed to stop at step \(failure)")
        }
    }
    print("PASS: SecureToken partial cleanup stopped at every failed step.")

    for phase in [SecureTokenState.Phase.cleaning, .failed, .pendingLogin, .healthy] {
        let previous = SecureTokenState(boot: "boot", identity: "device", phase: phase,
                                        pendingUsers: phase == .healthy ? [] : [account])
        let restart = SecureTokenState.resume(previous, mode: .boot, boot: "boot", identity: "device")
        let reboot = SecureTokenState.resume(previous, mode: .boot, boot: "next", identity: "device")
        let changed = SecureTokenState.resume(previous, mode: .boot, boot: "boot", identity: "other")
        let verify = SecureTokenState.resume(nil, mode: .verify, boot: "boot", identity: "device")
        guard previous.publicStatus["healed"] as? Bool == (phase == .healthy),
              restart.verifyOnly, restart.skip == (phase == .healthy),
              !reboot.verifyOnly, reboot.state.pendingUsers == previous.pendingUsers,
              !changed.verifyOnly, changed.state.pendingUsers.isEmpty, verify.verifyOnly else {
            throw OtaError.verificationFailed("SecureToken boot journal replayed a cleanup")
        }
    }
    print("PASS: SecureToken boot and identity replay checks OK.")
}

func readCurrentPlatformUuid() -> String? {
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
    guard svc != 0 else { return nil }
    defer { IOObjectRelease(svc) }
    guard let prop = IORegistryEntryCreateCFProperty(svc, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
          let uuid = prop as? String else {
        return nil
    }
    let trimmed = uuid.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

/// Before activating a brand-new DRID v2 IDENTITY.BIN (which changes ECID / IOPlatformUUID on next boot),
/// record the pre-migration IOPlatformUUID in EldenUnlock's root-only directory so elden-unlockd can
/// transparently re-encrypt existing PIN/Gesture/Face vaults on first login without locking out the user.
func preservePrevHardwareUuidForEldenUnlock() {
    let unlockDir = "/Library/Application Support/org.elden.EldenUnlock"
    let vaultPath = "\(unlockDir)/vault.json"
    let prevPath = "\(unlockDir)/prev_hw_uuid"
    let fm = FileManager.default
    guard fm.fileExists(atPath: vaultPath), !fm.fileExists(atPath: prevPath) else { return }
    guard let uuid = readCurrentPlatformUuid() else { return }
    let tmpPath = "\(prevPath).tmp.\(getpid())"
    let data = Data((uuid + "\n").utf8)
    let fd = open(tmpPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    guard fd >= 0 else { return }
    fchmod(fd, 0o600)
    fchown(fd, 0, 0)
    let ok = data.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return false }
        return write(fd, base, raw.count) == raw.count
    }
    let synced = fsync(fd) == 0
    close(fd)
    if ok && synced && rename(tmpPath, prevPath) == 0 {
        chmod(prevPath, 0o600)
        chown(prevPath, 0, 0)
        print("INFO: Saved pre-migration IOPlatformUUID for seamless EldenUnlock vault transition.")
    } else {
        unlink(tmpPath)
    }
}

func printUsage() {
    fputs("""
    Usage:
      elden-ota status
      elden-ota verify <BOOT.BIN> [--expected-sha256 <hex>]
      elden-ota verify-identity <IDENTITY.BIN>
      elden-ota clear-attempts
      sudo elden-ota ensure-identity [--from-file <IDENTITY.BIN>] [--for-update] [--force-battery]
      sudo elden-ota heal-secure-token [--dry-run]
      sudo elden-ota apply <BOOT.BIN> [--expected-sha256 <hex>] [--repair-identity] [--reboot] [--allow-no-backup] [--force-battery] [--keep-screen-lock]
      sudo elden-ota apply-uefi <UniXNU.efi> [--expected-sha256 <hex>] [--touch-fw <touch.bin>] [--force-battery]
      sudo elden-ota export-scan <out-dir>
      sudo elden-ota save-scan <scan-dir> [--force-battery]
      sudo elden-ota rollback [--reboot] [--force-battery] [--keep-screen-lock]

    Notes:
      - Backs up previous image to EFI/DARWIN/BOOT.PREV.BIN (UEFI DarwinLoader auto-falls back after 2 failed boots).
      - Requires AC Power or battery >= 50% (fails closed if pmset fails; override with --force-battery).
      - Clears com.apple.loginwindow autoLoginUserScreenLocked by default for headless reboot safety;
        pass --keep-screen-lock to preserve it.

    """, stderr)
}

func main() {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let cmd = args.first else {
        printUsage()
        exit(2)
    }
    let rest = Array(args.dropFirst())
    func flag(_ name: String) -> String? {
        guard let i = rest.firstIndex(of: name), i + 1 < rest.count else { return nil }
        return rest[i + 1]
    }
    do {
        switch cmd {
        case "-h", "--help", "help":
            printUsage()
        case "status":
            try cmdStatus()
        case "verify":
            guard let path = rest.first, !path.hasPrefix("-") else {
                throw OtaError.usage("verify requires <BOOT.BIN>")
            }
            try cmdVerify(path, expectedSha: flag("--expected-sha256"))
        case "verify-identity":
            guard let path = rest.first, !path.hasPrefix("-") else {
                throw OtaError.usage("verify-identity requires <IDENTITY.BIN>")
            }
            try cmdVerifyIdentity(path)
        case "ensure-identity":
            try cmdEnsureIdentity(
                fromFile: flag("--from-file"),
                forceBattery: rest.contains("--force-battery"),
                updating: rest.contains("--for-update")
            )
        case "heal-secure-token":
            exit(try cmdHealSecureToken(mode: rest.contains("--dry-run") ? .dryRun : .manual))
        case "boot-secure-token":
            exit(try cmdHealSecureToken(mode: .boot))
        case "verify-secure-token":
            exit(try cmdHealSecureToken(mode: .verify))
        case "--self-test-secure-token":
            try cmdSelfTestSecureToken()
        case "clear-attempts":
            try cmdClearAttempts()
        case "apply":
            guard let path = rest.first, !path.hasPrefix("-") else {
                throw OtaError.usage("apply requires <BOOT.BIN>")
            }
            let opts = ApplyOptions(
                expectedSha: flag("--expected-sha256"),
                doReboot: rest.contains("--reboot"),
                allowNoBackup: rest.contains("--allow-no-backup"),
                forceBattery: rest.contains("--force-battery"),
                keepScreenLock: rest.contains("--keep-screen-lock"),
                repairIdentity: rest.contains("--repair-identity")
            )
            try cmdApply(path, opts: opts)
        case "apply-uefi":
            guard let path = rest.first, !path.hasPrefix("-") else {
                throw OtaError.usage("apply-uefi requires <UniXNU.efi>")
            }
            try cmdApplyUefi(
                path,
                expectedSha: flag("--expected-sha256"),
                touchFwPath: flag("--touch-fw"),
                forceBattery: rest.contains("--force-battery")
            )
        case "export-scan":
            guard let outDir = rest.first, !outDir.hasPrefix("-") else {
                throw OtaError.usage("export-scan requires <out-dir>")
            }
            try cmdExportScan(outDir)
        case "save-scan":
            guard let srcDir = rest.first, !srcDir.hasPrefix("-") else {
                throw OtaError.usage("save-scan requires <scan-dir>")
            }
            try cmdSaveScan(srcDir, forceBattery: rest.contains("--force-battery"))
        case "rollback":
            try cmdRollback(
                doReboot: rest.contains("--reboot"),
                forceBattery: rest.contains("--force-battery"),
                keepScreenLock: rest.contains("--keep-screen-lock")
            )
        default:
            throw OtaError.usage("unknown command '\(cmd)'")
        }
    } catch {
        fputs("ERROR: \(error)\n", stderr)
        exit(1)
    }
}

#if ELDEN_PAIR_OTA
pairMain()
#else
main()
#endif
