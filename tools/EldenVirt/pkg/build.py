#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Package the Y700 Docker command, optionally with a verified blank runtime."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tomllib

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(ROOT))
from scripts import elden_docker

IDENTIFIER = 'org.elden.docker.cli'
VERSION = '1.0.0'


def run(*cmd):
    subprocess.run(cmd, check=True)


def prepare_seed(dist, work, scripts):
    out = work / 'verified'
    run(sys.executable, ROOT / 'scripts/builder/elden-pack-prebuilt.py',
        'hydrate', '--dist', dist, '--out', out)
    cfg = tomllib.loads((ROOT / 'config/elden_config.toml').read_text())
    manifest = json.loads((out / 'prebuilt-manifest.json').read_text())
    if not elden_docker.enabled(cfg, manifest, manifest['profile'], fresh=True):
        raise ValueError('A matching Docker factory dist is required')
    bundle = manifest['docker']
    source = out / elden_docker.PREFIX / 'install'
    elden_docker.check_seed(source / 'guest.ext4.gz')
    for name, mode in elden_docker.FILE_MODES.items():
        path = source / name
        with path.open('rb') as stream:
            digest = hashlib.file_digest(stream, 'sha256').hexdigest()
        if digest != bundle['files']['install/' + name] or path.is_symlink():
            raise ValueError('Unverified runtime member: ' + name)
        if name.startswith('bin/') and mode == 0o755:
            run('/usr/bin/codesign', '--verify', '--strict', path)
            run('/usr/bin/lipo', '-verify_arch', 'arm64', path)
        dest = scripts / 'seed' / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, dest)
        dest.chmod(mode)
    return bundle['abi']


def build(destination, dist=None):
    if destination.suffix != '.pkg' or destination.exists() or destination.is_symlink():
        raise ValueError('Choose a new .pkg output path')
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination.parent) as directory:
        work = Path(directory)
        scripts, payload, res = (work / part for part in ('scripts', 'payload', 'resources'))
        for path in (scripts, payload, res):
            path.mkdir(mode=0o755)
            path.chmod(0o755)
        abi = prepare_seed(dist, work, scripts) if dist else 'no-bundled-runtime'
        hook = (HERE / 'install.sh').read_text().replace('@FACTORY_ABI@', abi)
        for name in ('preinstall', 'postinstall'):
            path = scripts / name
            path.write_text(hook)
            path.chmod(0o755)
            run('/bin/sh', '-n', path)
        launcher = payload / 'docker'
        shutil.copyfile(HERE / 'docker', launcher)
        launcher.chmod(0o755)
        run('/bin/sh', '-n', launcher)
        for resource in ('Welcome.html', 'Conclusion.html'):
            body = (HERE / resource).read_text().replace('@DETAIL@', (
                '如尚未安装运行环境，只有匹配本包接口版本的驱动才可安装空白模板。'
                if dist else '本包只添加命令入口，要求已安装 EldenDocker。'))
            (res / resource).write_text(body)
            (res / resource).chmod(0o644)
        run('/usr/bin/pkgbuild', '--root', payload, '--scripts', scripts,
            '--identifier', IDENTIFIER, '--version', VERSION, '--ownership', 'recommended',
            '--install-location', '/Library/EldenDockerCLI', work / 'Command.pkg')
        result = work / 'EldenDocker.pkg'
        run('/usr/bin/productbuild', '--distribution', HERE / 'Distribution.xml',
            '--resources', res, '--package-path', work, result)
        result.chmod(0o644)
        result.rename(destination)
    with destination.open('rb') as stream:
        checksum = hashlib.file_digest(stream, 'sha256').hexdigest()
    print(checksum, destination.name, sep='  ')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', required=True, type=Path)
    parser.add_argument('--dist', type=Path, help='Optional factory prebuilt, never an installed VM')
    args = parser.parse_args()
    build(args.out.absolute(), args.dist)
