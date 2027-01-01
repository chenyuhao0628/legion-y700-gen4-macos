#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Prepare an isolated elden tree. Never build, connect to a tablet or flash."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import tomllib

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
CONFIG = tomllib.loads((ROOT / 'config/virt_research.toml').read_text())
BOARD = CONFIG['elden']
MODES = {'probe': 0, 'rm': 1, 'vm': 2}


def handoff_id():
    """One loader for all three modes, tied to board, patches, RM wire format and user client."""
    series = ROOT / BOARD['macos_patch_series']
    digest = hashlib.sha256(BOARD['upstream_pin'].encode())
    files = [series / p for p in (series / 'series').read_text().splitlines() if p and not p.startswith('#')]
    for path in [*files, HERE / 'integration.patch', ROOT / 'boards/elden/board.toml', ROOT / 'boards/elden/uefi.patch',
                 HERE / 'native/drivers/soc/virt/GunyahAbi.h', HERE / 'native/drivers/soc/virt/EldenPolicy.h',
                 HERE / 'native/drivers/soc/virt/Sm8750GunyahClient.h']:
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    return 'elden-gh-abi-v1-' + digest.hexdigest()[:24]


def add_driver(manifest):
    before = tomllib.loads(manifest)
    modules = before['modules']
    if (any(item in modules for item in ('ErhaiPump', 'ErhaiPenCharger', 'ErhaiKeyboard', 'Sm8750Gunyah'))
            or before['firmware'] != '../../firmware/vendor/elden'):
        raise ValueError('expected an unmodified elden board manifest')
    updated = manifest.replace('"Sm8750Camera",', '"Sm8750Camera", "Sm8750Gunyah",', 1)
    if tomllib.loads(updated)['modules'] != [*modules, 'Sm8750Gunyah']:
        raise ValueError('unexpected elden module order')
    return updated


def experimental_config(mode):
    # The packager passes an explicit module list to collection.py, overriding
    # the board. Keep all base checks and add the driver in that list too.
    text = (ROOT / 'config/elden_config.toml').read_text()
    cfg = tomllib.loads(text)
    spec = cfg['gunyah_experiment']
    profile = dict(cfg['profiles'][spec['base_profile']])
    profile.update(description=f'Experimental TB322FC Gunyah {mode}', gunyah_mode=mode, gunyah_abi=handoff_id())
    profile['modules'] = [*profile['modules'], 'Sm8750Gunyah']
    profile['required_bundle_ids'] = [*profile['required_bundle_ids'], spec['bundle_id']]
    # The profile is flat and contains only strings, lists, integers and bools.
    lines = [f'[profiles.gunyah_{mode}]', *(f'{k} = {json.dumps(v, ensure_ascii=False)}' for k, v in profile.items())]
    result = text + '\n' + '\n'.join(lines) + '\n'
    if tomllib.loads(result)['profiles'][f'gunyah_{mode}'] != profile:
        raise ValueError('generated profile did not round trip')
    return result


def source_manifest(tree, mode):
    """Detect stale native files and changes to the staged loader before linking."""
    if mode not in MODES or (tree / 'elden-experimental.toml').read_text() != experimental_config(mode):
        raise ValueError('stale staged profile. Run stage.py again.')
    for source in (HERE / 'native').rglob('*'):
        if (not source.is_file() or '__pycache__' in source.parts or source.suffix == '.pyc'
                or source == HERE / 'native/drivers/soc/virt/EldenMode.h'):
            continue
        target = tree / source.relative_to(HERE / 'native')
        if target.is_symlink() or not target.is_file() or target.read_bytes() != source.read_bytes():
            raise ValueError(f'stale native source: {source.name}. Run stage.py again.')
    if (tree / 'drivers/soc/virt/EldenMode.h').read_text() != mode_header(mode):
        raise ValueError('driver mode or ABI differs from profile')
    names = ['drivers/soc/virt/EldenMode.h', 'boards/elden/modules.toml', 'boards/elden/board.toml',
             'boards/elden/uefi.patch', 'elden-experimental.toml']
    names.extend(line[6:] for line in (HERE / 'integration.patch').read_text().splitlines()
                 if line.startswith('+++ b/'))
    return {name: hashlib.sha256((tree / name).read_bytes()).hexdigest() for name in names}


