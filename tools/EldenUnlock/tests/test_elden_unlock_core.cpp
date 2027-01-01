// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host ASan+UBSan unit tests for EldenUnlockCore.h & EldenAudioSpinGuard.h.

#include <cassert>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "EldenAudioSpinGuard.h"
#include "EldenLoginWindowReaper.h"
#include "EldenUnlockCore.h"
#include "EldenUnlockSettings.h"

using namespace elden_unlock;

static void testCryptoAndVault() {
    // FIPS 180-4 SHA-256("abc")
    uint8_t digest[32] = {};
    sha256(reinterpret_cast<const uint8_t *>("abc"), 3, digest);
    assert(toHex(digest, 32) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");

    // AES-256-GCM + PBKDF2 vault roundtrip + AAD tampering rejection
    const uint8_t salt[kSaltLen] = {1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16};
    const uint8_t iv[kIvLen]     = {11,22,33,44,55,66,77,88,99,100,101,102};
    VaultEnvelope env;
    env.username = "erhai";
    env.defaultMode = "pin";
    env.handedness = "right";
    env.hidePattern = true;

    const std::string hwUuid = "11111111-2222-3333-4444-555555555555";
    const std::string pw = "TestPass!2026";
    assert(encryptSlot("2468", pw, env.username, hwUuid, "pin", salt, iv, kMinPbkdf2Iters, env.pinSlot));
    env.pinSlot.pinLength = 4;
    assert(encryptSlot("0-1-2-5-8", pw, env.username, hwUuid, "pattern", salt, iv, kMinPbkdf2Iters, env.patternSlot));

    // JSON roundtrip
    std::string json = serializeVaultJson(env);
    VaultEnvelope parsed;
    assert(parseVaultJson(json, parsed));
    assert(parsed.username == "erhai");
    assert(parsed.handedness == "right");
    assert(parsed.hidePattern == true);
    assert(parsed.pinSlot.enabled && parsed.patternSlot.enabled);

    // Valid decrypt
    std::string outPw;
    assert(decryptSlot(parsed.pinSlot, "2468", "erhai", hwUuid, parsed.version, "pin", outPw));
    assert(outPw == pw);
    assert(decryptSlot(parsed.patternSlot, "0-1-2-5-8", "erhai", hwUuid, parsed.version, "pattern", outPw));
    assert(outPw == pw);

    // Wrong PIN, wrong HW UUID (AAD), wrong slot name (AAD), tampered tag
    assert(!decryptSlot(parsed.pinSlot, "9999", "erhai", hwUuid, parsed.version, "pin", outPw));
    assert(outPw.empty());
    assert(!decryptSlot(parsed.pinSlot, "2468", "erhai", "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE", parsed.version, "pin", outPw));
    assert(!decryptSlot(parsed.pinSlot, "2468", "erhai", hwUuid, parsed.version, "pattern", outPw));
    parsed.pinSlot.tag[0] ^= 0x01;
    assert(!decryptSlot(parsed.pinSlot, "2468", "erhai", hwUuid, parsed.version, "pin", outPw));
}

static void testPinAndPatternNormalization() {
    std::string norm;
    assert(normalizePin("1234", norm) && norm == "1234");
    assert(normalizePin("12345678", norm) && norm == "12345678");
    assert(!normalizePin("123", norm));
    assert(!normalizePin("123456789", norm));
    assert(!normalizePin("12a4", norm));

    // All 8 collinear midpoint auto-insertions
    assert(patternMidpoint(0, 2) == 1 && patternMidpoint(2, 0) == 1);
    assert(patternMidpoint(3, 5) == 4 && patternMidpoint(5, 3) == 4);
    assert(patternMidpoint(6, 8) == 7 && patternMidpoint(8, 6) == 7);
    assert(patternMidpoint(0, 6) == 3 && patternMidpoint(6, 0) == 3);
    assert(patternMidpoint(1, 7) == 4 && patternMidpoint(7, 1) == 4);
    assert(patternMidpoint(2, 8) == 5 && patternMidpoint(8, 2) == 5);
    assert(patternMidpoint(0, 8) == 4 && patternMidpoint(8, 0) == 4);
    assert(patternMidpoint(2, 6) == 4 && patternMidpoint(6, 2) == 4);
    assert(patternMidpoint(0, 5) == -1);

    std::vector<uint8_t> raw, out;
    assert(parsePatternString("0-8-2-6", raw));
    assert(normalizePattern(raw, out));
    // 0 -> 8 inserts 4; 8 -> 2 inserts 5; 2 -> 6 skips 4 (already visited) -> 0-4-8-5-2-6
    assert(patternToCanonicalString(out) == "0-4-8-5-2-6");

    assert(parsePatternString("0-1-2", raw));
    assert(!normalizePattern(raw, out)); // < 4 nodes
}

static void testLockoutAndClockRollback() {
    LockoutState st;
    int64_t t = 1700000000;
    for (int i = 1; i <= 4; ++i) {
        auto d = recordFailedAttempt(st, t);
        assert(d.allowed && !d.forceNativePassword && d.failCount == static_cast<uint32_t>(i));
    }
    // 5th fail -> 30s cooldown
    auto d5 = recordFailedAttempt(st, t);
    assert(!d5.allowed && d5.cooldownRemaining == 30u && !d5.forceNativePassword);
    // Clock rollback must NOT bypass cooldown
    auto dBack = evaluateLockout(st, t - 10000);
    assert(!dBack.allowed && dBack.cooldownRemaining == 30u);
    // After 30s -> allowed again
    assert(evaluateLockout(st, t + 30).allowed);
    // Escalate to 10 fails -> force native password
    for (int i = 6; i <= 10; ++i) (void)recordFailedAttempt(st, t + 100 * i);
    auto d10 = evaluateLockout(st, t + 999999);
    assert(!d10.allowed && d10.forceNativePassword);
    // Reset on successful auth
    recordSuccessfulAuth(st, t + 1000000);
    assert(evaluateLockout(st, t + 1000000).allowed && st.failCount == 0u);
}

static void testDisplayAndKcPassword() {
    // Y700 Gen 4 1904x3040 16:10 display candidate selection (prefer HiDPI 1520x952 2x over stale 1x)
    std::vector<DisplayConfigCandidate> cands = {
        {3040, 1904, 1, 1, 0},
        {1520, 952,  2, 1, 1},
        {1216, 762,  2, 1, 2},
    };
    assert(selectPreferredDisplayCandidateIndex(cands, 2000u, kEldenPanelShortPx) == 1);
    assert(selectPreferredDisplayCandidateIndex(cands, 2500u, kEldenPanelShortPx) == 2);

    // Built-in panel UUID guard & multi-display primary selection (touch UI stays on built-in panel)
    assert(isEldenInternalPanelUuid("4E474F50-4449-5350-0000-000000008750"));
    assert(isEldenInternalPanelUuid("4e474f50-4449-5350-0000-000000008750"));
    assert(!isEldenInternalPanelUuid("4D672409-0000-0001-0207-E800056E030C"));
    assert(!isEldenInternalPanelUuid(""));

    // External monitor is Main Display (index 0), built-in touchscreen is index 1 -> MUST pick built-in (1)
    std::vector<UnlockDisplayDescriptor> dual = {
        {2u, 0x4d67u, 0x2409u, false, false, true,  2560.0, 1440.0},
        {1u, 0x0610u, 0x8750u, true,  true,  false, 1520.0,  952.0},
    };
    assert(selectUnlockPrimaryDisplayIndex(dual) == 1);

    // Off-console virtual display IDs (CGDisplayIsBuiltin == false for ALL displays!):
    // MUST still pick TB322FC panel via vendor/model (0x610/0x8750) over external Main Display!
    std::vector<UnlockDisplayDescriptor> offConsole = {
        {0x2cu, 0x4d67u, 0x2409u, false, false, true,  2560.0, 1440.0},
        {0x2bu, 0x0610u, 0x8750u, false, false, false, 1520.0,  952.0},
    };
    assert(selectUnlockPrimaryDisplayIndex(offConsole) == 1);

    // Off-console with vendor/model unavailable (0) but screen name/geometry matches TB322FC -> picks index 1
    std::vector<UnlockDisplayDescriptor> offConsoleNameOnly = {
        {0x2cu, 0u, 0u, false, false, true,  2560.0, 1440.0},
        {0x2bu, 0u, 0u, false, true,  false, 1520.0,  952.0},
    };
    assert(selectUnlockPrimaryDisplayIndex(offConsoleNameOnly) == 1);

    // No built-in panel reported -> fall back to Main Display (index 1)
    std::vector<UnlockDisplayDescriptor> extOnly = {
        {3u, 0x1111u, 0x2222u, false, false, false, 1920.0, 1080.0},
        {2u, 0x4d67u, 0x2409u, false, false, true,  2560.0, 1440.0},
    };
    assert(selectUnlockPrimaryDisplayIndex(extOnly) == 1);

    // Skip zero-size / invalid descriptors
    std::vector<UnlockDisplayDescriptor> withInvalid = {
        {1u, 0x0610u, 0x8750u, true,  true,  true,  0.0,    0.0},
        {2u, 0x4d67u, 0x2409u, false, false, false, 2560.0, 1440.0},
    };
    assert(selectUnlockPrimaryDisplayIndex(withInvalid) == 1);
    assert(selectUnlockPrimaryDisplayIndex({}) == -1);

    // /etc/kcpassword XOR decode
    const uint8_t kKey[11] = {0x7D,0x89,0x52,0x23,0xD2,0xBC,0xDD,0xEA,0xA3,0xB9,0x1F};
    const char *plain = "erhai123";
    uint8_t enc[12] = {};
    for (size_t i = 0; i < strlen(plain); ++i) enc[i] = static_cast<uint8_t>(plain[i] ^ kKey[i % 11]);
    enc[strlen(plain)] = static_cast<uint8_t>(0 ^ kKey[strlen(plain) % 11]);
    std::string dec;
    assert(decodeKcPassword(enc, sizeof(enc), dec) && dec == "erhai123");

    assert(bootArgsHasFlag("sheng-smp=1 autologin=1 sm8750-gpu=2", "autologin", "1"));
    assert(!bootArgsHasFlag("sheng-smp=1 myautologin=1", "autologin", "1"));
}

static void testAudioSpinGuard() {
    AudioSpinGuard g;
    assert(!g.shouldPoll(false, false));
    assert(g.shouldPoll(true, false));
    assert(isExpectedAudioMxdProcess("audiomxd", "/usr/sbin/audiomxd"));
    assert(!isExpectedAudioMxdProcess("otherd", "/usr/sbin/audiomxd"));

    // Baseline at t=1s
    AudioSpinSample s;
    s.consoleIsUid0 = true;
    s.targetPid = 420;
    s.nowNs = 1000000000ULL;
    s.targetCpuTimeNs = 100000000ULL;
    assert(g.evaluateSample(s).action == AudioSpinAction::None);

    // Sample 1: 75% CPU -> consecutiveHigh=1 (not stopped yet)
    s.nowNs += 1000000000ULL;
    s.targetCpuTimeNs += 750000000ULL;
    auto d1 = g.evaluateSample(s);
    assert(d1.action == AudioSpinAction::None && d1.consecutiveHigh == 1u);

    // Sample 2: 75% CPU -> StopTarget
    s.nowNs += 1000000000ULL;
    s.targetCpuTimeNs += 750000000ULL;
    auto d2 = g.evaluateSample(s);
    assert(d2.action == AudioSpinAction::StopTarget && d2.actionPid == 420 && g.isPausedByGuard());

    // Unlock / console user changes -> immediate ResumeTarget
    auto d3 = g.onConsoleUserChanged(false, 420, true);
    assert(d3.action == AudioSpinAction::ResumeTarget && d3.actionPid == 420 && !g.isPausedByGuard());
}

static void testSettings() {
    VaultEnvelope env;
    uint8_t salt[kSaltLen] = {}, iv[kIvLen] = {};
    auto set = [&](bool pin, bool face, const char *user, const char *secret) {
        ++salt[0]; ++iv[0];
        return replaceLoginSlot(env, pin, face, user, "unit", "sample", secret, salt, iv);
    };
    assert(!set(true, false, "unit", "012"));
    assert(!set(false, false, "unit", "0-1-2"));
    assert(set(false, false, "unit", "0-1-2-5"));
    const auto pattern = env.patternSlot.ciphertext;
    assert(env.defaultMode == "pattern");
    assert(set(true, true, "unit", "012345"));
    assert(env.pinSlot.pinLength == 6 && pattern == env.patternSlot.ciphertext);
    const auto before = serializeVaultJson(env);
    assert(!set(true, true, "other", "5432"));
    assert(!set(false, true, "unit", "0-1-4-7"));
    assert(serializeVaultJson(env) == before);
    const auto pin = env.pinSlot.ciphertext;
    assert(set(false, false, "unit", "0-1-4-7"));
    assert(pin == env.pinSlot.ciphertext && env.defaultMode == "pattern");

    // Verify IOPlatformUUID transition (e.g. IDENTITY.BIN first activation):
    // slot encrypted under oldUuid fails under newUuid, recovers under oldUuid, and re-encrypts to newUuid.
    VaultSlot migrated;
    uint8_t s1[kSaltLen] = {1}, i1[kIvLen] = {2}, s2[kSaltLen] = {3}, i2[kIvLen] = {4};
    assert(encryptSlot("0-1-2-5", "syspass", "unit", "OLD-UUID-1111", "pattern", s1, i1, kMinPbkdf2Iters, migrated));
    std::string plain;
    assert(!decryptSlot(migrated, "0-1-2-5", "unit", "NEW-UUID-2222", kVaultVersion, "pattern", plain));
    assert(decryptSlot(migrated, "0-1-2-5", "unit", "OLD-UUID-1111", kVaultVersion, "pattern", plain));
    assert(plain == "syspass");
    VaultSlot upgraded;
    assert(encryptSlot("0-1-2-5", plain, "unit", "NEW-UUID-2222", "pattern", s2, i2, kMinPbkdf2Iters, upgraded));
    assert(decryptSlot(upgraded, "0-1-2-5", "unit", "NEW-UUID-2222", kVaultVersion, "pattern", plain) && plain == "syspass");
    assert(!decryptSlot(upgraded, "0-1-2-5", "unit", "OLD-UUID-1111", kVaultVersion, "pattern", plain));
}

static void testLoginWindowReaper() {
    assert(isLoginWindowInstanceLabel("com.apple.loginwindow.29F0B60F-E753-44EC-9A4E-9C8F0031ACD5"));
    assert(isLoginWindowInstanceLabel("com.apple.loginwindow.de2b5f0c-0443-4eb4-a574-0cdaab885057"));
    assert(!isLoginWindowInstanceLabel("com.apple.loginwindow"));
    assert(!isLoginWindowInstanceLabel("com.apple.loginwindow.LWWeeklyMessageTracer"));
    assert(!isLoginWindowInstanceLabel("com.apple.loginwindow.29F0B60F-E753-44EC-9A4E-9C8F0031ACD"));
    assert(!isLoginWindowInstanceLabel("com.apple.loginwindow.29F0B60F-E753-44EC-9A4E-9C8F0031ACD50"));
    assert(!isLoginWindowInstanceLabel("com.apple.loginwindow.29F0B60G-E753-44EC-9A4E-9C8F0031ACD5"));
    assert(!isLoginWindowInstanceLabel("com.apple.loginwindow.29F0B60F-E753-44EC-9A4E-9C8F0031ACD5;id"));
    assert(!isLoginWindowInstanceLabel("com.apple.loginwindow.29F0B60F-E753-44EC-9A4E-9C8F0031ACD5 "));

    const std::string listWithTwoStale =
        "PID\tStatus\tLabel\n"
        "-\t0\tcom.apple.loginwindow.DE2B5F0C-0443-4EB4-A574-0CDAAB885057\n"
        "-\t0\tcom.apple.loginwindow.29F0B60F-E753-44EC-9A4E-9C8F0031ACD5\n"
        "-\t0\tcom.apple.loginwindow.LWWeeklyMessageTracer\n"
        "-\t0\tcom.apple.loginwindow\n"
        "199\t0\tcom.apple.loginwindow.FCB1F9B8-D59A-4790-BF87-4BFF43C42FAF\n";
    int runningCount = -1;
    auto stale = parseLaunchctlListForStaleLoginWindowInstances(listWithTwoStale, &runningCount);
    assert(runningCount == 1);
    assert(stale.size() == 2);
    assert(stale[0] == "com.apple.loginwindow.DE2B5F0C-0443-4EB4-A574-0CDAAB885057");
    assert(stale[1] == "com.apple.loginwindow.29F0B60F-E753-44EC-9A4E-9C8F0031ACD5");

    const std::string listNoRunning =
        "-\t0\tcom.apple.loginwindow.DE2B5F0C-0443-4EB4-A574-0CDAAB885057\n"
        "-\t0\tcom.apple.loginwindow.29F0B60F-E753-44EC-9A4E-9C8F0031ACD5\n"
        "-\t0\tcom.apple.loginwindow\n";
    assert(parseLaunchctlListForStaleLoginWindowInstances(listNoRunning, &runningCount).empty());
    assert(runningCount == 0);

    const std::string listOnlyRunning =
        "-\t0\tcom.apple.loginwindow\n"
        "199\t0\tcom.apple.loginwindow.FCB1F9B8-D59A-4790-BF87-4BFF43C42FAF\n";
    assert(parseLaunchctlListForStaleLoginWindowInstances(listOnlyRunning, &runningCount).empty());
    assert(runningCount == 1);

    const std::string printExitedZombieWithTccd =
        "system/com.apple.loginwindow.29F0B60F-E753-44EC-9A4E-9C8F0031ACD5 = {\n"
        "\toriginal = com.apple.loginwindow\n"
        "\tactive count = 0\n"
        "\tpath = /System/Library/LaunchDaemons/com.apple.loginwindow.plist\n"
        "\ttype = LaunchDaemon\n"
        "\tstate = not running\n"
        "\truns = 1\n"
        "\tlast exit code = 0\n"
        "\tevent triggers = {\n"
        "\t\tcom.apple.HIServices.accessibility => {\n"
        "\t\t\tstream = com.apple.tccd.events\n"
        "\t\t}\n"
        "\t}\n"
        "\tresource coalition = {\n"
        "\t\tID = 1158\n"
        "\t\tstate = active\n"
        "\t\tactive count = 1\n"
        "\t}\n"
        "\tjob state = exited\n"
        "\tproperties = is copy | system service | exponential throttling | tle system\n"
        "}\n";
    assert(shouldReapPrintedLoginWindowInstance(printExitedZombieWithTccd));

    const std::string printThrottledStorm =
        "system/com.apple.loginwindow.7A761B04-5F9C-454F-9E5B-DA3D5C4D5130 = {\n"
        "\toriginal = com.apple.loginwindow\n"
        "\tactive count = 0\n"
        "\tstate = spawn scheduled\n"
        "\truns = 24\n"
        "\tlast exit code = 0\n"
        "\tproperties = is copy | system service | exponential throttling | tle system\n"
        "}\n";
    assert(shouldReapPrintedLoginWindowInstance(printThrottledStorm));

    const std::string printRunningDesktop =
        "system/com.apple.loginwindow.FCB1F9B8-D59A-4790-BF87-4BFF43C42FAF = {\n"
        "\toriginal = com.apple.loginwindow\n"
        "\tactive count = 3\n"
        "\tstate = running\n"
        "\truns = 1\n"
        "\tpid = 199\n"
        "\tjob state = running\n"
        "\tproperties = is copy | system service | exponential throttling | tle system\n"
        "}\n";
    assert(!shouldReapPrintedLoginWindowInstance(printRunningDesktop));

    const std::string printTemplate =
        "system/com.apple.loginwindow = {\n"
        "\tactive count = 0\n"
        "\tcopy count = 1\n"
        "\tstate = not running\n"
        "\truns = 0\n"
        "\tproperties = app | system service | exponential throttling | tle system\n"
        "}\n";
    assert(!shouldReapPrintedLoginWindowInstance(printTemplate));

    const std::string printRunsZero =
        "system/com.apple.loginwindow.29F0B60F-E753-44EC-9A4E-9C8F0031ACD5 = {\n"
        "\toriginal = com.apple.loginwindow\n"
        "\tactive count = 0\n"
        "\tstate = not running\n"
        "\truns = 0\n"
        "\tproperties = is copy | system service\n"
        "}\n";
    assert(!shouldReapPrintedLoginWindowInstance(printRunsZero));

    const std::string printSpawning =
        "system/com.apple.loginwindow.29F0B60F-E753-44EC-9A4E-9C8F0031ACD5 = {\n"
        "\toriginal = com.apple.loginwindow\n"
        "\tactive count = 0\n"
        "\tstate = spawning\n"
        "\truns = 1\n"
        "\tproperties = is copy | system service\n"
        "}\n";
    assert(!shouldReapPrintedLoginWindowInstance(printSpawning));

    const std::string printHasPidEvenNotRunning =
        "system/com.apple.loginwindow.29F0B60F-E753-44EC-9A4E-9C8F0031ACD5 = {\n"
        "\toriginal = com.apple.loginwindow\n"
        "\tactive count = 0\n"
        "\tstate = not running\n"
        "\truns = 1\n"
        "\tpid = 4242\n"
        "\tproperties = is copy | system service\n"
        "}\n";
    assert(!shouldReapPrintedLoginWindowInstance(printHasPidEvenNotRunning));
}

int main() {
    testSettings();
    testCryptoAndVault();
    testPinAndPatternNormalization();
    testLockoutAndClockRollback();
    testDisplayAndKcPassword();
    testAudioSpinGuard();
    testLoginWindowReaper();
    printf("test_elden_unlock_core: ALL PASS (crypto + vault + pattern + lockout + display + audioguard + lwreaper)\n");
    return 0;
}
