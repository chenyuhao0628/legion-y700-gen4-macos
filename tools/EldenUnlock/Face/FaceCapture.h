// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

// Only count frames that passed detection, pose and identity checks.
constexpr bool captureComplete(bool enrolling, int frames, double yawRange) {
    return enrolling ? frames >= 6 && yawRange >= 0.09 : frames >= 4;
}
