// SPDX-License-Identifier: BSD-2-Clause-Patent
// elden-unlockd — Root LaunchDaemon for Lenovo Legion Y700 Gen 4 (TB322FC / elden) PIN & Pattern Unlock.
// Owns 0600 root:wheel vault.json + lockout.json, audiomxd UID-0 spin guard, and Unix domain
// socket IPC (/var/run/org.elden.unlock.sock) with strict LOCAL_PEERPID / proc_pidpath / LOCAL_PEERCRED checks.

#import <Foundation/Foundation.h>
#include <CommonCrypto/CommonDigest.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <os/log.h>
#include <libproc.h>
#include <atomic>
#include <spawn.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <mach/mach_time.h>
#include <pwd.h>
#include <signal.h>
#include <sys/proc.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/ucred.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <cstring>
#include <ctime>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "EldenAudioSpinGuard.h"
#include "EldenLoginWindowReaper.h"
#include "EldenDisplayState.h"
#include "EldenFaceStartup.h"
#include "EldenUnlockCore.h"
#include "EldenUnlockSettings.h"
#include "Authorization/SudoPolicy.h"
#include "Authorization/AdminPolicy.h"
#include "Authorization/FaceKeychain.h"
#include "EldenUnlockSystem.h"

using namespace elden_unlock;
using namespace elden_unlock_sys;

namespace {

std::mutex gStateMutex;
TouchModeGuard gTouchGuard;
volatile sig_atomic_t gRunning = 1;

void onSignal(int) {
    gRunning = 0;
}

static void schedulePostUnlockLoginWindowReap(const char *reason);

static constexpr const char *kUnlockPhasePath = "/var/run/elden-unlock-phase";

static std::mutex gPhaseMutex;
static std::string gUnlockPhase;
static pid_t gTouchOwner = -1;
static uint64_t gTouchEpoch = 0;
static uint64_t gInvokeEpoch = 0;
static uint64_t gLatestAttempt = 0;
static uint64_t gHandoffAttempt = 0;

static void writeUnlockPhaseLocked(const char *phase) {
    gUnlockPhase = phase;
    struct timespec ts = {0, 0};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    const unsigned long long ms =
        static_cast<unsigned long long>(ts.tv_sec) * 1000ULL +
        static_cast<unsigned long long>(ts.tv_nsec) / 1000000ULL;
    char buf[64];
    const int n = snprintf(buf, sizeof(buf), "%s %llu\n", phase, ms);
    const bool saved = n > 0 && static_cast<size_t>(n) < sizeof(buf) &&
        writeTextFileAtomic(kUnlockPhasePath, std::string(buf, static_cast<size_t>(n)), 0644);
    os_log(OS_LOG_DEFAULT,
           "[elden-unlockd] phase=%{public}s ui=%{public}llu attempt=%{public}llu saved=%{public}d",
           phase, gTouchOwner < 0 ? 0ULL : gTouchEpoch, gTouchOwner < 0 ? 0ULL : gLatestAttempt, saved);
}

static void writeUnlockPhase(const char *phase) {
    std::lock_guard<std::mutex> guard(gPhaseMutex);
    // A previous window may still have visibility callbacks queued when a new
    // login begins. Only its new touch_acquire can establish ownership again.
    if (strcmp(phase, "INVOKE") == 0) gTouchOwner = -1;
    writeUnlockPhaseLocked(phase);
}

class AudioSpinGuardRuntime {
public:
    void start() {
        mach_timebase_info(&tb_);
        if (tb_.numer == 0 || tb_.denom == 0) {
            tb_.numer = 1;
            tb_.denom = 1;
        }
        queue_ = dispatch_queue_create("org.elden.unlockd.audioguard", DISPATCH_QUEUE_SERIAL);

        SCDynamicStoreContext ctx = {0, this, nullptr, nullptr, nullptr};
        store_ = SCDynamicStoreCreate(kCFAllocatorDefault, CFSTR("org.elden.unlockd.audioguard"),
                                      &AudioSpinGuardRuntime::onStoreCallback, &ctx);
        if (store_) {
            CFStringRef consoleKey = SCDynamicStoreKeyCreateConsoleUser(kCFAllocatorDefault);
            if (consoleKey) {
                CFArrayRef keys = CFArrayCreate(kCFAllocatorDefault,
                                                reinterpret_cast<const void **>(&consoleKey),
                                                1, &kCFTypeArrayCallBacks);
                if (keys) {
                    SCDynamicStoreSetNotificationKeys(store_, keys, nullptr);
                    CFRelease(keys);
                }
                CFRelease(consoleKey);
            }
            SCDynamicStoreSetDispatchQueue(store_, queue_);
        }

        timer_ = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue_);
        dispatch_source_set_timer(timer_, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        dispatch_source_set_event_handler(timer_, ^{
            this->onTimerTickLocked();
        });
        dispatch_resume(timer_);

        dispatch_sync(queue_, ^{
            started_ = true;
            consoleIsUid0_ = queryConsoleIsUid0Locked(false);
            // Only the active mechanism can confirm that a window is visible.
            if (!consoleIsUid0_) writeUnlockPhase("DESKTOP");
            AudioMxdProbe p = probeAudioMxdLocked(false);
            AudioSpinDecision d = guard_.onDaemonStartup(consoleIsUid0_, p.pid, p.isStopped);
            applyDecisionLocked(d, "startup");
            reconcileTimerLocked();
        });
    }

    void notifyTouchAcquire() {
        if (!queue_) return;
        dispatch_sync(queue_, ^{
            if (!started_) return;
            touchAcquired_ = true;
            consoleIsUid0_ = queryConsoleIsUid0Locked(consoleIsUid0_);
            reconcileTimerLocked();
        });
    }

    void notifyTouchRelease() {
        if (!queue_) return;
        dispatch_sync(queue_, ^{
            if (!started_) return;
            touchAcquired_ = false;
            AudioMxdProbe p = probeAudioMxdLocked(false);
            AudioSpinDecision d = guard_.onTouchRelease(p.pid, p.isStopped);
            applyDecisionLocked(d, "touch_release");
            consoleIsUid0_ = queryConsoleIsUid0Locked(false);
            writeUnlockPhase(consoleIsUid0_ ? "UNLOCKING" : "DESKTOP");
            reconcileTimerLocked();
            if (!consoleIsUid0_) {
                schedulePostUnlockLoginWindowReap("touch_release");
            }
        });
    }

    void shutdown() {
        if (!queue_) return;
        dispatch_sync(queue_, ^{
            if (!started_) return;
            started_ = false;
            touchAcquired_ = false;
            if (timer_) {
                dispatch_source_cancel(timer_);
                timer_ = nullptr;
                timerArmed_ = false;
            }
            if (store_) {
                SCDynamicStoreSetDispatchQueue(store_, nullptr);
                CFRelease(store_);
                store_ = nullptr;
            }
            AudioMxdProbe p = probeAudioMxdLocked(false);
            AudioSpinDecision d = guard_.onDaemonShutdown(p.pid, p.isStopped);
            applyDecisionLocked(d, "shutdown");
        });
    }

private:
    struct AudioMxdProbe {
        int32_t  pid        = -1;
        uint64_t cpuTimeNs  = 0;
        bool     hasCpuTime = false;
        bool     isStopped  = false;
    };

    static void onStoreCallback(SCDynamicStoreRef, CFArrayRef, void *info) {
        auto *self = static_cast<AudioSpinGuardRuntime *>(info);
        if (self) self->onConsoleStoreChangedLocked();
    }

    bool queryConsoleIsUid0Locked(bool fallbackValue) const {
        uid_t uid = 0;
        gid_t gid = 0;
        CFStringRef cfUser = SCDynamicStoreCopyConsoleUser(store_, &uid, &gid);
        if (!cfUser) {
            const int scErr = SCError();
            if (scErr == kSCStatusOK || scErr == kSCStatusNoKey) {
                return isConsoleAtLoginWindow(false, 0u, "");
            }
            return fallbackValue;
        }
        char buf[256] = {};
        std::string user;
        if (CFStringGetCString(cfUser, buf, sizeof(buf), kCFStringEncodingUTF8)) user = buf;
        CFRelease(cfUser);
        return isConsoleAtLoginWindow(true, static_cast<uint32_t>(uid), user);
    }

    bool verifyAudioMxdPid(int32_t pid, bool *outStopped = nullptr) const {
        if (pid <= 1) return false;
        struct proc_bsdshortinfo si = {};
        if (proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &si, sizeof(si)) != static_cast<int>(sizeof(si))) return false;
        char pathBuf[PROC_PIDPATHINFO_MAXSIZE] = {};
        const int pathLen = proc_pidpath(pid, pathBuf, sizeof(pathBuf));
        const std::string path = (pathLen > 0) ? std::string(pathBuf) : std::string();
        if (!isExpectedAudioMxdProcess(si.pbsi_comm, path)) return false;
        if (outStopped) *outStopped = (si.pbsi_status == SSTOP);
        return true;
    }

