// SPDX-License-Identifier: BSD-2-Clause-Patent
ObjC.import("AppKit")
ObjC.import("CoreGraphics")
ObjC.import("ColorSync")
ObjC.bindFunction("CGDisplayCreateUUIDFromDisplayID", ["id", ["unsigned int"]])

var panelRole = typeof eldenRole === "undefined" ? "" : eldenRole
var resourceHome = panelRole ? ObjC.unwrap($.NSBundle.mainBundle.bundlePath.stringByDeletingLastPathComponent) + "/"
    : ObjC.unwrap($.NSHomeDirectory()) + "/Library/Application Support/EldenDesktopExtras/"
var folder = resourceHome + "profiles/"
var original = null
var modes = [
    ["标准 P3", "Standard-P3"],
    ["标准 sRGB", "Standard-sRGB"],
    ["原生 P3 · 2.2", "Native-P3-Gamma-2.2"],
    ["系统原色", null],
    ["鲜艳 P3 · 近似", "Vivid-P3-Preview"],
    ["鲜艳 sRGB · 近似", "Vivid-sRGB-Preview"]
]
var win, actions, statusLine, lightLine, lightTask, lightPipe
var smartButton, ambientLine, smartOn = false, lightAction, notice = ""
var frontSwitch, frontLine, levels = [], frontLevel = 1, frontEnabled = false
var toneTool = resourceHome + "tone.sh"
var profiles = []
var pending = -1, timer = null, deadline = 0

function innerScreen() {
    var all = $.NSScreen.screens
    for (var i=0; i<all.count; i++) {
        var candidate = all.objectAtIndex(i)
        if ($.CGDisplayIsBuiltin(ObjC.unwrap(candidate.deviceDescription.objectForKey("NSScreenNumber")))) return candidate
    }
    return null
}
function displayUUID() {
    var builtIn = innerScreen()
    if (!builtIn) throw Error("请先启用内屏")
    var screen = ObjC.unwrap(builtIn.deviceDescription.objectForKey("NSScreenNumber"))
    if (!$.CGDisplayIsBuiltin(screen) || $.CGDisplayVendorNumber(screen) !== 1552 ||
        $.CGDisplayModelNumber(screen) !== 34640) throw Error("未识别 Y700 内屏")
    var uuid = $.CGDisplayCreateUUIDFromDisplayID(screen)
    var info = ObjC.castRefToObject($.ColorSyncDeviceCopyDeviceInfo($.kColorSyncDisplayDeviceClass, uuid))
    var factory = info.objectForKey("FactoryProfiles")
    var key = factory.objectForKey("DeviceDefaultProfileID")
    var url = factory.objectForKey(key).objectForKey("DeviceProfileURL")
    var factoryPath = ObjC.unwrap(url.path)
    if (!/^\/Library\/ColorSync\/Profiles\/Displays\/[^/]+\.icc$/i.test(factoryPath) ||
        (original && original !== factoryPath)) throw Error("请核对系统的出厂内屏配置")
    original = factoryPath
    return uuid
}

function currentIndex() {
    var screen = innerScreen()
    if (!screen) return -1
    var data = screen.colorSpace.ICCProfileData
    for (var i = 0; i < profiles.length; ++i) {
        if (profiles[i].data && data.isEqualToData(profiles[i].data)) return i
    }
    return -1
}

function rgba(r,g,b,a) {
    return $.NSColor.colorWithCalibratedRedGreenBlueAlpha(r,g,b,a)
}

function glassWindow(win, radius) {
    win.opaque = false
    win.hasShadow = true
    win.backgroundColor = $.NSColor.clearColor
    win.appearance = $.NSAppearance.appearanceNamed($.NSAppearanceNameDarkAqua)
    var view = $.NSVisualEffectView.alloc.initWithFrame(win.contentView.bounds)
    view.material = 13
    view.state = 1
    view.blendingMode = 0
    view.wantsLayer = true
    view.layer.cornerRadius = radius
    view.layer.masksToBounds = true
    var tint = roundedBox(view.bounds,radius,rgba(0.035,0.09,0.17,0.35))
    tint.autoresizingMask = 2 | 16
    view.addSubview(tint)
    win.contentView = view
}

