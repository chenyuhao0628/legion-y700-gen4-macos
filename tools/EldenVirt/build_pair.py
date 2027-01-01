#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Re-link a known TB322FC kernel, add the driver and publish a validated offline pair."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import tomllib

if __package__:
    from . import check_handoff, mac_driver, stage
else:
    import check_handoff, mac_driver, stage

ROOT = stage.ROOT
sys.path.insert(0, str(ROOT / 'scripts'))
import verify_release as gate
import elden_gunyah_kc as verify_kc


def sha(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def replace_collection(boot, baseline, candidate):
    """Keep the 1024-byte command line, ADT (including volume identity), disks and trust cache."""
    if len(boot) < 1040:
        raise ValueError('truncated boot header')
    fields = struct.unpack_from('<4I', boot)
    if not all(fields) or sum(fields) + 1040 != len(boot):
        raise ValueError('unexpected BOOT.BIN layout')
    end = 1040 + fields[0]
    if boot[1040:end] != baseline:
        raise ValueError('re-linked stock KC differs from this tablet. Stop before changing the boot image.')
    if len(candidate) != len(baseline):
        raise ValueError('unexpected kernel collection size change')
    return boot[:1040] + candidate + boot[end:]


def extract_kernel(archive, build):
    if sha(archive) != stage.CONFIG['experimental_port']['kernel_archive_sha256']:
        raise ValueError(f"kernel archive differs from pinned {stage.CONFIG['experimental_port']['kernel_release']} release")
    # Use the local zstd utility also on Python versions before 3.14.
    with subprocess.Popen(['zstd', '-qdc', archive], stdout=subprocess.PIPE) as proc:
        with tarfile.open(fileobj=proc.stdout, mode='r|') as tar:
            for member in tar:
                if not (member.isfile() or member.isdir()):
                    raise ValueError('unexpected link/device in kernel archive')
                tar.extract(member, build, filter='data')
        proc.stdout.read()
        if proc.wait():
            raise ValueError('could not decompress kernel archive')


def get_apple(tree, cache, dest):
    pin = tomllib.loads((tree / 'pins/kernel-build.lock.toml').read_text())['desktop_collection']
    if pin['build'] != '26C62':
        raise ValueError('expected the elden 26C62 donor')
    helper = runpy.run_path(str(ROOT / 'scripts/elden-assemble-macos.py'))
    inputs, _ = helper['ensure_apple_inputs'](tree, cache, {'KernelCache'})
    dest.parent.mkdir(parents=True, exist_ok=True)
    helper['decompress_im4p_kernelcache'](inputs['KernelCache'], dest, pin['sha256'])
    if sha(dest) != pin['sha256']:
        raise ValueError('wrong decompressed Apple donor')


def link(tree, build, modules):
    env = dict(os.environ, ERHAI_BOARD='elden', BOARD_DIR=str(tree / 'boards/elden'),
               ELDEN_AUDIO_AW88461='1', ELDEN_MODULES=','.join(modules), PYTHONDONTWRITEBYTECODE='1')
    env.pop('ELDEN_ALLOW_HAZARD', None)
    subprocess.run([sys.executable, tree / 'tools/build-support/collection.py', build, '--persistent-data'],
                   env=env, check=True)
    return (build / 'kernelcollection-persistent.bin').read_bytes()


def build_pair(tree, efi, base_boot, archive, cache, dest):
    if dest.exists() or dest.is_symlink():
        raise FileExistsError(dest)
    cfg_path = tree / 'elden-experimental.toml'
    cfg = tomllib.loads(cfg_path.read_text())
    name, = [key for key in cfg['profiles'] if key.startswith('gunyah_')]
    profile = cfg['profiles'][name]
    mode = profile['gunyah_mode']
    stage.validate_tree(tree, mode)
    board = tomllib.loads((tree / 'boards/elden/modules.toml').read_text())
    modules = board['modules']
    original = tomllib.loads((ROOT / 'boards/elden/modules.toml').read_text())['modules']
    if modules != original + ['Sm8750Gunyah'] or set(modules) != set(profile['modules']):
        raise ValueError('unexpected experimental driver list')
    errors, _ = gate.check_unixnu_efi(efi, profile)
    stock, _, _ = gate.check_boot_bin(base_boot, cfg, cfg['gunyah_experiment']['base_profile'])
    if errors or stock:
        raise ValueError(errors + stock)
    check_handoff.check(tree, base_boot)
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as work:
        build, pair = Path(work) / 'build', Path(work) / 'pair'
        pair.mkdir(mode=0o700)
        extract_kernel(archive, build)
        get_apple(tree, cache, build / 'driver-inputs/desktop_collection.bin')
        baseline = link(tree, build, original)
        boot = base_boot.read_bytes()
        # Reject other base builds before linking or packaging the experimental driver.
        replace_collection(boot, baseline, baseline)
        mac_driver.build(tree, build)
        candidate = link(tree, build, modules)
        result = verify_kc.verify(tree, build, mode)
        (pair / 'BOOT.BIN').write_bytes(replace_collection(boot, baseline, candidate))
        shutil.copyfile(efi, pair / 'UniXNU.efi')
        shutil.copyfile(cfg_path, pair / 'elden-experimental.toml')
        if mode == 'vm':
            verify_kc.check_vmm((build / 'erhai-virt').read_bytes(), profile['gunyah_abi'])
            shutil.copy2(build / 'erhai-virt', pair / 'erhai-virt')
        subprocess.run([sys.executable, ROOT / 'scripts/verify_release.py',
                        '--config', pair / 'elden-experimental.toml', '--profile', name,
                        '--unixnu-efi', pair / 'UniXNU.efi', '--boot-bin', pair / 'BOOT.BIN',
                        '--diff-against', base_boot], check=True)
        result.update(profile=name, abi=profile['gunyah_abi'], base_boot_sha256=hashlib.sha256(boot).hexdigest(),
                      stock_kc_sha256=hashlib.sha256(baseline).hexdigest(),
                      files={p.name: sha(p) for p in sorted(pair.iterdir())})
        (pair / 'pair.json').write_text(json.dumps(result, indent=2) + '\n')
        pair.rename(dest)
        print(f'PASS {name}: {result["service_slots"]}/{result["client_slots"]} slots, '
              f'{result["hvc_instructions"]} HVC instructions. Offline pair: {dest}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ('tree', 'efi', 'base-boot', 'kernel-archive', 'apple-cache', 'output'):
        parser.add_argument('--' + key, type=Path, required=True)
    args = parser.parse_args()
    build_pair(args.tree.resolve(), args.efi, args.base_boot, args.kernel_archive.resolve(),
               args.apple_cache.resolve(), args.output.absolute())
