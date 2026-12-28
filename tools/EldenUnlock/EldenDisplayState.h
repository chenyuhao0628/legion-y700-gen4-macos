// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Foundation/Foundation.h>

namespace elden_unlock {
inline bool displayReady(id power, NSDictionary *policy) {
    if (![power isEqual:@1] || !policy) return false;
    id pending = policy[@"sm8750-policy-power-sleep-pending"];
    if (pending) return [pending isEqual:@0];

    // Sm8750Policy publishes usb-sleep-hold before registerService(), but
    // creates pending and seq only on the first deferred power-key sleep.
    // A failed read or a partial state after that first sleep is not awake.
    return [policy[@"sm8750-policy-usb-sleep-hold"] isKindOfClass:NSNumber.class] &&
           !policy[@"sm8750-policy-power-sleep-seq"];
}
}
