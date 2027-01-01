// SPDX-License-Identifier: BSD-2-Clause-Patent
// Drive the actual request, reply, allocation and teardown paths with a synthetic RM.
#undef NDEBUG
#define ELDEN_RM_HOST_TEST 1
#define ELDEN_GUNYAH_MODE 2
#include "../GunyahRm.cpp"
#include "../GunyahMachine.cpp"
#include <algorithm>
#include <cstdio>
#include <vector>

using namespace gunyah;
static IOLock rpc, stateLock;
static vm_page pages[(2048ull << 20) / page_size];
static unsigned allocated, freed;
static uint64_t partialLimit;
static bool checkInterleave;
static uint64_t allocatedBytes;
static IOBufferMemoryDescriptor dma;
static Assembler requests;
static std::vector<uint32_t> calls;
enum Fault { None, Refuse, NoReply, WrongSeq, SendFailure, TxStall, NoNotice, ShortReply, Fragmented, SmallBlocks };
static Fault fault;
static uint32_t failAt;

extern "C" kern_return_t cpm_allocate(vm_size_t size, vm_page **p, ppnum_t max, ppnum_t mask, boolean_t wire, int flags)
{
  assert(!stateLock.held);
  assert(!max && wire && flags == 0x80 && size >= (64u << 10) && size <= SM8750_GUNYAH_CHUNK);
  const unsigned count = unsigned(size / page_size);
  assert((count & (count - 1)) == 0 && mask == count - 1);
  if (checkInterleave) {
    checkInterleave = false;
    Machine other{};
    uint64_t spare;
    assert(reservation(kSm8750ReserveOff, &spare) == kIOReturnBusy);
    assert(other.allocate(SM8750_GUNYAH_DEFAULT, SM8750_GUNYAH_SHARED) == kIOReturnBusy);
    assert(other.takeDown());
  }
  if (fault == Fragmented && size > partialLimit - allocatedBytes) return 1;
  if (fault == SmallBlocks && size > (64u << 10)) return 1;
  assert(allocated + count <= sizeof pages / sizeof *pages);
  allocatedBytes += size;
  *p = &pages[allocated];
  // Real CPM returns a list of contiguous pages. Gaps between lists force MEM_APPEND.
  const unsigned base = 0x40000u + 2 * allocated;
  assert(!(base & mask));
  for (unsigned i = 0; i < count; ++i) pages[allocated++] = {base + i, i + 1 == count, false};
  return 0;
}
extern "C" vm_page *vm_page_get_next(vm_page *p) { assert(!p->released); return p->last ? nullptr : p + 1; }
extern "C" ppnum_t vm_page_get_phys_page(vm_page *p) { return p->page; }
extern "C" void vm_page_free_unlocked(vm_page *p) { assert(!stateLock.held && !p->released); p->released = true; ++freed; }
IOBufferMemoryDescriptor *IOBufferMemoryDescriptor::inTaskWithOptions(int, int, uint64_t bytes, uint64_t)
{
  assert(!dma.refs);
  dma.bytes = bytes;
  dma.refs = 1;
  return &dma;
}
Line *Rm::line(uint32_t virq)
{
  assert(virq == 80 && !lines[0].used);
  lines[0] = {virq, true};
  return &lines[0];
}

static void deliver(uint32_t id, uint16_t seq, uint8_t type, const uint8_t *payload, size_t n)
{
  RpcHeader header{kRpcApi, type, seq, id};
  uint8_t wire[kMessageBytes]{};
  assert(n <= kPayloadBytes);
  memcpy(wire, &header, sizeof header);
  memcpy(wire + sizeof header, payload, n);
  assert(rm.assembler.feed(wire, n + sizeof header) == Assembler::Event::complete);
  rm.received();
}

