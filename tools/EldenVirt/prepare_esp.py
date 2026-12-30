#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Rehearse a paired update on a private copy of a verified EldenEspDisk backup."""
import argparse
import json
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile

if __package__:
    from .build_pair import gate, sha, stage, verify_kc
else:
    from build_pair import gate, sha, stage, verify_kc

EFI, ALT_EFI = gate.GUNYAH_EFI_PATHS
BOOT, ALT_BOOT = gate.GUNYAH_BOOT_PATHS
PREV_EFI = 'EFI/BOOT/BOOTAA64.PREV.EFI'
PREV_BOOT = 'EFI/DARWIN/BOOT.PREV.BIN'
PRESERVE = ('EFI/DARWIN/IDENTITY.BIN', 'EFI/UNIXNU/touch.bin', 'EFI/UNIXNU/unixnu.toml',
            'EFI/DARWIN/erhai-sensors.pack')
PAYLOADS = (EFI, ALT_EFI, BOOT, ALT_BOOT, PREV_EFI, PREV_BOOT)


def backup_info(directory):
    info = json.loads((directory / 'verified.json').read_text())
    path = directory / 'esp.fat'
    if (info.get('source') != 'EldenEspDisk' or info.get('readback') is not True
            or type(info.get('lba')) is not int or info['lba'] < 6_000_000
            or info.get('sectors') != 262144 or info.get('size') != info['sectors'] * 4096
            or not path.is_file() or path.is_symlink() or path.stat().st_size != info['size']
            or info.get('sha256') != sha(path)):
        raise ValueError('need a verified 1 GiB EldenEspDisk readback and its actual geometry')
    return info


def check_pair(directory):
    info = json.loads((directory / 'pair.json').read_text())
    mode = info['profile'].removeprefix('gunyah_')
    verify_kc.check_layout(mode, info)
    names = {'BOOT.BIN', 'UniXNU.efi', 'elden-experimental.toml'}
    if mode == 'vm':
        names.add('erhai-virt')
    if (mode not in stage.MODES or info['profile'] != 'gunyah_' + mode or set(info['files']) != names
            or info['abi'] != stage.handoff_id()
            or not re.fullmatch('[a-f0-9]{64}', info['base_boot_sha256'])
            or not re.fullmatch('[a-f0-9]{64}', info['stock_kc_sha256'])):
        raise ValueError('unexpected pair manifest, IOKit layout or diagnostic mode')
    for name in names:
        file = directory / name
        if file.is_symlink() or not file.is_file() or sha(file) != info['files'][name]:
            raise ValueError('pair checksum mismatch: ' + name)
    if (directory / 'elden-experimental.toml').read_text() != stage.experimental_config(mode):
        raise ValueError('stale profile')
    if mode == 'vm':
        verify_kc.check_vmm((directory / 'erhai-virt').read_bytes(), info['abi'])
    return info


def transition(current, previous):
    mode = current['profile']
    if previous is None:
        if mode != 'gunyah_probe':
            raise ValueError('first update must use the passive probe')
    elif (previous['profile'], mode) not in {('gunyah_probe', 'gunyah_rm'), ('gunyah_rm', 'gunyah_vm')} or any(
            previous[name] != current[name] for name in ('abi', 'base_boot_sha256', 'stock_kc_sha256')):
        raise ValueError('expected the preceding diagnostic pair built from the same baseline')


def compare_boot(before, after):
    # Only the KC may change. Keep the header, ADT, trust cache and seed disks byte-exact.
    old, new = before.read_bytes(), after.read_bytes()
    if len(old) < 1040 or len(old) != len(new) or old[:1040] != new[:1040]:
        raise ValueError('incompatible boot header or size')
    sizes = struct.unpack_from('<4I', old)
    end = 1040 + sizes[0]
    if not all(sizes) or sum(sizes) + 1040 != len(old) or old[end:] != new[end:]:
        raise ValueError('non-kernel component changed')


def read_member(image, member, directory):
    dest = directory / member.replace('/', '-')
    subprocess.run(['mcopy', '-i', image, '::/' + member, dest], check=True)
    return dest


def gate_image(pair, info, image):
    subprocess.run([sys.executable, stage.ROOT / 'scripts/verify_release.py',
                    '--config', pair / 'elden-experimental.toml', '--profile', info['profile'],
                    '--unixnu-efi', pair / 'UniXNU.efi', '--boot-bin', pair / 'BOOT.BIN',
                    '--esp-fat', image], check=True)


def prepare(backup, pair, dest, previous=None):
    if dest.exists() or dest.is_symlink():
        raise FileExistsError(dest)
    info = check_pair(pair)
    old = check_pair(previous) if previous else None
    transition(info, old)
    source = backup_info(backup)
    fsck = shutil.which('fsck_msdos') or shutil.which('fsck.fat')
    if not fsck:
        raise ValueError('need fsck_msdos or fsck.fat')
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as temp:
        work = Path(temp)
        out = work / 'rehearsal'
        out.mkdir(mode=0o700)
        image = out / 'esp.fat'
        shutil.copyfile(backup / 'esp.fat', image)
        image.chmod(0o600)
        if sha(image) != source['sha256']:
            raise ValueError('ESP copy changed')
        subprocess.run([fsck, '-n', image], check=True)
        saved = {member: read_member(image, member, work) for member in PAYLOADS + PRESERVE}
        before = {name: sha(path) for name, path in saved.items()}
        if before[EFI] != before[ALT_EFI]:
            raise ValueError('ambiguous current loader copies')
        if old:
            gate_image(previous, old, image)
        elif before[BOOT] != info['base_boot_sha256'] or gate.check_unixnu_efi(saved[EFI])[0]:
            raise ValueError('backup does not contain the expected stock BOOT.BIN and elden loader')
        compare_boot(saved[BOOT], pair / 'BOOT.BIN')
        # The old UNIXNU/BOOT.BIN mirror may be stale after an ordinary OTA.
        # Back up the active DARWIN payload. Publish the active kernel last.
        replace = {PREV_BOOT: saved[BOOT], PREV_EFI: saved[EFI],
                   ALT_EFI: pair / 'UniXNU.efi', EFI: pair / 'UniXNU.efi',
                   ALT_BOOT: pair / 'BOOT.BIN', BOOT: pair / 'BOOT.BIN'}
        after = dict(before)
        for member, path in replace.items():
            subprocess.run(['mcopy', '-o', '-i', image, path, '::/' + member], check=True)
            after[member] = sha(path)
        subprocess.run([fsck, '-n', image], check=True)
        gate_image(pair, info, image)
        for member in (PREV_BOOT, PREV_EFI, *PRESERVE):
            if sha(read_member(image, member, out)) != after[member]:
                raise ValueError('readback failed: ' + member)
            (out / member.replace('/', '-')).unlink()
        if sha(backup / 'esp.fat') != source['sha256']:
            raise ValueError('original backup changed during rehearsal')
        plan = dict(profile=info['profile'], abi=info['abi'], firstLba=source['lba'], blocks=source['sectors'],
                    before=before, after=after, backup=source['sha256'], rehearsal=sha(image))
        (out / 'transition.json').write_text(json.dumps(plan, indent=2) + '\n')
        out.rename(dest)
    print('PASS four boot paths, two fallback copies and original identity, touch, menu and sensors.')
    print('Offline rehearsal only. No device accessed. Keep the entire output private.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('backup', 'pair', 'output'):
        parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--previous-pair', type=Path)
    args = parser.parse_args()
    prepare(args.backup.resolve(), args.pair.resolve(), args.output.absolute(), args.previous_pair)
