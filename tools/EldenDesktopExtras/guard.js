// SPDX-License-Identifier: BSD-2-Clause-Patent
function run(args) {
    var panel = Number(args[0]), display = Number(args[1]), wanted = args[2], token = args[3]
    var path = layoutHome() + "keep-" + token
    var cancel = layoutHome() + "cancel-" + token
    var snapshot = JSON.parse(args[4])
    var fm = $.NSFileManager.defaultManager
    var deadline = Date.now() + 18000, confirmed = false
    while (true) {
        delay(1)
        if (fm.fileExistsAtPath(cancel)) {
            fm.removeItemAtPathError(cancel, $())
            return
        }
        if (fm.fileExistsAtPath(path)) {
            confirmed = true
            fm.removeItemAtPathError(path, $())
        }
        var active = $.CGDisplayIsActive(panel)
        var connected = $.CGDisplayIsOnline(display)
        if (!connected && active) return
        var owned = connected && externalDisplayOwner()
        if (owned && (active || $.CGDisplayIsInMirrorSet(display))) return
        if (connected && !owned) {
            if (confirmed && (wanted !== "only" || active || $.CGDisplayIsInMirrorSet(display))) return
            if (confirmed || Date.now() < deadline) continue
        }
        try {
            var current = screens(panel)
            if (owned) {
                // Hand the panel back without tearing down the host's mirror.
                if (current.mode === "mirror") return
                layoutChange(current, "internal")
            } else if (!current.display) {
                if (!active) layoutChange(current, "internal")
            } else if (current.mode !== "extend") {
                try { layoutChange(current, "extend", false, snapshot) }
                catch (error) { layoutChange(current, "extend") }
            }
            if (!$.CGDisplayIsActive(panel)) {
                delay(1)
                if (!$.CGDisplayIsActive(panel)) throw Error("内屏仍未启用")
            }
        } catch (error) {
            if ($.CGDisplayIsOnline(display) && externalDisplayOwner()) continue
            $.CGRestorePermanentDisplayConfiguration()
        }
        return
    }
}
