// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host unit tests for EldenToolbox permission evaluation, probe parsing, and Settings routing.
import Foundation
import CryptoKit

@main
struct TestEldenToolbox {
    static func testAutostart() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let plist = folder.appendingPathComponent("fixture.plist")
        defer { try? FileManager.default.removeItem(at: folder) }
        var commands: [String] = []
        func change(enable: Bool, loaded: Bool, fail: String = "") throws {
            commands.removeAll()
            try ToolboxScanner.updateUserAgent(
                label: "fixture", execPath: "/tmp/fixture", plist: plist, enable: enable
            ) { args in
                let command = args[0]
                commands.append(command)
                if command == fail { return (5, "fixture error") }
                if command == "print" && !loaded { return (113, "not loaded") }
                if command == "print-disabled" && !loaded { return (0, "\"fixture\" => disabled") }
                return (0, "")
            }
        }
        for failure in ["print", "print-disabled", "enable", "bootstrap"] {
            do {
                try change(enable: true, loaded: false, fail: failure)
                fatalError("unexpected success for \(failure)")
            } catch {
                precondition(error.localizedDescription.contains("fixture error"))
                precondition(!FileManager.default.fileExists(atPath: plist.path))
                if failure == "bootstrap" { precondition(commands.last == "disable") }
            }
        }
        try change(enable: true, loaded: false)
        precondition(commands.last == "bootstrap")
        let prior = Data("previous plist".utf8)
        try prior.write(to: plist)
        for failure in ["kickstart", "disable", "bootout"] {
            do {
                try change(enable: failure == "kickstart", loaded: true, fail: failure)
                fatalError("unexpected success for \(failure)")
            } catch {
                let restored = try Data(contentsOf: plist)
                precondition(restored == prior)
                if failure == "bootout" { precondition(commands.last == "enable") }
            }
        }
        try change(enable: false, loaded: true)
        precondition(commands.last == "bootout")
        try change(enable: false, loaded: false)
        precondition(!commands.contains("bootout"))
        precondition(!FileManager.default.fileExists(atPath: plist.path))

        // Unified EldenCenter autostart: must route .status -> org.elden.EldenCenter with --background,
        // suppress standalone .keyboard autostart when hosted, and avoid killing live host when preserveLiveProcess=true.
        let centerSpec = ToolboxScanner.resolveUserAutostartSpec(tool: .status, centerInstalled: true, keyboardHosted: true)
        precondition(centerSpec == ToolboxScanner.UserAutostartSpec(
            label: "org.elden.EldenCenter",
            execPath: "/Applications/EldenCenter.app/Contents/MacOS/EldenCenter",
            extraArgs: ["--background"],
            displayName: "EldenCenter"
        ))
        precondition(ToolboxScanner.resolveUserAutostartSpec(tool: .keyboard, centerInstalled: true, keyboardHosted: true) == nil)
        let legacyStatusSpec = ToolboxScanner.resolveUserAutostartSpec(tool: .status, centerInstalled: false, keyboardHosted: false)
        precondition(legacyStatusSpec?.label == "org.elden.EldenStatus" && legacyStatusSpec?.extraArgs.isEmpty == true)
        let legacyKbSpec = ToolboxScanner.resolveUserAutostartSpec(tool: .keyboard, centerInstalled: false, keyboardHosted: false)
        precondition(legacyKbSpec?.label == "org.elden.EldenKeyboard")