Registers gunyah::hvc(uint64_t call, uint64_t, uint64_t n, uint64_t data, uint64_t push)
{
  assert(call == kMsgqSend && rpc.held && !stateLock.held);
  const auto event = requests.feed(reinterpret_cast<const uint8_t *>(data), n);
  assert(event == (push ? Assembler::Event::complete : Assembler::Event::none));
  const uint32_t message = requests.first.message;
  const Fault active = message == failAt ? fault : None;
  if (active == SendFailure) return {{1, 0}};
  if (active == TxStall) return {{0, 0}};
  if (!push) return {{0, 1}};
  calls.push_back(message);
  if (active == NoReply) return {{0, 1}};
  uint8_t payload[kPayloadBytes]{};
  Words reply{payload, 0};
  reply.u32(active == Refuse ? 0xA : 0);
  if (active != Refuse && active != ShortReply) {
    switch (message) {
      case kVmGetVmid: reply.u32(3); break;
      case kVmAllocVmid: reply.u32(7); break;
      case kMemLend: reply.u32(10); break;
      case kMemShare: reply.u32(20); break;
      case kVmConfigImage: {
        ConfigImage cfg;
        assert(requests.bytes == sizeof cfg);
        memcpy(&cfg, requests.payload, sizeof cfg);
        assert(cfg.vmid == 7 && cfg.handle == 10 && !cfg.auth && !cfg.imageOffset && !cfg.imageBytes);
        assert(cfg.dtbOffset == (32 << 20) && cfg.dtbBytes == 65536);
        break;
      }
      case kVmGetHypResources: {
        HypResource cpu{};
        cpu.type = kVcpu;
        cpu.virq = 80;
        cpu.cap = 9;
        reply.u32(1);
        reply.put(&cpu, sizeof cpu);
        break;
      }
      case kVmStop:
      case kVmReset:
        if (active != NoNotice) {
          // Notifications are allowed to overtake the RPC reply.
          uint8_t notice[] = {7, 0, 0, 0, kReset};
          deliver(message == kVmStop ? kNotifyVmExited : kNotifyVmStatus, 0, kTypeNotification, notice, sizeof notice);
        }
        break;
      case kMemReclaim: {
        uint32_t handle;
        assert(requests.bytes == 2 * sizeof handle);
        memcpy(&handle, requests.payload, sizeof handle);
        assert(handle == 10 || (handle == 20 && failAt != kMemAppend));
        break;
      }
      case kVmDeallocVmid: {
        uint32_t vmid;
        assert(requests.bytes == sizeof vmid);
        memcpy(&vmid, requests.payload, sizeof vmid);
        assert(vmid == 7);
        break;
      }
      case kMemAppend: case kVmInit: case kVmStart: break;
      default: assert(false);
    }
  }
  deliver(message, requests.first.seq + (active == WrongSeq), kTypeReply, payload, reply.bytes);
  return {{0, 1}};
}

static void restart(uint32_t operation, Fault error)
{
  assert(!rpc.held && !stateLock.held && !rm.machines);
  rm = {};
  rm.call = &rpc;
  rm.state = &stateLock;
  rm.self = 3;
  dma = {};
  allocated = freed = 0;
  allocatedBytes = 0;
  requests = {};
  calls.clear();
  ticks = reservedBytes = 0;
  failAt = operation;
  fault = error;
}

