#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Build the redistributable inputs for the standard elden fresh-install recipe.

Run on a release Mac. This tool neither reads nor accepts a physical ESP,
installed VM directory, credentials, BOOT.BIN or an Apple kernel collection.
"""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tomllib

if __package__:
    from . import mac_driver, stage
    from .guest import build_client, disk, kernel
else:
    import mac_driver
    import stage
    from guest import build_client, disk, kernel

sys.path.insert(0, str(stage.ROOT / 'scripts'))
import elden_docker
import verify_release


def check_image(image, config):
    pins = stage.CONFIG['experimental_port']
    if (hashlib.sha256(image.read_bytes()).hexdigest() != pins['guest_image_sha256']
            or hashlib.sha256(config.read_bytes()).hexdigest() != pins['guest_config_sha256']
            or kernel.check(config.read_text())):
        raise ValueError('Linux Image or configuration differs from the factory pins')


def build(tree, efi, image, config, cache, output, fetch=False):
    if output.exists() or output.is_symlink():
        raise FileExistsError(output)
    stage.validate_tree(tree, 'vm')
    cfg = tomllib.loads((stage.ROOT / 'config/elden_config.toml').read_text())
    spec = cfg['gunyah_experiment']
    profile = verify_release.factory_config(cfg, spec['base_profile'])['profiles']['gunyah_vm']
    issues, _ = verify_release.check_unixnu_efi(efi, profile)
    if stage.handoff_id() != spec['factory_abi'] or issues:
        raise ValueError(f'Wrong VM loader or stale configured factory ABI: {issues}')
    check_image(image, config)
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        root = Path(tmp) / 'factory'
        install = root / 'install'
        install.mkdir(parents=True)
        mac_driver.build(tree, root)
        (root / elden_docker.DRIVER / 'private.h').unlink()
        shutil.copyfile(efi, root / 'UniXNU.efi')
        shutil.copyfile(image, install / 'Image')
        shutil.copyfile(config, install / 'kernel.config')
        guest = stage.HERE / 'guest'
        shutil.copyfile(guest / 'tablet-docker.sh', install / 'docker')
        subprocess.run(['sh', '-n', install / 'docker'], check=True)
        tools = install / 'bin'
        build_client.build(cache, tools, fetch)
        (root / 'erhai-virt').rename(tools / 'erhai-virt')
        env = dict(os.environ, GO111MODULE='off', GOPROXY='off', GOWORK='off', GOTOOLCHAIN='local',
                   GOARCH='arm64', GOOS='darwin', CGO_ENABLED='0')
        subprocess.run(['go', 'test', '.'], cwd=guest / 'provision', env=env, check=True)
        subprocess.run(['go', 'build', '-trimpath', '-ldflags=-s -w -buildid=', '-o', tools / 'elden-init', 'main.go'],
                       cwd=guest / 'provision', env=env, check=True)
        subprocess.run(['xcrun', 'clang', '-std=c11', '-D_DARWIN_C_SOURCE', '-arch', 'arm64',
                        '-mmacosx-version-min=15.0', '-O2', '-Wall', '-Wextra', '-Werror',
                        guest / 'spawn-guest.c', '-o', tools / 'spawn-guest'], check=True)
        for program in ('spawn-guest', 'elden-init', 'erhai-virt'):
            subprocess.run(['codesign', '--verify', '--strict', tools / program], check=True)
        disk.factory_seed(cache / 'apk', install / 'guest.ext4.gz', fetch)
        pins = stage.CONFIG['experimental_port']
        (install / 'SOURCES.txt').write_text(
            'EldenVirt on TB322FC. See NOTICE and tools/EldenVirt/ in the matching source release.\n'
            + (stage.ROOT / 'NOTICE').read_text().split('EldenVirt guest components\n', 1)[1].split('\n\n', 1)[0]
            + '\nSee kernel.config for the Linux build configuration.\n'
            + '\n'.join(pins[k + '_url'] + '  sha256=' + pins[k + '_sha256']
                        for k in ('guest_linux', 'guest_elf_header', 'docker_cli', 'crane'))
            + '\nAlpine Linux v3.25 aarch64. Package sources https://gitlab.alpinelinux.org/alpine/aports\n'
            + disk.BASE + '\n' + (guest / 'alpine.sha256').read_text())
        for name, mode in elden_docker.FILE_MODES.items():
            (install / name).chmod(mode)
        root.rename(output)
    print('PASS factory bundle built. Package with elden-pack-prebuilt.py pack.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('tree', 'efi', 'image', 'config', 'cache', 'output'):
        parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--fetch', action='store_true', help='fetch missing checksum-pinned CLI and Alpine inputs')
    args = parser.parse_args()
    build(args.tree.resolve(), args.efi, args.image, args.config, args.cache.resolve(), args.output.absolute(), args.fetch)
