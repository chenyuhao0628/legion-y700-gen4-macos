// SPDX-License-Identifier: BSD-2-Clause-Patent
// Zero-dependency C++17 state/parser helpers for reaping exited dynamic
// com.apple.loginwindow.<UUID> LaunchDaemon copies left behind by macOS 27.3
// Fast User Switching (SACSwitchToLoginWindow). Kept free of Apple headers so
// host ASan+UBSan unit tests run directly.

#pragma once

#include <cctype>
#include <cstdint>
#include <limits>
#include <string>
#include <vector>

namespace elden_unlock {

namespace lw_reaper_detail {

inline bool isAsciiHex(char c) {
    return (c >= '0' && c <= '9') ||
           (c >= 'a' && c <= 'f') ||
           (c >= 'A' && c <= 'F');
}

inline bool isAsciiDigit(char c) {
    return c >= '0' && c <= '9';
}

inline std::string trimAscii(const std::string &s) {
    size_t start = 0;
    while (start < s.size() &&
           (s[start] == ' ' || s[start] == '\t' || s[start] == '\r' || s[start] == '\n')) {
        ++start;
    }
    size_t end = s.size();
    while (end > start &&
           (s[end - 1] == ' ' || s[end - 1] == '\t' || s[end - 1] == '\r' || s[end - 1] == '\n')) {
        --end;
    }
    return s.substr(start, end - start);
}

inline bool parsePositiveUint64(const std::string &s, uint64_t &out) {
    if (s.empty()) return false;
    uint64_t val = 0;
    for (char c : s) {
        if (!isAsciiDigit(c)) return false;
        const uint64_t d = static_cast<uint64_t>(c - '0');
        if (val > (std::numeric_limits<uint64_t>::max() - d) / 10u) return false;
        val = val * 10u + d;
    }
    if (val == 0u) return false;
    out = val;
    return true;
}

inline bool propertiesListContainsToken(const std::string &rhs, const std::string &needle) {
    size_t pos = 0;
    while (pos <= rhs.size()) {
        size_t bar = rhs.find('|', pos);
        std::string tok = (bar == std::string::npos) ? rhs.substr(pos) : rhs.substr(pos, bar - pos);
        if (trimAscii(tok) == needle) return true;
        if (bar == std::string::npos) break;
        pos = bar + 1;
    }
    return false;
}

} // namespace lw_reaper_detail

inline bool isLoginWindowInstanceLabel(const std::string &label) {
    static constexpr const char kPrefix[] = "com.apple.loginwindow.";
    static constexpr size_t kPrefixLen = sizeof(kPrefix) - 1;
    static constexpr size_t kUuidLen = 36;
    if (label.size() != kPrefixLen + kUuidLen) return false;
    if (label.compare(0, kPrefixLen, kPrefix) != 0) return false;
    for (size_t i = 0; i < kUuidLen; ++i) {
        const char c = label[kPrefixLen + i];
        if (i == 8 || i == 13 || i == 18 || i == 23) {
            if (c != '-') return false;
        } else if (!lw_reaper_detail::isAsciiHex(c)) {
            return false;
        }
    }
    return true;
}

inline std::vector<std::string> parseLaunchctlListForStaleLoginWindowInstances(
    const std::string &listOutput,
    int *outRunningCount = nullptr) {
    int runningCount = 0;
    std::vector<std::string> stale;

    size_t lineStart = 0;
    while (lineStart < listOutput.size()) {
        size_t lineEnd = listOutput.find('\n', lineStart);
        std::string line = (lineEnd == std::string::npos)
                               ? listOutput.substr(lineStart)
                               : listOutput.substr(lineStart, lineEnd - lineStart);
        lineStart = (lineEnd == std::string::npos) ? listOutput.size() : lineEnd + 1;

        line = lw_reaper_detail::trimAscii(line);
        if (line.empty()) continue;

        std::vector<std::string> tokens;
        size_t i = 0;
        while (i < line.size()) {
            while (i < line.size() && (line[i] == ' ' || line[i] == '\t')) ++i;
            if (i >= line.size()) break;
            size_t j = i;
            while (j < line.size() && line[j] != ' ' && line[j] != '\t') ++j;
            tokens.push_back(line.substr(i, j - i));
            i = j;
        }
        if (tokens.size() != 3) continue;

        const std::string &pidTok = tokens[0];
        const std::string &label = tokens[2];
        if (!isLoginWindowInstanceLabel(label)) continue;

        uint64_t pidVal = 0;
        if (lw_reaper_detail::parsePositiveUint64(pidTok, pidVal)) {
            ++runningCount;
        } else if (pidTok == "-") {
            stale.push_back(label);
        }
    }

    if (outRunningCount) *outRunningCount = runningCount;
    // Safety guard: never reap any instance unless at least one live loginwindow.<UUID> is running.
    if (runningCount < 1) return {};
    return stale;
}

inline bool shouldReapPrintedLoginWindowInstance(const std::string &printOutput) {
    const bool hasOuterBrace = (printOutput.find("= {") != std::string::npos);
    const int targetDepth = hasOuterBrace ? 1 : 0;

    bool hasOriginal = false;
    bool hasIsCopy = false;
    bool hasActiveCountZero = false;
    bool hasNonZeroActiveCount = false;
    bool hasRunsGe1 = false;
    bool hasReapableState = false;
    bool hasPid = false;
    bool hasForbiddenState = false;

    int braceDepth = 0;
    size_t lineStart = 0;
    while (lineStart < printOutput.size()) {
        size_t lineEnd = printOutput.find('\n', lineStart);
        std::string rawLine = (lineEnd == std::string::npos)
                                  ? printOutput.substr(lineStart)
                                  : printOutput.substr(lineStart, lineEnd - lineStart);
        lineStart = (lineEnd == std::string::npos) ? printOutput.size() : lineEnd + 1;

        std::string line = lw_reaper_detail::trimAscii(rawLine);
        if (line.empty()) continue;

        // Inspect lines strictly at the service's top-level block so nested blocks
        // (e.g. resource coalition { active count = 1, state = active }) never confuse state checks.
        if (braceDepth == targetDepth) {
            if (line == "original = com.apple.loginwindow") {
                hasOriginal = true;
            } else if (line.rfind("properties = ", 0) == 0) {
                if (lw_reaper_detail::propertiesListContainsToken(line.substr(13), "is copy")) {
                    hasIsCopy = true;
                }
            } else if (line == "active count = 0") {
                hasActiveCountZero = true;
            } else if (line.rfind("active count = ", 0) == 0) {
                hasNonZeroActiveCount = true;
            } else if (line.rfind("runs = ", 0) == 0) {
                uint64_t runsVal = 0;
                if (lw_reaper_detail::parsePositiveUint64(lw_reaper_detail::trimAscii(line.substr(7)), runsVal)) {
                    hasRunsGe1 = true;
                }
            } else if (line == "state = not running" || line == "state = spawn scheduled") {
                hasReapableState = true;
            } else if (line == "state = running" || line == "state = spawning" ||
                       line == "state = xpcproxy" || line == "job state = running") {
                hasForbiddenState = true;
            } else if (line.rfind("pid = ", 0) == 0) {
                hasPid = true;
            }
        }

        for (char c : line) {
            if (c == '{') {
                ++braceDepth;
            } else if (c == '}' && braceDepth > 0) {
                --braceDepth;
            }
        }
    }

    return hasOriginal &&
           hasIsCopy &&
           hasActiveCountZero &&
           !hasNonZeroActiveCount &&
           hasRunsGe1 &&
           hasReapableState &&
           !hasPid &&
           !hasForbiddenState;
}

} // namespace elden_unlock