    AudioMxdProbe probeAudioMxdLocked(bool needCpuTime) {
        AudioMxdProbe out;
        bool stopped = false;
        if (cachedPid_ > 1 && verifyAudioMxdPid(cachedPid_, &stopped)) {
            out.pid = cachedPid_;
            out.isStopped = stopped;
        } else {
            cachedPid_ = -1;
            const int count = proc_listallpids(nullptr, 0);
            if (count > 0) {
                std::vector<pid_t> pids(static_cast<size_t>(count) + 64u, 0);
                const int n = proc_listallpids(pids.data(), static_cast<int>(pids.size() * sizeof(pid_t)));
                for (int i = 0; i < n; ++i) {
                    const pid_t pid = pids[static_cast<size_t>(i)];
                    if (pid <= 1) continue;
                    struct proc_bsdshortinfo si = {};
                    if (proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &si, sizeof(si)) != static_cast<int>(sizeof(si))) continue;
                    if (std::strcmp(si.pbsi_comm, "audiomxd") != 0) continue;
                    char pathBuf[PROC_PIDPATHINFO_MAXSIZE] = {};
                    const int pathLen = proc_pidpath(pid, pathBuf, sizeof(pathBuf));
                    const std::string path = (pathLen > 0) ? std::string(pathBuf) : std::string();
                    if (!isExpectedAudioMxdProcess(si.pbsi_comm, path)) continue;
                    cachedPid_ = static_cast<int32_t>(pid);
                    out.pid = cachedPid_;
                    out.isStopped = (si.pbsi_status == SSTOP);
                    break;
                }
            }
        }
        if (needCpuTime && out.pid > 1) {
            struct proc_taskinfo ti = {};
            if (proc_pidinfo(out.pid, PROC_PIDTASKINFO, 0, &ti, sizeof(ti)) == static_cast<int>(sizeof(ti))) {
                out.cpuTimeNs = machTicksToNs(ti.pti_total_user + ti.pti_total_system, tb_.numer, tb_.denom);
                out.hasCpuTime = true;
            }
        }
        return out;
    }

    void onConsoleStoreChangedLocked() {
        if (!started_) return;
        const bool wasUid0 = consoleIsUid0_;
        consoleIsUid0_ = queryConsoleIsUid0Locked(consoleIsUid0_);
        if (!consoleIsUid0_) {
            touchAcquired_ = false;
            if (wasUid0) writeUnlockPhase("DESKTOP");
        }
        AudioMxdProbe p = probeAudioMxdLocked(false);
        AudioSpinDecision d = guard_.onConsoleUserChanged(consoleIsUid0_, p.pid, p.isStopped);
        applyDecisionLocked(d, "console_user_changed");
        reconcileTimerLocked();
        if (!consoleIsUid0_) {
            schedulePostUnlockLoginWindowReap("console_user_changed");
        }
    }

    void onTimerTickLocked() {
        if (!started_) return;
        const bool wasUid0 = consoleIsUid0_;
        consoleIsUid0_ = queryConsoleIsUid0Locked(consoleIsUid0_);
        if (!consoleIsUid0_) {
            touchAcquired_ = false;
            if (wasUid0) writeUnlockPhase("DESKTOP");
        }
        AudioMxdProbe p = probeAudioMxdLocked(consoleIsUid0_);
        AudioSpinSample s;
        s.nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        s.consoleIsUid0 = consoleIsUid0_;
        s.touchAcquired = touchAcquired_;
        s.targetPid = p.pid;
        s.targetCpuTimeNs = p.cpuTimeNs;
        s.targetCpuTimeValid = p.hasCpuTime;
        s.targetIsStopped = p.isStopped;
        AudioSpinDecision d = guard_.evaluateSample(s);
        applyDecisionLocked(d, "tick");
        reconcileTimerLocked();
    }

    void applyDecisionLocked(const AudioSpinDecision &d, const char *reason) {
        if (d.action == AudioSpinAction::StopTarget && d.actionPid > 1) {
            if (!verifyAudioMxdPid(d.actionPid) || kill(d.actionPid, SIGSTOP) != 0) {
                guard_.onStopSignalFailed();
            } else {
                os_log(OS_LOG_DEFAULT,
                       "[elden-unlockd] audio_spin_guard SIGSTOP audiomxd pid=%d cpu=%.1f%% reason=%{public}s",
                       d.actionPid, static_cast<double>(d.cpuPermille) / 10.0, reason);
            }
        } else if (d.action == AudioSpinAction::ResumeTarget && d.actionPid > 1) {
            if (verifyAudioMxdPid(d.actionPid)) {
                const int rc = kill(d.actionPid, SIGCONT);
                os_log(OS_LOG_DEFAULT,
                       "[elden-unlockd] audio_spin_guard SIGCONT audiomxd pid=%d rc=%d reason=%{public}s",
                       d.actionPid, rc, reason);
            }
        }
    }

    void reconcileTimerLocked() {
        if (!timer_) return;
        const bool wantPoll = guard_.shouldPoll(consoleIsUid0_, touchAcquired_);
        if (wantPoll && !timerArmed_) {
            dispatch_source_set_timer(timer_,
                                      dispatch_time(DISPATCH_TIME_NOW, 100LL * NSEC_PER_MSEC),
                                      1ULL * NSEC_PER_SEC,
                                      100ULL * NSEC_PER_MSEC);
            timerArmed_ = true;
        } else if (!wantPoll && timerArmed_) {
            dispatch_source_set_timer(timer_, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
            timerArmed_ = false;
        }
    }

    dispatch_queue_t          queue_         = nullptr;
    dispatch_source_t         timer_         = nullptr;
    SCDynamicStoreRef         store_         = nullptr;
    mach_timebase_info_data_t tb_            = {1, 1};
    AudioSpinGuard            guard_;
    bool                      touchAcquired_ = false;
    bool                      consoleIsUid0_ = false;
    bool                      timerArmed_    = false;
    bool                      started_       = false;
    int32_t                   cachedPid_     = -1;
};

AudioSpinGuardRuntime gAudioSpinGuard;

class LoginWindowReaperRuntime {
public:
    void start() {
        if (!queue_) {
            queue_ = dispatch_queue_create("org.elden.unlockd.lwreaper", DISPATCH_QUEUE_SERIAL);
        }
        stopped_.store(false);
        scheduleReap("startup", 2000);
    }

    void schedulePostUnlockReap(const char *reason) {
        if (!queue_ || stopped_.load()) return;
        scheduleReap(reason, 1500);
        scheduleReap(reason, 5000);
    }

    void shutdown() {
        stopped_.store(true);
        if (queue_) {
            dispatch_sync(queue_, ^{});
        }
    }

private:
    void scheduleReap(const char *reason, int64_t delayMs) {
        if (!queue_ || stopped_.load()) return;
        const std::string reasonStr = reason ? reason : "unknown";
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC), queue_, ^{
            this->reapOnceLocked(reasonStr.c_str());
        });
    }

    void reapOnceLocked(const char *reason) {
        if (stopped_.load()) return;
        struct stat st {};
        if (stat("/dev/console", &st) != 0 || st.st_uid == 0) return;

        std::string listOut;
        if (!runTask(@"/bin/launchctl", @[@"list"], nil, &listOut) || listOut.empty()) return;

        int runningCount = 0;
        const std::vector<std::string> candidates =
            parseLaunchctlListForStaleLoginWindowInstances(listOut, &runningCount);
        if (candidates.empty()) return;

        for (const std::string &label : candidates) {
            if (stopped_.load()) return;
            const std::string target = "system/" + label;
            std::string printOut;
            if (!runTask(@"/bin/launchctl", @[@"print", @(target.c_str())], nil, &printOut)) continue;
            if (!shouldReapPrintedLoginWindowInstance(printOut)) continue;
            const bool ok = runTask(@"/bin/launchctl", @[@"bootout", @(target.c_str())], nil, nullptr);
            os_log(OS_LOG_DEFAULT,
                   "[elden-unlockd] loginwindow_reaper bootout %{public}s ok=%d reason=%{public}s",
                   target.c_str(), ok ? 1 : 0, reason);
        }
    }

    dispatch_queue_t queue_ = nullptr;
    std::atomic<bool> stopped_{false};
};

LoginWindowReaperRuntime gLoginWindowReaper;

static void schedulePostUnlockLoginWindowReap(const char *reason) {
    gLoginWindowReaper.schedulePostUnlockReap(reason);
}

struct PeerInfo {
    int socketFd = -1;
    pid_t pid = -1;
    uid_t uid = 65534;
    std::string path;
    bool isRoot = false;
    bool isSecurityAgentHelper = false;
    bool isTrustedUi = false;
};

static bool isTrustedUiBinaryPath(const std::string &path) {
    constexpr const char *kAllowedPaths[] = {
        "/Applications/EldenCenter.app/Contents/MacOS/EldenCenter",
        "/Applications/EldenStatus.app/Contents/MacOS/EldenStatus",
        "/usr/local/bin/elden-unlock-ctl",
    };
    const char *matched = nullptr;
    for (const char *candidate : kAllowedPaths) {
        if (path == candidate) {
            matched = candidate;
            break;
        }
    }
    if (!matched) return false;
    struct stat st {};
    if (lstat(matched, &st) != 0 || !S_ISREG(st.st_mode)) return false;
    if ((st.st_mode & 0022) != 0) return false;
    return true;
}

PeerInfo inspectPeer(int fd) {
    PeerInfo p;
    p.socketFd = fd;
    pid_t pid = -1;
    socklen_t plen = sizeof(pid);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &plen) == 0) {
        p.pid = pid;
        char pathBuf[PROC_PIDPATHINFO_MAXSIZE] = {};
        if (proc_pidpath(pid, pathBuf, sizeof(pathBuf)) > 0) p.path = pathBuf;
    }
    struct xucred cred = {};
    socklen_t clen = sizeof(cred);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &clen) == 0 &&
        cred.cr_version == XUCRED_VERSION) {
        p.uid = cred.cr_uid;
    }
    p.isRoot = (p.uid == 0);
    if (p.path.rfind("/System/Library/Frameworks/Security.framework/", 0) == 0 &&
        p.path.find("/SecurityAgent.bundle/") != std::string::npos &&
        p.path.find("SecurityAgentHelper") != std::string::npos) {
        p.isSecurityAgentHelper = true;
    }
    if (p.isRoot || p.isSecurityAgentHelper || isTrustedUiBinaryPath(p.path)) {
        p.isTrustedUi = true;
    }
    return p;
}

std::string jsonBool(bool b) { return b ? "true" : "false"; }

// No second persistent login credential. Only the enrolled template is stored,
// encrypted with the existing vault format and bound to this pattern slot.
static constexpr char kFacePath[]="/Library/Application Support/org.elden.EldenUnlock/face-v1.json";
static constexpr char kWorker[]="/Library/Application Support/org.elden.EldenUnlock/Face/elden-face";
static constexpr char kHelper[]="/System/Library/Frameworks/Security.framework/Versions/A/MachServices/SecurityAgent.bundle/Contents/XPCServices/SecurityAgentHelper-arm64.xpc/Contents/MacOS/SecurityAgentHelper-arm64";
static std::atomic<unsigned> faceCancel{0};

struct LoginAttempt {
    uint64_t epoch = 0;
    uint64_t attempt = 0;
    bool ownsTouch = false;

    // Cancellation must interrupt an in-flight scan, which holds gStateMutex.
    // Claim the attempt before waiting on that mutex so a late scan cannot
    // overtake a manual entry or cancel from the same window.
    bool begin(const PeerInfo &peer, const std::string &req, const std::string &cmd) {
        const bool hasEpoch = json_detail::findJsonU64(req, "uiEpoch", epoch);
        const bool hasAttempt = json_detail::findJsonU64(req, "attempt", attempt);
        if (hasEpoch != hasAttempt || (hasEpoch && (!epoch || !attempt))) return false;
        std::lock_guard<std::mutex> guard(gPhaseMutex);
        if (gTouchOwner < 0) {
            // A restarted daemon may have missed touch_acquire. Keep credential
            // verification available without publishing a phase for an unowned UI.
            return cmd != "face_cancel" && (!hasEpoch || epoch > gTouchEpoch);
        }
        if (hasEpoch) {
            if (attempt <= gLatestAttempt) return false;
        } else {
            // Legacy helpers sent untagged verify requests, even after a tagged acquire.
            if (gLatestAttempt) return false;
            epoch = gTouchEpoch;
        }
        if (peer.pid != gTouchOwner || epoch != gTouchEpoch) return false;
        ownsTouch = true;
        gLatestAttempt = attempt;
        if (cmd != "verify_face") ++faceCancel;
        return true;
    }

    bool matchesLocked(const PeerInfo &peer) const {
        return peer.pid == gTouchOwner && epoch == gTouchEpoch && attempt == gLatestAttempt;
    }

    bool startHandoff(const PeerInfo &peer) const {
        if (!ownsTouch) return true;
        std::lock_guard<std::mutex> guard(gPhaseMutex);
        if (!matchesLocked(peer)) return false;
        // A console change can precede touch_release. Let the active helper
        // finish the request without overwriting an observed desktop.
        if (gUnlockPhase == "DESKTOP") return true;
        gHandoffAttempt = attempt;
        writeUnlockPhaseLocked("UNLOCKING");
        return true;
    }
};

static bool faceVisible(uid_t owner=0) {
    struct stat st{};
    if(stat("/dev/console",&st)!=0 || st.st_uid!=owner)return false;
    auto display=IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching("NativeGopDisplay"));
    if(!display)return false;
    id power=CFBridgingRelease(IORegistryEntryCreateCFProperty(display,CFSTR("sm8750-display-power"),nullptr,0));
    IOObjectRelease(display);
    if(![power isEqual:@1])return false;
    auto policy=IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching("Sm8750Policy"));
    if(!policy)return false;
    CFMutableDictionaryRef raw=nullptr;
    auto status=IORegistryEntryCreateCFProperties(policy,&raw,kCFAllocatorDefault,0);
    IOObjectRelease(policy);
    NSDictionary *properties=CFBridgingRelease(raw);
    return status==KERN_SUCCESS && displayReady(power,properties);
}

