// SPDX-License-Identifier: BSD-2-Clause-Patent
// Built only by build-pair-ota.sh. No hard-coded disk, raw writes, reboot or NVRAM changes.
import CryptoKit
import Darwin
import Foundation
import IOKit

private let efi = "EFI/BOOT/BOOTAA64.EFI"
private let altEfi = "EFI/UNIXNU/UNIXNU.EFI"
private let boot = "EFI/DARWIN/BOOT.BIN"
private let altBoot = "EFI/UNIXNU/BOOT.BIN"
private let prevEfi = "EFI/BOOT/BOOTAA64.PREV.EFI"
private let prevBoot = "EFI/DARWIN/BOOT.PREV.BIN"
private let preserved = ["EFI/DARWIN/IDENTITY.BIN", "EFI/UNIXNU/touch.bin",
                         "EFI/UNIXNU/unixnu.toml", "EFI/DARWIN/erhai-sensors.pack"]
private let order = [prevBoot, prevEfi, altEfi, efi, altBoot, boot]

private func requirePair(_ value: Bool, _ reason: String) throws {
    if !value { throw OtaError.safetyCheckFailed(reason) }
}

private struct Plan: Decodable {
    let profile, abi, backup, rehearsal: String
    let firstLba, blocks: UInt64
    let before, after: [String: String]

