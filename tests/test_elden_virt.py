# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Offline regressions for the native, opt-in TB322FC Gunyah port."""
import base64
import hashlib
import json
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import tomllib
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from scripts import check_virt_live as live, verify_release
from tools.EldenVirt import build_pair, check_recovery, prepare_esp as esp, stage
from scripts import elden_gunyah_kc as verify_kc
from tools.EldenVirt.guest import build_client, check_mmio, disk, kernel


class EldenVirtTests(unittest.TestCase):
    def test_profile_separation(self):
        original = tomllib.loads((ROOT / 'config/elden_config.toml').read_text())
        base = original['profiles'][original['gunyah_experiment']['base_profile']]
        bundle = original['gunyah_experiment']['bundle_id'].encode()
        for mode in stage.MODES:
            name = 'gunyah_' + mode
            config = tomllib.loads(stage.experimental_config(mode))
            prof = config['profiles'].pop(name)
            self.assertEqual(config, original)
            self.assertEqual(prof['modules'], base['modules'] + ['Sm8750Gunyah'])
            self.assertEqual(prof['extra_boot_args'], base['extra_boot_args'])
            self.assertEqual(prof['required_bundle_ids'], base['required_bundle_ids'] + [bundle.decode()])
            gate = verify_release.check_gunyah_profile
            self.assertTrue(gate(name, prof, bundle))
            for other in stage.MODES:
                mark = b'elden-gunyah-' + other.encode()
                data = (bundle + b'\0' + mark + b'\0elden-gunyah-abi\0gunyah-resource-manager\0'
                        + prof['gunyah_abi'].encode() + b'\0')
                self.assertEqual(bool(gate(name, prof, data)), mode != other)
                self.assertTrue(gate(name, prof, mark))
                self.assertTrue(gate('stable', base, data))
                self.assertTrue(gate(name, prof, data.replace(mark + b'\0', mark + b'-debug\0')))
                if other != mode:
                    self.assertTrue(gate(name, prof, data + b'\0elden-gunyah-' + mode.encode()))

    def test_only_expected_board_delta(self):
        original = (ROOT / 'boards/elden/modules.toml').read_text()
        board = tomllib.loads(original)
        mutated = stage.add_driver(original)
        board['modules'].append('Sm8750Gunyah')
        self.assertEqual(tomllib.loads(mutated), board)
        for bad in [mutated, original.replace('/vendor/elden', '/vendor/erhai'),
                    original.replace('Sm8750Thermal', 'ErhaiPump')]:
            with self.assertRaises(ValueError):
                stage.add_driver(bad)

    def test_paired_abi(self):
        profile = tomllib.loads(stage.experimental_config('probe'))['profiles']['gunyah_probe']
        abi = profile['gunyah_abi'].encode()
        data = b'elden-gunyah-abi\0gunyah-resource-manager\0' + abi + b'\0'
        for name in ('BOOT.BIN', 'UniXNU.efi'):
            check = verify_release.check_gunyah_abi
            self.assertEqual(check(profile, data, name), [])
            self.assertTrue(check({}, data, name))
            for mismatch in [data[:-1], data + b'elden-gh-abi-unknown\0', data[1:],
                             data.replace(abi, b'elden-gh-abi-v1-' + b'0' * 24)]:
                self.assertTrue(check(profile, mismatch, name))
        # A handoff marker in an arbitrary PE file cannot identify an ARM64 EFI application.
        with tempfile.TemporaryDirectory() as tmp:
            efi = Path(tmp) / 'UniXNU.efi'
            blob = bytearray(200) + data
            blob[:2] = b'MZ'
            struct.pack_into('<I', blob, 60, 64)
            blob[64:70] = b'PE\0\0\x64\xaa'
            struct.pack_into('<HxxH', blob, 84, 70, 0x20b)
            struct.pack_into('<H', blob, 156, 10)
            for offset in (None, 60, 64, 69, 84, 88, 156):
                fake = blob[:]
                if offset:
                    fake[offset] = 0
                efi.write_bytes(fake)
                errors, _ = verify_release.check_unixnu_efi(efi, profile)
                self.assertEqual(any('ARM64 PE32+' in e for e in errors), offset is not None)

    def test_only_replace_stock_collection(self):
        boot = struct.pack('<4I', 3, 2, 1, 2) + bytes(1024) + b'oldADTrd'
        new = build_pair.replace_collection(boot, b'old', b'new')
        self.assertEqual(new, boot[:1040] + b'newADTrd')
        for image, before, after in ((boot[:10], b'old', b'new'), (boot[:-1], b'old', b'new'),
                                     (boot, b'new', b'new'), (boot, b'old', b'long')):
            with self.assertRaises(ValueError):
                build_pair.replace_collection(image, before, after)
        with tempfile.TemporaryDirectory() as tmp:
            source, target = Path(tmp) / 'source', Path(tmp) / 'target'
            source.write_bytes(boot)
            target.write_bytes(new)
            esp.compare_boot(source, target)
            for offset in (0, 16, 1039, 1043, 1045, 1047):
                changed = bytearray(new)
                changed[offset] ^= 1
                target.write_bytes(changed)
                with self.assertRaises(ValueError):
                    esp.compare_boot(source, target)

    def test_four_fat_payloads_are_independent(self):
        # BPB + FAT, then one cluster per directory and file at sector = cluster.
        raw = bytearray(11 * 512)
        struct.pack_into('<HBHB', raw, 11, 512, 1, 1, 1)
        struct.pack_into('<I', raw, 36, 1)
        struct.pack_into('<I', raw, 44, 2)
        raw[510:512] = b'\x55\xaa'
        for number in range(2, 11):
            struct.pack_into('<I', raw, 512 + 4 * number, 0x0fffffff)

        def entry(parent, slot, name, cluster, data=b''):
            start = parent * 512 + 32 * slot
            struct.pack_into('<11sB14xHI', raw, start, name.ljust(11), 32 if data else 16, cluster, len(data))
            raw[cluster * 512:cluster * 512 + len(data)] = data

        entry(2, 0, b'EFI', 3)
        entry(3, 0, b'DARWIN', 4)
        entry(3, 1, b'BOOT', 5)
        entry(3, 2, b'UNIXNU', 6)
        entry(4, 0, b'BOOT    BIN', 7, b'kernel')
        entry(5, 0, b'BOOTAA64EFI', 8, b'loader')
        entry(6, 0, b'BOOT    BIN', 9, b'kernel')
        entry(6, 1, b'UNIXNU  EFI', 10, b'loader')
        with tempfile.TemporaryDirectory() as tmp:
            image, file = Path(tmp) / 'volume', Path(tmp) / 'expected'
            for index, member in enumerate((esp.BOOT, esp.EFI, esp.ALT_BOOT, esp.ALT_EFI), 7):
                data = b'kernel' if index % 2 else b'loader'
                file.write_bytes(data)
                digest = hashlib.sha256(data).hexdigest()
                for broken in (False, True):
                    changed = raw[:]
                    if broken:
                        changed[index * 512] ^= 1
                    image.write_bytes(changed)
                    errors, _ = verify_release.check_esp_fat_boot_bin(image, file, digest, member)
                    self.assertEqual(bool(errors), broken, (member, errors))
            for offset in (3 * 512 + 2 * 32 + 11, 6 * 512 + 32 + 11, None):
                damaged = raw[:]
                if offset:
                    damaged[offset] ^= 16
                else:
                    damaged[6 * 512 + 64:6 * 512 + 96] = raw[6 * 512 + 32:6 * 512 + 64]
                image.write_bytes(damaged)
                errors, _ = verify_release.check_esp_fat_boot_bin(image, file, digest, esp.ALT_EFI)
                self.assertIn('Ambiguous or wrong FAT32', errors[0])

    def test_vmm_is_native_and_paired(self):
        abi = stage.handoff_id()
        data = (struct.pack('<8I', 0xfeedfacf, 0x0100000c, 0, 2, 0, 0, 0, 0)
                + abi.encode() + b'\0elden-gunyah-vm\0vm-enabled\0ELDEN_SSH_SOCKET=\0ELDEN_VM_STOPPED ')
        verify_kc.check_vmm(data, abi)
        for bad in (data[:16], data[4:], data + b'elden-gh-abi-older',
                    data.replace(b'vm-enabled', b'rm-ready'), data.replace(abi.encode(), b'outdated')):
            with self.assertRaises(ValueError):
                verify_kc.check_vmm(bad, abi)

    def test_no_skipped_virt_stage(self):
        def pair(mode):
            return dict(profile='gunyah_' + mode, abi='same', base_boot_sha256='same', stock_kc_sha256='same')
        for current in stage.MODES:
            for prior in [None, *stage.MODES]:
                previous = pair(prior) if prior else None
                if (prior, current) in ((None, 'probe'), ('probe', 'rm'), ('rm', 'vm')):
                    esp.transition(pair(current), previous)
                else:
                    with self.assertRaises(ValueError):
                        esp.transition(pair(current), previous)
        for name in ('abi', 'base_boot_sha256', 'stock_kc_sha256'):
            with self.assertRaises(ValueError):
                esp.transition(pair('vm'), dict(pair('rm'), **{name: 'different'}))

    def test_linked_iokit_slot_chain_and_hvc(self):
        base = [(1, True, 11, True, 0), (2, True, 12, True, 0)]
        derived = [base[0], (3, True, 12, True, 0)]
        verify_kc.check_slots(base, derived, {1})
        for bad in (base, derived[:1], [base[0], None], [base[0], (3, True, 13, True, 0)]):
            with self.assertRaises(ValueError):
                verify_kc.check_slots(base, bad, {1})
        for mode, slots, calls in [('probe', 0, 0), ('rm', 0, 3), ('vm', 306, 5)]:
            info = dict(service_slots=272, client_slots=slots, hvc_instructions=calls)
            verify_kc.check_layout(mode, info)
            for key in info:
                with self.assertRaises(ValueError):
                    verify_kc.check_layout(mode, dict(info, **{key: info[key] + 1}))

    def test_require_running_predecessor(self):
        abi = stage.handoff_id()
        for mode, state in live.READY.items():
            report = dict(loader=abi, driver_abi=abi, mode='elden-gunyah-' + mode, driver=state,
                          service='1', rm_handoff='1', handoff_bytes='40', build='26C62', esp_lease='0')
            live.check_mode(report, mode, abi)
            for key in report:
                with self.assertRaises(RuntimeError):
                    live.check_mode(dict(report, **{key: None}), mode, abi)
            for key, wrong in [('driver_abi', abi + '0'), ('handoff_bytes', '39'),
                               ('handoff_bytes', '41'), ('esp_lease', '1')]:
                with self.assertRaises(RuntimeError, msg=key):
                    live.check_mode(dict(report, **{key: wrong}), mode, abi)

    def test_no_raw_read_on_writable_or_wrong_esp(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(live, 'read_value') as read:
            info = dict(source='EldenEspDisk', readback=True, lba=9000000, sectors=262144,
                        size=1073741824, sha256='a' * 64)
            (Path(tmp) / 'verified.json').write_text(json.dumps(info))
            report = dict(elden='yes', esp_lease='0', esp_lba=str(info['lba']), esp_blocks='262144')
            for name, value in [('esp_lease', '1'), ('esp_lba', '9000001'), ('esp_blocks', '262145'),
                                ('elden', None), ('esp_lease', '0')]:
                with self.assertRaisesRegex(RuntimeError, 'geometry'):
                    live.confirm_backup(dict(report, **{name: value}), Path(tmp))
            read.assert_not_called()
            with self.assertRaisesRegex(ValueError, 'geometry'):
                esp.backup_info(Path(tmp))

    def test_vm_health_after_guard_reset(self):
        # A service can publish vm-enabled before the boot guard resets a stuck CPU.
        report = dict(boot_guard='healthy', active_cpus='8', window_server='1', last_reset='0x50')
        before = dict(session='a' * 12, pings=30, cores=tuple(range(8)))
        after = dict(session='a' * 12, pings=31, cores=tuple(range(1, 9)))
        live.check_health(report, before, after)
        for k, v in [('boot_guard', 'armed'), ('active_cpus', '7'), ('window_server', '0')]:
            with self.assertRaises(RuntimeError):
                live.check_health(dict(report, **{k: v}), before, after)
        for bad in (dict(session='b' * 12), dict(pings=30), dict(cores=tuple(range(7))),
                    dict(cores=(1, 2, 3, 3, 5, 6, 7, 8))):
            with self.assertRaises(RuntimeError):
                live.check_health(report, before, dict(after, **bad))

    def test_recovery_rehearsal_is_always_dry(self):
        info = dict(lba=9000000, sectors=262144, size=1073741824, filename='ignored', label='ignored')
        root = ET.fromstring(check_recovery.description(info))
        self.assertEqual(len(root), 1)
        self.assertEqual(root[0].tag, 'program')
        self.assertEqual(root[0].attrib, dict(label='macos_esp', filename='esp.fat', file_sector_offset='0',
                         SECTOR_SIZE_IN_BYTES='4096', start_sector='9000000', physical_partition_number='0',
                         num_partition_sectors='262144'))
        for change in [dict(lba=5), dict(lba='9000000'), dict(lba=2**32), dict(sectors=2048), dict(size=1)]:
            with self.assertRaisesRegex(ValueError, 'bounds'):
                check_recovery.description(dict(info, **change))
        with patch.object(check_recovery.subprocess, 'run') as launch:
            check_recovery.dry_run(Path('temporary'), Path('loader'))
            launch.assert_called_once()
            self.assertEqual(launch.call_args.args[0], ['qdl', '-n', '-s', 'ufs', Path('loader'), 'backup.xml'])

    def test_integrity_before_extraction_and_no_overwrite(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            source = work / 'bad.tar.gz'
            source.write_bytes(b'wrong')
            with self.assertRaises(FileExistsError):
                stage.stage(source, work, 'probe')
            with self.assertRaisesRegex(ValueError, 'SHA-256'):
                stage.stage(source, work / 'new', 'probe')
            self.assertEqual(list(work.iterdir()), [source])

    def test_dbg3_read_only_and_redacted(self):
        for path in ('/Library/EldenDocker/bin/erhai-virt', '/usr/local/bin/erhai-virt'):
            self.assertIn('test -x ' + path, live.CHECKS['vmm_installed'][0])
        for command, _ in (*live.CHECKS.values(), *live.PULSE.values()):
            self.assertLessEqual(len(command.encode()), 198)
            self.assertLessEqual(len(command.encode()) + len("; printf 'SC_%s_END\\n' 12345\r"), 224)
            self.assertNotRegex(command, r'\b(reboot|sudo|sync|mount|launchctl|nvram|hv_vm_create)\b')
        with patch.object(live, 'usb_shell_exec', return_value='echo false\r\nfalse\r\nSC_42_END\r\n'):
            self.assertEqual(live.read_value(*live.CHECKS['vz_supported']), 'false')
            self.assertIsNone(live.read_value(*live.CHECKS['driver']))
        with patch.object(live, 'usb_shell_exec', return_value='true\n'):
            with self.assertRaisesRegex(RuntimeError, 'incomplete'):
                live.probe()
        with patch.object(live, 'read_value', return_value=None) as reader:
            with self.assertRaisesRegex(RuntimeError, 'confirm'):
                live.probe()
            self.assertEqual(reader.call_count, 1)

    @unittest.skipUnless(shutil.which('sh'), 'POSIX shell required')
    def test_tablet_docker_without_a_guest(self):
        # Exercise the installed script against a dummy tree. Never use a real
        # account, machine directory, privileged command or hypervisor.
        template = (stage.HERE / 'guest/tablet-docker.sh').read_text()
        script = (template.replace('base=/Library/EldenDocker', 'base="$TEST_ROOT"')
                  .replace('/usr/bin/id -u', 'echo "$TEST_UID"')
                  .replace('/usr/bin/sudo', '/bin/echo fake-sudo'))
        self.assertIn('base="$TEST_ROOT"', script)
        self.assertNotIn('/usr/bin/sudo', script)
        # First execution of two temporary scripts can consume the entire
        # timeout on macOS. Keep the guard queries local to this test shell.
        script = """pgrep() { return 1; }
sysctl() {
    case "$2" in
        machdep.erhai_boot_guard) echo "$GUARD; pings" ;;
        hw.activecpu) echo "$CPUS" ;;
        machdep.elden_esp_rw_lease) echo "$LEASE" ;;
        *) return 1 ;;
    esac
}
""" + script
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'account').write_text('501\n')
            (root / 'machine').mkdir()
            (root / 'bin').mkdir()
            executable = root / 'bin/spawn-guest'
            executable.write_text('#!/bin/sh\ntouch ../unexpected-start; exit 1\n')
            executable.chmod(0o700)
            cli = root / 'bin/docker'
            cli.write_text('#!/bin/sh\necho "docker-cli $*"\n')
            cli.chmod(0o755)

            def launch(*args, uid='501', **values):
                env = dict(TEST_ROOT=tmp, TEST_UID=uid, GUARD='healthy', CPUS='8', LEASE='0')
                return subprocess.run(['sh', '-s', '--', *args], cwd=root, input=script, timeout=5,
                                      text=True, capture_output=True, env={**env, **values})

            self.assertEqual(launch().stdout.strip(), 'Docker VM is stopped.')
            self.assertEqual(launch('--version').stdout.strip(), 'docker-cli --version')
            self.assertIn('vm-reserve', launch('--help').stdout)
            self.assertIn('--memory', launch('-h').stdout)
            self.assertIn('Start Docker', launch('ps').stderr)
            self.assertIn('different local account', launch('vm-status', uid='502').stderr)
            self.assertIn('fake-sudo -- ' + tmp + '/docker vm-start', launch('vm-start').stdout)
            self.assertIn('/docker vm-start --memory 2048', launch('vm-start', '--memory', '2048').stdout)
            vmm = root / 'bin/erhai-virt'
            vmm.write_text('#!/bin/sh\n[ "$#" -eq 2 ] && echo "reserve-test $*"\n')
            vmm.chmod(0o700)
            for args in [(), ('on', 'again'), ('1024',), ('--help',)]:
                result = launch('vm-reserve', *args)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('vm-reserve', result.stderr)
                self.assertNotIn('fake-sudo', result.stdout)
            for action in ['on', 'off', 'status']:
                self.assertIn('/docker vm-reserve ' + action, launch('vm-reserve', action).stdout)
                self.assertEqual(launch('vm-reserve', action, uid='0').stdout, f'reserve-test --reserve {action}\n')
            self.assertIn('different local account', launch('vm-reserve', 'on', uid='502').stderr)
            self.assertIn('active CPUs', launch('vm-reserve', 'on', uid='0', LEASE='1').stderr)
            self.assertFalse((root / 'unexpected-start').exists())
            for args in [('--memory',), ('--memory', '512'), ('--memory', '1024', 'more'),
                         ('--memory', '001024'), ('--memory', '2048;exit'), ('2048',), ('--memory', '')]:
                with self.subTest(args=args):
                    for actor in ('0', '501'):
                        result = launch('vm-start', *args, uid=actor)
                        self.assertNotEqual(result.returncode, 0)
                        self.assertNotIn('fake-sudo', result.stdout)
                        self.assertIn('--memory', result.stderr)
                        self.assertFalse((root / 'unexpected-start').exists())
            for values in (dict(GUARD='armed'), dict(CPUS='7'), dict(LEASE='1')):
                result = launch('vm-start', uid='0', **values)
                self.assertNotEqual(result.returncode, 0)
                self.assertRegex(result.stderr, 'boot guard|active CPUs')
                self.assertFalse((root / 'machine/.starting').exists())
                self.assertFalse((root / '.starting').exists())
                self.assertFalse((root / 'unexpected-start').exists())
            (root / 'endpoint').write_text('/tmp/unrelated.sock\n')
            self.assertIn('Unexpected guest socket', launch('vm-status').stderr)
            (root / 'account').write_text('bad\n')
            self.assertIn('Cannot identify', launch('vm-start', uid='0').stderr)

            # A factory image ships input files, never a preassigned account.
            (root / 'account').unlink()
            (root / 'endpoint').unlink()
            init = root / 'bin/elden-init'
            init.write_text('#!/bin/sh\necho "unexpected setup" >&2\nexit 1\n')
            init.chmod(0o755)
            self.assertIn('stopped', launch('vm-status').stdout)
            self.assertIn('docker-cli --version', launch('-v').stdout)
            self.assertIn('1024', launch('--help').stdout)
            self.assertIn('Start Docker', launch('ps').stderr)
            self.assertIn('fake-sudo -- ' + tmp + '/docker vm-start', launch('vm-start').stdout)
            self.assertIn('/docker vm-start --memory 2048', launch('vm-start', '--memory', '2048').stdout)
            self.assertIn('boot guard', launch('vm-start', uid='0', GUARD='armed', SUDO_UID='501').stderr)
            self.assertIn('administrator', launch('vm-start', uid='0', SUDO_UID='0').stderr)
            self.assertIn('reserve-test --reserve on', launch('vm-reserve', 'on', uid='0', SUDO_UID='501').stdout)
            self.assertNotIn('unexpected setup', launch('vm-reserve', 'off', uid='0', SUDO_UID='501').stderr)
            self.assertFalse((root / 'instance').exists())
            (root / 'instance').mkdir()
            (root / 'instance/account').write_text('502\n')
            self.assertIn('different local account', launch('vm-status').stderr)
            self.assertIn('stopped', launch('vm-status', uid='502').stdout)

    @unittest.skipUnless(os.name == 'posix' and shutil.which('cc'), 'POSIX and C compiler required')
    def test_spawn_guest_only_passes_validated_memory_to_vmm(self):
        # Only substitute the privileged environment and executable paths in a disposable copy.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            machine = root / 'machine'
            machine.mkdir()
            stub = root / 'caffeinate'
            stub.write_text('#!/bin/sh\nprintf "%s\\n" "$SUDO_UID" "$TEST_SECRET" "$@" >result.new\n'
                            'mv result.new result\n')
            stub.chmod(0o700)
            binary = root / 'spawn-guest'
            source = (stage.HERE / 'guest/spawn-guest.c').read_text()
            source = source.replace('getuid() || geteuid()', '0').replace('/Library/EldenDocker', str(root))
            source = source.replace('/usr/bin/caffeinate', str(stub))
            self.assertNotIn('/Library/', source)
            self.assertNotIn('/usr/bin/caffeinate', source)
            subprocess.run(['cc', '-Wall', '-Wextra', '-Werror', '-x', 'c', '-', '-o', binary],
                           text=True, input=source, check=True)
            def run(*args):
                return subprocess.run([binary, *args], env={'TEST_SECRET': 'must-stay-private'},
                                      capture_output=True, text=True, timeout=10)
            for args in [('501',), ('0', '1024'), ('501', '512'), ('501', '01024'),
                         ('501', '1024', 'extra'), ('501', '2048 -n')]:
                self.assertEqual(run(*args).returncode, 2)
                self.assertFalse((machine / 'console.log').exists())
            for mib in ('1024', '2048'):
                self.assertEqual(run('501', mib).returncode, 0)
                result = machine / 'result'
                deadline = time.monotonic() + 10
                while not result.exists() and time.monotonic() < deadline:
                    time.sleep(0.02)
                self.assertEqual(result.read_text().splitlines(), [
                    '501', '', '-i', str(root / 'bin/erhai-virt'), '-s', '-c', '4', '-m', mib, 'Image', 'docker.img'])
                self.assertEqual((machine / 'console.log').stat().st_mode & 0o777, 0o600)
                result.unlink()

    @unittest.skipUnless(shutil.which('sh'), 'POSIX shell required')
    def test_docker_start_sizes_and_failure_advice(self):
        source = (stage.HERE / 'guest/tablet-docker.sh').read_text()
        stub = """pgrep() { return 1; }
kill() { return 1; }
sysctl() {
    case "$2" in
        machdep.erhai_boot_guard) echo 'healthy; pings' ;;
        hw.activecpu) echo 8 ;;
        machdep.elden_esp_rw_lease) echo 0 ;;
        *) return 1 ;;
    esac
}
"""
        script = stub + source.replace('base=/Library/EldenDocker', 'base="$TEST_ROOT"').replace('/usr/bin/id -u', 'echo 0')
        self.assertNotIn('base=/Library', script)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'account').write_text('501\n')
            (root / 'machine').mkdir()
            (root / 'bin').mkdir()
            helper = root / 'bin/spawn-guest'
            helper.write_text('#!/bin/sh\necho "$*" >>../requests\ncat ../message >console.log\necho 99999999\n')
            helper.chmod(0o700)
            for args, message, hint in [
                ([], "erhai-virt: guest memory: (iokit/common) can't allocate memory", 'contiguous'),
                (['--memory', '1024'], 'ELDEN_GUEST_MEMORY_UNAVAILABLE', 'contiguous'),
                (['--memory', '2048'], 'ELDEN_GUEST_MEMORY_UNAVAILABLE', '--memory 1024'),
                (['--memory', '2048'], 'ELDEN_GUEST_RESERVATION_BUSY', 'vm-reserve off'),
                ([], 'erhai-virt: start: I/O error', None),
            ]:
                (root / 'message').write_text(message + '\nprivate guest contents\n')
                result = subprocess.run(['sh', '-s', '--', 'vm-start', *args], input=script, cwd=root,
                                        timeout=5, text=True, capture_output=True, env=dict(TEST_ROOT=tmp))
                self.assertNotEqual(result.returncode, 0)
                if hint:
                    self.assertIn(hint, result.stderr)
                else:
                    self.assertNotIn('contiguous', result.stderr)
                self.assertNotIn('private guest contents', result.stderr)
                self.assertIn('sudo', result.stderr)
                self.assertFalse((root / '.starting').exists())
                self.assertFalse((root / 'endpoint').exists())
            self.assertEqual((root / 'requests').read_text().splitlines(),
                             ['501 1024', '501 1024', '501 2048', '501 2048', '501 1024'])

    @unittest.skipUnless(shutil.which('go') and shutil.which('ssh-keygen'), 'Go and OpenSSH required')
    def test_factory_first_start(self):
        env = dict(os.environ, GO111MODULE='off', GOWORK='off', GOPROXY='off', GOTOOLCHAIN='local')
        env['GOOS'], env['GOARCH'] = subprocess.check_output(
            ['go', 'env', 'GOHOSTOS', 'GOHOSTARCH'], env=env, text=True).split()
        subprocess.run(['go', 'test', '.'], cwd=stage.HERE / 'guest/provision', env=env, check=True)

    def test_factory_seed_has_placeholders_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'etc').mkdir()
            (root / 'root').mkdir()
            disk.configure_ssh(root, root, None)
            self.assertFalse((root / 'known_hosts').exists())
            for name, kind in [('etc/ssh/ssh_host_ed25519_key', 'host'), ('root/.ssh/authorized_keys', 'client')]:
                item = root / name
                self.assertEqual(item.stat().st_mode & 0o777, 0o600)
                self.assertEqual(item.read_bytes(), f'ELDEN-EMPTY-{kind}-v1'.ljust(1024).encode())

    @unittest.skipUnless(shutil.which('cc') and os.name == 'posix', 'POSIX C compiler required')
    def test_manual_launcher_rejects_invalid_owner(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / 'spawn-guest'
            subprocess.run(['cc', '-std=c11', '-D_DEFAULT_SOURCE', '-D_DARWIN_C_SOURCE',
                            '-Werror', '-Wall', '-Wextra', stage.HERE / 'guest/spawn-guest.c',
                            '-o', binary], check=True)
            for uid in ('', '0', '499', '501x', '65534', '100000'):
                self.assertEqual(subprocess.run([binary, uid, '1024'], capture_output=True, timeout=10).returncode, 2)

    def test_docker_kernel_must_have_builtins(self):
        config = ''.join(f'CONFIG_{flag}=y\n' for flag in kernel.REQUIRED + kernel.MAC_TEST)
        self.assertEqual(kernel.check(config), [])
        for flag in ('DMA_RESTRICTED_POOL', 'VIRTIO_MMIO', 'VIRTIO_BLK', 'VIRTIO_NET',
                     'NET_NS', 'CGROUPS', 'SWAP', 'SECCOMP', 'OVERLAY_FS', 'NFT_FIB_IPV6', 'VIRTIO_VSOCKETS'):
            self.assertEqual(kernel.check(config.replace(f'{flag}=y\n', f'{flag}=m\n')), [flag])

    def test_guest_authentication_inputs(self):
        blob = b'\0\0\0\x0bssh-ed25519\0\0\0\x20' + bytes(range(32))
        key = 'ssh-ed25519 ' + base64.b64encode(blob).decode()
        self.assertEqual(disk.public_key(key + ' ignored-comment\n'), key)
        for bad in ('', key + '\n' + key, 'command=other ' + key, key[:-2], 'ssh-ed25519 YWJj'):
            with self.assertRaises(ValueError):
                disk.public_key(bad)

    def test_cli_pin_before_extraction(self):
        with tempfile.TemporaryDirectory() as tmp:
            blob = Path(tmp) / 'unexpected.tgz'
            blob.write_bytes(b'not a pinned CLI')
            with self.assertRaisesRegex(ValueError, 'SHA-256'):
                build_client.verify(blob)

    @unittest.skipUnless(shutil.which('go') and hasattr(socket, 'AF_UNIX'), 'Go and Unix sockets required')
    def test_native_cli_endpoint_and_identity(self):
        env = dict(os.environ, GO111MODULE='off', GOWORK='off', GOPROXY='off', GOTOOLCHAIN='local', CGO_ENABLED='0')
        # The developer may have a persistent Linux guest cross-compile target.
        host, arch = subprocess.check_output(['go', 'env', 'GOHOSTOS', 'GOHOSTARCH'], env=env, text=True).split()
        subprocess.run(['go', 'test', '.'], cwd=stage.HERE / 'guest/client', check=True,
                       env=dict(env, GOOS=host, GOARCH=arch))

    def test_mmio_guest_failure_markers(self):
        text = ('ELDEN_CONTAINER_OK ELDEN_DOCKER_READY ELDEN_VSOCK_READY SMP: Total of 4 processors activated\n'
                + 'assigned reserved memory node shm@\n' * 3 + 'MAC_MMIO_GUEST_STOPPED mmio=10 irqs=11')
        check_mmio.check_log(text, 'vsock')
        for bad in ('Kernel panic', 'swiotlb buffer is full', 'EXT4-fs error', 'Buffer I/O error'):
            with self.assertRaises(RuntimeError):
                check_mmio.check_log(text + bad, 'vsock')
        for token in ('ELDEN_VSOCK_READY', 'irqs=11', 'ELDEN_CONTAINER_OK', 'assigned reserved'):
            with self.assertRaises(RuntimeError):
                check_mmio.check_log(text.replace(token, ''), 'vsock')

    @unittest.skipUnless(shutil.which('cc') and hasattr(socket, 'AF_UNIX'), 'POSIX C compiler required')
    def test_vsock_stream(self):
        source = stage.HERE / 'native/userland/virt'
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / 'vsock'
            subprocess.run(['cc', '-std=c11', '-D_DEFAULT_SOURCE', '-D_DARWIN_C_SOURCE', '-pthread',
                            '-Werror', '-Wall', '-Wextra', '-I', source, source / 'tests/vsock_host.c',
                            '-o', binary], check=True)
            subprocess.run([binary], timeout=5, check=True)

    @unittest.skipUnless(shutil.which('c++'), 'requires a C++17 compiler')
    def test_native_policy_and_abi(self):
        source = stage.HERE / 'native/drivers/soc/virt'
        with tempfile.TemporaryDirectory() as tmp:
            for case in ('elden_host', 'abi_host', 'machine_host'):
                binary = Path(tmp) / case
                subprocess.run(['c++', '-std=c++17', '-Werror', '-Wall', '-Wextra', '-I', source,
                                source / 'tests' / f'{case}.cpp', '-o', binary], check=True)
                subprocess.run([binary], check=True)
