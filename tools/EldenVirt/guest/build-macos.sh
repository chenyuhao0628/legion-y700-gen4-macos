#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Cross-compile a native ARM64 guest without modifying the Linux checkout.
set -euo pipefail
if [[ $(uname -s) != Darwin || $# != 3 ]]; then
    echo "usage on macOS: $0 linux-6.1.y musl-1.2.5/include/elf.h NEW_OUTPUT" >&2
    exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
src=$(cd "$1" && pwd -P)
[[ ! -e "$3" && ! -L "$3" ]]
[[ $(shasum -a 256 "$2" | cut -d' ' -f1) == ebfb1791bae850a20dbd4ede3908365d63a38c3677f89397d36ea5a706ec6f4a ]] ||
    { echo 'unexpected musl v1.2.5 include/elf.h digest' >&2; exit 1; }
export PATH="${LLVM_BIN:-$(brew --prefix llvm)/bin}:$PATH"
if command -v gmake >/dev/null; then
    export PATH="$(brew --prefix make)/libexec/gnubin:$PATH"
fi
make --version | grep -q 'GNU Make 4\.' || { echo "GNU make 4.x is required" >&2; exit 1; }
for tool in ld.lld llvm-objcopy llvm-nm; do command -v "$tool" >/dev/null; done
export ARCH=arm64 LLVM=1 HOSTCC=/usr/bin/clang HOSTCXX=/usr/bin/clang++
export KBUILD_BUILD_USER=elden KBUILD_BUILD_HOST=guest KBUILD_BUILD_VERSION=1
export KBUILD_BUILD_TIMESTAMP='2026-12-29 00:00:00 UTC'
python3 "$here/kernel.py" --configure "$src" "$3"
out=$(cd "$3" && pwd -P)
mkdir "$out/host"
cp "$2" "$out/host/elf.h"
# modpost's private uuid_t conflicts with the name in the Darwin SDK.
cat >"$out/host/modpost-darwin.h" <<'HEADER'
#include <sys/types.h>
#include <uuid/uuid.h>
#include <unistd.h>
#define uuid_t linux_uuid_t
HEADER
make -C "$src" O="$out" -j"${JOBS:-6}" HOSTCFLAGS="-I$out/host" \
    HOSTCFLAGS_file2alias.o="-include $out/host/modpost-darwin.h" Image
python3 "$here/kernel.py" --check "$out/.config"
python3 - "$out/arch/arm64/boot/Image" <<'PY'
import struct, sys
from pathlib import Path
image = Path(sys.argv[1]).read_bytes()
if len(image) < 64 or image[56:60] != b'ARM\x64' or struct.unpack_from('<Q', image, 8)[0]:
    raise SystemExit('invalid Gunyah guest entry point')
print(f'PASS {len(image)}-byte arm64 Linux Image at offset 0')
PY
