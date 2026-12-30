// SPDX-License-Identifier: BSD-2-Clause-Patent
// Virtual machines from XNU at EL1 through the stock Gunyah hypervisor and its resource manager (RM). The specification is the
// Gunyah stack of linux-sm8750 e870203, drivers/virt/gunyah. GunyahRm is the transport, GunyahMachine the life cycle; here are the
// service and its user client, which runs the vCPUs (gunyah_vcpu.c). User space builds the guest and its devices, userland/virt.
#include <IOKit/IOKitKeys.h>
#include <IOKit/IODeviceTreeSupport.h>
#include <IOKit/IOService.h>
#include <IOKit/IOUserClient.h>

#include "GunyahMachine.h"
#include "EldenMode.h"
#include "EldenPolicy.h"

static_assert(ELDEN_GUNYAH_MODE >= 0 && ELDEN_GUNYAH_MODE <= 2);
// v1.0.0 / k27, 16 KiB host. Also check the linked method tables in verify_kc.py.
static_assert(sizeof(IOService) == 136 && sizeof(IOUserClient) == 216 && sizeof(IOExternalMethodArguments) == 248);

using namespace gunyah;

// ------------------------------------------------------------------------------------------------------------------- service
class Sm8750Gunyah final : public IOService {
  OSDeclareFinalStructors(Sm8750Gunyah);
#if ELDEN_GUNYAH_MODE == 2
  bool enabled = false;
#endif

  bool publish(const char *state)
  {
    setProperty("EldenGunyahState", state);
    IOLog("Sm8750Gunyah: elden %s\n", state);
    registerService();
    return true;
  }

 public:
  bool start(IOService *provider) override;
#if ELDEN_GUNYAH_MODE == 2
  IOReturn setPowerState(unsigned long state, IOService *device) override;
#endif
  IOReturn newUserClient(task_t task, void *security, UInt32 type, OSDictionary *properties, IOUserClient **handler) override;
};
OSDefineMetaClassAndFinalStructors(Sm8750Gunyah, IOService);

#if ELDEN_GUNYAH_MODE == 2
class Sm8750GunyahClient final : public IOUserClient {
  OSDeclareFinalStructors(Sm8750GunyahClient);
  Machine machine{};
  IOLock *lock = nullptr;   // the machine's life cycle
  uint32_t running = 0;     // vCPUs inside run()
  bool stopping = false, down = false;

  IOReturn create(uint64_t bytes, uint64_t sharedBytes);
  IOReturn load(uint64_t offset, IOExternalMethodArguments *args);
  IOReturn begin(uint64_t dtbOffset, uint64_t dtbBytes, uint64_t *vcpus);
  IOReturn run(uint64_t index, uint64_t value, uint64_t *out);
  IOReturn ring(uint64_t label);
  IOReturn halt();

 public:
  bool initWithTask(task_t task, void *security, UInt32 type, OSDictionary *properties) override;
  void free() override;
  IOReturn clientClose() override;
  IOReturn clientMemoryForType(UInt32 type, IOOptionBits *options, IOMemoryDescriptor **memory) override;
  IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments *args, IOExternalMethodDispatch *, OSObject *, void *) override;
};
OSDefineMetaClassAndFinalStructors(Sm8750GunyahClient, IOUserClient);
#endif

