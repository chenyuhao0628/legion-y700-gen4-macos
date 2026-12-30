// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host-initiated virtio-vsock STREAM connections to a single guest SSH relay.
// Virtio 1.3 section 5.10. All accesses to rings and sessions hold the device
// lock. Socket I/O is nonblocking, and no guest field can select a host path.
#pragma once
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include "Virtio.h"

enum { VS_REQUEST = 1, VS_RESPONSE, VS_RST, VS_SHUTDOWN, VS_RW, VS_CREDIT, VS_QUERY };
enum { VS_RCV = 1, VS_SEND = 2, VS_HOST = 2, VS_GUEST = 3, VS_PORT = 2222,
       VS_LIMIT = 16, VS_WINDOW = 128 * 1024, VS_MAX_PACKET = 65536 };
static const uint64_t vs_cid = VS_GUEST;
struct vs_header {
    uint64_t src, dst;
    uint32_t sport, dport, length;
    uint16_t type, op;
    uint32_t flags, alloc, forwarded;
} __attribute__((packed));
_Static_assert(sizeof(struct vs_header) == 44, "virtio-vsock header size");

struct vs_stream {
    int fd;
    uint32_t port, sent, forwarded, limit, peer_fwd, queued, last_credit;
    bool requested, open, reset, dead, credit, eof, finished;
    uint8_t shutdown;
    time_t last_io;
    uint8_t data[VS_WINDOW];
};
struct vs_server {
    int listener, directory_fd, kick[2];
    char directory[64], path[96];
    struct device *device;
    pthread_mutex_t *lock;
    pthread_t worker;
    atomic_bool stop;
    uint32_t next;
    struct vs_stream streams[VS_LIMIT];
};
static struct vs_server vs = {.listener = -1, .directory_fd = -1, .kick = {-1, -1}, .next = 49152};

static void vs_drop(struct vs_stream *s)
{
    if (s->port) {
        close(s->fd);
        memset(s, 0, sizeof *s);
    }
}
static void vs_reset(struct device *d)
{
    (void)d;
    for (unsigned i = 0; i < VS_LIMIT; ++i)
        vs_drop(&vs.streams[i]);
}
static void vs_notify(struct device *d, unsigned queue)
{
    (void)d;
    (void)queue;
    (void)!write(vs.kick[1], "", 1);
}
static uint32_t vs_available(const struct vs_stream *s)
{
    // Counters are modulo 2^32. A shrinking or invalid peer window cannot
    // underflow into an unrestricted send.
    const uint32_t outstanding = s->sent - s->peer_fwd;
    return outstanding < s->limit ? s->limit - outstanding : 0;
}
static void vs_from_guest(const struct vs_header *h, const uint8_t *payload)
{
    if (h->src != VS_GUEST || h->dst != VS_HOST || h->sport != VS_PORT || h->type != 1)
        return;
    for (unsigned i = 0; i < VS_LIMIT; ++i) {
        struct vs_stream *s = &vs.streams[i];
        if (!s->port || s->port != h->dport || !s->requested || s->dead)
            continue;
        s->last_io = time(NULL);
        if (h->op == VS_RST) {
            s->dead = true;
            return;
        }
        if (h->forwarded - s->peer_fwd > s->sent - s->peer_fwd ||
            (h->op != VS_RW && h->length) || (h->op != VS_RESPONSE && !s->open)) {
            s->reset = true;
            return;
        }
        s->peer_fwd = h->forwarded;
        s->limit = h->alloc;
        switch (h->op) {
        case VS_RESPONSE:
            if (s->open) s->reset = true;
            s->open = true;
            break;
        case VS_RW:
            if (h->length > VS_WINDOW - s->queued || (s->shutdown & VS_SEND)) {
                s->reset = true;
                break;
            }
            memcpy(s->data + s->queued, payload, h->length);
            s->queued += h->length;
            break;
        case VS_CREDIT: break;
        case VS_QUERY: s->credit = true; break;
        case VS_SHUTDOWN: s->shutdown |= h->flags & (VS_SEND | VS_RCV); break;
        default: s->reset = true;
        }
        return;
    }
}
static void vs_tx(struct device *d)
{
    struct buffer b[VQ_ENTRIES];
    uint8_t packet[sizeof(struct vs_header) + VS_MAX_PACKET];
    unsigned n, used = 0;
    uint16_t head;
    while (used < VQ_ENTRIES && (n = virtio_take(d, 1, b, &head))) {
        size_t bytes = 0;
        for (unsigned i = 0; i < n; ++i) {
            if (b[i].write || b[i].bytes > sizeof packet - bytes) {
                virtio_broken(d);
                return;
            }
            memcpy(packet + bytes, b[i].at, b[i].bytes);
            bytes += b[i].bytes;
        }
        struct vs_header header;
        if (bytes >= sizeof header) {
            memcpy(&header, packet, sizeof header);
            if (header.length == bytes - sizeof header)
                vs_from_guest(&header, packet + sizeof header);
        }
        virtio_give(d, 1, head, 0);
        ++used;
    }
    if (used) virtio_used(d, 1);
}