function roundedBox(frame,radius,color) {
    var box = $.NSBox.alloc.initWithFrame(frame)
    box.boxType = 4
    box.titlePosition = 0
    box.borderType = 1
    box.cornerRadius = radius
    box.borderWidth = 0.7
    box.borderColor = rgba(0.90,0.96,1,0.22)
    box.fillColor = color
    box.frame = frame
    return box
}

var tiles = []
function label(x,y,w,h,size,bold) {
    var field = $.NSTextField.labelWithString("")
    field.frame = $.NSMakeRect(x,y,w,h)
    field.font = bold ? $.NSFont.boldSystemFontOfSize(size) : $.NSFont.systemFontOfSize(size)
    field.lineBreakMode = 4
    field.textColor = $.NSColor.whiteColor
    win.contentView.addSubview(field)
    return field
}

function symbol(name,x,y,size,tint) {
    var icon = $.NSImageView.alloc.initWithFrame($.NSMakeRect(x,y,size,size))
    icon.image = $.NSImage.imageWithSystemSymbolNameAccessibilityDescription(name,"")
    icon.imageScaling = 3
    icon.contentTintColor = tint
    win.contentView.addSubview(icon)
    return icon
}

function hit(title,action,frame) {
    var button = $.NSButton.buttonWithTitleTargetAction(title,actions,action)
    button.bordered = false
    button.transparent = true
    button.frame = frame
    button.setAccessibilityLabel(title)
    win.contentView.addSubview(button)
    return button
}

function show(index,message) {
    var available = !!innerScreen()
    if (!available) message = "请先启用内屏"
    tiles.forEach(function(tile,i) {
        tile.button.enabled = available
        var selected = index === i
        tile.plate.fillColor = selected ? rgba(0.13,0.44,0.89,0.64) : rgba(0.82,0.90,1,0.10)
        tile.plate.borderColor = selected ? rgba(0.55,0.83,1,0.92) : rgba(0.90,0.96,1,0.17)
        tile.check.hidden = !selected
        tile.icon.contentTintColor = selected ? $.NSColor.whiteColor : rgba(0.67,0.85,1,1)
        tile.button.setAccessibilityLabel(modes[i][0]+(selected ? "，当前使用" : ""))
    })
    statusLine.stringValue = message || (index < 0 ? "其他配置" : modes[index][0])
}

function frontRow(parent) {
    parent.addSubview(roundedBox($.NSMakeRect(16,97,398,74),15,rgba(0.65,0.8,1,0.09)))
    symbol("camera.fill",29,123,21,rgba(0.54,0.85,1,1))
    label(60,135,130,21,14,true).stringValue = "前摄采样"
    frontLine = label(60,111,151,19,12,false)
    frontLine.textColor = rgba(0.77,0.86,0.97,1)
    frontLine.stringValue = "读取设置…"
    frontSwitch = $.NSSwitch.alloc.initWithFrame($.NSMakeRect(352,120,48,28))
    frontSwitch.target = actions
    frontSwitch.action = "toggleFront:"
    frontSwitch.setAccessibilityLabel("前摄采样")
    frontSwitch.toolTip = "原彩开启时短暂使用前摄估算色温，锁屏暂停"
    frontSwitch.enabled = false
    parent.addSubview(frontSwitch)
    ;["低","中","高"].forEach(function(name,i) {
        var rect = $.NSMakeRect(207+i*46,112,44,44)
        var plate = roundedBox(rect,12,rgba(1,1,1,0.08))
        parent.addSubview(plate)
        var text = label(rect.origin.x,123,44,22,14,true)
        text.stringValue = name
        text.alignment = 1
        var button = hit(name+"频采样","chooseLevel:",rect)
        button.tag = i
        button.enabled = false
        button.toolTip = "每 "+[60,30,5][i]+" 分钟采样一次"
        levels.push({plate:plate,button:button})
    })
}

