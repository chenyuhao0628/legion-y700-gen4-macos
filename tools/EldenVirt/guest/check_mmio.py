#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Apple silicon dev Mac only. Test elden virtio-mmio, container I/O and clean reboot."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from http.client import HTTPConnection, HTTPException
import os
from pathlib import Path
import platform
import plistlib
import re
import socket as sockets
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
NATIVE = HERE.parent / 'native'


def compile_runner(tmp):
    dtc = Path(subprocess.check_output(['brew', '--prefix', 'dtc'], text=True).strip())
    binary = tmp / 'mac-mmio'
    entitlements = tmp / 'hv.plist'
    entitlements.write_bytes(plistlib.dumps({'com.apple.security.hypervisor': True}))
    subprocess.run(['xcrun', 'clang', '-arch', 'arm64', '-std=c11', '-D_DARWIN_C_SOURCE', '-O2',
                    '-Wall', '-Wextra', '-Werror', '-I', NATIVE / 'drivers/soc/virt',
                    '-I', NATIVE / 'userland/virt', '-I', dtc / 'include',
                    HERE / 'mac-mmio.c', dtc / 'lib/libfdt.a', '-framework', 'Hypervisor',
                    '-framework', 'IOKit', '-framework', 'vmnet', '-framework', 'CoreFoundation',
                    '-o', binary], check=True)
    subprocess.run(['codesign', '--force', '--sign', '-', '--entitlements', entitlements, binary], check=True)
    return binary


def check_log(text, mode):
    required = ['ELDEN_GUEST_PID1_OK'] if mode == 'first' else ['ELDEN_CONTAINER_OK', 'ELDEN_DOCKER_READY']
    if mode == 'vsock':
        required.append('ELDEN_VSOCK_READY')
    if mode == 'link':
        required.append('ELDEN_LINK_OK')
    if mode != 'first':
        required.append('SMP: Total of 4 processors activated')
    if (any(token not in text for token in required)
            or not re.search(r'MAC_MMIO_GUEST_STOPPED mmio=[1-9]\d* irqs=[1-9]\d*', text)
            or text.count('assigned reserved memory node shm@') != (3 if mode in ('vsock', 'link') else 2)
            or any(msg in text for msg in ('Kernel panic', 'swiotlb buffer is full', 'ELDEN_GUEST_FAILED',
                                            'EXT4-fs error', 'Buffer I/O error'))):
        raise RuntimeError('MMIO guest failed, or the shared DMA pool ran out of space')
    print(f'PASS {mode} {text.strip().splitlines()[-1]}', flush=True)


@contextmanager
def launch(binary, mode, image, disk, log, mib):
    with log.open('wb') as output:
        guest = subprocess.Popen([binary, mode, image, disk, str(mib)], stdin=subprocess.DEVNULL,
                                 stdout=output, stderr=subprocess.STDOUT)
        try:
            if mode == 'vsock':
                deadline = time.monotonic() + 100
                while guest.poll() is None and time.monotonic() < deadline:
                    messages = log.read_text(errors='replace')
                    if 'ELDEN_DOCKER_READY' in messages or 'Kernel panic' in messages:
                        break
                    time.sleep(0.2)
                messages = log.read_text(errors='replace')
                sock = re.search(r'^ELDEN_SSH_SOCKET=(/\S+)$', messages, re.MULTILINE)
                if not sock or 'ELDEN_VSOCK_READY' not in messages or 'ELDEN_DOCKER_READY' not in messages:
                    raise RuntimeError('private guest SSH did not become ready')
                yield sock[1]
            else:
                yield None
            if guest.wait(timeout=100):
                raise RuntimeError('native MMIO test runner failed')
            check_log(log.read_text(errors='replace'), mode)
        except BaseException:
            if guest.poll() is None:
                guest.kill()
                guest.wait()
            print('\n'.join(log.read_text(errors='replace').splitlines()[-12:]), file=sys.stderr)
            raise


def check_published_port(cli, client, socket, env):
    """Exercise Docker's real port publishing and the foreground vsock tunnel."""
    token = os.urandom(12).hex()
    answer = f'HTTP/1.1 200 OK\\r\\nContent-Length: {len(token)}\\r\\nConnection: close\\r\\n\\r\\n{token}'
    server = cli('run', '-d', '--rm', '--pull=never', '-p', '127.0.0.1:18080:8080',
                 'elden/alpine:local', 'sh', '-ec',
                 f"while true; do printf '{answer}' | nc -l -p 8080 > /dev/null; done").decode().strip()
    try:
        with sockets.socket() as local:
            local.bind(('127.0.0.1', 0))
            port = local.getsockname()[1]
        forward = subprocess.Popen([client, socket, 'forward', f'{port}:18080'], env=env)
        try:
            deadline = time.monotonic() + 12
            while forward.poll() is None and time.monotonic() < deadline:
                conn = HTTPConnection('127.0.0.1', port, timeout=2)
                try:
                    conn.request('GET', '/')
                    response = conn.getresponse()
                    if response.status == 200 and response.read(128) == token.encode():
                        print('PASS HTTP via macOS loopback, vsock and a published container port', flush=True)
                        return
                except (OSError, HTTPException):
                    time.sleep(0.2)
                finally:
                    conn.close()
            raise RuntimeError('published container port unreachable')
        finally:
            if forward.poll() is None:
                forward.terminate()
            forward.wait(timeout=5)
            with sockets.socket() as after:
                after.settimeout(1)
                if after.connect_ex(('127.0.0.1', port)) == 0:
                    raise RuntimeError('published port still open after forward exited')
    finally:
        cli('stop', '-t', '1', server)