// Hand one packet to Linux. If no RX chain is ready leave all input in the
// Unix socket. Never advance the stream past what this chain can hold.
static bool vs_rx(struct device *d, struct vs_stream *s)
{
    struct buffer b[VQ_ENTRIES];
    uint16_t head;
    const unsigned n = virtio_take(d, 0, b, &head);
    if (!n) return false;
    struct {
        struct vs_header h;
        uint8_t data[4096];
    } packet = {.h = {.src = VS_HOST, .dst = VS_GUEST, .sport = s->port, .dport = VS_PORT, .type = 1,
                       .alloc = VS_WINDOW, .forwarded = s->forwarded}};
    size_t bytes = 0;
    for (unsigned i = 0; i < n && b[i].write; ++i) bytes += b[i].bytes;
    if (bytes < sizeof packet.h + 1) {
        virtio_broken(d);
        return false;
    }
    if (s->reset || (s->shutdown == (VS_SEND | VS_RCV) && !s->queued)) {
        packet.h.op = VS_RST;
        s->dead = true;
    } else if (!s->requested) {
        packet.h.op = VS_REQUEST;
        s->requested = true;
    } else if (s->open && !s->eof && !(s->shutdown & VS_RCV) && vs_available(s)) {
        size_t room = bytes - sizeof packet.h;
        if (room > sizeof packet.data) room = sizeof packet.data;
        if (room > vs_available(s)) room = vs_available(s);
        const ssize_t r = read(s->fd, packet.data, room);
        if (r > 0) {
            packet.h.op = VS_RW;
            packet.h.length = (uint32_t)r;
            s->sent += (uint32_t)r;
        } else if (!r || (errno != EAGAIN && errno != EINTR)) {
            packet.h.op = VS_SHUTDOWN;
            packet.h.flags = VS_SEND;
            s->eof = true;
        }
    }
    if (!packet.h.op && s->credit) packet.h.op = VS_CREDIT;
    if (!packet.h.op) {
        --d->queue[0].taken;
        return false;
    }
    s->last_io = time(NULL);
    s->credit = false;
    s->last_credit = s->forwarded;
    const uint32_t size = sizeof packet.h + packet.h.length;
    if (virtio_fill(b, n, (const uint8_t *)&packet, size) != size) {
        virtio_broken(d);
        return false;
    }
    virtio_give(d, 0, head, size);
    virtio_used(d, 0);
    return true;
}

