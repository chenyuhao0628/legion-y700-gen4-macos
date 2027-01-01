// SPDX-License-Identifier: BSD-2-Clause-Patent
// macOS JXA. The only pointer events received belong to our own strip.
ObjC.import("AppKit")
ObjC.import("CoreGraphics")
var gestureActions = ["desktop","home","shelf","switcher","previous","next","keyboard","pinyin","dismiss","stage","none"]
var gestureDefaults = {
    items: {up:"desktop",hold:"shelf",switcher:"switcher",down:"dismiss",left:"next",right:"previous",tap:"shelf",doubleTap:"keyboard",longPress:"stage"}
}
var gestureText = undefined, gestureState = null
function preferencesFile() {
    return home + "/Library/Application Support/EldenDesktopExtras/preferences.json"
}
function preferencesText() {
    try {
        var file = $.NSString.stringWithContentsOfFileEncodingError(preferencesFile(), $.NSUTF8StringEncoding, $())
        if (!file) return null
        if (file.isNil && file.isNil()) return null
        var text = ObjC.unwrap(file)
        return typeof text === "string" ? text : null
    } catch (error) {
        return null
    }
}
function defaultGestureState() {
    var state = {autoMaximize:true, enabled:true, libraryTouch:true, items:{}}
    Object.keys(gestureDefaults.items).forEach(function(key){ state.items[key] = gestureDefaults.items[key] })
    return state
}
function parseGestureState(text) {
    var state = defaultGestureState()
    if (typeof text !== "string" || !text.trim()) return state
    var document = null
    try { document = JSON.parse(text) } catch (error) { return state }
    if (!document || typeof document !== "object" || Array.isArray(document)) return state
    if (document.autoMaximize === false) state.autoMaximize = false
    if (document.libraryTouch === false) state.libraryTouch = false
    var gesture = document.gesture
    if (!gesture || typeof gesture !== "object" || Array.isArray(gesture)) return state
    if (gesture.enabled === false) state.enabled = false
    var items = gesture.items
    if (items && typeof items === "object" && !Array.isArray(items)) {
        Object.keys(gestureDefaults.items).forEach(function(key){
            var action = items[key]
            if (action === null || action === false) state.items[key] = "none"
            else if (typeof action === "string" && gestureActions.indexOf(action) >= 0) state.items[key] = action
        })
    }
    return state
}
function gesturePrefs() {
    var text = preferencesText()
    if (!gestureState || text !== gestureText) {
        gestureText = text
        gestureState = parseGestureState(text)
    }
    return gestureState
}
function gestureOn() {
    return gesturePrefs().enabled
}
function itemAction(state, key) {
    if (!state || !state.enabled) return ""
    var action = state.items[key]
    return typeof action === "string" && action !== "none" && gestureActions.indexOf(action) >= 0 ? action : ""
}

var gestureWatch, surfaceEnabled
function checkGestureSettings() {
    if (sleeping || start || pendingTap) return
    var prefs = gesturePrefs()
    if (surfaceEnabled !== prefs.enabled) layout()
    if (!prefs.libraryTouch && library.visible()) library.close()
}
function mappedAction(action) {
    if (action === "keyboard") return showKeys()
    if (action) return navigation.perform(action)
}

var keyboardID = "org.elden.EldenCenter"
var panel, strip, start
var keyboardRetries = [3, 8, 15]
var workspace = $.NSWorkspace.sharedWorkspace
var files = $.NSFileManager.defaultManager
var home = ObjC.unwrap($.NSHomeDirectory())
var root = home + "/Library/Application Support/EldenDesktopExtras/"
var desktopRole = typeof eldenRole === "undefined" ? "" : eldenRole
function openDesktopPlugin(role) {
    var id = "io.github.chenyuhao0628.elden-desktop-" + role
    var runtime = home + "/Library/Application Support/Elden/plugin_runtime.json"
    try {
        var state = JSON.parse(ObjC.unwrap($.NSString.stringWithContentsOfFileEncodingError(runtime,4,$())))
        if (state.plugins[id] && state.plugins[id].state === "running") {
            $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately(
                $("org.elden.PluginSupervisor.openPanel"), $(id), $.NSDictionary.dictionary, true)
            return true
        }
    } catch (error) {}
    return false
}

function locked() {
    try {
        var s = ObjC.deepUnwrap(ObjC.castRefToObject($.CGSessionCopyCurrentDictionary()))
        if (!s) return true
        var active = s.kCGSSessionOnConsoleKey
        if (active === undefined) active = s.kCGSessionOnConsoleKey
        var loggedIn = s.kCGSessionLoginDoneKey
        if (loggedIn === undefined) loggedIn = s.kCGSSessionLoginDoneKey
        return !active || !loggedIn || !!s.CGSSessionScreenIsLocked
    } catch (error) { return true }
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
    var tint = roundedBox(view.bounds,radius,rgba(0.065,0.07,0.095,0.28))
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

var backplates = []
function glassStyle(control, selected) {
    var bg = selected ? rgba(0.10,0.47,0.98,0.80) : rgba(0.8,0.9,1,0.115)
    backplates.forEach(function(pair) {
        if (pair.button === control) pair.box.fillColor = bg
    })
    control.contentTintColor = selected ? $.NSColor.whiteColor : rgba(0.73,0.88,1,1)
}

// Keep the entire button tappable. The icon and caption are siblings below it.
var buttonGroups = []
function setGroup(button,title,image) {
    var group = buttonGroups.filter(function(g){return g.button===button})[0]
    if (!group) return
    var frame=button.frame
    var size=group.recent ? 26 : 18
    var hasImage=!!image && !image.isNil()
    var reserve=hasImage ? size+7 : 0
    var label=group.label
    label.stringValue=title
    label.sizeToFit
    var width=Math.min(Math.ceil(label.frame.size.width)+1,frame.size.width-16-reserve)
    var x=Math.round(frame.origin.x+(frame.size.width-width-reserve)/2)
    var cy=frame.origin.y+frame.size.height/2
    group.icon.hidden=!hasImage
    if (hasImage) {
        group.icon.image=image
        group.icon.frame=$.NSMakeRect(x,cy-size/2,size,size)
    }
    var height=Math.ceil(label.frame.size.height)
    label.frame=$.NSMakeRect(x+reserve,Math.round(cy-height/2),width,height)
    button.setAccessibilityLabel(title)
    button.toolTip=title
}
function symbol(name) {
    return $.NSImage.imageWithSystemSymbolNameAccessibilityDescription(name,"")
}
function glassButton(parent,target,title,selector,x,y,w,h,icon) {
    var b=$.NSButton.buttonWithTitleTargetAction(title,target,selector)
    b.bordered=false
    b.frame=$.NSMakeRect(x,y,w,h)
    b.font=$.NSFont.systemFontOfSize(14)
    b.cell.lineBreakMode=4
    b.wantsLayer=true
    b.layer.cornerRadius=12
    var plate=roundedBox(b.frame,12,rgba(0.8,0.9,1,0.115))
    backplates.push({button:b,box:plate})
    parent.addSubview(plate)
    var recent=selector==="recent:"
    if ((icon && title) || recent) {
        var image=$.NSImageView.alloc.initWithFrame($.NSMakeRect(x,y,18,18))
        image.imageScaling=3
        if (!recent) image.contentTintColor=rgba(0.76,0.88,1,1)
        var label=$.NSTextField.labelWithString(title)
        label.font=$.NSFont.systemFontOfSize(recent ? 13 : 14)
        label.textColor=$.NSColor.whiteColor
        label.lineBreakMode=4
        label.cell.usesSingleLineMode=true
        label.alignment=1
        parent.addSubview(image)
        parent.addSubview(label)
        buttonGroups.push({button:b,icon:image,label:label,recent:recent})
        b.transparent=true
        setGroup(b,title,icon ? symbol(icon) : null)
    } else if (icon) {
        b.image=symbol(icon)
        b.imagePosition=1
    }
    parent.addSubview(b)
    glassStyle(b,false)
    return b
}

var handle, fadeTimer, rotationButton, statusItem, rotateMenuItem
var rotationDomain = "org.erhai.sm8750-rotated"

function reveal() {
    if (!handle || sleeping) return
    if (fadeTimer) fadeTimer.invalidate
    fadeTimer = null
    handle.animator.alphaValue = 1
    if (!start && !locked() && !stage.isOpen()) fadeTimer = timer(2.5,"fade:")
}

function fade() {
    fadeTimer = null
    if (!start && !sleeping && !locked() && !stage.isOpen()) handle.animator.alphaValue = 0
}

function buildHandle() {
    // Keep the non-activating window hit-testable. Only animate its decorative subview.
    panel.hasShadow = false
    panel.backgroundColor = $.NSColor.clearColor
    panel.backgroundColor = rgba(0,0,0,0.02)
    handle = $.NSVisualEffectView.alloc.initWithFrame($.NSMakeRect(93,6,134,6))
    handle.material = 13
    handle.state = 1
    handle.blendingMode = 0
    handle.wantsLayer = true
    handle.layer.cornerRadius = 3
    handle.layer.masksToBounds = true
    handle.addSubview(roundedBox(handle.bounds,3,rgba(0.93,0.97,1,0.61)))
    panel.contentView.addSubview(handle)
    panel.contentView.addSubview(strip)
}

function rotationLocked() {
    var prefs = $.NSUserDefaults.standardUserDefaults.persistentDomainForName(rotationDomain)
    return !!(prefs && !prefs.isNil() && ObjC.unwrap(prefs.objectForKey("Locked")))
}

function showRotation() {
    var on = rotationLocked()
    if (rotateMenuItem) {
        rotateMenuItem.title = on ? "旋转锁定 · 已锁定" : "旋转锁定 · 自动旋转"
        rotateMenuItem.state = on ? 1 : 0
        statusItem.button.image = $.NSImage.imageWithSystemSymbolNameAccessibilityDescription(
            on ? "lock.rotation" : "rectangle.landscape.rotate","Y700 旋转锁定")
        if (statusItem.button.image.isNil()) statusItem.button.title = "旋转"
    }
    if (rotationButton) {
        setGroup(rotationButton,on ? "已锁定" : "自动旋转",symbol(on ? "lock.rotation" : "rectangle.landscape.rotate"))
        glassStyle(rotationButton,on)
    }
    return on
}

function toggleRotation() {
    if (sleeping || locked()) return false
    var next = !rotationLocked()
    try {
        var app = Application.currentApplication()
        app.includeStandardAdditions = true
        app.doShellScript("/usr/bin/defaults write org.erhai.sm8750-rotated Locked -bool " +
            (next ? "true" : "false"))
        app.doShellScript("/usr/bin/notifyutil -p org.erhai.sm8750-rotated.prefs")
        if (showRotation() !== next) throw Error("无法确认旋转状态")
        return true
    } catch (e) {
        showRotation()
        rotateMenuItem.title = "旋转锁定 · 请重试"
        if (rotationButton) setGroup(rotationButton,"请重试",symbol("lock.rotation"))
    }
}

var refreshMenuItem, refreshTile
var refreshPath = "/Users/Shared/elden-refresh.json"

function refreshConfig() {
    var file = $.NSString.stringWithContentsOfFileEncodingError(refreshPath,4,$())
    if (file.isNil()) throw Error("无法读取刷新配置")
    var text = ObjC.unwrap(file)
    var mode = JSON.parse(text).mode
    if (["auto","60","90","120","144","165"].indexOf(mode)<0) throw Error("未知刷新档位")
    return {text:text,mode:mode}
}

function showRefresh(failed) {
    var mode
    try { mode = refreshConfig().mode } catch (_) {}
    var on = mode === "auto"
    var status = on ? "已开启" : "固定 "+mode+" Hz"
    if (!mode) status = "不可用"
    if (failed) status = "请重试"
    var title = "自适应高刷 · "+status
    if (refreshMenuItem) {
        refreshMenuItem.title = title
        refreshMenuItem.state = on ? 1 : 0
    }
    if (refreshTile) {
        setGroup(refreshTile,title,symbol("speedometer"))
        glassStyle(refreshTile,on)
    }
}

function nextRefreshConfig(current) {
    var next = current.mode === "auto" ? "165" : "auto"
    var config = JSON.parse(current.text)
    config.mode = next
    var text = current.text.replace(/"mode"\s*:\s*"[^"]*"/,function(field){
        var compact = '"mode":"'+next+'"'
        var padding = Math.max(0,field.length-compact.length)
        return '"mode":'+" ".repeat(padding)+'"'+next+'"'
    })
    if (JSON.stringify(JSON.parse(text)) !== JSON.stringify(config)) throw Error("配置冲突")
    return text
}

function toggleRefresh() {
    if (sleeping || locked()) return
    try {
        var current = refreshConfig()
        var next = nextRefreshConfig(current)
        // The daemon owns this file. Keep its inode and permissions, and avoid truncating it.
        var handle = $.NSFileHandle.fileHandleForUpdatingAtPath(refreshPath)
        if (handle.isNil()) throw Error("无法写入刷新配置")
        try {
            var original = $(current.text).dataUsingEncoding(4)
            if (!handle.readDataToEndOfFile.isEqualToData(original)) throw Error("配置已更改")
            handle.seekToFileOffset(0)
            handle.writeData($(next).dataUsingEncoding(4))
            if (refreshConfig().text !== next) throw Error("刷新配置校验失败")
        } finally {
            handle.closeFile
        }
        showRefresh()
    } catch (_) {
        showRefresh(true)
    }
}

function buildMenu() {
    statusItem = $.NSStatusBar.systemStatusBar.statusItemWithLength(-1)
    var menu = $.NSMenu.alloc.initWithTitle("Y700")
    function item(title,action,symbol) {
        var entry = $.NSMenuItem.alloc.initWithTitleActionKeyEquivalent(title,action,"")
        entry.target = strip
        entry.image = $.NSImage.imageWithSystemSymbolNameAccessibilityDescription(symbol,title)
        menu.addItem(entry)
        return entry
    }
    rotateMenuItem = item("旋转锁定","rotate:","lock.rotation")
    refreshMenuItem = item("自适应高刷","toggleRefresh:","speedometer")
    showRefresh()
    menu.addItem($.NSMenuItem.separatorItem)
    item("显示桌面","goDesktop:","macwindow")
    item("应用库","library:","square.grid.2x2")
    item("窗口控制","corners:","macwindow")
    if (!desktopRole) item("自动全屏","fullMode:","arrow.up.left.and.arrow.down.right").state=1
    item("文字光标唤起键盘","inputMode:","keyboard").state=1
    item("手势与窗口","controls:","rectangle.split.2x1")
    item("手势设置…","gestureSettings:","hand.draw")
    item("显示设置…","colors:","circle.lefthalf.filled")
    item("悬浮键盘","keys:","keyboard")
    item("中文全拼","pinyin:","character.bubble")
    item("键盘辅助功能…","permissions:","accessibility")
    statusItem.menu = menu
    $.NSNotificationCenter.defaultCenter.addObserverSelectorNameObject(strip,"refreshRotation:",
        $.NSMenuDidBeginTrackingNotification,menu)
    showRotation()
}