int main()
{
  constexpr uint64_t ram = 2048ull << 20, shared = SM8750_GUNYAH_SHARED;
  Machine vm{};
  auto launch = [&]() {
    assert(vm.allocate(ram, shared) == kIOReturnSuccess);
    return vm.boot(32 << 20, 65536);
  };
  restart(0, None);
  assert(launch() == kIOReturnSuccess && vm.status == kRunning);
  assert(vm.takeDown() && !reservedBytes && freed == allocated && !dma.refs && !ticks);
  assert((calls == std::vector<uint32_t>{kVmAllocVmid, kMemLend, kMemAppend, kMemShare, kVmConfigImage,
          kVmInit, kVmGetHypResources, kVmGetHypResources, kVmStart, kVmStop, kVmReset,
          kMemReclaim, kMemReclaim, kVmDeallocVmid}));
  constexpr uint64_t small = 1024ull << 20;
  uint64_t spare;
  restart(0, None);
  reservedBytes = max_mem / 2 - small;
  assert(vm.allocate(small, shared) == kIOReturnNoResources && vm.takeDown());
  assert(reservedBytes == max_mem / 2 - small && !allocated && calls.empty());
  for (unsigned limit : {490, 899}) {  // #234 and #233, before any RPC
    partialLimit = uint64_t(limit) << 20;
    for (uint64_t size : {small, ram}) {
      restart(0, Fragmented);
      assert(vm.allocate(size, shared) == kIOReturnNoMemory && allocatedBytes == partialLimit);
      assert(vm.takeDown() && !reservedBytes && freed == allocated && !dma.refs && calls.empty());
    }
    restart(0, Fragmented);
    assert(reservation(kSm8750ReserveOn, &spare) == kIOReturnNoMemory);
    assert(reservation(kSm8750ReserveStatus, &spare) == kIOReturnSuccess && !spare);
    assert(!reservedBytes && freed == allocated && !dma.refs && calls.empty());
  }
  restart(0, Fragmented);
  partialLimit = small;
  assert(vm.allocate(small, shared) == kIOReturnSuccess && reservedBytes == small + shared);
  assert(reservation(kSm8750ReserveOn, &spare) == kIOReturnBusy);
  assert(vm.boot(32 << 20, 65536) == kIOReturnSuccess);
  assert(std::count(calls.begin(), calls.end(), kMemAppend) == 0);
  assert(vm.takeDown() && !reservedBytes && freed == allocated && !dma.refs);
  restart(0, SmallBlocks);
  assert(vm.allocate(small, shared) == kIOReturnSuccess && vm.runs[0].count == 16384);
  assert(vm.boot(32 << 20, 65536) == kIOReturnSuccess);
  assert(std::count(calls.begin(), calls.end(), kMemAppend) == 31);
  assert(vm.takeDown() && !reservedBytes && freed == small / page_size && !dma.refs);

  // A reservation never gets a VMID. Only the matching launch can consume it, exactly once.
  restart(0, None);
  assert(reservation(99, &spare) == kIOReturnBadArgument);
  assert(reservation(kSm8750ReserveStatus, &spare) == kIOReturnSuccess && !spare && !allocated);
  checkInterleave = true;
  assert(reservation(kSm8750ReserveOn, &spare) == kIOReturnSuccess && spare == small && !checkInterleave);
  assert(reservation(kSm8750ReserveOn, &spare) == kIOReturnSuccess && spare == small);
  assert(allocatedBytes == small && reservedBytes == small + shared && calls.empty());
  assert(vm.allocate(ram, shared) == kIOReturnBusy && vm.takeDown());
  assert(reservation(kSm8750ReserveStatus, &spare) == kIOReturnSuccess && spare == small);
  assert(reservation(kSm8750ReserveOff, &spare) == kIOReturnSuccess && !spare);
  assert(reservation(kSm8750ReserveOff, &spare) == kIOReturnSuccess && !spare);
  assert(!reservedBytes && freed == allocated && !dma.refs && calls.empty());
  for (auto error : {None, NoReply}) {
    restart(kMemLend, error);
    assert(reservation(kSm8750ReserveOn, &spare) == kIOReturnSuccess && spare == small);
    assert(vm.allocate(small, shared) == kIOReturnSuccess);
    assert(allocatedBytes == small && reservedBytes == small + shared && calls.empty());
    assert(reservation(kSm8750ReserveStatus, &spare) == kIOReturnSuccess && !spare);
    if (error == None) {
      assert(vm.boot(32 << 20, 65536) == kIOReturnSuccess);
      assert(vm.takeDown() && !reservedBytes && freed == allocated && !dma.refs);
    } else {
      assert(vm.boot(32 << 20, 65536) == kIOReturnIPCError);
      assert(!vm.takeDown() && reservedBytes == small && !freed && !dma.refs);
      assert(reservation(kSm8750ReserveOn, &spare) == kIOReturnNotReady);
    }
  }
  puts("PASS 490/899 MiB failures, 1 GiB on demand, opt-in reservation, consumption, release and quarantine");
  // An explicit MEM_APPEND refusal leaves the first parcel to reclaim.
  restart(kMemAppend, Refuse);
  assert(launch() == kIOReturnIOError && rm.available());
  assert(vm.takeDown() && !reservedBytes && freed == allocated && !dma.refs);
  assert((calls == std::vector<uint32_t>{kVmAllocVmid, kMemLend, kMemAppend, kMemReclaim, kVmDeallocVmid}));
  puts("PASS partial allocation and MEM_APPEND refusal reclaim only the resources acquired");
  restart(kVmInit, Refuse);
  assert(launch() == kIOReturnIOError && vm.status == kInitFailed && rm.available());
  assert(vm.takeDown() && !reservedBytes && freed == allocated && !dma.refs);
  assert(std::find(calls.begin(), calls.end(), kVmStart) == calls.end());
  assert(std::count(calls.begin(), calls.end(), kMemReclaim) == 2);
  for (auto error : {NoReply, WrongSeq, TxStall, SendFailure, ShortReply}) {
    restart(kMemLend, error);
    assert(launch() == kIOReturnIPCError && !rm.available());
    assert(!vm.takeDown() && reservedBytes == ram && !freed && !dma.refs);
    assert(ticks == (error == SendFailure || error == ShortReply ? 0 : 30));
    assert(vm.allocate(ram, shared) == kIOReturnNotReady && reservedBytes == ram);
    assert(std::find(calls.begin(), calls.end(), kMemReclaim) == calls.end());
  }
  for (auto message : {kMemShare, kVmInit, kVmStart, kVmStop, kVmReset, kMemReclaim}) {
    restart(message, message == kVmStop || message == kVmReset ? NoNotice : NoReply);
    const auto result = launch();
    assert(result == (message == kMemShare || message == kVmInit || message == kVmStart
                      ? kIOReturnIPCError : kIOReturnSuccess));
    assert(!vm.takeDown() && !rm.available() && ticks == 30);
    assert(reservedBytes == ram + shared && !freed && dma.refs && calls.back() == message);
  }
  restart(kVmGetVmid, NoReply);
  uint32_t id;
  assert(rm.transact(kVmGetVmid, nullptr, 0, &id, sizeof id) == kIOReturnIPCError && ticks == 2);
  puts("PASS RM sequence, VM_INIT refusal, lost replies, TX stalls, delayed notifications and memory ownership");
}