bool Sm8750Gunyah::start(IOService *provider)
{
  if (!IOService::start(provider)) return false;
  static constexpr const char *modes[] = {"elden-gunyah-probe", "elden-gunyah-rm", "elden-gunyah-vm"};
  setProperty("EldenGunyahMode", modes[ELDEN_GUNYAH_MODE]);
  setProperty("EldenGunyahABI", ELDEN_GUNYAH_ABI);
  IORegistryEntry *chosen = IORegistryEntry::fromPath("/chosen", gIODTPlane);
  OSObject *version = chosen ? chosen->copyProperty("elden-gunyah-abi") : nullptr;
  OSData *abi = OSDynamicCast(OSData, version);
  const bool match = abi && eldenLoader(abi->getBytesNoCopy(), abi->getLength(), ELDEN_GUNYAH_ABI);
  OSSafeReleaseNULL(version);
  if (!match) {
    OSSafeReleaseNULL(chosen);
    return publish("loader-mismatch");
  }
  OSObject *property = chosen ? chosen->copyProperty("gunyah-resource-manager") : nullptr;
  OSData *data = OSDynamicCast(OSData, property);
  const uint8_t *p = data ? static_cast<const uint8_t *>(data->getBytesNoCopy()) : nullptr;
  const char *error = eldenHandoff(p, data ? data->getLength() : 0);
  uint8_t wire[40];
  if (!error) __builtin_memcpy(wire, p, sizeof wire);
  OSSafeReleaseNULL(property);
  OSSafeReleaseNULL(chosen);
  if (error) return publish(error);
#if ELDEN_GUNYAH_MODE == 0
  return publish("handoff-ready");
#else
  if (!eldenApi(hvc(kHypIdentify).x[0])) return publish("api-mismatch");
  if (!rm.start(wire, sizeof wire)) return publish("rm-unavailable");
#if ELDEN_GUNYAH_MODE == 1
  rm.quiesce();
  return publish("rm-ready");
#else
  keptShared = makeShared(SM8750_GUNYAH_SHARED);
  if (!keptShared) {
    rm.quiesce();
    return publish("no-shared-memory");
  }
  if (sm8750power::join(this) != kIOReturnSuccess) {
    rm.quiesce();
    OSSafeReleaseNULL(keptShared);
    return publish("power-unavailable");
  }
  enabled = true;
  return publish("vm-enabled");
#endif
#endif
}

#if ELDEN_GUNYAH_MODE != 2
IOReturn Sm8750Gunyah::newUserClient(task_t, void *, UInt32, OSDictionary *, IOUserClient **)
{
  return kIOReturnUnsupported;
}
#else
IOReturn Sm8750Gunyah::setPowerState(unsigned long state, IOService *)
{
  rm.setAsleep(state == sm8750power::kOff);
  return kIOPMAckImplied;
}

IOReturn Sm8750Gunyah::newUserClient(task_t task, void *security, UInt32 type, OSDictionary *properties, IOUserClient **handler)
{
  if (IOUserClient::clientHasPrivilege(security, kIOClientPrivilegeAdministrator) != kIOReturnSuccess) return kIOReturnNotPrivileged;
  if (type || !enabled || !rm.available()) return kIOReturnUnsupported;
  Sm8750GunyahClient *client = new Sm8750GunyahClient;
  if (!client) return kIOReturnNoMemory;
  if (!client->initWithTask(task, security, type, properties) || !client->attach(this)) {
    client->release();
    return kIOReturnError;
  }
  if (!client->start(this)) {
    client->detach(this);
    client->release();
    return kIOReturnError;
  }
  *handler = client;
  return kIOReturnSuccess;
}

bool Sm8750GunyahClient::initWithTask(task_t task, void *security, UInt32 type, OSDictionary *properties)
{
  if (!IOUserClient::initWithTask(task, security, type, properties)) return false;
  // IOKit's own lock would keep IOServiceClose waiting for a vCPU that only the close wakes.
  setProperty(kIOUserClientDefaultLockingKey, kOSBooleanFalse);
  lock = IOLockAlloc();
  return lock != nullptr;
}

void Sm8750GunyahClient::free()
{
  if (lock) IOLockFree(lock);
  IOUserClient::free();
}

IOReturn Sm8750GunyahClient::create(uint64_t bytes, uint64_t sharedBytes)
{
  if (machine.guest || down) return kIOReturnBusy;
  if (!eldenGuestSize(bytes, sharedBytes)) return kIOReturnBadArgument;
  const IOReturn rc = machine.allocate(bytes, sharedBytes);
  if (rc != kIOReturnSuccess) machine.takeDown();
  return rc;
}

IOReturn Sm8750GunyahClient::load(uint64_t offset, IOExternalMethodArguments *args)
{
  if (!machine.guest || machine.vmid) return kIOReturnNotReady;
  const uint64_t total = machine.guest->getLength();
  IOMemoryDescriptor *from = args->structureInputDescriptor;
  const uint64_t bytes = from ? from->getLength() : args->structureInputSize;
  if (!bytes || offset > total || bytes > total - offset) return kIOReturnBadArgument;
  if (from && from->prepare(kIODirectionOut) != kIOReturnSuccess) return kIOReturnVMError;
  uint8_t *bounce = from ? IONewData(uint8_t, page_size) : nullptr;
  IOReturn rc = from && !bounce ? kIOReturnNoMemory : kIOReturnSuccess;
  for (uint64_t done = 0; rc == kIOReturnSuccess && done < bytes;) {
    const uint64_t n = from ? IOMin(bytes - done, uint64_t(page_size)) : bytes;
    const void *source = from ? bounce : args->structureInput;
    if ((from && from->readBytes(done, bounce, n) != n) || machine.guest->writeBytes(offset + done, source, n) != n) rc = kIOReturnVMError;
    done += n;
  }
  if (bounce) IODeleteData(bounce, uint8_t, page_size);
  if (from) from->complete(kIODirectionOut);
  return rc;
}