// Only the installed settings application in the current desktop session may
// change login methods. The daemon derives the account from kernel credentials.
static std::string settingsUser(const PeerInfo &peer,const char **error=nullptr) {
    if(error)*error="unauthorized";
    constexpr const char *kAllowedPaths[]={
        "/Applications/EldenCenter.app/Contents/Helpers/EldenUnlock",
        "/Applications/EldenUnlock.app/Contents/MacOS/EldenUnlock",
    };
    const char *matched=nullptr;
    for(const char *candidate : kAllowedPaths) {
        if(peer.path == candidate) { matched=candidate; break; }
    }
    struct stat binary{};
    if (peer.uid < 501 || peer.uid == 65534 || !matched ||
        lstat(matched,&binary) || !S_ISREG(binary.st_mode) || binary.st_uid != 0 ||
        (binary.st_mode & 0022)) return {};
    if(!faceVisible(peer.uid)){
        if(error)*error="desktop_unavailable";
        return {};
    }
    struct passwd entry{}, *found=nullptr;
    char storage[16384];
    if (getpwuid_r(peer.uid,&entry,storage,sizeof storage,&found) || !found) return {};
    return entry.pw_name;
}

static std::string bindingFor(const VaultEnvelope &env, bool usePin = false) {
    if (usePin) return env.username + "|pin|" + toHex(env.pinSlot.salt, kSaltLen);
    return env.username + "|" + toHex(env.patternSlot.salt, kSaltLen);
}

static bool decryptFaceTemplate(const VaultEnvelope &env, const std::string &pass,
                                const std::string &hwUuid, std::string &outVec,
                                bool *outBoundToPin = nullptr) {
    secureZeroString(outVec);
    if (hwUuid.empty() || pass.empty()) return false;
    std::string record;
    VaultSlot sealed;
    if (!readTextFile(kFacePath, record) || !json_detail::parseSlot(record, sealed)) return false;
    if (env.patternSlot.enabled &&
        decryptSlot(sealed, pass, bindingFor(env, false), hwUuid, env.version, "face-template", outVec) &&
        outVec.size() == 512u) {
        if (outBoundToPin) *outBoundToPin = false;
        return true;
    }
    secureZeroString(outVec);
    if (env.pinSlot.enabled &&
        decryptSlot(sealed, pass, bindingFor(env, true), hwUuid, env.version, "face-template", outVec) &&
        outVec.size() == 512u) {
        if (outBoundToPin) *outBoundToPin = true;
        return true;
    }
    secureZeroString(outVec);
    return false;
}

struct FaceSession {
    bool armed=false;
    bool armedWithPin=false;
    unsigned misses=0;
    double expiry=0;
    std::string binding;
    uint8_t key[kKeyLen]{};
    uint8_t reference[512]{};
    bool locked=false;
    void clear(){
        armed=false;armedWithPin=false;misses=0;expiry=0;binding.clear();
        secureZero(key,sizeof key);secureZero(reference,sizeof reference);
    }
    bool valid(const VaultEnvelope &env) {
        const bool slotOk = armedWithPin ? env.pinSlot.enabled : env.patternSlot.enabled;
        if(!armed || !slotOk || binding!=bindingFor(env, armedWithPin) ||
           expiry<=NSDate.date.timeIntervalSince1970 || access(kFacePath,R_OK)!=0)clear();
        return armed;
    }
    bool arm(const VaultEnvelope& env,bool usePin,const std::string &secret,const std::string &pass) {
        clear();
        if(!locked) locked=mlock(this,sizeof(*this))==0;
        const auto &slot = usePin ? env.pinSlot : env.patternSlot;
        if(!locked || secret.empty() || !slot.enabled)return false;
        std::string vector;
        if(!decryptFaceTemplate(env,pass,getHardwareUuid(),vector) || vector.size()!=sizeof reference) {
            secureZeroString(vector);
            return false;
        }
        memcpy(reference,vector.data(),sizeof reference);
        secureZeroString(vector);
        pbkdf2HmacSha256(reinterpret_cast<const uint8_t*>(secret.data()),secret.size(),
                         slot.salt,kSaltLen,slot.iterations,key,kKeyLen);
        armedWithPin=usePin;
        binding=bindingFor(env, usePin);
        expiry=NSDate.date.timeIntervalSince1970+43200;
        armed=true;
        auto deadline=expiry;
        dispatch_after(dispatch_walltime(nullptr,43200LL*NSEC_PER_SEC),dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
            std::lock_guard<std::mutex> guard(gStateMutex);
            if(armed && expiry==deadline)clear();
        });
        return true;
    }
    bool unseal(const VaultEnvelope &env,std::string &pass) {
        if(!valid(env))return false;
        const auto &s = armedWithPin ? env.pinSlot : env.patternSlot;
        const char *slotName = armedWithPin ? "pin" : "pattern";
        auto aad=makeVaultAad(env.username,getHardwareUuid(),env.version,slotName);
        std::vector<uint8_t> bytes;
        bool ok=aes256GcmDecrypt(key,s.iv,reinterpret_cast<const uint8_t*>(aad.data()),aad.size(),
                                 s.ciphertext.data(),s.ciphertext.size(),s.tag,bytes);
        if(ok && !bytes.empty())pass.assign(reinterpret_cast<const char*>(bytes.data()),bytes.size());
        if(!bytes.empty())secureZero(bytes.data(),bytes.size());
        return ok && !pass.empty();
    }
};
static FaceSession faceSession;

static bool cameraBlocked() {
    auto camera=IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching("Sm8750Camera"));
    if(!camera)return false;
    id unsafe=CFBridgingRelease(IORegistryEntryCreateCFProperty(camera,CFSTR("EldenCamHardwareUnsafe"),nullptr,0));
    IOObjectRelease(camera);
    return [unsafe isEqual:@YES];
}

// Run the two CPU models in a separate process, with no socket descriptors,
// bounded lifetime, and no login material. Cancel immediately on manual input.
static bool captureActive(uid_t owner,int client) {
    if (!faceVisible(owner)) return false;
    // The requesting UI keeps its socket open until the worker returns.
    char byte;
    return recv(client,&byte,1,MSG_PEEK|MSG_DONTWAIT)<0 && errno==EAGAIN;
}
static int faceWork(bool enroll,std::string &feature,unsigned token,uid_t owner,int client,const void *reference=nullptr) {
    if(!captureActive(owner,client) || token!=faceCancel.load())return 26;
    int channel[2];
    if(socketpair(AF_UNIX,SOCK_STREAM,0,channel)!=0)return 20;
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions,channel[1],STDIN_FILENO);
    posix_spawn_file_actions_adddup2(&actions,channel[1],STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&actions,STDERR_FILENO,"/dev/null",O_WRONLY,0);
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr,POSIX_SPAWN_CLOEXEC_DEFAULT);
    char *args[]={const_cast<char*>(kWorker),const_cast<char*>(enroll?"--enroll":"--match"),nullptr};
    char *envp[]={nullptr};
    pid_t pid=-1;
    int err=posix_spawn(&pid,kWorker,&actions,&attr,args,envp);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    close(channel[1]);
    if(err){close(channel[0]);return 20;}
    if(!enroll && write(channel[0],reference ? reference : faceSession.reference,512)!=512){kill(pid,SIGKILL);waitpid(pid,nullptr,0);close(channel[0]);return 20;}
    shutdown(channel[0],SHUT_WR);
    int status=0,rc=20;
    for(int i=0;;++i){
        auto w=waitpid(pid,&status,WNOHANG);
        if(w<0 && errno==EINTR)continue;
        if(w<0)break;
        if(w>0){if(WIFEXITED(status))rc=WEXITSTATUS(status);break;}
        if(i>=115 || faceCancel.load()!=token || !captureActive(owner,client)){
            kill(pid,SIGKILL);while(waitpid(pid,nullptr,0)<0&&errno==EINTR){}
            rc=i>=115?22:26;break;
        }
        usleep(100000);
    }
    if(rc==0 && enroll){
        feature.resize(512);
        if(recv(channel[0],feature.data(),512,MSG_WAITALL)!=512)rc=20;
    }
    close(channel[0]);
    if(token!=faceCancel.load() || !captureActive(owner,client))return 26;
    return rc;
}
static std::string faceError(int rc){
    switch(rc){
        case kCameraBlocked:return "face_camera_blocked";
        case 21:return "face_camera";
        case 22:return "face_missing";
        case 23:return "face_multiple";
        case 24:return "face_different";
        case 25:return "face_move";
        case 26:return "face_cancel";
        default:return "face_unavailable";
    }
}
static int addFace(const VaultEnvelope& env,bool usePin,const std::string &pass,unsigned token,uid_t owner,int client) {
    if(access(kFacePath,F_OK)==0)return 20;
    std::string feature;
    int rc=faceWork(true,feature,token,owner,client);
    uint8_t salt[kSaltLen],iv[kIvLen];
    VaultSlot sealed;
    if(!rc && !(randomBytes(salt,sizeof salt) && randomBytes(iv,sizeof iv) &&
        encryptSlot(pass,feature,bindingFor(env, usePin),getHardwareUuid(),"face-template",salt,iv,kDefaultPbkdf2Iters,sealed) &&
        writeTextFileAtomic(kFacePath,json_detail::serializeSlot(sealed),0600,[&](const char *){
            return token==faceCancel.load() && captureActive(owner,client);
        })))rc=20;
    secureZeroString(feature);
    return rc;
}

std::string buildStatusJson() {
    VaultEnvelope env;
    bool vaultExists = (access(kVaultPath, F_OK) == 0);
    bool vaultOk = vaultExists && loadVault(env);
    bool vaultCorrupt = vaultExists && !vaultOk;
    LockoutState lst = loadLockout();
    LockoutDecision dec = evaluateLockout(lst, static_cast<int64_t>(std::time(nullptr)));
    DisplayAlignState dst;
    bool dstPresent = loadDisplayState(dst);

    std::string fallbackUser = kDefaultUser;
    std::string autoUser;
    if (getAutoLoginUser(autoUser)) fallbackUser = autoUser;

    std::string resp = "{";
    resp += "\"ok\":true";
    resp += ",\"authdbEnabled\":" + jsonBool(isAuthDbEnabled());
    resp += ",\"autoLoginEnabled\":" + jsonBool(isAutoLoginEnabled());
    resp += ",\"devAutoLoginBootArg\":" + jsonBool(isDevAutoLoginBootArgEnabled());
    resp += ",\"bootAutoLoginDone\":" + jsonBool(hasBootAutoLoginMarker());
    resp += ",\"vaultPresent\":" + jsonBool(vaultOk);
    resp += ",\"vaultCorrupt\":" + jsonBool(vaultCorrupt);
    resp += ",\"username\":\"" + json_detail::escape(vaultOk ? env.username : fallbackUser) + "\"";
    resp += ",\"pinEnabled\":" + jsonBool(vaultOk && env.pinSlot.enabled);
    resp += ",\"pinLength\":" + std::to_string(vaultOk && env.pinSlot.enabled ? env.pinSlot.pinLength : 4u);
    resp += ",\"faceAvailable\":" + jsonBool(access(kWorker,X_OK)==0);
    resp += ",\"faceEnrolled\":" + jsonBool(access(kFacePath,R_OK)==0);
    resp += ",\"faceVisible\":" + jsonBool(faceVisible());
    resp += ",\"faceReady\":" + jsonBool(vaultOk && faceSession.valid(env));
    resp += ",\"patternEnabled\":" + jsonBool(vaultOk && env.patternSlot.enabled);
    resp += ",\"defaultMode\":\"" + json_detail::escape(vaultOk ? env.defaultMode : "pin") + "\"";
    resp += ",\"handedness\":\"" + json_detail::escape(vaultOk ? env.handedness : "center") + "\"";
    resp += ",\"hidePattern\":" + jsonBool(vaultOk && env.hidePattern);
    resp += ",\"failCount\":" + std::to_string(dec.failCount);
    resp += ",\"cooldownRemaining\":" + std::to_string(dec.cooldownRemaining);
    resp += ",\"triesUntilNextLock\":" + std::to_string(dec.triesUntilNextLock);
    resp += ",\"forceNativePassword\":" + jsonBool(dec.forceNativePassword);
    resp += ",\"displayStatePresent\":" + jsonBool(dstPresent);
    resp += ",\"displayRotationDeg\":" + std::to_string(dstPresent ? dst.rotationDeg : 0u);
    resp += ",\"displayScaleMilli\":" + std::to_string(dstPresent ? dst.scaleMilli : kDefaultScaleMilli);
    resp += ",\"autoRotateEnable\":" + jsonBool(dstPresent ? dst.autoRotateEnable : true);
    resp += ",\"rotationLocked\":" + jsonBool(dstPresent ? dst.rotationLocked : false);
    resp += "}";
    return resp;
}