function showFront(info) {
    frontLevel = info.level
    frontEnabled = info.enabled
    frontSwitch.state = frontEnabled ? 1 : 0
    frontSwitch.enabled = true
    frontLine.stringValue = frontEnabled ? info.minutes+" 分钟 · "+info.status : "已关闭"
    frontLine.toolTip = "有效估值用于下次开启原彩"
    levels.forEach(function(item,i) {
        item.button.enabled = frontEnabled
        item.plate.alphaValue = frontEnabled ? 1 : 0.45
        item.plate.fillColor = i === frontLevel && frontEnabled ?
            rgba(0.13,0.44,0.89,0.85) : rgba(1,1,1,0.08)
        item.button.setAccessibilityLabel(["低","中","高"][i]+"频采样"+(i === frontLevel ? "，已选中" : ""))
    })
}

var hdSwitch, externalLine, hdLine
var displayBusy = false, displayAPI = false
try {
    ObjC.bindFunction("CGSGetNumberOfDisplayModes",["int",["unsigned int","int *"]])
    ObjC.bindFunction("CGSGetDisplayModeDescriptionOfLength",["int",["unsigned int","int","void *","int"]])
    ObjC.bindFunction("CGSConfigureDisplayMode",["int",["void *","unsigned int","int"]])
    displayAPI = true
} catch (error) { console.log(String(error)) }

function externalScreen() {
    var screens = $.NSScreen.screens
    for (var i = 0; i < screens.count; i++) {
        var screen = screens.objectAtIndex(i)
        var id = ObjC.unwrap(screen.deviceDescription.objectForKey("NSScreenNumber"))
        if ($.CGDisplayIsBuiltin(id) || !$.CGDisplayIsActive(id)) continue
        var mode = $.CGDisplayCopyDisplayMode(id)
        var width = Number($.CGDisplayModeGetWidth(mode))
        var height = Number($.CGDisplayModeGetHeight(mode))
        var pixels = Number($.CGDisplayModeGetPixelWidth(mode))
        var lines = Number($.CGDisplayModeGetPixelHeight(mode))
        return {
            id:id, name:ObjC.unwrap(screen.localizedName), mirror:!!$.CGDisplayIsInMirrorSet(id),
            width:width, height:height, pixels:pixels, lines:lines,
            hz:$.CGDisplayModeGetRefreshRate(mode), retina:pixels === width*2 && lines === height*2
        }
    }
    return null
}

// WindowServer also lists 2x modes absent from CGDisplayCopyAllDisplayModes.
function matchingMode(screen, retina) {
    if (!displayAPI || screen.mirror || screen.pixels !== 3840 || screen.lines !== 2160 || !screen.hz) return -1
    var count = Ref()
    if ($.CGSGetNumberOfDisplayModes(screen.id,count) !== 0) return -1
    var width = retina ? 1920 : 3840
    var height = retina ? 1080 : 2160
    var data = $.NSMutableData.dataWithLength(212)
    for (var i=0; i<count[0]; i++) {
        if ($.CGSGetDisplayModeDescriptionOfLength(screen.id,i,data.mutableBytes,212) !== 0) continue
        var bytes = data.bytes
        function word(offset) {
            return bytes[offset] + bytes[offset+1]*256 + bytes[offset+2]*65536 + bytes[offset+3]*16777216
        }
        // The final float in the 212-byte descriptor encodes the backing scale.
        if (!(word(4) & 1) || word(8) !== width || word(12) !== height) continue
        if (word(208) !== (retina ? 0x40000000 : 0x3f800000)) continue
        if (Math.abs(word(36) - screen.hz) < 0.2) return word(0)
    }
    return -1
}

function setExternalMode(id, mode, scope) {
    requireFreeDisplay()
    var config = Ref()
    if ($.CGBeginDisplayConfiguration(config) !== 0) throw Error("无法配置显示器")
    try {
        if ($.CGSConfigureDisplayMode(config[0],id,mode) !== 0) throw Error("模式不可用")
    } catch (error) {
        $.CGCancelDisplayConfiguration(config[0])
        throw error
    }
    if ($.CGCompleteDisplayConfiguration(config[0],scope) !== 0) throw Error("切换失败")
}

