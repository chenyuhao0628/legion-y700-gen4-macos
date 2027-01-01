// SPDX-License-Identifier: BSD-2-Clause-Patent
// Y700 — use the existing system True Tone control.
ObjC.import("AppKit")
ObjC.import("CoreGraphics")
if (!$.NSBundle.bundleWithPath("/System/Library/PrivateFrameworks/CoreBrightness.framework").load)
    throw Error("无法加载显示服务")
var tone = $.NSClassFromString("CBTrueToneClient").alloc.init
var system = $.NSClassFromString("BrightnessSystemClient").alloc.init
var key = $("ColorAdaptationModeMapping")
var original = 0.20

var sampleMinutes = [60,30,5]
var statePath = ObjC.unwrap($.NSHomeDirectory()) + "/Library/Application Support/EldenDesktopExtras/front.json"

function loadState() {
    if (!$.NSFileManager.defaultManager.fileExistsAtPath(statePath))
        return {enabled:false,level:1,last:0,kelvin:0}
    try {
        var data = $.NSString.stringWithContentsOfFileEncodingError(statePath,4,$())
        var state = JSON.parse(ObjC.unwrap(data))
        if ([0,1,2].indexOf(state.level) >= 0 && typeof state.enabled === "boolean" &&
            Number.isFinite(state.last) && Number.isFinite(state.kelvin)) return state
    } catch (_) {}
    return {enabled:false,level:1,last:0,kelvin:0}
}

function saveState(state) {
    if (!$(JSON.stringify(state)).writeToFileAtomicallyEncodingError(statePath,true,4,$()))
        throw Error("无法保存采样设置")
}

function unlocked() {
    try {
        var s = ObjC.deepUnwrap(ObjC.castRefToObject($.CGSessionCopyCurrentDictionary()))
        return !!(s && (s.kCGSSessionOnConsoleKey || s.kCGSessionOnConsoleKey) &&
            (s.kCGSessionLoginDoneKey || s.kCGSSessionLoginDoneKey) && !s.CGSSessionScreenIsLocked &&
            !$.CGDisplayIsAsleep($.CGMainDisplayID()))
    } catch (_) { return false }
}

function cameraFree() {
    $.NSBundle.bundleWithPath("/System/Library/Frameworks/AVFoundation.framework").load
    var devices = $.NSClassFromString("AVCaptureDevice").devicesWithMediaType("vide")
    var front = false
    for (var i=0; i<devices.count; ++i) {
        var device = devices.objectAtIndex(i)
        var name = ObjC.unwrap(device.localizedName)
        if (name !== "Front Camera" && name !== "Back Camera") continue
        if (device.isInUseByAnotherApplication || device.isSuspended) return false
        if (name === "Front Camera") front = true
    }
    return front
}

function estimate(output) {
    if (!/^cal valid=1 sensor=2 .*awb=1\(/m.test(output)) return 0
    var row = output.match(/^chromatix active=1 cct=(\d+)K zones=(\d+)\/192 .*clip=([\d.]+)%/m)
    if (!row || Number(row[2]) < 24 || Number(row[2]) > 192 || !(Number(row[3]) < 10)) return 0
    var k = Number(row[1])
    return k >= 2500 && k <= 8500 ? k : 0
}

function capture() {
    // This build emits ISP telemetry before its mandatory PNG export.
    // A character device cannot contain a file, so the export always fails.
    var task = $.NSTask.alloc.init
    var pipe = $.NSPipe.pipe
    task.launchPath = "/opt/erhai/bin/erhai-camera"
    task.arguments = ["--front","/dev/null/skip.png","--frames","8"]
    task.standardOutput = pipe
    task.standardError = $.NSFileHandle.fileHandleWithNullDevice
    task.launch
    var deadline = Date.now()+5000
    while (task.isRunning && Date.now()<deadline && unlocked() && tone.enabled)
        $.NSThread.sleepForTimeInterval(0.15)
    if (task.isRunning) {
        task.terminate
        return 0
    }
    if (task.terminationStatus !== 1 || !unlocked() || !tone.enabled) return 0
    var data = pipe.fileHandleForReading.readDataToEndOfFile
    return estimate(ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data,4)))
}

function fresh(state, now) {
    var age = now-state.last
    return state.enabled && state.last>0 && age>=0 && age<sampleMinutes[state.level]*60000
}

function sampleFront(state) {
    if (!state.enabled || fresh(state,Date.now()) || !tone.enabled || !unlocked()) return
    try {
        if (nightShift() || !cameraFree() || !unlocked() || !tone.enabled) return
        state.last = Date.now()
        state.kelvin = 0
        saveState(state)
        state.kelvin = capture()
        saveState(state)
    } catch (_) { state.kelvin = 0 }
}

function target(lux, hour, kelvin) {
    var night = Math.max(0, Math.min(1, (8 - hour) / 2))
    night = Math.max(night, Math.min(1, (hour - 18) / 4))
    var dim = Math.max(0, Math.min(1, Math.log(500 / Math.max(8, lux)) / Math.log(500 / 8)))
    var base = Math.round(4 + 4 * dim + 4 * night)
    // Limit the camera contribution to two steps of the existing light curve.
    var shift = kelvin ? Math.max(-2, Math.min(2, Math.round((5800-kelvin)/900))) : 0
    return Math.max(4, Math.min(12, base+shift)) / 1000
}

function command(path, args) {
    var task = $.NSTask.alloc.init
    var pipe = $.NSPipe.pipe
    task.launchPath = path
    task.arguments = args
    task.standardOutput = pipe
    task.standardError = $.NSFileHandle.fileHandleWithNullDevice
    task.launch
    var data = pipe.fileHandleForReading.readDataToEndOfFile
    task.waitUntilExit
    if (task.terminationStatus !== 0) throw Error("读取系统状态失败")
    return ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, 4))
}