std::string buildDisplayStateJson() {
    DisplayAlignState dst;
    bool present = loadDisplayState(dst);
    std::string resp = "{";
    resp += "\"ok\":true";
    resp += ",\"present\":" + jsonBool(present);
    resp += ",\"rotationDeg\":" + std::to_string(present ? dst.rotationDeg : 0u);
    resp += ",\"scaleMilli\":" + std::to_string(present ? dst.scaleMilli : kDefaultScaleMilli);
    resp += ",\"autoRotateEnable\":" + jsonBool(present ? dst.autoRotateEnable : true);
    resp += ",\"rotationLocked\":" + jsonBool(present ? dst.rotationLocked : false);
    resp += "}";
    return resp;
}

std::string errJson(const std::string &code, const std::string &detail = "") {
    std::string r = "{\"ok\":false,\"error\":\"" + json_detail::escape(code) + "\"";
    if (!detail.empty()) r += ",\"detail\":\"" + json_detail::escape(detail) + "\"";
    r += "}";
    return r;
}

// Changing the template or pattern invalidates this opt-in. It is independent
// of automatic login-window matching. The identifier contains no face data.
static constexpr char kSudoFace[]="/Library/Application Support/org.elden.EldenUnlock/sudo-face.enabled";
static std::string faceConsentID(const VaultEnvelope &env) {
    struct stat st{};
    if((!env.patternSlot.enabled && !env.pinSlot.enabled) || stat(kFacePath,&st)!=0)return {};
    std::string patSalt = env.patternSlot.enabled ? toHex(env.patternSlot.salt,kSaltLen) : "-";
    std::string pinSalt = env.pinSlot.enabled ? toHex(env.pinSlot.salt,kSaltLen) : "-";
    return env.username+"|"+patSalt+"|"+pinSalt+"|"+std::to_string(st.st_ino)+"|"+
           std::to_string(st.st_mtimespec.tv_sec)+"|"+std::to_string(st.st_mtimespec.tv_nsec);
}
// Only an explicitly enabled purpose receives an encrypted reference. The
// system keychain holds a separate random key, never a pattern or login secret.
static unsigned sudoMisses=0;
static bool faceGrant(const VaultEnvelope &env,std::string *out=nullptr,
                      const char *path=kSudoFace,const char *purpose="sudo-face-v1") {
    std::string id=faceConsentID(env),stored;
    VaultSlot slot;
    if(id.empty() || !readTextFile(path,stored) || stored.find(id+"\n")!=0 ||
       !json_detail::parseSlot(stored.substr(id.size()+1),slot) || slot.ciphertext.size()!=512)return false;
    if(!out)return true;
    elden_sudo::SystemKey key(strcmp(purpose,"sudo-face-v1")!=0);
    if(!key.read())return false;
    std::string secret(reinterpret_cast<char *>(key.bytes),sizeof key.bytes);
    bool ok=decryptSlot(slot,secret,id,getHardwareUuid(),env.version,purpose,*out) && out->size()==512;
    secureZeroString(secret);
    return ok;
}
static bool enableFaceGrant(const VaultEnvelope &env,const std::string &pass,
                            const char *path=kSudoFace,const char *purpose="sudo-face-v1") {
    std::string id=faceConsentID(env),vector;
    VaultSlot wrapped;
    if(id.empty())return false;
    elden_sudo::SystemKey key(strcmp(purpose,"sudo-face-v1")!=0);
    const std::string hw=getHardwareUuid();
    uint8_t salt[kSaltLen],iv[kIvLen];
    bool ok=!hw.empty() && decryptFaceTemplate(env,pass,hw,vector)
        && vector.size()==512 && randomBytes(salt,sizeof salt) && randomBytes(iv,sizeof iv);
    // A new ad-hoc build cannot necessarily read the old keychain item.
    // Only provision a replacement after verifying the account password and
    // opening the enrolled template. Never overwrite a disabled opt-in.
    if(ok && !key.read(true))ok=key.erase() && key.read(true);
    if(ok) {
        std::string secret(reinterpret_cast<char *>(key.bytes),sizeof key.bytes);
        ok=encryptSlot(secret,vector,id,hw,purpose,salt,iv,kDefaultPbkdf2Iters,wrapped);
        secureZeroString(secret);
    }
    // Keep the opt-in record available for retry until its replacement verifies.
    if(ok)ok=writeTextFileAtomic(path,id+"\n"+json_detail::serializeSlot(wrapped),0600,[&](const char *staged){
        std::string checked;
        bool valid=faceGrant(env,&checked,staged,purpose) && checked==vector;
        secureZeroString(checked);
        return valid;
    });
    secureZeroString(vector);
    return ok;
}
static bool revokeFaceGrant() {
    if(unlink(kSudoFace)!=0 && errno!=ENOENT)return false;
    elden_sudo::SystemKey{}.erase();
    sudoMisses=0;
    return true;
}

// One foreground sudo conversation, scoped to the kernel-reported peer PID,
// its own child process, the console account and the lifetime of the socket.
// Only a successful slot check can complete this one pending request.
struct SudoRequest {
    pid_t pid=-1;
    uid_t uid=0;
    int fd=-1;
    std::string tty;
    double until=0;
    double matchedUntil=0;
    bool active() const {
        if(pid<=1 || NSProcessInfo.processInfo.systemUptime>=until ||
           !faceVisible(uid) || elden_sudo::state()!=elden_sudo::State::enabled)return false;
        char byte;
        return recv(fd,&byte,1,MSG_DONTWAIT|MSG_PEEK)<0 && errno==EAGAIN;
    }
    bool owns(const PeerInfo &peer) const {
        if(peer.uid!=uid || !active())return false;
        struct proc_bsdinfo info{};
        return proc_pidinfo(peer.pid,PROC_PIDTBSDINFO,0,&info,sizeof info)==sizeof info &&
               info.pbi_ppid==static_cast<uint32_t>(pid);
    }
};
static SudoRequest pendingSudo;

static std::string awaitSudo(const PeerInfo &peer,const std::string &req) {
    uint64_t uid=0;
    std::string tty;
    if(peer.path!="/usr/bin/sudo" || !json_detail::findJsonU64(req,"uid",uid) ||
       uid<501 || uid>=UINT32_MAX || (peer.uid!=0 && peer.uid!=uid) ||
       !json_detail::findJsonString(req,"terminal",tty) || tty.size()<5 || tty.size()>12 ||
       tty.compare(0,4,"ttys") || tty.find_first_not_of("0123456789",4)!=std::string::npos)
        return errJson("unauthorized");
    std::unique_lock<std::mutex> guard(gStateMutex);
    VaultEnvelope env;
    struct passwd pw{},*found=nullptr;
    char buf[16384];
    auto dec=evaluateLockout(loadLockout(),std::time(nullptr));
    if(pendingSudo.pid!=-1 || !dec.allowed || dec.forceNativePassword ||
       getpwuid_r(uid,&pw,buf,sizeof buf,&found) || !found || !loadVault(env) ||
       env.username!=pw.pw_name || (!env.pinSlot.enabled && !env.patternSlot.enabled))
        return errJson("use_password");
    pendingSudo={peer.pid,static_cast<uid_t>(uid),peer.socketFd,tty,
                 NSProcessInfo.processInfo.systemUptime+48};
    if(pendingSudo.active() && write(peer.socketFd,"?",1)==1) {
        while(pendingSudo.pid==peer.pid && pendingSudo.active()) {
            guard.unlock();
            usleep(150000);
            guard.lock();
        }
    }
    if(pendingSudo.pid==peer.pid)pendingSudo={};
    return "";
}

static bool desktopPassword(const std::string &req,const std::string &user,std::string *verified=nullptr) {
    @autoreleasepool {
        NSData *data=[NSData dataWithBytesNoCopy:const_cast<char *>(req.data()) length:req.size() freeWhenDone:NO];
        id obj=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if(![obj isKindOfClass:NSDictionary.class])return false;
        NSString *pw=obj[@"password"];
        if(![pw isKindOfClass:NSString.class] || !pw.length || pw.length>1024 ||
           strlen(pw.UTF8String)!=[pw lengthOfBytesUsingEncoding:NSUTF8StringEncoding])return false;
        std::string pass=pw.UTF8String;
        bool ok=verifyMacOSPassword(user,pass);
        if(ok && verified)*verified=pass;
        secureZeroString(pass);
        return ok;
    }
}

