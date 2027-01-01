// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "GunyahRm.h"
#ifndef ELDEN_RM_HOST_TEST
#include "EldenMode.h"
#endif

#include "GunyahMachine.h"

// ArmCpu, beside what Sm8750Irq.h declares: the interrupt goes to the ordinal-th running CPU, which *cpu names.
extern "C" IOReturn armcpu_spi_distribute(uint32_t intid, uint32_t ordinal, uint32_t *cpu, uint64_t *router);
extern "C" int cpu_number(void);   // kern/cpu_number.h, which the SDK leaves out

namespace gunyah {

Rm rm;
#ifndef ELDEN_RM_HOST_TEST
IdlePort idlePort;
Sm8750CpuQos idle;
static void idleTimer(thread_call_param_t, thread_call_param_t) { sm8750CpuQosTimer(idlePort, idle); }

bool Rm::start(const uint8_t *property, size_t bytes)
{
  if (!queues.decode(property, bytes)) return false;
  call = IOLockAlloc();
  state = IOLockAlloc();
  idlePort.guard = IOSimpleLockAlloc();
  idlePort.timer = thread_call_allocate(idleTimer, nullptr);
  if (!call || !state || !idlePort.guard || !idlePort.timer) return false;
  tx.intid = queues.txIntid;
  rx.intid = queues.rxIntid;
  Line *const both[] = {&tx, &rx};
  for (Line *l : both) {
    const IOReturn rc = armcpu_spi_attach(l->intid, true, Line::interrupt, l, nullptr, nullptr);
    if (rc != kIOReturnSuccess) {
      IOLog("Sm8750Gunyah: interrupt %u: 0x%x\n", l->intid, rc);
      quiesce();
      return false;
    }
    l->used = true;
  }
  thread_t thread;
  if (kernel_thread_start(receiver, this, &thread) != KERN_SUCCESS) {
    quiesce();
    return false;
  }
  thread_deallocate(thread);
  uint32_t vmid = 0;
  if (transact(kVmGetVmid, nullptr, 0, &vmid, sizeof vmid) != kIOReturnSuccess || !uint16_t(vmid)) {
    quiesce();
    return false;
  }
  self = uint16_t(vmid);
  return true;
}

// Only used during service startup, before any client can exist. ArmCpu has
// no detach operation. Leave its two static Line objects in place, masked.
void Rm::quiesce()
{
  __atomic_store_n(&offline, true, __ATOMIC_RELEASE);
  if (tx.used) armcpu_spi_set_enabled(tx.intid, false);
  if (rx.used) armcpu_spi_set_enabled(rx.intid, false);
  rx.kick();
}

void Rm::receiver(void *context, wait_result_t)
{
  Rm &r = *static_cast<Rm *>(context);
  for (;;) {
    const uint32_t seen = r.rx.now();
    for (;;) {
      if (__atomic_load_n(&r.offline, __ATOMIC_ACQUIRE)) {
        thread_terminate(current_thread());
        return;
      }
      const Registers got = hvc(kMsgqRecv, r.queues.rx, uint64_t(r.in), sizeof r.in);
      if (got.x[0] != kOk) {
        if (got.x[0] != kMsgqEmpty) IOLog("Sm8750Gunyah: receive: %llu\n", got.x[0]);
        break;
      }
      const Assembler::Event event = r.assembler.feed(r.in, got.x[1]);
      if (event == Assembler::Event::malformed || r.assembler.dropped) r.abandoned(got.x[1]);
      if (event == Assembler::Event::complete) r.received();
      if (!got.x[2]) break;
    }
    r.rx.wait(seen, 0);
  }
}

#endif

void Rm::received()
{
  const uint8_t *p = assembler.payload;
  IOLockLock(state);
  if (assembler.type() == kTypeReply) {
    if (pending == assembler.first.message && seq == assembler.first.seq) {
      lost = assembler.bytes < sizeof error;
      if (!lost) {
        memcpy(&error, p, sizeof error);
        replyBytes = assembler.bytes - sizeof error;
        memcpy(reply, p + sizeof error, replyBytes);
      }
      pending = 0;
      replied = true;
      IOLockWakeup(state, &replied, true);
    }
#if ELDEN_GUNYAH_MODE == 2
  } else if (assembler.type() == kTypeNotification && assembler.bytes >= 5) {
    uint16_t vmid;
    memcpy(&vmid, p, sizeof vmid);
    for (Machine *m = machines; m; m = m->next) {
      if (m->vmid != vmid) continue;
      if (assembler.first.message == kNotifyVmExited) m->setStatus(kExited);
      // Everything else only repeats what a call has answered (gunyah_vm_rm_notification_status), perhaps too late to be true.
      else if (assembler.first.message == kNotifyVmStatus && (p[4] == kReset || p[4] == kResetFailed)) m->setStatus(p[4]);
    }
#endif
  }
  IOLockUnlock(state);
}

// If the reply was lost, its request ends with an unknown outcome.
void Rm::abandoned(uint64_t bytes)
{
  IOLog("Sm8750Gunyah: message out of order, %llu bytes\n", bytes);
  IOLockLock(state);
  if (assembler.droppedReplyTo(pending, seq)) {
    pending = 0;
    replied = lost = true;
    IOLockWakeup(state, &replied, true);
  }
  IOLockUnlock(state);
}

bool Rm::send(uint32_t message, const void *payload, size_t bytes, uint64_t deadline)
{
  Fragmenter fragments(message, seq, payload, bytes);
  bool last = false;
  while (!last) {
    const size_t n = fragments.next(out, &last);
    const uint32_t seen = tx.now();
    const Registers sent = hvc(kMsgqSend, queues.tx, n, uint64_t(out), last ? kMsgqPush : 0);
    if (sent.x[0] != kOk) {
      IOLog("Sm8750Gunyah: send 0x%x: %llu\n", message, sent.x[0]);
      return false;
    }
    // Not ready: full until the queue's interrupt. The wait may not end early, or the next fragment would be lost.
    if (!sent.x[1]) {
      while (tx.now() == seen) {
        if (mach_absolute_time() >= deadline) return false;
        tx.wait(seen, deadline, THREAD_UNINT);
      }
    }
  }
  return true;
}

// A timeout is not a refusal. A partially transmitted request, a missing
// reply or an incomplete success all leave ownership unknown. Never retry,
// reclaim with a guessed handle, or allow a new transaction on that channel.
IOReturn Rm::transact(uint32_t message, const void *payload, size_t bytes, void *answer, size_t answerBytes)
{
#if ELDEN_GUNYAH_MODE == 1
  if (message != kVmGetVmid) return kIOReturnUnsupported;
#endif
  if (bytes > kMaxRequest) return kIOReturnMessageTooLarge;
  IOLockLock(call);
  if (!available()) {
    IOLockUnlock(call);
    return kIOReturnNotReady;
  }
  IOLockLock(state);
  ++seq;
  pending = message;
  replied = lost = false;
  IOLockUnlock(state);
  uint64_t deadline;
  clock_interval_to_deadline(message == kVmGetVmid ? 2 : 30, kSecondScale, &deadline);
  const bool sent = send(message, payload, bytes, deadline);
  IOLockLock(state);
  while (sent && !replied && mach_absolute_time() < deadline)
    IOLockSleepDeadline(state, &replied, deadline, THREAD_UNINT);
  pending = 0;
  const bool valid = sent && replied && !lost;
  IOLockUnlock(state);
  IOReturn rc = kIOReturnSuccess;
  if (valid && error) {
    IOLog("Sm8750Gunyah: RM refused 0x%x: %u\n", message, error);
    rc = kIOReturnIOError;
  } else if (!valid || replyBytes < answerBytes) {
    IOLog("Sm8750Gunyah: no usable reply to 0x%x\n", message);
    quarantine();
    rc = kIOReturnIPCError;
  } else if (answer) {
    memcpy(answer, reply, answerBytes);
  }
  if (message == kVmInit || message == kVmStart || message == kMemReclaim || message == kVmDeallocVmid)
    IOLog("Sm8750Gunyah: elden rpc 0x%x result 0x%x\n", message, rc);
  IOLockUnlock(call);
  return rc;
}

#ifndef ELDEN_RM_HOST_TEST
Line *Rm::line(uint32_t virq)
{
  Line *found = nullptr;
  IOLockLock(state);
  for (Line &l : lines) {
    if (l.intid == virq) {
      found = l.used ? nullptr : &l;
      break;
    }
    if (l.intid) continue;
    const IOReturn rc = armcpu_spi_attach(virq, true, Line::interrupt, &l, nullptr, nullptr);
    if (rc == kIOReturnSuccess) {
      l.intid = virq;
      found = &l;
    } else {
      IOLog("Sm8750Gunyah: vCPU interrupt %u: 0x%x\n", virq, rc);
    }
    break;
  }
  if (found) {
    found->used = true;
    armcpu_spi_set_enabled(virq, !asleep);
  } else {
    IOLog("Sm8750Gunyah: no line for vCPU interrupt %u\n", virq);
  }
  IOLockUnlock(state);
  return found;
}

// Brings the interrupt that wakes a vCPU to the CPU its thread is about to wait on. ArmCpu routes every one to the boot CPU, which
// would have to be woken first, only to wake this one. Off meanwhile, as armcpu_spi_distribute() asks.
void Rm::follow(Line *line)
{
  const uint32_t here = uint32_t(cpu_number());
  if (line->cpu == here) return;
  uint32_t cpu;
  uint64_t router;
  IOLockLock(state);
  armcpu_spi_set_enabled(line->intid, false);
  if (armcpu_spi_distribute(line->intid, here, &cpu, &router) == kIOReturnSuccess) line->cpu = here;
  armcpu_spi_set_enabled(line->intid, !asleep);
  IOLockUnlock(state);
}

// Any enabled interrupt ends the system's sleep, and a guest's come all the time. Those that come meanwhile stay pending in the GIC;
// the vCPUs, threads of their client, stand still like every other.
void Rm::setAsleep(bool now)
{
  if (__atomic_load_n(&offline, __ATOMIC_ACQUIRE)) return;
  const bool on = !now;
  IOLockLock(state);
  asleep = now;
  if (now) sm8750CpuQosQuiesce(idlePort, idle);
  else sm8750CpuQosResume(idlePort, idle);
  armcpu_spi_set_enabled(tx.intid, on);
  armcpu_spi_set_enabled(rx.intid, on);
  for (const Line &l : lines)
    if (l.used) armcpu_spi_set_enabled(l.intid, on);
  IOLockUnlock(state);
}

#endif
}  // namespace gunyah
