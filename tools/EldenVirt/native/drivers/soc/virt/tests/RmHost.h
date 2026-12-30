// SPDX-License-Identifier: BSD-2-Clause-Patent
// Single-threaded XNU stand-ins for machine_host.cpp. No memory mapping or HVC.
#pragma once
#include <cassert>
#include <cstring>

using IOReturn = int;
using kern_return_t = int;
using wait_result_t = int;
using vm_size_t = uint64_t;
using ppnum_t = uint32_t;
using boolean_t = bool;
using IOOptionBits = uint32_t;
using event_t = void *;
struct vm_page { ppnum_t page; bool last, released; };
struct IOAddressRange { uint64_t base, bytes; };
struct IOLock { bool held; };
enum { KERN_SUCCESS = 0, kIOReturnSuccess = 0, kIOReturnNoResources, kIOReturnNotReady, kIOReturnIPCError,
       kIOReturnNoMemory, kIOReturnBadArgument, kIOReturnMessageTooLarge, kIOReturnIOError, kIOReturnOverrun,
       kIOReturnNoInterrupt, kIOReturnUnsupported, kIOReturnBusy };
enum { kIODirectionInOut = 1, kIOMemoryPhysicallyContiguous = 2, kIOMemoryMapperNone = 4,
       kIOMemoryKernelUserShared = 8, kIOMemoryIncoherentIOFlush = 16, page_shift = 14, page_size = 1 << page_shift,
       kernel_task = 1, THREAD_UNINT = 1, kSecondScale = 1 };
static constexpr uint64_t max_mem = 12ull << 30;
static uint64_t ticks;
static void clock_interval_to_deadline(uint32_t seconds, int, uint64_t *deadline) { *deadline = ticks + seconds; }
static uint64_t mach_absolute_time() { return ticks; }
static void IOLockLock(IOLock *l) { assert(!l->held); l->held = true; }
static void IOLockUnlock(IOLock *l) { assert(l->held); l->held = false; }
static void IOLockWakeup(IOLock *l, void *, bool) { assert(l->held); }
static void IOLockSleepDeadline(IOLock *l, void *, uint64_t deadline, int)
{
  assert(l->held && deadline > ticks);
  ticks = deadline;
}
static void thread_wakeup(event_t) {}
static void armcpu_spi_set_enabled(uint32_t, bool) {}
static void IOLog(const char *, ...) {}
#define IONew(T, n) new T[n]
#define IONewData(T, n) new T[n]
#define IONewZero(T, n) new T[n]()
#define IODelete(p, T, n) delete[] (p)
#define IODeleteData(p, T, n) delete[] (p)
#define OSSafeReleaseNULL(p) do { if (p) (p)->release(); (p) = nullptr; } while (false)

struct IOMemoryDescriptor {
  uint64_t bytes;
  unsigned refs;
  uint64_t getLength() const { return bytes; }
  void release() { assert(refs); --refs; }
  void retain() { ++refs; }
  unsigned getRetainCount() const { return refs; }
  int performOperation(int, uint64_t at, uint64_t length) { assert(at + length <= bytes); return 0; }
  static IOMemoryDescriptor *withAddressRanges(IOAddressRange *runs, uint32_t count, IOOptionBits, void *)
  {
    static IOMemoryDescriptor d;
    assert(!d.refs);
    d = {0, 1};
    for (uint32_t i = 0; i < count; ++i) d.bytes += runs[i].bytes;
    return &d;
  }
};
struct IOBufferMemoryDescriptor : IOMemoryDescriptor {
  void *getBytesNoCopy() { assert(false); return nullptr; }
  uint64_t getPhysicalSegment(int, void *, int) const { return 0x20000000; }
  static IOBufferMemoryDescriptor *inTaskWithOptions(int, int, uint64_t, uint64_t);
};

namespace gunyah {
struct Registers { uint64_t x[5]; };
Registers hvc(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t);
struct Line {
  uint32_t intid;
  bool used;
  uint32_t now() const { return 1; }
  void kick() {}
  void wait(uint32_t, uint64_t deadline, int) { assert(deadline > ticks); ticks = deadline; }
};
}  // namespace gunyah