function openColors() {
    if (sleeping || locked()) return
    if (desktopRole) {
        if (!openDesktopPlugin("color") && !openDesktopPlugin("display"))
            workspace.openURL($.NSURL.URLWithString("x-apple.systempreferences:com.apple.Displays-Settings.extension"))
        return
    }
    var path = home + "/Library/Application Support/EldenDesktopExtras/Y700 色彩面板.app"
    if (files.fileExistsAtPath(path)) openPath(path)
}
// This panel never observes keystrokes. Composition comes from its own buttons.
var pinyin = (function(){
    var win, line, choices = [], target = 0, dictionary
    var raw = "", text = "", page = 0, matches = []
    var stride = 5

    function loadDictionary() {
        var path = "/Applications/EldenCenter.app/Contents/Resources/Pinyin.txt"
        var data = $.NSString.stringWithContentsOfFileEncodingError(path,4,$())
        if (!data || data.isNil()) return false
        var ranked = Object.create(null)
        ObjC.unwrap(data).split("\n").forEach(function(row){
            var parts = row.split(" ")
            if (!/^[a-z]+$/.test(parts[0]) || !parts[1]) return
            var key = parts[0]
            if (!ranked[key]) ranked[key] = []
            ranked[key].push({word:parts[1], frequency:Number(parts[2]) || 0})
        })
        if (!ranked.nihao) return false
        Object.keys(ranked).forEach(function(code){
            var entries = ranked[code]
            if (entries.length > 1) entries.sort(function(a,b){ return b.frequency-a.frequency })
            ranked[code] = entries.map(function(entry){ return entry.word })
        })
        dictionary = ranked
        return true
    }

    function lookup(code,dict) {
        var seen = Object.create(null), result = []
        // Keep exact matches first. Only join complete words that cover the whole input.
        if (code && !dict[code]) {
            var suffix = []
            suffix[code.length] = ""
            for (var start=code.length-1; start>=0; start--) {
                for (var end=code.length; end>start; end--) {
                    if (suffix[end] === undefined) continue
                    var words = dict[code.slice(start,end)]
                    if (words && /^[\u3400-\u4dbf\u4e00-\u9fff]{2,}$/.test(words[0])) {
                        suffix[start] = words[0]+suffix[end]
                        break
                    }
                }
            }
            if (suffix[0]) {
                seen[suffix[0]] = true
                result.push({word:suffix[0],used:code.length})
            }
        }
        for (var n=code.length; n>0; n--) {
            var list = dict[code.slice(0,n)] || []
            for (var j=0; j<list.length; j++) {
                var word = list[j]
                if (seen[word]) continue
                seen[word] = true
                result.push({word:word,used:n})
            }
        }
        return result
    }

    function paint(note) {
        matches = lookup(raw,dictionary)
        if (page*stride >= matches.length) page = 0
        choices.forEach(function(b,i){
            var m = matches[page*stride+i]
            b.title = m ? m.word : "—"
            b.enabled = !!m
            b.toolTip = m ? m.word : ""
        })
        line.stringValue = note || (text+ "  "+raw).trim() || "中文全拼   ·   选词后点「上屏」"
    }

    function choose(index) {
        var m = matches[page*stride+index]
        if (!m) return
        text += m.word
        raw = raw.slice(m.used)
        page = 0
    }

    function commit() {
        var front = workspace.frontmostApplication
        if (Number(front.processIdentifier) !== target || locked()) return false
        try {
            var proc = Application("System Events").applicationProcesses.whose({unixId:target})()[0]
            var editor = proc.attributes.byName("AXFocusedUIElement").value()
            if (!editor) return false
            var role = editor.role()
            if (["AXTextField","AXTextArea","AXComboBox"].indexOf(role)<0) return false
            var subrole = editor.subrole()
            if (subrole === "AXSecureTextField" || (role !== "AXTextArea" && !subrole)) return false
            var selected = editor.attributes.byName("AXSelectedText")
            if (!selected.settable() || locked() ||
                Number(workspace.frontmostApplication.processIdentifier) !== target) return false
            selected.value = text
            return true
        } catch (error) { return false }
    }

    function key(b) {
        if (!win || !win.isVisible || sleeping || locked()) return close()
        var tag = Number(b.tag), note = ""
        if (tag >= 100) {
            if (raw.length < 40) raw += String.fromCharCode(97+tag-100)
            else note = "请先选词，再继续输入"
            page = 0
        } else if (tag < stride) choose(tag)
        else if (tag === 5) page = page ? page-1 : Math.max(0,Math.ceil(matches.length/stride)-1)
        else if (tag === 6) page++
        else if (tag === 7) {
            if (raw) raw = raw.slice(0,-1)
            else text = Array.from(text).slice(0,-1).join("")
            page = 0
        } else if (tag === 8) return dismiss()
        else if (tag === 9) {
            if (raw && matches.length) choose(0)
            else if (raw) note = "请检查拼音"
            else text += " "
        } else if (tag === 10 || tag === 11) {
            if (raw) note = "请先选词，或点「原文」保留字母"
            else if (text && tag === 10) {
                var pb = $.NSPasteboard.generalPasteboard
                pb.clearContents
                if (pb.setStringForType(text,$.NSPasteboardTypeString)) {
                    text = ""
                    note = "已复制，请粘贴到输入框"
                } else note = "复制失败，请重试"
            } else if (text) {
                if (commit()) text = ""
                else note = "当前输入框无法直写，请点「复制」再粘贴"
            }
        } else if (tag === 12) { text += raw; raw = "" }
        else if (tag === 13 || tag === 14) {
            var first = matches[page*stride]
            if (raw && (!first || first.used !== raw.length)) {
                note = "请选完词再加标点"
            } else {
                if (raw) choose(0)
                text += tag === 13 ? "，" : "。"
            }
        }
        paint(note)
    }

    function create() {
        var box = $.NSMakeRect(0,0,640,332)
        win = $.NSPanel.alloc.initWithContentRectStyleMaskBackingDefer(box,128,2,false)
        win.level = $.CGWindowLevelForKey($.kCGAssistiveTechHighWindowLevelKey)+1
        win.hidesOnDeactivate = false
        win.collectionBehavior = 1 | 64 | 256
        win.movableByWindowBackground = true
        glassWindow(win,22)
        var view = win.contentView
        line = $.NSTextField.labelWithString("")
        line.frame = $.NSMakeRect(20,294,450,26)
        line.font = $.NSFont.systemFontOfSize(16)
        line.lineBreakMode = 3
        view.addSubview(line)
        function pad(title,x,y,w,id) {
            var b = glassButton(view,strip,title,"pinyinKey:",x,y,w,40)
            b.tag = id
            b.font = $.NSFont.systemFontOfSize(16)
            return b
        }
        glassButton(view,strip,"桌面","goDesktop:",478,286,70,40)
        pad("收起",556,286,70,8)
        pad("‹",14,238,42,5)
        for (var i=0; i<stride; i++) choices.push(pad("",62+i*104,238,98,i))
        pad("›",584,238,42,6)
        ;["qwertyuiop","asdfghjkl","zxcvbnm"].forEach(function(row,r){
            row.split("").forEach(function(ch,c){
                pad(ch,14+31*r+62*c,174-r*48,54,100+ch.charCodeAt(0)-97)
            })
        })
        pad("⌫",512,78,84,7)
        pad("原文",14,18,76,12)
        pad("，",98,18,54,13)
        pad("。",160,18,54,14)
        pad("空格 / 选词",222,18,176,9)
        pad("复制",406,18,98,10)
        glassStyle(pad("上屏",512,18,114,11),true)
    }
    function close() {
        text = raw = ""
        page = target = 0
        if (win) { win.orderOut($()); paint("") }
    }
    function dismiss() {
        if (!win || !win.isVisible) return false
        win.orderOut($())
        return true
    }
    function position() {
        var screen = $.NSScreen.screens.firstObject.visibleFrame
        var x = screen.origin.x + (screen.size.width-640)/2
        win.setFrameOrigin($.NSMakePoint(x,screen.origin.y+32))
    }
    function reposition() {
        checkFront()
        if (win && win.isVisible) position()
    }
    function toggle() {
        if (sleeping || locked()) return close()
        if (dismiss()) return
        navigation.closeShelf()
        checkFront()
        if (!dictionary && !loadDictionary()) return
        if (!win) create()
        if (stage.isOpen()) stage.toggle()
        position()
        var apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(keyboardID)
        if (Number(apps.count)===1 && panelVisible(apps.firstObject.processIdentifier)) stage.keyboard()
        target = Number(workspace.frontmostApplication.processIdentifier)
        paint("")
        win.orderFrontRegardless
    }
    function checkFront() {
        if (target && (locked() || Number(workspace.frontmostApplication.processIdentifier)!==target)) close()
    }
    return {toggle:toggle,key:key,close:close,checkFront:checkFront,
        reposition:reposition,dismiss:dismiss,visible:function(){return !!win && win.isVisible}}
})()

ObjC.import("ApplicationServices")
ObjC.import("CoreFoundation")
// Check the pointer shape once after a click. No text or keys are read.
var inputAssist=(function(){
    var enabled=true, lastRelease=-1, next, pending=0
    function textCursor(){
        var cursor=$.NSCursor.currentSystemCursor
        if (!cursor || cursor.isNil()) return false
        return [$.NSCursor.IBeamCursor,$.NSCursor.IBeamCursorForVerticalLayout].some(function(sample){
            if (!sample || sample.isNil()) return false
            if (Math.abs(cursor.hotSpot.x-sample.hotSpot.x)>1 ||
                Math.abs(cursor.hotSpot.y-sample.hotSpot.y)>1) return false
            return cursor.image.TIFFRepresentation.isEqualToData(sample.image.TIFFRepresentation)
        })
    }
    function check(){
        next=null
        if(!enabled || sleeping) return
        var age=Number($.CGEventSourceSecondsSinceLastEventType(0,2))
        var release=Date.now()-age*1000
        if(age<0.36 && release>lastRelease+35){
            lastRelease=release
            pending=release
        }
        if(pending && Date.now()-pending>140 && Date.now()-pending<560){
            pending=0
            var app=workspace.frontmostApplication
            if (app && Number(app.activationPolicy)===0 &&
                ObjC.unwrap(app.bundleIdentifier)!==keyboardID && !start && !pendingTap &&
                !stage.isOpen() && !library.visible() && !pinyin.visible() &&
                !Number($.NSEvent.pressedMouseButtons) && !locked() && textCursor()) keyboard(true)
        }
        next=timer(0.22,"checkInput:")
    }
    function stop(){
        if(next) next.invalidate
        next=null
        pending=0
    }
    function begin(){
        if(next || !enabled || sleeping) return
        lastRelease=Date.now()
        next=timer(0.22,"checkInput:")
    }
    function toggle(sender){
        enabled=!enabled
        sender.state=enabled ? 1 : 0
        if(enabled) begin()
        else stop()
    }
    return {check:check,begin:begin,stop:stop,toggle:toggle}
})()

var desktopReady = false
try {
    ObjC.bindFunction("CoreDockSendNotification",["void",["id","void *"]])
    desktopReady = typeof $.CoreDockSendNotification === "function"
} catch (e) {}

// Use the same Dock on the desktop and inside an app. Temporary reveals expire.
var dock = (function(){
    var ready=false, until=0, pending, expiry, lastPid=-1, finderCheck
    try {
        ObjC.bindFunction("CoreDockGetAutoHideEnabled",["bool",[]])
        ObjC.bindFunction("CoreDockSetAutoHideEnabled",["void",["bool"]])
        ready=true
    } catch(e) {}
    function onDesktop(app) {
        if (!app || ObjC.unwrap(app.bundleIdentifier)!=="com.apple.finder") return false
        var rows=ObjC.castRefToObject($.CGWindowListCopyWindowInfo(17,0))
        for(var i=0;i<Number(rows.count);i++) {
            var row=rows.objectAtIndex(i)
            if (Number(ObjC.unwrap(row.objectForKey($("kCGWindowOwnerPID"))))!==Number(app.processIdentifier)) continue
            var win=ObjC.deepUnwrap(row)
            if (win.kCGWindowLayer===0 && win.kCGWindowAlpha>0 && win.kCGWindowBounds.Width>=160) return false
        }
        return true
    }
    function sync() {
        pending=null
        if (finderCheck) finderCheck.invalidate
        finderCheck=null
        if (!ready || sleeping || locked() || Number($.NSScreen.screens.count)!==1) return
        var app=workspace.frontmostApplication
        if (!app || Number(app.activationPolicy)!==0 || ObjC.unwrap(app.bundleIdentifier)===keyboardID) return
        var isFinder=ObjC.unwrap(app.bundleIdentifier)==="com.apple.finder"
        if (isFinder) finderCheck=timer(1.2,"dockSync:")
        var hidden=Date.now()>=until && !onDesktop(app)
        if ($.CoreDockGetAutoHideEnabled()!==hidden) $.CoreDockSetAutoHideEnabled(hidden)
    }
    function schedule(){
        if (pending) pending.invalidate
        if (finderCheck) finderCheck.invalidate
        finderCheck=null
        if(!sleeping && strip) pending=timer(0.22,"dockSync:")
    }
    function cancel(){
        if (expiry) expiry.invalidate
        expiry=null
        if (until) { until=0; schedule() }
    }
    function front(app){
        if(!app || Number(app.activationPolicy)!==0 || ObjC.unwrap(app.bundleIdentifier)===keyboardID) return
        var id=Number(app.processIdentifier)
        if (lastPid!==id) cancel()
        lastPid=id
        schedule()
    }
    function revealDock(){
        if (!ready || !panel || sleeping || locked()) return false
        if (until>Date.now()) {cancel();return true}
        if (onDesktop(workspace.frontmostApplication)) {library.open();return true}
        until=Date.now()+5400
        if(expiry) expiry.invalidate
        expiry=timer(5.4,"dockExpire:")
        schedule()
        return true
    }
    return {sync:sync,front:front,cancel:cancel,reveal:revealDock}
})()

