#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Verify the actual linked driver against the XNU class layouts and Gunyah mode."""
from bisect import bisect_right
import json
import runpy
import struct

BUNDLE = 'org.erhai.driver.Sm8750Gunyah'
LAYOUTS = {'probe': (272, 0, 0), 'rm': (272, 0, 3), 'vm': (272, 306, 5)}


def check_layout(mode, info):
    fields = tuple(info.get(k) for k in ('service_slots', 'client_slots', 'hvc_instructions'))
    if any(type(v) is not int for v in fields) or fields != LAYOUTS.get(mode):
        raise ValueError(f'unexpected IOKit layout or HVC count for {mode}: {fields}')


def check_vmm(data, abi):
    # A native arm64 Mach-O executable, built with this generation of the
    # loader and driver. The VMM repeats the ABI and state checks at runtime.
    if (len(data) < 32 or struct.unpack_from('<II', data) != (0xfeedfacf, 0x0100000c)
            or struct.unpack_from('<I', data, 12)[0] != 2
            or data.count(b'elden-gh-abi-') != 1
            or any(mark not in data for mark in (abi.encode() + b'\0', b'elden-gunyah-vm\0',
                                                  b'vm-enabled\0', b'ELDEN_SSH_SOCKET=', b'ELDEN_VM_STOPPED '))):
        raise ValueError('incompatible VMM architecture, handoff or VM transport')


def check_slots(base, derived, overrides):
    if len(base) != len(derived) or not base:
        raise ValueError(f'IOKit slot count mismatch: {len(base)} vs {len(derived)}')
    changed = set()
    for index, (a, b) in enumerate(zip(base, derived)):
        if not a or not b or a[1:] != b[1:]:
            raise ValueError(f'IOKit missing or incompatible chained pointer at slot {index}')
        if a[0] != b[0]:
            changed.add(index)
    if changed != overrides:
        raise ValueError(f'unexpected IOKit method overrides: {sorted(changed)}')


def verify(tree, build, mode):
    parser = runpy.run_path(str(tree / 'tools/build-support/kc/fileset_kc.py'))['Kernelcache']
    kc = parser((build / 'kernelcollection-persistent.bin').read_bytes())
    native = json.loads((build / 'kernelcollection-persistent.natives.json').read_text())
    kernel = {name: va for name, _, sect, _, va in kc.symbols(kc.macho('com.apple.kernel')) if va and sect}
    # The compact collection retains native addresses separately, unlike XNU symbols.
    addresses = sorted(set(kernel.values()) | set(native.values()))
    sites = {site: (target, auth, diversity, addr_div, key)
             for site, _, target, auth, diversity, addr_div, key in kc.chained_sites()}

    def slots(symbols, cls):
        start = symbols[f'__ZTV{len(cls)}{cls}']
        end = addresses[bisect_right(addresses, start)]
        values = [sites.get(va) for va in range(start + 16, end, 8)]
        while values and values[-1] is None:
            values.pop()
        return values

    service = slots(native, 'Sm8750Gunyah')
    # Destructors, getMetaClass, start, newUserClient and (VM only) setPowerState.
    check_slots(slots(kernel, 'IOService'), service, {0, 1, 7, 190, 244} | ({259} if mode == 'vm' else set()))
    client = []
    if mode == 'vm':
        client = slots(native, 'Sm8750GunyahClient')
        check_slots(slots(kernel, 'IOUserClient'), client, {0, 1, 7, 22, 272, 290, 292, 298})
    elif any('Sm8750GunyahClient' in name for name in native):
        raise ValueError('user client linked into a diagnostic build')
    # Read only this driver's code. Other SM8750 drivers can legitimately issue HVCs.
    text, = [sec for seg in kc.macho(BUNDLE)['segments'] for sec in seg['sections'] if sec['name'] == '__text']
    data = kc.data[text['fileoff']:text['fileoff'] + text['size']]
    hvc = sum(word & 0xffe0001f == 0xd4000002 for word, in struct.iter_unpack('<I', data))
    info = {'service_slots': len(service), 'client_slots': len(client), 'hvc_instructions': hvc}
    check_layout(mode, info)
    return info
