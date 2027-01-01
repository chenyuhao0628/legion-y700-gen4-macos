# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Run the patched SDCC2 completion, retry, I/O and polling code with mock hardware."""

from pathlib import Path
import subprocess
import tempfile
import unittest


class SdhcRecoveryTest(unittest.TestCase):
    def test_write_completion_and_media_recovery(self):
        root = Path(__file__).resolve().parents[1]
        for series in ("v1.1.0-elden", "v1.0.0-elden", "v0.17.0-elden"):
            with self.subTest(series=series):
                name = "07-haptics-camera-ota-ufs.patch" if series == "v0.17.0-elden" else "07-sdhc.patch"
                patch = root / "patches" / series / name
                self.run_recovery_cases(patch.read_text())

    def run_recovery_cases(self, patch):
        def additions(name):
            body = patch.split(f"+++ b/drivers/common/ramblock/{name}\n", 1)[1]
            return "\n".join(line[1:] for line in body.split("\ndiff --git ", 1)[0].splitlines()
                             if line.startswith("+")) + "\n"

        header = additions("EldenSdhc.h")
        # Stub the data phase but keep CMD12, CMD13 and the retry wrapper.
        stop = header.index("    if (blkCount > 1) {", header.index("  bool pioTransfer("))
        completion = header[stop:header.index("  bool initCardLocked()")]
        disk = additions("NativeRamBlock.cpp")
        poll = disk[disk.index("  void pollLoop() {"):disk.index("\npublic:\n  bool configure(uint32_t mode)")]
        io = disk[disk.index("  IOReturn doAsyncReadWrite", disk.index("class EldenSdhcDisk :")):
                  disk.index("\n};\nOSDefineMetaClassAndStructors(EldenSdhcDisk")]
        source = r"""
#include "EldenSdhc.h"
#include <cassert>
#include <cstdint>
#include <vector>

#define IOLog(...) ((void)0)
using namespace elden_sdhc;
using UInt64 = uint64_t;
using IOReturn = int;
enum { kIOReturnSuccess, kIOReturnBadArgument, kIOReturnNotWritable,
       kIOReturnNotReady, kIOReturnIOError, kIOReturnNoMedia };
enum IODirection { kIODirectionIn, kIODirectionOut };
constexpr int kIOMessageMediaStateHasChanged = 1;
static bool locked;
static uint64_t timeUs;
struct EndPoll {};
static unsigned pollTicks;
static void IOLockLock(bool *p) { assert(p == &locked && !locked); locked = true; }
static void IOLockUnlock(bool *p) { assert(p == &locked && locked); locked = false; }
static void IODelay(unsigned us) { timeUs += us; }
static uint64_t nowMs() { return timeUs / 1000; }
static void IOSleep(unsigned ms) {
  if (ms == 500 && pollTicks++ == 1) throw EndPoll{};
  timeUs += ms * 1000;
}

struct IOMemoryDescriptor {
  UInt64 blocks;
  IODirection getDirection() const { return kIODirectionOut; }
  size_t getLength() const { return blocks * kBlockSize; }
  size_t readBytes(uint64_t, void *, size_t n) { assert(locked); return n; }
  size_t writeBytes(uint64_t, void *, size_t n) { assert(locked); return n; }
};
struct IOStorageAttributes {};
struct IOStorageCompletion {
  bool action = true;
  unsigned calls = 0;
  IOReturn result = -1;
  uint64_t bytes = 0;
};
struct IOStorage {
  static void complete(IOStorageCompletion *c, IOReturn rc, uint64_t bytes) {
    assert(!locked);
    ++c->calls;
    c->result = rc;
    c->bytes = bytes;
  }
};
struct BlockDevice {
  virtual IOReturn doAsyncReadWrite(IOMemoryDescriptor *, UInt64, UInt64,
      IOStorageAttributes *, IOStorageCompletion *) = 0;
};

constexpr uint32_t kReady = (4u << 9) | (1u << 8);
constexpr uint32_t kBusy = 7u << 9;
constexpr uint32_t kError = 1u << 19;
struct MockController {
  HotplugState hp;
  bool *lock = &locked;
  uint8_t buffer[2 * kBlockSize]{};
  uint8_t *ioBuf = buffer;
  bool present = true, sdhc = true, hwMapped = true, clocksOn = true;
  bool removeOnStatus = false;
  uint32_t mode = kModeReadWrite, suspending = 0, rca = 1;
  uint64_t ioReads = 0, ioWrites = 0, ioErrors = 0, totalSectors = 1024;
  unsigned attempts = 0, statusReads = 0, powerDowns = 0, probes = 0;
  unsigned stops = 0;
  uint32_t stopStatus = kBusy;
  std::vector<uint32_t> replies;
  bool readCardDetectRaw() const { return present; }
  bool initCardLocked() {
    assert(locked);
    assert(present);
    ++probes;
    clocksOn = true;
    totalSectors = 1024;
    return true;
  }
  void powerDownCardLocked() {
    assert(locked);
    ++powerDowns;
    hp.cardPresent = false;
    clocksOn = false;
    totalSectors = 0;
  }
  bool sendCmd(int cmd, uint32_t arg, uint16_t flags, uint32_t *r1) {
    assert(locked);
    if (cmd == 12) {
      assert(arg == 0 && flags == (kCmdRespShortBusy | kCmdCrc | kCmdIndex | kCmdAbort));
      ++stops;
      if (r1) r1[0] = stopStatus;
      return true;
    }
    assert(cmd == 13 && arg == rca);
    assert(flags == (kCmdRespShort | kCmdCrc | kCmdIndex));
    if (removeOnStatus) present = false;
    if (!present) return false;
    assert(statusReads < replies.size());
    r1[0] = replies[statusReads++];
    return true;
  }
  bool pioTransfer(uint8_t cmd, uint32_t, bool isRead, uint32_t, uint16_t blkCount, uint8_t *) {
    assert(cmd == (blkCount > 1 ? 25 : 24));
    ++attempts;
""" + completion + r"""
};
struct MockDisk : BlockDevice {
  MockController ctrl;
  uint64_t publishedErrors = 0;
  unsigned publications = 0;
  std::vector<uintptr_t> notifications;
  void publishTelemetryLocked() {
    assert(locked);
    ++publications;
    publishedErrors = ctrl.ioErrors;
  }
  void messageClients(int type, void *state) {
    assert(!locked && type == kIOMessageMediaStateHasChanged);
    notifications.push_back(reinterpret_cast<uintptr_t>(state));
  }
""" + poll + io + r"""
  void pollOnce() {
    pollTicks = 0;
    try {
      pollLoop();
    } catch (const EndPoll &) {
      assert(!locked);
    }
  }
  IOStorageCompletion write(UInt64 blocks = 1) {
    IOMemoryDescriptor buffer{blocks};
    IOStorageCompletion completion;
    assert(doAsyncReadWrite(&buffer, 0, blocks, nullptr, &completion) == kIOReturnSuccess);
    assert(completion.calls == 1);
    return completion;
  }
};

static void testMultiBlockStop() {
  MockDisk disk;
  auto &ctrl = disk.ctrl;
  ctrl.hp.onProbeResult(true);
  // A clean later CMD13 must not mask a write error returned only by CMD12.
  ctrl.stopStatus = (6u << 9) | kError;
  ctrl.replies = {kReady};
  auto completed = disk.write(2);
  assert(completed.result == kIOReturnIOError && completed.bytes == 0);
  assert(ctrl.attempts == 3 && ctrl.stops == 3 && ctrl.statusReads == 0);
  assert(ctrl.ioWrites == 0 && ctrl.ioErrors == 1 && disk.publishedErrors == 1);
  assert(ctrl.hp.cardPresent && disk.notifications.empty());

  ctrl.stopStatus = kBusy;
  ctrl.replies = {kBusy, kReady};
  completed = disk.write(2);
  assert(completed.result == kIOReturnSuccess && completed.bytes == 2 * kBlockSize);
  assert(ctrl.stops == 4 && ctrl.statusReads == 2 && ctrl.ioWrites == 2);
}

int main() {
  testMultiBlockStop();
  MockDisk disk;
  auto &ctrl = disk.ctrl;
  ctrl.hp.onProbeResult(true);
  ctrl.replies = {kBusy, kReady};
  auto completed = disk.write();
  assert(completed.result == kIOReturnSuccess && completed.bytes == kBlockSize);
  assert(ctrl.stops == 0 && ctrl.statusReads == 2 && ctrl.attempts == 1 && ctrl.ioWrites == 1);

  ctrl.replies = {kBusy | kError, kReady | kError, kReady | kError};
  ctrl.statusReads = ctrl.attempts = 0;
  completed = disk.write();
  assert(completed.result == kIOReturnIOError && completed.bytes == 0);
  assert(ctrl.attempts == 3 && ctrl.statusReads == 3 && ctrl.ioWrites == 1);
  assert(ctrl.ioErrors == 1 && disk.publishedErrors == 1 && disk.publications == 1);
  assert(ctrl.hp.cardPresent && ctrl.powerDowns == 0 && disk.notifications.empty());

  ctrl.removeOnStatus = true;
  completed = disk.write();
  assert(completed.result == kIOReturnNoMedia && completed.bytes == 0);
  assert(ctrl.ioErrors == 2 && disk.publishedErrors == 2 && disk.publications == 2);
  assert(!ctrl.hp.cardPresent && ctrl.powerDowns == 1);
  assert((disk.notifications == std::vector<uintptr_t>{0}));
  disk.pollOnce();
  assert((disk.notifications == std::vector<uintptr_t>{0}));
  assert(ctrl.powerDowns == 1);

  ctrl.removeOnStatus = false;
  ctrl.present = true;
  disk.pollOnce();
  assert(ctrl.hp.cardPresent && ctrl.probes == 1);
  assert((disk.notifications == std::vector<uintptr_t>{0, 1}));
  ctrl.replies = {kReady};
  ctrl.statusReads = 0;
  completed = disk.write();
  assert(completed.result == kIOReturnSuccess && completed.bytes == kBlockSize);
  assert(ctrl.ioErrors == 2 && disk.publishedErrors == 2);
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            (path / "EldenSdhc.h").write_text(header)
            (path / "test.cpp").write_text(source)
            subprocess.run(["c++", "-std=c++17", "test.cpp", "-o", "test"], cwd=path, check=True)
            subprocess.run([str(path / "test")], cwd=path, check=True)
