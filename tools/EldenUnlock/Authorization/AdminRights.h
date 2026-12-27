// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Foundation/Foundation.h>
namespace elden_admin {
// Explicit names only. Scripted Finder and
// password-only or entitlement-based settings are out of scope.
inline NSDictionary<NSString*,NSArray<NSString*>*> *groups() {
    return @{@"install":@[@"system.install.software", @"com.apple.XType.fontmover.install", @"com.apple.docset.install"],
             @"extras":@[@"com.apple.backgroundtaskmanagement.manage-daemons",
                 @"com.apple.ServiceManagement.blesshelper", @"com.apple.XType.fontmover.remove"],
             @"systemApps":@[@"system.admin", @"com.apple.auth.admin", @"system.privilege.admin"],
             @"finder":@[@"com.apple.desktopservices"],
             @"preferences":@[@"system.preferences", @"system.preferences.network",
                 @"system.preferences.datetime", @"system.preferences.energysaver",
                 @"system.preferences.accessibility", @"system.preferences.accounts",
                 @"system.preferences.parental-controls", @"system.preferences.security",
                 @"system.preferences.sharing", @"system.preferences.softwareupdate",
                 @"system.preferences.startupdisk", @"system.preferences.printing", @"system.preferences.timemachine"]};
}
// Generic requests must come directly from one of these Apple system apps.
// An Apple signature alone (e.g. a command line utility) is insufficient.
inline bool eligibleOrigin(NSString *group, NSString *source) {
    if(!group || !source.length)return false;
    if(![group isEqual:@"systemApps"])return true;
    return [@[@"/System/Library/CoreServices/Installer.app/Contents/MacOS/Installer",
              @"/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder",
              @"/System/Applications/System Settings.app/Contents/MacOS/System Settings"] containsObject:source];
}
inline NSString *testRight() {return @"org.elden.EldenUnlock.check";}
inline NSString *category(NSString *right) {
    for (NSString *key in groups()) if ([groups()[key] containsObject:right]) return key;
    return nil;
}
inline NSString *branch(NSString *right, NSString *suffix) {
    return [NSString stringWithFormat:@"org.elden.EldenUnlock.admin.%@.%@",right,suffix];
}
inline NSDictionary *delegate(NSString *right) {
    return @{@"class":@"rule", @"k-of-n":@1,
             @"rule":@[branch(right,@"touch"),branch(right,@"native")]};
}
inline NSDictionary *normalized(NSDictionary *value) {
    NSMutableDictionary *result=[value mutableCopy];
    [result removeObjectsForKeys:@[@"created",@"modified",@"identifier",@"requirement",@"version"]];
    return result;
}
inline bool compatible(NSDictionary *value) {
    if(![value[@"class"] isEqual:@"user"] || ![value[@"group"] isEqual:@"admin"] ||
       ![value[@"authenticate-user"] isEqual:@YES] || ![value[@"session-owner"] isEqual:@NO] ||
       ![value[@"timeout"] isKindOfClass:NSNumber.class] || [value[@"timeout"] longLongValue]<0 ||
       [value[@"tries"] integerValue]<1 || value[@"identifier"] || value[@"requirement"])return false;
    for(NSString *key in normalized(value))
        if(![@[@"class",@"group",@"authenticate-user",@"session-owner",@"timeout",@"tries",
            @"shared",@"allow-root",@"comment"] containsObject:key])return false;
    return true;
}
inline NSDictionary *interactive(NSDictionary *original) {
    NSMutableDictionary *d=[original mutableCopy];
    d[@"shared"]=@NO;
    d[@"timeout"]=@0;
    d[@"tries"]=@1;
    d[@"mechanisms"]=@[@"EldenAdmin:verify"];
    return d;
}
}