function updateExternal() {
    if (displayBusy) return
    hdSwitch.enabled = false
    hdSwitch.state = 0
    externalLine.stringValue = "未连接"
    hdLine.stringValue = "请接入 4K 显示器"
    try {
        var screen = externalScreen()
        if (!screen) return
        externalLine.stringValue = screen.name + "  ·  " + screen.pixels + " × " + screen.lines + "  ·  " + Math.round(screen.hz) + " Hz"
        hdSwitch.state = screen.retina ? 1 : 0
        hdLine.stringValue = "桌面 " + screen.width + " × " + screen.height + (screen.retina ? "   ·   2×" : "   ·   1×")
        if (layoutOwner) {
            hdLine.stringValue = ownerHint(layoutOwner)
        } else if (layoutTrial) {
            hdLine.stringValue = "请先完成外屏布局切换"
        } else if (screen.mirror) {
            hdLine.stringValue = "请先关闭屏幕镜像"
        } else if (screen.pixels !== 3840 || screen.lines !== 2160) {
            hdLine.stringValue = "请先选择 3840 × 2160 输出"
        } else if (matchingMode(screen,!screen.retina) < 0) {
            hdLine.stringValue = "当前刷新率缺少对应的缩放模式"
        } else {
            hdSwitch.enabled = true
        }
    } catch (error) {
        hdLine.stringValue = "暂时无法读取显示模式"
        console.log(String(error))
    }
}

function changeOutput(sender) {
    if (layoutTrial) return updateExternal()
    if (displayBusy) return
    var enable = Number(sender.state) === 1
    var message = ""
    displayBusy = true
    hdSwitch.enabled = false
    try {
        var screen = externalScreen()
        if (!screen || screen.mirror) throw Error("请检查外屏连接")
        var target = matchingMode(screen,enable)
        if (target < 0) throw Error("未找到同刷新率的 4K 模式")
        setExternalMode(screen.id,target,$.kCGConfigurePermanently)
        var actual = externalScreen()
        if (!actual || actual.id !== screen.id) throw Error("外屏连接已改变")
        if (actual.retina !== enable)
            throw Error("未能切换，请检查显示器设置")
    } catch (error) {
        message = String(error.message)
    } finally {
        displayBusy = false
        updateExternal()
        if (message) hdLine.stringValue = message
    }
}

function externalControls(parent) {
    label(17,135,108,26,17,true).stringValue = "外接显示器"
    externalLine = label(125,137,288,21,12,false)
    externalLine.alignment = 1
    externalLine.textColor = rgba(0.74,0.88,1,1)
    parent.addSubview(roundedBox($.NSMakeRect(16,15,398,115),15,rgba(0.65,0.8,1,0.09)))
    function row(y,title,icon,tag) {
        symbol(icon,29,y+17,21,rgba(0.54,0.85,1,1))
        label(60,y+27,270,21,14,true).stringValue = title
        var detail = label(60,y+8,284,19,12,false)
        detail.textColor = rgba(0.77,0.86,0.97,1)
        var control = $.NSSwitch.alloc.initWithFrame($.NSMakeRect(352,y+14,48,28))
        control.target = actions
        control.action = "changeOutput:"
        control.tag = tag
        control.setAccessibilityLabel("外接显示器 "+title)
        parent.addSubview(control)
        return {control:control,detail:detail}
    }
    var hd = row(44,"HiDPI","display",1)
    hdSwitch = hd.control
    hdLine = hd.detail
    hdSwitch.toolTip = "开启后以 1920 × 1080 的桌面大小显示，关闭后恢复 3840 × 2160"
    updateExternal()
}

