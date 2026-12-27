// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "AdminRights.h"
#include "EldenUnlockSystem.h"
#include "SudoPolicy.h"
#include <membership.h>
#include <pwd.h>
#include <security/pam_appl.h>

namespace elden_admin {
using namespace elden_unlock_sys;
inline bool account(uid_t uid,const std::string &name) {
    struct passwd entry{}, *found=nullptr;
    char storage[16384];
    uuid_t account,admins;
    int member=0;
    if(uid<501 || uid==65534 || getpwuid_r(uid,&entry,storage,sizeof storage,&found) ||
       !found || name!=entry.pw_name || mbr_uid_to_uuid(uid,account) ||
       mbr_gid_to_uuid(80,admins) || mbr_check_membership(account,admins,&member) || !member)return false;
    pam_handle_t *p=nullptr;
    pam_conv conv={[](int,const pam_message **,pam_response **,void*) -> int {return PAM_CONV_ERR;},nullptr};
    if(pam_start("authorization",name.c_str(),&conv,&p)!=PAM_SUCCESS)return false;
    int rc=pam_acct_mgmt(p,PAM_SILENT);
    pam_end(p,rc);
    return rc==PAM_SUCCESS;
}
inline bool installed() {
    return elden_sudo::owned("/Library/Security/SecurityAgentPlugins/EldenAdmin.bundle",true) &&
      elden_sudo::owned("/Library/Security/SecurityAgentPlugins/EldenAdmin.bundle/Contents/MacOS/EldenAdmin");
}
inline std::string backup(NSString *right) {
    return std::string(kBaseDir)+"/admin-"+right.UTF8String+".plist";
}
inline NSDictionary *parse(const std::string &xml) {
    NSData *data=[NSData dataWithBytes:xml.data() length:xml.size()];
    id value=[NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}
inline NSDictionary *readRight(NSString *name,OSStatus *status=nullptr) {
    CFDictionaryRef raw=nullptr;
    OSStatus rc=AuthorizationRightGet(name.UTF8String,&raw);
    if(status)*status=rc;
    if(rc!=errAuthorizationSuccess)return nil;
    return CFBridgingRelease(raw);
}
inline bool same(NSDictionary *a,NSDictionary *b) {
    return a && b && [normalized(a) isEqual:normalized(b)];
}
inline NSData *encode(NSDictionary *v) {
    return [NSPropertyListSerialization dataWithPropertyList:v format:NSPropertyListXMLFormat_v1_0
        options:0 error:nil];
}
inline bool matches(NSString *right,NSDictionary *expected) {
    OSStatus status;
    NSDictionary *live=readRight(right,&status);
    return expected ? same(live,expected) : status==errAuthorizationDenied;
}
inline bool change(NSString *right, NSDictionary *from, NSDictionary *to) {
    AuthorizationRef auth=nullptr;
    if(AuthorizationCreate(nullptr,nullptr,kAuthorizationFlagDefaults,&auth)!=errAuthorizationSuccess)return false;
    // Check immediately before the native call. AuthorizationDB has no conditional
    // write, so other policy owners must serialize edits to the same rights.
    bool ok=matches(right,from) &&
        (to ? AuthorizationRightSet(auth,right.UTF8String,(__bridge CFDictionaryRef)to,nullptr,nullptr,nullptr)
            : AuthorizationRightRemove(auth,right.UTF8String))==errAuthorizationSuccess &&
        matches(right,to);
    AuthorizationFree(auth,kAuthorizationFlagDefaults);
    return ok;
}
inline NSDictionary *saved(NSString *right) {
    std::string xml;
    if(!readTextFile(backup(right).c_str(),xml))return nil;
    NSDictionary *original=parse(xml);
    return compatible(original)?original:nil;
}
inline bool managed(NSString *right) {
    NSDictionary *original=saved(right);
    return original && same(readRight(right),delegate(right)) &&
           same(readRight(branch(right,@"native")),original) &&
           same(readRight(branch(right,@"touch")),interactive(original));
}
// Restore the requested right before removing any delegates. A stale backup
// can be recovered after a power loss. Stop on a detected policy conflict.
inline bool restore(NSString *right) {
    NSDictionary *original=saved(right);
    if(!original)return false;
    if(!same(readRight(right),original) && !change(right,delegate(right),original))return false;
    for(NSString *kind in @[@"touch",@"native"]) {
        NSString *name=branch(right,kind);
        NSDictionary *expected=[kind isEqual:@"native"] ? original : interactive(original);
        if(!matches(name,nil) && !change(name,expected,nil))return false;
    }
    return unlink(backup(right).c_str())==0;
}
inline bool pending(NSString *group);
inline bool configure(NSString *group,bool enable) {
    NSArray *names=groups()[group];
    if(!names.count)return false;
    if(!enable){
        bool ok=true;
        for(NSString *name in names)if(access(backup(name).c_str(),F_OK)==0 && !restore(name))ok=false;
        return ok;
    }
    if(!installed() || pending(group))return false;
    NSMutableArray *prepared=[NSMutableArray array];
    for(NSString *name in names){
        NSDictionary *original=readRight(name);
        if(!compatible(original) || access(backup(name).c_str(),F_OK)==0 ||
            readRight(branch(name,@"native")) || readRight(branch(name,@"touch")))break;
        NSData *data=encode(original);
        if(!data || !writeTextFileAtomic(backup(name).c_str(),
            std::string((const char*)data.bytes,data.length),0600))break;
        [prepared addObject:name];
        if(!change(branch(name,@"native"),nil,original) ||
           !change(branch(name,@"touch"),nil,interactive(original)) ||
           !change(name,original,delegate(name)) || !managed(name))break;
        if(prepared.count==names.count)return true;
    }
    for(NSString *name in prepared.reverseObjectEnumerator)restore(name);
    return false;
}
inline bool pending(NSString *group) {
    for(NSString *name in groups()[group])if(access(backup(name).c_str(),F_OK)==0)return true;
    return false;
}
inline bool active(NSString *group,bool (*check)(NSString *)=managed) {
    NSArray *names=groups()[group];
    for(NSString *name in names)if(!check(name))return false;
    return names.count>0;
}
inline bool eligibleRight(NSString *right,bool (*check)(NSString *)=managed) {
    if([right isEqual:testRight()])return check(right);
    NSString *group=category(right);
    return group && active(group,check);
}
}