function tabletScreen(){
    // The standalone library has no gesture strip panel.
    var screen = panel && panel.screen
    return screen && (!screen.isNil || !screen.isNil()) ? screen : $.NSScreen.screens.firstObject
}
function switchHeight(){
    return Math.round(tabletScreen().frame.size.height/3)
}
function reversing(origin,dy) {
    return origin.peak>=26 && origin.peak-dy>=Math.max(22,origin.peak*0.3)
}
function axRead(el,key) {
    if (!el) return null
    var out=Ref()
    if ($.AXUIElementCopyAttributeValue(el,$(key),out)!==0) return null
    return ObjC.castRefToObject(out[0])
}
function axApp(pid) {
    var app=$.AXUIElementCreateApplication(pid)
    $.AXUIElementSetMessagingTimeout(app,0.18)
    return app
}
function nativeCenter() {
    var list=$.NSRunningApplication.runningApplicationsWithBundleIdentifier("com.apple.controlcenter")
    if(Number(list.count)!==1) return false
    try {
        var app=axApp(Number(list.firstObject.processIdentifier))
        var items=axRead(axRead(app,"AXExtrasMenuBar"),"AXChildren")
        for (var i=0;items && i<Number(items.count);i++) {
            var item=items.objectAtIndex(i)
            var name=ObjC.unwrap(axRead(item,"AXIdentifier") || $(""))
            var label=ObjC.unwrap(axRead(item,"AXDescription") || $(""))
            if (/^(com\.apple\.menuextra\.controlcenter|ControlCenter)$/i.test(name) ||
                /^(控制中心|Control Center)$/.test(label))
                return $.AXUIElementPerformAction(item,$("AXPress"))===0
        }
    } catch(e) {}
    return false
}
var windowTools=(function(){
    var pending,pid=0,tries=0,handled={},enabled=true,manualTarget
    var skipped=["com.apple.finder","com.apple.systempreferences","com.apple.loginwindow",
        "com.apple.dock","com.apple.MissionControl","com.apple.ScreenSaver.Engine",keyboardID,
        "org.elden.EldenCenter","com.apple.ScriptEditor2","com.apple.Terminal"]
    function front(pid) {
        var app=workspace.frontmostApplication
        return !sleeping && !locked() && app && Number(app.processIdentifier)===pid
    }
    function standard(pid) {
        var win=axRead(axApp(pid),"AXFocusedWindow")
        if (!win || ObjC.unwrap(axRead(win,"AXSubrole") || $(""))!=="AXStandardWindow" ||
            ObjC.unwrap(axRead(win,"AXMinimized") || $(false)) || ObjC.unwrap(axRead(win,"AXModal") || $(false))) return null
        return win
    }
    function full(win,on){
        var writable=Ref()
        if($.AXUIElementIsAttributeSettable(win,$("AXFullScreen"),writable)!==0 || !writable[0]) return false
        return $.AXUIElementSetAttributeValue(win,$("AXFullScreen"),$(on))===0
    }
    function attempt(){
        pending=null
        if(!enabled || !front(pid) || stage.isOpen() || stage.busy() || library.visible() ||
            Number($.NSScreen.screens.count)!==1 || handled[pid]) return
        if(Number($.NSRunningApplication.runningApplicationsWithBundleIdentifier("local.y700guide.fullscreen").count)) return
        var mode=$.NSUserDefaults.standardUserDefaults.persistentDomainForName("com.apple.WindowManager")
        if(mode && !mode.isNil() && ObjC.unwrap(mode.objectForKey("GloballyEnabled"))) return
        try{
            var win=standard(pid)
            if(!win) {
                if (++tries<4) pending=timer(0.9,"autoFull:")
                return
            }
            var state=axRead(win,"AXFullScreen")
            if(!state || !!ObjC.unwrap(state)) {handled[pid]=true;return}
            var list=ObjC.castRefToObject($.CGWindowListCopyWindowInfo(17,0))
            for(var i=0;i<Number(list.count);i++) {
                var row=list.objectAtIndex(i)
                if(Number(ObjC.unwrap(row.objectForKey($("kCGWindowOwnerPID"))))!==pid) continue
                var info=ObjC.deepUnwrap(row)
                if(info.kCGWindowLayer!==0 || info.kCGWindowAlpha===0) continue
                if(info.kCGWindowBounds.Width<480 || info.kCGWindowBounds.Height<340) return
                if(front(pid) && full(win,true)) handled[pid]=true
                return
            }
        } catch(e) {}
    }
    function activate(app) {
        if (!enabled || !app || Number(app.activationPolicy)!==0) return
        var id=ObjC.unwrap(app.bundleIdentifier)
        if(!id || skipped.indexOf(id)!==-1 || /applet|y700|elden|helper|osascript/i.test(id)) return
        var next=Number(app.processIdentifier)
        if (pid===next && pending) return
        if (pending) pending.invalidate
        pid=next
        tries=0
        if(!handled[pid]) pending=timer(0.85,"autoFull:")
    }
    function capture(){
        var app=workspace.frontmostApplication
        manualTarget=null
        if (!app || sleeping || locked()) return
        var target=Number(app.processIdentifier)
        try {
            var win=standard(target)
            if (win) manualTarget={pid:target,win:win}
        } catch(e) {}
    }
    function perform(kind) {
        var t=manualTarget
        if(!t || !front(t.pid)) return false
        try{
            var win=standard(t.pid)
            if (!win || !$.CFEqual(win,t.win)) return false
            handled[t.pid]=true
            var state=axRead(win,"AXFullScreen")
            if (kind==="full" && state && full(win,!ObjC.unwrap(state))) return true
            if (kind==="min") return $.AXUIElementSetAttributeValue(win,$("AXMinimized"),$(true))===0
            var btn=axRead(win,kind==="close"?"AXCloseButton":"AXZoomButton")
            return !!btn && front(t.pid) && $.AXUIElementPerformAction(btn,$("AXPress"))===0
        } catch(e){return false}
    }
    function toggle(sender){
        enabled=!enabled
        sender.state=enabled ? 1 : 0
        if (enabled) {handled={};activate(workspace.frontmostApplication)}
    }
    return {activate:activate,attempt:attempt,capture:capture,perform:perform,toggle:toggle}
})()

// A touch grid with a fixed app order shared by the two orientations.
function gridMetrics(width,height){
    var wide=width>height
    var columns=Math.min(wide ? 6 : 4,Math.max(3,Math.floor((width-36)/130)))
    var rows=Math.min(wide ? 4 : 6,Math.max(2,Math.floor((height-122)/116)))
    var dx=Math.floor((width-48)/columns)
    var dy=Math.floor((height-122)/rows)
    var side=Math.min(108,dy-28,dx-18)
    return {columns:columns,rows:rows,count:columns*rows,dx:dx,dy:dy,side:side,
        left:Math.round((width-columns*dx)/2),top:height-70}
}
function gridIndex(m,x,y){
    var col=Math.floor((x-m.left)/m.dx), row=Math.floor((m.top-y)/m.dy)
    if (col<0 || col>=m.columns || row<0 || row>=m.rows) return -1
    return row*m.columns+col
}
function gridAction(touch,x,y,time) {
    var dx=x-touch.x,dy=y-touch.y
    if (dx*dx+dy*dy>12*12) touch.moved=true
    if (!touch.mode && !touch.moved && time-touch.time>=0.42 && touch.index>=0) touch.mode="sort"
    if (touch.moved && !touch.mode) touch.mode="pan"
    if (touch.mode==="sort") return "sort"
    if (!touch.moved) return "tap"
    if (Math.abs(dx)>46 && Math.abs(dx)>1.35*Math.abs(dy)) return dx<0 ? "next":"prev"
    if (dy<-68 && Math.abs(dy)>1.6*Math.abs(dx)) return "dismiss"
    return "cancel"
}
function sortGrid(list,from,to){
    if (from<0 || to<0 || from>=list.length || to>=list.length || from===to) return false
    list.splice(to,0,list.splice(from,1)[0])
    return true
}
var library=(function(){
    var win,overlay,items=[],page=0,metrics,cells=[],dots,touch,turnTimer,hold,dragImage
    var orderFile=root+"AppOrder.json",idleTimer
    function visible(){return !!win && win.isVisible}
    function resetTimeout(){
        if(idleTimer) idleTimer.invalidate
        idleTimer=timer(45,"closeLibrary:")
    }
    function stopDrag(){
        if(turnTimer) turnTimer.invalidate
        turnTimer=null
        if(hold) hold.invalidate
        hold=null
        if(dragImage) dragImage.hidden=true
        if(touch && touch.index>=0 && cells[touch.index%metrics.count])
            cells[touch.index%metrics.count].icon.alphaValue=1
        touch=null
    }
    function close(){
        if(win){
            win.ignoresMouseEvents=true
            win.orderOut($())
        }
        if(idleTimer) idleTimer.invalidate
        idleTimer=null
        stopDrag()
        items=[]
    }
    function scan(){
        var paths=[],seen=Object.create(null)
        var favorites=[root+"Y700 色彩面板.app", root+"Y700 手势.app",
            "/System/Applications/App Store.app","/System/Applications/System Settings.app",
            "/Applications/Safari.app","/System/Applications/Photos.app",
            "/System/Applications/Notes.app","/System/Applications/Calendar.app"]
        var names={"Steam":"Steam","Y700 色彩面板":"色彩面板","NeteaseMusic":"网易云音乐",
            "Microsoft Edge":"Edge","Adobe Photoshop 2026":"Photoshop",
            "Blackmagic Proxy Generator":"Proxy Generator","Blackmagic RAW Speed Test":"RAW Speed Test"}
        try{
            var str=$.NSString.stringWithContentsOfFileEncodingError(orderFile,$.NSUTF8StringEncoding,null)
            var saved=JSON.parse(ObjC.unwrap(str))
            if(Array.isArray(saved)) favorites=saved.concat(favorites)
        }catch(e){}
        var dirs=["/Applications",home+"/Applications","/System/Applications","/System/Applications/Utilities"]
        dirs.forEach(function(dir){
            var names=ObjC.deepUnwrap(files.contentsOfDirectoryAtPathError(dir,null)) || []
            names.sort().forEach(function(name){
                if(name[0]===".") return
                var path=dir+"/"+name
                if(/\.app$/i.test(name)) paths.push(path)
                else if(dir==="/Applications" && files.fileExistsAtPath(path+"/"+name+".app")) paths.push(path+"/"+name+".app")
            })
        })
        if (!desktopRole) {
            paths.push(root+"Y700 色彩面板.app")
            paths.push(root+"Y700 手势.app")
        }
        var result=[]
        favorites.concat(paths).forEach(function(path){
            if(!path || seen[path] || paths.indexOf(path)===-1 || !files.fileExistsAtPath(path)) return
            seen[path]=true
            if(/\/(Apps|EldenKeyboard|EldenStatus|Y700Keyboard|Y700 应用库|Steam 兼容模式)\.app$/i.test(path)) return
            var label=ObjC.unwrap(files.displayNameAtPath(path)).replace(/\.app$/i,"")
            result.push({path:path,title:names[label] || label})
        })
        return result
    }
    function count(){return Math.max(1,Math.ceil(items.length/metrics.count))}
    function render(){
        page=Math.max(0,Math.min(page,count()-1))
        cells.forEach(function(cell,i){
            var item=items[page*metrics.count+i]
            cell.icon.hidden=cell.text.hidden=!item
            cell.icon.alphaValue=1
            if (!item) return
            cell.icon.image=appImage(item.path)
            cell.text.stringValue=item.title
        })
        var marks=[]
        for (var n=0;n<count();n++) marks.push(n===page?"●":"○")
        dots.stringValue=marks.join("  ")
    }
    function press(event){
        if (!visible() || sleeping || locked()) return close()
        resetTimeout()
        stopDrag()
        var p=event.locationInWindow,idx=gridIndex(metrics,p.x,p.y)
        if (idx>=0) idx+=page*metrics.count
        touch={x:p.x,y:p.y,index:idx<items.length?idx:-1,time:event.timestamp}
        if(touch.index>=0){
            hold=timer(0.43,"gridHold:")
            $.NSRunLoop.mainRunLoop.addTimerForMode(hold,$.NSEventTrackingRunLoopMode)
        }
    }
    function lift(){
        hold=null
        if (!touch || touch.index<0 || touch.moved || !visible() || sleeping || locked()) return
        touch.mode="sort"
        var cell=cells[touch.index%metrics.count]
        cell.icon.alphaValue=0.26
        dragImage.image=cell.icon.image
        dragImage.frame=cell.icon.frame
        dragImage.hidden=false
    }
    function armTurn(){
        if(turnTimer) turnTimer.invalidate
        turnTimer=null
        if (!touch.edge || page+touch.edge<0 || page+touch.edge>=count()) return
        turnTimer=timer(0.62,"turnPage:")
        $.NSRunLoop.mainRunLoop.addTimerForMode(turnTimer,$.NSEventTrackingRunLoopMode)
    }
    function turn(){
        turnTimer=null
        if(!touch || !touch.edge || touch.mode!=="sort" || sleeping || locked() || !visible()) return
        page+=touch.edge
        render()
        if(Math.floor(touch.index/metrics.count)===page) cells[touch.index%metrics.count].icon.alphaValue=0.26
        armTurn()
    }
    function move(event){
        if (!touch || sleeping || locked()) return
        var p=event.locationInWindow
        var action=gridAction(touch,p.x,p.y,event.timestamp)
        if(action==="sort"){
            if(dragImage.hidden){
                var icon=cells[touch.index%metrics.count].icon
                dragImage.image=icon.image
                icon.alphaValue=0.26
                dragImage.hidden=false
            }
            var side=metrics.side+8
            dragImage.frame=$.NSMakeRect(p.x-side/2,p.y-side/2,side,side)
            var edge=p.x<32 ? -1 : p.x>win.frame.size.width-32 ? 1 : 0
            if(edge!==touch.edge){
                touch.edge=edge
                armTurn()
            }
        }
    }
    function release(event){
        if (!touch || sleeping || locked()) return close()
        resetTimeout()
        var p=event.locationInWindow,t=touch,action=gridAction(t,p.x,p.y,event.timestamp)
        var pos=gridIndex(metrics,p.x,p.y)
        stopDrag()
        if(action==="dismiss") return close()
        if(action==="sort"){
            var destination=pos<0 ? -1 : Math.min(items.length-1,page*metrics.count+pos)
            if(sortGrid(items,t.index,destination)){
                var data=JSON.stringify(items.map(function(app){return app.path}))
                $(data).writeToFileAtomicallyEncodingError(orderFile,true,$.NSUTF8StringEncoding,null)
            }
            return render()
        }
        if(action==="tap"){
            if (p.y<metrics.top-metrics.rows*metrics.dy){
                var delta=p.x-win.frame.size.width/2
                if (Math.abs(delta)>18) page+=delta>0 ? 1:-1
                return render()
            }
            if(t.index<0 || pos<0) return close()
            if(page*metrics.count+pos!==t.index) return
            var selected=items[t.index].path
            close()
            if(selected==="/Applications/Steam.app") return openSteam()
            return openPath(selected)
        }
        if(action==="next") page++
        if(action==="prev") page--
        render()
    }
    ObjC.registerSubclass({name:"Y700LibraryTouch",superclass:"NSView",methods:{
        "acceptsFirstMouse:":{types:["bool",["id"]],implementation:function(){return true}},
        "mouseDown:":method(press),"mouseDragged:":method(move),"mouseUp:":method(release)
    }})
    function create(width,height){
        if (win) win.orderOut($())
        var rect=$.NSMakeRect(0,0,width,height)
        win=$.NSPanel.alloc.initWithContentRectStyleMaskBackingDefer(rect,128,2,false)
        win.collectionBehavior=64|256
        win.level=$.NSFloatingWindowLevel
        win.hidesOnDeactivate=false
        glassWindow(win,30)
        var parent=win.contentView
        function text(title,x,y,w,h,size){
            var label=$.NSTextField.labelWithString(title)
            label.frame=$.NSMakeRect(x,y,w,h)
            label.alignment=1
            label.textColor=$.NSColor.whiteColor
            label.font=$.NSFont.systemFontOfSize(size)
            label.lineBreakMode=4
            label.cell.usesSingleLineMode=true
            parent.addSubview(label)
            return label
        }
        text("应用库",0,height-53,width,32,23)
        dots=text("",36,10,width-72,26,14)
        metrics=gridMetrics(width,height)
        cells=[]
        for(var i=0;i<metrics.count;i++){
            var cx=metrics.left+(i%metrics.columns+0.5)*metrics.dx
            var cy=metrics.top-(Math.floor(i/metrics.columns)+0.5)*metrics.dy
            var side=metrics.side
            var icon=$.NSImageView.alloc.initWithFrame($.NSMakeRect(Math.round(cx-side/2),Math.round(cy-side/2+11),side,side))
            icon.imageScaling=3
            parent.addSubview(icon)
            var label=text("",Math.round(cx-metrics.dx/2+10),Math.round(cy-side/2-12),metrics.dx-20,22,15)
            cells.push({icon:icon,text:label})
        }
        dragImage=$.NSImageView.alloc.initWithFrame($.NSMakeRect(0,0,1,1))
        dragImage.imageScaling=3
        dragImage.hidden=true
        parent.addSubview(dragImage)
        overlay=$.Y700LibraryTouch.alloc.initWithFrame(rect)
        parent.addSubview(overlay)
        var dismiss=$.NSButton.buttonWithTitleTargetAction("×",strip,"closeLibrary:")
        dismiss.frame=$.NSMakeRect(width-78,height-66,68,60)
        dismiss.bordered=false
        dismiss.font=$.NSFont.systemFontOfSize(28)
        dismiss.setAccessibilityLabel("关闭应用库")
        parent.addSubview(dismiss)
    }
    function open(){
        if (sleeping || locked()) return
        var touch = gesturePrefs().libraryTouch
        if (desktopRole === "strip") {
            if (touch && openDesktopPlugin("library")) return
            return openPath("/System/Applications/Apps.app")
        }
        if (desktopRole === "library") touch = true
        if (visible()) {
            close()
            if (touch) return
        }
        if(stage.isOpen()) stage.toggle()
        pinyin.dismiss()
        navigation.closeShelf()
        pull.close()
        if (!touch) return openPath("/System/Applications/Apps.app")
        var frame=tabletScreen().visibleFrame
        var width=Math.floor(frame.size.width-24),height=Math.floor(frame.size.height-44)
        if(width<430 || height<390) return openPath("/System/Applications/Apps.app")
        if(!win || win.frame.size.width!==width || win.frame.size.height!==height) create(width,height)
        items=scan()
        page=0
        render()
        win.setFrameOrigin($.NSMakePoint(frame.origin.x+12,frame.origin.y+32))
        win.ignoresMouseEvents=false
        resetTimeout()
        win.orderFrontRegardless
    }
    return {open:open,close:close,visible:visible,lift:lift,turn:turn}
})()
function appImage(path){
    if(path==="/System/Applications/App Store.app"){
        var icon=$.NSImage.alloc.initWithContentsOfFile(path+"/Contents/Resources/AppIcon.icns")
        if(icon && !icon.isNil() && icon.isValid) return icon
    }
    return workspace.iconForFile(path)
}
function openSteam(){
    return openPath("/Applications/Steam.app")
}

