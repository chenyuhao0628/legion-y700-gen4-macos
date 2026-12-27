// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Security/Security.h>
#include "EldenUnlockSystem.h"

// A LaunchDaemon has no user keychain. The system keychain protects an
// independent random wrapping key, never a login password or a pattern.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
namespace elden_sudo {
struct SystemKey {
    SecKeychainRef chain=nullptr;
    uint8_t bytes[32]{};
    const char *service;
    static constexpr char account[]="local-device";
    explicit SystemKey(bool admin=false):service(admin?"org.elden.EldenUnlock.admin-face.v1":
        "org.elden.EldenUnlock.sudo-face.v1") {
        if(geteuid()!=0 || SecKeychainSetUserInteractionAllowed(false)!=errSecSuccess)return;
        if(SecKeychainOpen("/Library/Keychains/System.keychain",&chain)!=errSecSuccess) chain=nullptr;
    }
    ~SystemKey() {
        elden_unlock::secureZero(bytes,sizeof bytes);
        if(chain)CFRelease(chain);
    }
    SystemKey(const SystemKey&)=delete;
    SystemKey &operator=(const SystemKey&)=delete;
    OSStatus find(UInt32 *len,void **data,SecKeychainItemRef *item) {
        if(!chain)return errSecNotAvailable;
        return SecKeychainFindGenericPassword(chain,static_cast<UInt32>(strlen(service)),service,
            sizeof(account)-1,account,len,data,item);
    }
    bool read(bool create=false) {
        UInt32 len=0;
        void *data=nullptr;
        auto rc=find(&len,&data,nullptr);
        if(rc==errSecItemNotFound && create) {
            if(!elden_unlock_sys::randomBytes(bytes,sizeof bytes))return false;
            return SecKeychainAddGenericPassword(chain,static_cast<UInt32>(strlen(service)),service,
                sizeof(account)-1,account,sizeof bytes,bytes,nullptr)==errSecSuccess;
        }
        bool ok=rc==errSecSuccess && data && len==sizeof bytes;
        if(ok)memcpy(bytes,data,len);
        if(data)SecKeychainItemFreeContent(nullptr,data);
        return ok;
    }
    bool erase() {
        SecKeychainItemRef item=nullptr;
        auto rc=find(nullptr,nullptr,&item);
        if(rc==errSecItemNotFound)return true;
        if(!item)return false;
        rc=SecKeychainItemDelete(item);
        CFRelease(item);
        return rc==errSecSuccess;
    }
};
}
#pragma clang diagnostic pop
