#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Offline-only QDL rehearsal of the original ESP backup. No USB or install mode."""
import argparse
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tomllib
import xml.etree.ElementTree as ET

if __package__:
    from . import prepare_esp as esp
else:
    import prepare_esp as esp


def description(geometry):
    # This one-use XML describes the unmodified backup only. Do not take
    # any addresses, filenames, extra targets or switches from the user.
    start = geometry.get('lba')
    if (type(start) is not int or start < 6_000_000 or start + 262144 > 1 << 32
            or geometry.get('sectors') != 262144 or geometry.get('size') != 1073741824):
        raise ValueError('unexpected ESP bounds')
    root = ET.Element('data')
    ET.SubElement(root, 'program', SECTOR_SIZE_IN_BYTES='4096', file_sector_offset='0',
                  filename='esp.fat', label='macos_esp', physical_partition_number='0',
                  num_partition_sectors='262144', start_sector=str(start))
    return ET.tostring(root, encoding='utf-8', xml_declaration=True)


def dry_run(work, loader):
    # Keep the dry-run flag unconditional. This tool must not have a write path.
    subprocess.run(['qdl', '-n', '-s', 'ufs', loader, 'backup.xml'], cwd=work,
                   stdin=subprocess.DEVNULL, check=True, timeout=120)


def check(backup, probe, loader):
    source = esp.backup_info(backup)
    info = esp.check_pair(probe)
    esp.transition(info, None)
    if not loader.is_file() or loader.is_symlink():
        raise ValueError('expected a local TB322FC programmer file')
    cfg_path = esp.stage.ROOT / 'config/elden_config.toml'
    config = tomllib.loads(cfg_path.read_text())
    loader_hash = esp.sha(loader)
    if loader_hash != config['avb_redlines']['firehose_sha256']:
        print(f'WARN programmer {loader_hash[:8]} differs from the stock reference. '
              'A dry run cannot establish device compatibility.', flush=True)
    with tempfile.TemporaryDirectory(prefix='elden-restore-check-') as tmp:
        work = Path(tmp)
        image = work / 'esp.fat'
        shutil.copyfile(backup / 'esp.fat', image)
        image.chmod(0o400)
        if esp.sha(image) != source['sha256']:
            raise ValueError('backup copy changed')
        boot = esp.read_member(image, esp.BOOT, work)
        efi = esp.read_member(image, esp.EFI, work)
        if esp.sha(boot) != info['base_boot_sha256'] or esp.sha(efi) != esp.sha(esp.read_member(image, esp.ALT_EFI, work)):
            raise ValueError('expected the original baseline, not an experiment')
        xml = work / 'backup.xml'
        xml.write_bytes(description(source))
        subprocess.run([sys.executable, esp.stage.ROOT / 'scripts/verify_release.py', '--config', cfg_path,
                        '--profile', config['gunyah_experiment']['base_profile'], '--custom-gpt', '--xml', xml,
                        '--boot-bin', boot, '--unixnu-efi', efi, '--esp-fat', image], cwd=work, check=True)
        dry_run(work, loader)
        if esp.sha(backup / 'esp.fat') != source['sha256'] or esp.sha(loader) != loader_hash:
            raise ValueError('original inputs changed during validation')
    print('PASS offline only: one original ESP, no NVRAM, no device access. No recovery XML retained.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('backup', 'probe', 'firehose'):
        parser.add_argument('--' + name, type=Path, required=True)
    args = parser.parse_args()
    check(args.backup.resolve(), args.probe.resolve(), args.firehose.absolute())
