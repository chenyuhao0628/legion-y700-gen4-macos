// SPDX-License-Identifier: BSD-2-Clause-Patent
// Session-only display layout changes. Mode selection and colour stay separate.
ObjC.import("AppKit")
ObjC.import("CoreGraphics")
ObjC.bindFunction("CGGetOnlineDisplayList", ["int", ["unsigned int", "void *", "int *"]])
ObjC.bindFunction("CGSConfigureDisplayEnabled", ["int", ["void *", "unsigned int", "bool"]])
ObjC.bindFunction("CGSGetCurrentDisplayMode", ["int", ["unsigned int", "int *"]])
if (typeof displayAPI === "undefined")
    ObjC.bindFunction("CGSConfigureDisplayMode",["int",["void *","unsigned int","int"]])

// DesktopController persists the choice even after quit. Only a running host
// can take over mirroring on hotplug or restart its black-screen pad worker.
function externalDisplayOwner() {
    var hosts = ["EldenCenter", "EldenStatus"]
    for (var i = 0; i < hosts.length; i++) {
        var domain = "org.elden." + hosts[i]
        var apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(domain)
        if (!Number(apps.count)) continue
        var prefs = $.NSUserDefaults.standardUserDefaults.persistentDomainForName(domain)
        if (!prefs || prefs.isNil()) continue
        var mode = Number(ObjC.unwrap(prefs.objectForKey("ExternalDisplayMode")))
        if (mode === 1 || mode === 2) return hosts[i]
    }
    return ""
}

function ownerHint(owner) {
    return "请先在 " + owner + " 切回「双屏」"
}

function requireFreeDisplay() {
    var owner = externalDisplayOwner()
    if (owner) throw Error(ownerHint(owner))
}

function onlineIDs() {
    var data = $.NSMutableData.dataWithLength(64), count = Ref()
    if ($.CGGetOnlineDisplayList(16, data.mutableBytes, count) !== 0) throw Error("无法读取屏幕")
    var encoded = ObjC.unwrap(data.base64EncodedStringWithOptions(0))
    var alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    var bits = 0, buffer = 0, ids = [], id = 0, offset = 0
    for (var n = 0; ids.length < count[0] && n < encoded.length; ++n) {
        buffer = (buffer << 6) | alphabet.indexOf(encoded[n])
        bits += 6
        if (bits < 8) continue
        bits -= 8
        id |= ((buffer >>> bits) & 255) << offset
        offset += 8
        if (offset === 32) {
            ids.push(id >>> 0)
            offset = id = 0
        }
    }
    return ids
}

function screens(savedInternal) {
    var inner = [], outer = []
    onlineIDs().forEach(function(id) {
        if ($.CGDisplayIsBuiltin(id)) inner.push(id)
        else outer.push(id)
    })
    if (inner.length > 1 || outer.length > 1) throw Error("请只连接一台外屏")
    var panel = inner[0] || savedInternal, display = outer[0]
    if (!panel || panel === display) throw Error("内屏未识别")
    var mirror = !!(display && ($.CGDisplayIsInMirrorSet(panel) || $.CGDisplayIsInMirrorSet(display)))
    var mode = !display ? "none" : mirror ? "mirror" :
        !$.CGDisplayIsActive(display) ? "inactive" : $.CGDisplayIsActive(panel) ? "extend" : "only"
    return {panel:panel, display:display, mode:mode, main:$.CGMainDisplayID()}
}

function desktopSnapshot(state) {
    if (state.mode !== "extend") return null
    return [state.panel,state.display].map(function(id) {
        var origin = $.CGDisplayBounds(id).origin, current = Ref()
        if ($.CGSGetCurrentDisplayMode(id,current) !== 0) throw Error("无法记录当前分辨率")
        return {id:id, x:origin.x, y:origin.y, mode:current[0], model:$.CGDisplayModelNumber(id)}
    })
}

