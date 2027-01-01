// SPDX-License-Identifier: BSD-2-Clause-Patent
ObjC.import("AppKit")
ObjC.import("CoreGraphics")
var win
var core = (function () {
    var actions = [
        ["desktop", "显示桌面"],
        ["home", "应用总览"],
        ["shelf", "程序坞"],
        ["switcher", "多任务"],
        ["previous", "上一个应用"],
        ["next", "下一个应用"],
        ["keyboard", "悬浮键盘"],
        ["pinyin", "中文全拼"],
        ["dismiss", "收起"],
        ["stage", "窗口控制"],
        ["none", "禁用"]
    ]
    var items = [
        ["up", "上滑", "轻扫上滑，默认显示桌面"],
        ["hold", "上滑停顿", "停住不动，默认程序坞"],
        ["switcher", "上滑过 1/3 后停顿", "停住后继续上滑，默认多任务"],
        ["down", "下滑", "向下轻扫，默认收起"],
        ["left", "左滑", "横向左扫，默认下一个应用"],
        ["right", "右滑", "横向右扫，默认上一个应用"],
        ["tap", "轻点", "轻点底部细条，默认程序坞"],
        ["doubleTap", "双击", "快速双击，默认悬浮键盘"],
        ["longPress", "长按", "按住不动，默认窗口控制"]
    ]
    var scales = [
        {percent: 200, title: "2× 空间"},
        {percent: 225, title: "2.25× 均衡"},
        {percent: 250, title: "2.5× 大字"}
    ]
    function defaults() {
        return {
            version: 1,
            autoMaximize: true,
            libraryTouch: true,
            gesture: {
                enabled: true,
                items: {
                    up: "desktop", hold: "shelf", switcher: "switcher", down: "dismiss",
                    left: "next", right: "previous", tap: "shelf", doubleTap: "keyboard", longPress: "stage"
                }
            }
        }
    }
    function actionIds() {
        return actions.map(function (action) { return action[0] })
    }
    function actionLabel(id) {
        for (var i = 0; i < actions.length; i++) if (actions[i][0] === id) return actions[i][1]
        return actions[actions.length - 1][1]
    }
    function actionIdByLabel(label) {
        for (var i = 0; i < actions.length; i++) if (actions[i][1] === label) return actions[i][0]
        return "none"
    }
    function sanitize(input) {
        var out = defaults()
        if (!input || typeof input !== "object" || Array.isArray(input)) return out
        if (input.autoMaximize === false) out.autoMaximize = false
        if (input.libraryTouch === false) out.libraryTouch = false
        var gesture = input.gesture
        if (gesture && typeof gesture === "object" && !Array.isArray(gesture)) {
            if (gesture.enabled === false) out.gesture.enabled = false
            var source = gesture.items
            if (source && typeof source === "object" && !Array.isArray(source)) {
                items.forEach(function (row) {
                    var value = source[row[0]]
                    if (value === null || value === false) out.gesture.items[row[0]] = "none"
                    else if (typeof value === "string" && actionIds().indexOf(value) >= 0) out.gesture.items[row[0]] = value
                })
            }
        }
        return out
    }
    function parse(text) {
        if (typeof text !== "string" || !text.trim()) return { state: defaults(), status: "empty", document: null }
        var doc = null
        try { doc = JSON.parse(text) } catch (error) { return { state: defaults(), status: "invalid", document: null } }
        if (!doc || typeof doc !== "object" || Array.isArray(doc)) return { state: defaults(), status: "invalid", document: null }
        return { state: sanitize(doc), status: "ok", document: doc }
    }
    // Build the document to write; unknown top-level keys from the previous
    // valid document are preserved so other components can extend the file.
    function document(state, base) {
        var doc = {}
        if (base && typeof base === "object" && !Array.isArray(base)) {
            Object.keys(base).forEach(function (key) { doc[key] = base[key] })
        }
        doc.version = 1
        doc.autoMaximize = state.autoMaximize !== false
        doc.libraryTouch = state.libraryTouch !== false
        doc.gesture = { enabled: state.gesture.enabled !== false, items: {} }
        var fallback = defaults().gesture.items
        items.forEach(function (row) {
            var value = state.gesture.items[row[0]]
            doc.gesture.items[row[0]] = actionIds().indexOf(value) >= 0 ? value : fallback[row[0]]
        })
        return doc
    }
    function serialize(doc) { return JSON.stringify(doc, null, 2) + "\n" }
    function directory(home) {
        var base = home
        if (!base) {
            if (typeof ObjC !== "undefined") base = ObjC.unwrap($.NSHomeDirectory())
            else if (typeof process !== "undefined" && process.env) base = process.env.HOME || process.env.USERPROFILE || ""
        }
        return base + "/Library/Application Support/EldenDesktopExtras"
    }
    function filePath(home) { return directory(home) + "/preferences.json" }
    function readText(home) {
        try {
            var target = filePath(home)
            if (!$.NSFileManager.defaultManager.fileExistsAtPath(target)) return null
            var file = $.NSString.stringWithContentsOfFileEncodingError(target, $.NSUTF8StringEncoding, $())
            if (!file) return null
            var text = ObjC.unwrap(file)
            return typeof text === "string" ? text : null
        } catch (error) { return null }
    }
    // Foundation atomic write: writes to a temporary file and renames it into
    // place, so the tablet runtime never observes a half-written JSON file.
    function writeAtomic(text, home) {
        try {
            var target = filePath(home)
            var dir = directory(home)
            var fm = $.NSFileManager.defaultManager
            if (!fm.fileExistsAtPath(dir)) {
                var created = fm.createDirectoryAtPathWithIntermediateDirectoriesAttributesError(dir, true, $(), $())
                if (!created) return { ok: false, error: "无法创建配置目录" }
            }
            var wrote = $(text).writeToFileAtomicallyEncodingError(target, true, $.NSUTF8StringEncoding, $())
            if (!wrote) return { ok: false, error: "无法写入 preferences.json" }
            var back = readText(home)
            if (back !== text) return { ok: false, error: "写入校验失败" }
            return { ok: true }
        } catch (error) {
            return { ok: false, error: String(error && error.message ? error.message : error) }
        }
    }
    // Layout in top-down coordinates (the canvas view is flipped).
    return {items:items,actions:actions,scales:scales,defaults:defaults,parse:parse,document:document,
        serialize:serialize,readText:readText,writeAtomic:writeAtomic,actionLabel:actionLabel,actionIdByLabel:actionIdByLabel}
})()
var scaleTimeout
var scaleTiles = []
function updateScale() {
    var d = $.CGMainDisplayID()
    var single = Number($.NSScreen.screens.count) === 1 && $.CGDisplayIsBuiltin(d)
    var mode = $.CGDisplayCopyDisplayMode(d)
    var width = Number($.CGDisplayModeGetWidth(mode))
    var height = Number($.CGDisplayModeGetHeight(mode))
    var size = Math.max(width,height)
    var current = single && Number($.CGDisplayModeGetPixelWidth(mode)) === width*2
        ? Math.round(3040/size*100) : null
    scaleTiles.forEach(function(tile,index) {
        tile.button.enabled = single
        tile.box.fillColor = current === core.scales[index].percent ?
            rgba(0.13,0.48,0.94,0.76) : rgba(0.8,0.9,1,0.115)
    })
    gestureViews.scaleStatus.stringValue = single ? width+" × "+height+" 点" : "请仅使用内屏"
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

var gestureWindow, gestureController, gestureViews = {}, gestureDocument
function gestureSave(change) {
    var source = core.parse(core.readText())
    var next = source.state
    change(next)
    var result = core.writeAtomic(core.serialize(core.document(next,source.document)))
    gestureSync(result.ok ? "已保存" : "保存失败，请重试")
}
function gestureSync(message) {
    var loaded = core.parse(core.readText())
    gestureDocument = loaded.state
    var model = gestureDocument.gesture
    gestureViews.master.state = model.enabled ? 1 : 0
    gestureViews.max.state = gestureDocument.autoMaximize ? 1 : 0
    gestureViews.library.state = gestureDocument.libraryTouch !== false ? 1 : 0
    core.items.forEach(function(row) {
        var popup = gestureViews[row[0]]
        popup.selectItemWithTitle(core.actionLabel(model.items[row[0]]))
        popup.enabled = model.enabled
    })
    gestureViews.status.stringValue = message || (loaded.status === "invalid" ? "配置异常，使用默认值" : "")
}
function requestScale(index) {
    if (scaleTimeout || !core.scales[index]) return
    gestureViews.scaleStatus.stringValue = "正在读取内屏…"
    scaleTimeout = $.NSTimer.scheduledTimerWithTimeIntervalTargetSelectorUserInfoRepeats(
        2,gestureController,"scaleTimeout:",null,false)
    $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately(
        $("local.y700guide.scale."+core.scales[index].percent), $("Y700Gestures"), $.NSDictionary.dictionary, true)
}
function method(fn) { return {types:["void",["id"]],implementation:fn} }
ObjC.registerSubclass({name:"Y700GestureActions",superclass:"NSObject",methods:{
    "master:":method(function(sender) {
        gestureSave(function(doc){ doc.gesture.enabled = !!Number(sender.state) })
    }),
    "maximize:":method(function(sender) {
        gestureSave(function(doc){ doc.autoMaximize = !!Number(sender.state) })
    }),
    "library:":method(function(sender) {
        gestureSave(function(doc){ doc.libraryTouch = !!Number(sender.state) })
    }),
    "mapping:":method(function(sender) {
        var key = core.items[Number(sender.tag)][0]
        var value = core.actionIdByLabel(ObjC.unwrap(sender.titleOfSelectedItem))
        gestureSave(function(doc){ doc.gesture.items[key] = value })
    }),
    "restore:":method(function(){
        gestureSave(function(doc){ doc.gesture.items = core.defaults().gesture.items })
    }),
    "reopen:":method(reopen),
    "active:":method(function(){ gestureSync(); updateScale() }),
    "screen:":method(updateScale),
    "scale:":method(function(sender){ requestScale(Number(sender.tag)) }),
    "scaleAck:":method(function(note){
        if (scaleTimeout) scaleTimeout.invalidate
        scaleTimeout = null
        updateScale()
        var title = ObjC.unwrap(note.userInfo.objectForKey($("message")))
        if (title) gestureViews.scaleStatus.stringValue = title.indexOf("秒后自动还原") >= 0 ? "请在右侧选择保留或还原" : title
    }),
    "scaleTimeout:":method(function(){
        scaleTimeout = null
        gestureViews.scaleStatus.stringValue = "请仅使用内屏，并检查手势服务"
    }),
    "close:":method(function(){ $.NSApplication.sharedApplication.terminate(null) })
}})
function run() {
    var app = $.NSApplication.sharedApplication
    gestureController = $.Y700GestureActions.alloc.init
    if (typeof eldenRole !== "undefined") {
        $.NSDistributedNotificationCenter.defaultCenter.addObserverSelectorNameObject(
            gestureController, "reopen:", $("org.elden.desktop.reopen.gestures"), $())
    }
    var screen = $.NSScreen.mainScreen
    if (!screen || screen.isNil()) screen = $.NSScreen.screens.firstObject
    var visible = screen && !screen.isNil() ? screen.visibleFrame : $.NSMakeRect(0,0,430,700)
    var height = Math.min(648, Math.max(520, Math.floor(visible.size.height - 38)))
    win = $.NSWindow.alloc.initWithContentRectStyleMaskBackingDefer($.NSMakeRect(0,0,430,height),7,2,false)
    win.title = "Y700 手势"
    win.releasedWhenClosed = false
    win.titlebarAppearsTransparent = true
    glassWindow(win,18)
    var parent = win.contentView
    function toggle(y,title,icon,action) {
        parent.addSubview(roundedBox($.NSMakeRect(16,y,398,44),14,rgba(0.65,0.8,1,0.10)))
        symbol(icon,29,y+11,22,rgba(0.54,0.85,1,1))
        label(62,y+10,275,23,15,true).stringValue = title
        var control = $.NSSwitch.alloc.initWithFrame($.NSMakeRect(351,y+8,48,28))
        control.target = gestureController
        control.action = action
        control.setAccessibilityLabel(title)
        parent.addSubview(control)
        return control
    }
    var top = height - 52
    gestureViews.master = toggle(top,"启用触控手势","hand.draw","master:")
    gestureViews.max = toggle(top-50,"台前调度自动最大化","rectangle.inset.filled","maximize:")
    gestureViews.library = toggle(top-100,"应用库触控优化","square.grid.2x2","library:")
    var scaleY = height - 244
    parent.addSubview(roundedBox($.NSMakeRect(16,scaleY,398,86),14,rgba(0.65,0.8,1,0.09)))
    label(29,scaleY+58,90,22,15,true).stringValue = "内屏缩放"
    gestureViews.scaleStatus = label(120,scaleY+58,284,22,12,false)
    gestureViews.scaleStatus.textColor = rgba(0.74,0.88,1,1)
    gestureViews.scaleStatus.alignment = 1
    core.scales.forEach(function(item,index) {
        var x = 29 + index*126
        var box = roundedBox($.NSMakeRect(x,scaleY+10,118,40),12,rgba(0.8,0.9,1,0.115))
        parent.addSubview(box)
        var button = $.NSButton.buttonWithTitleTargetAction(item.title,gestureController,"scale:")
        button.frame = $.NSMakeRect(x,scaleY+10,118,40)
        button.tag = index
        button.bordered = false
        button.contentTintColor = $.NSColor.whiteColor
        button.font = $.NSFont.systemFontOfSize(14)
        button.setAccessibilityLabel(item.title)
        parent.addSubview(button)
        scaleTiles.push({button:button,box:box})
    })
    var mapBottom = 54
    var mapTop = scaleY - 8
    var mapHeight = mapTop - mapBottom
    var rowHeight = Math.floor((mapHeight - 36)/core.items.length)
    var headerY = mapTop - 26
    parent.addSubview(roundedBox($.NSMakeRect(16,mapBottom,398,mapHeight),14,rgba(0.65,0.8,1,0.09)))
    label(29,headerY,116,22,15,true).stringValue = "底部手势条"
    gestureViews.status = label(148,headerY,254,22,12,false)
    gestureViews.status.textColor = rgba(0.74,0.88,1,1)
    gestureViews.status.alignment = 1
    var rowTop = mapTop - 30
    var popupHeight = Math.min(34, rowHeight - 2)
    core.items.forEach(function(row,index) {
        var slotTop = rowTop - index*rowHeight
        var y = slotTop - rowHeight + Math.round((rowHeight-popupHeight)/2)
        if (index) parent.addSubview(roundedBox($.NSMakeRect(30,slotTop+2,370,1),0,rgba(1,1,1,0.09)))
        label(32,y+Math.round((popupHeight-20)/2),176,20,14,false).stringValue = row[1]
        var popup = $.NSPopUpButton.alloc.initWithFramePullsDown($.NSMakeRect(214,y,188,popupHeight),false)
        popup.controlSize = popupHeight < 28 ? 1 : 3
        popup.font = $.NSFont.systemFontOfSize(14)
        core.actions.forEach(function(choice){ popup.addItemWithTitle(choice[1]) })
        popup.tag = index
        popup.target = gestureController
        popup.action = "mapping:"
        popup.setAccessibilityLabel(row[1])
        parent.addSubview(popup)
        gestureViews[row[0]] = popup
    })
    var restore = $.NSButton.buttonWithTitleTargetAction("恢复默认映射",gestureController,"restore:")
    restore.frame = $.NSMakeRect(270,10,144,36)
    restore.controlSize = 3
    parent.addSubview(restore)
    var center = $.NSNotificationCenter.defaultCenter
    center.addObserverSelectorNameObject(gestureController,"close:",$.NSWindowWillCloseNotification,win)
    center.addObserverSelectorNameObject(gestureController,"active:",$.NSWindowDidBecomeKeyNotification,win)
    center.addObserverSelectorNameObject(gestureController,"screen:",$.NSApplicationDidChangeScreenParametersNotification,$())
    $.NSDistributedNotificationCenter.defaultCenter.addObserverSelectorNameObject(
        gestureController,"scaleAck:",$("local.y700guide.scale.ack"),$("Y700Tablet"))
    gestureSync()
    updateScale()
    placeWindow()
    win.makeKeyAndOrderFront(null)
    app.activateIgnoringOtherApps(true)
}
function placeWindow() {
    if (!win) return
    win.center
    var frame = win.frame
    var screen = win.screen
    if (!screen || screen.isNil()) screen = $.NSScreen.mainScreen
    if (!screen || screen.isNil()) return
    var area = screen.visibleFrame
    var x = Math.max(area.origin.x,Math.min(frame.origin.x,area.origin.x+area.size.width-frame.size.width))
    var y = Math.max(area.origin.y,Math.min(frame.origin.y,area.origin.y+area.size.height-frame.size.height))
    if (x !== frame.origin.x || y !== frame.origin.y) win.setFrameOrigin($.NSMakePoint(x,y))
}
function reopen(){ if (win) { placeWindow(); win.makeKeyAndOrderFront(null) } }