var corners=(function(){
    var edge,view,bar,timeout,origin
    function close(){
        if(timeout) timeout.invalidate
        timeout=null
        if(bar) bar.orderOut($())
    }
    function hide(){
        close()
        origin=null
        if(edge) edge.orderOut($())
    }
    function open(){
        if(locked() || sleeping) return hide()
        if(bar && bar.isVisible) return close()
        library.close()
        navigation.closeShelf()
        pull.close()
        windowTools.capture()
        if(!bar){
            var bounds=$.NSMakeRect(0,0,362,76)
            bar=$.NSPanel.alloc.initWithContentRectStyleMaskBackingDefer(bounds,128,2,false)
            bar.collectionBehavior=1|64|256
            bar.hidesOnDeactivate=false
            bar.level=$.CGWindowLevelForKey($.kCGAssistiveTechHighWindowLevelKey)+2
            glassWindow(bar,24)
            var actions=[["关闭","xmark.circle.fill"],["最小化","minus.circle.fill"],["全屏","arrow.up.left.and.arrow.down.right.circle.fill"]]
            actions.forEach(function(item,i){
                var button=glassButton(bar.contentView,view,item[0],"choose:",10+i*116,10,110,56,item[1])
                button.tag=i
                buttonGroups[buttonGroups.length-1].icon.contentTintColor=[$.NSColor.systemRedColor,$.NSColor.systemYellowColor,$.NSColor.systemGreenColor][i]
            })
        }
        var frame=edge.frame
        bar.setFrameOrigin($.NSMakePoint(frame.origin.x+5,frame.origin.y-105))
        bar.orderFrontRegardless
        timeout=timer(5,"closeCorners:")
    }
    function choose(button){
        close()
        if (sleeping || locked()) return
        if(!windowTools.perform(["close","min","full"][Number(button.tag)])) {
            navigation.notice("窗口不可控，请检查辅助功能")
        }
    }
    ObjC.registerSubclass({name:"Y700Corner",superclass:"NSView",methods:{
        "acceptsFirstMouse:":{types:["bool",["id"]],implementation:function(){return true}},
        "mouseDown:":method(function(){if(!locked() && !sleeping) origin=$.NSEvent.mouseLocation}),
        "mouseUp:":method(function(){
            if(!origin) return
            var p=$.NSEvent.mouseLocation,dy=origin.y-p.y,dx=Math.abs(p.x-origin.x)
            origin=null
            if(dy>20 && dy>dx || Math.abs(dy)<9 && dx<9) open()
        }),
        "choose:":method(choose)
    }})
    function layout(screen,secure){
        hide()
        if(secure || sleeping) return
        if(!edge){
            var bounds=$.NSMakeRect(0,0,90,10)
            edge=$.NSPanel.alloc.initWithContentRectStyleMaskBackingDefer(bounds,128,2,false)
            edge.opaque=false
            edge.backgroundColor=rgba(0,0,0,0.01)
            edge.hasShadow=false
            edge.level=$.CGWindowLevelForKey($.kCGAssistiveTechHighWindowLevelKey)+1
            edge.collectionBehavior=1|64|256
            edge.hidesOnDeactivate=false
            view=$.Y700Corner.alloc.initWithFrame(bounds)
            edge.contentView.addSubview(roundedBox($.NSMakeRect(19,4,52,4),2,rgba(1,1,1,0.55)))
            edge.contentView.addSubview(view)
        }
        var f=screen.frame
        edge.setFrameOrigin($.NSMakePoint(f.origin.x+4,f.origin.y+f.size.height-10))
        edge.orderFrontRegardless
    }
    return {hide:hide,close:close,layout:layout,open:open}
})()

var returningApp = null
function desktop() {
    if (sleeping || locked()) return
    library.close()
    corners.close()
    dock.cancel()
    var keyboards=$.NSRunningApplication.runningApplicationsWithBundleIdentifier(keyboardID)
    if (Number(keyboards.count)===1 && panelVisible(keyboards.firstObject.processIdentifier)===true) stage.keyboard()
    pull.close()
    navigation.closeShelf()
    if (stage.isOpen()) stage.toggle()
    pinyin.dismiss()
    var active = workspace.frontmostApplication
    if (!active) return
    var finders = $.NSRunningApplication.runningApplicationsWithBundleIdentifier("com.apple.finder")
    if (!Number(finders.count)) return openPath(home+"/Desktop")
    var finder = finders.firstObject
    var alreadyHome = Number(active.processIdentifier) === Number(finder.processIdentifier)
    returningApp = alreadyHome ? null : active
    if (returningApp && Number(returningApp.activationPolicy)===0) returningApp.hide
    finder.activateWithOptions(2)
    strip.performSelectorWithObjectAfterDelay("revealDesktop:",$(),0.42)
}
function revealDesktop() {
    var prior = returningApp
    returningApp = null
    if (sleeping || locked()) return
    var active = workspace.frontmostApplication
    if (!active) return
    if (ObjC.unwrap(active.bundleIdentifier)!=="com.apple.finder") {
        if (prior && Number(active.processIdentifier)===Number(prior.processIdentifier)) {
            if (Number(prior.activationPolicy)===0) prior.hide
            var finders = $.NSRunningApplication.runningApplicationsWithBundleIdentifier("com.apple.finder")
            if (Number(finders.count)) finders.firstObject.activateWithOptions(2)
        }
        return
    }
    workspace.hideOtherApplications
    if (!desktopReady) return
    var windows = ObjC.castRefToObject($.CGWindowListCopyWindowInfo(17,0))
    for (var i=0; i<Number(windows.count); i++) {
        var row = windows.objectAtIndex(i)
        if (Number(ObjC.unwrap(row.objectForKey($("kCGWindowOwnerPID"))))!==Number(active.processIdentifier)) continue
        if (Number(ObjC.unwrap(row.objectForKey($("kCGWindowLayer"))))!==0) continue
        try { $.CoreDockSendNotification($("com.apple.showdesktop.awake"),null) } catch(e) {}
        break
    }
}

function pullAction(dx,dy,secure,asleep) {
    if (secure || asleep || !Number.isFinite(dx) || !Number.isFinite(dy)) return ""
    if (dx*dx + dy*dy <= 64) return "toggle"
    return dy >= 32 && dy >= 1.4*Math.abs(dx) ? "open" : ""
}

var pull = (function(){
    var edge, view, mark, origin, drawer, dismissTimer, lockTile
    function close() {
        if (dismissTimer) dismissTimer.invalidate
        dismissTimer = null
        if (drawer) drawer.orderOut($())
    }
    function sync() {
        if (!lockTile) return
        var on = showRotation()
        setGroup(lockTile,on ? "旋转锁定 · 已锁定" : "旋转锁定 · 自动",symbol("lock.rotation"))
        glassStyle(lockTile,on)
        showRefresh()
    }
    function build() {
        var frame = $.NSMakeRect(0,0,306,282)
        drawer = $.NSPanel.alloc.initWithContentRectStyleMaskBackingDefer(frame,128,2,false)
        drawer.hidesOnDeactivate = false
        drawer.level = $.CGWindowLevelForKey($.kCGAssistiveTechHighWindowLevelKey)+2
        drawer.collectionBehavior = 1 | 64 | 256
        glassWindow(drawer,22)
        function tile(title,action,x,y,width,icon) {
            return glassButton(drawer.contentView,view,title,action,x,y,width,56,icon)
        }
        lockTile = tile("旋转锁定","lockTile:",14,212,214,"lock.rotation")
        tile("","dismissPull:",236,212,56,"xmark").toolTip = "收起"
        refreshTile = tile("自适应高刷","toggleRefresh:",14,146,278,"speedometer")
        tile("桌面","goDesktop:",14,80,135,"macwindow")
        tile("设备控制","fullPanel:",157,80,135,"switch.2")
        tile("悬浮键盘","toggleKeys:",14,14,135,"keyboard")
        tile("中文全拼","togglePinyin:",157,14,135,"character.bubble")
    }
    function expand() {
        if (!drawer) build()
        sync()
        var r = edge.frame
        drawer.setFrameOrigin($.NSMakePoint(r.origin.x+r.size.width-314,r.origin.y-304))
        drawer.orderFrontRegardless
        if (dismissTimer) dismissTimer.invalidate
        dismissTimer = timer(8,"closePull:")
    }
    var statusID = "org.elden.EldenCenter"
    function cancel() {
        origin = null
        if (mark) mark.alphaValue = 0.62
    }
    function hide() {
        cancel()
        close()
        if (edge) edge.orderOut($())
    }
    function begin() {
        if (sleeping || locked()) return
        var point = $.NSEvent.mouseLocation
        origin = {x:point.x,y:point.y,dragged:false}
        mark.alphaValue = 1
    }
    function track() {
        if (!origin) return
        var point = $.NSEvent.mouseLocation
        var dx = point.x-origin.x, dy = origin.y-point.y
        if (dx*dx+dy*dy>64) origin.dragged=true
        mark.alphaValue = pullAction(dx,dy,false,false)==="open" ? 1 : 0.45
    }
    function send() {
        close()
        if (sleeping || locked()) return
        var apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(statusID)
        if (Number(apps.count)!==1) return
        $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately(
            $("org.elden.EldenStatus.toggle"),$("Y700Tablet"),$.NSDictionary.dictionary,true)
    }
    function end() {
        if (!origin) return
        var startPoint = origin, point = $.NSEvent.mouseLocation
        cancel()
        var action = pullAction(point.x-startPoint.x,startPoint.y-point.y,locked(),sleeping)
        if (!action || (action==="toggle" && startPoint.dragged)) return
        navigation.closeShelf()
        if (stage.isOpen()) stage.toggle()
        library.close()
        corners.close()
        var localX = startPoint.x - edge.frame.origin.x
        if (drawer && drawer.isVisible) {
            close()
            if (action === "open" && localX >= 32 && localX < 64) return
        }
        if (action === "open" && localX >= 64) return send()
        if (action === "open" && localX >= 32) return expand()
        strip.performSelectorWithObjectAfterDelay("systemCenter:",$(),0.16)
    }
    function systemCenter(){
        if (sleeping || locked()) return
        if(nativeCenter()) return
        if(!$.AXIsProcessTrusted()) return expand()
        // macOS 27 also supports opening Control Center with Fn+C.
        try {
            for (var n=0;n<2;n++){
                var key=$.CGEventCreateKeyboardEvent(null,8,n===0)
                $.CGEventSetFlags(key,8388608)
                $.CGEventPost(0,key)
            }
        } catch (error) { if (!nativeCenter()) expand() }
    }
    ObjC.registerSubclass({
        name:"Y700PullView", superclass:"NSView", methods:{
            "toggleRefresh:":method(toggleRefresh),
            "lockTile:":method(function(){
                if (sleeping || locked()) return hide()
                var ok = toggleRotation()
                sync()
                if (!ok) setGroup(lockTile,"旋转锁定 · 请重试",symbol("lock.rotation"))
            }),
            "dismissPull:":method(close),
            "goDesktop:":method(desktop),
            "toggleKeys:":method(function(){
                close()
                if (sleeping || locked()) return
                pinyin.dismiss()
                var apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(keyboardID)
                if (Number(apps.count)) stage.keyboard()
                else keyboard(true)
            }),
            "togglePinyin:":method(function(){close();pinyin.toggle()}),
            "fullPanel:":method(send),
            "acceptsFirstMouse:":{types:["bool",["id"]],implementation:function(){return true}},
            "mouseDown:":method(begin),
            "mouseDragged:":method(track),
            "mouseUp:":method(end)
        }
    })
    function layout(screen,secure) {
        cancel()
        close()
        if (secure || sleeping) return hide()
        var frame = screen.frame
        if (!edge) {
            var bounds = $.NSMakeRect(0,0,96,11)
            edge = $.NSPanel.alloc.initWithContentRectStyleMaskBackingDefer(bounds,128,2,false)
            edge.opaque = false
            edge.backgroundColor = rgba(0,0,0,0.008)
            edge.hasShadow = false
            edge.level = $.CGWindowLevelForKey($.kCGAssistiveTechHighWindowLevelKey)+1
            edge.hidesOnDeactivate = false
            edge.collectionBehavior = 1 | 64 | 256
            edge.ignoresMouseEvents = false
            view = $.Y700PullView.alloc.initWithFrame(bounds)
            mark = roundedBox($.NSMakeRect(4,5,24,4),2,rgba(1,1,1,0.96))
            for (var i=1;i<3;i++){
                var grip=roundedBox($.NSMakeRect(4+i*32,5,24,4),2,rgba(1,1,1,0.60))
                edge.contentView.addSubview(grip)
            }
            mark.alphaValue = 0.62
            edge.contentView.addSubview(mark)
            edge.contentView.addSubview(view)
        }
        edge.setFrameOrigin($.NSMakePoint(frame.origin.x+frame.size.width-100,frame.origin.y+frame.size.height-11))
        edge.orderFrontRegardless
    }
    return {layout:layout,hide:hide,close:close,expand:expand,systemCenter:systemCenter}
})()

function gesture(dx, dy, seconds, secure, paused, snapshot) {
    var settings = snapshot || gesturePrefs()
    var adx = Math.abs(dx), ady = Math.abs(dy)
    if (secure) return dy >= 46 && dy > adx ? "keyboard" : ""
    if (seconds >= 0.65 && adx <= 12 && ady <= 12) return itemAction(settings,"longPress")
    if (adx >= 52 && adx >= 2*ady) return itemAction(settings,dx > 0 ? "right" : "left")
    if (ady < 2*adx) return ""
    if (dy <= -18) return itemAction(settings,"down")
    if (paused && dy>=26) return itemAction(settings,dy>=switchHeight() ? "switcher" : "hold")
    if (dy >= 26) return itemAction(settings,"up")
    return ""
}