static void vs_flush(struct vs_stream *s)
{
    if (s->queued) {
        const ssize_t n = write(s->fd, s->data, s->queued);
        if (n > 0) {
            s->forwarded += (uint32_t)n;
            s->queued -= (uint32_t)n;
            memmove(s->data, s->data + n, s->queued);
            if (s->forwarded - s->last_credit >= VS_WINDOW / 4) s->credit = true;
        } else if (!n || (errno != EAGAIN && errno != EINTR)) {
            s->queued = 0;
            s->reset = true;
        }
    }
    if (!s->queued && !s->finished && (s->shutdown & VS_SEND)) {
        shutdown(s->fd, SHUT_WR);
        s->finished = true;
    }
}
static void *vs_pump(void *unused)
{
    (void)unused;
    struct device *d = vs.device;
    while (!atomic_load(&vs.stop)) {
        struct pollfd fds[2 + VS_LIMIT] = {{.fd = vs.kick[0], .events = POLLIN}, {.fd = vs.listener, .events = POLLIN}};
        unsigned count = 2;
        bool progress = false, vacancy = false;
        pthread_mutex_lock(vs.lock);
        vs_tx(d);
        const time_t now = time(NULL);
        for (unsigned i = 0; i < VS_LIMIT; ++i) {
            struct vs_stream *s = &vs.streams[i];
            if (s->port && (!s->open || s->eof || s->shutdown || s->dead) && now - s->last_io > 30)
                vs_drop(s);
            if (!s->port) {
                const int fd = accept(vs.listener, NULL, NULL);
                if (fd < 0) {
                    vacancy = true;
                    continue;
                }
                if (fcntl(fd, F_SETFL, O_NONBLOCK)) {
                    close(fd);
                    continue;
                }
                s->fd = fd;
                s->port = vs.next++;
                s->last_io = now;
                if (vs.next < 49152) vs.next = 49152;
            }
            vs_flush(s);
            if (!s->dead && vs_rx(d, s)) progress = true;
            if (s->dead && !s->queued) {
                vs_drop(s);
                vacancy = true;
                continue;
            }
            short events = s->queued ? POLLOUT : 0;
            const struct queue *q = &d->queue[0];
            const uint8_t *a = q->ready ? region_at(d->shared, q->avail, 4) : NULL;
            if (a && q->taken != load(a + 2, 2) && s->open && !s->dead && !s->eof &&
                !(s->shutdown & VS_RCV) && vs_available(s)) events |= POLLIN;
            if (events) fds[count++] = (struct pollfd){.fd = s->fd, .events = events};
        }
        pthread_mutex_unlock(vs.lock);
        if (progress) continue;
        if (!vacancy) fds[1].fd = -1;
        if (poll(fds, count, 1000) > 0 && (fds[0].revents & POLLIN)) {
            uint8_t bytes[256];
            (void)!read(vs.kick[0], bytes, sizeof bytes);
        }
    }
    return NULL;
}
static void vs_cleanup(void)
{
    if (vs.listener >= 0) close(vs.listener);
    // The caller can rename the directory after the root VMM gives it away.
    // Unlink only in the directory we created, never follow a replacement.
    if (vs.directory_fd >= 0) {
        unlinkat(vs.directory_fd, "ssh.sock", 0);
        close(vs.directory_fd);
    }
    if (*vs.directory) rmdir(vs.directory);
}
static bool vs_listen(struct device *d, pthread_mutex_t *lock)
{
    strcpy(vs.directory, "/private/tmp/elden-virt-XXXXXX");
    if (!mkdtemp(vs.directory)) return false;
    atexit(vs_cleanup);
    vs.directory_fd = open(vs.directory, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC);
    if (vs.directory_fd < 0) return false;
    vs.device = d;
    vs.lock = lock;
    vs.listener = socket(AF_UNIX, SOCK_STREAM, 0);
    if (vs.listener < 0 || fcntl(vs.listener, F_SETFL, O_NONBLOCK) || pipe(vs.kick) ||
        fcntl(vs.kick[1], F_SETFL, O_NONBLOCK)) return false;
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    snprintf(vs.path, sizeof vs.path, "%s/ssh.sock", vs.directory);
    if (strlen(vs.path) >= sizeof addr.sun_path) return false;
    strcpy(addr.sun_path, vs.path);
    if (bind(vs.listener, (struct sockaddr *)&addr, sizeof addr) || chmod(vs.path, 0600) ||
        listen(vs.listener, VS_LIMIT)) return false;
    // The root-only tablet VMM can hand just its private socket to its caller.
    const char *caller = getenv("SUDO_UID");
    if (!geteuid() && caller && *caller) {
        char *end;
        const unsigned long uid = strtoul(caller, &end, 10);
        if (*end || uid >= UINT32_MAX || chown(vs.path, (uid_t)uid, (gid_t)-1) ||
            chown(vs.directory, (uid_t)uid, (gid_t)-1)) return false;
    }
    return true;
}
static bool vs_start(void)
{
    if (pthread_create(&vs.worker, NULL, vs_pump, NULL)) return false;
    fprintf(stderr, "ELDEN_SSH_SOCKET=%s\n", vs.path);
    return true;
}
static void vs_stop(void)
{
    atomic_store(&vs.stop, true);
    vs_notify(NULL, 0);
    pthread_join(vs.worker, NULL);
    pthread_mutex_lock(vs.lock);
    vs_reset(NULL);
    pthread_mutex_unlock(vs.lock);
}
