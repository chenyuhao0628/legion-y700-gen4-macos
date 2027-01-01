// SPDX-License-Identifier: BSD-2-Clause-Patent
ObjC.import("AppKit")
ObjC.import("ApplicationServices")
ObjC.import("CoreGraphics")
ObjC.import("CoreFoundation")

var workspace=$.NSWorkspace.sharedWorkspace
var observer, statusItem, automatic, statusLine
var pending, target, verification, attempts=0, handled={}
var stageAtSwitch=false, pressWaits=0
var lastFront=0, steamLaunch=0
var steamID="com.valvesoftware.steam", steamHelper=steamID+".helper"
var steamStage=typeof eldenRole === "undefined" ? "local.y700guide.steamstage" : "org.elden.desktop.steamstage"
var prefs=$.NSUserDefaults.standardUserDefaults
var blocked=["com.apple.finder","com.apple.systempreferences","com.apple.loginwindow",
    "com.apple.dock","com.apple.MissionControl","com.apple.ScreenSaver.Engine","com.apple.Terminal"]
function locked(){
    try{
        var info=ObjC.deepUnwrap(ObjC.castRefToObject($.CGSessionCopyCurrentDictionary()))
        return !(info.kCGSSessionOnConsoleKey || info.kCGSessionOnConsoleKey) ||
            !(info.kCGSessionLoginDoneKey || info.kCGSSessionLoginDoneKey) ||
            !!info.CGSSessionScreenIsLocked || $.CGDisplayIsAsleep($.CGMainDisplayID())
    }catch(e){return true}
}
function readAX(element,attr){
    var out=Ref()
    var err=$.AXUIElementCopyAttributeValue(element,$(attr),out)
    if(err===-25211) throw Error("需要允许控制此 App")
    if(err!==0) return null
    return ObjC.castRefToObject(out[0])
}
function bringSettings(){
    if(locked()) return
    var options=$.NSMutableDictionary.alloc.init
    options.setObjectForKey($(true),$("AXTrustedCheckOptionPrompt"))
    $.AXIsProcessTrustedWithOptions(options)
    workspace.openURL($.NSURL.URLWithString("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"))
}
function schedule(delay){
    pending=$.NSTimer.scheduledTimerWithTimeIntervalTargetSelectorUserInfoRepeats(
        delay,observer,"attempt:",null,false)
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

function maximizeInStage(){
    try {
        var path = ObjC.unwrap($.NSHomeDirectory()) + "/Library/Application Support/EldenDesktopExtras/preferences.json"
        if (!$.NSFileManager.defaultManager.fileExistsAtPath(path)) return true
        var content = $.NSString.stringWithContentsOfFileEncodingError(path, $.NSUTF8StringEncoding, null)
        return JSON.parse(ObjC.unwrap(content)).autoMaximize !== false
    } catch (error) {
        return false
    }
}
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
function report(message){
    statusLine.title=message
    prefs.setObjectForKey($(message),"LastResult")
}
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
function ensureSteamStage(){
    if(Number($.NSRunningApplication.runningApplicationsWithBundleIdentifier(steamStage).count))return
    if(Date.now()-steamLaunch<2500)return
    steamLaunch=Date.now()
    var path=$.NSBundle.mainBundle.bundlePath.js+"/Contents/Helpers/Steam.app"
    // Launch without focus. The helper checks the active app again after startup.
    workspace.launchApplicationAtURLOptionsConfigurationError(
        $.NSURL.fileURLWithPath(path),$.NSWorkspaceLaunchWithoutActivation,$.NSDictionary.alloc.init,null)
}
function activate(){
    stop()
    var app=workspace.frontmostApplication
    lastFront=app ? Number(app.processIdentifier) : 0
    if(!automatic.state || !app || locked()) return
    var stage=stageEnabled(),id=ObjC.unwrap(app.bundleIdentifier)
    if(stage && !maximizeInStage()) return report("台前调度自动最大化已关闭")
    if(stage && (id===steamHelper || id===steamID)) {
        if(Number($.NSScreen.screens.count)!==1)return
    }else if(!eligible(app))return
    if(!stage && handled[Number(app.processIdentifier)]) return
    report("正在检查主窗口")
    attempts=0
    pressWaits=0
    stageAtSwitch=stage
    target=app
    schedule(stage ? 0.035 : 0.8)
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
    if(!automatic.state || !sameTarget()) return
    var pid=Number(target.processIdentifier)
    try{
        var inStage=stageEnabled()
        if(inStage!==stageAtSwitch || (inStage && !maximizeInStage()))return
        if(inStage && dragging()){
            if(!verification && pressWaits++<3)return schedule(0.06)
            return report("已保留手动操作")
        }
        var id=ObjC.unwrap(target.bundleIdentifier)
        if(inStage && (id===steamHelper || id===steamID)){
            ensureSteamStage()
            if(id===steamID)return report("等待 Steam 主窗口")
        }
        var app=$.AXUIElementCreateApplication(pid)
        $.AXUIElementSetMessagingTimeout(app,0.25)
        var win=readAX(app,"AXFocusedWindow")
        if(verification && (!win || !$.CFEqual(verification.win,win)))return
        if(!win) return retry()
        if(ObjC.unwrap(readAX(win,"AXSubrole") || $(""))!=="AXStandardWindow" ||
           ObjC.unwrap(readAX(win,"AXModal") || $(false)) ||
           ObjC.unwrap(readAX(win,"AXMinimized") || $(false))) return retry()
        var full=readAX(win,"AXFullScreen")
        if(!full && !(inStage && id===steamHelper)) return retry()
        if(full && ObjC.unwrap(full)){
            handled[pid]=true
            statusLine.title="窗口已全屏"
            return
        }
        if(inStage) return fitStage(app,win)
        var bounds=null
        var rows=ObjC.castRefToObject($.CGWindowListCopyWindowInfo(17,0))
        for(var i=0;i<Number(rows.count);i++){
            var row=rows.objectAtIndex(i)
            var owner=Number(ObjC.unwrap(row.objectForKey($("kCGWindowOwnerPID"))))
            if(owner!==pid) continue
            var meta=ObjC.deepUnwrap(row)
            if(meta.kCGWindowLayer!==0 || !meta.kCGWindowAlpha) continue
            bounds=meta.kCGWindowBounds
            break
        }
        if(!bounds || bounds.Width<480 || bounds.Height<340) return retry()
        if(!writable(win,"AXFullScreen")) return retry()
        var latest=readAX(app,"AXFocusedWindow")
        if(!latest || !$.CFEqual(latest,win) || !sameTarget() || stageEnabled()) return
        var rc=$.AXUIElementSetAttributeValue(win,$("AXFullScreen"),$(true))
        if(rc===0){
            handled[pid]=true
            statusLine.title="已请求全屏"
        }else statusLine.title="此窗口未允许全屏"
    }catch(error){
        report(error.message==="需要允许控制此 App" ? error.message : "无法读取此窗口")
    }
}
function toggle(){
    automatic.state=automatic.state ? 0 : 1
    prefs.setBoolForKey(!automatic.state,"PauseAutomatic")
    statusLine.title=automatic.state ? "等待切换应用" : "已暂停"
    if(automatic.state){handled={};activate()}
    else stop()
}
function action(fn){return {types:["void",["id"]],implementation:fn}}
ObjC.registerSubclass({name:"Y700FullScreenActions",superclass:"NSObject",methods:{
    "activate:":action(activate),"attempt:":action(attempt),"toggle:":action(toggle),
    "settings:":action(bringSettings),"stop:":action(stop),
    "openMenu:":action(function(){if (!locked()) statusItem.button.performClick(null)}),
    "finish:":action(function(){stop();$.NSApplication.sharedApplication.terminate(null)})
}})
function run(){
    var app=$.NSApplication.sharedApplication
    app.setActivationPolicy(1)
    observer=$.Y700FullScreenActions.alloc.init
    statusItem=$.NSStatusBar.systemStatusBar.statusItemWithLength(-1)
    statusItem.button.image=$.NSImage.imageWithSystemSymbolNameAccessibilityDescription(
        "arrow.up.left.and.arrow.down.right","Y700 窗口控制")
    var menu=$.NSMenu.alloc.initWithTitle("Y700 窗口控制")
    function item(title,selector){
        var entry=$.NSMenuItem.alloc.initWithTitleActionKeyEquivalent(title,selector,"")
        entry.target=observer
        menu.addItem(entry)
        return entry
    }
    statusLine=$.NSMenuItem.alloc.initWithTitleActionKeyEquivalent("等待切换应用",null,"")
    menu.addItem(statusLine)
    automatic=item("自动铺满 / 全屏","toggle:")
    automatic.state=prefs.boolForKey("PauseAutomatic") ? 0 : 1
    item("窗口控制授权…","settings:")
    if (typeof eldenRole === "undefined") item("退出窗口控制","finish:")
    else $.NSDistributedNotificationCenter.defaultCenter.addObserverSelectorNameObject(
        observer, "openMenu:", $("org.elden.desktop.reopen.windows"), $())
    statusItem.menu=menu
    var nc=workspace.notificationCenter
    nc.addObserverSelectorNameObject(observer,"activate:",$.NSWorkspaceDidActivateApplicationNotification,null)
    nc.addObserverSelectorNameObject(observer,"stop:",$.NSWorkspaceScreensDidSleepNotification,null)
    $.NSNotificationCenter.defaultCenter.addObserverSelectorNameObject(observer,"activate:",$.NSApplicationDidChangeScreenParametersNotification,null)
    if(!prefs.boolForKey("OpenedSettings")){
        prefs.setBoolForKey(true,"OpenedSettings")
        bringSettings()
    }else activate()
    prefs.setObjectForKey($("已启动"),"AgentState")
}
function reopen(){bringSettings()}
function idle(){
    var current=workspace.frontmostApplication
    if(current && Number(current.processIdentifier)!==lastFront) activate()
    return 1
}
