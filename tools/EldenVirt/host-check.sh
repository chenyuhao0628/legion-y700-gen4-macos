#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Test a tree prepared by stage.py. No USB, signing, loading or firmware access.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
if [[ ${1:-} == --memory-only ]]; then
    # Exercise partial allocations and refused loans without a tablet or staged firmware.
    cd "$here/native"
    suites=(machine_host)
else
    cd "${1:?staged source tree}"
    export PYTHONDONTWRITEBYTECODE=1 ERHAI_BOARD=elden
    python3 "$here/../../scripts/check_virt_port.py" --tree . --strict
    python3 tests/boot/test_dynamic_memory.py -k gunyah
    suites=(abi_host elden_host machine_host)
fi
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
d=drivers/soc/virt
v=userland/virt
flags=(-Wall -Wextra -Werror -fsanitize=address,undefined -fno-sanitize-recover=all)
for test in "${suites[@]}"; do
    c++ -std=c++17 "${flags[@]}" -I"$d" "$d/tests/$test.cpp" -o "$out/$test"
    "$out/$test"
done
if [[ $1 == --memory-only ]]; then exit 0; fi
for test in virtio devices vsock; do
    cc -std=c11 -D_DEFAULT_SOURCE -D_DARWIN_C_SOURCE -pthread "${flags[@]}" -I"$v" "$v/tests/${test}_host.c" -o "$out/$test"
done
"$out/virtio" "$out/guest.dtb" "$out/first.dtb" "$out/default.dtb"
"$out/devices"
"$out/vsock"
for file in guest first default; do
    dtc -q -I dtb -O dts -o /dev/null "$out/$file.dtb"
    [[ $(fdtget -t bx "$out/$file.dtb" /chosen rng-seed | wc -w) -eq 32 ]]
done
[[ $(fdtget -l "$out/first.dtb" / | grep -c '^virtio_mmio@') == 2 ]]
[[ $(fdtget -l "$out/guest.dtb" / | grep -c '^virtio_mmio@') == 3 ]]
[[ $(fdtget -tx "$out/first.dtb" /memory reg) == '0 80000000 0 20400000' ]]
[[ $(fdtget -tx "$out/default.dtb" /memory reg) == '0 80000000 0 40400000' ]]
[[ $(fdtget -tx "$out/default.dtb" /gunyah-vm-config/memory size-max) == '0 40000000' ]]
[[ $(fdtget -tx "$out/default.dtb" /reserved-memory/shm@c0000000 reg) == '0 c0000000 0 400000' ]]
[[ $(fdtget -tx "$out/guest.dtb" /memory reg) == '0 80000000 0 80400000' ]]
[[ $(fdtget -tx "$out/guest.dtb" /gunyah-vm-config/memory size-max) == '0 80000000' ]]
[[ $(fdtget -tx "$out/guest.dtb" /reserved-memory/shm@100000000 reg) == '1 0 0 400000' ]]
echo "PASS FDT, ABI, elden policy, virtio, devices"
if [[ $(uname -s) != Darwin ]]; then
    echo "SKIP arm64e object and vmnet checks (requires macOS SDK)"
    exit 0
fi
python3 "$here/mac_driver.py" . "$out"
echo "PASS arm64e kernel objects + native glue (unlinked), arm64 vmnet VMM (linked)"