// A settings window keeps a random key. Only this daemon has the matching
// in-memory ciphertext. Neither half alone can change a setting. This session
// is never accepted by the login, sudo or Authorization Services paths.
struct SettingsSession {
    uid_t uid=0;
    pid_t pid=-1;
    double until=0;
    bool hasKeyHash=false;
    uint8_t keyHash[CC_SHA256_DIGEST_LENGTH]{};
    VaultSlot sealed;
    void clear(){
        secureZero(sealed.ciphertext.data(),sealed.ciphertext.size());
        secureZero(keyHash,sizeof keyHash);
        hasKeyHash=false;
        sealed={}; pid=-1; uid=0; until=0;
    }
    double now() const {return NSProcessInfo.processInfo.systemUptime;}
    void touch(){
        until=now()+300;
        const double expected=until;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,301LL*NSEC_PER_SEC),
            dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
                std::lock_guard<std::mutex> guard(gStateMutex);
                if(until==expected)clear();
            });
    }
    bool open(const PeerInfo &peer,const std::string &user,const std::string &password,std::string &key){
        clear();
        uint8_t bytes[32],salt[kSaltLen],iv[kIvLen];
        if(!randomBytes(bytes,sizeof bytes))return false;
        key=toHex(bytes,sizeof bytes);
        secureZero(bytes,sizeof bytes);
        if(!randomBytes(salt,sizeof salt) || !randomBytes(iv,sizeof iv) ||
           !encryptSlot(key,password,user,getHardwareUuid(),"settings",salt,iv,kMinPbkdf2Iters,sealed)){
            secureZeroString(key);
            clear();
            return false;
        }
        CC_SHA256(key.data(),static_cast<CC_LONG>(key.size()),keyHash);
        hasKeyHash=true;
        pid=peer.pid; uid=peer.uid; touch();
        return true;
    }
    bool matchesClose(const PeerInfo &peer,const std::string &req) const {
        if(pid!=peer.pid || uid!=peer.uid)return false;
        std::string key;
        if(!json_detail::findJsonString(req,"session",key) || key.empty())return true;
        if(!hasKeyHash)return false;
        uint8_t digest[CC_SHA256_DIGEST_LENGTH]{};
        CC_SHA256(key.data(),static_cast<CC_LONG>(key.size()),digest);
        secureZeroString(key);
        uint8_t diff=0;
        for(size_t i=0;i<sizeof digest;++i)diff |= static_cast<uint8_t>(digest[i] ^ keyHash[i]);
        secureZero(digest,sizeof digest);
        return diff==0;
    }
    bool verify(const PeerInfo &peer,const std::string &user,const std::string &req,std::string *out=nullptr){
        std::string key,pw;
        bool ok=pid==peer.pid && uid==peer.uid && now()<until && settingsUser(peer)==user &&
            json_detail::findJsonString(req,"session",key) && key.size()==64 &&
            decryptSlot(sealed,key,user,getHardwareUuid(),kVaultVersion,"settings",pw) &&
            verifyMacOSPassword(user,pw);
        secureZeroString(key);
        if(ok){
            touch();
            if(out)*out=pw;
        }else if(peer.pid==pid)clear();
        secureZeroString(pw);
        return ok;
    }
};
static SettingsSession settingsSession;

static constexpr char kAdminFace[]="/Library/Application Support/org.elden.EldenUnlock/admin-face.enabled";
static constexpr char kAdminPurpose[]="admin-face-v1";
static unsigned adminMisses=0;
static bool disableAdminFace() {
    if(unlink(kAdminFace)!=0 && errno!=ENOENT)return false;
    elden_sudo::SystemKey(true).erase();
    adminMisses=0;
    return true;
}
static bool adminEnabled() {
    for(NSString *group in elden_admin::groups())if(elden_admin::active(group))return true;
    return false;
}
static bool needsRenewal(const VaultEnvelope &env,bool admin) {
    const char *path=admin?kAdminFace:kSudoFace;
    const char *purpose=admin?kAdminPurpose:"sudo-face-v1";
    if(!faceGrant(env,nullptr,path,purpose))return false;
    std::string feature;
    bool valid=faceGrant(env,&feature,path,purpose);
    secureZeroString(feature);
    return !valid;
}
static std::string renewFaceGrants(const VaultEnvelope &env,const std::string &verified) {
    std::string result;
    if(elden_sudo::state()==elden_sudo::State::enabled && needsRenewal(env,false))
        result+=",\"renewedSudo\":"+jsonBool(enableFaceGrant(env,verified));
    if(adminEnabled() && needsRenewal(env,true))
        result+=",\"renewedAdmin\":"+jsonBool(enableFaceGrant(env,verified,kAdminFace,kAdminPurpose));
    return result;
}
static std::string adminState(const VaultEnvelope &env) {
    std::string status=",\"adminAvailable\":"+jsonBool(elden_admin::installed())+
        ",\"adminFace\":"+jsonBool(faceGrant(env,nullptr,kAdminFace,kAdminPurpose))+
        ",\"adminGroups\":{";
    bool first=true,anyActive=false;
    for(NSString *group in elden_admin::groups()){
        if(!first)status+=",";
        first=false;
        bool active=elden_admin::active(group);
        anyActive|=active;
        status+=std::string("\"")+group.UTF8String+"\":"+
           (active ? "1" : elden_admin::pending(group) ? "-1" : "0");
    }
    return status+"},\"renewSudo\":"+jsonBool(elden_sudo::state()==elden_sudo::State::enabled && needsRenewal(env,false))+
             ",\"renewAdmin\":"+jsonBool(anyActive && needsRenewal(env,true));
}
static std::string adminConfigure(const std::string &cmd,const std::string &req,
                                  const PeerInfo &peer,const VaultEnvelope &env,const std::string &user) {
    bool enable=cmd=="admin_enable";
    std::string group,verified;
    if(!json_detail::findJsonString(req,"scope",group))return errJson("bad_request");
    NSString *name=[NSString stringWithUTF8String:group.c_str()];
    if(!name || (!elden_admin::groups()[name] && group!="face"))return errJson("bad_request");
    if(!settingsSession.verify(peer,user,req,enable && group=="face"?&verified:nullptr) ||
       settingsUser(peer)!=user || !elden_admin::account(peer.uid,user)){
        secureZeroString(verified);
        return errJson("session_expired");
    }
    if(group=="face"){
        bool ok=enable ? adminEnabled() && enableFaceGrant(env,verified,kAdminFace,kAdminPurpose)
                       : disableAdminFace();
        secureZeroString(verified);
        if(!ok)return errJson("face_setup");
        adminMisses=0;
    } else {
        if(enable && !(env.pinSlot.enabled || env.patternSlot.enabled))return errJson("vault_missing");
        // A previous last-scope restore may have stopped before retiring consent.
        if(enable && !adminEnabled() && !disableAdminFace())return errJson("face_cleanup");
        if(!elden_admin::configure(name,enable))return errJson("admin_config");
        if(!enable && !adminEnabled() && !disableAdminFace())return errJson("face_cleanup");
    }
    return R"({"ok":true})";
}

// Short-lived, single-use interactive session. The UI supplies neither a
// username nor a target UID. The kernel identifies the console account.
struct AdminSession {
    pid_t helper=-1;
    uid_t uid=0;
    std::string nonce,right;
    double expiry=0;
    bool scanning=false;
    bool live() const {
        return helper>1 && expiry>NSProcessInfo.processInfo.systemUptime && faceVisible(uid);
    }
    bool owns(const PeerInfo &peer,const std::string &id,const std::string &scope) const {
        return helper==peer.pid && nonce==id && right==scope && live();
    }
};
// Cancellation must not wait for gStateMutex, which covers the camera worker.
static std::mutex adminMutex;
static AdminSession adminSession;
static std::string finishAdmin(const PeerInfo &peer,const VaultEnvelope &env,
                               LockoutState &state,int64_t now,unsigned token) {
    AdminSession request;
    {
        std::lock_guard<std::mutex> guard(adminMutex);
        request=adminSession;
        adminSession={};
    }
    if(request.helper!=peer.pid || token!=faceCancel.load() || !request.live() ||
       !elden_admin::eligibleRight([NSString stringWithUTF8String:request.right.c_str()]) ||
       !elden_admin::account(request.uid,env.username) ||
       !captureActive(request.uid,peer.socketFd))return errJson("expired");
    adminMisses=0;
    recordSuccessfulAuth(state,now);
    saveLockout(state);
    return "{\"ok\":true,\"verifiedUID\":"+std::to_string(request.uid)+"}";
}

static std::string configureLogin(const std::string &req, const PeerInfo &peer,
                                  const std::string &user, bool pin) {
    @autoreleasepool {
        NSData *data = [NSData dataWithBytesNoCopy:const_cast<char *>(req.data()) length:req.size() freeWhenDone:NO];
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![obj isKindOfClass:NSDictionary.class]) return errJson("bad_request");
        NSString *value = obj[@"secret"];
        if (![value isKindOfClass:NSString.class] || !value.length || value.length > 17 ||
            strlen(value.UTF8String) != [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding])
            return errJson("bad_request");
        VaultEnvelope env;
        if (!loadVault(env)) {
            if (access(kVaultPath,F_OK)==0 || errno!=ENOENT) return errJson("vault_corrupt");
            env = VaultEnvelope{};
        }
        if (!env.username.empty() && env.username != user) return errJson("wrong_user");
        const bool hadLoginMethod = env.pinSlot.enabled || env.patternSlot.enabled;
        const bool hasFace = access(kFacePath,F_OK)==0;
        std::string password, secret(value.UTF8String);
        uint8_t salt[kSaltLen], iv[kIvLen];
        bool authenticated = settingsSession.verify(peer,user,req,&password);
        const std::string hwUuid = getHardwareUuid();
        const std::string prevUuid = loadPrevHardwareUuid();
        const bool hadSudoFace = (elden_sudo::state() == elden_sudo::State::enabled) &&
                                 faceGrant(env, nullptr, kSudoFace, "sudo-face-v1");
        const bool hadAdminFace = adminEnabled() &&
                                  faceGrant(env, nullptr, kAdminFace, kAdminPurpose);
        std::string existingFaceVec;
        bool faceBoundToPin = false;
        bool hasMigratableFace = false;
        bool faceFromPrevUuid = false;
        if (authenticated && hasFace) {
            hasMigratableFace = decryptFaceTemplate(env, password, hwUuid, existingFaceVec, &faceBoundToPin);
            if (!hasMigratableFace && !prevUuid.empty() && prevUuid != hwUuid) {
                secureZeroString(existingFaceVec);
                hasMigratableFace = decryptFaceTemplate(env, password, prevUuid, existingFaceVec, &faceBoundToPin);
                faceFromPrevUuid = hasMigratableFace;
            }
        }
        bool ok = authenticated && randomBytes(salt,sizeof salt) && randomBytes(iv,sizeof iv) &&
            replaceLoginSlot(env,pin,false,user,hwUuid,password,secret,salt,iv);
        secureZeroString(secret);
        if (!authenticated) {
            secureZeroString(password);
            secureZeroString(existingFaceVec);
            return errJson("session_expired");
        }
        if (!ok || settingsUser(peer)!=user || !saveVault(env)) {
            secureZeroString(password);
            secureZeroString(existingFaceVec);
            return errJson("save_failed");
        }
        if (hasMigratableFace && (faceBoundToPin == pin || faceFromPrevUuid)) {
            uint8_t fSalt[kSaltLen] = {}, fIv[kIvLen] = {};
            VaultSlot fRe;
            if (randomBytes(fSalt, sizeof fSalt) && randomBytes(fIv, sizeof fIv) &&
                encryptSlot(password, existingFaceVec, bindingFor(env, faceBoundToPin), hwUuid,
                            "face-template", fSalt, fIv, kDefaultPbkdf2Iters, fRe)) {
                (void)writeTextFileAtomic(kFacePath, json_detail::serializeSlot(fRe), 0600);
            }
        }
        if (hadSudoFace) (void)enableFaceGrant(env, password, kSudoFace, "sudo-face-v1");
        if (hadAdminFace) (void)enableFaceGrant(env, password, kAdminFace, kAdminPurpose);
        if (!prevUuid.empty()) {
            markPrevHardwareUuidSlotMigrated(prevUuid, pin, pin ? env.patternSlot.enabled : env.pinSlot.enabled);
        }
        secureZeroString(password);
        secureZeroString(existingFaceVec);
        faceSession.clear();
        auto state = loadLockout();
        recordSuccessfulAuth(state,static_cast<int64_t>(std::time(nullptr)));
        saveLockout(state);
        bool authdbNow = isAuthDbEnabled();
        bool autoEnabled = false;
        if (!hadLoginMethod && !authdbNow && access(kPluginBundle, R_OK) == 0 &&
            elden_admin::account(peer.uid, user)) {
            std::string authErr;
            if (enableAuthDb(authErr)) {
                authdbNow = true;
                autoEnabled = true;
            }
        }
        return std::string("{\"ok\":true,\"authdbEnabled\":") + jsonBool(authdbNow) +
               ",\"authdbAutoEnabled\":" + jsonBool(autoEnabled) + "}";
    }
}

