// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "Sm8750SocInfo.h"
#include <assert.h>

static int word(void *cookie, uint32_t offset, uint32_t *out)
{
    assert(offset == Sm8750SmemGlobalStart + 0x60);
    *out = *(uint32_t *)cookie;
    return 0;
}

int main(void)
{
    uint32_t value = 0x12345678u, out = 0;
    Sm8750SocInfoIo io = {&value, word};
    Sm8750SocInfo info = {.fmt = 10, .item_offset = Sm8750SmemGlobalStart, .item_bytes = 100};
    assert(EldenSocSerial(&io, &info, &out) && out == value);
    value = 0;
    assert(!EldenSocSerial(&io, &info, &out));
    value = UINT32_MAX;
    assert(!EldenSocSerial(&io, &info, &out));
    value = 4242;
    info.fmt = 9;
    assert(!EldenSocSerial(&io, &info, &out));
    info.fmt = 16;
    info.item_bytes = 99;
    assert(!EldenSocSerial(&io, &info, &out));
    info.item_bytes = 100;
    info.item_offset = 0;
    assert(!EldenSocSerial(&io, &info, &out));
    return 0;
}
