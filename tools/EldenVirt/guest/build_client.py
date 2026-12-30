#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Assemble the native macOS arm64 CLI. Never install globally or copy client keys."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import tomllib

HERE = Path(__file__).resolve().parent
PINS = tomllib.loads((HERE.parents[2] / 'config/virt_research.toml').read_text())['experimental_port']


def verify(path, tool='docker_cli'):
    with path.open('rb') as f:
        if hashlib.file_digest(f, 'sha256').hexdigest() != PINS[tool + '_sha256']:
            raise ValueError(f'wrong Apple silicon {tool} archive SHA-256')


def stage_tool(cache, dest, tool, members, fetch):
    url = PINS[tool + '_url']
    archive = cache / url.rsplit('/', 1)[-1]
    if fetch and not archive.exists():
        cache.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=cache) as work:
            tmp = Path(work) / archive.name
            subprocess.run(['curl', '-fsSL', '--proto', '=https', '--retry', '2', '--max-time', '180',
                            url, '-o', tmp], check=True)
            verify(tmp, tool)
            tmp.rename(archive)
    verify(archive, tool)
    with tarfile.open(archive, mode='r:gz') as t:
        for name, target in members.items():
            member = t.getmember(name)
            if not member.isfile():
                raise ValueError(f'invalid {tool} archive')
            with t.extractfile(member) as f, (dest / target).open('xb') as out:
                shutil.copyfileobj(f, out)


def build(cache, dest, fetch=False):
    if dest.exists() or dest.is_symlink():
        raise FileExistsError(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as work:
        directory = Path(work) / 'client'
        directory.mkdir(mode=0o700)
        stage_tool(cache, directory, 'docker_cli', {'bin/docker': 'docker', 'doc/LICENSE': 'Docker-LICENSE',
                                                   'doc/README.md': 'Docker-README.md'}, fetch)
        stage_tool(cache, directory, 'crane', {'crane': 'crane', 'LICENSE': 'crane-LICENSE'}, fetch)
        docker, wrapper, crane = directory / 'docker', directory / 'elden-docker', directory / 'crane'
        docker.chmod(0o755)
        crane.chmod(0o755)
        env = dict(os.environ, GOOS='darwin', GOARCH='arm64', CGO_ENABLED='0', GOWORK='off',
                   GOPROXY='off', GOTOOLCHAIN='local', GO111MODULE='off')
        subprocess.run(['go', 'test', '.'], env=env, cwd=HERE / 'client', check=True)
        # GOPATH mode assigns '.' an absolute pseudo-import path, even with -trimpath.
        subprocess.run(['go', 'build', '-trimpath', '-ldflags=-s -w -buildid=', '-o', wrapper, 'main.go'],
                       env=env, cwd=HERE / 'client', check=True)
        for tool in (docker, wrapper, crane):
            subprocess.run(['codesign', '--verify', '--strict', tool], check=True)
            subprocess.run(['lipo', '-verify_arch', 'arm64', tool], check=True)
        subprocess.run([docker, '--version'], check=True)
        subprocess.run([crane, 'version'], check=True)
        directory.rename(dest)
    print('PASS native arm64 elden-docker, Docker CLI and crane, no credentials included')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('cache', 'output'):
        parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--fetch', action='store_true', help='fetch a missing pinned Docker CLI')
    args = parser.parse_args()
    build(args.cache.resolve(), args.output.absolute(), args.fetch)
