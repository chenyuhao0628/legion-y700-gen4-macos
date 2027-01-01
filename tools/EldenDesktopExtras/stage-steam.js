// SPDX-License-Identifier: BSD-2-Clause-Patent
ObjC.import("AppKit")
var ws=$.NSWorkspace.sharedWorkspace
var app=$.NSApplication.sharedApplication
var win,listener,watch,lastID='',wasSteam=false
var steam="com.valvesoftware.steam",helper=steam+".helper"
function client(){
    var list=$.NSRunningApplication.runningApplicationsWithBundleIdentifier(steam)
    for(var i=0;i<Number(list.count);i++){
        var candidate=list.objectAtIndex(i)
        if(Number(candidate.activationPolicy)===0 && !candidate.isTerminated)return candidate
    }
    return null
}
function frontID(){
    var a=ws.frontmostApplication
    return a && !a.isNil() ? a.bundleIdentifier.js : ""
}
function enabled(){
    var d=$.NSUserDefaults.standardUserDefaults.persistentDomainForName("com.apple.WindowManager")
    return d && !d.isNil() && ObjC.unwrap(d.objectForKey("GloballyEnabled"))
}
function switchWindow(){
    var id=frontID()
    if(!id || id===lastID || !win || !enabled() || Number($.NSScreen.screens.count)!==1)return
    var main=client()
    if(!main || frontID()!==id)return
    lastID=id
    if(id===$.NSBundle.mainBundle.bundleIdentifier.js){
        wasSteam=true
        var child=$.NSRunningApplication.runningApplicationsWithBundleIdentifier(helper).firstObject
        if(main.hidden) main.unhide
        if(child && !child.isNil()) child.activateWithOptions(2)
        else main.activateWithOptions(2)
    }else if(id===helper || id===steam){
        // Steam Helper is an accessory. Activate a regular window to switch stages.
        if(!wasSteam){
            wasSteam=true
            win.makeKeyAndOrderFront(null)
            app.activateIgnoringOtherApps(true)
        }
    }else if(wasSteam && Number(ws.frontmostApplication.activationPolicy)===0){
        wasSteam=false
        if(!main.hidden)main.hide
    }
}
ObjC.registerSubclass({name:"StageListener",superclass:"NSObject",methods:{
    "switched:":{types:["void",["id"]],implementation:switchWindow}
}})
function run(){
    var id=frontID()
    if((id!==steam && id!==helper) || !enabled() || !client() || Number($.NSScreen.screens.count)!==1){
        app.terminate(null)
        return
    }
    app.setActivationPolicy(0)
    var f=$.NSScreen.mainScreen.visibleFrame
    var gutter=Math.max(126,Math.round(f.size.width*.136))
    var r=$.NSMakeRect(gutter,f.origin.y,f.size.width-gutter,f.size.height-32)
    win=$.NSWindow.alloc.initWithContentRectStyleMaskBackingDefer(r,15,2,false)
    win.title="Steam"
    win.collectionBehavior=128
    win.hasShadow=false
    win.releasedWhenClosed=false
    win.backgroundColor=$.NSColor.colorWithSRGBRedGreenBlueAlpha(.09,.13,.17,1)
    var icon=$.NSImageView.alloc.initWithFrame($.NSMakeRect(0,0,r.size.width,r.size.height))
    icon.image=$.NSWorkspace.sharedWorkspace.iconForFile("/Applications/Steam.app")
    icon.image.size=$.NSMakeSize(300,300)
    icon.autoresizingMask=18
    win.contentView.addSubview(icon)
    id=frontID()
    if(id!==steam && id!==helper){
        app.terminate(null)
        return
    }
    listener=$.StageListener.alloc.init
    watch=$.NSTimer.scheduledTimerWithTimeIntervalTargetSelectorUserInfoRepeats(.08,listener,"switched:",null,true)
    wasSteam=true
    win.makeKeyAndOrderFront(null)
    app.activateIgnoringOtherApps(true)
    switchWindow()
}
function idle(){
    var main=client()
    var owner=$.NSBundle.mainBundle.bundleIdentifier.js==="org.elden.desktop.steamstage" ? "org.elden.desktop.windows" : "local.y700guide.fullscreen"
    var controllers=$.NSRunningApplication.runningApplicationsWithBundleIdentifier(owner)
    var prefs=$.NSUserDefaults.standardUserDefaults.persistentDomainForName(owner)
    var paused=prefs && !prefs.isNil() && ObjC.unwrap(prefs.objectForKey("PauseAutomatic"))
    if(!main || !enabled() || !win || !win.isVisible || !Number(controllers.count) || paused ||
       Number($.NSScreen.screens.count)!==1)
        app.terminate(null)
    return 1
}