var layoutItems = [], layoutStatus, layoutTrial = null, layoutTimer, lastDesktop
var layoutOwner = ""
var layoutNotice = "", noticeUntil = 0
var layoutModes = ["extend","mirror","only"]
function layoutRow(parent) {
    label(17,80,96,22,14,true).stringValue = "外屏模式"
    layoutStatus = label(109,80,305,21,12,false)
    layoutStatus.alignment = 1
    layoutStatus.textColor = rgba(0.74,0.88,1,1)
    ;["扩展","镜像","仅外屏"].forEach(function(title,i) {
        var x = 16+i*135, rect = $.NSMakeRect(x,21,128,50)
        var plate = roundedBox(rect,13,rgba(1,1,1,0.08))
        parent.addSubview(plate)
        var icon = symbol(["rectangle.on.rectangle.angled","rectangle.on.rectangle","display"][i],x+19,36,20,$.NSColor.whiteColor)
        var text = label(x+49,34,74,22,14,true)
        text.stringValue = title
        var button = hit(title,"chooseLayout:",rect)
        button.tag = i
        layoutItems.push({plate:plate,button:button,text:text,icon:icon})
    })
    layoutRefresh()
}

function layoutRefresh(message) {
    if (!layoutStatus) return
    var state
    try { state = screens(rememberedPanel()) }
    catch(error) { message = String(error.message) }
    var owner = state && state.display ? externalDisplayOwner() : ""
    if (owner) {
        // A brief takeover can fall between two guard polls. Keep the trial
        // locked until its helper has finished rollback or handed off the panel.
        if (layoutTrial) layoutTrial.retiring = true
        lastDesktop = null
    }
    var finished = layoutTrial && !layoutTrial.guard.isRunning
    if (finished) {
        layoutTrial = null
        if (state && state.mode === "extend") message = "已恢复扩展"
    }
    if (owner !== layoutOwner || finished) {
        layoutOwner = owner
        updateExternal()
    }
    var retiring = layoutTrial && layoutTrial.retiring
    var ready = !owner && !retiring && state && state.display && state.mode !== "inactive"
    var countdown = layoutTrial && Math.ceil((layoutTrial.expiry-Date.now())/1000)
    if (message) {
        layoutNotice = message
        noticeUntil = Date.now()+3500
    } else if (Date.now()<noticeUntil) message = layoutNotice
    var matched = layoutTrial && ready && state.mode === layoutTrial.mode && state.display === layoutTrial.display
    layoutItems.forEach(function(item,i) {
        var selected = ready && state.mode === layoutModes[i]
        item.button.enabled = !!(ready && (!layoutTrial || (countdown>0 && matched && selected)))
        item.plate.fillColor = selected ? rgba(0.13,0.44,0.89,0.64) : rgba(0.82,0.90,1,0.10)
        item.text.alphaValue = item.icon.alphaValue = item.button.enabled ? 1 : 0.45
    })
    if (retiring) message = "正在结束上次切换…"
    else if (layoutTrial && countdown <= 0) message = "正在恢复扩展…"
    else if (layoutTrial) message = matched ? "再点一次保留 · " + countdown + " 秒后恢复" : "等待系统确认 · " + countdown + " 秒"
    layoutStatus.stringValue = owner ? ownerHint(owner) : message || (ready ? "" : "请连接外接显示器")
}

