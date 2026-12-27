// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "Authorization/AdminPolicy.h"
#include <cassert>
using namespace elden_admin;
int main() { @autoreleasepool {
    NSDictionary *original=@{@"class":@"user", @"group":@"admin", @"authenticate-user":@YES,
      @"session-owner":@NO, @"shared":@YES, @"tries":@10000, @"timeout":@900};
    assert(compatible(original));
    for (NSString *key in @[@"password-only",@"extract-password",@"securetoken-only",
            @"entitled",@"entitled-group",@"mechanisms",@"identifier",@"requirement",@"unrecognized"]) {
        NSMutableDictionary *d=[original mutableCopy];
        d[key]=@YES;
        assert(!compatible(d));
    }
    NSMutableDictionary *bad=[original mutableCopy];
    bad[@"group"]=@"staff";
    assert(!compatible(bad));
    bad=[original mutableCopy];
    bad[@"authenticate-user"]=@NO;
    assert(!compatible(bad));
    NSString *generic=category(@"system.privilege.admin");
    assert([generic isEqual:@"systemApps"]);
    auto partial=[](NSString *name){return ![name isEqual:@"system.admin"];};
    assert(!eligibleRight(@"system.privilege.admin",partial));
    assert(eligibleRight(@"com.apple.desktopservices",partial));
    assert(!eligibleRight(@"unlisted",partial));
    assert(!eligibleOrigin(generic,@"/usr/bin/security"));
    assert(!eligibleOrigin(generic,@"/Applications/Finder.app/Contents/MacOS/Finder"));
    assert(!eligibleOrigin(generic,@""));
    assert(eligibleOrigin(generic,@"/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"));
    for (NSString *name in @[@"com.apple.desktopservices.scripted",
            @"system.login.console",@"authenticate",@"system.preferences.continuity",
            @"system.preferences.security.remotepair",@"system.install.software.mdm-provided"])
        assert(!category(name));
    NSMutableSet *all=[NSMutableSet set];
    for(NSString *group in groups())for (NSString *name in groups()[group]) {
        assert([category(name) isEqual:group] && ![all containsObject:name]);
        [all addObject:name];
        auto d=delegate(name);
        assert([d[@"rule"][1] isEqual:branch(name,@"native")]);
        assert([d[@"rule"][0] isEqual:branch(name,@"touch")]);
        auto t=interactive(original);
        assert([t[@"group"] isEqual:@"admin"] && [t[@"class"] isEqual:@"user"]);
        assert([t[@"authenticate-user"] boolValue] && ![t[@"shared"] boolValue]);
        assert([t[@"tries"] intValue]==1 && [t[@"timeout"] intValue]==0);
        assert(!same(t,original));
    }
    printf("PASS: %lu scoped rights, fallback order and policy guards\n",(unsigned long)all.count);
} }