IOReturn Sm8750GunyahClient::begin(uint64_t dtbOffset, uint64_t dtbBytes, uint64_t *vcpus)
{
  if (!machine.guest || machine.vmid) return kIOReturnNotReady;
  if (!eldenTreeRange(machine.guest->getLength(), dtbOffset, dtbBytes)) return kIOReturnBadArgument;
  const IOReturn rc = machine.boot(dtbOffset, dtbBytes);
  *vcpus = machine.vcpuCount;
  if (rc != kIOReturnSuccess) {
    down = true;
    machine.takeDown();
  }
  return rc;
}

IOReturn Sm8750GunyahClient::run(uint64_t index, uint64_t value, uint64_t *out)
{
  IOLockLock(lock);
  if (index >= machine.vcpuCount || (running & 1u << index)) {
    const bool over = stopping || down;
    IOLockUnlock(lock);
    out[0] = kSm8750GunyahEventExit;
    return over ? kIOReturnSuccess : kIOReturnBadArgument;
  }
  running |= 1u << index;
  IOLockUnlock(lock);

  const Vcpu &vcpu = machine.vcpus[index];
  sm8750CpuQosBegin(idlePort, idle);
  uint64_t resume = value;
  IOReturn rc = kIOReturnSuccess;
  out[0] = kSm8750GunyahEventNone;
  for (;;) {
    // Taken before the hypercall: an interrupt that comes on its way out ends the wait below at once.
    const uint32_t seen = vcpu.line->now();
    if (__atomic_load_n(&stopping, __ATOMIC_ACQUIRE) || machine.status != kRunning) {
      out[0] = kSm8750GunyahEventExit;
      break;
    }
    const Registers r = hvc(kVcpuRun, vcpu.cap, resume);
    // Preempted, or waiting for another vCPU: the way out to user space lets the scheduler and signals have their turn.
    if (r.x[0] == kRetry) break;
    if (r.x[0] != kOk) {
      // The RM stops the vCPUs of an exiting machine before its notification arrives; Linux waits 500 ms for it.
      uint64_t deadline;
      clock_interval_to_deadline(500, kMillisecondScale, &deadline);
      bool aborted = false;
      for (uint32_t last = seen; !aborted && machine.status == kRunning && mach_absolute_time() < deadline; last = vcpu.line->now())
        aborted = !vcpu.line->wait(last, deadline);
      if (aborted) break;
      if (machine.status == kRunning) {
        IOLog("Sm8750Gunyah: vCPU %llu: %lld\n", index, int64_t(r.x[0]));
        rc = kIOReturnDeviceError;
        break;
      }
      continue;
    }
    resume = 0;
    if (r.x[1] == kMmioRead || r.x[1] == kMmioWrite) {
      out[0] = r.x[1] == kMmioRead ? kSm8750GunyahEventRead : kSm8750GunyahEventWrite;
      out[1] = r.x[2];
      out[2] = r.x[3];
      out[3] = r.x[4];
      break;
    }
    if (r.x[1] == kReady || r.x[1] == kBlocked) break;
    uint64_t deadline = 0;
    if (r.x[1] == kExpectsWakeupOrTimeout) {
      // In ticks of the system counter, which XNU's clock is not.
      uint64_t count, hz;
      asm volatile("isb\n mrs %0, cntvct_el0\n mrs %1, cntfrq_el0" : "=r"(count), "=r"(hz));
      if (r.x[4] <= count) continue;
      const uint64_t left = r.x[4] - count;
      uint64_t interval;
      nanoseconds_to_absolutetime(left / hz * NSEC_PER_SEC + left % hz * NSEC_PER_SEC / hz, &interval);
      clock_absolutetime_interval_to_deadline(interval, &deadline);
    } else if (r.x[1] != kExpectsWakeup && r.x[1] != kPoweredOff && r.x[1] != kSystemOff) {
      IOLog("Sm8750Gunyah: vCPU %llu: state %llu\n", index, r.x[1]);
      rc = kIOReturnUnsupported;
      break;
    }
    rm.follow(vcpu.line);
    sm8750CpuQosEnd(idlePort, idle);
    const bool woken = vcpu.line->wait(seen, deadline);
    sm8750CpuQosBegin(idlePort, idle);
    if (!woken) break;   // a signal
  }
  sm8750CpuQosEnd(idlePort, idle);

  IOLockLock(lock);
  if (out[0] == kSm8750GunyahEventNone) out[3] = resume;
  running &= ~(1u << index);
  if (!running) IOLockWakeup(lock, &running, false);
  IOLockUnlock(lock);
  return rc;
}