static std::string authdbConfigure(const std::string &cmd, const std::string &req,
                                   const PeerInfo &peer, const VaultEnvelope &env,
                                   const std::string &user) {
    const bool enable = (cmd == "authdb_enable");
    if (!settingsSession.verify(peer, user, req) || settingsUser(peer) != user) {
        return errJson("session_expired");
    }
    if (!elden_admin::account(peer.uid, user)) {
        return errJson("admin_required");
    }
    if (enable) {
        if (access(kPluginBundle, R_OK) != 0) return errJson("plugin_missing");
        if (!(env.pinSlot.enabled || env.patternSlot.enabled) || env.username != user) {
            return errJson("vault_missing");
        }
        std::string err;
        if (!enableAuthDb(err)) return errJson("authdb_enable_failed", err);
    } else {
        std::string err;
        if (!disableAuthDb(false, err, user)) return errJson("authdb_disable_failed", err);
    }
    return std::string("{\"ok\":true,\"authdbEnabled\":") + jsonBool(isAuthDbEnabled()) + "}";
}

std::string handleRequest(const std::string &req, const PeerInfo &peer) {
    std::string cmd;
    if (!json_detail::findJsonString(req, "cmd", cmd)) {
        return errJson("bad_request", "missing cmd");
    }

    const bool login=peer.isSecurityAgentHelper && peer.path==kHelper;
    const bool setup = cmd=="setup_pin" || cmd=="setup_pattern";
    if(cmd=="sudo_begin")return awaitSudo(peer,req);
    const bool sudoAuth=cmd=="sudo_pin" || cmd=="sudo_pattern";
    const bool sudoFace=cmd=="sudo_face_scan" || cmd=="sudo_face_confirm";
    const bool sudoFaceToggle=cmd=="sudo_face_enable" || cmd=="sudo_face_disable";
    const bool sudoUI=sudoFace || sudoAuth || cmd=="sudo_status" || cmd=="sudo_cancel";
    const bool sudoToggle=sudoFaceToggle || cmd=="sudo_enable" || cmd=="sudo_disable";
    const bool adminToggle=cmd=="admin_enable" || cmd=="admin_disable";
    const bool authdbToggle=cmd=="authdb_enable" || cmd=="authdb_disable";
    const bool adminAuth=cmd=="admin_pin" || cmd=="admin_pattern";
    const bool adminUI=adminAuth || cmd=="admin_status" || cmd=="admin_scan" || cmd=="admin_cancel";
    if(adminUI && !login)return errJson("unauthorized");
    if(cmd=="admin_cancel"){
        std::string scope,id;
        if(!json_detail::findJsonString(req,"scope",scope) ||
           !json_detail::findJsonString(req,"session",id) || id.size()!=36)return errJson("bad_request");
        std::lock_guard<std::mutex> guard(adminMutex);
        if(!adminSession.owns(peer,id,scope))return errJson("expired");
        if(adminSession.scanning)++faceCancel;
        adminSession={};
        return R"({"ok":true})";
    }
    if(cmd=="settings_close"){
        std::lock_guard<std::mutex> guard(gStateMutex);
        if(settingsSession.matchesClose(peer,req))settingsSession.clear();
        return R"({"ok":true})";
    }
    const bool management = cmd=="settings_open" || adminToggle || authdbToggle || setup || sudoUI || sudoToggle || cmd=="settings_status" || cmd=="settings_cancel" ||
                            cmd=="settings_enroll" || cmd=="settings_enroll_pin" || cmd=="settings_remove";
    const char *accessError=nullptr;
    const std::string user = management ? settingsUser(peer,&accessError) : std::string();
    if (management && user.empty()) return errJson(accessError);
    if (cmd=="settings_cancel") {
        ++faceCancel;
        return R"({"ok":true})";
    }
    if (!login && (cmd == "face_cancel" || cmd == "verify_face" || cmd == "handoff_failed"))
        return errJson("unauthorized");
    const unsigned token = faceCancel.load();
    const bool loginVerify = login && (cmd == "verify_face" || cmd == "verify_pin" ||
                                        cmd == "verify_pattern" || cmd == "verify_native");
    LoginAttempt verification;
    if (loginVerify || cmd == "face_cancel") {
        if (!verification.begin(peer, req, cmd)) return errJson("expired");
        if (cmd == "face_cancel") return R"({"ok":true})";
        if (cmd == "verify_face" && !faceVisible()) return errJson("face_cancel");
    }
    if (login && cmd == "touch_release") {
        uint64_t epoch = 0;
        (void)json_detail::findJsonU64(req, "uiEpoch", epoch);
        std::lock_guard<std::mutex> guard(gPhaseMutex);
        if (peer.pid != gTouchOwner || epoch != gTouchEpoch) return errJson("expired");
        ++faceCancel;
    }
    const bool enroll = cmd=="settings_enroll" || cmd=="settings_enroll_pin";
    const bool remove = cmd=="settings_remove";
    std::lock_guard<std::mutex> lock(gStateMutex);
    if (verification.ownsTouch) {
        std::lock_guard<std::mutex> guard(gPhaseMutex);
        if (!verification.matchesLocked(peer)) return errJson("expired");
    }
    const int64_t now = static_cast<int64_t>(std::time(nullptr));

    if (loginVerify) settingsSession.clear();
    if(adminUI) {
        std::string scope,id;
        VaultEnvelope env;
        struct stat st{};
        auto state=loadLockout();
        auto dec=evaluateLockout(state,now);
        if(!json_detail::findJsonString(req,"scope",scope) ||
           !json_detail::findJsonString(req,"session",id) || id.size()!=36 ||
           !loadVault(env) || stat("/dev/console",&st) || !faceVisible(st.st_uid) ||
           !dec.allowed || dec.forceNativePassword)return errJson("use_password");
        NSString *right=[NSString stringWithUTF8String:scope.c_str()];
        if(!right || !elden_admin::eligibleRight(right) || !elden_admin::account(st.st_uid,env.username))
            return errJson("use_password");
        std::unique_lock<std::mutex> guard(adminMutex);
        if(cmd=="admin_status"){
            if(adminSession.live() && adminSession.helper!=peer.pid &&
                kill(adminSession.helper,0)==0)return errJson("busy");
            adminSession={peer.pid,st.st_uid,id,scope,NSProcessInfo.processInfo.systemUptime+55};
            return "{\"ok\":true,\"pinEnabled\":"+jsonBool(env.pinSlot.enabled)+
                ",\"patternEnabled\":"+jsonBool(env.patternSlot.enabled)+
                ",\"adminFace\":"+jsonBool(adminMisses<3 && faceGrant(env,nullptr,kAdminFace,kAdminPurpose))+"}";
        }
        if(!adminSession.owns(peer,id,scope))return errJson("expired");
        if(cmd=="admin_scan"){
            adminSession.scanning=true;
            guard.unlock();
            std::string reference,unused;
            bool ready=adminMisses<3 && faceGrant(env,&reference,kAdminFace,kAdminPurpose);
            int rc=ready ? faceWork(false,unused,token,st.st_uid,peer.socketFd,reference.data()) : 0;
            secureZeroString(reference);
            guard.lock();
            adminSession.scanning=false;
            guard.unlock();
            if(!ready)return errJson("face_setup");
            if(rc==24 && ++adminMisses>=3)return errJson("face_manual");
            if(rc)return errJson(faceError(rc));
            return finishAdmin(peer,env,state,now,token);
        }
    }
    if (management) {
        if (settingsUser(peer,&accessError)!=user) return errJson(accessError);
        if (setup) return configureLogin(req,peer,user,cmd=="setup_pin");
        VaultEnvelope current;
        if (loadVault(current) && current.username!=user) return errJson("wrong_user");
        if(cmd=="settings_open"){
            std::string password,key;
            if(!desktopPassword(req,user,&password) || settingsUser(peer)!=user){
                secureZeroString(password);
                return errJson("wrong_password");
            }
            bool ok=settingsSession.open(peer,user,password,key);
            auto renewal=ok ? renewFaceGrants(current,password) : std::string();
            secureZeroString(password);
            if(!ok)return errJson("save_failed");
            auto result="{\"ok\":true,\"settingsKey\":\""+key+"\""+renewal+"}";
            secureZeroString(key);
            return result;
        }
        if(adminToggle)return adminConfigure(cmd,req,peer,current,user);
        if(authdbToggle)return authdbConfigure(cmd,req,peer,current,user);
        if (cmd=="settings_remove" && req.find("\"session\"") != std::string::npos) {
            if (!settingsSession.verify(peer, user, req) || settingsUser(peer) != user) {
                return errJson("session_expired");
            }
            faceSession.clear();
            if (!disableAdminFace() || !revokeFaceGrant() || (unlink(kFacePath) != 0 && errno != ENOENT)) {
                return errJson("face_cleanup");
            }
            return R"({"ok":true})";
        }
        if (cmd=="settings_status") {
            auto result=buildStatusJson();
            result.pop_back();
            auto state=elden_sudo::state();
            return result+adminState(current)+
                    ",\"authdbPluginInstalled\":"+jsonBool(access(kPluginBundle,R_OK)==0)+
                    ",\"isAdmin\":"+jsonBool(elden_admin::account(peer.uid,user))+
                    R"(,"sudoFaceEnabled":)"+jsonBool(faceGrant(current))+
                    ",\"sudoEnabled\":"+jsonBool(state==elden_sudo::State::enabled)+
                    ",\"sudoAvailable\":"+jsonBool(elden_sudo::available())+
                    ",\"sudoConflict\":"+jsonBool(state==elden_sudo::State::foreign)+"}";
        }
        if (sudoToggle) {
            const bool enable=cmd=="sudo_enable";
            std::string verified;
            if (!settingsSession.verify(peer,user,req,cmd=="sudo_face_enable" ? &verified : nullptr) || settingsUser(peer)!=user) {
                secureZeroString(verified);
                return errJson("session_expired");
            }
            if(sudoFaceToggle) {
                if(cmd=="sudo_face_disable") {
                    pendingSudo.matchedUntil=0;
                    if(!revokeFaceGrant())return errJson("save_failed");
                } else {
                    bool ok=elden_sudo::state()==elden_sudo::State::enabled && enableFaceGrant(current,verified);
                    secureZeroString(verified);
                    if(!ok)return errJson("face_setup");
                    sudoMisses=0;
                }
                return R"({"ok":true})";
            }
            if (enable && !(current.patternSlot.enabled || current.pinSlot.enabled)) return errJson("vault_missing");
            if (enable && elden_sudo::state()==elden_sudo::State::absent && !revokeFaceGrant())
                return errJson("face_cleanup");
            if (!elden_sudo::configure(enable)) return errJson("sudo_config");
            if (!enable) {
                pendingSudo={};
                if(!revokeFaceGrant())return errJson("face_cleanup");
            }
            return R"({"ok":true})";
        }
        if(sudoUI) {
            if(!pendingSudo.owns(peer))return errJson("expired");
            if(cmd=="sudo_cancel"){pendingSudo={};return R"({"ok":true})";}
            if(sudoFace) {
                auto state=loadLockout();
                auto dec=evaluateLockout(state,now);
                if(!dec.allowed || dec.forceNativePassword || !faceGrant(current) ||
                   sudoMisses>=3)return errJson("face_manual");
                if(cmd=="sudo_face_scan") {
                    pendingSudo.matchedUntil=0;
                    std::string unused;
                    std::string reference;
                    if(!faceGrant(current,&reference)){secureZeroString(reference);return errJson("face_setup");}
                    int rc=faceWork(false,unused,token,peer.uid,peer.socketFd,reference.data());
                    secureZeroString(reference);
                    if(rc==24 && ++sudoMisses>=3) {
                        return errJson("face_manual");
                    }
                    if(rc)return errJson(faceError(rc));
                    if(!pendingSudo.owns(peer) || sudoMisses>=3)return errJson("expired");
                    pendingSudo.matchedUntil=NSProcessInfo.processInfo.systemUptime+8;
                    return R"({"ok":true})";
                }
                const double deadline=pendingSudo.matchedUntil;
                pendingSudo.matchedUntil=0;
                if(deadline<=NSProcessInfo.processInfo.systemUptime)return errJson("expired");
                if(!pendingSudo.owns(peer) || !faceGrant(current) || sudoMisses>=3 ||
                   deadline<=NSProcessInfo.processInfo.systemUptime)return errJson("expired");
                sudoMisses=0;
                recordSuccessfulAuth(state,now);
                saveLockout(state);
                bool sent=write(pendingSudo.fd,"Y",1)==1;
                pendingSudo={};
                return sent ? R"({"ok":true})" : errJson("expired");
            }
            if(sudoAuth) pendingSudo.matchedUntil=0;
            if(cmd=="sudo_status") {
                return "{\"ok\":true,\"terminal\":\""+pendingSudo.tty+"\",\"pinEnabled\":"+
                    jsonBool(current.pinSlot.enabled)+R"(,"sudoFaceEnabled":)"+jsonBool(faceGrant(current))+
                    R"(,"faceReady":)"+jsonBool(sudoMisses<3 && faceGrant(current))+",\"patternEnabled\":"+jsonBool(current.patternSlot.enabled)+"}";
            }
        }
    }
    if (cmd == "status") return buildStatusJson();
    if (cmd == "get_display_state") return buildDisplayStateJson();

    if (cmd == "sync_display_state") {
        if (!peer.isTrustedUi) return errJson("unauthorized");
        DisplayAlignState prev;
        bool hadPrev = loadDisplayState(prev);
        DisplayAlignState next = hadPrev ? prev : DisplayAlignState{};
        uint64_t u64 = 0;
        bool b = false;
        if (json_detail::findJsonU64(req, "rotationDeg", u64)) next.rotationDeg = normalizeDisplayRotationDeg(static_cast<int>(u64));
        if (json_detail::findJsonU64(req, "scaleMilli", u64)) next.scaleMilli = clampDisplayScaleMilli(static_cast<uint32_t>(u64));
        if (json_detail::findJsonBool(req, "autoRotateEnable", b)) next.autoRotateEnable = b;
        if (json_detail::findJsonBool(req, "rotationLocked", b)) next.rotationLocked = b;
        next.hasSaved = true;
        if (!hadPrev || !displayAlignStatesEqual(prev, next)) {
            if (!saveDisplayState(next)) return errJson("display_state_save_failed");
        }
        (void)syncSystemWindowServerDisplayRotation(next.rotationDeg, next.scaleMilli);
        return buildDisplayStateJson();
    }

    if (cmd == "try_boot_autologin") {
        if (!peer.isSecurityAgentHelper) return errJson("unauthorized");
        uint64_t epoch = 0;
        (void)json_detail::findJsonU64(req, "uiEpoch", epoch);
        if (epoch && (epoch < gInvokeEpoch || epoch <= gTouchEpoch)) return errJson("expired");
        gInvokeEpoch = epoch;
        writeUnlockPhase("INVOKE");
        const bool bootArgOn = isDevAutoLoginBootArgEnabled();
        const bool autoLoginOn = isAutoLoginEnabled();
        const bool markerDone = hasBootAutoLoginMarker();
        if (!shouldAllowColdBootAutoLogin(bootArgOn, autoLoginOn, markerDone, peer.isSecurityAgentHelper)) {
            const char *why = !bootArgOn ? "boot_arg_disabled" : !autoLoginOn ? "autologin_disabled" : "already_used_this_boot";
            return errJson(why);
        }
        std::string user;
        if (!getAutoLoginUser(user)) return errJson("autologin_user_missing");
        std::string plainPass;
        if (!readKcPasswordFile(plainPass)) return errJson("kcpassword_missing");
        if (!verifyMacOSPassword(user, plainPass)) {
            secureZeroString(plainPass);
            return errJson("kcpassword_mismatch");
        }
        writeUnlockPhase("UNLOCKING");
        (void)markBootAutoLoginDone();
        LockoutState lst = loadLockout();
        recordSuccessfulAuth(lst, now);
        saveLockout(lst);
        std::string resp = "{\"ok\":true,\"username\":\"" + json_detail::escape(user) +
                           "\",\"password\":\"" + json_detail::escape(plainPass) + "\"}";
        secureZeroString(plainPass);
        return resp;
    }

    if (cmd == "handoff_failed") {
        uint64_t epoch = 0, attempt = 0;
        if (!json_detail::findJsonU64(req, "uiEpoch", epoch) || !epoch ||
            !json_detail::findJsonU64(req, "attempt", attempt) || !attempt) return errJson("bad_request");
        std::lock_guard<std::mutex> guard(gPhaseMutex);
        // A later cancellation can advance gLatestAttempt while the original
        // successful verification still owns the handoff.
        if (peer.pid != gTouchOwner || epoch != gTouchEpoch ||
            gUnlockPhase != "UNLOCKING" || attempt != gHandoffAttempt) return errJson("expired");
        gHandoffAttempt = 0;
        writeUnlockPhaseLocked("SHOWN");
        return R"({"ok":true})";
    }

    if (cmd == "touch_acquire" || cmd == "ui_shown" || cmd == "touch_window_visible" || cmd == "touch_release") {
        if (!login && !peer.isRoot) return errJson("unauthorized");
        uint64_t epoch = 0;
        (void)json_detail::findJsonU64(req, "uiEpoch", epoch);
        {
            std::lock_guard<std::mutex> guard(gPhaseMutex);
            if (cmd == "touch_acquire") {
                if (epoch && (epoch < gInvokeEpoch || epoch < gTouchEpoch)) return errJson("expired");
                if (epoch && epoch == gTouchEpoch) {
                    if (peer.pid != gTouchOwner) return errJson("expired");
                } else {
                    gTouchOwner = peer.pid;
                    gTouchEpoch = epoch;
                    gLatestAttempt = gHandoffAttempt = 0;
                    writeUnlockPhaseLocked("INVOKE");
                }
            } else {
                if (peer.pid != gTouchOwner || epoch != gTouchEpoch) return errJson("expired");
                if (cmd == "touch_release") {
                    gTouchOwner = -1;
                } else {
                    if (!login) return errJson("unauthorized");
                    // Delayed visibility checks may retry, but cannot end UNLOCKING or
                    // restart the 450 ms settle interval after the first visible frame.
                    if (gUnlockPhase == "INVOKE") writeUnlockPhaseLocked("SHOWN");
                    else if (gUnlockPhase != "SHOWN") return errJson("expired");
                }
            }
        }
        if (cmd == "touch_acquire") {
            if (login) settingsSession.clear();
            uint32_t prev = gTouchGuard.acquireDirectTouch();
            gAudioSpinGuard.notifyTouchAcquire();
            return "{\"ok\":true,\"prevMode\":" + std::to_string(prev) + "}";
        }
        if (cmd == "touch_release") {
            gAudioSpinGuard.notifyTouchRelease();
            uint32_t restored = gTouchGuard.releaseDirectTouch();
            return "{\"ok\":true,\"restoredMode\":" + std::to_string(restored) + "}";
        }
        suppressLoginWindowAssistiveKeyboard();
        return R"({"ok":true})";
    }

    if(cmd=="verify_face"){
        VaultEnvelope env;
        auto lst=loadLockout();
        auto dec=evaluateLockout(lst,now);
        if(!dec.allowed || dec.forceNativePassword || !loadVault(env) || !faceSession.valid(env))return errJson("face_manual");
        std::string unused;
        int rc=loginFaceScan([&] {
            const double start=NSProcessInfo.processInfo.systemUptime;
            int result=faceWork(false,unused,token,0,peer.socketFd);
            if(result==20 || result==21)
                os_log(OS_LOG_DEFAULT,"[elden-unlockd] face worker failed rc=%{public}d elapsed_ms=%{public}d",
                       result,int((NSProcessInfo.processInfo.systemUptime-start)*1000));
            return result;
        },[&] {
            return token==faceCancel.load() && captureActive(0,peer.socketFd) && faceSession.valid(env);
        },cameraBlocked,[]{return NSProcessInfo.processInfo.systemUptime;},[]{usleep(100000);});
        if(rc){
            if(rc==24 && ++faceSession.misses>=3){faceSession.clear();return errJson("face_manual");}
            return errJson(faceError(rc));
        }
        std::string pass;
        if(!faceSession.unseal(env,pass) || !verifyMacOSPassword(env.username,pass) ||
           token!=faceCancel.load() || !faceVisible()){
            secureZeroString(pass);
            faceSession.clear();
            return errJson("face_manual");
        }
        faceSession.misses=0;
        recordSuccessfulAuth(lst,now);
        saveLockout(lst);
        if (!verification.startHandoff(peer)) {
            secureZeroString(pass);
            return errJson("expired");
        }
        std::string reply="{\"ok\":true,\"username\":\""+json_detail::escape(env.username)+"\",\"password\":\""+json_detail::escape(pass)+"\"}";
        secureZeroString(pass);
        return reply;
    }
    if (cmd == "verify_pin" || cmd == "verify_pattern" || sudoAuth || adminAuth || enroll || remove) {
        std::string rawSecret;
        if (!json_detail::findJsonString(req, "secret", rawSecret)) return errJson("bad_request", "missing secret");
        LockoutState lst = loadLockout();
        LockoutDecision pre = evaluateLockout(lst, now);
        if (!pre.allowed) {
            secureZeroString(rawSecret);
            std::string r = "{\"ok\":false,\"error\":\"locked_out\"";
            r += ",\"failCount\":" + std::to_string(pre.failCount);
            r += ",\"cooldownRemaining\":" + std::to_string(pre.cooldownRemaining);
            r += ",\"triesUntilNextLock\":" + std::to_string(pre.triesUntilNextLock);
            r += ",\"forceNativePassword\":" + jsonBool(pre.forceNativePassword) + "}";
            return r;
        }
        VaultEnvelope env;
        if (!loadVault(env)) {
            secureZeroString(rawSecret);
            return "{\"ok\":false,\"error\":\"vault_corrupt\",\"forceNativePassword\":true}";
        }
        std::string hwUuid = getHardwareUuid();
        if (hwUuid.empty()) {
            secureZeroString(rawSecret);
            return "{\"ok\":false,\"error\":\"hw_uuid_missing\",\"forceNativePassword\":true}";
        }

        std::string canonical;
        const VaultSlot *slot = nullptr;
        const char *slotName = nullptr;
        if (cmd == "verify_pin" || cmd=="sudo_pin" || cmd=="admin_pin" || cmd=="settings_enroll_pin") {
            if (!normalizePin(rawSecret, canonical)) {
                secureZeroString(rawSecret);
                return errJson("invalid_pin_format");
            }
            slot = &env.pinSlot;
            slotName = "pin";
        } else {
            std::vector<uint8_t> rawNodes, normNodes;
            if (!parsePatternString(rawSecret, rawNodes) || !normalizePattern(rawNodes, normNodes)) {
                secureZeroString(rawSecret);
                return errJson("invalid_pattern_format");
            }
            canonical = patternToCanonicalString(normNodes);
            slot = &env.patternSlot;
            slotName = "pattern";
        }
        secureZeroString(rawSecret);

        std::string plainPass;
        bool decOk = decryptSlot(*slot, canonical, env.username, hwUuid, env.version, slotName, plainPass);
        bool migratedFromPrevUuid = false;
        std::string prevUuid;
        if (!decOk) {
            prevUuid = loadPrevHardwareUuid();
            if (!prevUuid.empty() && prevUuid != hwUuid) {
                decOk = decryptSlot(*slot, canonical, env.username, prevUuid, env.version, slotName, plainPass);
                if (decOk) migratedFromPrevUuid = true;
            }
        }
        if (!decOk) {
            secureZeroString(canonical);
            LockoutDecision after = recordFailedAttempt(lst, now);
            saveLockout(lst);
            std::string r = "{\"ok\":false,\"error\":\"wrong_secret\"";
            r += ",\"failCount\":" + std::to_string(after.failCount);
            r += ",\"cooldownRemaining\":" + std::to_string(after.cooldownRemaining);
            r += ",\"triesUntilNextLock\":" + std::to_string(after.triesUntilNextLock);
            r += ",\"forceNativePassword\":" + jsonBool(after.forceNativePassword) + "}";
            return r;
        }
        if (!verifyMacOSPassword(env.username, plainPass)) {
            secureZeroString(canonical);
            secureZeroString(plainPass);
            return "{\"ok\":false,\"error\":\"system_password_changed\",\"forceNativePassword\":true}";
        }
        if (migratedFromPrevUuid) {
            // Seamlessly re-encrypt the verified slot, any enrolled face template (even if bound
            // to the sibling slot), and active sudo/admin face grants under the new permanent
            // IOPlatformUUID after an IDENTITY.BIN upgrade.
            const bool isPinSlot = (slot == &env.pinSlot);
            VaultSlot *mutSlot = isPinSlot ? &env.pinSlot : &env.patternSlot;
            const bool hadSudoFace = (elden_sudo::state() == elden_sudo::State::enabled) &&
                                     faceGrant(env, nullptr, kSudoFace, "sudo-face-v1");
            const bool hadAdminFace = adminEnabled() &&
                                      faceGrant(env, nullptr, kAdminFace, kAdminPurpose);
            std::string migratedFaceVec;
            bool faceBoundToPin = false;
            bool faceNeedsRewrite = false;
            if (access(kFacePath, R_OK) == 0) {
                if (decryptFaceTemplate(env, plainPass, prevUuid, migratedFaceVec, &faceBoundToPin)) {
                    faceNeedsRewrite = true;
                } else {
                    secureZeroString(migratedFaceVec);
                    if (decryptFaceTemplate(env, plainPass, hwUuid, migratedFaceVec, &faceBoundToPin) &&
                        faceBoundToPin == isPinSlot) {
                        faceNeedsRewrite = true;
                    } else {
                        secureZeroString(migratedFaceVec);
                    }
                }
            }
            uint8_t newSalt[kSaltLen] = {}, newIv[kIvLen] = {};
            VaultSlot reencrypted;
            if (randomBytes(newSalt, sizeof(newSalt)) && randomBytes(newIv, sizeof(newIv)) &&
                encryptSlot(canonical, plainPass, env.username, hwUuid, slotName,
                            newSalt, newIv, mutSlot->iterations, reencrypted)) {
                reencrypted.pinLength = mutSlot->pinLength;
                *mutSlot = reencrypted;
                if (saveVault(env)) {
                    os_log(OS_LOG_DEFAULT,
                           "[elden-unlockd] Auto-migrated %{public}s vault slot across IOPlatformUUID transition",
                           slotName);
                    if (faceNeedsRewrite) {
                        uint8_t fSalt[kSaltLen] = {}, fIv[kIvLen] = {};
                        VaultSlot fRe;
                        if (randomBytes(fSalt, sizeof(fSalt)) && randomBytes(fIv, sizeof(fIv)) &&
                            encryptSlot(plainPass, migratedFaceVec, bindingFor(env, faceBoundToPin), hwUuid,
                                        "face-template", fSalt, fIv, kDefaultPbkdf2Iters, fRe)) {
                            (void)writeTextFileAtomic(kFacePath, json_detail::serializeSlot(fRe), 0600);
                        }
                    }
                    if (hadSudoFace) {
                        (void)enableFaceGrant(env, plainPass, kSudoFace, "sudo-face-v1");
                    }
                    if (hadAdminFace) {
                        (void)enableFaceGrant(env, plainPass, kAdminFace, kAdminPurpose);
                    }
                    markPrevHardwareUuidSlotMigrated(
                        prevUuid, isPinSlot, isPinSlot ? env.patternSlot.enabled : env.pinSlot.enabled);
                }
            }
            secureZeroString(migratedFaceVec);
        }
        if(management && (env.username!=user || settingsUser(peer)!=user)){
            secureZeroString(canonical);
            secureZeroString(plainPass);
            return errJson("unauthorized");
        }
        if(adminAuth){
            secureZeroString(canonical);
            secureZeroString(plainPass);
            return finishAdmin(peer,env,lst,now,token);
        }
        if(sudoAuth) {
            secureZeroString(canonical);
            secureZeroString(plainPass);
            if(!pendingSudo.owns(peer))return errJson("expired");
            sudoMisses=0;
            recordSuccessfulAuth(lst,now);
            saveLockout(lst);
            bool sent=write(pendingSudo.fd,"Y",1)==1;
            pendingSudo={};
            return sent ? R"({"ok":true})" : errJson("expired");
        }
        if(login || management){
            const bool isPinSlot = (slot == &env.pinSlot);
            int rc=0;
            if(remove) {
                faceSession.clear();
                if(!disableAdminFace() || !revokeFaceGrant() || (unlink(kFacePath)!=0 && errno!=ENOENT))rc=20;
            } else {
                if(enroll)rc=addFace(env,isPinSlot,plainPass,token,peer.uid,peer.socketFd);
                if(rc==0 && access(kFacePath,R_OK)==0 && !faceSession.arm(env,isPinSlot,canonical,plainPass) && enroll)rc=20;
            }
            if(rc){
                secureZeroString(canonical);
                secureZeroString(plainPass);
                return errJson(faceError(rc));
            }
        }
        secureZeroString(canonical);
        recordSuccessfulAuth(lst, now);
        saveLockout(lst);

        std::string resp = "{\"ok\":true,\"username\":\"" + json_detail::escape(env.username) + "\"";
        if (management) {
            secureZeroString(plainPass);
            return R"({"ok":true})";
        }
        // Strictly release decrypted password ONLY to verified SecurityAgentHelper
        if (peer.isSecurityAgentHelper) {
            if (!verification.startHandoff(peer)) {
                secureZeroString(plainPass);
                return errJson("expired");
            }
            resp += ",\"password\":\"" + json_detail::escape(plainPass) + "\"";
        }
        resp += "}";
        secureZeroString(plainPass);
        return resp;
    }

    if (cmd == "verify_native") {
        std::string user, pass;
        if (!json_detail::findJsonString(req, "username", user) ||
            !json_detail::findJsonString(req, "password", pass)) {
            secureZeroString(pass);
            return errJson("bad_request");
        }
        bool ok = verifyMacOSPassword(user, pass);
        secureZeroString(pass);
        if (ok) {
            LockoutState lst = loadLockout();
            recordSuccessfulAuth(lst, now);
            saveLockout(lst);
            if (!verification.startHandoff(peer)) return errJson("expired");
            return "{\"ok\":true}";
        }
        return errJson("wrong_password");
    }

    if (cmd == "set_prefs") {
        VaultEnvelope env;
        if (!loadVault(env)) return errJson("vault_missing");
        std::string dm, hand;
        bool hp = false;
        if (json_detail::findJsonString(req, "defaultMode", dm)) {
            if ((dm == "pin" && env.pinSlot.enabled) || (dm == "pattern" && env.patternSlot.enabled)) env.defaultMode = dm;
        }
        if (json_detail::findJsonString(req, "handedness", hand)) {
            if (hand == "center" || hand == "left" || hand == "right") env.handedness = hand;
        }
        if (json_detail::findJsonBool(req, "hidePattern", hp)) env.hidePattern = hp;
        if (!saveVault(env)) return errJson("vault_save_failed");
        return buildStatusJson();
    }

    return errJson("unknown_cmd", cmd);
}

