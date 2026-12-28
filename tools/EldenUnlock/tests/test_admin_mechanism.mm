// SPDX-License-Identifier: BSD-2-Clause-Patent
// No AuthorizationDB access, visible windows, daemon connection or real credentials.
#import <AppKit/AppKit.h>
#import <Security/AuthorizationPlugin.h>
#include <cassert>
#include <cstdio>
#include <cstdlib>

extern "C" NSView *EldenAdminView(NSString *,NSString *,NSString *,NSString *,void (^)(uint32_t)) {
    abort(); // A password-only request must never open custom UI.
}
extern "C" void EldenAdminCancel(NSString *,NSString *) { abort(); }

static unsigned results, deactivations, checks;
static OSStatus hint(AuthorizationEngineRef, AuthorizationString key, const AuthorizationValue **value) {
    assert(!strcmp(key,"password-only"));
    static uint8_t flag=1;
    static AuthorizationValue present={sizeof flag,&flag};
    ++checks;
    *value=&present;
    return 0;
}
static OSStatus result(AuthorizationEngineRef,AuthorizationResult decision) {
    assert(decision==kAuthorizationResultDeny);
    ++results;
    return 0;
}
static OSStatus deactivated(AuthorizationEngineRef) {
    ++deactivations;
    return 0;
}
int main() { @autoreleasepool {
    AuthorizationCallbacks callbacks{};
    callbacks.version=kAuthorizationCallbacksVersion;
    callbacks.GetHintValue=hint;
    callbacks.SetResult=result;
    callbacks.DidDeactivate=deactivated;
    AuthorizationPluginRef plugin=nullptr;
    const AuthorizationPluginInterface *api=nullptr;
    assert(AuthorizationPluginCreate(&callbacks,&plugin,&api)==0);
    AuthorizationMechanismRef ref=nullptr;
    auto engine=reinterpret_cast<AuthorizationEngineRef>(&callbacks);
    assert(api->MechanismCreate(plugin,engine,"verify",&ref)==0);
    // The settings sheet asks for two rights in succession on the same mechanism.
    for(unsigned i=1;i<=3;++i) {
        if(i==3)assert(api->MechanismDeactivate(ref)==0);
        assert(api->MechanismInvoke(ref)==0);
        dispatch_async(dispatch_get_main_queue(),^{
            if(results!=i || checks!=i || deactivations!=(i==3 ? 1u : 0u)){
                fprintf(stderr,"FAIL invoke %u: %u checks, %u results, %u deactivations\n",
                        i,checks,results,deactivations);
                exit(1);
            }
        });
    }
    assert(api->MechanismDestroy(ref)==0);
    dispatch_async(dispatch_get_main_queue(),^{
        assert(api->PluginDestroy(plugin)==0);
        puts("PASS: repeated admin rights and reactivation each return one result");
        exit(0);
    });
    CFRunLoopRun();
    return 1;
} }
