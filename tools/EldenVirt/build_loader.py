#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Build only the ESP UniXNU application from pinned sources on macOS. No FD or partition writes."""
import argparse
import hashlib
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tarfile
import tempfile
import tomllib

if __package__:
    from . import stage
else:
    import stage

sys.path.insert(0, str(stage.ROOT / 'scripts'))
import verify_release as gate


def unpack(pin, cache, target, prefix, fetch):
    repo = pin['url'].removeprefix('https://github.com/').removesuffix('.git')
    name = repo.split('/')[-1]
    digest = stage.CONFIG['experimental_port']['firmware_sources'][name]
    archive = cache / f'{name}.tar.gz'
    if not archive.is_file() and fetch:
        cache.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            incoming = Path(tmp) / archive.name
            subprocess.run(['curl', '--proto', '=https', '-fsSL', '--retry', '2', '--max-time', '600',
                            f'https://codeload.github.com/{repo}/tar.gz/{pin["commit"]}', '-o', incoming], check=True)
            with incoming.open('rb') as f:
                if hashlib.file_digest(f, 'sha256').hexdigest() != digest:
                    raise ValueError(f'wrong {name} download hash')
            incoming.rename(archive)
    with archive.open('rb') as stream:
        if hashlib.file_digest(stream, 'sha256').hexdigest() != digest:
            raise ValueError(f'wrong {name} source hash')
        stream.seek(0)
        with tarfile.open(fileobj=stream, mode='r:gz') as tar:
            root = tar.next().name
            if not root.endswith('-' + pin['commit']):
                raise ValueError('firmware commit does not match pin')
            for member in tar:
                if member.name == root:
                    continue
                if not member.name.startswith(root + '/'):
                    raise ValueError('unexpected firmware archive layout')
                member.name = member.name[len(root) + 1:]
                if member.name.startswith(prefix):
                    tar.extract(member, target, filter='data')


def prepare(tree, cache, work, env, fetch):
    # Same trees, patch order, board and ESP staging steps as tools/build firmware --esp.
    pin = tomllib.loads((tree / 'pins/firmware.lock.toml').read_text())
    for src in pin['tree']:
        unpack(src, cache, work / src['path'], '', fetch)

    def apply(where, patch):
        subprocess.run(['git', 'apply', '--whitespace=nowarn', patch], cwd=where, env=env, check=True)

    for patch in (tree / 'firmware/erhai/uefi-erhai.patch', tree / 'boards/elden/uefi.patch'):
        apply(work, patch)
    for patch in sorted((work / 'Resources/MuPatches').glob('*.patch')):
        apply(work / 'Mu_Basecore', patch)
    unpack(pin['unixnu'], cache, work, 'package/UniXNUPkg/', fetch)
    apply(work, tree / 'firmware/boot-manager/unixnu-boot-manager.patch')
    ext4 = pin['ext4']
    unpack(ext4, cache, work, ext4['directory'] + '/', fetch)
    source = work / ext4['directory']
    if {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in source.iterdir() if p.is_file()} != ext4['sha256']:
        raise ValueError('Ext4Dxe source differs from pin')
    secpart = tree / 'firmware/vendor/elden/SecParti.cfg'
    boot = tomllib.loads((tree / 'boards/elden/board.toml').read_text())['boot']
    if hashlib.sha256(secpart.read_bytes()).hexdigest() != boot['firmware']['secpart_sha256']:
        raise ValueError('wrong SecParti.cfg')
    layout = runpy.run_path(str(tree / 'tools/installer/layout.py'))
    commands = [
        ('fw-stage-profile.py', work, tree / 'firmware/diagnostic', secpart),
        ('boot-stage-darwin.py', work, '--esp-name', layout['ESP_NAME']),
        ('uefi-ufs-stage.py', '--tree', work, '--esp-name', layout['ESP_NAME'],
         '--linux-rootfs-name', layout['LINUX_ROOTFS_NAME']),
    ]
    for cmd, *args in commands:
        subprocess.run([sys.executable, tree / 'tools' / cmd, *args], env=env, check=True)


