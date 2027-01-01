#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Read-only TB322FC virtualization checks over USB DBG3. No guest creation."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import sys
import time

if __package__:
    from .tablet_selfcheck import DEFAULT_DBG3_DEV, usb_shell_exec
else:
    from tablet_selfcheck import DEFAULT_DBG3_DEV, usb_shell_exec

# Tag only the answer, never log the terminal echo, capability IDs or raw registry.
CHECKS = {
    'elden': ("""ioreg -p IODeviceTree -rn product -d1 | grep -q '"product-name" = <"Lenovo Legion Y700 Gen 4">' && echo yes""", 'yes'),
    'build': ('sw_vers -buildVersion', r'[0-9]+[A-Z][0-9]+[a-z]?'),
    'kernel_id': ('sysctl -n kern.version | shasum -a256 | cut -c1-8', '[0-9a-f]{8}'),
    'hv_support': ('sysctl -n kern.hv_support 2>&1', r"[01]|sysctl: unknown oid 'kern.hv_support'"),
    'hv_vmm_present': ('sysctl -n kern.hv_vmm_present', '[01]'),
    'vz_supported': ("""osascript -l JavaScript -e 'ObjC.import("Foundation");$.NSBundle.bundleWithPath("/System/Library/Frameworks/Virtualization.framework").load;$.NSClassFromString("VZVirtualMachine").isSupported'""", 'true|false'),
    'loader': ("""ioreg -p IODeviceTree -rn chosen -d1 -w0 | grep '"elden-gunyah-abi"' | grep -Eo 'elden-gh-abi-v1-[0-9a-f]{24}'""", 'elden-gh-abi-v1-[0-9a-f]{24}'),
    'mode': ("""ioreg -rc Sm8750Gunyah -d1 | awk -F'"' '/"EldenGunyahMode"/{print $4}'""", 'elden-gunyah-(probe|rm|vm)'),
    'rm_handoff': ("""ioreg -p IODeviceTree -rn chosen -d1 -w0 | awk '/"dram-size"/{d++} /"gunyah-resource-manager"/{n++} END{if(d)print n+0}'""", '[01]'),
    # Count the bytes on the device, without sending capability IDs to the host.
    'handoff_bytes': ("""ioreg -p IODeviceTree -rn chosen -d1 -w0 | awk -F'[<>]' '/"gunyah-resource-manager"/{if($2~/^[0-9a-fA-F]+$/)print length($2)/2}'""", '[0-9]+'),
    'driver_abi': ("""ioreg -rc Sm8750Gunyah -d1 | awk -F'"' '/"EldenGunyahABI"/{print $4}'""", 'elden-gh-abi-v1-[0-9a-f]{24}'),
    'driver': ("""ioreg -rc Sm8750Gunyah -d1 | awk -F'"' '/"EldenGunyahState"/{print $4}'""",
               'loader-mismatch|no-handoff|invalid-queues|unexpected-irq|handoff-ready|api-mismatch|rm-unavailable|power-unavailable|rm-ready|no-shared-memory|vm-enabled'),
    'service': ("ioreg -rc Sm8750Gunyah -d1 | grep -c '<class Sm8750Gunyah'", '[01]'),
    'vmm_installed': ('if test -x /Library/EldenDocker/bin/erhai-virt || test -x /usr/local/bin/erhai-virt; '
                      'then echo yes; else echo no; fi', 'yes|no'),
    'io_user_ethernet': ("kmutil showloaded 2>/dev/null | awk '/Sm8750Dpu/{d++} /com.apple.iokit.IOUserEthernet/{n++} END{if(d)print n+0}'", '[01]'),
    'battery': ("""pmset -g batt | grep -Eo '[0-9]+%' | head -1""", r'[0-9]{1,3}%'),
    'esp_lba': ("""ioreg -rc EldenEspDisk -d1 | awk '/"EldenEspFirstLba" = /{print $NF}'""", r'[0-9]+'),
    'esp_blocks': ("""ioreg -rc EldenEspDisk -d1 | awk '/"EldenEspBlocks" = /{print $NF}'""", r'[0-9]+'),
    'esp_lease': ('sysctl -n machdep.elden_esp_rw_lease', r'[0-9]+'),
    'boot_guard': ("""sysctl -n machdep.erhai_boot_guard | cut -d';' -f1""", 'armed|healthy'),
    'last_reset': (r"""sysctl -n machdep.sm8750_last_reset | sed -nE 's/.*bits 4\.\.7 were (0x[0-9a-f]+).*/\1/p'""", '0x[0-9a-f]{2}'),
    'active_cpus': ('sysctl -n hw.activecpu', '[0-9]+'),
    'window_server': ('pgrep -x WindowServer | wc -l', '[0-9]+'),
}
PULSE = {
    'session': ('sysctl -n kern.boottime | shasum -a256 | cut -c1-12', '[0-9a-f]{12}'),
    'pings': ("""sysctl -n machdep.erhai_boot_guard | grep -Eo '[0-9]+ pings' | cut -d' ' -f1""", '[0-9]+'),
    'cores': (r"""sysctl -n machdep.sm8750_cpuidle | awk '/^cpu[0-7] state/{s=0;for(i=1;i<NF;i++)if($i=="entries")s+=$(i+1);printf "%s=%d ",$1,s} END{print ""}'""", r'cpu[0-7]=\d+(?: cpu[0-7]=\d+){7}'),
}
READY = {'probe': 'handoff-ready', 'rm': 'rm-ready', 'vm': 'vm-enabled'}


