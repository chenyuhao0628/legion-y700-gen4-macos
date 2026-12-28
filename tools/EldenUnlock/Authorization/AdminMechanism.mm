// SPDX-License-Identifier: BSD-2-Clause-Patent
// Non-privileged Authorization Services UI. Only a successful daemon reply
// identifies a user. authd still evaluates the admin group on the user rule.
#import <AppKit/AppKit.h>
#import <Security/AuthorizationPlugin.h>
#include <libproc.h>
#include <initializer_list>
#include <sys/stat.h>
#include "AdminRights.h"

extern "C" NSView *EldenAdminView(NSString *,NSString *,NSString *,NSString *,void (^)(uint32_t));
extern "C" void EldenAdminCancel(NSString *,NSString *);
using namespace elden_admin;

@interface EldenAdminRequest : NSObject {
@public
    const AuthorizationCallbacks *api;
    AuthorizationEngineRef engine;
    NSString *right,*session,*title,*source;
    NSWindow *window;
    uid_t owner;
    pid_t creator;
    BOOL complete;
    double deadline;
}
@end

@implementation EldenAdminRequest
- (const AuthorizationValue *)hint:(const char *)key immutable:(BOOL)fixed {
    const AuthorizationValue *v=nullptr;
    OSStatus rc=fixed?api->GetImmutableHintValue(engine,key,&v):api->GetHintValue(engine,key,&v);
    return rc==0 && v && v->data?v:nullptr;
}
- (NSString *)text:(const char *)key {
    auto v=[self hint:key immutable:NO];
    if(!v || v->length>1024)return nil;
    return [[NSString alloc] initWithBytes:v->data length:v->length encoding:NSUTF8StringEncoding];
}
- (BOOL)eligible {
    for(const char *key:{"password-only","tid-prohibited","required-secure-token","required-user","rscuser"})
        if([self hint:key immutable:NO] || [self hint:key immutable:YES])return NO;
    for(const char *key:{"creator-apple-signed","client-apple-signed"}){
        auto v=[self hint:key immutable:YES];
        if(!v || v->length!=1 || !*(uint8_t *)v->data)return NO;
    }
    for(const char *key:{"password","ap-pam-service-name","sheet-uid","require-unlocked-kc"}){
        const AuthorizationValue *value=nullptr;
        AuthorizationContextFlags flags={};
        if(!api->GetContextValue(engine,key,&flags,&value) && value)return NO;
    }
    right=[self text:"authorize-right"];
    if(!right || ![[self text:"authorize-rule"] isEqual:branch(right,@"touch")] ||
       ![[self text:"require-user-in-group"] isEqual:@"admin"])return NO;
    auto pid=[self hint:"creator-pid" immutable:NO];
    if(!pid || pid->length!=sizeof creator)return NO;
    memcpy(&creator,pid->data,sizeof creator);
    struct stat console{};
    struct proc_bsdinfo info{};
    char path[PROC_PIDPATHINFO_MAXSIZE]{};
    if(creator<2 || proc_pidpath(creator,path,sizeof path)<=0 ||
       proc_pidinfo(creator,PROC_PIDTBSDINFO,0,&info,sizeof info)!=sizeof info ||
       stat("/dev/console",&console) || console.st_uid<501 || console.st_uid!=info.pbi_uid)return NO;
    owner=console.st_uid;
    source=[NSString stringWithUTF8String:path];
    if([right isEqual:testRight()] && [source isEqual:@"/usr/bin/security"]) {
        title=@"验证测试 · 不执行操作";
    } else {
        NSString *group=category(right);
        if(!eligibleOrigin(group,source))return NO;
        if([group isEqual:@"systemApps"]){
            auto client=[self hint:"client-pid" immutable:NO];
            if(!client || client->length!=sizeof creator || memcmp(client->data,&creator,sizeof creator))return NO;
            title=@"批准本次管理员请求";
        }
        else if([right isEqual:@"com.apple.backgroundtaskmanagement.manage-daemons"])title=@"批准后台项目更改";
        else if([right isEqual:@"com.apple.ServiceManagement.blesshelper"])title=@"批准安装特权辅助工具";
        else if([right isEqual:@"com.apple.XType.fontmover.remove"])title=@"批准移除字体";
        else if([group isEqual:@"install"])title=@"批准软件安装";
        else if([group isEqual:@"preferences"])title=@"批准系统设置更改";
        else if([group isEqual:@"finder"])title=@"批准受保护文件操作";
        else return NO;
    }
    return source.length>0;
}
- (void)close {
    if(complete)return;
    complete=YES;
    if(session)EldenAdminCancel(right,session);
    [window orderOut:nil];
    window.contentView=nil;
    [window close];
    window=nil;
}
- (void)finish:(uint32_t)verified {
    if(complete)return;
    AuthorizationResult result=verified==0?kAuthorizationResultDeny:kAuthorizationResultUserCanceled;
    struct stat st{};
    char path[PROC_PIDPATHINFO_MAXSIZE]{};
    if(verified==owner && verified>=501 && verified!=UINT32_MAX &&
       NSProcessInfo.processInfo.systemUptime<deadline &&
       !stat("/dev/console",&st) && st.st_uid==owner &&
       proc_pidpath(creator,path,sizeof path)>0 && [source isEqual:[NSString stringWithUTF8String:path]]){
        AuthorizationValue identity={sizeof verified,&verified};
        if(!api->SetContextValue(engine,"uid",kAuthorizationContextFlagVolatile,&identity))
            result=kAuthorizationResultAllow;
    }
    [self close];
    api->SetResult(engine,result);
}
- (void)present {
    if(complete)return;
    if(![self eligible]){[self finish:0];return;}
    session=NSUUID.UUID.UUIDString;
    deadline=NSProcessInfo.processInfo.systemUptime+54;
    __weak EldenAdminRequest *weak=self;
    window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,398,554)
        styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskFullSizeContentView
        backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed=NO;
    window.titlebarAppearsTransparent=YES;
    window.titleVisibility=NSWindowTitleHidden;
    window.level=NSModalPanelWindowLevel+1;
    window.collectionBehavior=NSWindowCollectionBehaviorCanJoinAllSpaces|NSWindowCollectionBehaviorFullScreenAuxiliary;
    window.contentView=EldenAdminView(right,title,source.lastPathComponent,session,^(uint32_t u){
        dispatch_async(dispatch_get_main_queue(),^{[weak finish:u];});
    });
    [window center];
    [NSApp activateIgnoringOtherApps:YES];
    [window makeKeyAndOrderFront:nil];
    [window orderFrontRegardless];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,54LL*NSEC_PER_SEC),dispatch_get_main_queue(),^{[weak finish:UINT32_MAX];});
}
@end

