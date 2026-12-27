// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "EldenUnlockCore.h"
#include <cassert>
#include "FaceCapture.h"
static_assert(!captureComplete(false, 3, 0.2));
static_assert(captureComplete(false, 4, 0.0));
static_assert(!captureComplete(true, 12, 0.0));
static_assert(!captureComplete(true, 5, 0.15));
static_assert(captureComplete(true, 6, 0.09));
using namespace elden_unlock;
int main(){
    uint8_t salt[kSaltLen]={},iv[kIvLen]={};
    VaultSlot s,d;
    std::string input(512,'\0'), output;
    for(int i=0;i<512;i++) input[i]=char(i%256);
    assert(encryptSlot("test",input,"test|slot","unit","face-template",salt,iv,kDefaultPbkdf2Iters,s));
    assert(json_detail::parseSlot(json_detail::serializeSlot(s),d));
    assert(decryptSlot(d,"test","test|slot","unit",kVaultVersion,"face-template",output));
    assert(output==input);
    assert(!decryptSlot(d,"test","different","unit",kVaultVersion,"face-template",output));
}
