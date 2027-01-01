# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Run the patched ErhaiButtons methods against the AW86937 mock bus."""
from pathlib import Path
import subprocess
import tempfile
import unittest


class HapticRecovery(unittest.TestCase):
    def test_wake(self):
        patch = (Path(__file__).resolve().parents[1] / "patches/v1.1.0-elden/07-haptics.patch").read_text()

        def additions(name):
            body = patch.split("+++ b/drivers/soc/input/ErhaiButtons/" + name + "\n", 1)[1]
            return "\n".join(line[1:] for line in body.split("\ndiff --git ", 1)[0].splitlines()
                             if line.startswith("+"))

        driver = additions("ErhaiButtons.cpp")
        fields = driver[driver.index("  IOLock *fHapticsLock"):driver.index("  IOReturn handleHapticPulse")] + "  IOReturn handleHapticPulse(OSNumber *num);\n"
        methods = driver[driver.index("void ErhaiButtons::initHaptics()"):]
        mock = additions("tests/elden_haptics_host.cpp").replace("int main()", "int controllerTests()")
        source = mock + r"""
struct HapticI2cAdapter : MockBus {
  unsigned attempts = 0;
  bool busy = false;
  uint8_t resetMask = 3;
  bool resetPinsHigh(uint8_t &mask) { ++attempts; mask = resetMask; return mask != 0; }
  bool acquire() { return !busy; }
  void release() {}
};
using IOLock = bool;
static bool *gActiveLock = nullptr;
void IOLockLock(bool *p) { assert(!*p); *p = true; gActiveLock = p; }
void IOLockUnlock(bool *p) { assert(*p); *p = false; gActiveLock = nullptr; }
static uint64_t ms;
uint64_t nowMs() { return ms; }
#define IOLog(...) ((void)0)
#define OSDynamicCast(type, value) (value)
struct OSObject {
  OSObject *getObject(const char *) { return this; }
  unsigned unsigned32BitValue() { return 2; }
};
using OSNumber = OSObject;
using IOReturn = int;
enum { kIOReturnSuccess, kIOReturnBadArgument, kIOReturnNotReady, kIOReturnIOError };
struct IOService {
  int setProperties(OSObject *) { return -1; }
  void setProperty(const char *, unsigned, unsigned) { assert(!gActiveLock || !*gActiveLock); }
};
struct ErhaiButtons : IOService {
""" + fields + "};\n" + methods + r"""
int main() {
  controllerTests();
  bool lock = false;
  ErhaiButtons d;
  OSObject request;
  auto click = [&]() { int rc = d.handleHapticPulse(&request); assert(!lock); return rc; };
  assert(click() == kIOReturnNotReady);
  d.fHapticsLock = &lock;
  auto &bus = d.fHapticBus;
  d.initHaptics();
  assert(d.fHapticsReadyMask == 3);
  d.standbyHaptics();
  ms = 1000;
  assert(click() == kIOReturnNotReady && bus.attempts == 1);
  bus.busy = true;
  d.initHaptics();
  assert(!d.fHapticsReadyMask);
  ms += 500;
  assert(click() == kIOReturnNotReady && bus.attempts == 3);
  bus.busy = false;
  for (int i = 0; i < 10; ++i) assert(click() == kIOReturnNotReady);
  assert(bus.attempts == 3 && d.fHapticsErrors == 11);
  ms += 500;
  assert(click() == kIOReturnSuccess && d.fHapticsReadyMask == 3);
  assert(bus.left.goCount == 1 && bus.right.goCount == 1);
  for (unsigned mask : {1u, 2u}) {
    d.standbyHaptics();
    auto &missing = mask == 1 ? bus.right : bus.left;
    auto &healthy = mask == 1 ? bus.left : bus.right;
    missing.present = false;
    d.initHaptics();
    assert(d.fHapticsReadyMask == mask && click() == kIOReturnSuccess);
    healthy.sram[kSramBase] = 42;
    missing.present = true;
    ms += 500;
    assert(click() == kIOReturnSuccess && d.fHapticsReadyMask == 3);
    assert(healthy.sram[kSramBase] == 42);
  }
  assert(d.fHapticsRetries == 4);

  // Both reset pins low at wake. The left motor comes up one interval earlier.
  d.standbyHaptics();
  bus.resetMask = 0;
  d.initHaptics();
  assert(d.fHapticsReadyMask == 0);
  const auto probes = bus.attempts;
  bus.resetMask = 1;
  ms += 499;
  assert(click() == kIOReturnNotReady && bus.attempts == probes);
  ++ms;
  assert(click() == kIOReturnSuccess && d.fHapticsReadyMask == 1);
  bus.left.sram[kSramBase] = 42;
  bus.resetMask = 3;
  ms += 499;
  assert(click() == kIOReturnSuccess && d.fHapticsReadyMask == 1);
  ++ms;
  assert(click() == kIOReturnSuccess && d.fHapticsReadyMask == 3);
  assert(bus.left.sram[kSramBase] == 42 && bus.attempts == probes + 2);
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            (path / "EldenHaptics.h").write_text(additions("EldenHaptics.h"))
            (path / "test.cpp").write_text(source)
            subprocess.run(["c++", "-std=c++17", "test.cpp", "-o", "test"], cwd=path, check=True)
            subprocess.run([str(path / "test")], cwd=path, check=True)


if __name__ == "__main__":
    unittest.main()