IOReturn Sm8750GunyahClient::ring(uint64_t label)
{
  for (unsigned i = 0; i < machine.bellCount; ++i)
    if (machine.bells[i].label == label) return hvc(kBellSend, machine.bells[i].cap, 1).x[0] == kOk ? kIOReturnSuccess : kIOReturnDeviceError;
  return kIOReturnNotFound;
}

IOReturn Sm8750GunyahClient::halt()
{
  IOLockLock(lock);
  __atomic_store_n(&stopping, true, __ATOMIC_RELEASE);
  for (unsigned i = 0; i < machine.vcpuCount; ++i) machine.vcpus[i].line->kick();
  while (running) IOLockSleep(lock, &running, THREAD_UNINT);
  const bool back = down || machine.takeDown();
  down = true;
  IOLockUnlock(lock);
  return back ? kIOReturnSuccess : kIOReturnError;
}

IOReturn Sm8750GunyahClient::clientClose()
{
  halt();
  terminate();
  return kIOReturnSuccess;
}

// A mapping holds the descriptor, so the pages outlive the machine for as long as a process still sees them.
IOReturn Sm8750GunyahClient::clientMemoryForType(UInt32 type, IOOptionBits *options, IOMemoryDescriptor **memory)
{
  if (type != kSm8750GunyahMemoryShared) return kIOReturnBadArgument;
  IOLockLock(lock);
  if (machine.shared) machine.shared->retain();
  *memory = machine.shared;
  IOLockUnlock(lock);
  *options = 0;
  return *memory ? kIOReturnSuccess : kIOReturnNotReady;
}

IOReturn Sm8750GunyahClient::externalMethod(uint32_t selector, IOExternalMethodArguments *args, IOExternalMethodDispatch *, OSObject *,
                                            void *)
{
  static constexpr struct {
    uint8_t in, out;
    bool structure;
  } shape[kSm8750GunyahMethods] = {
      {2, 0, false}, {1, 0, true}, {2, 1, false}, {2, 4, false}, {1, 0, false}, {0, 0, false}, {1, 1, false}};
  if (selector >= kSm8750GunyahMethods || args->scalarInputCount != shape[selector].in || args->scalarOutputCount != shape[selector].out ||
      (args->structureInputSize || args->structureInputDescriptor) != shape[selector].structure || args->structureOutputSize ||
      args->structureOutputDescriptor)
    return kIOReturnBadArgument;
  const uint64_t *in = args->scalarInput;
  uint64_t *out = args->scalarOutput;
  if (selector == kSm8750GunyahRun) return run(in[0], in[1], out);
  if (selector == kSm8750GunyahStop) return halt();
  // A device may finish its last request while the machine goes: its interrupt has nobody to go to.
  IOReturn rc = selector == kSm8750GunyahRing ? kIOReturnSuccess : kIOReturnNotReady;
  IOLockLock(lock);
  if (!stopping) {
    if (selector == kSm8750GunyahCreate) rc = create(in[0], in[1]);
    else if (selector == kSm8750GunyahReservation) rc = machine.guest ? kIOReturnBusy : reservation(in[0], out);
    else if (selector == kSm8750GunyahLoad) rc = load(in[0], args);
    else if (selector == kSm8750GunyahStart) rc = begin(in[0], in[1], out);
    else rc = ring(in[0]);
  }
  IOLockUnlock(lock);
  return rc;
}
#endif // ELDEN_GUNYAH_MODE == 2
