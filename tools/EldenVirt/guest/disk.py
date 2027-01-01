#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Build a private ARM64 Docker guest. No mounts, loop devices or target writes."""
import argparse
import base64
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
BASE = 'https://cdn.alpinelinux.org/v3.25/'


def public_key(text):
    if len(text.splitlines()) != 1:
        raise ValueError('expected one public key')
    parts = text.split()
    if len(parts) < 2 or parts[0] != 'ssh-ed25519':
        raise ValueError('expected an Ed25519 public key without options')
    blob = base64.b64decode(parts[1], validate=True)
    if len(blob) != 51 or not blob.startswith(b'\0\0\0\x0bssh-ed25519\0\0\0\x20'):
        raise ValueError('invalid Ed25519 public key')
    return 'ssh-ed25519 ' + base64.b64encode(blob).decode()


def inputs(cache, fetch=False):
    result = []
    for line in (HERE / 'alpine.sha256').read_text().splitlines():
        digest, name = line.split()
        if not re.fullmatch(r'(?:alpine-minirootfs-[0-9.]+-aarch64\.tar\.gz|'
                            r'(main|community)/aarch64/[\w.+-]+\.apk)', name):
            raise ValueError('invalid input name')
        path = cache / name
        if fetch and not path.exists():
            path.parent.mkdir(parents=True, exist_ok=True)
            url = BASE + (name if name.endswith('.apk') else 'releases/aarch64/' + name)
            with tempfile.NamedTemporaryFile(dir=path.parent) as tmp:
                subprocess.run(['curl', '--proto', '=https', '-fsSL', '--retry', '3',
                                '--max-time', '300', url, '-o', tmp.name], check=True)
                with open(tmp.name, 'rb') as f:
                    if hashlib.file_digest(f, 'sha256').hexdigest() != digest:
                        raise ValueError(f'checksum failure: {name}')
                shutil.copyfile(tmp.name, path)
        with path.open('rb') as f:
            if hashlib.file_digest(f, 'sha256').hexdigest() != digest:
                raise ValueError(f'checksum failure: {name}')
        result.append(path)
    if not result or not result[0].name.endswith('.tar.gz') or len(result) != 21:
        raise ValueError('incomplete Alpine guest inputs')
    return result


def write(path, text, mode=0o644):
    if path.is_symlink():
        raise ValueError(f'unexpected symbolic link: {path.name}')
    path.write_text(text)
    path.chmod(mode)


def populate(root, out, files, key):
    root.mkdir(mode=0o755)
    # The pinned rootfs includes absolute BusyBox links. Never dereference them.
    subprocess.run(['tar', '-xpf', files[0], '-C', root], check=True,
                   env=dict(os.environ, COPYFILE_DISABLE='1'))
    pool = root / 'opt/elden'
    pool.mkdir(parents=True)
    for path in files:
        shutil.copyfile(path, pool / (path.name if path.suffix == '.apk' else 'root.tar.gz'))
    write(root / 'etc/hostname', 'elden-guest\n')
    write(root / 'etc/inittab', '::sysinit:/etc/elden-start\n::ctrlaltdel:/sbin/poweroff\n'
          '::shutdown:/etc/elden-stop\n::shutdown:/bin/umount -a -r\n')
    for action in ('start', 'stop', 'command'):
        write(root / f'etc/elden-{action}', (HERE / f'{action}.sh').read_text(), 0o755)
    subprocess.run(['go', 'build', '-trimpath', '-ldflags=-s -w -buildid=', '-o',
                    root / 'sbin/elden-vsock', HERE / 'vsock_linux_arm64.go'], check=True,
                   env=dict(os.environ, GOOS='linux', GOARCH='arm64', CGO_ENABLED='0',
                            GOWORK='off', GOPROXY='off', GOTOOLCHAIN='local'))
    configure_ssh(root, out, key)