def read_value(command, pattern, timeout=8):
    if len(command.encode()) > 198:
        raise ValueError('DBG3 command too long')
    raw = usb_shell_exec(DEFAULT_DBG3_DEV, command, timeout=timeout)
    lines = raw.replace('\r', '').splitlines()
    if not any(re.fullmatch(r'SC_\d+_END', line) for line in lines):
        raise RuntimeError('incomplete DBG3 response')
    return next((line.strip() for line in lines if re.fullmatch(pattern, line.strip())), None)


def probe():
    report = {}
    for name, (command, pattern) in CHECKS.items():
        value = read_value(command, pattern)
        if name == 'elden' and value != 'yes':
            raise RuntimeError('could not confirm Lenovo Legion Y700 Gen 4')
        if name == 'hv_support' and value and 'unknown oid' in value:
            value = 'missing'
        report[name] = value
    return report


def confirm_backup(report, directory):
    """Hash exactly the read-only EldenEspDisk device. No mounting or lease changes."""
    info = json.loads((directory / 'verified.json').read_text())
    image = directory / 'esp.fat'
    if (report.get('elden') != 'yes' or report.get('esp_lease') != '0'
            or info.get('source') != 'EldenEspDisk' or info.get('readback') is not True
            or type(info.get('lba')) is not int or info['lba'] < 6_000_000
            or report.get('esp_lba') != str(info['lba']) or report.get('esp_blocks') != '262144'
            or info.get('sectors') != 262144 or info.get('size') != 1073741824
            or not image.is_file() or image.is_symlink() or image.stat().st_size != info['size']):
        raise RuntimeError('ESP is writable or partition geometry differs from the verified backup')
    with image.open('rb') as stream:
        if hashlib.file_digest(stream, 'sha256').hexdigest() != info.get('sha256'):
            raise RuntimeError('local ESP backup checksum mismatch')
    device = read_value("""ioreg -rc EldenEspDisk -l | awk -F'"' '/"BSD Name" = /{d=$4;n++} END{if(n==1)print d}'""",
                        r'disk[0-9]+')
    if not device or not re.fullmatch(r'disk[0-9]+', device):
        raise RuntimeError('expected one EldenEspDisk media node')
    digest = read_value(f'shasum -a 256 /dev/r{device} | cut -c1-64', '[0-9a-f]{64}', timeout=120)
    if digest != info['sha256'] or read_value(*CHECKS['esp_lease']) != '0':
        raise RuntimeError('live ESP no longer matches the backup')
    report['backup_match'] = True


def check_mode(report, mode, abi):
    if (report.get('loader') != abi or report.get('driver_abi') != abi
            or report.get('mode') != 'elden-gunyah-' + mode
            or report.get('driver') != READY[mode] or report.get('service') != '1'
            or report.get('rm_handoff') != '1' or report.get('handoff_bytes') != '40'
            or report.get('esp_lease') != '0' or report.get('build') != '26C62'):
        raise RuntimeError('unexpected loader, handoff, driver or ESP lease. Do not progress to the next mode.')


def pulse():
    sample = {name: read_value(*check) for name, check in PULSE.items()}
    if None in sample.values():
        raise RuntimeError('incomplete boot guard or CPU counters')
    counters = dict(pair.split('=') for pair in sample['cores'].split())
    if len(counters) != 8:
        raise RuntimeError('missing per-CPU activity')
    return dict(session=sample['session'], pings=int(sample['pings']),
                cores=tuple(int(counters['cpu' + str(i)]) for i in range(8)))


def check_health(report, before, after):
    """Verify current boot stability before a guest. last_reset describes a previous boot."""
    if (report.get('boot_guard') != 'healthy' or report.get('active_cpus') != '8'
            or report.get('window_server') != '1' or before['session'] != after['session']
            or after['pings'] <= before['pings'] or len(after['cores']) != 8 or len(before['cores']) != 8
            or not all(b > a for a, b in zip(before['cores'], after['cores']))):
        raise RuntimeError('unstable boot, inactive CPU or boot guard not healthy. Do not launch a guest.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--esp-backup', type=Path, help='compare the raw read-only ESP to this local backup directory')
    parser.add_argument('--expect-mode', choices=READY, help='require a successful diagnostic state and matching loader')
    parser.add_argument('--require-healthy', action='store_true',
                        help='verify boot guard and all 8 CPUs made progress on the same boot before starting a guest')
    args = parser.parse_args()
    try:
        report = probe()
        if args.require_healthy:
            before = pulse()
            sampled_at = time.monotonic()
        if args.esp_backup:
            confirm_backup(report, args.esp_backup)
        if args.require_healthy:
            # The kernel sends a watchdog ping every 10 s. A full ESP digest often spans this interval.
            time.sleep(max(0, 12 - (time.monotonic() - sampled_at)))
            check_health(report, before, pulse())
            report['guard_and_cpus_progressing'] = True
        print(json.dumps(report, indent=2))
        if args.expect_mode:
            sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
            from tools.EldenVirt.stage import handoff_id
            check_mode(report, args.expect_mode, handoff_id())
    except (OSError, RuntimeError, ValueError) as exc:
        sys.exit(str(exc))