def compile_efi(work, env):
    base = work / 'Mu_Basecore/BaseTools'
    packages = ['Platforms/OnePlus', 'Mu_Basecore', 'Common/Mu', 'Common/Mu_OEM_Sample',
                'Silicon/Qualcomm', 'Silicon/Silicium', 'package', 'Features']
    env.update(WORKSPACE=str(work), EDK_TOOLS_PATH=str(base), PYTHON_COMMAND='python3.11',
               PACKAGES_PATH=os.pathsep.join(str(work / p) for p in packages),
               PATH=f'{base}/Source/C/bin:{base}/BinWrappers/PosixLike:' + env['PATH'],
               LC_ALL='C', SOURCE_DATE_EPOCH='1790000000', PYTHONHASHSEED='0')
    subprocess.run(['make', '-j6', '-C', base / 'Source/C', 'CC=/usr/bin/clang', 'CXX=/usr/bin/clang++', 'GenFw'],
                   cwd=work, env=env, check=True)
    conf = work / 'Conf'
    conf.mkdir(exist_ok=True)
    for name in ('tools_def', 'build_rule', 'target'):
        lines = (base / 'Conf' / (name + '.template')).read_text().splitlines()
        # Keep the DEBUG runtime diagnostics. A throwaway PDB would leak a
        # different RSDS identifier into each otherwise identical PE file.
        for i, line in enumerate(lines):
            if line.startswith('DEBUG_CLANGPDB_AARCH64_CC_FLAGS '):
                lines[i] = line.replace(' -gcodeview', '') + f' -ffile-prefix-map={work}=/build'
            if line.startswith('DEBUG_CLANGPDB_AARCH64_DLINK_FLAGS '):
                lines[i] = line.replace(' /DEBUG:GHASH', '') + ' /timestamp:0'
        (conf / (name + '.txt')).write_text('\n'.join(lines) + '\n')
    fd = tomllib.loads((work / 'Resources/Configs/erhai.toml').read_text())['uefi_fd']
    subprocess.run(['build', '-p', 'erhaiPkg/erhai.dsc', '-m', 'UniXNUPkg/Application/UniXNU/UniXNU.inf',
                    '-a', 'AARCH64', '-b', 'DEBUG', '-t', 'CLANGPDB', '-n', '6',
                    '-D', f'FD_BASE={fd["base"]:#x}', '-D', f'FD_SIZE={fd["size"]:#x}',
                    '-D', f'FD_BLOCKS={fd["size"] // 4096:#x}', '-D', 'ENABLE_SECUREBOOT=0',
                    '-D', 'MEMORY_PROTECTION=TRUE', '-D', 'SHIP_MODE=FALSE'], cwd=work, env=env, check=True)
    return work / 'Build/erhaiPkg/DEBUG_CLANGPDB/AARCH64/UniXNU.efi'


def build(tree, cache, output, fetch=False):
    if output.exists() or output.is_symlink():
        raise FileExistsError(output)
    output.parent.mkdir(parents=True, exist_ok=True)
    cfg = tomllib.loads((tree / 'elden-experimental.toml').read_text())
    profile, = [p for p in cfg['profiles'].values() if 'gunyah_mode' in p]
    stage.validate_tree(tree, profile['gunyah_mode'])
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    env.update(BOARD_DIR=str(tree / 'boards/elden'), ERHAI_BOARD='elden', PYTHONDONTWRITEBYTECODE='1',
               GIT_CEILING_DIRECTORIES=str(output.parent.resolve()))
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        work = Path(tmp).resolve()
        prepare(tree, cache, work, env, fetch)
        loader = compile_efi(work, env)
        errors, meta = gate.check_unixnu_efi(loader, profile)
        data = loader.read_bytes()
        if errors or b'/Users/' in data or b'RSDS' in data:
            raise ValueError(errors or 'loader contains host paths or a CodeView record')
        loader.rename(output)
        print('PASS UniXNU.efi', profile['gunyah_abi'], meta['sha256'])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--tree', type=Path, required=True)
    parser.add_argument('--cache', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--fetch', action='store_true', help='download missing, pinned sources over HTTPS')
    args = parser.parse_args()
    build(args.tree.resolve(), args.cache.resolve(), args.output.absolute(), args.fetch)