function chooseLayout(sender) {
    var mode = layoutModes[Number(sender.tag)]
    try {
        var state = screens(rememberedPanel())
        if (!state.display || state.mode === "inactive") return layoutRefresh()
        requireFreeDisplay()
        if (layoutTrial) {
            if (layoutTrial.retiring || !layoutTrial.guard.isRunning ||
                layoutTrial.mode !== mode || state.mode !== mode || state.display !== layoutTrial.display ||
                Date.now() >= layoutTrial.expiry) return layoutRefresh()
            var confirmation = layoutHome() + "keep-" + layoutTrial.token
            if (!$("ok").writeToFileAtomicallyEncodingError(confirmation,true,$.NSUTF8StringEncoding,$()))
                throw Error("未能保存，请重试")
            layoutTrial = null
            updateExternal()
            return layoutRefresh("已保留至本次登录结束")
        }
        if (state.mode === mode) return layoutRefresh()
        noticeUntil = 0
        if (mode !== "extend") {
            if (state.mode === "extend") lastDesktop = desktopSnapshot(state)
            if (!$(String(state.panel)).writeToFileAtomicallyEncodingError(layoutHome()+"panel-id",true,$.NSUTF8StringEncoding,$()))
                throw Error("无法记录内屏")
            var token = ObjC.unwrap($.NSUUID.UUID.UUIDString)
            var guard = $.NSTask.alloc.init
            guard.launchPath = "/usr/bin/osascript"
            guard.standardOutput = $.NSFileHandle.fileHandleWithNullDevice
            guard.standardError = $.NSFileHandle.fileHandleWithNullDevice
            guard.arguments = ["-l","JavaScript",resourceHome+"guard.js",String(state.panel),String(state.display),mode,token,JSON.stringify(lastDesktop || null)]
            guard.launch
            if (!guard.isRunning) throw Error("未能启动自动恢复")
            layoutTrial = {mode:mode,display:state.display,token:token,guard:guard,expiry:Date.now()+15000}
            updateExternal()
        }
        try { layoutChange(state,mode,false,lastDesktop) }
        catch(error) {
            if (mode !== "extend" || !lastDesktop) throw error
            layoutChange(state,mode)
        }
        layoutRefresh()
    } catch(error) {
        if (token && layoutTrial) {
            layoutTrial.retiring = true
            $("cancel").writeToFileAtomicallyEncodingError(layoutHome()+"cancel-"+token,true,$.NSUTF8StringEncoding,$())
        }
        layoutRefresh(String(error.message))
    }
}
function layoutTick() {
    if (layoutTrial || win.isKeyWindow) layoutRefresh()
}

function createPanel() {
    var height = {display:261, color:223, tone:196}[panelRole] || 646
    win = $.NSWindow.alloc.initWithContentRectStyleMaskBackingDefer($.NSMakeRect(0,0,430,height),7,2,false)
    win.releasedWhenClosed = false
    win.title = {display:"外接显示", color:"内屏色彩", tone:"智能原彩"}[panelRole] || "Y700 显示"
    win.titlebarAppearsTransparent = true
    glassWindow(win,18)
    var parent = win.contentView
    if (!panelRole || panelRole === "color") colorControls(parent)
    if (!panelRole || panelRole === "tone") lightingControls(parent)
    if (panelRole === "color") return moveControls(parent,-170)
    if (panelRole === "tone") return
    if (!panelRole) moveControls(parent,160)
    externalControls(parent)
    moveControls(parent,96)
    layoutRow(parent)
}

function moveControls(parent, offset) {
    var views = parent.subviews
    for (var i=1; i<views.count; i++) {
        var view = views.objectAtIndex(i)
        var point = view.frame.origin
        view.setFrameOrigin($.NSMakePoint(point.x,point.y+offset))
    }
}

function colorControls(parent) {
    label(17,347,108,26,18,true).stringValue = "色彩模式"
    statusLine = label(122,349,292,21,13,false)
    statusLine.alignment = 1
    statusLine.textColor = rgba(0.74,0.88,1,1)
    var icons = ["photo","globe","display","apple.logo","sun.max.fill","sun.max"]
    modes.forEach(function(mode,i) {
        var path = mode[1] ? folder + mode[1] + ".icc" : original
        profiles.push({path:path, data:path ? $.NSData.dataWithContentsOfFile(path) : null})
        var x = 16+(i%2)*203
        var y = 293-Math.floor(i/2)*54
        var rect = $.NSMakeRect(x,y,195,46)
        var plate = roundedBox(rect,13,rgba(0.82,0.90,1,0.10))
        parent.addSubview(plate)
        var icon = symbol(icons[i],x+13,y+13,20,$.NSColor.whiteColor)
        label(x+42,y+12,124,21,14,false).stringValue = mode[0]
        var check = symbol("checkmark.circle.fill",x+165,y+14,18,$.NSColor.whiteColor)
        check.hidden = true
        var button = hit(mode[0],"switchMode:",rect)
        button.tag = i
        tiles.push({plate:plate,icon:icon,check:check,button:button})
    })
}