def configure_ssh(root, out, key):
    ssh = root / 'etc/ssh'
    ssh.mkdir()
    host = ssh / 'ssh_host_ed25519_key'
    write(ssh / 'elden.conf', """HostKey /etc/ssh/ssh_host_ed25519_key
PermitRootLogin forced-commands-only
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
DisableForwarding yes
AllowTcpForwarding local
AllowStreamLocalForwarding no
AllowAgentForwarding no
X11Forwarding no
PermitTTY no
PermitTunnel no
PermitListen none
PermitOpen 127.0.0.1:*
AllowUsers root
""")
    auth = root / 'root/.ssh'
    auth.mkdir(mode=0o700)
    if key is None:
        # Factory media carry NO identities. The root-only installer fills
        # these fixed-size ext4 data blocks before the VMM ever sees the disk.
        write(host, 'ELDEN-EMPTY-host-v1'.ljust(1024), 0o600)
        write(auth / 'authorized_keys', 'ELDEN-EMPTY-client-v1'.ljust(1024), 0o600)
        return
    subprocess.run(['ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-C', 'elden-guest', '-f', host],
                   check=True)
    write(out / 'known_hosts', 'elden-guest ' + public_key(host.with_suffix('.pub').read_text()) + '\n', 0o600)
    write(auth / 'authorized_keys', 'restrict,port-forwarding,permitopen="127.0.0.1:*",'
          f'command="/etc/elden-command" {key}\n', 0o600)


def filesystem(root, out):
    # mke2fs -d copies the build user's ownership. Restore the pinned tarball's
    # root ownership (except the shadow group) inside the *image*, without sudo.
    disk = out / 'docker.img'
    subprocess.run(['mke2fs', '-q', '-t', 'ext4', '-b', '4096', '-F', '-L', 'ELDENDOCKER',
                    '-E', 'no_copy_xattrs', '-d', root, disk, '8G'], check=True)
    disk.chmod(0o600)
    commands = []
    for entry in sorted(root.rglob('*')):
        name = '/' + entry.relative_to(root).as_posix()
        if not re.fullmatch(r'/[\w./+@,\[-]+', name):
            raise ValueError(f'unsupported inode name {name!r}')
        group = 42 if name == '/etc/shadow' else 0
        commands.extend([f'set_inode_field {name} uid 0', f'set_inode_field {name} gid {group}'])
    proc = subprocess.run(['debugfs', '-w', '-f', '-', disk], input='\n'.join(commands) + '\n',
                          text=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, check=True)
    if any(not s.startswith('debugfs ') for s in proc.stderr.splitlines()):
        raise ValueError(proc.stderr[:400])
    subprocess.run(['e2fsck', '-fn', disk], check=True)


def build(cache, keyfile, dest, fetch=False):
    if dest.exists() or dest.is_symlink():
        raise FileExistsError(dest)
    key = public_key(keyfile.read_text())
    files = inputs(cache, fetch)
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as work:
        root, out = Path(work) / 'root', Path(work) / 'disk'
        out.mkdir(mode=0o700)
        populate(root, out, files, key)
        filesystem(root, out)
        out.rename(dest)
    print('PASS private guest disk and pinned known_hosts created')


def factory_seed(cache, destination, fetch=False):
    """Only construct from pinned sources. Do not accept a pre-existing user disk."""
    files = inputs(cache, fetch)
    with tempfile.TemporaryDirectory(dir=destination.parent) as tmp:
        out = Path(tmp)
        root = out / 'root'
        populate(root, out, files, None)
        filesystem(root, out)
        seed = out / 'guest.ext4.gz'
        with seed.open('xb') as stream:
            subprocess.run(['gzip', '-n', '-1', '-c', out / 'docker.img'], stdout=stream, check=True)
        os.link(seed, destination)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('cache', 'public-key', 'output'):
        parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--fetch', action='store_true', help='download missing pinned Alpine inputs')
    args = parser.parse_args()
    build(args.cache.resolve(), args.public_key, args.output.absolute(), args.fetch)
