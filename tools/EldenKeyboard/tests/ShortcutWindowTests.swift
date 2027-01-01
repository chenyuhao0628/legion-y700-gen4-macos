// SPDX-License-Identifier: BSD-2-Clause-Patent
import SwiftUI

// Drive the default accessibility action in this process only. The output is
// a log, so this test never selects an input source or posts keyboard events.
@main @MainActor
struct ShortcutWindowTests {
    static func waitUntil(_ stage: String, _ ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(2)
        while !ready() {
            precondition(Date() < deadline, "timed out waiting for \(stage)")
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01),
                                           inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            NSApp.updateWindows()
        }
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        // SwiftUI can defer creating its accessibility children until the first
        // AX client query. Query only this process before hosting the buttons.
        var role: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()),
                                                 kAXRoleAttribute as CFString, &role)
        precondition(result == .success, "could not query test app accessibility role: \(result)")
        let model = KeyboardState()
        var events = [String]()
        model.shortcutDown = { [weak model] key, owner in
            model?.shortcutPress.begin(key, owner: owner, valid: { true }, current: { DoubaoVoice.sourceID },
                                       select: { preconditionFailure("unexpected IME switch") }, press: {
                events.append("down")
                return .init(release: { events.append("up") })
            }, message: { preconditionFailure($0) })
        }
        let host = NSHostingView(rootView: HStack(spacing: 0) {
            ShortcutButton(model: model, shortcut: .voice) { Text("按住说").frame(width: 100, height: 54) }
            ShortcutButton(model: model, shortcut: Shortcut(name: "复制", key: "C")) {
                Text("复制").frame(width: 100, height: 54)
            }
        }.accessibilityElement(children: .contain))
        let frame = CGRect(origin: NSScreen.main!.visibleFrame.origin, size: CGSize(width: 200, height: 54))
        let panel = NSPanel(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
        panel.contentView = host
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0.02
        panel.hidesOnDeactivate = false
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil); model.shortcutPress.stop() }
        func button(_ x: CGFloat) -> AnyObject? {
            host.layoutSubtreeIfNeeded()
            let point = panel.convertPoint(toScreen: NSPoint(x: x, y: 27))
            return host.accessibilityHitTest(point) as AnyObject?
        }
        func activate(_ x: CGFloat) {
            waitUntil("shortcut button at x=\(x)") { button(x)?.accessibilityRole?() == .button }
            let accepted = button(x)?.accessibilityPerformPress?()
            precondition(accepted == true, "missing accessibility press")
        }
        activate(50)
        waitUntil("voice key down") { events == ["down"] }
        activate(50)
        waitUntil("voice key release") { events == ["down", "up"] && model.shortcutPress.owner == nil }
        activate(150)
        waitUntil("ordinary shortcut tap") { events == ["down", "up", "down", "up"] && model.shortcutPress.id == nil }
        print("PASS native accessibility activation toggles a voice hold and taps an ordinary shortcut")
    }
}
