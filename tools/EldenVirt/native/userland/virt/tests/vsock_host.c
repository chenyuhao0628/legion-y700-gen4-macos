// SPDX-License-Identifier: BSD-2-Clause-Patent
// Exercise the actual stream state machine without a guest or a host listener.
#undef NDEBUG
#include <assert.h>
#include "Vsock.h"

int main(void)
{
    (void)vs_listen;
    (void)vs_start;
    (void)vs_stop;
    int pair[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    struct vs_stream *s = &vs.streams[0];
    *s = (struct vs_stream){.fd = pair[0], .port = 49152, .requested = true};
    struct vs_header h = {.src = VS_GUEST, .dst = VS_HOST, .type = 1, .op = VS_RESPONSE,
                          .dport = s->port, .sport = VS_PORT + 1, .alloc = 64};
    const uint8_t data[] = {1, 2, 3};
    vs_from_guest(&h, data);
    assert(!s->open && !s->reset);
    --h.sport;
    vs_from_guest(&h, data);
    assert(s->open && vs_available(s) == 64);
    s->sent = 1;
    s->peer_fwd = UINT32_MAX - 1;
    assert(vs_available(s) == 61);
    h.op = VS_CREDIT;
    h.alloc = 1;
    vs_from_guest(&h, data);
    assert(!s->reset && !vs_available(s));
    h.forwarded = 2;
    vs_from_guest(&h, data);
    assert(s->reset && s->peer_fwd == 0);
    s->reset = false;
    h.forwarded = 1;
    h.op = VS_QUERY;
    vs_from_guest(&h, data);
    assert(s->credit && vs_available(s) == 1);
    h.op = VS_RW;
    h.length = VS_WINDOW + 1;
    vs_from_guest(&h, data);
    assert(s->reset && !s->queued);
    s->reset = false;
    h.length = sizeof data;
    vs_from_guest(&h, data);
    assert(!s->reset && s->queued == sizeof data);
    h.op = VS_SHUTDOWN;
    h.flags = VS_SEND;
    h.length = 0;
    vs_from_guest(&h, data);
    vs_flush(s);
    uint8_t received[sizeof data];
    assert(read(pair[1], received, sizeof received) == sizeof data);
    assert(!memcmp(received, data, sizeof data));
    assert(s->finished && s->forwarded == sizeof data && !s->queued);
    assert(read(pair[1], received, sizeof received) == 0);
    h.op = VS_RW;
    h.length = 1;
    vs_from_guest(&h, data);
    assert(s->reset && !s->queued);
    vs_reset(NULL);
    assert(!s->port && !s->open);
    close(pair[1]);
    puts("PASS vsock peer, credit wrap, bounds, partial close and reset");
    return 0;
}
