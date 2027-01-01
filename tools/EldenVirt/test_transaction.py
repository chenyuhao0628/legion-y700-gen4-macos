#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Run the Swift publish/undo code against disposable copies of the backed-up files."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile

if __package__:
    from . import prepare_esp as esp
else:
    import prepare_esp as esp


def verify(root, expected):
    files = {path.relative_to(root).as_posix(): esp.sha(path) for path in root.rglob('*') if path.is_file()}
    if files != expected:
        raise RuntimeError('transaction left changed or unexpected files')


def rehearse(backup, pair, rehearsal):
    plan = rehearsal / 'transition.json'
    data = json.loads(plan.read_text())
    if (esp.backup_info(backup)['sha256'] != data['backup']
            or esp.sha(rehearsal / 'esp.fat') != data['rehearsal']
            or esp.check_pair(pair)['profile'] != data['profile']):
        raise ValueError('wrong backup, pair or rehearsal')
    with tempfile.TemporaryDirectory(prefix='elden-pair-test-') as tmp:
        root = Path(tmp)
        binary = root / 'elden-pair-test'
        subprocess.run(['bash', esp.stage.HERE / 'build-pair-ota.sh', binary, 'test'], check=True)
        volume = root / 'files'
        for member in esp.PAYLOADS + esp.PRESERVE:
            dest = volume / member
            dest.parent.mkdir(parents=True, exist_ok=True)
            esp.read_member(backup / 'esp.fat', member, root).rename(dest)
        verify(volume, data['before'])
        def standalone(allowed):
            result = subprocess.run([binary, 'standalone', pair, plan, esp.sha(plan), volume],
                                    capture_output=True, text=True)
            if allowed != (result.returncode == 0) or (not allowed and 'Installed Gunyah' not in result.stderr):
                raise RuntimeError('standalone OTA guard failed: ' + result.stderr)

        standalone(data['profile'] == 'gunyah_probe')
        for action, count, state in [('simulate', 6, 'before'), ('undo', 4, 'after')]:
            for failure in (*range(1, count + 1), 0):
                proc = subprocess.run([binary, action, pair, plan, esp.sha(plan), volume, str(failure)],
                                      stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
                if failure:
                    if not proc.returncode or f'simulated interruption after file {failure}' not in proc.stdout:
                        raise RuntimeError(proc.stdout)
                    verify(volume, data[state])
                    print(f'PASS {action} interruption {failure}/{count} rolled back', flush=True)
                elif proc.returncode:
                    raise RuntimeError(proc.stdout)
            expected = data['after'].copy()
            if action == 'undo':
                for main, mirror, prior in [(esp.BOOT, esp.ALT_BOOT, esp.PREV_BOOT),
                                            (esp.EFI, esp.ALT_EFI, esp.PREV_EFI)]:
                    expected[main] = expected[mirror] = expected[prior]
            verify(volume, expected)
            standalone(action == 'undo' and data['profile'] == 'gunyah_probe')
            print(f'PASS {action} complete readback', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('backup', 'pair', 'rehearsal'):
        parser.add_argument('--' + name, type=Path, required=True)
    args = parser.parse_args()
    rehearse(args.backup.resolve(), args.pair.resolve(), args.rehearsal.resolve())
