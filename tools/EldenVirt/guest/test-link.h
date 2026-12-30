// SPDX-License-Identifier: BSD-2-Clause-Patent
// Isolated peer for the Mac test only. No host NIC, routing or outbound traffic.
// Exercise the VMM's normal descriptor handling on both sides of a Linux ping.
#pragma once
static pthread_mutex_t peer_lock = PTHREAD_MUTEX_INITIALIZER;
static uint8_t frame[NET_HEADER + 14 + 1500];
static size_t pending_bytes;
static const uint8_t peer_mac[6] = {2, 'P', 'I', 'A', 'N', 1};

static void test_net_open(void)
{
    net_queues();
    memcpy(mac, peer_mac, sizeof mac);
    mac[5] = 2;
    frame_bytes = sizeof frame;
    packet_bytes = 1500;
    read_packets = write_packets = 1;
}

static vmnet_return_t test_read(interface_ref ref, struct vmpktdesc *packets, int *count)
{
    if (ref) return vmnet_read(ref, packets, count);
    pthread_mutex_lock(&peer_lock);
    *count = pending_bytes ? 1 : 0;
    if (pending_bytes) {
        size_t done = 0;
        for (unsigned i = 0; i < packets->vm_pkt_iovcnt && done < pending_bytes; ++i) {
            const struct iovec part = packets->vm_pkt_iov[i];
            const size_t n = part.iov_len < pending_bytes - done ? part.iov_len : pending_bytes - done;
            memcpy(part.iov_base, frame + done, n);
            done += n;
        }
        if (done != pending_bytes) abort();
        packets->vm_pkt_size = pending_bytes;
        pending_bytes = 0;
    }
    pthread_mutex_unlock(&peer_lock);
    return VMNET_SUCCESS;
}

static vmnet_return_t test_write(interface_ref ref, struct vmpktdesc *packets, int *count)
{
    if (ref) return vmnet_write(ref, packets, count);
    if (*count != 1 || packets->vm_pkt_size > sizeof frame) abort();
    uint8_t input[sizeof frame] = {0};
    size_t used = 0;
    for (unsigned i = 0; i < packets->vm_pkt_iovcnt; ++i) {
        const struct iovec part = packets->vm_pkt_iov[i];
        if (part.iov_len > sizeof input - used) abort();
        memcpy(input + used, part.iov_base, part.iov_len);
        used += part.iov_len;
    }
    if (used < NET_HEADER + 42) return VMNET_SUCCESS;
    uint8_t *eth = input + NET_HEADER, *ip = eth + 14;
    if (eth[12] == 8 && eth[13] == 6 && ip[7] == 1) { // ARP reply
        ip[7] = 2;
        uint8_t dest[4];
        memcpy(dest, ip + 24, 4);
        memcpy(ip + 18, ip + 8, 10);
        memcpy(ip + 8, peer_mac, 6);
        memcpy(ip + 14, dest, 4);
    } else if (eth[12] == 8 && eth[13] == 0 && ip[0] == 0x45 && ip[9] == 1 && ip[20] == 8) {
        uint8_t addr[4];
        memcpy(addr, ip + 12, 4);
        memcpy(ip + 12, ip + 16, 4);
        memcpy(ip + 16, addr, 4);
        ip[20] = 0;
        uint32_t sum = (ip[22] << 8) + ip[23] + 0x800;
        sum = (sum & 0xffff) + (sum >> 16);
        ip[22] = (uint8_t)(sum >> 8);
        ip[23] = (uint8_t)sum;
    } else return VMNET_SUCCESS;
    memset(input, 0, NET_HEADER);
    memcpy(eth, mac, 6);
    memcpy(eth + 6, peer_mac, 6);
    pthread_mutex_lock(&peer_lock);
    if (pending_bytes) abort();
    memcpy(frame, input, used);
    pending_bytes = used;
    pthread_mutex_unlock(&peer_lock);
    net_notify(&devices[NET], 0);
    return VMNET_SUCCESS;
}