var navigation = (function(){
    var history = [], cycle = [], cursor = 0, expires = 0
    var shelf, shelfTimer, buttons = [], targets = []
    var hint, label, pauseTimer

    function usable(app) {
        if (!app || app.isTerminated || Number(app.activationPolicy) !== 0) return false
        var id = ObjC.unwrap(app.bundleIdentifier)
        return id && id !== keyboardID && id !== "com.apple.loginwindow" &&
            id !== "com.apple.dock" && id !== "com.apple.MissionControl"
    }
    function pid(app) { return app ? Number(app.processIdentifier) : -1 }
    function remember(app) {
        if (!usable(app)) return
        if (history.length && pid(history[0]) !== pid(app)) closeShelf()
        history = [app].concat(history.filter(function(other){
            return pid(other) !== pid(app) && !other.isTerminated
        })).slice(0,12)
    }
    function list() {
        var result = [], seen = Object.create(null)
        function add(app) {
            if (!usable(app) || seen[pid(app)]) return
            seen[pid(app)] = true
            result.push(app)
        }
        add(workspace.frontmostApplication)
        history.forEach(add)
        var running = workspace.runningApplications
        for (var i=0; i<Number(running.count); i++) add(running.objectAtIndex(i))
        return result
    }
    function step(direction) {
        var now = Date.now()
        var active = pid(workspace.frontmostApplication)
        // Keep the order stable across the activation notifications generated by this swipe.
        if (now >= expires || pid(cycle[cursor]) !== active) {
            cycle = list()
            cursor = 0
        }
        for (var i=1; i<=cycle.length; i++) {
            var index = (cursor + direction*i + cycle.length) % cycle.length
            var app = cycle[index]
            if (!usable(app) || pid(app) === active) continue
            if (!locked() && app.activateWithOptions(2)) {
                cursor = index
                expires = now + 3000
            }
            return
        }
    }
    function floating(w,h,radius) {
        var win = $.NSPanel.alloc.initWithContentRectStyleMaskBackingDefer(
            $.NSMakeRect(0,0,w,h),128,2,false)
        win.hidesOnDeactivate = false
        win.collectionBehavior = 1 | 64 | 256
        win.level = $.CGWindowLevelForKey($.kCGAssistiveTechHighWindowLevelKey)+2
        glassWindow(win,radius)
        return win
    }
    function place(win,offset) {
        var rect = panel.frame
        var left = rect.origin.x + (rect.size.width-win.frame.size.width)/2
        win.setFrameOrigin($.NSMakePoint(Math.round(left),rect.origin.y+offset))
        win.orderFrontRegardless
    }
    function closeShelf() {
        if (shelfTimer) shelfTimer.invalidate
        shelfTimer = null
        if (shelf) shelf.orderOut($())
        targets = []
    }
    var shortcuts = [
        ["桌面","macwindow","desktop"],
        ["应用库","square.grid.2x2","home"],["多任务","rectangle.stack","switcher"],
        ["分屏","rectangle.split.2x1","stage"],["全拼","character.bubble","pinyin"],
        ["收起","chevron.down","close"]
    ]
    function createShelf() {
        shelf = floating(736,92,24)
        for (var i=0; i<10; i++) {
            var x = 12+i*72
            var b = glassButton(shelf.contentView,strip,"","pickApp:",x,30,64,52)
            b.tag = i
            b.imagePosition = 1
            b.imageScaling = 0
            var caption = $.NSTextField.labelWithString("")
            caption.frame = $.NSMakeRect(x,7,64,18)
            caption.alignment = 1
            caption.font = $.NSFont.systemFontOfSize(12)
            caption.textColor = $.NSColor.whiteColor
            caption.lineBreakMode = 4
            shelf.contentView.addSubview(caption)
            buttons.push({icon:b,caption:caption,plate:backplates[backplates.length-1].box})
        }
    }
    function showShelf() {
        closeShelf()
        if (sleeping || locked()) return
        if (stage.isOpen()) stage.toggle()
        if (!shelf) createShelf()
        var active = pid(workspace.frontmostApplication)
        var screen = panel.screen
        if (!screen || screen.isNil()) screen = $.NSScreen.screens.firstObject
        var available = screen.visibleFrame.size.width
        var capacity = Math.min(4,Math.max(0,Math.floor((available-40)/72)-shortcuts.length))
        targets = list().filter(function(app){return pid(app)!==active}).slice(0,capacity)
        var count = targets.length + shortcuts.length
        shelf.setContentSize($.NSMakeSize(16+72*count,92))
        buttons.forEach(function(slot,i){
            slot.icon.hidden = slot.plate.hidden = slot.caption.hidden = i>=count
            if (i>=count) return
            var app = targets[i], item = shortcuts[i-targets.length]
            var name = app ? ObjC.unwrap(app.localizedName) : item[0]
            var image
            if (app && app.icon && !app.icon.isNil()) {
                image = app.icon.copy
                image.size = $.NSMakeSize(42,42)
            } else {
                image = $.NSImage.imageWithSystemSymbolNameAccessibilityDescription(app ? "app" : item[1],name)
            }
            slot.icon.image = image
            slot.icon.toolTip = name
            slot.caption.stringValue = name
        })
        place(shelf,32)
        shelfTimer = timer(6,"closeShelf:")
    }
    function pick(sender) {
        var index = Number(sender.tag)
        var app = targets[index], item = shortcuts[index-targets.length]
        if (!shelf || !shelf.isVisible) return
        closeShelf()
        if (sleeping || locked()) return
        if (app) {
            if (usable(app)) app.activateWithOptions(2)
        } else if (item) perform(item[2])
    }
    function perform(action) {
        if (sleeping || locked()) return
        pull.close()
        if (action === "desktop") return desktop()
        if (library.visible()) {
            library.close()
            if (action==="shelf") return
        }
        if (action === "shelf") {
            if (dock.reveal()) return
            if (shelf && shelf.isVisible) return closeShelf()
            return showShelf()
        }
        closeShelf()
        if (action === "stage") return stage.toggle()
        if (action === "pinyin") return pinyin.toggle()
        if (action === "dismiss") {
            if (stage.isOpen()) stage.toggle()
            if (pinyin.dismiss()) return
            var apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(keyboardID)
            if (Number(apps.count)===1 && panelVisible(apps.firstObject.processIdentifier)===true) stage.keyboard()
            return
        }
        if (action === "previous" || action === "next") return step(action==="previous" ? 1 : -1)
        if (action === "home" || action === "switcher") {
            if (stage.isOpen()) stage.toggle()
            if (action === "switcher") return openPath("/System/Applications/Mission Control.app")
            library.open()
        }
    }
    function hideHint() {
        if (pauseTimer) pauseTimer.invalidate
        pauseTimer = null
        if (hint) hint.orderOut($())
    }
    function notice(text) {
        feedback("desktop")
        label.stringValue=text
        strip.performSelectorWithObjectAfterDelay("clearNotice:",$(),1.8)
    }
    function feedback(action) {
        var titles = {keyboard:"悬浮键盘",pinyin:"中文全拼",stage:"窗口控制",desktop:"显示桌面",home:"应用总览",shelf:"程序坞",switcher:"多任务",previous:"上一个应用",next:"下一个应用",dismiss:"收起"}
        if (!titles[action]) return hideHint()
        if (!hint) {
            hint = floating(228,42,20)
            hint.ignoresMouseEvents = true
            label = $.NSTextField.labelWithString("")
            label.frame = $.NSMakeRect(4,10,220,22)
            label.alignment = 1
            label.font = $.NSFont.systemFontOfSize(15)
            label.textColor = $.NSColor.whiteColor
            hint.contentView.addSubview(label)
        }
        label.stringValue = titles[action]
        place(hint,148)
    }
    function pause() {
        pauseTimer = null
        if (!start || start.secure || sleeping || locked()) return hideHint()
        if (start.canPause) {
            if (start.py-start.y >= start.threshold) {
                var chosen = itemAction(start.settings,"switcher")
                // Mission Control can take the release event. Consume this touch first.
                start = null
                hideHint()
                reveal()
                return mappedAction(chosen)
            }
            start.showingPause = true
            feedback(itemAction(start.settings,"hold"))
        }
    }
    function drag(event) {
        if (!start || sleeping) return
        var p = $.NSEvent.mouseLocation
        var dx = p.x-start.x, dy = p.y-start.y
        if (Math.abs(dx)>12 || Math.abs(dy)>12) start.moved = true
        if (!start.moved || start.secure) return
        var action = gesture(dx,dy,0,false,false,start.settings)
        if (dy>=2*Math.abs(dx)) start.peak=Math.max(start.peak || 0,dy)
        var retreat=reversing(start,dy)
        if (retreat) action=""
        var canPause = !retreat && dy>=26 && dy>=2*Math.abs(dx)
        if (!retreat && start.canPause && Math.abs(p.x-start.px)<=8 && Math.abs(p.y-start.py)<=8) {
            // A small upward step can still cross the multitasking threshold.
            if (!canPause || dy < start.threshold || start.py-start.y >= start.threshold) return
        }
        if (pauseTimer) pauseTimer.invalidate
        pauseTimer = null
        start.canPause = canPause
        start.px = p.x
        start.py = p.y
        start.last = event.timestamp
        if (canPause) {
            pauseTimer = timer(0.28,"showPause:")
            $.NSRunLoop.mainRunLoop.addTimerForMode(pauseTimer,$.NSEventTrackingRunLoopMode)
        }
        if (start.action !== action || start.showingPause) {
            if (!locked()) feedback(action)
            start.action = action
            start.showingPause = false
        }
    }
    function reset() {
        cancelTap()
        hideHint()
        closeShelf()
        cycle = []
        history = []
        expires = 0
    }
    return {notice:notice,remember:remember,drag:drag,pause:pause,hideHint:hideHint,perform:perform,
        closeShelf:closeShelf,pick:pick,reset:reset}
})()

var pendingTap = null
function cancelTap() {
    if (pendingTap) pendingTap.timer.invalidate
    pendingTap = null
}
function singleTap() {
    if (!pendingTap) return
    var action = pendingTap.action
    pendingTap = null
    if (!sleeping && !locked() && !start) mappedAction(action)
}
function showKeys() {
    if (sleeping || locked()) return
    library.close()
    corners.close()
    pull.close()
    navigation.closeShelf()
    if (stage.isOpen()) stage.toggle()
    pinyin.dismiss()
    keyboard(true)
}
function startTouch(event) {
    var settings = gesturePrefs()
    if (!settings.enabled && !locked()) return
    var point = $.NSEvent.mouseLocation
    var second = pendingTap && event.timestamp >= pendingTap.time &&
        event.timestamp - pendingTap.time <= 0.30 &&
        Math.abs(point.x-pendingTap.x) <= 42 && Math.abs(point.y-pendingTap.y) <= 24
    cancelTap()
    navigation.hideHint()
    start = {x:point.x, y:point.y, time:event.timestamp, secure:locked(), second:!!second,
             threshold:switchHeight(), settings:settings}
    reveal()
}
function tapped(origin,time) {
    if (origin.second) return mappedAction(itemAction(origin.settings,"doubleTap"))
    pendingTap = {action:itemAction(origin.settings,"tap"),time:time,x:origin.x,y:origin.y,timer:timer(0.30,"singleTap:")}
}

function finish(event) {
    if (!start) return
    var origin = start
    start = null
    navigation.hideHint()
    if (sleeping) return
    reveal()
    var point = $.NSEvent.mouseLocation
    var paused = origin.canPause && event.timestamp-origin.last >= 0.28 &&
        Math.abs(point.x-origin.px)<=8 && Math.abs(point.y-origin.py)<=8
    var secure = locked()
    if (secure !== origin.secure) return
    if (!secure && reversing(origin,point.y-origin.y)) return
    var action = paused ? gesture(origin.px-origin.x,origin.py-origin.y,0,secure,true,origin.settings)
                        : gesture(point.x-origin.x,point.y-origin.y,event.timestamp-origin.time,secure,false,origin.settings)
    if (secure) {
        if (action === "keyboard") keyboard(true)
        return
    }
    if (origin.moved && Math.abs(point.x-origin.x)<=12 && Math.abs(point.y-origin.y)<=12) return
    if (!action && !origin.moved && event.timestamp-origin.time<0.45 &&
        Math.abs(point.x-origin.x)<=9 && Math.abs(point.y-origin.y)<=9) return tapped(origin,event.timestamp)
    if (action) mappedAction(action)
    else navigation.closeShelf()
}

function openPath(path) {
    return workspace.openURL($.NSURL.fileURLWithPath(path))
}

// panelVisible is shared with the focus helper at packaging time.
function keyboard(show) {
    if (sleeping) return
    var apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(keyboardID)
    if (Number(apps.count) === 0) {
        var installed = "/Applications/EldenCenter.app"
        openPath(installed)
        if (show) strip.performSelectorWithObjectAfterDelay("retryKeyboard:", $(locked()), 1)
        else if (keyboardRetries.length)
            strip.performSelectorWithObjectAfterDelay("startKeyboard:", $(), keyboardRetries.shift())
    } else if (show && panelVisible(apps.firstObject.processIdentifier) === false) {
        $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately(
            $("org.elden.EldenKeyboard.toggle"), $("Y700Tablet"), $.NSDictionary.dictionary, true)
    }
}