void handleClient(int cfd) {
    int one = 1;
    setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct timeval tv = { 5, 0 };
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    PeerInfo peer = inspectPeer(cfd);
    std::string req;
    char buf[4096];
    ssize_t n;
    while ((n = read(cfd, buf, sizeof(buf))) > 0) {
        req.append(buf, static_cast<size_t>(n));
        if (req.find('\n') != std::string::npos || req.size() > 16384) break;
    }
    secureZero(buf, sizeof(buf));

    std::string resp = handleRequest(req, peer);
    secureZeroString(req);
    resp.push_back('\n');

    size_t off = 0;
    while (off < resp.size()) {
        ssize_t w = write(cfd, resp.data() + off, resp.size() - off);
        if (w <= 0) break;
        off += static_cast<size_t>(w);
    }
    secureZeroString(resp);
    close(cfd);
}

} // namespace

int main() {
    if (getuid() != 0) {
        fprintf(stderr, "elden-unlockd must run as root\n");
        return 1;
    }
    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa = {};
    sa.sa_handler = onSignal;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    sigaction(SIGTERM, &sa, nullptr);
    sigaction(SIGINT, &sa, nullptr);

    ensureBaseDir();
    std::string bakErr;
    (void)ensureAuthDbBackup(bakErr);
    {
        DisplayAlignState bootDst;
        if (loadDisplayState(bootDst)) {
            (void)syncSystemWindowServerDisplayRotation(bootDst.rotationDeg, bootDst.scaleMilli);
        }
    }
    gAudioSpinGuard.start();
    gLoginWindowReaper.start();

    unlink(kSockPath);
    int sfd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (sfd < 0) { perror("socket"); return 1; }
    struct sockaddr_un addr = {};
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, kSockPath, sizeof(addr.sun_path));
    if (bind(sfd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) != 0) {
        perror("bind");
        close(sfd);
        return 1;
    }
    chmod(kSockPath, 0666);
    if (listen(sfd, 16) != 0) {
        perror("listen");
        close(sfd);
        return 1;
    }
    os_log(OS_LOG_DEFAULT, "[elden-unlockd] Listening on %{public}s (pid=%d)", kSockPath, getpid());

    while (gRunning) {
        int cfd = accept(sfd, nullptr, nullptr);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            break;
        }
        std::thread(handleClient, cfd).detach();
    }

    gLoginWindowReaper.shutdown();
    gAudioSpinGuard.shutdown();
    close(sfd);
    unlink(kSockPath);
    return 0;
}
