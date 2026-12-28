// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "EldenDisplayState.h"
#include <cassert>
#include <cstdio>

int main() { @autoreleasepool {
    using elden_unlock::displayReady;
    NSString *hold=@"sm8750-policy-usb-sleep-hold";
    NSString *pending=@"sm8750-policy-power-sleep-pending";
    NSString *seq=@"sm8750-policy-power-sleep-seq";
    NSDictionary *boot=@{hold:@NO};
    assert(displayReady(@YES,boot));
    assert(displayReady(@1,@{hold:@YES}));
    assert(!displayReady(@NO,boot));
    assert(!displayReady(nil,boot));
    assert(!displayReady(@YES,nil));
    assert(!displayReady(@YES,@{}));
    assert(!displayReady(@YES,@{hold:@"0"}));
    assert(!displayReady(@YES,@{hold:@NO,pending:@1}));
    assert(!displayReady(@YES,@{hold:@NO,pending:@7,seq:@7}));
    assert(!displayReady(@YES,@{hold:@NO,seq:@7}));
    assert(!displayReady(@YES,@{hold:@NO,pending:@"0"}));
    assert(!displayReady(@NO,@{pending:@0,seq:@7}));
    assert(displayReady(@YES,@{pending:@0,seq:@7}));
    puts("PASS: first login, sleep pending, wake, display off and incomplete policy");
} }