// A single mechanism can be invoked for multiple rights in one sheet.
// Only the main queue touches current. Timers and Swift completions refer
// weakly to the individual request, never to the next invocation.
@interface EldenAdminMechanism : NSObject {
@public
    const AuthorizationCallbacks *api;
    AuthorizationEngineRef engine;
    EldenAdminRequest *current;
}
@end
@implementation EldenAdminMechanism
@end

static OSStatus destroy(AuthorizationPluginRef){return 0;}
static OSStatus create(AuthorizationPluginRef p,AuthorizationEngineRef e,AuthorizationMechanismId name,AuthorizationMechanismRef *out){
    if(strcmp(name,"verify"))return errAuthorizationInternal;
    EldenAdminMechanism *m=[EldenAdminMechanism new];
    m->api=(const AuthorizationCallbacks *)p;
    m->engine=e;
    *out=(__bridge_retained void *)m;
    return 0;
}
static OSStatus invoke(AuthorizationMechanismRef ref){
    EldenAdminMechanism *m=(__bridge EldenAdminMechanism *)ref;
    dispatch_async(dispatch_get_main_queue(),^{
        [m->current finish:0]; // Fail closed if a prompt was still outstanding.
        EldenAdminRequest *r=[EldenAdminRequest new];
        r->api=m->api;
        r->engine=m->engine;
        m->current=r;
        [r present];
    });
    return 0;
}
static OSStatus deactivate(AuthorizationMechanismRef ref){
    EldenAdminMechanism *m=(__bridge EldenAdminMechanism *)ref;
    dispatch_async(dispatch_get_main_queue(),^{
        [m->current close];
        m->current=nil;
        m->api->DidDeactivate(m->engine);
    });
    return 0;
}
static OSStatus release(AuthorizationMechanismRef ref){
    EldenAdminMechanism *m=(__bridge_transfer EldenAdminMechanism *)ref;
    dispatch_async(dispatch_get_main_queue(),^{[m->current close];m->current=nil;});
    return 0;
}
extern "C" OSStatus AuthorizationPluginCreate(const AuthorizationCallbacks *callbacks,
        AuthorizationPluginRef *plugin,const AuthorizationPluginInterface **out) {
    static AuthorizationPluginInterface api={kAuthorizationPluginInterfaceVersion,destroy,create,invoke,deactivate,release};
    *plugin=(void *)callbacks;
    *out=&api;
    return 0;
}
