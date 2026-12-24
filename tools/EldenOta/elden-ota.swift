// SPDX-License-Identifier: BSD-2-Clause-Patent
// elden-ota — Safe on-device BOOT.BIN updater for Lenovo Legion Y700 Gen 4 (TB322FC / elden).
// Uses NativeUfs + EldenEspDisk lease-gated macos_esp (default RO; root arms machdep.elden_esp_rw_lease).
// Strictly NEVER touches sda1..sda15 or sda19; preserves DRID v2 EFI/DARWIN/IDENTITY.BIN byte-for-byte.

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

func sha256Hex(file url: URL) throws -> String {
    let fh = try FileHandle(forReadingFrom: url)
    defer { try? fh.close() }
    var hasher = SHA256()
    while true {
        let chunk = fh.readData(ofLength: 1024 * 1024)
        if chunk.isEmpty { break }
        hasher.update(data: chunk)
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
        throw OtaError.sysctlFailed("\(name)=\(value) errno=\(errno) (\(String(cString: strerror(errno))))")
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

func checkBatterySafe() throws {
    let r = runCmd("/usr/bin/pmset", ["-g", "batt"])
    if r.out.contains("AC Power") { return }
    if let range = r.out.range(of: #"\d+%"#, options: .regularExpression) {
        let pctStr = r.out[range].dropLast()
        if let pct = Int(pctStr), pct >= 35 { return }
        throw OtaError.safetyCheckFailed("Battery too low for OTA (\(pctStr)%, require >= 35% or AC power)")
    }
}

func validateBootBin(_ path: URL, expectedSha: String?) throws -> String {
    let attrs = try FileManager.default.attributesOfItem(atPath: path.path)
    let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
    guard size >= 80 * 1024 * 1024 && size <= 300 * 1024 * 1024 else {
        throw OtaError.safetyCheckFailed("BOOT.BIN size \(size) B outside safe range 80..300 MiB")
    }
    let sha = try sha256Hex(file: path)
    if let exp = expectedSha?.lowercased(), !exp.isEmpty, sha != exp {
        throw OtaError.verificationFailed("Input SHA-256 mismatch: got \(sha), expected \(exp)")
    }
    // Stream-scan for required safety markers & banned OnePlus strings
    let data = try Data(contentsOf: path, options: .mappedIfSafe)
    let required: [String] = ["EldenAw88461:", "erhai-boot-guard="]
    for marker in required {
        if data.range(of: Data(marker.utf8)) == nil {
            throw OtaError.safetyCheckFailed("Missing required marker '\(marker)' in \(path.lastPathComponent)")
        }
    }
    let banned: [String] = ["org.erhai.driver.ErhaiPump", "org.erhai.driver.ErhaiPenCharger", "org.erhai.driver.ErhaiKeyboard", "ErhaiAudio: AW88261"]
    for bad in banned {
        if data.range(of: Data(bad.utf8)) != nil {
            throw OtaError.safetyCheckFailed("Banned OnePlus marker '\(bad)' found in \(path.lastPathComponent)")
        }
    }
    return sha
}

func withMountedEsp<T>(_ dev: EspDeviceInfo, writable: Bool, body: (URL) throws -> T) throws -> T {
    if writable && geteuid() != 0 { throw OtaError.rootRequired }
    _ = runCmd("/usr/sbin/diskutil", ["unmount", "force", dev.devPath])

    var leaseArmed = false
    if writable {
        try writeSysctlInt("machdep.elden_esp_rw_lease", 120)
        leaseArmed = true
        usleep(250_000) // Allow IOMedia::isWritable() notification to settle
    }
    defer {
        if leaseArmed {
            try? writeSysctlInt("machdep.elden_esp_rw_lease", 0)
        }
    }

    let mnt = URL(fileURLWithPath: "/private/tmp/elden-ota-esp-\(getpid())-\(UInt32.random(in: 1000...9999))")
    try FileManager.default.createDirectory(at: mnt, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: mnt) }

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

    sync()
    let uRes = runCmd("/usr/sbin/diskutil", ["unmount", dev.devPath])
    if uRes.code != 0 {
        _ = runCmd("/usr/sbin/diskutil", ["unmount", "force", dev.devPath])
    }

    if writable {
        try? writeSysctlInt("machdep.elden_esp_rw_lease", 0)
        leaseArmed = false
        let fsck = runCmd("/sbin/fsck_msdos", ["-n", dev.rawDevPath])
        if fsck.code != 0 {
            throw OtaError.verificationFailed("fsck_msdos -n \(dev.rawDevPath) FAILED (\(fsck.code)):\n\(fsck.out)")
        }
    }
    if let err = bodyErr { throw err }
    return outVal!
}

func clearAutoLoginLockAndSync() {
    _ = runCmd("/usr/bin/defaults", ["delete", "/Library/Preferences/com.apple.loginwindow", "autoLoginUserScreenLocked"])
    sync()
}

func cmdStatus() throws {
    let dev = try findEldenEspDevice()
    let lease = readSysctlInt("machdep.elden_esp_rw_lease") ?? -1
    print("EldenEspDisk : \(dev.devPath) (LBA \(dev.firstLba)..\(dev.firstLba + dev.blocks - 1), \((dev.blocks * 4096) >> 20) MiB)")
    print("RW Lease     : \(lease) s (\(lease > 0 ? "RW ARMED" : "LOCKED RO"))")
    if geteuid() == 0 {
        try withMountedEsp(dev, writable: false) { mnt in
            let darwin = mnt.appendingPathComponent("EFI/DARWIN")
            let boot = darwin.appendingPathComponent("BOOT.BIN")
            let prev = darwin.appendingPathComponent("BOOT.BIN.prev")
            let id = darwin.appendingPathComponent("IDENTITY.BIN")
            if FileManager.default.fileExists(atPath: boot.path) {
                let sz = ((try? FileManager.default.attributesOfItem(atPath: boot.path)[.size]) as? NSNumber)?.uint64Value ?? 0
                let h = (try? sha256Hex(file: boot)) ?? "?"
                print("BOOT.BIN     : \(sz) B | sha256=\(h)")
            }
            if FileManager.default.fileExists(atPath: prev.path) {
                let h = (try? sha256Hex(file: prev)) ?? "?"
                print("BOOT.BIN.prev: sha256=\(h)")
            } else {
                print("BOOT.BIN.prev: (none)")
            }
            if FileManager.default.fileExists(atPath: id.path) {
                let sz = ((try? FileManager.default.attributesOfItem(atPath: id.path)[.size]) as? NSNumber)?.uint64Value ?? 0
                let h = (try? sha256Hex(file: id)) ?? "?"
                print("IDENTITY.BIN : \(sz) B | sha256=\(h)")
            }
        }
    } else {
        print("(Run with sudo to inspect mounted EFI/DARWIN/BOOT.BIN & IDENTITY.BIN hashes)")
    }
}

func cmdApply(_ bootPath: String, expectedSha: String?, doReboot: Bool) throws {
    guard geteuid() == 0 else { throw OtaError.rootRequired }
    try checkBatterySafe()
    let srcUrl = URL(fileURLWithPath: bootPath)
    let newSha = try validateBootBin(srcUrl, expectedSha: expectedSha)
    let dev = try findEldenEspDevice()
    print("[1/4] Validated \(srcUrl.lastPathComponent) (sha256=\(newSha.prefix(12))...)")

    try withMountedEsp(dev, writable: true) { mnt in
        let darwin = mnt.appendingPathComponent("EFI/DARWIN")
        let boot = darwin.appendingPathComponent("BOOT.BIN")
        let prev = darwin.appendingPathComponent("BOOT.BIN.prev")
        let tmp = darwin.appendingPathComponent("BOOT.BIN.tmp")
        let id = darwin.appendingPathComponent("IDENTITY.BIN")

        let idShaBefore = FileManager.default.fileExists(atPath: id.path) ? try sha256Hex(file: id) : nil
        let fm = FileManager.default
        if fm.fileExists(atPath: tmp.path) { try fm.removeItem(at: tmp) }

        if fm.fileExists(atPath: boot.path) {
            let oldSha = try sha256Hex(file: boot)
            if oldSha == newSha {
                print("[2/4] ESP BOOT.BIN already matches \(newSha.prefix(12)) (rewriting cleanly anyway)")
            } else {
                // Keep backup BOOT.BIN.prev if free space permits (>= 250 MiB)
                let free = ((try? fm.attributesOfFileSystem(forPath: mnt.path)[.systemFreeSize]) as? NSNumber)?.uint64Value ?? 0
                if free >= 250 * 1024 * 1024 {
                    if fm.fileExists(atPath: prev.path) { try fm.removeItem(at: prev) }
                    try fm.copyItem(at: boot, to: prev)
                    print("[2/4] Backed up previous BOOT.BIN (\(oldSha.prefix(12))) -> BOOT.BIN.prev")
                }
            }
        }

        try fm.copyItem(at: srcUrl, to: tmp)
        // Flush tmp file to disk before readback verify
        let fd = open(tmp.path, O_RDONLY)
        if fd >= 0 { fsync(fd); close(fd) }

        let readbackSha = try sha256Hex(file: tmp)
        guard readbackSha == newSha else {
            try? fm.removeItem(at: tmp)
            throw OtaError.verificationFailed("ESP readback SHA-256 mismatch! got=\(readbackSha) expected=\(newSha)")
        }

        if fm.fileExists(atPath: boot.path) { try fm.removeItem(at: boot) }
        try fm.moveItem(at: tmp, to: boot)

        if let before = idShaBefore {
            let after = try sha256Hex(file: id)
            guard before == after else {
                throw OtaError.verificationFailed("IDENTITY.BIN changed unexpectedly!")
            }
            print("[3/4] Verified BOOT.BIN=\(readbackSha.prefix(12)) & IDENTITY.BIN=\(after.prefix(12)) preserved")
        } else {
            print("[3/4] Verified BOOT.BIN=\(readbackSha.prefix(12))")
        }
    }

    clearAutoLoginLockAndSync()
    print("[4/4] PASS: fsck_msdos -n OK, RW lease revoked (RO), APFS synced!")
    if doReboot {
        print("Rebooting into updated BOOT.BIN now...")
        fflush(stdout)
        _ = runCmd("/sbin/reboot", [])
    }
}

func cmdRollback(doReboot: Bool) throws {
    guard geteuid() == 0 else { throw OtaError.rootRequired }
    let dev = try findEldenEspDevice()
    try withMountedEsp(dev, writable: true) { mnt in
        let darwin = mnt.appendingPathComponent("EFI/DARWIN")
        let boot = darwin.appendingPathComponent("BOOT.BIN")
        let prev = darwin.appendingPathComponent("BOOT.BIN.prev")
        let tmp = darwin.appendingPathComponent("BOOT.BIN.tmp")
        let fm = FileManager.default
        guard fm.fileExists(atPath: prev.path) else {
            throw OtaError.verificationFailed("No EFI/DARWIN/BOOT.BIN.prev backup found on ESP")
        }
        let prevSha = try validateBootBin(prev, expectedSha: nil)
        if fm.fileExists(atPath: tmp.path) { try fm.removeItem(at: tmp) }
        try fm.copyItem(at: prev, to: tmp)
        let rb = try sha256Hex(file: tmp)
        guard rb == prevSha else { throw OtaError.verificationFailed("Rollback readback mismatch") }
        if fm.fileExists(atPath: boot.path) { try fm.removeItem(at: boot) }
        try fm.moveItem(at: tmp, to: boot)
        print("Restored BOOT.BIN.prev -> BOOT.BIN (sha256=\(prevSha.prefix(12)))")
    }
    clearAutoLoginLockAndSync()
    print("PASS: Rollback verified with fsck_msdos -n & lease locked RO.")
    if doReboot { _ = runCmd("/sbin/reboot", []) }
}

func main() {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let cmd = args.first else {
        fputs("Usage:\n  elden-ota status\n  sudo elden-ota apply <BOOT.BIN> [--expected-sha256 <hex>] [--reboot]\n  sudo elden-ota rollback [--reboot]\n", stderr)
        exit(2)
    }
    let rest = Array(args.dropFirst())
    func flag(_ name: String) -> String? {
        guard let i = rest.firstIndex(of: name), i + 1 < rest.count else { return nil }
        return rest[i + 1]
    }
    do {
        switch cmd {
        case "status": try cmdStatus()
        case "apply":
            guard let path = rest.first, !path.hasPrefix("-") else {
                throw OtaError.usage("apply requires <BOOT.BIN>")
            }
            try cmdApply(path, expectedSha: flag("--expected-sha256"), doReboot: rest.contains("--reboot"))
        case "rollback":
            try cmdRollback(doReboot: rest.contains("--reboot"))
        default:
            throw OtaError.usage("unknown command '\(cmd)'")
        }
    } catch {
        fputs("ERROR: \(error)\n", stderr)
        exit(1)
    }
}

main()