def mode_header(mode):
    return ('// SPDX-License-Identifier: BSD-2-Clause-Patent\n'
            f'#define ELDEN_GUNYAH_MODE {MODES[mode]}\n#define ELDEN_GUNYAH_ABI "{handoff_id()}"\n')


def validate_tree(tree, mode):
    if source_manifest(tree, mode) != json.loads((tree / 'elden-sources.json').read_text()):
        raise ValueError('modified staged files. Run stage.py again.')


def stage(archive, dest, mode):
    if dest.exists() or dest.is_symlink():
        raise FileExistsError(f'output already exists: {dest}')
    digest = CONFIG['experimental_port']['archive_sha256']
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        with archive.open('rb') as src:
            if hashlib.file_digest(src, 'sha256').hexdigest() != digest:
                raise ValueError('wrong upstream archive SHA-256')
            src.seek(0)
            with tarfile.open(fileobj=src, mode='r:gz') as tar:
                # Pinned official archive, no symlinks, hard links or device nodes.
                for entry in tar:
                    if not (entry.isdir() or entry.isfile()) or Path(entry.name).is_absolute() or '..' in Path(entry.name).parts:
                        raise ValueError('unexpected archive entry')
                    tar.extract(entry, tmp, filter='data')
        tree = Path(tmp) / f"onepluspad-2pro-macos-{BOARD['upstream_pin']}"
        series = ROOT / BOARD['macos_patch_series']
        # Do not let git apply discover a parent checkout when staging under .build/.
        env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
        env['GIT_CEILING_DIRECTORIES'] = str(Path(tmp).resolve())
        patches = [series / p for p in (series / 'series').read_text().splitlines() if p and not p.startswith('#')]
        for patch in [*patches, HERE / 'integration.patch']:
            subprocess.run(['git', 'apply', '--whitespace=nowarn', patch], cwd=tree, env=env, check=True)
        board = tree / 'boards/elden'
        shutil.copytree(ROOT / 'boards/elden', board, dirs_exist_ok=True)
        manifest = board / 'modules.toml'
        manifest.write_text(add_driver(manifest.read_text()))
        shutil.copytree(HERE / 'native', tree, dirs_exist_ok=True, ignore=shutil.ignore_patterns('__pycache__', '*.pyc'))
        header = tree / 'drivers/soc/virt/EldenMode.h'
        abi = f'#define ELDEN_GUNYAH_ABI "{handoff_id()}"\n'
        header.write_text(mode_header(mode))
        # This header is staged into DarwinLoaderLib and included in the firmware cache key.
        with (tree / 'boot/darwin/ErhaiMemoryFdt.h').open('a') as f:
            f.write('\n' + abi)
        secpart = tree / 'firmware/vendor/erhai/SecParti.cfg'
        expected = tomllib.loads((board / 'board.toml').read_text())['boot']['firmware']['secpart_sha256']
        if hashlib.sha256(secpart.read_bytes()).hexdigest() != expected:
            raise ValueError('shared SecParti.cfg does not match TB322FC pin')
        vendor = tree / 'firmware/vendor/elden'
        vendor.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(secpart, vendor / 'SecParti.cfg')
        (tree / 'elden-experimental.toml').write_text(experimental_config(mode))
        (tree / 'elden-sources.json').write_text(json.dumps(source_manifest(tree, mode), indent=2) + '\n')
        subprocess.run(['python3', ROOT / 'scripts/check_virt_port.py', '--strict', '--tree', tree], check=True)
        tree.rename(dest)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path, help='codeload tar.gz of the pinned upstream commit')
    parser.add_argument('output', type=Path, help='new directory')
    parser.add_argument('--mode', choices=MODES, default='probe')
    args = parser.parse_args()
    stage(args.archive, args.output, args.mode)
    print(f'Prepared {args.mode} tree at {args.output}. No device operations.')