        commands.removeAll()
        try ToolboxScanner.updateUserAgent(
            label: "org.elden.EldenCenter",
            execPath: "/Applications/EldenCenter.app/Contents/MacOS/EldenCenter",
            extraArgs: ["--background"],
            plist: plist,
            enable: true,
            preserveLiveProcess: true
        ) { args in
            commands.append(args[0])
            if args[0] == "print" { return (113, "not loaded") }
            if args[0] == "print-disabled" { return (0, "") }
            return (0, "")
        }
        precondition(!commands.contains("bootstrap") && !commands.contains("kickstart"))
        let writtenPlist = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any]
        precondition((writtenPlist?["ProgramArguments"] as? [String]) == [
            "/Applications/EldenCenter.app/Contents/MacOS/EldenCenter", "--background"
        ])
        commands.removeAll()
        try ToolboxScanner.updateUserAgent(
            label: "org.elden.EldenCenter",
            execPath: "/Applications/EldenCenter.app/Contents/MacOS/EldenCenter",
            extraArgs: ["--background"],
            plist: plist,
            enable: false,
            preserveLiveProcess: true
        ) { args in
            commands.append(args[0])
            return (0, "")
        }
        precondition(!commands.contains("bootout"))
        precondition(!FileManager.default.fileExists(atPath: plist.path))

        // Center installation health checks (Downloads direct launch vs manual Finder drag vs clean root-owned install)
        precondition(ToolboxScanner.evaluateCenterInstallIssue(
            hostedByCenter: true, runningBundlePath: "/tmp/Downloads/EldenCenter.app",
            centerInstalled: false, centerBinaryUid: nil, centerBinaryMode: nil
        ) == .runningOutsideApplications(path: "/tmp/Downloads/EldenCenter.app"))
        precondition(ToolboxScanner.evaluateCenterInstallIssue(
            hostedByCenter: true, runningBundlePath: "/Applications/EldenCenter.app",
            centerInstalled: true, centerBinaryUid: 501, centerBinaryMode: 0o755
        ) == .manuallyDraggedNotRootOwned)
        precondition(ToolboxScanner.evaluateCenterInstallIssue(
            hostedByCenter: true, runningBundlePath: "/Applications/EldenCenter.app",
            centerInstalled: true, centerBinaryUid: 0, centerBinaryMode: 0o775
        ) == .manuallyDraggedNotRootOwned)
        precondition(ToolboxScanner.evaluateCenterInstallIssue(
            hostedByCenter: true, runningBundlePath: "/Applications/EldenCenter.app",
            centerInstalled: true, centerBinaryUid: 0, centerBinaryMode: 0o755
        ) == nil)
    }

    static func testReleasePagination() async throws {
        typealias Info = ComponentPackage.ReleaseInfo
        let tag = "v1.1.0-elden"
        let mirror = try JSONDecoder().decode(OfficialRelease.Index.self, from: Data("""
        {"releases":[{"tag":"v1.0.10-elden","prerelease":false},{"tag":"\(tag)","prerelease":true}]}
        """.utf8))
        let patches = (1...10).reversed().map { ["tag_name": "v1.0.\($0)-elden", "assets": []] as [String: Any] }
        let preview: [String: Any] = ["tag_name": tag, "prerelease": true, "assets": []]
        func choose(_ count: Int, detail: [String: Any]?) async throws -> Info? {
            var queries = 0
            let result = try await Info.publicRelease(mirror: mirror) { url in
                if url.path.hasSuffix("/releases") {
                    let page = count == 10 ? patches : Array(patches.suffix(count)) + [preview]
                    return try JSONSerialization.data(withJSONObject: page)
                }
                precondition(url.host == "api.github.com" && url.path.hasSuffix("/releases/tags/" + tag))
                queries += 1
                guard let detail else { throw URLError(.timedOut) }
                return try JSONSerialization.data(withJSONObject: detail)
            }
            precondition(queries == (count == 10 ? 1 : 0))
            return result
        }
        for count in [9, 10] {
            let selected = try await choose(count, detail: preview)
            precondition(selected?.tag_name == tag && selected?.prerelease == true)
        }
        for invalid in [nil, preview.merging(["draft": true]) { $1 }, patches.first] {
            let selected = try await choose(10, detail: invalid)
            precondition(selected?.tag_name == "v1.0.10-elden")
        }
        print("PASS: preview on and beyond page one, withdrawn, draft and mismatched tag")
    }

    static func testComponentUpdates() async throws {
        typealias Info = ComponentPackage.ReleaseInfo
        func release(_ tag: String, _ pre: Bool, draft: Bool = false) -> Info {
            Info(tag_name: tag, draft: draft, prerelease: pre, published_at: nil, assets: [])
        }
        let hotfix = release("v1.9.1-elden", false)
        let preview = release("v1.10.0-elden", true)
        let draft = release("v2.0.0-elden", true, draft: true)
        let old = release("v1.8.0-elden", true)
        precondition(Info.includingPreviews([draft, hotfix, preview, old])?.tag_name == preview.tag_name)
        precondition(Info.includingPreviews([old, hotfix])?.tag_name == hotfix.tag_name)
        precondition(Info.includingPreviews([preview, release("v1.10-elden", false)])?.prerelease == false)
        precondition(Info.includingPreviews([draft, release("nightly", true)]) == nil)
        let revision = String(repeating: "a", count: 64)
        let digest = String(repeating: "b", count: 64)
        let revisions = Dictionary(uniqueKeysWithValues: ToolCode.allCases.map { ($0.rawValue, revision) })
        let json = try JSONSerialization.data(withJSONObject: [
            "tag": "v1.0.2-elden", "built": 200, "revisions": revisions,
            "executables": ["status": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"]
        ])
        let sums = "\(digest)  EldenToolbox-v1.0.2-elden-macos-arm64.zip\n"
        let line = "# elden-components-v1 \(String(decoding: json, as: UTF8.self))\n"
        let package = try ComponentPackage.parseRelease(Data((sums + line).utf8))
        precondition(package.zipDigest == digest)
        let body = Data((sums + line).utf8)
        let hash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let releaseJSON = try JSONSerialization.data(withJSONObject: [
            "tag_name": package.catalog.tag, "assets": [["name": "SHA256SUMS.txt", "digest": "sha256:" + hash]]
        ])
        let index = try JSONSerialization.data(withJSONObject: ["releases": [[
            "tag": package.catalog.tag, "prerelease": true, "assets": [[
                "name": "SHA256SUMS.txt", "sha256": hash, "size": body.count,
                "path": "/downloads/\(package.catalog.tag)/\(hash)/SHA256SUMS.txt"
            ]]
        ]]])
        let official = try await ComponentPackage.resolveLatestMultiSource(selection: .official, includePrerelease: false) { url in
            if url == OfficialRelease.indexURL { return index }
            if url.host == "api.github.com" { return releaseJSON }
            precondition(url.host == "elden.0v0.live")
            return body
        }
        precondition(official.source == .official && official.catalog == package.catalog)
        // A mirror may suggest a tag beyond page one, never the digest for that tag.
        do {
            _ = try await ComponentPackage.resolveLatestMultiSource(selection: .configured, includePrerelease: true) { url in
                if url == OfficialRelease.indexURL { return index }
                if url.path.hasSuffix("/releases") { return Data("[]".utf8) }
                if url.host == "api.github.com" {
                    precondition(url.path.hasSuffix("/tags/" + package.catalog.tag))
                    return Data(String(decoding: releaseJSON, as: UTF8.self).replacingOccurrences(of: hash, with: digest).utf8)
                }
                return body
            }
            fatalError("Accepted a mirror digest conflicting with the GitHub tag detail")
        } catch is UpdateError {}
        do {
            _ = try await ComponentPackage.resolveLatestMultiSource(selection: .official, includePrerelease: false) { url in
                if url == OfficialRelease.indexURL { return index }
                return url.host == "api.github.com" ? releaseJSON : Data((sums + line + "# stale\n").utf8)
            }
            fatalError("Accepted stale official mirror metadata")
        } catch is UpdateError {}
        let recovered = try await ComponentPackage.resolveLatestMultiSource(selection: .direct, includePrerelease: false) { url in
            switch url.host {
            case "github.com", "elden.0v0.live": throw URLError(.timedOut)
            case "api.github.com": return releaseJSON
            case "hk.gh-proxy.org": return Data((sums + line + "# stale\n").utf8)
            case "gh-proxy.org": return Data((sums + line + "# stale\n").utf8)
            case "wget.la": return body
            default: fatalError("Unexpected source")
            }
        }
        precondition(recovered.catalog == package.catalog)
        do {
            _ = try await ComponentPackage.resolveLatestMultiSource(selection: .direct, includePrerelease: false) { url in
                if url.host == "github.com" { throw URLError(.timedOut) }
                return url.host == "api.github.com" ? releaseJSON : Data((sums + line + "# stale\n").utf8)
            }
            fatalError("Accepted unverified mirror metadata")
        } catch is UpdateError {}
        for invalid in [sums, line, sums + sums + line, sums + line + line, sums + line.replacingOccurrences(of: "ota", with: "x")] {
            precondition((try? ComponentPackage.parseRelease(Data(invalid.utf8))) == nil)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = folder.appendingPathComponent("tools/EldenToolbox/EldenToolbox.app")
        let script = folder.appendingPathComponent("tools/install_elden_toolkit.sh")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try json.write(to: script)
        precondition(ToolboxScanner.installer(in: app) == script.path)
        let embedded = app.appendingPathComponent(ComponentPackage.resources)
        let receipt = folder.appendingPathComponent("Library/Application Support/org.elden.Toolbox/Receipts/status.json")
        let binary = folder.appendingPathComponent("Applications/EldenStatus.app/Contents/MacOS/EldenStatus")
        for path in [receipt, binary] {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var status = ToolRecord(code: .status, installed: true, running: false, autostartEnabled: false,
                                detail: "", primaryPath: "/Applications/EldenStatus.app", extras: [])
        try json.write(to: receipt)
        try Data("abc".utf8).write(to: binary)
        ComponentCatalog.inspect(&status, root: folder)
        precondition(status.catalog == package.catalog && !status.needsRepair)
        try Data("manual update".utf8).write(to: binary)
        ComponentCatalog.inspect(&status, root: folder)
        precondition(status.needsRepair)
        try FileManager.default.removeItem(at: binary)
        status.installed = false
        status.needsRepair = false
        ComponentCatalog.inspect(&status, root: folder)
        precondition(status.installed && status.needsRepair)
        try FileManager.default.createDirectory(at: embedded, withIntermediateDirectories: true)
        try json.write(to: embedded.appendingPathComponent("components.json"))
        try json.write(to: embedded.appendingPathComponent("install_elden_toolkit.sh"))
        precondition(ComponentPackage.bundled(in: app)?.catalog == package.catalog)
        precondition(ToolboxScanner.installer(in: app) == embedded.appendingPathComponent("install_elden_toolkit.sh").path)
        do {
            try ComponentPackage.verify(script, digest: digest)
            fatalError("corrupt zip accepted")
        } catch is UpdateError {}
        for code in ToolCode.allCases {
            var record = ToolRecord(code: code, installed: true, running: false, autostartEnabled: false,
                                    detail: "", primaryPath: "", extras: [])
            precondition(package.catalog.status(for: record) == .unknown)
            var older = revisions
            older[code.rawValue] = digest
            record.catalog = ComponentCatalog(tag: package.catalog.tag, built: 100, revisions: older)
            precondition(package.catalog.status(for: record) == .update)
            record.catalog = ComponentCatalog(tag: package.catalog.tag, built: 300, revisions: older)
            precondition(package.catalog.status(for: record) == .newer)
            record.catalog = package.catalog
            precondition(package.catalog.status(for: record) == .current)
            record.needsRepair = true
            precondition(package.catalog.status(for: record) == .repair)
            let cmd = ComponentPackage.command(script: "/tmp/kit's tools/setup", codes: [code], installed: true, uninstall: false)
            precondition(cmd == "/bin/bash '/tmp/kit'\\''s tools/setup' --yes --update \(code.rawValue)")
        }
        let info = """
        {"release_tag":"latest","sums_sha256":"\(digest)","pending_restart":true,"update_available":false}
        """
        let release = try SystemRelease.decode(Data(info.utf8))
        precondition(release.pendingRestart && !release.updateAvailable)
        // An old updater can emit a large retry log before the success JSON.
        let previewJSON = info.dropLast() + #","is_prerelease":true,"mirror_mode":"direct"}"#
        let result = try await SystemUpdate.runQuickCommand("/bin/sh", [
            "-c", #"/usr/bin/head -c 262144 /dev/zero >&2; echo 'retry' >&2; printf '%s' "$1""#,
            "--check-only", String(previewJSON)
        ])
        let fallback = try SystemRelease.decode(result)
        precondition(fallback.initialSource(for: .configured) == .configured)
        precondition(release.initialSource(for: .official) == .official)
        var selected = fallback.initialSource(for: .official)
        for expected in [UpdateSource.direct, .official, .direct] {
            precondition(selected.arguments == ["--mirror", expected.rawValue])
            let failure = OtaErrorDiagnosis.diagnose(
                exitCode: 69, rawMessage: "timeout", currentSource: selected, stagedReady: false
            )
            guard case let .switchMirror(next) = failure.primaryAction else { fatalError("Missing retry source") }
            selected = next
        }
        do {
            _ = try await SystemUpdate.runQuickCommand("/bin/sh", [
                "-c", "echo progress; echo retry >&2; echo 'official: timeout' >&2; exit 69", "--check-only"
            ])
            fatalError("failed check accepted")
        } catch let failure as UpdateSource.Failure {
            precondition(failure.source == .official && failure.localizedDescription.contains("timeout"))
        }
        let current = try SystemRelease.decode(Data(info.replacingOccurrences(of: "true", with: "false").utf8))
        precondition(current.blocker(expectedUpdater: revision) != nil)
        let matched = try SystemRelease.decode(Data("""
        {"release_tag":"latest","sums_sha256":"\(digest)","pending_restart":false,"update_available":true,"ota_revision":"\(revision)"}
        """.utf8))
        precondition(matched.blocker(expectedUpdater: revision) == nil)
        precondition((try? SystemRelease.decode(Data(info.replacingOccurrences(of: digest, with: "malformed").utf8))) == nil)
        let large = ToolboxScanner.runCapture("/usr/bin/head", ["-c", "262144", "/dev/zero"])
        precondition(large.0 == 0 && large.1.utf8.count == 262144)
        print("PASS: system release, seven component revisions, hotfix, repair, local and remote installers")
    }

    static func testAlignment() throws {
        let target = ComponentCatalog(tag: "v1.0.10-elden", built: 200,
                                      revisions: Dictionary(uniqueKeysWithValues: ToolCode.allCases.map { ($0.id, "new") }))
        let rebuilt = ComponentCatalog(tag: "v1.0.9-elden", built: 300, revisions: [:])
        let ahead = ComponentCatalog(tag: "v1.1.0-elden", built: 100, revisions: [:])
        func row(_ code: ToolCode, installed: Bool = true, catalog: ComponentCatalog? = nil,
                 damaged: Bool = false) -> ToolRecord {
            ToolRecord(code: code, installed: installed, running: false, autostartEnabled: false,
                       detail: "", primaryPath: "", extras: [], needsRepair: damaged, catalog: catalog)
        }
        let fresh = ToolCode.allCases.map { row($0, installed: false) }
        precondition(AlignmentPlan(fresh, target: target).changes.map(\.code) == [.ota, .toolbox])
        var records = [row(.toolbox), row(.status, catalog: rebuilt), row(.keyboard),
                       row(.unlock, installed: false), row(.powerkey, catalog: ahead),
                       row(.ota, catalog: target, damaged: true), row(.haptics, catalog: target)]
        let plan = AlignmentPlan(records, target: target)
        precondition(plan.newer.map(\.code) == [.powerkey])
        let command = ComponentPackage.command(script: "/kit", codes: plan.changes.map(\.code),
                                               installed: true, uninstall: false)
        precondition(command == "/bin/bash '/kit' --yes --update status,keyboard,ota,toolbox")
        let unifiedCmd = ComponentPackage.command(script: "/kit", codes: plan.changes.map(\.code),
                                                  installed: true, uninstall: false, unifiedCenter: true)
        precondition(unifiedCmd == "/bin/bash '/kit' --yes --update ota,center")
        let fakeDigest = String(repeating: "c", count: 64)
        precondition(ComponentPackage.shouldUseUnifiedCenter(
            hostedByCenter: false, centerZipDigest: fakeDigest, codes: [.status, .ota], uninstall: false, aligning: true))
        precondition(ComponentPackage.shouldUseUnifiedCenter(
            hostedByCenter: false, centerZipDigest: fakeDigest, codes: [.toolbox], uninstall: false, aligning: false))
        precondition(!ComponentPackage.shouldUseUnifiedCenter(
            hostedByCenter: false, centerZipDigest: fakeDigest, codes: [.powerkey], uninstall: false, aligning: false))
        precondition(!ComponentPackage.shouldUseUnifiedCenter(
            hostedByCenter: false, centerZipDigest: nil, codes: [.status, .ota], uninstall: false, aligning: true))
        precondition(ComponentPackage.shouldUseUnifiedCenter(
            hostedByCenter: false, centerZipDigest: nil, bundledHasCenter: true, codes: [.status, .ota], uninstall: false, aligning: true))
        precondition(!ComponentPackage.shouldUseUnifiedCenter(
            hostedByCenter: true, centerZipDigest: fakeDigest, codes: [.status], uninstall: true, aligning: false))
        precondition(!ComponentPackage.isUpdateAction(
            aligning: true, firstInstalled: true, migratingFromLegacy: true, centerInstalledOnDisk: false))
        precondition(ComponentPackage.isUpdateAction(
            aligning: true, firstInstalled: true, migratingFromLegacy: true, centerInstalledOnDisk: true))
        precondition(ComponentPackage.isUpdateAction(
            aligning: true, firstInstalled: false, migratingFromLegacy: false, centerInstalledOnDisk: false))
        records[1].catalog = target
        let retry = AlignmentPlan(records, target: target)
        precondition(retry.changes.map(\.code) == [.keyboard, .ota, .toolbox])
        for index in records.indices where retry.changes.contains(where: { $0.code == records[index].code }) {
            records[index].catalog = target
            records[index].needsRepair = false
        }
        precondition(AlignmentPlan(records, target: target).changes.isEmpty)
        print("PASS: missing OTA, old installs, newer components, partial failure and retry")
    }

    @MainActor
    static func testDownloads() async throws {
        let tag = "v1.0.3-elden"
        let sha = String(repeating: "a", count: 64)
        let name = "EldenToolbox-\(tag)-macos-arm64.zip"
        let path = "/downloads/\(tag)/\(sha)/\(name)"
        func release(_ path: String?) -> OfficialRelease {
            OfficialRelease(tag: tag, assets: [.init(name: name, path: path, sha256: sha, size: 1234)])
        }
        let (url, _) = try release(path).asset(name, tag: tag, digest: sha)
        precondition(url.absoluteString == OfficialRelease.origin + path)
        precondition((try? release(nil).asset(name)) == nil)
        precondition((try? release("https://example.org" + path).asset(name)) == nil)
        precondition((try? release(path).asset(name, tag: "v1.0.2-elden")) == nil)
        precondition((try? release(path).asset(name, digest: String(repeating: "b", count: 64))) == nil)
        precondition(UpdateSource.official.arguments == ["--mirror", "official"])
        precondition(UpdateSource.configured.arguments.isEmpty)

        var attempts = [UpdateSource]()
        do {
            try await UpdateSource.official.retrying(ask: { _ in false }) { source -> Void in
                attempts.append(source)
                throw UpdateSource.Failure(source, "timeout")
            }
            fatalError("cancel should stop the download")
        } catch is CancellationError {}
        precondition(attempts == [.official])
        attempts.removeAll()
        try await UpdateSource.direct.retrying(ask: { $0.alternative == .official }) { source in
            attempts.append(source)
            if source == .direct { throw UpdateSource.Failure(source, "timeout") }
        }
        precondition(attempts == [.direct, .official])
        let lock = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: lock) }
        let first = try DownloadSlot.acquire(lock)
        precondition((try? DownloadSlot.acquire(lock)) == nil)
        close(first)
        close(try DownloadSlot.acquire(lock))
        print("PASS: pinned official assets, cancellation, approved retry and shared download lock")
    }

    @MainActor
    static func testDeviceConnect() async throws {
        let digestInput = Data("elden.0v0.live/hardware/sm8750/v1/".utf8) + Data([0x78,0x56,0x34,0x12])
        let hardware = try EldenHardware.format(Array(SHA256.hash(data: digestInput)))
        precondition(hardware == "sm8750-v1-24952f8f98f4a97b3b5f2a34859aaf4a0308d5b180b57f499181f5c486ca1544")
        precondition((try? EldenHardware.format([UInt8](repeating:0,count:32))) == nil)

        let drivers = TabletInspection.drivers("org.erhai.driver.Sm8750Gpu (1.2.3) org.apple.Foo (9)")
        precondition(drivers == ["Sm8750Gpu": "1.2.3"])
        precondition(TabletInspection.capacityGB(512_000_000_000) == 512)
        precondition(TabletInspection.capacityGB(1_000_000_000_000) == 1024)
        precondition(TabletInspection.capacityGB(0) == nil)

        for suffix in ["", "-toolkit-npu", "-A.b_2-1", "-" + String(repeating: "x", count: 64)] {
            precondition(TabletInspection.releaseTag("v1.0.5-elden" + suffix) == "v1.0.5-elden")
        }
        for suffix in ["-", "-.dev", "-x/y", "-x\n", "-x?token"] {
            precondition(TabletInspection.releaseTag("v1.0.5-elden" + suffix) == nil)
        }
        let pending = try Connection.approval(.init(pending: true))
        precondition(pending == nil)
        let nick = "A\n\u{202E}B" + String(repeating: "长", count: 80) + " · 12345678"
        let approval = try Connection.approval(.init(challenge: "fixture", label: nick))
        precondition(approval?.label.count == 64 && approval?.label.hasPrefix("AB") == true)
        precondition(approval?.label.hasSuffix(" · 12345678") == true)
        for invalid in [Connection.Response(), .init(challenge: "x", label: "\n "), .init(error: "denied")] {
            do {
                _ = try Connection.approval(invalid)
                fatalError("unexpected pairing approval")
            } catch { precondition(!error.localizedDescription.contains("过期")) }
        }

        let original = LinkSecret(token: "fixture", region: "east-asia", sharing: true, bound: true)
        var stored: LinkSecret? = original
        let session = DeviceSession(load: { stored }, save: { stored = $0 })
        do {
            _ = try await session.confirm(original, transfer: true) {
                precondition(stored?.sharing == false && stored?.pendingStop == true && stored?.region == "")
                throw UpdateError("offline")
            }
            fatalError("confirmation should fail")
        } catch {
            precondition(error.localizedDescription == "offline" && stored?.pendingStop == true)
        }
        // A late disconnect must only change the binding. A later transfer must preserve the pending stop.
        try session.update(original) { $0.bound = false }
        precondition(stored?.sharing == false && stored?.bound == false && stored?.pendingStop == true)
        let retry = try await session.confirm(original, transfer: true) {}
        precondition(retry.bound && !retry.sharing && retry.pendingStop)
        stored = original
        let transferred = try await session.confirm(original, transfer: true) {}
        precondition(transferred.bound && !transferred.sharing && !transferred.pendingStop)
        stored = original
        let paired = try await session.confirm(original, transfer: false) {
            stored?.sharing = false
            stored?.pendingStop = true
        }
        precondition(!paired.sharing && paired.pendingStop)
        stored = LinkSecret(token: "fixture", bound: true, pendingStop: true)
        session.region = "east-asia"
        try session.update(original) { $0.bound = true }
        precondition(session.region == "east-asia")
        for status in [401, 410] {
            session.run { _ = try Connection.decode(Data("{}".utf8), status: status) }
            while session.busy { await Task.yield() }
            precondition(session.link == stored && session.link?.pendingStop == true)
            precondition(session.region == "east-asia")
            precondition(session.status.contains(status == 401 ? "授权" : "配对码"))
        }
        session.run {
            session.code = "fixture"
            try await Task.sleep(for: .seconds(5))
            fatalError("pairing sleep was not cancelled")
        }
        while session.code.isEmpty { await Task.yield() }
        session.cancelPairing()
        while session.busy { await Task.yield() }
        precondition(session.code.isEmpty && session.status == "已取消。" && session.region == "east-asia")

        stored = LinkSecret(token: "replacement")
        precondition((try? session.update(original) { $0.sharing = true }) == nil)
        precondition(stored == LinkSecret(token: "replacement"))
        print("PASS: hardware digest, capacity, drivers, pairing and transfer consent")
    }

    @MainActor
    static func main() async throws {
        try await testDeviceConnect()
        try await testDownloads()
        try await testReleasePagination()
        try await testComponentUpdates()
        try testAlignment()
        try testAutostart()
        // 1. Parse probe JSON cleanly (including noisy leading stdout lines)
        let noisy = """
        debug warning line
        {"bundleId":"org.elden.EldenKeyboard","axTrusted":true,"postEvent":false,"listenEvent":true}
        """
        guard let parsed = PermissionEvaluator.parseProbeJSON(noisy) else {
            fatalError("Failed to parse valid probe JSON")
        }
        precondition(parsed.bundleId == "org.elden.EldenKeyboard")
        precondition(parsed.axTrusted == true)
        precondition(parsed.postEvent == false)
        precondition(parsed.listenEvent == true)
        precondition(PermissionEvaluator.parseProbeJSON("not json") == nil)

        // 2. Unauthorized items surface first with correct System Settings targets
        var input = PermissionEvaluationInput()
        input.keyboardInstalled = true
        input.keyboardProbe = AppPermissionProbe(bundleId: "org.elden.EldenKeyboard", axTrusted: false, postEvent: false, listenEvent: false, automation: nil)
        input.statusInstalled = true
        input.statusProbe = AppPermissionProbe(bundleId: "org.elden.EldenStatus", axTrusted: true, postEvent: true, listenEvent: false, automation: "denied")
        input.padInstalled = true
        input.padProbe = AppPermissionProbe(bundleId: "org.elden.EldenPad", axTrusted: false, postEvent: false, listenEvent: nil, automation: nil)
        input.unlockInstalled = true
        input.unlockPluginInstalled = true
        input.unlockDaemonRunning = true
        input.unlockStatus = UnlockDaemonSnapshot(
            ok: true, authdbEnabled: false, autoLoginEnabled: true,
            vaultPresent: true, vaultCorrupt: false, pinEnabled: true, patternEnabled: true,
            faceAvailable: true, faceEnrolled: false, faceReady: false, username: "demo"
        )
        input.faceComponentInstalled = true
        input.btmStalledLabels = ["elden-refreshd"]

        let items = PermissionEvaluator.evaluate(input)
        let snap = ToolboxSnapshot(
            scannedAt: Date(),
            tools: [],
            permissions: items,
            unlockStatus: input.unlockStatus,
            system: SystemHealthSnapshot(
                macOSVersion: "macOS", sipSummary: "disabled",
                powerkeyDeferMs: 5000, rotationDegrees: 90, rotationLocked: false,
                espLeaseReady: true, toolkitScriptPath: nil, blackboxScriptPath: nil, restoreAuthDbPath: nil
            )
        )

        let byId = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        precondition(byId["kb_accessibility"]?.status == .missing)
        precondition(byId["kb_accessibility"]?.target == .keyboardRequestAccessibility)
        precondition(byId["kb_accessibility"]?.tccResetService == "Accessibility")
        precondition(byId["kb_accessibility"]?.tccResetBundleId == "org.elden.EldenKeyboard")
        precondition(byId["kb_accessibility"]?.target.systemSettingsURLString?.contains("Privacy_Accessibility") == true)
        precondition(byId["pad_post_event"]?.status == .missing)
        precondition(byId["pad_post_event"]?.tccResetService == "Accessibility")
        precondition(byId["pad_post_event"]?.tccResetBundleId == "org.elden.EldenPad")
        precondition(byId["pad_post_event"]?.revealPath == "/Applications/EldenStatus.app/Contents/PlugIns/EldenPad.app")
        precondition(byId["status_automation"]?.status == .missing)
        precondition(byId["status_automation"]?.tccResetService == "AppleEvents")
        precondition(byId["status_automation"]?.target == .automation)
        precondition(byId["btm_login_items"]?.status == .missing)
        precondition(byId["btm_login_items"]?.target == .loginItems)
        precondition(byId["unlock_authdb"]?.status == .needsSetup)
        precondition(byId["unlock_authdb"]?.target == .unlockApp)
        precondition(byId["unlock_face"]?.status == .optional)

        // Missing required items must sort before needsSetup and optional
        precondition(snap.actionRequiredPermissions.count == 5)
        precondition(snap.actionRequiredPermissions.first?.status == .missing)
        precondition(snap.actionRequiredPermissions.last?.status == .needsSetup)

        // 3. All-granted state yields zero actionRequiredPermissions
        var clean = PermissionEvaluationInput()
        clean.keyboardInstalled = true
        clean.keyboardProbe = AppPermissionProbe(bundleId: "org.elden.EldenKeyboard", axTrusted: true, postEvent: true, listenEvent: true, automation: nil)
        clean.statusInstalled = true
        clean.statusProbe = AppPermissionProbe(bundleId: "org.elden.EldenStatus", axTrusted: true, postEvent: true, listenEvent: true, automation: "granted")
        clean.padInstalled = true
        clean.padProbe = AppPermissionProbe(bundleId: "org.elden.EldenPad", axTrusted: true, postEvent: true, listenEvent: nil, automation: nil)
        clean.unlockInstalled = true
        clean.unlockPluginInstalled = true
        clean.unlockDaemonRunning = true
        clean.unlockStatus = UnlockDaemonSnapshot(
            ok: true, authdbEnabled: true, autoLoginEnabled: false,
            vaultPresent: true, vaultCorrupt: false, pinEnabled: true, patternEnabled: true,
            faceAvailable: true, faceEnrolled: true, faceReady: true, username: "demo"
        )
        clean.faceComponentInstalled = true
        clean.sudoPamEnabled = true
        let cleanItems = PermissionEvaluator.evaluate(clean)
        precondition(cleanItems.allSatisfy { $0.status == .granted })

        // 4. DeviceIdentityInspector (Pitfall #158 zero-root detection)
        precondition(DeviceIdentityInspector.evaluate(espLeaseReady: false, platformExpertOutput: "") == .notApplicable)
        let validPe = """
            "IOPlatformSerialNumber" = "ABCD123456"
            "mlb-serial-number" = <"1234567890ABCDEFG">
        """
        precondition(DeviceIdentityInspector.evaluate(espLeaseReady: true, platformExpertOutput: validPe) == .present)
        let missingMlb = """
            "IOPlatformSerialNumber" = "ABCD123456"
        """
        precondition(DeviceIdentityInspector.evaluate(espLeaseReady: true, platformExpertOutput: missingMlb) == .missing)
        let unavailableSerial = """
            "IOPlatformSerialNumber" = "Unavailable"
            "mlb-serial-number" = <"1234567890ABCDEFG">
        """
        precondition(DeviceIdentityInspector.evaluate(espLeaseReady: true, platformExpertOutput: unavailableSerial) == .missing)
        precondition(DeviceIdentityInspector.evaluate(espLeaseReady: true, platformExpertOutput: "") == .missing)

        // 5. Native GUI OTA structured progress protocol & plain-language error diagnostics
        let dlEvent = OtaProgressEvent.parse(
            line: #"@@ELDEN_OTA_JSON@@ {"kind":"download","file":"elden-prebuilt-userland.tar.zst","done":40232393,"total":80464786,"speed_bps":12582912}"#
        )
        precondition(dlEvent != nil && dlEvent?.kind == "download" && dlEvent?.done == 40232393 && dlEvent?.total == 80464786)
        precondition(OtaProgressEvent.humanFileLabel(for: "elden-prebuilt-userland.tar.zst") == "图形与系统组件包")
        precondition(OtaProgressEvent.formatBytes(10 * 1024 * 1024) == "10.0 MB")
        precondition(OtaProgressEvent.formatSpeed(12 * 1024 * 1024) == "12.0 MB/s")

        let cancelDiag = OtaErrorDiagnosis.diagnose(exitCode: 1, rawMessage: "execution error: User canceled. (-128)", currentSource: .official, stagedReady: true)
        precondition(cancelDiag.primaryAction == .retryApplyOnly)
        let netDiag = OtaErrorDiagnosis.diagnose(exitCode: 69, rawMessage: "official: timed out", currentSource: .official, stagedReady: false)
        precondition(netDiag.primaryAction == .switchMirror(.direct))
        let battDiag = OtaErrorDiagnosis.diagnose(exitCode: 1, rawMessage: "\u{001B}[31mERROR: battery 32% < 50%\u{001B}[0m", currentSource: .direct, stagedReady: true)
        precondition(battDiag.primaryAction == .retryApplyOnly && !battDiag.rawDetail.contains("\u{001B}"))
        let seedDiag = OtaErrorDiagnosis.diagnose(exitCode: 1, rawMessage: "DATA-SEED MISMATCH: expected 128 GiB", currentSource: .direct, stagedReady: false)
        precondition(seedDiag.title.contains("指纹"))

        // 6. Protocol v2 Plugin Feed Store, URL Mirror Resolver, official registry JSON & all 22 bundled packs
        var feedStore = EldenPluginFeedStore()
        precondition(feedStore.feeds.count == 1 && feedStore.feeds[0].isOfficial)
        if case .failure(.httpsRequired) = feedStore.addCustomFeed(name: "BadHTTP", url: "http://example.com/feed.json") {
        } else { assertionFailure("must reject http:// feed") }
        if case .failure = feedStore.addCustomFeed(name: "BadFile", url: "file:///tmp/feed.json") {
        } else { assertionFailure("must reject file:// feed") }
        guard case .success(let customFeed) = feedStore.addCustomFeed(name: "MyFeed", url: "https://example.com/plugins-v2.json") else {
            fatalError("expected valid https feed")
        }
        let officialURLs = EldenPluginFeedURLResolver.feedURLs(feedStore.feeds[0])
        precondition(officialURLs.first?.absoluteString == "https://elden.0v0.live/api/v1/plugins/official")
        precondition(officialURLs.dropFirst().first?.absoluteString == EldenPluginFeedStore.officialFeedURL)
        precondition(EldenPluginFeedURLResolver.feedURLs(customFeed).map(\.absoluteString) == [customFeed.url])
        precondition(feedStore.feeds.count == 2)
        feedStore.removeCustomFeed(id: feedStore.feeds[0].id)
        precondition(feedStore.feeds.contains(where: { $0.isOfficial }), "official feed cannot be removed")
        feedStore.removeCustomFeed(id: customFeed.id)
        precondition(feedStore.feeds.count == 1)

        let ghUrls = EldenPluginFeedURLResolver.candidateURLs(
            for: "https://raw.githubusercontent.com/org/repo/main/registry/plugins-v2.json",
            mirrors: ["http://insecure.example/x.json"]
        )
        precondition(ghUrls.count == 3, "expected official + 2 HTTPS mirrors, got \(ghUrls)")
        precondition(ghUrls.allSatisfy { $0.scheme == "https" })

        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let repoCandidates = [cwd, cwd.appendingPathComponent("legion-y700-gen4-macos")]
        if let repoRoot = repoCandidates.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("registry/plugins-v2.json").path) }) {
            let regData = try Data(contentsOf: repoRoot.appendingPathComponent("registry/plugins-v2.json"))
            let catalog = try JSONDecoder().decode(EldenStoreCatalog.self, from: regData)
            precondition(catalog.schemaVersion == 2 && catalog.items.count >= 5)

            let emptyDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("elden-tb-empty-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: emptyDir) }
            var totalBuiltinPacks = 0
            for group in ["keyboard-packs", "center-packs", "overlay-packs", "trackpad-packs", "lockscreen-packs", "automation-packs"] {
                let gDir = repoRoot.appendingPathComponent("plugins/builtin/\(group)", isDirectory: true)
                let found = EldenPluginDiscovery.discoverAll(builtinDir: gDir, adminDir: emptyDir, userDir: emptyDir)
                totalBuiltinPacks += found.count
            }
            precondition(totalBuiltinPacks == 31, "expected 31 bundled v2/v2.1 packs (13+3+3+5+3+4), got \(totalBuiltinPacks)")
        } else {
            assertionFailure("could not locate registry/plugins-v2.json from \(cwd.path)")
        }

        print("PASS: EldenToolbox probe parsing, unauthorized filtering, sorting, device identity, native GUI OTA diagnostics, Settings targets, and Protocol v2 store/packs")
    }
}