var stageFit = (function(){
var statusLine = {}
var pending, target, verification, attempts=0
var pressWaits=0
var steamID="com.valvesoftware.steam", steamHelper=steamID+".helper"
var prefs=$.NSUserDefaults && $.NSUserDefaults.standardUserDefaults
var blocked=["com.apple.finder","com.apple.systempreferences","com.apple.loginwindow",
    "com.apple.dock","com.apple.MissionControl","com.apple.ScreenSaver.Engine","com.apple.Terminal"]
function readAX(element,attr){
    var out=Ref()
    var err=$.AXUIElementCopyAttributeValue(element,$(attr),out)
    if(err===-25211) throw Error("需要允许控制此 App")
    if(err!==0) return null
    return ObjC.castRefToObject(out[0])
}
function schedule(delay){
    pending=$.NSTimer.scheduledTimerWithTimeIntervalTargetSelectorUserInfoRepeats(
        delay,strip,"stageFit:",null,false)
}
function stop(){
    if(pending) pending.invalidate
    pending=null
    target=null
    verification=null
}
function sameTarget(){
    if(!target || target.isTerminated || locked() || Number($.NSScreen.screens.count)!==1) return false
    var active=workspace.frontmostApplication
    return !!active && Number(active.processIdentifier)===Number(target.processIdentifier)
}
function eligible(app){
    if(!app || Number(app.activationPolicy)!==0) return false
    var id=ObjC.unwrap(app.bundleIdentifier)
    return !!id && blocked.indexOf(id)===-1 && !/applet|y700|elden|helper|osascript/i.test(id)
}

function maximizeInStage(){ return gesturePrefs().autoMaximize }
function stageEnabled(){
    var mode=prefs.persistentDomainForName("com.apple.WindowManager")
    return !!(mode && !mode.isNil() && ObjC.unwrap(mode.objectForKey("GloballyEnabled")))
}
function stageArea(screen,id){
    var frame=screen.frame, area=screen.visibleFrame
    // Stage thumbnails change width throughout a switch. Reserve a stable strip.
    var gutter=Math.min(180,Math.max(126,Math.round(frame.size.width*.136)))
    var right=area.origin.x+area.size.width
    // Observed desktop widths. Preserve room for the Stage Manager strip.
    var widths={"com.bilibili.bilibiliPC":1080,"com.netease.163music":1056}
    var width=widths[id]
    if(width && right-width>=126)gutter=Math.min(gutter,right-width)
    var left=Math.max(gutter,area.origin.x)
    return {x:left,y:frame.size.height-area.origin.y-area.size.height,
        width:right-left,height:area.size.height}
}
function axGeometry(type,boxed){
    // AXValueCreate needs a pointer to two native CGFloat values on arm64.
    var data=$.NSMutableData.dataWithLength(16)
    boxed.getValueSize(data.mutableBytes,16)
    // Pass the AXValue itself to the CFTypeRef setter, not a boxed JXA Ref.
    return ObjC.castRefToObject($.AXValueCreate(type,data.mutableBytes))
}
function writable(win,name){
    var flag=Ref()
    return $.AXUIElementIsAttributeSettable(win,$(name),flag)===0 && !!flag[0]
}
function report(message){ statusLine.title=message }
function readPair(win,key,type){
    var value=readAX(win,key)
    if(!value || $.AXValueGetType(value)!==type) return null
    var data=$.NSMutableData.dataWithLength(16)
    if(!$.AXValueGetValue(value,type,data.mutableBytes)) return null
    // CGPoint and CGSize both contain two native CGFloats.
    return $.NSValue.valueWithBytesObjCType(data.bytes,"{CGPoint=dd}").pointValue
}
function windowRect(win){
    var p=readPair(win,"AXPosition",1),s=readPair(win,"AXSize",2)
    if(!p || !s) return null
    return {x:p.x,y:p.y,width:s.x,height:s.y}
}
function fits(b,a){
    return Math.abs(b.x-a.x)<=1 && Math.abs(b.y-a.y)<=1 &&
        Math.abs(b.width-a.width)<=1 && Math.abs(b.height-a.height)<=1
}
function dragging(){
    return $.CGEventSourceButtonState(0,0)
}
function focused(app,win){
    var latest=readAX(app,"AXFocusedWindow")
    return latest && $.CFEqual(latest,win) && sameTarget() && stageEnabled() && maximizeInStage() && !dragging()
}
function fitStage(app,win){
    var id=ObjC.unwrap(target.bundleIdentifier)
    var area=stageArea($.NSScreen.screens.firstObject,id)
    var bounds=windowRect(win)
    if(!bounds || bounds.width<480 || bounds.height<340) return retry()
    if(fits(bounds,area))return report("已铺满台前调度工作区")
    if(verification && !fits(bounds,verification.bounds))return report("已保留调整后的窗口")
    if(area.width<480 || area.height<340 || !writable(win,"AXSize") || !writable(win,"AXPosition"))
        return report("此窗口不支持铺满")
    var position=axGeometry(1,$.NSValue.valueWithPoint($.NSMakePoint(area.x,area.y)))
    var size=axGeometry(2,$.NSValue.valueWithSize($.NSMakeSize(area.width,area.height)))
    if(!focused(app,win))return
    // macOS clamps a resize against the old origin. Move before enlarging.
    if(bounds.x!==area.x || bounds.y!==area.y){
        var moveResult=$.AXUIElementSetAttributeValue(win,$("AXPosition"),position)
        if(moveResult!==0) return report("无法调整窗口位置 ("+moveResult+")")
    }
    if(bounds.width!==area.width || bounds.height!==area.height){
        if(!focused(app,win))return
        var sizeResult=$.AXUIElementSetAttributeValue(win,$("AXSize"),size)
        if(sizeResult!==0) return report("无法调整窗口大小 ("+sizeResult+")")
    }
    var actual=windowRect(win)
    if(!actual)return report("无法核对窗口大小")
    // A window wider than the stage can initially be clamped at the right edge.
    if(actual.width===area.width && actual.height===area.height && !fits(actual,area) && focused(app,win)){
        $.AXUIElementSetAttributeValue(win,$("AXPosition"),position)
        actual=windowRect(win)
    }
    if(actual && fits(actual,area))return report("已铺满台前调度工作区")
    // Some Electron windows ignore the first size request while switching stages.
    if(!verification && id==="com.bilibili.bilibiliPC" && actual && focused(app,win) &&
       actual.width===area.width && actual.height<area.height){
        verification={win:win,bounds:actual}
        schedule(0.12)
        return
    }
    report("窗口未贴边")
}
function activate(){
    stop()
    var app=workspace.frontmostApplication
    if (!app || sleeping || locked() || !stageEnabled() || !maximizeInStage()) return
    if (Number($.NSScreen.screens.count)!==1 || Number($.NSRunningApplication.runningApplicationsWithBundleIdentifier("local.y700guide.fullscreen").count)) return
    var id=ObjC.unwrap(app.bundleIdentifier)

    if(id!==steamHelper && !eligible(app))return

    report("正在检查主窗口")
    attempts=0
    pressWaits=0
    target=app
    schedule(0.035)
}
function retry(){
    if(verification)return report("已停止重试")
    var delays=[0.06,0.1,0.18,0.32,0.55,0.8,1.0,1.0]
    if(attempts<delays.length) schedule(delays[attempts++])
    else report("未找到可调整的主窗口")
}
function attempt(timer){
    if(timer && (!pending || !$.CFEqual(timer,pending)))return
    pending=null
    if (sleeping || !sameTarget() || !stageEnabled()) return
    var pid=Number(target.processIdentifier)
    try{
        if(!maximizeInStage())return
        if(dragging()){
            if(!verification && pressWaits++<3)return schedule(0.06)
            return report("已保留手动操作")
        }
        var id=ObjC.unwrap(target.bundleIdentifier)
        if(id===steamID)return
        var app=$.AXUIElementCreateApplication(pid)
        $.AXUIElementSetMessagingTimeout(app,0.25)
        var win=readAX(app,"AXFocusedWindow")
        if(verification && (!win || !$.CFEqual(verification.win,win)))return
        if(!win) return retry()
        if(ObjC.unwrap(readAX(win,"AXSubrole") || $(""))!=="AXStandardWindow" ||
           ObjC.unwrap(readAX(win,"AXModal") || $(false)) ||
           ObjC.unwrap(readAX(win,"AXMinimized") || $(false))) return retry()
        var full=readAX(win,"AXFullScreen")
        if(!full && id!==steamHelper) return retry()
        if(full && ObjC.unwrap(full)){
            statusLine.title="窗口已全屏"
            return
        }
        return fitStage(app,win)
    }catch(error){ report(String(error)) }
}
return {activate:activate, attempt:attempt, stop:stop}
})()
function frontChanged(notification) {
    cancelTap()
    pinyin.checkFront()
    if (sleeping) return
    var app = workspace.frontmostApplication
    var secure = locked()
    if (!secure && app) {
        dock.front(app)
        if (notification && Number(app.activationPolicy)===0) {
            library.close()
            corners.close()
            if (!desktopRole) {
                windowTools.activate(app)
                stageFit.activate()
            }
        }
    }
    if (!secure && app && Number(app.activationPolicy) === 0) {
        var id = ObjC.unwrap(app.bundleIdentifier)
        if (id && id !== keyboardID && id !== "com.apple.loginwindow") {
            navigation.remember(app)
            stage.remember(app)
        }
    }
}

function layout() {
    cancelTap()
    navigation.hideHint()
    navigation.closeShelf()
    pinyin.reposition()
    start = null
    var screens = $.NSScreen.screens
    var screen = screens.firstObject
    for (var i = 0; i < screens.count; ++i) {
        var candidate = screens.objectAtIndex(i)
        var display = ObjC.unwrap(candidate.deviceDescription.objectForKey($("NSScreenNumber")))
        if ($.CGDisplayIsBuiltin(display)) { screen = candidate; break }
    }
    if (!screen) return
    var frame = screen.frame
    var secure = locked()
    surfaceEnabled = gestureOn()
    if (surfaceEnabled) {
        pull.layout(screen,secure)
        corners.layout(screen,secure)
    } else {
        pull.hide()
        corners.hide()
    }
    if(secure) inputAssist.stop()
    else inputAssist.begin()
    library.close()
    var y = frame.origin.y + (secure ? 5 : 0)
    panel.level = $.CGWindowLevelForKey($.kCGAssistiveTechHighWindowLevelKey) + 1
    panel.setFrameOrigin($.NSMakePoint(frame.origin.x + (frame.size.width - 320) / 2, y))
    panel.ignoresMouseEvents = !surfaceEnabled && !secure
    if (surfaceEnabled || secure) {
        panel.orderFrontRegardless
        reveal()
    } else {
        panel.orderOut($())
    }
    frontChanged()
}

var sleeping = false, orientation = null, fitTimer = null, fitPid = 0
function timer(seconds, name) {
    return $.NSTimer.scheduledTimerWithTimeIntervalTargetSelectorUserInfoRepeats(
        seconds, strip, name, null, false)
}

function constrainWindow(position, size, area) {
    var x = position[0], y = position[1], w = size[0], h = size[1]
    if (![x,y,w,h,area.x,area.y,area.w,area.h].every(Number.isFinite) ||
        w < 150 || h < 96 || area.w < 320 || area.h < 240) return null
    var width = Math.min(w, area.w), height = Math.min(h, area.h)
    var left = Math.max(area.x, Math.min(x, area.x + area.w - width))
    var top = Math.max(area.y, Math.min(y, area.y + area.h - height))
    if (left === x && top === y && width === w && height === h) return null
    return {position:[left,top], size:[width,height]}
}

function displayArea() {
    var list = $.NSScreen.screens
    if (Number(list.count) !== 1) return null
    var screen = list.firstObject
    var id = ObjC.unwrap(screen.deviceDescription.objectForKey($("NSScreenNumber")))
    if (!$.CGDisplayIsBuiltin(id)) return null
    var f = screen.frame, v = screen.visibleFrame
    return {wide:f.size.width > f.size.height, x:v.origin.x,
        y:f.size.height - v.origin.y - v.size.height, w:v.size.width, h:v.size.height}
}

function rememberOrientation() {
    var area = displayArea()
    if (!area || locked()) {
        orientation = null
        if (fitTimer) fitTimer.invalidate
        fitTimer = null
        return
    }
    if (orientation !== null && orientation !== area.wide &&
        files.fileExistsAtPath(root + "fit-windows")) {
        if (fitTimer) fitTimer.invalidate
        var app = workspace.frontmostApplication
        fitPid = app && Number(app.activationPolicy) === 0 ? Number(app.processIdentifier) : 0
        fitTimer = timer(0.85, "fit:")
    }
    orientation = area.wide
}

function fitFront() {
    fitTimer = null
    if (stage.busy() || !fitPid || sleeping || locked() || !files.fileExistsAtPath(root + "fit-windows")) return
    var area = displayArea()
    if (!area || area.wide !== orientation) return
    try {
        var events = Application("System Events")
        var apps = events.applicationProcesses.whose({frontmost:true})()
        if (apps.length !== 1 || apps[0].unixId() !== fitPid) return
        var win = apps[0].windows[0]
        if (!win.exists() || win.subrole() !== "AXStandardWindow" ||
            win.attributes.byName("AXFullScreen").value() !== false ||
            win.attributes.byName("AXMinimized").value() !== false ||
            !win.attributes.byName("AXPosition").settable() ||
            !win.attributes.byName("AXSize").settable()) return
        var size = win.size()
        var rect = constrainWindow(win.position(), size, area)
        if (!rect || locked() || Number(workspace.frontmostApplication.processIdentifier) !== fitPid) return
        if (size[0] !== rect.size[0] || size[1] !== rect.size[1]) win.size = rect.size
        win.position = rect.position
    } catch (error) { console.log("窗口适配已跳过，请检查辅助功能与自动化权限。") }
}

function suspendStrip() {
    stageFit.stop()
    inputAssist.stop()
    library.close()
    corners.hide()
    dock.cancel()
    pull.hide()
    navigation.reset()
    returningApp = null
    pinyin.close()
    sleeping = true
    if (fadeTimer) fadeTimer.invalidate
    fadeTimer = null
    handle.alphaValue = 0
    stage.reset()
    start = null
    if (fitTimer) fitTimer.invalidate
    fitTimer = null
}

function wakeStrip() {
    sleeping = false
    keyboard(false)
    changed(true)
    strip.performSelectorWithObjectAfterDelay("changed:", $(), 2)
}

function changed() {
    if (sleeping) return
    stage.retryScaleRestore()
    layout()
    rememberOrientation()
}

function method(fn) {
    return {types:["void", ["id"]], implementation:fn}
}

