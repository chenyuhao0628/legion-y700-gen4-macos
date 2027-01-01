#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
failed() {
    echo ELDEN_GUEST_FAILED
    tail -30 /var/log/elden-docker.log 2>/dev/null || true
    poweroff
}
trap failed EXIT
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t tmpfs tmpfs /run
mkdir -p /run/sshd /dev/pts /dev/shm /sys/fs/cgroup
mount -t devpts -o mode=620,gid=5 devpts /dev/pts
mount -t tmpfs -o mode=1777 tmpfs /dev/shm
mount -t cgroup2 cgroup2 /sys/fs/cgroup
hostname elden-guest
ip link set lo up
offline=0
vsock=0
linktest=0
for option in $(cat /proc/cmdline); do
    case "$option" in
        elden.epoch=*) date -u -s "@$(echo "$option" | cut -d= -f2)" ;;
        elden.test=docker) offline=1 ;;
        elden.test=link) offline=1; linktest=1 ;;
        elden.transport=vsock) vsock=1 ;;
    esac
done
if [ ! -f /opt/elden/installed ]; then
    # Only pinned local packages, checked again using Alpine's signing keys.
    apk add --no-network --no-cache --repositories-file /dev/null /opt/elden/*.apk
    touch /opt/elden/installed
fi
if [ "$offline" = 0 ] && [ "$vsock" = 0 ]; then
    ip link set eth0 up
    udhcpc -i eth0 -n -t 5
fi
if [ "$linktest" = 1 ]; then
    # Only the isolated test peer, using RFC 5737 TEST-NET-1.
    test "$(cat /sys/class/net/eth0/address)" = 02:50:49:41:4e:02
    ip link set eth0 up
    ip addr add 192.0.2.2/24 dev eth0
    for n in 16 1000 1472; do
        ping -c 1 -W 3 -s "$n" 192.0.2.1 >/dev/null
    done
    echo ELDEN_LINK_OK
fi
# The v2 root has no memory.swap.max. Docker checks the daemon's own
# cgroup, so enter a leaf before exec, without moving PID 1 or the SSH relay.
echo +memory > /sys/fs/cgroup/cgroup.subtree_control
mkdir -p /sys/fs/cgroup/elden-engine
test -f /sys/fs/cgroup/elden-engine/memory.swap.max
sh -ec '
    echo $$ > /sys/fs/cgroup/elden-engine/cgroup.procs
    exec dockerd --host=unix:///var/run/docker.sock --exec-opt native.cgroupdriver=cgroupfs
' >/var/log/elden-docker.log 2>&1 &
daemon=$!
for i in $(seq 1 60); do
    docker info >/dev/null 2>&1 && break
    kill -0 "$daemon" || exit 1
    sleep 1
done
docker info --format 'Engine {{.ServerVersion}} {{.Architecture}} {{.Driver}} cgroup v{{.CgroupVersion}}'
if ! docker image inspect elden/alpine:local >/dev/null 2>&1; then
    docker image import --platform linux/arm64 /opt/elden/root.tar.gz elden/alpine:local
fi
docker run --rm --pull=never --network bridge --memory 128m --memory-swap 128m --pids-limit 64 \
    elden/alpine:local /bin/sh -ec 'test "$(uname -m)" = aarch64
        test "$(cat /sys/fs/cgroup/memory.max)" = 134217728
        test "$(cat /sys/fs/cgroup/memory.swap.max)" = 0
        test "$(cat /sys/fs/cgroup/pids.max)" = 64
        echo ELDEN_CONTAINER_OK'
if [ "$vsock" = 1 ]; then
    # Only vsock sessions can reach guest loopback ports. Ethernet keeps
    # DisableForwarding=yes. Both modes require the same pinned client key.
    /usr/sbin/sshd -f /etc/ssh/elden.conf -o ListenAddress=127.0.0.1 -o DisableForwarding=no
    /sbin/elden-vsock &
    bridge=$!
    sleep 1
    kill -0 "$bridge" || exit 1
    echo ELDEN_VSOCK_READY
elif [ "$offline" = 0 ]; then
    /usr/sbin/sshd -f /etc/ssh/elden.conf
    ip -4 -o address show dev eth0
fi
echo ELDEN_DOCKER_READY
trap - EXIT
if [ "$offline" = 1 ]; then poweroff; fi
