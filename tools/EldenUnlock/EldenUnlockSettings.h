// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "EldenUnlockCore.h"

namespace elden_unlock {
// Generate a replacement in memory and verify a round trip before touching the
// active slot. A face template is bound to the existing pattern salt.
inline bool replaceLoginSlot(VaultEnvelope &env, bool pin, bool hasFace,
                             const std::string &user, const std::string &hardware,
                             const std::string &password, const std::string &input,
                             const uint8_t *salt, const uint8_t *iv) {
    if (user.empty() || hardware.empty() || password.empty() ||
        (!env.username.empty() && env.username != user) || (!pin && hasFace)) return false;
    std::string secret;
    if (pin) {
        if (!normalizePin(input, secret)) return false;
    } else {
        std::vector<uint8_t> raw, nodes;
        if (!parsePatternString(input, raw) || !normalizePattern(raw, nodes)) return false;
        secret = patternToCanonicalString(nodes);
    }
    const char *name = pin ? "pin" : "pattern";
    VaultSlot candidate;
    std::string checked;
    bool valid = encryptSlot(secret, password, user, hardware, name, salt, iv,
                             kDefaultPbkdf2Iters, candidate) &&
                 decryptSlot(candidate, secret, user, hardware, env.version, name, checked) &&
                 checked == password;
    if (pin) candidate.pinLength = static_cast<uint32_t>(secret.size());
    secureZeroString(checked);
    secureZeroString(secret);
    if (!valid) return false;
    env.username = user;
    if (pin) env.pinSlot = candidate;
    else env.patternSlot = candidate;
    if (!env.pinSlot.enabled || !env.patternSlot.enabled) env.defaultMode = name;
    return true;
}
}
