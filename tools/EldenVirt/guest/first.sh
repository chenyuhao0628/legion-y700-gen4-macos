#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build a dedicated read-only acceptance guest without mounting anything.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
mkdir -m 700 -- "${1:?new output directory}"
cd "$1"
mkdir -p root/{dev,sbin}
clang --target=aarch64-linux-gnu -c "$here/first.S" -o first.o
ld.lld -m aarch64elf -static -e _start first.o -o root/sbin/init
chmod 755 root/sbin/init
mke2fs -q -t ext4 -b 4096 -O ^has_journal -L ELDENPROBE -d root -F first.img 16M
e2fsck -fn first.img
debugfs -R 'dump /sbin/init init.check' first.img
cmp root/sbin/init init.check
echo "PASS first.img contains the static Linux PID 1"