function sample() {
    var display = $.CGMainDisplayID()
    var count = Ref()
    if ($.CGGetOnlineDisplayList(0, null, count) !== 0 || Number(count[0]) !== 1 ||
        !$.CGDisplayIsBuiltin(display) || Number($.CGDisplayVendorNumber(display)) !== 1552 ||
        Number($.CGDisplayModelNumber(display)) !== 34640 || Number($.NSScreen.screens.count) !== 1)
        return {reason:"仅在 Y700 单内屏工作", external:true}
    if ($.CGDisplayIsAsleep(display)) return {reason:"屏幕休眠"}
    var report
    try { report = command("/usr/sbin/ioreg", ["-rc","Sm8750Sensors","-d","1","-w","0"]) }
    catch (e) { return {reason:"暂时无法读取照度"} }
    var row = report.match(/"sm8750-sensors-light"\s*=\s*(\{[^}]+\})/)
    if (row && /"fault"=Yes/.test(row[1])) return {reason:"光线传感器异常", fault:true}
    if (row && /"valid"=Yes/.test(row[1]) && /"fault"=No/.test(row[1])) {
        var value = row[1].match(/"lux"=(\d+)(?=[,}])/)
        if (value && Number(value[1]) <= 200000) return {lux:Number(value[1])}
    }
    return {reason:"等待有效光线读数"}
}


function read(name) {
    var v = system.copyPropertyForKey($(name))
    if (v.isNil()) throw Error("显示状态不可用")
    return ObjC.unwrap(v)
}

function mapping() {
    var m = system.copyPropertyForKey(key)
    if (m.isNil() || Number(m.count) !== 6) throw Error("原彩映射不兼容")
    return m
}

function strength(m) {
    var n = Number(ObjC.unwrap(m.objectForKey($(1))))
    if (!isFinite(n)) throw Error("无法读取原彩普通档")
    return n
}

function closeTo(a,b) { return Math.abs(a-b) < 0.00001 }

function update(value) {
    var m = mapping()
    var current = strength(m)
    if (closeTo(current,value)) return
    var ours = current >= 0.00399 && current <= 0.01201 && closeTo(current,Math.round(current*1000)/1000)
    if (!ours && !closeTo(current,original)) throw Error("原彩档位已被其他程序调整")
    var adjusted = m.mutableCopy
    adjusted.setObjectForKey($(value),$(1))
    if (!system.setPropertyForKey(adjusted,key)) throw Error("设置原彩强度失败")
    $.NSThread.sleepForTimeInterval(0.35)
    if (!closeTo(strength(mapping()),value)) throw Error("原彩强度未生效")
}

function nightShift() {
    var output = command("/usr/libexec/corebrightnessdiag",["nightshift"])
    var state = output.match(/\sBlueReductionEnabled\s*=\s*([01]);/)
    if (!state) throw Error("无法读取夜览")
    return state[1] === "1"
}

function toggle(enabled) {
    if (Boolean(tone.enabled) === enabled) return
    tone.setEnabled(enabled)
    $.NSThread.sleepForTimeInterval(0.5)
    if (Boolean(tone.enabled) !== enabled) throw Error("系统未确认原彩状态")
}

function run(args) {
    var action = args[0]
    if (action === "restore") {
        update(original)
        return
    }
    if (action === "off") {
        toggle(false)
        return
    }
    var state = loadState()
    var setting = action.match(/^front-(on|off|0|1|2)$/)
    if (setting) {
        if (setting[1] === "on" || setting[1] === "off") {
            state.enabled = setting[1] === "on"
            if (!state.enabled) state.kelvin = 0
        } else state.level = Number(setting[1])
        saveState(state)
        action = "prepare"
    }
    var reading = sample()
    if (action === "status") {
        var enabled = Boolean(tone.enabled)
        var ambient = reading.reason || reading.lux + " lux"
        var level = enabled ? read("ColorAdaptationStrength") : strength(mapping())
        var light = nightShift()
        var detail = light ? "夜览已开启，画面会偏暖" : ambient + (level <= 0.013 ? "  ·  轻原彩" : "  ·  系统原彩")
        var status = "等待采样"
        if (!state.enabled) status = "已关闭"
        else if (!enabled || light || reading.reason) status = "已暂停"
        else if (fresh(state,Date.now())) status = state.kelvin ? "约 "+Math.round(state.kelvin/10)*10+" K" : "暂无有效读数"
        return (enabled ? "原彩 开" : "原彩 关") + "     夜览 " + (light ? "开" : "关") +
            "\n" + detail + "\n" + (enabled ? "on" : "off") + "\n\n" +
            JSON.stringify({enabled:state.enabled,level:state.level,minutes:sampleMinutes[state.level],status:status})
    }
    if (action !== "on" && action !== "tick" && action !== "prepare") throw Error("未知操作")
    if (reading.reason || !tone.available || read("ColorAdaptationMode") !== 1) {
        if (action === "on" || action === "prepare") throw Error(reading.reason || "原彩普通档不可用")
        return
    }
    if (action === "on" && nightShift()) throw Error("请先关闭夜览以免偏黄")
    if (action === "tick") {
        if (!tone.enabled || nightShift() || !unlocked()) return
        sampleFront(state)
    }
    var clock = new Date()
    var kelvin = fresh(state,clock.getTime()) ? state.kelvin : 0
    update(target(reading.lux, clock.getHours() + clock.getMinutes()/60,kelvin))
    if (action === "on") toggle(true)
}
