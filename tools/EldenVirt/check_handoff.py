#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Exercise the staged firmware parser, ADT writer and C++ driver on a real boot template."""
import argparse
import ctypes as c
from pathlib import Path
import runpy
import struct
import subprocess
import tempfile

if __package__:
    from . import stage
else:
    import stage


def check(tree, boot):
    helpers = runpy.run_path(str(tree / 'tests/boot/test_dynamic_memory.py'))
    parse = helpers['parse_adt_chosen']
    with boot.open('rb') as f:
        kc, adt, seed, trust = struct.unpack('<4I', f.read(16))
        if 1040 + kc + adt + seed + trust != boot.stat().st_size or adt > (2 << 20):
            raise ValueError('bad boot layout')
        f.seek(1040 + kc)
        original = f.read(adt)
    chosen = parse(original)
    if not chosen or 'gunyah-resource-manager' in chosen or 'elden-gunyah-abi' in chosen:
        raise ValueError('the boot template must not cache capabilities or a loader stamp')
    abi = stage.handoff_id().encode() + b'\0'
    with tempfile.TemporaryDirectory() as directory:
        tmp = Path(directory)
        darwin = tree / 'boot/darwin'
        # Use the actual definitions of the tree capacity and the driver predicate.
        (tmp / 'loader.c').write_text('''#include "DarwinBundle.c"
#include "ErhaiMemoryFdt.h"
size_t headroom(void) { return DARWIN_ADT_EXTRA_BYTES; }
const char *stamp(void) { return ELDEN_GUNYAH_ABI; }
''')
        (tmp / 'driver.cpp').write_text('''#include "EldenMode.h"
#include "EldenPolicy.h"
extern "C" bool accepts(const void *abi, size_t n, const uint8_t *wire, size_t m) {
    return gunyah::eldenLoader(abi, n, ELDEN_GUNYAH_ABI) && !gunyah::eldenHandoff(wire, m);
}
''')
        subprocess.run(['cc', '-std=c11', '-shared', '-fPIC', '-DDARWIN_IDENTITY_HOST_TEST',
                        '-I', darwin, tmp / 'loader.c', darwin / 'ErhaiMemoryFdt.c', '-o', tmp / 'loader.so'], check=True)
        subprocess.run(['c++', '-std=c++17', '-shared', '-fPIC', '-I', tree / 'drivers/soc/virt',
                        tmp / 'driver.cpp', '-o', tmp / 'driver.so'], check=True)
        loader = c.CDLL(str(tmp / 'loader.so'))
        loader.headroom.restype = c.c_size_t
        loader.stamp.restype = c.c_char_p
        if loader.stamp() + b'\0' != abi:
            raise ValueError('firmware header is stale')
        accepts = c.CDLL(str(tmp / 'driver.so')).accepts
        accepts.argtypes = [c.c_void_p, c.c_size_t, c.c_void_p, c.c_size_t]
        accepts.restype = c.c_bool
        lookup = loader.em_find_gunyah_rm
        lookup.argtypes = [c.c_void_p, c.c_size_t, c.c_void_p]
        update = loader.darwin_adt_set_chosen_property
        update.argtypes = [c.c_void_p, c.POINTER(c.c_size_t), c.c_size_t, c.c_char_p, c.c_void_p, c.c_size_t]
        update.restype = c.c_bool
        capacity = adt + loader.headroom()
        # Worst-case sizes of the existing memory properties in DarwinLoader.c.
        properties = {'dram-base': bytes(8), 'dram-size': bytes(8), 'darwinboot-dram-banks': bytes(16 * 16),
                      'darwinboot-memory-size': bytes(8), 'darwinboot-memory-excluded': bytes(64 * 16),
                      'darwinboot-memory-outside': bytes(128 * 16), 'erhai-battery-gauge': bytes(4),
                      'elden-gunyah-abi': abi}
        for parent, irq, good in (('hypervisor', 960, True), ('hypervisor', 959, False), ('soc', 960, False)):
            registers = struct.pack('>QQ', 12, 13)  # synthetic, never a live capability
            irq_data = struct.pack('>6I', 0, irq, 1, 0, 961, 1)
            props = [('compatible', b'gunyah-resource-manager\0qcom,resource-manager\0'),
                     ('reg', registers), ('interrupts', irq_data)]
            fdt = helpers['build_fdt'](('', [], [(parent, [], [('qcom,resource-manager-rpc@c', props, [])])]))
            buf = c.create_string_buffer(capacity)
            c.memmove(buf, original, adt)
            size = c.c_size_t(adt)
            wire = c.create_string_buffer(40)
            additions = properties.copy()
            if lookup(fdt, len(fdt), wire):
                additions['gunyah-resource-manager'] = wire.raw
            for name, value in additions.items():
                if not update(buf, c.byref(size), capacity, name.encode(), value, len(value)):
                    raise ValueError('ADT capacity or layout incompatible')
            received = parse(buf.raw[:size.value])
            node = received.get('gunyah-resource-manager', b'')
            stamp = received['elden-gunyah-abi']
            if (received != chosen | additions or accepts(stamp, len(stamp), node, len(node)) != good
                    or accepts(stamp, len(stamp) - 1, node, len(node))):
                raise ValueError('firmware to driver handoff regression')
    print(f'PASS real {adt}-byte ADT, synthetic RM queues, wrong SPI, missing handoff and stale ABI')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('tree', type=Path)
    parser.add_argument('boot', type=Path)
    args = parser.parse_args()
    check(args.tree.resolve(), args.boot)