function lightingControls(parent) {
    frontRow(parent)
    var footer = roundedBox($.NSMakeRect(16,15,398,74),15,rgba(0.65,0.8,1,0.09))
    parent.addSubview(footer)
    symbol("sun.max.fill",29,42,21,rgba(1,0.80,0.44,1))
    lightLine = label(60,53,209,21,14,true)
    lightLine.stringValue = "原彩显示"
    ambientLine = label(60,30,209,19,12,false)
    ambientLine.textColor = rgba(0.77,0.86,0.97,1)
    ambientLine.stringValue = "正在读取环境光…"
    smartButton = $.NSSwitch.alloc.initWithFrame($.NSMakeRect(273,38,48,28))
    smartButton.target = actions
    smartButton.action = "toggleTone:"
    smartButton.setAccessibilityLabel("原彩显示")
    smartButton.enabled = false
    parent.addSubview(smartButton)
    var settings = roundedBox($.NSMakeRect(337,30,63,44),12,rgba(0.75,0.86,1,0.13))
    parent.addSubview(settings)
    symbol("slider.horizontal.3",357,41,22,rgba(0.83,0.91,1,1))
    var settingsButton = hit("显示器设置","settings:",settings.frame)
    settingsButton.toolTip = "显示器设置"

}

function check() {
    timer = null
    var index = currentIndex()
    if (index === pending || Date.now() >= deadline) {
        show(index, index === pending ? "" : "系统尚未确认，点选模式重试")
        pending = -1
        return
    }
    timer = $.NSTimer.scheduledTimerWithTimeIntervalTargetSelectorUserInfoRepeats(
        0.12, actions, "check:", null, false)
}

function selectMode(sender) {
    var index = Number(sender.tag)
    if (timer) timer.invalidate
    timer = null
    pending = -1
    try {
        var uuid = displayUUID()
        var profile = profiles[index]
        if (!modes[index][1] && !profile.path) {
            profile.path = original
            profile.data = $.NSData.dataWithContentsOfFile(original)
        }
        var installed = $.NSData.dataWithContentsOfFile(profile.path)
        if (!profile.data.isEqualToData(installed)) throw Error("配置已变更，请重新安装")
        var dict = $.NSMutableDictionary.alloc.init
        dict.setObjectForKey($.NSURL.fileURLWithPath(profile.path), ObjC.castRefToObject($.kColorSyncDeviceDefaultProfileID))
        dict.setObjectForKey(ObjC.castRefToObject($.kCFPreferencesCurrentUser), ObjC.castRefToObject($.kColorSyncProfileUserScope))
        if (!$.ColorSyncDeviceSetCustomProfiles($.kColorSyncDisplayDeviceClass, uuid, dict))
            throw Error("切换失败，请检查显示器设置")
        pending = index
        deadline = Date.now() + 3000
        show(index, "正在切换  " + modes[index][0])
        check()
    } catch (e) {
        show(currentIndex(), String(e.message))
    }
}

function refresh() {
    if (!panelRole || panelRole === "display") {
        updateExternal()
        layoutRefresh()
    }
    if ((!panelRole || panelRole === "color") && pending < 0) show(currentIndex())
    if ((!panelRole || panelRole === "tone") && !lightTask) readLighting("status")
}

function toggleTone() {
    if (lightTask) return
    ambientLine.stringValue = smartOn ? "正在关闭原彩…" : "正在读取环境光…"
    readLighting(smartOn ? "off" : "on")
}

function readLighting(action) {
    lightAction = action
    smartButton.enabled = false
    frontSwitch.enabled = false
    levels.forEach(function(item){item.button.enabled=false})
    lightTask = $.NSTask.alloc.init
    lightPipe = $.NSPipe.pipe
    lightTask.launchPath = "/bin/bash"
    lightTask.arguments = [toneTool, action]
    lightTask.standardOutput = lightPipe
    lightTask.standardError = lightPipe
    lightTask.launch
    actions.performSelectorWithObjectAfterDelay("lighting:", $(), 0.4)
}

