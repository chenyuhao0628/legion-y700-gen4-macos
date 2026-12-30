// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <assert.h>
#include <string.h>
#include "EldenPolicy.h"

using namespace gunyah;

int main()
{
  constexpr char version[] = "elden-gh-abi-v1-sample";
  assert(eldenLoader(version, sizeof version, version));
  assert(!eldenLoader(nullptr, sizeof version, version));
  assert(!eldenLoader(version, sizeof version - 1, version));
  assert(!eldenLoader(version, sizeof version, "elden-gh-abi-v1-staler"));
  uint8_t node[40] = {};
  node[7] = 12;
  node[15] = 13;
  node[22] = node[34] = 3;
  node[23] = 0xc0;
  node[35] = 0xc1;
  node[27] = node[39] = 1;
  assert(!eldenHandoff(node, sizeof node));
  assert(!strcmp(eldenHandoff(nullptr, 0), "no-handoff"));
  for (unsigned n = 0; n < sizeof node; ++n) assert(eldenHandoff(node, n));
  assert(eldenHandoff(node, 41));
  for (unsigned i = 16; i < sizeof node; ++i) {
    node[i] ^= 1;
    assert(eldenHandoff(node, sizeof node));
    node[i] ^= 1;
  }
  node[7] = 0;
  assert(eldenHandoff(node, 40));
  node[7] = node[15];
  assert(eldenHandoff(node, 40));
  node[7] = 99;
  assert(!eldenHandoff(node, 40));
  assert(eldenApi(0x5100000000008001ull));
  assert(!eldenApi(0x5100000000008002ull) && !eldenApi(1) && !eldenApi(~0ull));
  constexpr uint64_t ram = 512ull << 20, mb = 1ull << 20;
  assert(eldenGuestSize(ram, 4 * mb) && eldenGuestSize(2 * ram, 4 * mb) && eldenGuestSize(4 * ram, 4 * mb));
  assert(!eldenGuestSize(2 * ram - mb, 4 * mb) && !eldenGuestSize(2 * ram + mb, 4 * mb));
  assert(!eldenGuestSize(3 * ram, 4 * mb) && !eldenGuestSize(2 * ram, 8 * mb));
  assert(!eldenGuestSize(0, 4 * mb) && !eldenGuestSize(ram, 2 * mb));
  assert(eldenTreeRange(ram, 32 * mb, 65536));
  assert(!eldenTreeRange(ram, 0, 65536) && !eldenTreeRange(ram, 31 * mb, 65536));
  assert(!eldenTreeRange(ram, ram, 65536) && !eldenTreeRange(ram, 32 * mb, ~0ull));
  assert(!eldenTreeRange(ram, ~0ull - 2 * mb + 1, 65536));
  uint8_t out[kMessageBytes];
  bool last = false;
  Fragmenter empty(kVmGetVmid, 1, nullptr, 0);
  assert(empty.next(out, &last) == sizeof(RpcHeader) && last);
}