    init(url: URL, hash: String) throws {
        let raw = try Data(contentsOf: url)
        let actual = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        try requirePair(hash == actual, "Unverified transaction plan")
        self = try JSONDecoder().decode(Plan.self, from: raw)
        let all = Set(order + preserved)
        try requirePair(Set(before.keys) == all && Set(after.keys) == all, "Unexpected path list")
        let hashes = [backup, rehearsal] + Array(before.values) + Array(after.values)
        try requirePair(hashes.allSatisfy { $0.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil },
                        "Malformed checksum")
        try requirePair(firstLba >= 6_000_000 && blocks == 262144, "Unexpected volume bounds")
        try requirePair(["gunyah_probe", "gunyah_rm", "gunyah_vm"].contains(profile)
            && abi.range(of: #"^elden-gh-abi-v1-[0-9a-f]{24}$"#, options: .regularExpression) != nil,
            "Unexpected Gunyah profile or loader ABI")
        try requirePair(before[efi] == before[altEfi] && after[efi] == after[altEfi] && after[boot] == after[altBoot]
            && after[prevBoot] == before[boot] && after[prevEfi] == before[efi]
            && preserved.allSatisfy { after[$0] == before[$0] }, "Inconsistent fallback or protected file")
    }

    func validate(_ pair: URL) throws {
        let b = pair.appendingPathComponent("BOOT.BIN"), e = pair.appendingPathComponent("UniXNU.efi")
        _ = try validateBootBin(b, expectedSha: after[boot], paired: true)
        _ = try validateUefiBinary(e, expectedSha: after[efi], paired: true)
        let kernel = try Data(contentsOf: b, options: .mappedIfSafe)
        let loader = try Data(contentsOf: e)
        for bytes in [kernel, loader] {
            try requirePair(containsAscii(bytes, abi + "\0") && containsAscii(bytes, "elden-gunyah-abi\0")
                && containsAscii(bytes, "gunyah-resource-manager\0"), "Mismatched handoff")
        }
        let modes = ["probe", "rm", "vm"].filter { containsAscii(kernel, "elden-gunyah-" + $0 + "\0") }
        try requirePair(modes.count == 1 && profile == "gunyah_" + modes[0]
            && containsAscii(kernel, "org.erhai.driver.Sm8750Gunyah"), "Unexpected kernel mode")
    }
}

private func verifyTree(_ volume: URL, _ expected: [String: String]) throws {
    for (name, digest) in expected {
        let actual = try sha256Hex(file: volume.appendingPathComponent(name), noCache: true)
        try requirePair(actual == digest, "Mismatch at \(name)")
    }
}

// Per-file renames on FAT are not a single power-fail atomic operation. The
// immutable host backup is mandatory even when every readback below succeeds.
private func update(_ plan: Plan, pair: URL, volume: URL, restore: Bool,
                    lease: () throws -> Void, checkpoint: (Int) throws -> Void) throws {
    let initial = restore ? plan.after : plan.before
    try verifyTree(volume, initial)
    let names = restore ? [altBoot, boot, altEfi, efi] : order
    let fm = FileManager.default
    var original = [String: Data]()
    var staged = [String: URL]()
    var published = [String]()
    var expected = plan.after
    var sources: [String: URL] = [:]
    for name in names {
        let target = volume.appendingPathComponent(name)
        // Detached copy for rollback, including the old PREV and any stale mirror.
        original[name] = try Data(contentsOf: target, options: .uncached)
        if restore {
            let previous = [boot, altBoot].contains(name) ? prevBoot : prevEfi
            sources[name] = volume.appendingPathComponent(previous)
            expected[name] = initial[previous]
        } else if name == prevBoot || name == prevEfi {
            sources[name] = volume.appendingPathComponent(name == prevBoot ? boot : efi)
        } else {
            sources[name] = pair.appendingPathComponent([boot, altBoot].contains(name) ? "BOOT.BIN" : "UniXNU.efi")
        }
    }
    let free = try fm.attributesOfFileSystem(forPath: volume.path)[.systemFreeSize] as? NSNumber
    var need: UInt64 = 32 << 20
    for source in sources.values {
        guard let size = try fm.attributesOfItem(atPath: source.path)[.size] as? NSNumber else {
            throw OtaError.verificationFailed("Source file size unavailable")
        }
        need += size.uint64Value
    }
    try requirePair((free?.uint64Value ?? 0) >= need, "Insufficient space for paired staging")
    defer { for tmp in staged.values { try? fm.removeItem(at: tmp) } }
    do {
        for name in names {
            try lease()
            let tmp = volume.appendingPathComponent(name + ".ELDEN-TMP")
            try requirePair(!fm.fileExists(atPath: tmp.path), "Interrupted update at \(name)")
            staged[name] = tmp
            try fm.copyItem(at: sources[name]!, to: tmp)
            try fullSyncFile(tmp)
            try requirePair(try sha256Hex(file: tmp, noCache: true) == expected[name], "Stage checksum at \(name)")
        }
        try verifyTree(volume, initial)
        for name in names {
            try lease()
            try atomicReplaceFile(from: staged[name]!, to: volume.appendingPathComponent(name))
            published.append(name)
            try checkpoint(published.count)
        }
        try verifyTree(volume, expected)
    } catch {
        let failure = error
        // Remove unused staging files first to leave space for the old bytes.
        for tmp in staged.values { try? fm.removeItem(at: tmp) }
        do {
            for name in published.reversed() {
                try lease()
                let tmp = staged[name]!
                try original[name]!.write(to: tmp, options: .withoutOverwriting)
                try fullSyncFile(tmp)
                try requirePair(try sha256Hex(file: tmp, noCache: true) == initial[name], "Restore checksum at \(name)")
                try atomicReplaceFile(from: tmp, to: volume.appendingPathComponent(name))
            }
            try verifyTree(volume, initial)
        } catch {
            throw OtaError.verificationFailed("Rollback incomplete. Do not reboot. Keep the verified host backup. \(error)")
        }
        throw failure
    }
}

#if !ELDEN_PAIR_TEST
private func install(_ plan: Plan, pair: URL, restore: Bool) throws {
    guard geteuid() == 0 else { throw OtaError.rootRequired }
    let battery = runCmd("/usr/bin/pmset", ["-g", "batt"])
    guard battery.code == 0, let range = battery.out.range(of: #"\d+%"#, options: .regularExpression),
          let pct = Int(battery.out[range].dropLast()), (50...100).contains(pct) else {
        throw OtaError.safetyCheckFailed("Need a confirmed battery reading of at least 50%")
    }
    let dev = try findEldenEspDevice()
    try requirePair(dev.firstLba == plan.firstLba && dev.blocks == plan.blocks
        && readSysctlInt("machdep.elden_esp_rw_lease") == 0, "Wrong ESP geometry or active write lease")
    if !restore {
        try requirePair(try sha256Hex(file: URL(fileURLWithPath: dev.rawDevPath), noCache: true) == plan.backup,
                        "Live ESP has changed since the backup")
        if plan.profile != "gunyah_probe" {
            let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("Sm8750Gunyah"))
            guard svc != 0 else { throw OtaError.deviceNotFound("No running diagnostic driver") }
            defer { IOObjectRelease(svc) }
            let state = IORegistryEntryCreateCFProperty(svc, "EldenGunyahState" as CFString,
                                                        kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            let abi = IORegistryEntryCreateCFProperty(svc, "EldenGunyahABI" as CFString,
                                                      kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            try requirePair(state == (plan.profile == "gunyah_rm" ? "handoff-ready" : "rm-ready")
                && abi == plan.abi, "Preceding diagnostic has not passed")
        }
    }
    try withMountedEsp(dev, writable: true) { volume in
        try update(plan, pair: pair, volume: volume, restore: restore,
                   lease: { try renewEspRwLease() }, checkpoint: { _ in })
    }
    try requirePair(readSysctlInt("machdep.elden_esp_rw_lease") == 0, "ESP is still writable. Do not reboot.")
    print("PASS paired files read back, FAT checked and write lease closed. No reboot requested.")
}
#endif

func pairMain() {
    let args = Array(CommandLine.arguments.dropFirst())
    do {
        guard args.count >= 4 else { throw OtaError.usage("verify|apply|restore PAIR_DIR PLAN PLAN_SHA256") }
        let pair = URL(fileURLWithPath: args[1])
        let plan = try Plan(url: URL(fileURLWithPath: args[2]), hash: args[3])
        try plan.validate(pair)
        if args[0] == "verify" && args.count == 4 {
            print("PASS offline pair verification: \(plan.profile)")
            return
        }
#if ELDEN_PAIR_TEST
        if args[0] == "standalone" && args.count == 5 {
            try requireStandaloneEsp(URL(fileURLWithPath: args[4]))
            return
        }
        guard args.count == 6, ["simulate", "undo"].contains(args[0]), let fail = Int(args[5]) else {
            throw OtaError.usage("simulation build only")
        }
        try update(plan, pair: pair, volume: URL(fileURLWithPath: args[4]), restore: args[0] == "undo",
                   lease: {}, checkpoint: { count in
            if count == fail { throw OtaError.commandFailed("simulated interruption after file \(count)") }
        })
        print("PASS offline transaction")
#else
        try requirePair(args.count == 4 && ["apply", "restore"].contains(args[0]), "Unknown operation or flags")
        try install(plan, pair: pair, restore: args[0] == "restore")
#endif
    } catch {
        fputs("ERROR: \(error)\n", stderr)
        exit(1)
    }
}
