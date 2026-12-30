// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "GunyahAbi.h"
#include "Sm8750GunyahClient.h"

namespace gunyah {
template <size_t N>
inline bool eldenLoader(const void *data, size_t bytes, const char (&expected)[N])
{
  return data && bytes == N && __builtin_memcmp(data, expected, N) == 0;
}

// TB322FC /hypervisor RM queues from the live overlay. Never reuse capability
// IDs from another boot. Match the exact SPI tuples before attaching anything.
inline const char *eldenHandoff(const uint8_t *p, size_t bytes)
{
  if (!p) return "no-handoff";
  Queues q{};
  if (!q.decode(p, bytes)) return "invalid-queues";
  if (q.txIntid != 992 || q.rxIntid != 993 ||
      Queues::big(p + 24, 4) != 1 || Queues::big(p + 36, 4) != 1)
    return "unexpected-irq";
  return nullptr;
}

inline bool eldenApi(uint64_t id)
{
  // config/virt_research.toml: Gunyah 0x51, API v1. Ignore variant bits.
  return (id >> 56) == 0x51 && (id & kApiVersionMask) == kApiVersion;
}

inline bool eldenGuestSize(uint64_t memory, uint64_t shared)
{
  // Limit initial bring-up to the 512 MiB probe and the 2 GiB Docker guest.
  return (memory == (512ull << 20) || memory == (2048ull << 20)) && shared == SM8750_GUNYAH_SHARED;
}

inline bool eldenTreeRange(uint64_t memory, uint64_t offset, uint64_t bytes)
{
  return offset && !(offset % SM8750_GUNYAH_CHUNK) && bytes == 65536 &&
         offset <= memory && bytes <= memory - offset;
}
}  // namespace gunyah
