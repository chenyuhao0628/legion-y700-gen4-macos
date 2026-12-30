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
    }

    static func testComponentUpdates() async throws {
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
        let asset = OfficialRelease.Asset(name: "SHA256SUMS.txt",
            path: "/downloads/\(package.catalog.tag)/\(hash)/SHA256SUMS.txt", sha256: hash, size: body.count)
        let index = OfficialRelease(tag: package.catalog.tag, assets: [asset])
        let official = try await ComponentPackage.mirroredRelease(index: index) { url in
            if url.host == "api.github.com" { return releaseJSON }
            precondition(url.host == "elden.0v0.live")
            return body
        }
        precondition(official.source == .official && official.catalog == package.catalog)
        do {
            _ = try await ComponentPackage.mirroredRelease(index: index) { url in
                url.host == "api.github.com" ? releaseJSON : Data((sums + line + "# stale\n").utf8)
            }
            fatalError("Accepted stale official mirror metadata")
        } catch is UpdateError {}
        let recovered = try await ComponentPackage.mirroredRelease { url in
            switch url.host {
            case "github.com": throw URLError(.timedOut)
            case "api.github.com": return releaseJSON
            case "gh-proxy.org": return Data((sums + line + "# stale\n").utf8)
            case "wget.la": return body
            default: fatalError("Unexpected source")
            }
        }
        precondition(recovered.catalog == package.catalog)
        do {
            _ = try await ComponentPackage.mirroredRelease { url in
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
    static func main() async throws {
        try await testDownloads()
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

        print("PASS: EldenToolbox probe parsing, unauthorized filtering, sorting, and Settings targets")
    }
}