ObjC.registerSubclass({
    name:"Y700StripView", superclass:"NSView", methods:{
        "scale200:":method(function(){ stage.requestScale(0) }),
        "scale225:":method(function(){ stage.requestScale(1) }),
        "scale250:":method(function(){ stage.requestScale(2) }),
        "gestureSettings:":method(function(){
            if (locked() || sleeping) return
            if (desktopRole) openDesktopPlugin("gestures")
            else openPath(root + "Y700 手势.app")
        }),
        "gestureSync:":method(checkGestureSettings),
        "stageFit:":method(stageFit.attempt),
        "fade:":method(fade),
        "corners:":method(corners.open),
        "closeCorners:":method(corners.close),
        "clearNotice:":method(function(){if (!start) navigation.hideHint()}),
        "library:":method(library.open),
        "closeLibrary:":method(library.close),
        "gridHold:":method(library.lift),
        "turnPage:":method(library.turn),
        "checkInput:":method(inputAssist.check),
        "inputMode:":method(inputAssist.toggle),
        "fullMode:":method(windowTools.toggle),
        "autoFull:":method(windowTools.attempt),
        "dockSync:":method(dock.sync),
        "dockExpire:":method(dock.cancel),
        "controlKeys:":method(function(){
            if(locked() || sleeping) return
            library.close()
            pinyin.dismiss()
            if(Number($.NSRunningApplication.runningApplicationsWithBundleIdentifier(keyboardID).count)) stage.keyboard()
            else keyboard(true)
        }),
        "controlPinyin:":method(function(){
            if(locked() || sleeping) return
            library.close()
            pinyin.toggle()
        }),
        "pinyin:":method(pinyin.toggle),
        "pinyinKey:":method(pinyin.key),
        "rotate:":method(toggleRotation),
        "refreshRotation:":method(function(){ showRotation(); showRefresh() }),
        "toggleRefresh:":method(toggleRefresh),
        "colors:":method(openColors),
        "controls:":method(function(){if (!sleeping && !locked()) stage.toggle()}),
        "keys:":method(function(){if (!sleeping && !locked()) stage.keyboard()}),
        "permissions:":method(function(){
            if (!sleeping && !locked()) workspace.openURL($.NSURL.URLWithString(
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"))
        }),
        "acceptsFirstMouse:":{types:["bool", ["id"]], implementation:function () { return true }},
        "mouseDown:":method(startTouch),
        "singleTap:":method(singleTap),
        "mouseDragged:":method(navigation.drag),
        "showPause:":method(navigation.pause),
        "closeShelf:":method(navigation.closeShelf),
        "pickApp:":method(navigation.pick),
        "closePull:":method(pull.close),
        "systemCenter:":method(pull.systemCenter),
        "revealDesktop:":method(revealDesktop),
        "goDesktop:":method(desktop),
        "mouseUp:":method(finish),
        "changed:":method(changed),
        "session:":method(function () {
            library.close()
            corners.hide()
            dock.cancel()
            pull.hide()
            returningApp = null
            navigation.reset()
            pinyin.close()
            stage.reset()
            start = null
            strip.performSelectorWithObjectAfterDelay("changed:", $(), 0.25)
        }),
        "frontChanged:":method(frontChanged),
        "startKeyboard:":method(function () { keyboard(false) }),
        "retryKeyboard:":method(function (secure) {
            if (sleeping || !!ObjC.unwrap(secure) !== locked()) return
            if (Number($.NSRunningApplication.runningApplicationsWithBundleIdentifier(keyboardID).count) > 0)
                keyboard(true)
        }),
        "sleep:":method(suspendStrip),
        "wake:":method(wakeStrip),
        "fit:":method(fitFront)
    }
})

function run() {
    var app = $.NSApplication.sharedApplication
    app.setActivationPolicy(1)
    if (desktopRole === "library") {
        strip = $.Y700StripView.alloc.initWithFrame($.NSMakeRect(0,0,1,1))
        var distributed = $.NSDistributedNotificationCenter.defaultCenter
        distributed.addObserverSelectorNameObject(strip,"library:",$("org.elden.desktop.reopen.library"),$())
        distributed.addObserverSelectorNameObject(strip,"closeLibrary:",$("com.apple.screenIsLocked"),$())
        var notifications = workspace.notificationCenter
        notifications.addObserverSelectorNameObject(strip,"closeLibrary:",$.NSWorkspaceScreensDidSleepNotification,$())
        notifications.addObserverSelectorNameObject(strip,"closeLibrary:",$.NSWorkspaceActiveSpaceDidChangeNotification,$())
        library.open()
        return
    }
    var bounds = $.NSMakeRect(0, 0, 320, 20)
    panel = $.NSPanel.alloc.initWithContentRectStyleMaskBackingDefer(bounds, 128, 2, false)
    panel.opaque = false
    panel.ignoresMouseEvents = false
    panel.hidesOnDeactivate = false
    panel.canBecomeVisibleWithoutLogin = true
    panel.collectionBehavior = 1 | 64 | 256
    strip = $.Y700StripView.alloc.initWithFrame(bounds)
    buildHandle()
    buildMenu()
    if (desktopRole) {
        $.NSNotificationCenter.defaultCenter.addObserverSelectorNameObject(
            strip, "sleep:", $.NSApplicationWillTerminateNotification, $())
    }
    gestureWatch = $.NSTimer.scheduledTimerWithTimeIntervalTargetSelectorUserInfoRepeats(
        1,strip,"gestureSync:",null,true)
    $.NSNotificationCenter.defaultCenter.addObserverSelectorNameObject(strip, "changed:",
        $.NSApplicationDidChangeScreenParametersNotification, $())
    var wc = workspace.notificationCenter
    wc.addObserverSelectorNameObject(strip, "closeLibrary:", $.NSWorkspaceActiveSpaceDidChangeNotification, $())
    wc.addObserverSelectorNameObject(strip, "wake:", $.NSWorkspaceScreensDidWakeNotification, $())
    wc.addObserverSelectorNameObject(strip, "sleep:", $.NSWorkspaceScreensDidSleepNotification, $())
    wc.addObserverSelectorNameObject(strip, "sleep:", $.NSWorkspaceWillSleepNotification, $())
    wc.addObserverSelectorNameObject(strip, "wake:", $.NSWorkspaceDidWakeNotification, $())
    wc.addObserverSelectorNameObject(strip, "frontChanged:", $.NSWorkspaceDidActivateApplicationNotification, $())
    var nc = $.NSDistributedNotificationCenter.defaultCenter
    var commands={library:"library:",desktop:"goDesktop:",rotation:"rotate:",keyboard:"controlKeys:",pinyin:"controlPinyin:"}
    Object.keys(commands).forEach(function(key) {
        nc.addObserverSelectorNameObject(strip,commands[key],$("local.y700guide.quick."+key),$("Y700Quick"))
    })
    var scaleNames=["local.y700guide.scale.200","local.y700guide.scale.225","local.y700guide.scale.250"]
    var scaleSelectors=["scale200:","scale225:","scale250:"]
    scaleNames.forEach(function(name,i) {
        nc.addObserverSelectorNameObject(strip,scaleSelectors[i],$(name),$("Y700Gestures"))
    })
    nc.addObserverSelectorNameObject(strip, "session:", $("com.apple.screenIsLocked"), $())
    nc.addObserverSelectorNameObject(strip, "session:", $("com.apple.screenIsUnlocked"), $())
    if ($.CGDisplayIsAsleep($.CGMainDisplayID())) {
        suspendStrip()
    } else {
        changed()
        strip.performSelectorWithObjectAfterDelay("startKeyboard:", $(), 1)
    }
    if (!Number($.NSRunningApplication.runningApplicationsWithBundleIdentifier("org.elden.EldenCenter").count))
        openPath("/Applications/EldenCenter.app")
}

function panelVisible(pid) {
    // Only unwrap the keyboard's windows. Exclude the lock pill and status item.
    var list = ObjC.castRefToObject($.CGWindowListCopyWindowInfo(17, 0))
    if (!list || Number(list.count) === 0) return null
    for (var i = 0; i < list.count; i++) {
        var row = list.objectAtIndex(i)
        if (Number(ObjC.unwrap(row.objectForKey($("kCGWindowOwnerPID")))) !== pid) continue
        var item = ObjC.deepUnwrap(row)
        if (item.kCGWindowAlpha === 0 || !item.kCGWindowBounds) continue
        if (item.kCGWindowBounds.Width >= 400 && item.kCGWindowBounds.Height >= 150 &&
            item.kCGWindowLayer === $.CGWindowLevelForKey($.kCGAssistiveTechHighWindowLevelKey)) return true
    }
    return false
}


var stage = (function(){
var panel, actions, clock, titleLine, followButton
var sleeping = false, bottom = false, shown = false
var workspace = $.NSWorkspace.sharedWorkspace

function visibleArea() {
    var screens = $.NSScreen.screens
    if (Number(screens.count) !== 1) return null
    var screen = screens.firstObject
    var id = ObjC.unwrap(screen.deviceDescription.objectForKey($("NSScreenNumber")))
    if (!$.CGDisplayIsBuiltin(id)) return null
    var v = screen.visibleFrame
    return {left:v.origin.x, top:screen.frame.size.height-v.origin.y-v.size.height,
        bottom:v.origin.y, width:v.size.width, height:v.size.height}
}

function locked() {
    try {
        var s = ObjC.deepUnwrap(ObjC.castRefToObject($.CGSessionCopyCurrentDictionary()))
        return !s || !(s.kCGSSessionOnConsoleKey || s.kCGSessionOnConsoleKey) ||
            !(s.kCGSessionLoginDoneKey || s.kCGSSessionLoginDoneKey) || !!s.CGSSessionScreenIsLocked
    } catch (e) {return true}
}

function keyboardBounds() {
    var apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier("org.elden.EldenCenter")
    if (Number(apps.count) !== 1) return null
    var pid = Number(apps.firstObject.processIdentifier)
    var list = ObjC.castRefToObject($.CGWindowListCopyWindowInfo(17,0))
    if (!list) return null
    var layer = $.CGWindowLevelForKey($.kCGAssistiveTechHighWindowLevelKey)
    for (var i = 0; i < list.count; i++) {
        var row = list.objectAtIndex(i)
        if (Number(ObjC.unwrap(row.objectForKey($("kCGWindowOwnerPID")))) !== pid) continue
        var item = ObjC.deepUnwrap(row)
        var b = item.kCGWindowBounds
        if (item.kCGWindowAlpha === 0 || item.kCGWindowLayer !== layer || !b) continue
        if (b.Width >= 400 && b.Height >= 150) return b
    }
    return null
}

// AX and Quartz both measure down from the top edge on the single built-in display.
function availableArea(a, b) {
    if (!b) return null
    var right = a.left + a.width, end = a.top + a.height
    if (b.X >= right || b.Y >= end || b.X+b.Width <= a.left || b.Y+b.Height <= a.top) return null
    var gap = 16
    var x = Math.ceil(b.X+b.Width+gap), y = Math.ceil(b.Y+b.Height+gap)
    var choices = [
        {left:a.left,top:a.top,width:a.width,height:Math.floor(b.Y-a.top-gap)},
        {left:a.left,top:y,width:a.width,height:end-y},
        {left:a.left,top:a.top,width:Math.floor(b.X-a.left-gap),height:a.height},
        {left:x,top:a.top,width:right-x,height:a.height}
    ]
    var best = null
    choices.forEach(function(c) {
        if (c.width < 320 || c.height < 200) return
        if (!best || c.width*c.height > best.width*best.height) best = c
    })
    return best
}

// Compact controls stay in a non-activating panel, leaving the insertion point in the app.
var compact = false, fullControls = [], miniControls = [], miniPosition = false
function toggleCompact() {
    if (sleeping || locked() || !visibleArea() || preview) return
    compact = !compact
    fullControls.forEach(function(view){view.hidden = compact})
    miniControls.forEach(function(view){view.hidden = !compact})
    panel.setContentSize(compact ? $.NSMakeSize(149,52) : $.NSMakeSize(396,472))
    panel.movableByWindowBackground = compact
    miniPosition = false
    layout()
}

function toggleKeyboard() {
    if (sleeping || locked() || !visibleArea() || preview) return
    var id = "org.elden.EldenCenter"
    var apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(id)
    if (Number(apps.count) === 1) {
        $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately(
            $("org.elden.EldenKeyboard.toggle"), $("Y700Tablet"), $.NSDictionary.dictionary, true)
        return
    }
    keyboard(true)
}

// Derive point sizes from the TB322FC board's scale-resolutions table.
var preview = null, scaleButtons = []
var presets = [200,225,250], captions = ["2× 空间","2.25× 均衡","2.5× 大字"]
function scaleSize(percent,wide) {
    var w = Math.round(304000/percent), h = Math.round(190400/percent)
    return wide ? [w,h] : [h,w]
}

function displayID() {
    var d = $.CGMainDisplayID(), n = Ref()
    if ($.CGGetOnlineDisplayList(0,null,n) !== 0 || Number(n[0]) !== 1 ||
        !$.CGDisplayIsBuiltin(d) || Number($.CGDisplayVendorNumber(d)) !== 1552 ||
        Number($.CGDisplayModelNumber(d)) !== 34640 || $.CGDisplayIsAsleep(d))
        throw Error("请使用四代单内屏")
    return d
}

function describeMode(ref) {
    var w = Number($.CGDisplayModeGetWidth(ref)), h = Number($.CGDisplayModeGetHeight(ref))
    return {ref:ref,w:w,h:h,hz:Number($.CGDisplayModeGetRefreshRate(ref)),
        retina:Number($.CGDisplayModeGetPixelWidth(ref)) === w*2 &&
               Number($.CGDisplayModeGetPixelHeight(ref)) === h*2}
}

function sameMode(a,b) {
    return a.retina && b.retina && a.w === b.w && a.h === b.h && Math.abs(a.hz-b.hz)<0.1
}

function findMode(d,current,percent) {
    var wide = current.w > current.h
    var size = scaleSize(percent,wide)
    var alternate = null
    var options = $.NSMutableDictionary.dictionary
    options.setObjectForKey($(true),ObjC.castRefToObject($.kCGDisplayShowDuplicateLowResolutionModes))
    // JXA bridges these objects directly. A generic Ref loses the CoreGraphics type.
    var list = ObjC.castRefToObject($.CGDisplayCopyAllDisplayModes(d,options))
    for (var i=0; i<Number(list.count); i++) {
        var m = describeMode(list.objectAtIndex(i))
        if (!m.retina || Math.abs(m.hz-current.hz) >= 0.1) continue
        if (m.w === size[0] && m.h === size[1]) return m
        // displayID restricts this to TB322FC. Its 120 Hz mode rounds up by one point.
        if (percent === 250 && m.w === (wide ? 1217 : 762) && m.h === (wide ? 762 : 1217))
            alternate = m
    }
    return alternate
}

function setMode(d,mode) {
    var config = Ref()
    if (displayID() !== d || $.CGBeginDisplayConfiguration(config) !== 0) throw Error("显示器状态变化")
    if ($.CGConfigureDisplayWithDisplayMode(config[0],d,mode.ref,null) !== 0) {
        $.CGCancelDisplayConfiguration(config[0])
        throw Error("设置失败")
    }
    if ($.CGCompleteDisplayConfiguration(config[0],$.kCGConfigureForSession) !== 0)
        throw Error("切换失败")
}

function finishPreview(keep) {
    if (!preview) return
    var trial = preview
    try {
        if (displayID() !== trial.id) throw Error("显示设备已切换")
        var current = describeMode($.CGDisplayCopyDisplayMode(trial.id))
        if (!current.w || !current.h) throw Error("内屏模式暂不可用")
        if (sameMode(current,trial.old)) {
            titleLine.stringValue = "已恢复原缩放"
        } else if (!sameMode(current,trial.target)) {
            titleLine.stringValue = "显示状态已变化，请在显示器设置中确认"
        } else if (keep && !trial.restorePending) {
            titleLine.stringValue = "当前登录期间保留 " + trial.label
        } else {
            setMode(trial.id,trial.old)
            if (!sameMode(describeMode($.CGDisplayCopyDisplayMode(trial.id)),trial.old)) throw Error("未恢复")
            titleLine.stringValue = "已恢复原缩放"
        }
        preview = null
        scaleButtons.forEach(function(b,i){b.title=captions[i]; b.enabled=true})
    } catch(e) {
        // Sleep or hotplug can temporarily prevent access to the original panel.
        trial.restorePending = true
        scaleButtons[0].title = "等待还原"
        scaleButtons[0].enabled = false
        scaleButtons[1].title = "重试还原"
        scaleButtons[2].title = captions[2]
        titleLine.stringValue = "等待内屏恢复后还原缩放"
    }
    reportScale()
}

function retryScaleRestore() {
    if (preview && preview.restorePending && !sleeping && !locked()) finishPreview(false)
}

function checkPreview() {
    if (!preview || preview.restorePending) return
    var remaining = Math.ceil((preview.until-Date.now())/1000)
    if (remaining <= 0 || sleeping || locked()) return finishPreview(false)
    titleLine.stringValue = preview.label + "  ·  " + remaining + " 秒后自动还原"
}

function chooseScale(sender) {
    if (sleeping || locked() || !visibleArea()) return
    var index = Number(sender.tag)
    if (preview) return finishPreview(index === 0 && Date.now() < preview.until)
    try {
        var d = displayID()
        var old = describeMode($.CGDisplayCopyDisplayMode(d))
        if (!old.retina) {
            titleLine.stringValue = "请先在显示器设置选 HiDPI 模式"
            return
        }
        var target = findMode(d,old,presets[index])
        if (!target) {
            titleLine.stringValue = "缺少同刷新率档位，请点“显示器”"
            return
        }
        if (sameMode(old,target)) {
            titleLine.stringValue = "当前已是 " + captions[index]
            return
        }
        if (locked() || !sameMode(old,describeMode($.CGDisplayCopyDisplayMode(d)))) return
        pausePair()
        setMode(d,target)
        preview = {id:d,old:old,target:target,label:captions[index],until:Date.now()+15000}
        scaleButtons[0].title = "保留"
        scaleButtons[1].title = "还原"
        scaleButtons[2].title = "试用中"
        scaleButtons[2].enabled = false
        checkPreview()
    } catch(e) {titleLine.stringValue = "切换未确认，请点“显示器”检查"}
}

function requestScale(index) {
    index = Number(index)
    if (sleeping || locked() || !visibleArea() || !(index >= 0 && index < presets.length)) return false
    if (!enabled) {
        toggle()
        if (!enabled) return false
    }
    if (compact) toggleCompact()
    if (!layout()) return false
    if (!preview) chooseScale({tag:index})
    update()
    reportScale()
    return true
}

function reportScale() {
    var info = $.NSMutableDictionary.dictionary
    info.setObjectForKey(titleLine.stringValue, $("message"))
    $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately(
        $("local.y700guide.scale.ack"), $("Y700Tablet"), info, true)
}

function hidePanel() {
    if (preview && !preview.restorePending) finishPreview(false)
    if (shown) panel.orderOut(null)
    shown = false
    stableTicks = 0
}

function layout() {
    var area = visibleArea()
    if (!enabled || sleeping || !area || locked() || area.width < 420 || area.height < panel.frame.size.height+12) {
        hidePanel()
        return null
    }
    var h = panel.frame.size.height, w = panel.frame.size.width
    var x = area.left+area.width-w-12
    var y = area.bottom+Math.min(area.height-h-6,bottom ? 34 : area.height-h-10)
    var origin = panel.frame.origin
    if (compact && miniPosition) {
        x = Math.max(area.left,Math.min(origin.x,area.left+area.width-w))
        y = Math.max(area.bottom,Math.min(origin.y,area.bottom+area.height-h))
    }
    if (compact) miniPosition = true
    if (origin.x !== x || origin.y !== y) panel.setFrameOrigin($.NSMakePoint(x,y))
    if (!shown) panel.orderFrontRegardless
    shown = true
    return area
}

function update() {
    if (!enabled) return
    var area = layout()
    if (!area) return
    if (preview) return checkPreview()
    showRotation()
    refreshStage()
    checkPair(area)
}

// One preference, owned only until a second tap or an external change.
var stageButton, previousMode, writtenMode, nativeMode, nextRead = 0
var recent = [], recentButtons = []
function stageMode() {
    var domain = $.NSUserDefaults.standardUserDefaults.persistentDomainForName("com.apple.WindowManager")
    if (!domain || domain.isNil()) return "absent"
    var raw = ObjC.unwrap(domain.objectForKey("GloballyEnabled"))
    if (raw === undefined || raw === null) return "absent"
    if (raw === true || raw === 1) return "on"
    if (raw === false || raw === 0) return "off"
    throw Error("未知台前调度设置")
}

function readStage() {
    var mode = stageMode()
    if (mode !== writtenMode) writtenMode = null
    if (mode === "on" && tracking) {
        pausePair()
        titleLine.stringValue = "台前调度已开启，双窗跟随已暂停"
    }
    nativeMode = mode
    stageButton.title = mode === "on" ? "关闭台前调度" : "开启台前调度"
}

function writeStage(mode) {
    var app = Application.currentApplication()
    app.includeStandardAdditions = true
    var key = "com.apple.WindowManager GloballyEnabled"
    var command = mode === "absent" ? "delete "+key :
        "write "+key+" -bool "+(mode === "on" ? "true" : "false")
    app.doShellScript("/usr/bin/defaults "+command)
}

function toggleStage() {
    if (preview || sleeping || locked() || !visibleArea()) return
    try {
        readStage()
        var restoring = writtenMode === nativeMode
        var desired = restoring ? previousMode : nativeMode === "on" ? "off" : "on"
        var before = nativeMode
        pausePair()
        if (locked() || stageMode() !== before) return
        writeStage(desired)
        previousMode = before
        writtenMode = restoring ? null : desired
        nextRead = 0
        titleLine.stringValue = "已请求切换，若未生效请用控制中心"
    } catch (e) {titleLine.stringValue = "请在控制中心切换台前调度"}
}

function refreshStage() {
    if (Date.now() >= nextRead) {
        nextRead = Date.now()+2000
        try {readStage()} catch(e) {
            stageButton.title = "台前调度"
            nativeMode = "unknown"
            if (tracking) pausePair()
        }
    }
    var app = workspace.frontmostApplication
    remember(app)
    var targets = recent.filter(function(a){
        return !a.isTerminated && (!app || Number(a.processIdentifier) !== Number(app.processIdentifier))
    })
    recentButtons.forEach(function(button,i){
        var target = targets[i]
        var pid = target ? Number(target.processIdentifier) : 0
        if (Number(button.tag) === pid && !!button.enabled === !!target) return
        button.enabled = !!target
        setGroup(button,target ? ObjC.unwrap(target.localizedName) : "—",target ? target.icon : null)
        button.tag = pid
    })
}

function remember(app) {
    if (app && Number(app.activationPolicy) === 0 && !app.isTerminated) {
        var id = ObjC.unwrap(app.bundleIdentifier)
        if (id && id !== "org.elden.EldenCenter" && id !== "com.apple.loginwindow" &&
            id !== "com.apple.systempreferences") {
            recent = [app].concat(recent.filter(function(a){
                return !a.isTerminated && Number(a.processIdentifier) !== Number(app.processIdentifier)
            })).slice(0,4)
        }
    }
}

function switchRecent(sender) {
    if (sleeping || locked() || !visibleArea()) return
    var app = recent.filter(function(a){return Number(a.processIdentifier) === Number(sender.tag)})[0]
    if (app && !app.isTerminated && !locked()) app.activateWithOptions(2)
}

function desktopSettings() {
    if (sleeping || locked()) return
    workspace.openURL($.NSURL.URLWithString("x-apple.systempreferences:com.apple.Desktop-Settings.extension"))
}

// Re-read size after resizing. Some applications enforce a minimum width.
function target(kind, a, size) {
    var w = a.width, h = a.height
    if (kind === 1 || kind === 2) {
        if (w > h) w = Math.floor((w-8)/2)
        else h = Math.floor((h-8)/2)
    }
    if (kind === 3 || kind === 4) {
        w = Math.min(w,size[0])
        h = Math.min(h,size[1])
    }
    return [w,h]
}

function anchor(kind, a, actual) {
    var right = kind === 4 || (kind === 2 && a.width > a.height)
    var below = kind === 2 && a.width <= a.height
    return [Math.round(a.left+(right ? a.width-actual[0] : 0)),
        Math.round(a.top+(below && actual[1]<=a.height ? a.height-actual[1] : 0))]
}

var slots = [null,null], tracking = false, lastWide, stableTicks = 0

function canPlace(win) {
    return win.exists() && win.subrole() === "AXStandardWindow" &&
        win.attributes.byName("AXFullScreen").value() === false &&
        win.attributes.byName("AXMinimized").value() === false &&
        win.attributes.byName("AXPosition").settable() &&
        win.attributes.byName("AXSize").settable()
}

function pausePair() {
    tracking = false
    stableTicks = 0
    followButton.title = "跟随旋转"
}

function togglePair() {
    if (preview) return
    if (stageButton) {
        try { readStage() } catch(e) {nativeMode = "unknown"}
        if (nativeMode === "on" || nativeMode === "unknown") {
            pausePair()
            titleLine.stringValue = "请先在控制中心关闭台前调度"
            return
        }
    }
    if (tracking) {
        pausePair()
        titleLine.stringValue = "已暂停双窗跟随"
        return
    }
    if (!slots[0] || !slots[1] || slots[0].pid === slots[1].pid) {
        titleLine.stringValue = "请分别放入两个不同应用的单窗口"
        return
    }
    var area = visibleArea()
    if (!area || locked()) return
    lastWide = area.width > area.height
    tracking = true
    followButton.title = "暂停跟随"
    titleLine.stringValue = "双窗跟随已开启，转动平板试试"
}

function resolveSlot(slot) {
    var apps = Application("System Events").applicationProcesses.whose({unixId:slot.pid})()
    if (apps.length !== 1 || apps[0].windows.length !== 1 || !apps[0].visible()) throw Error("应用状态改变")
    var win = apps[0].windows[0]
    if (!canPlace(win) || win.name() !== slot.name) throw Error("窗口已变化")
    return win
}

function checkPair(area) {
    if (!tracking || !area) return
    var wide = area.width > area.height
    if (wide === lastWide) {stableTicks=0; return}
    if (++stableTicks < 2) return
    stableTicks = 0
    var saved = [], moved = 0
    try {
        var wins = slots.map(resolveSlot)
        saved = wins.map(function(win){return {size:win.size(),pos:win.position()}})
        var overlap = false
        wins.forEach(function(win,i) {
            var now = visibleArea()
            if (!now || now.width !== area.width || now.height !== area.height || locked()) throw Error("显示变化")
            var desired = target(i+1,area,saved[i].size)
            moved = i+1
            win.size = desired
            delay(0.09)
            var actual = win.size()
            if (actual[0]>desired[0]+2 || actual[1]>desired[1]+2) overlap=true
            var pos = anchor(i+1,area,actual)
            win.position = pos
            delay(0.07)
            var result = win.position()
            if (Math.abs(result[0]-pos[0])>3 || Math.abs(result[1]-pos[1])>3) overlap=true
        })
        lastWide = wide
        titleLine.stringValue = overlap ? "应用限制尺寸或位置，窗口可能重叠" : wide ? "双窗已左右并排" : "双窗已上下排列"
    } catch(e) {
        pausePair()
        var recovered = true
        for (var j=moved-1;j>=0;j--) {
            try {
                if (locked()) throw Error("已锁定")
                var prior = resolveSlot(slots[j])
                prior.size=saved[j].size
                prior.position=saved[j].pos
            } catch (restoreError) {recovered=false}
        }
        titleLine.stringValue = recovered ? "跟随暂停，请重新选择两个单窗口" : "跟随暂停，请检查窗口位置"
    }
}

function moveWindow(sender) {
    var kind = Number(sender.tag), area = visibleArea()
    if (preview || !area || locked() || sleeping) return
    var front = workspace.frontmostApplication
    var pid = Number(front.processIdentifier)
    try {
        // Steam's frontmost process in System Events can be the launcher, not the window owner.
        var apps = Application("System Events").applicationProcesses.whose({unixId:pid})()
        if (apps.length !== 1 || apps[0].unixId() !== pid ||
            Number(workspace.frontmostApplication.processIdentifier) !== pid) {
            titleLine.stringValue = "前台已变化，请重新点选目标窗口"
            return
        }
        var win = apps[0].windows[0]
        if (!canPlace(win)) {
            titleLine.stringValue = "请先选中可调整大小的普通窗口"
            return
        }
        if (kind === 6) {
            var bounds = keyboardBounds()
            if (!bounds) {
                titleLine.stringValue = "请先调出四代的悬浮键盘"
                return
            }
            area = availableArea(area,bounds)
            if (!area) {
                titleLine.stringValue = "空间不足，请把键盘拖到屏幕边缘"
                return
            }
        }
        pausePair()
        slots = slots.map(function(slot){return slot && slot.pid===pid ? null : slot})
        var size = win.size()
        var wanted = target(kind,area,size)
        if (Number(workspace.frontmostApplication.processIdentifier) !== pid || locked()) return
        if (wanted[0] !== size[0] || wanted[1] !== size[1]) win.size = wanted
        delay(0.09)
        if (Number(workspace.frontmostApplication.processIdentifier) !== pid || locked()) return
        var actual = win.size()
        var pos = anchor(kind,area,actual)
        win.position = pos
        delay(0.07)
        var result = win.position()
        if (kind <= 2) {
            slots[kind-1] = apps[0].windows.length === 1 ? {pid:pid,name:win.name()} : null
        }
        if (kind === 6 && (actual[0] > area.width || actual[1] > area.height))
            titleLine.stringValue = "应用最小尺寸过大，请移动键盘"
        else if (Math.abs(result[0]-pos[0]) > 3 || Math.abs(result[1]-pos[1]) > 3)
            titleLine.stringValue = "应用限制了位置，请试另一侧"
        else if (actual[0] > area.width) titleLine.stringValue = "窗口过宽，可切换露左或露右"
        else if (actual[0] > wanted[0]+2 || actual[1] > wanted[1]+2)
            titleLine.stringValue = "已靠边，应用限制了最小尺寸"
        else titleLine.stringValue = "已调整  ·  " + actual.join(" × ")
    } catch (e) {
        if (/辅助访问|assistive access|accessibility/i.test(String(e))) {
            titleLine.stringValue = "请允许 osascript 控制 " + ObjC.unwrap(front.localizedName)
        } else if (e.number === -1743) {
            titleLine.stringValue = "请在自动化中允许控制“系统事件”"
        } else {
            titleLine.stringValue = "无法调整窗口，请检查窗口状态和权限"
        }
    }
}

function method(fn) {return {types:["void",["id"]],implementation:fn}}
ObjC.registerSubclass({
    name:"JLStageActions",superclass:"NSObject",methods:{
        "pinyin:":method(pinyin.toggle),
        "colors:":method(openColors),
        "rotate:":method(toggleRotation),
        "tick:":method(update), "place:":method(moveWindow),
        "away:":method(function(){sleeping=true; recent=[]; hidePanel()}),
        "back:":method(function(){sleeping=false; retryScaleRestore(); layout()}),
        "side:":method(function(){bottom=!bottom; layout()}),
        "pair:":method(togglePair),
        "compact:":method(toggleCompact),
        "keyboard:":method(toggleKeyboard),
        "scale:":method(chooseScale),
        "display:":method(function(){
            if (!sleeping && !locked() && !preview)
                workspace.openURL($.NSURL.URLWithString("x-apple.systempreferences:com.apple.Displays-Settings.extension"))
        }),
        "nativeStage:":method(toggleStage),
        "recent:":method(switchRecent),
        "desktopSettings:":method(desktopSettings),
        "quit:":method(closePanel)
    }
})

function field(x,y,size,color,width,text) {
    var item = $.NSTextField.labelWithString(text)
    item.frame = $.NSMakeRect(x,y,width,25)
    item.font = $.NSFont.systemFontOfSize(size)
    item.textColor = color
    item.lineBreakMode = 4
    panel.contentView.addSubview(item)
    return item
}

function button(title,x,y,w,action,tag,icon) {
    var b = glassButton(panel.contentView,actions,title,action,x,y,w,42,icon)
    b.tag = tag || 0
    return b
}

function createPanel() {
    actions = $.JLStageActions.alloc.init
    if (!visibleArea()) throw Error("请在 Y700 内屏单屏下运行")
    var box = $.NSMakeRect(0,0,396,472)
    panel = $.NSPanel.alloc.initWithContentRectStyleMaskBackingDefer(box,128,2,false)
    panel.hidesOnDeactivate = false
    panel.level = 25
    panel.collectionBehavior = 1 | 64 | 256
    glassWindow(panel,23)
    var muted = rgba(0.72,0.82,0.94,1)
    field(18,432,19,$.NSColor.whiteColor,180,"手势与窗口")
    button("换边",206,420,70,"side:")
    button("",284,420,44,"compact:",0,"arrow.down.right.and.arrow.up.left").toolTip = "收成小条"
    button("",336,420,44,"quit:",0,"xmark").toolTip = "关闭"
    titleLine = field(18,391,13,muted,366,"先选应用，再点左 / 上或右 / 下")
    var titles = ["左 / 上","右 / 下","露左","露右","铺满"]
    titles.forEach(function(name,i){
        button(name,16+i*74,345,68,"place:",i+1)
    })
    followButton = button("跟随旋转",16,295,116,"pair:")
    button("避开键盘",140,295,116,"place:",6)
    stageButton = button("台前调度",264,295,116,"nativeStage:")
    field(18,259,13,muted,320,"最近应用")
    for (var n=0; n<3; n++) recentButtons.push(button("—",16+n*124,214,116,"recent:"))
    field(18,178,13,muted,320,"显示与缩放")
    captions.forEach(function(title,i){
        scaleButtons.push(button(title,16+i*124,134,116,"scale:",i))
    })
    rotationButton = button("自动旋转",16,84,116,"rotate:",0,"lock.rotation")
    button("色彩",140,84,116,"colors:",0,"circle.lefthalf.filled")
    button("显示器",264,84,116,"display:",0,"display")
    button("悬浮键盘",16,20,116,"keyboard:",0,"keyboard")
    button("中文全拼",140,20,116,"pinyin:",0,"character.bubble")
    button("程序坞",264,20,116,"desktopSettings:",0,"dock.rectangle")
    var views = panel.contentView.subviews
    var count = Number(views.count)
    for (var k=1; k<count; k++) fullControls.push(views.objectAtIndex(k))
    button("键盘",22,5,66,"keyboard:")
    button("展开",94,5,50,"compact:")
    views = panel.contentView.subviews
    for (var j=count; j<Number(views.count); j++) miniControls.push(views.objectAtIndex(j))
    miniControls.forEach(function(view){view.hidden=true})
    var nc = workspace.notificationCenter
    nc.addObserverSelectorNameObject(actions,"away:",$.NSWorkspaceScreensDidSleepNotification,$())
    nc.addObserverSelectorNameObject(actions,"back:",$.NSWorkspaceScreensDidWakeNotification,$())
    update()
}

var enabled = false
function closePanel() {
    if (!panel) return
    enabled = false
    if (clock) clock.invalidate
    clock = null
    pausePair()
    slots = [null,null]
    hidePanel()
    reveal()
}
function toggle() {
    if (enabled) return closePanel()
    if (locked() || !visibleArea()) return
    enabled = true
    reveal()
    if (!panel) createPanel()
    if (!clock) clock = $.NSTimer.scheduledTimerWithTimeIntervalTargetSelectorUserInfoRepeats(
        1,actions,"tick:",null,true)
    if (preview) retryScaleRestore()
    else titleLine.stringValue = "先选应用，再点左 / 上或右 / 下"
    update()
}
function busy() {
    if (enabled && (tracking || preview)) return true
    try {return stageMode() === "on"} catch (e) {return true}
}
return {toggle:toggle,remember:remember,busy:busy,keyboard:toggleKeyboard,isOpen:function(){return enabled},
    requestScale:requestScale,retryScaleRestore:retryScaleRestore,reset:function(){ recent=[]; closePanel() }}

})()
