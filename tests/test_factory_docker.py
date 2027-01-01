# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Fresh installs, in-place updates and the Docker release contract."""
import io
import json
import plistlib
from pathlib import Path
import tarfile
import tempfile
import tomllib
import unittest
from unittest import mock

from scripts import elden_docker as factory
from scripts import verify_release
from scripts.multiboot import esp_packager
from tools.EldenVirt import stage


ROOT = Path(__file__).resolve().parents[1]
CFG = tomllib.loads((ROOT / 'config/elden_config.toml').read_text())
BASE = CFG['gunyah_experiment']['base_profile']


class FactoryDockerTests(unittest.TestCase):
    def test_factory_cannot_bundle_an_updater_that_splits_the_pair(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ota = root / 'elden-ota'
            meta = factory.metadata(CFG, {name: 'a' * 64 for name in factory.FILES})
            source = (ROOT / 'tools/EldenOta/elden-ota.swift').read_bytes()
            for folder, app in (('center', 'EldenCenter'), ('toolbox', 'EldenToolbox')):
                with self.subTest(app=app):
                    rel = f'{app}.app/Contents/Resources/Toolkit/tools/EldenOta/elden-ota'
                    item = dict(path='Applications/' + rel, source=str(ota), volume='Data')
                    ota.write_bytes(b'legacy')
                    with self.assertRaisesRegex(ValueError, 'elden-ota'):
                        factory.append_data([item], root)
                    with tarfile.open(root / 'stale.tar', 'w') as archive:
                        archive.add(ota, arcname=folder + '/' + rel)
                    with tarfile.open(root / 'stale.tar') as archive:
                        with self.assertRaisesRegex(ValueError, 'elden-ota'):
                            factory.check_archive(CFG, dict(profile=BASE, docker=meta), 'userland', archive)
                    ota.write_bytes(source)
                    factory.append_data([item], root)
                    with self.assertRaisesRegex(ValueError, 'elden-ota'):
                        factory.append_data([dict(item, link='/other')], root)

    def test_boot_marker_on_a_read_boundary_requires_pairing(self):
        with tempfile.TemporaryDirectory() as tmp:
            boot = Path(tmp) / 'BOOT.BIN'
            boot.write_bytes(bytes((1 << 20) - 4) + b'elden-gh-abi-old')
            self.assertTrue(verify_release.requires_gunyah_pair(boot))
            boot.write_bytes(b'org.erhai.driver.Sm8750Gunyah')
            self.assertTrue(verify_release.requires_gunyah_pair(boot))
            boot.write_bytes(b'stock')
            self.assertFalse(verify_release.requires_gunyah_pair(boot))

    def test_activation_checks_all_data_before_replacing_the_efi(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            root = out / factory.PREFIX
            for name in factory.FILES:
                src = root / name
                src.parent.mkdir(parents=True, exist_ok=True)
                src.write_bytes(name.encode())
            files = {p: factory._sha(root / p) for p in factory.FILES}
            manifest = dict(profile=BASE, docker=factory.metadata(CFG, files))
            (out / 'prebuilt-manifest.json').write_text(json.dumps(manifest))
            loader = out / 'UniXNU.efi'
            loader.write_bytes(b'stock')
            mods = list(CFG['profiles'][BASE]['modules'])
            self.assertFalse(factory.activate(CFG, out, BASE, mods, fresh=False))
            self.assertFalse(factory.activate(CFG, out, BASE, mods, fresh=True, disabled=True))
            seed = root / 'install/guest.ext4.gz'
            seed.write_bytes(b'stale')
            with self.assertRaisesRegex(ValueError, 'Stale hydrated'):
                factory.activate(CFG, out, BASE, mods, fresh=True)
            self.assertEqual(loader.read_bytes(), b'stock')
            self.assertNotIn('Sm8750Gunyah', mods)
            seed.write_bytes(b'install/guest.ext4.gz')
            with mock.patch.object(factory.gate, 'check_unixnu_efi', return_value=([], {})):
                self.assertTrue(factory.activate(CFG, out, BASE, mods, fresh=True))
            self.assertEqual(mods[-1], 'Sm8750Gunyah')
            self.assertEqual(loader.read_bytes(), b'UniXNU.efi')
            self.assertTrue((out / factory.DRIVER / 'Sm8750Gunyah.o').is_file())

    def test_multiboot_selects_the_right_pair_and_checks_both_copies(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            boot = root / 'BOOT.BIN'
            layout = dict(systems=['macos'], partitions=[])
            def stage_esp(tag, members):
                with mock.patch.object(esp_packager, 'load_prebuilt_boot_archive', return_value=members):
                    return esp_packager.stage_multiboot_esp_and_kits(
                        out_dir=root / tag, layout=layout, prebuilt_boot_archive=root / 'archives',
                        boot_bin_path=boot)
            abi = stage.handoff_id().encode() + b'\0'
            archive = {'UniXNU.efi': b'stock', 'factory-docker/UniXNU.efi': b'MZ' + abi}
            boot.write_bytes(b'original')
            stage_esp('stock', archive)
            self.assertEqual((root / 'stock/esp_root/EFI/BOOT/BOOTAA64.EFI').read_bytes(), b'stock')
            boot.write_bytes(b'org.erhai.driver.Sm8750Gunyah\0' + abi)
            with self.assertRaises(ValueError):
                stage_esp('missing', {'UniXNU.efi': b'stock'})
            with mock.patch.object(esp_packager.subprocess, 'run') as gate:
                stage_esp('selected', archive)
                self.assertIn('--factory-docker', gate.call_args.args[0])
                self.assertTrue(gate.call_args.kwargs['check'])
            esp = root / 'selected/esp_root/EFI'
            for path in ('BOOT/BOOTAA64.EFI', 'UniXNU/UniXNU.efi'):
                self.assertEqual((esp / path).read_bytes(), archive['factory-docker/UniXNU.efi'])
            for path in ('DARWIN/BOOT.BIN', 'UniXNU/BOOT.BIN', 'DARWIN/BOOT.PREV.BIN'):
                self.assertEqual((esp / path).read_bytes(), boot.read_bytes())

    def test_fresh_default_does_not_apply_to_updates_or_legacy_releases(self):
        self.assertEqual(CFG['gunyah_experiment']['factory_abi'], stage.handoff_id())
        m = dict(profile=BASE, docker=factory.metadata(CFG, {p: 'c' * 64 for p in factory.FILES}))
        self.assertIs(m['docker']['autostart'], False)
        self.assertTrue(factory.enabled(CFG, m, BASE, fresh=True))
        self.assertFalse(factory.enabled(CFG, m, BASE, fresh=False))
        self.assertFalse(factory.enabled(CFG, m, BASE, fresh=True, disabled=True))
        self.assertFalse(factory.enabled(CFG, dict(profile=BASE), BASE, fresh=True))
        for field, bad in [('autostart', True), ('default_install', False), ('abi', 'stale'),
                           ('format', 42), ('files', {}), ('files', {'account': 'b' * 64})]:
            invalid = dict(m, docker=dict(m['docker'], **{field: bad}))
            with self.subTest(field=field), self.assertRaises(ValueError):
                factory.enabled(CFG, invalid, BASE, fresh=True)
        with self.assertRaises(ValueError):
            factory.enabled(CFG, m, 'other', fresh=True)

    def test_factory_recipe_data_only_and_no_credentials_or_daemons(self):
        files = []
        factory.append_data(files, Path('out'))
        items = {f['path']: f for f in files}
        self.assertEqual(len(files), len(items))
        self.assertEqual({f['volume'] for f in files}, {'Data'})
        self.assertEqual(items['usr/local/bin/docker']['link'], '/Library/EldenDocker/docker')
        for exe in ('docker', 'bin/docker', 'bin/elden-docker', 'bin/elden-init', 'bin/spawn-guest',
                    'bin/erhai-virt', 'bin/crane'):
            self.assertEqual(items['Library/EldenDocker/' + exe]['mode'], 0o755)
        for src in ('Image', 'guest.ext4.gz'):
            self.assertEqual(items['Library/EldenDocker/' + src]['mode'], 0o644)
        for path in items:
            self.assertNotRegex(path, r'LaunchAgents|LaunchDaemons|id_ed25519|known_hosts|account|/instance/|docker\.img')
        for path in ('usr/local/bin/docker', 'Library/EldenDocker/instance/account', 'Library/EldenDocker'):
            with self.assertRaisesRegex(ValueError, 'collision'):
                factory.append_data([dict(path=path, volume='Data')], Path('out'))

    def test_optional_reservation_is_one_shot_and_never_starts_a_guest(self):
        path = stage.HERE / 'guest/local.elden.docker.reserve.plist'
        self.assertEqual(plistlib.loads(path.read_bytes()), {
            'Label': path.stem, 'RunAtLoad': True,
            'ProgramArguments': ['/Library/EldenDocker/bin/erhai-virt', '--reserve', 'on'],
        })
        self.assertNotIn(path.name, factory.FILE_MODES)

    def test_reject_legacy_memory_launchers(self):
        vm = verify_release.factory_config(CFG, BASE)['profiles']['gunyah_vm']
        factory._check_member('install/docker', (stage.HERE / 'guest/tablet-docker.sh').read_bytes(), vm)
        with self.assertRaisesRegex(ValueError, 'Docker wrapper'):
            factory._check_member('install/docker', b'#!/bin/sh\n# vm-start\n', vm)
        with self.assertRaisesRegex(ValueError, 'spawn-guest'):
            factory._check_member('install/bin/spawn-guest', b'\xcf\xfa\xed\xfe\x0c\x00\x00\x01' + bytes(32), vm)

    def test_factory_pair_is_pinned_and_separate_from_other_profiles(self):
        cfg = verify_release.factory_config(CFG, BASE)
        profile = cfg['profiles']['gunyah_vm']
        self.assertEqual(profile['modules'], CFG['profiles'][BASE]['modules'] + ['Sm8750Gunyah'])
        self.assertEqual(profile['extra_boot_args'], CFG['profiles'][BASE]['extra_boot_args'])
        self.assertNotIn('gunyah_vm', CFG['profiles'])
        abi = stage.handoff_id().encode()
        good = (abi + b'\0elden-gunyah-abi\0gunyah-resource-manager\0elden-gunyah-vm\0'
                b'org.erhai.driver.Sm8750Gunyah\0')
        self.assertFalse(verify_release.check_gunyah_profile('gunyah_vm', profile, good))
        for bad in (good.replace(abi, b'old'), good.replace(b'-vm', b'-probe'), good + b'elden-gunyah-rm'):
            self.assertTrue(verify_release.check_gunyah_profile('gunyah_vm', profile, bad))
        with self.assertRaises(ValueError):
            verify_release.factory_config(CFG, 'other')

    def test_archive_contract_rejects_missing_swapped_and_unexpected_files(self):
        m = dict(profile=BASE, docker=factory.metadata(CFG, {p: 'd' * 64 for p in factory.FILES}))
        for path in ('../x', 'install/client/id_ed25519', 'install/machine/docker.img', 'install/bin/docker'):
            with tempfile.TemporaryDirectory() as tmp:
                tar = Path(tmp) / 'input.tar'
                with tarfile.open(tar, 'w') as f:
                    item = tarfile.TarInfo(factory.PREFIX + path)
                    item.size, item.mode = 3, 0o755
                    f.addfile(item, io.BytesIO(b'bad'))
                with tarfile.open(tar) as f:
                    with self.assertRaises(ValueError):
                        factory.check_archive(CFG, m, 'userland', f)
                with tarfile.open(tar) as f:
                    with self.assertRaises(ValueError):
                        factory.check_archive(CFG, {}, 'userland', f)

    def test_installer_carries_factory_helpers(self):
        for name in ('scripts/elden_docker.py', 'scripts/elden_gunyah_kc.py'):
            self.assertIn(name, (ROOT / 'scripts/elden-ota-files.txt').read_text().splitlines())
            self.assertIn(name, (ROOT / 'scripts/builder/elden-installer-build.py').read_text())
            self.assertIn(Path(name).name, (ROOT / 'scripts/package_toolkit_release.sh').read_text())
        for name in ('scripts/elden-assemble-macos.py', 'scripts/elden-assemble-linux.py',
                     'scripts/installer/elden_on_device_engine.py'):
            s = (ROOT / name).read_text()
            for step in ('elden_docker.activate(', 'elden_docker.append_data(', 'elden_docker.verify_link(',
                         '--factory-docker'):
                self.assertTrue(step in s, f'{name} missing {step}')
        self.assertIn('--unixnu-efi', (ROOT / 'scripts/prepare_stage2b.py').read_text().split('gate_cmd = [')[-1])


if __name__ == '__main__':
    unittest.main()