def run(image, first, disk, key, client, hello_world=False):
    if (platform.system(), platform.machine()) != ('Darwin', 'arm64'):
        raise SystemExit('Requires an Apple silicon development Mac')
    with tempfile.TemporaryDirectory(prefix='elden-mmio-') as tmp:
        root = Path(tmp)
        binary = compile_runner(root)
        scratch = root / 'test.img'
        # APFS copy-on-write. Never pass the master Docker disk to the VMM.
        subprocess.run(['cp', '-c', disk / 'docker.img', scratch], check=True)
        log = root / 'console.log'
        with launch(binary, 'first', image, first, log, 512):
            pass
        with launch(binary, 'docker', image, scratch, log, 1024):
            pass
        with launch(binary, 'link', image, scratch, log, 1024):
            pass
        for cycle, mib in enumerate((1024, 2048, 1024)):
            with launch(binary, 'vsock', image, scratch, log, mib) as socket:
                env = dict(os.environ, ELDEN_KEY=str(key.resolve()), ELDEN_HOSTS=str((disk / 'known_hosts').resolve()))

                def cli(*args, data=None):
                    result = subprocess.run([client, socket, *args], env=env, input=data, stdout=subprocess.PIPE,
                                            check=True, timeout=90)
                    return result.stdout

                def echo(_):
                    payload = os.urandom(16 << 20)
                    response = cli('run', '--rm', '-i', '--pull=never', '--network=none',
                                   'elden/alpine:local', '/bin/cat', data=payload)
                    if response != payload:
                        raise RuntimeError('container byte stream mismatch')

                try:
                    version = cli('version', '--format', '{{.Server.Version}} {{.Server.Arch}}').decode().strip()
                    if not version.endswith(' arm64'):
                        raise RuntimeError('wrong Docker engine architecture')
                    if cli('info', '--format', '{{.NCPU}}').strip() != b'4':
                        raise RuntimeError('expected four CPUs')
                    usable = int(cli('info', '--format', '{{.MemTotal}}')) >> 20
                    if not mib - 160 <= usable <= mib:
                        raise RuntimeError(f'expected a {mib} MiB guest, Docker sees {usable} MiB')
                    print(f'PASS {mib} MiB guest, Docker reports {usable} MiB usable', flush=True)
                    volume = ('run', '--rm', '--pull=never', '-v', 'elden-test:/persist',
                              'elden/alpine:local', '/bin/sh', '-ec')
                    if not cycle:
                        image_name = 'elden/alpine:local'
                        image_id = cli('image', 'inspect', '--format', '{{.Id}}', image_name)
                        archive = cli('save', image_name)
                        cli('image', 'rm', image_name)
                        cli('load', data=archive)
                        if not image_id.strip() or cli('image', 'inspect', '--format', '{{.Id}}', image_name) != image_id:
                            raise RuntimeError('offline image round trip failed')
                        limits = cli('run', '--rm', '--pull=never', '--network=bridge', '--memory=128m',
                                     '--memory-swap=128m', '--cpus=1.5', '--pids-limit=64', image_name,
                                     '/bin/sh', '-ec', 'cd /sys/fs/cgroup && cat memory.max memory.swap.max pids.max cpu.max && '
                                     'awk \'/^Seccomp:/ {print $2}\' /proc/self/status')
                        if limits.splitlines() != [b'134217728', b'0', b'64', b'150000 100000', b'2']:
                            raise RuntimeError('unexpected cgroup v2 or seccomp policy')
                        print('PASS offline image save/load, memory, swap, PID and CPU limits, seccomp filter', flush=True)
                        check_published_port(cli, client, socket, env)
                        if hello_world:
                            cli('host-pull', 'hello-world:latest')
                            print('PASS public ARM64 image imported through the host', flush=True)
                        with ThreadPoolExecutor(max_workers=4) as pool:
                            list(pool.map(echo, range(4)))
                        print(f'PASS Docker {version}, 4 simultaneous 16 MiB round trips', flush=True)
                        cli(*volume, 'cd /persist && dd if=/dev/urandom of=data bs=1M count=96 conv=fsync '
                            '2>/dev/null && sha256sum data > check')
                    if cli(*volume, 'cd /persist && sha256sum -c check').strip() != b'data: OK':
                        raise RuntimeError('volume did not persist')
                    print(f'PASS 96 MiB volume checksum on boot {cycle + 1}', flush=True)
                    if hello_world:
                        result = cli('run', '--rm', '--network=none', '--pull=never', 'hello-world:latest')
                        if b'Hello from Docker!' not in result or b'arm64' not in result:
                            raise RuntimeError('unexpected hello-world result')
                        print(f'PASS Hello from Docker! (arm64, vsock, boot {cycle + 1})', flush=True)
                finally:
                    cli('elden-poweroff')
            subprocess.run(['e2fsck', '-fn', scratch], check=True, stdout=subprocess.DEVNULL)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--hello-world', action='store_true', help='also import and run Docker Hub hello-world via the host')
    for name in ('image', 'first', 'disk', 'key', 'client'):
        parser.add_argument('--' + name, type=Path, required=True)
    arguments = parser.parse_args()
    run(arguments.image, arguments.first, arguments.disk, arguments.key, arguments.client, arguments.hello_world)
