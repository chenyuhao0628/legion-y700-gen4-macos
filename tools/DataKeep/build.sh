#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build the aarch64 static f2fs-resize helper (no libc; raw syscalls).
# Requires: aarch64-linux-gnu-gcc (e.g. `sudo apt-get install -y gcc-aarch64-linux-gnu` on Ubuntu).
set -euo pipefail
cd "$(dirname "$0")"
CC="${CC:-aarch64-linux-gnu-gcc}"
"$CC" -nostdlib -static -O2 -fno-builtin -fno-stack-protector -o f2fs-resize f2fs-resize.c
ls -la f2fs-resize
file f2fs-resize 2>/dev/null || true