function lighting() {
    if (lightTask.isRunning) {
        actions.performSelectorWithObjectAfterDelay("lighting:", $(), 0.3)
        return
    }
    var data = lightPipe.fileHandleForReading.readDataToEndOfFile
    var text = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, 4)).trim().split("\n")
    var ok = lightTask.terminationStatus === 0
    lightTask = null
    if (!ok) {
        var detail = text.join(" ").match(/[\u4e00-\u9fff，]+/)
        notice = detail ? detail[0] : "读取失败，请重试"
    }
    if (lightAction !== "status") {
        readLighting("status")
        return
    }
    if (!ok || (text[2] !== "on" && text[2] !== "off")) {
        smartButton.state = smartOn ? 1 : 0
        smartButton.enabled = false
        ambientLine.stringValue = notice || "等待系统确认"
        notice = ""
        return
    }
    lightLine.stringValue = text[0]
    smartOn = text[2] === "on"
    smartButton.state = smartOn ? 1 : 0
    smartButton.enabled = true
    if (text[4]) showFront(JSON.parse(text[4]))
    else frontLine.stringValue = "请更新原彩组件"
    ambientLine.stringValue = notice || text[3] || text[1] || "等待光线读数"
    notice = ""
}

function method(fn) { return {types:["void", ["id"]], implementation:fn} }
ObjC.registerSubclass({
    name:"Y700ColorActions", superclass:"NSObject", methods:{
        "changeOutput:":method(changeOutput),

        "chooseLayout:":method(chooseLayout),
        "tickLayout:":method(layoutTick),
        "screenChanged:":method(refresh),
        "reopen:":method(reopen),
        "switchMode:":method(selectMode),
        "check:":method(check),
        "active:":method(refresh),
        "lighting:":method(lighting),
        "toggleTone:":method(toggleTone),
        "toggleFront:":method(function() {
            if (!lightTask) readLighting(frontEnabled ? "front-off" : "front-on")
        }),
        "chooseLevel:":method(function(sender) {
            var level = Number(sender.tag)
            if (!lightTask && frontEnabled && level !== frontLevel) readLighting("front-"+level)
        }),
        "poll:":method(function() {
            if (win.isKeyWindow && !lightTask) readLighting("status")
        }),
        "settings:":method(function() {
            $.NSWorkspace.sharedWorkspace.openURL($.NSURL.URLWithString("x-apple.systempreferences:com.apple.Displays-Settings.extension"))
        }),
        "closeWindow:":method(function() { $.NSApplication.sharedApplication.terminate(null) })
    }
})

function run() {
    var app = $.NSApplication.sharedApplication
    actions = $.Y700ColorActions.alloc.init
    if ((!panelRole || panelRole === "color") && innerScreen()) displayUUID()
    if (panelRole) $.NSDistributedNotificationCenter.defaultCenter.addObserverSelectorNameObject(
        actions,"reopen:",$("org.elden.desktop.reopen."+panelRole),$())
    createPanel()
    var center = $.NSNotificationCenter.defaultCenter
    center.addObserverSelectorNameObject(actions, "closeWindow:", $.NSWindowWillCloseNotification, win)
    center.addObserverSelectorNameObject(actions, "active:", $.NSWindowDidBecomeKeyNotification, win)
    center.addObserverSelectorNameObject(actions, "screenChanged:", $.NSApplicationDidChangeScreenParametersNotification, null)
    if (!panelRole || panelRole === "display")
        layoutTimer = $.NSTimer.scheduledTimerWithTimeIntervalTargetSelectorUserInfoRepeats(1,actions,"tickLayout:",null,true)
    win.center
    win.makeKeyAndOrderFront(null)
    app.activateIgnoringOtherApps(true)
    refresh()
    if (!panelRole || panelRole === "tone")
        $.NSTimer.scheduledTimerWithTimeIntervalTargetSelectorUserInfoRepeats(20, actions, "poll:", null, true)
}

function reopen() { win.makeKeyAndOrderFront(null) }
