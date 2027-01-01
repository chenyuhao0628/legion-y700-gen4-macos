# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Exercise the macOS Installer hooks on disposable, non-privileged paths."""
import os
import platform
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from xml.etree import ElementTree


PKG = Path(__file__).resolve().parents[1] / 'tools/EldenVirt/pkg'
ABI = 'elden-gh-abi-v1-' + 'a' * 24
EARLY = 'elden-gh-abi-v1-' + 'b' * 24


def write(path, data, mode=0o755):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data)
    path.chmod(mode)


class DockerInstaller(unittest.TestCase):
    def setUp(self):
        self.addCleanup(os.umask, os.umask(0o022))
        context = tempfile.TemporaryDirectory(prefix='elden pkg ')
        self.addCleanup(context.cleanup)
        self.tmp = Path(context.name).resolve()
        self.root = self.tmp / 'target'
        self.base = self.root / 'Library/EldenDocker'
        self.command = self.root / 'usr/local/bin/docker'
        self.tool = self.root / 'Library/EldenDockerCLI/docker'
        self.hooks = self.tmp / 'Scripts'
        self.mocks = self.tmp / 'mocks'
        (self.root / 'Library').mkdir(parents=True, mode=0o755)
        (self.root / 'usr').mkdir(mode=0o755)
        self.registry()
        write(self.mocks / 'product', '"product-name" = <"Lenovo Legion Y700 Gen 4">\n', 0o644)
        # Patch only the disposable test copy. Real hooks never accept a
        # user-controlled root, tool path, owner or simulated driver.
        hook = (PKG / 'install.sh').read_text()
        self.assertIn('\nroot=\n', hook)
        self.assertIn('\nPATH=/usr/bin:/bin:/usr/sbin:/sbin\n', hook)
        # Local functions avoid repeated first launches of temporary tools
        # on macOS. Keep the real PATH and filesystem permission bits.
        setup = '\nroot=' + shlex.quote(str(self.root)) + '\nmocks=' + shlex.quote(str(self.mocks))
        setup += '''
id() { echo 0; }
chown() { return 0; }
stat() {
    printf '0:'
    case $(uname -s) in
        Darwin) /usr/bin/stat -f %Lp "$3" ;;
        *) /usr/bin/stat -c %a "$3" ;;
    esac
}
ioreg() {
    case "$*" in
        *product*) cat "$mocks/product" ;;
        *Sm8750Gunyah*) cat "$mocks/registry" ;;
        *) return 2 ;;
    esac
}
'''
        hook = hook.replace('\nroot=\n', setup).replace('@FACTORY_ABI@', ABI)
        for name in ('preinstall', 'postinstall'):
            write(self.hooks / name, hook)
        self.fixture(self.hooks / 'seed', ABI, factory=True)

    def registry(self, abi=ABI, state='vm-enabled', mode='elden-gunyah-vm'):
        write(self.mocks / 'registry', f'''+-o Sm8750Gunyah <class Sm8750Gunyah, id 0>
  "EldenGunyahMode" = "{mode}"
  "EldenGunyahState" = "{state}"
  "EldenGunyahABI" = "{abi}"
''', 0o644)

    @staticmethod
    def fixture(folder, abi, *, factory=False):
        write(folder / 'docker', '#!/bin/sh\nprintf "[%s]\\n" "$@"\n')
        write(folder / 'bin/docker', '#!/bin/sh\necho "Docker CLI $*"\n')
        write(folder / 'bin/erhai-virt', 'VMM\0' + abi + '\0')
        for entry in ('elden-docker', 'spawn-guest', 'crane'):
            write(folder / 'bin' / entry, entry)
        if factory:
            write(folder / 'bin/elden-init', 'init')
            write(folder / 'guest.ext4.gz', 'uninitialized', 0o644)
            write(folder / 'Image', 'linux', 0o644)
        else:
            write(folder / 'account', '501', 0o644)
            write(folder / 'machine/docker.img', 'existing volume', 0o600)
            write(folder / 'client/id_ed25519', 'test sentinel', 0o600)

    def run_hook(self, name='preinstall', volume='/', *, success=True):
        result = subprocess.run(['/bin/sh', str(self.hooks / name), 'test.pkg',
                                 '/Library/EldenDockerCLI', volume], text=True, capture_output=True)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result.stderr

    def install(self):
        self.run_hook()
        write(self.tool, (PKG / 'docker').read_text().replace(
            'base=/Library/EldenDocker', 'base=' + shlex.quote(str(self.base))))
        self.run_hook('postinstall')

    def test_legacy_install_is_preserved_and_cli_supports_offline_version(self):
        self.registry(EARLY)
        self.fixture(self.base, EARLY)
        def snapshot():
            return {p.relative_to(self.base): (p.stat().st_ino, p.read_bytes())
                    for p in self.base.rglob('*') if p.is_file()}
        before = snapshot()
        self.install()
        self.install()
        self.assertEqual(before, snapshot())
        self.assertFalse((self.base / 'bin/elden-init').exists())
        self.assertEqual(self.command.resolve(), self.tool)
        def run(*args):
            return subprocess.check_output([str(self.command), *args], text=True)
        self.assertEqual(run('--version'), 'Docker CLI --version\n')
        self.assertIn('vm-start', run('--help'))
        self.assertEqual(run('vm-start'), '[vm-start]\n')
        self.assertEqual(run('run', '-v', 'a b', '*'), '[run]\n[-v]\n[a b]\n[*]\n')
        for args in [('vm-start', '--memory', '1024'), ('vm-reserve', 'on')]:
            result = subprocess.run([self.command, *args], text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('paired', result.stderr)
            self.assertFalse(result.stdout)
        write(self.base / 'docker', '#!/bin/sh\n# vm-reserve\nprintf "[%s]\\n" "$@"\n')
        self.assertEqual(run('--help'), '[--help]\n')
        self.assertEqual(run('vm-start', '--memory', '2048'), '[vm-start]\n[--memory]\n[2048]\n')
        self.assertEqual(run('vm-reserve', 'status'), '[vm-reserve]\n[status]\n')

    def test_clean_install_then_reinstall_preserves_new_instance(self):
        self.run_hook()
        self.assertFalse(self.base.exists())
        self.install()
        self.assertTrue((self.base / 'bin/elden-init').is_file())
        self.assertFalse((self.base / 'instance').exists())
        disk = self.base / 'instance/machine/docker.img'
        write(disk, 'do not replace', 0o600)
        self.install()
        self.assertEqual(disk.read_text(), 'do not replace')

    def test_recognizes_factory_link_and_leaves_backend_intact(self):
        self.fixture(self.base, ABI, factory=True)
        self.command.parent.mkdir(parents=True)
        self.command.symlink_to(self.base / 'docker')
        before = (self.base / 'docker').read_bytes()
        self.install()
        self.assertEqual(self.command.resolve(), self.tool)
        self.assertEqual((self.base / 'docker').read_bytes(), before)

    def test_reject_incompatible_target_and_incomplete_runtime(self):
        self.run_hook(volume='/Volumes/test', success=False)
        for state in ('rm-ready', 'handoff-ready', 'loader-mismatch'):
            self.registry(state=state)
            self.run_hook(success=False)
        self.registry(mode='elden-gunyah-probe')
        self.run_hook(success=False)
        self.registry(EARLY)
        self.run_hook(success=False)
        self.fixture(self.base, ABI)
        self.run_hook(success=False)
        self.registry()
        (self.base / 'bin/docker').unlink()
        self.run_hook(success=False)
        self.assertFalse(self.command.exists())

    def test_stop_on_other_cli_or_untrusted_paths(self):
        write(self.command, 'other CLI')
        self.run_hook(success=False)
        self.assertEqual(self.command.read_text(), 'other CLI')
        self.command.unlink()
        self.command.symlink_to('/elsewhere/docker')
        self.run_hook(success=False)
        self.assertEqual(os.readlink(self.command), '/elsewhere/docker')
        self.command.unlink()
        self.command.parent.chmod(0o777)
        self.run_hook(success=False)
        self.command.parent.chmod(0o755)
        self.base.symlink_to(self.hooks / 'seed')
        self.run_hook(success=False)
        self.assertFalse(self.command.exists())

    def test_no_overwrite_if_target_changes_between_hooks(self):
        self.run_hook()
        write(self.tool, (PKG / 'docker').read_text())
        write(self.command, 'unrelated')
        self.assertIn('existing docker', self.run_hook('postinstall', success=False))
        self.assertEqual(self.command.read_text(), 'unrelated')
        self.assertFalse(self.base.exists())

    def test_refuse_new_install_when_seed_does_not_match(self):
        seed = self.hooks / 'seed'
        (seed / 'bin/erhai-virt').write_text(EARLY)
        self.run_hook(success=False)
        self.assertFalse(self.base.exists())

    def test_no_driver_wrong_board_and_duplicate_service(self):
        (self.mocks / 'registry').write_text('')
        self.run_hook(success=False)
        self.registry()
        reg = self.mocks / 'registry'
        reg.write_text(reg.read_text() * 2)
        self.run_hook(success=False)
        self.registry()
        (self.mocks / 'product').write_text('"product-name" = <"Other">\n')
        self.run_hook(success=False)
        self.assertFalse(self.command.exists())

    @unittest.skipUnless(platform.system() == 'Darwin', 'Apple Installer required')
    def test_command_only_package_structure(self):
        path, expanded = self.tmp / 'Command only.pkg', self.tmp / 'expanded'
        subprocess.run([sys.executable, PKG / 'build.py', '--out', path], check=True,
                       stdout=subprocess.PIPE)
        subprocess.run(['/usr/sbin/pkgutil', '--expand-full', path, expanded], check=True)
        component = expanded / 'Command.pkg'
        info = ElementTree.parse(component / 'PackageInfo').getroot()
        self.assertEqual(info.get('install-location'), '/Library/EldenDockerCLI')
        self.assertEqual(info.get('auth'), 'root')
        self.assertEqual(info.get('postinstall-action'), 'none')
        self.assertEqual({p.name for p in (component / 'Scripts').iterdir()}, {'preinstall', 'postinstall'})
        launcher = component / 'Payload/docker'
        self.assertTrue(os.access(launcher, os.X_OK))
        self.assertEqual(launcher.read_bytes(), (PKG / 'docker').read_bytes())
        self.assertFalse((component / 'Scripts/seed').exists())
        for name in ('preinstall', 'postinstall'):
            hook = component / 'Scripts' / name
            self.assertTrue(os.access(hook, os.X_OK))
            self.assertNotIn('@FACTORY_ABI@', hook.read_text())
        shutil.rmtree(self.hooks / 'seed')
        self.run_hook(success=False)