function layoutChange(state, mode, cancelOnly, snapshot) {
    var cfg = Ref(), panel = state.panel, display = state.display
    function check(result) {
        if (result !== 0) throw Error("系统拒绝切换 (" + result + ")")
    }
    if (!panel || panel === display || (!display && mode !== "internal")) throw Error("请先连接外屏")
    if (mode !== "internal" && ["extend","mirror","only"].indexOf(mode) < 0) throw Error("模式无效")
    if (display && !$.CGDisplayIsOnline(display)) throw Error("外屏已断开")
    // WindowServer rejects mode changes on an offline panel, even inside
    // a transaction that enables it. Bring it online before positioning.
    if (state.mode === "only" && mode !== "only" && mode !== "internal" && !cancelOnly) {
        requireFreeDisplay()
        layoutChange(state,"internal")
        for (var i = 0; i < 30 && !$.CGDisplayIsActive(panel); i++) delay(0.1)
        state = screens(panel)
        if (state.mode !== "extend" || state.display !== display) throw Error("请检查内屏状态")
        if (mode === "extend" && (!snapshot ||
            JSON.stringify(desktopSnapshot(state)) === JSON.stringify(snapshot))) return
    }
    if (mode !== "internal") requireFreeDisplay()
    check($.CGBeginDisplayConfiguration(cfg))
    try {
        if (state.mode === "mirror") {
            var slave = $.CGDisplayMirrorsDisplay(panel) ? panel : display
            check($.CGConfigureDisplayMirrorOfDisplay(cfg[0], slave, 0))
        }
        if (mode !== "only" && state.mode !== "mirror" && !$.CGDisplayIsActive(panel))
            check($.CGSConfigureDisplayEnabled(cfg[0], panel, true))
        if (mode === "mirror") {
            var source = state.main === panel ? panel : display
            check($.CGConfigureDisplayMirrorOfDisplay(cfg[0], source === panel ? display : panel, source))
        } else if (mode === "only") {
            if (state.mode !== "mirror" && !$.CGDisplayIsActive(display)) throw Error("请先切换到扩展模式")
            check($.CGConfigureDisplayOrigin(cfg[0], display, 0, 0))
            check($.CGSConfigureDisplayEnabled(cfg[0], panel, false))
        } else if (mode === "extend") {
            var width = Number($.CGDisplayBounds(panel).size.width)
            if (snapshot && snapshot[0].id === panel && snapshot[1].id === display &&
                snapshot[1].model === $.CGDisplayModelNumber(display)) {
                snapshot.forEach(function(saved) {
                    check($.CGSConfigureDisplayMode(cfg[0],saved.id,saved.mode))
                    check($.CGConfigureDisplayOrigin(cfg[0],saved.id,saved.x,saved.y))
                })
            } else if (state.main === panel) {
                check($.CGConfigureDisplayOrigin(cfg[0], display, width, 0))
            } else {
                check($.CGConfigureDisplayOrigin(cfg[0], panel, width ? -width : Number($.CGDisplayBounds(display).size.width), 0))
            }
        }
    } catch (error) {
        $.CGCancelDisplayConfiguration(cfg[0])
        throw error
    }
    if (cancelOnly) return check($.CGCancelDisplayConfiguration(cfg[0]))
    check($.CGCompleteDisplayConfiguration(cfg[0], $.kCGConfigureForSession))
}

function layoutHome() {
    return ObjC.unwrap($.NSHomeDirectory()) + "/Library/Application Support/EldenDesktopExtras/"
}
function rememberedPanel() {
    var path = layoutHome() + "panel-id"
    if (!$.NSFileManager.defaultManager.fileExistsAtPath(path)) return 0
    var id = Number(ObjC.unwrap($.NSString.stringWithContentsOfFileEncodingError(path, $.NSUTF8StringEncoding, $())))
    return id > 0 && !$.CGDisplayIsActive(id) ? id : 0
}
