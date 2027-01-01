#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Build a new TB322FC driver descriptor and native VMM using the local macOS SDK."""
import argparse
import json
from pathlib import Path
import runpy
import subprocess
import tomllib


def build(tree, out):
    d = tree / 'drivers/soc/virt'
    kexts = out / 'native-kexts'
    target = kexts / 'Sm8750Gunyah'
    target.mkdir(parents=True)
    sdk = Path(subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip())
    cc = subprocess.check_output(['xcrun', '--find', 'clang++'], text=True).strip()
    resource = Path(subprocess.check_output([cc, '-print-resource-dir'], text=True).strip())
    # Exported by the pinned k27 XNU, declared in ac9718fb osfmk/kern/sched_prim.h.
    private = target / 'private.h'
    private.write_text('#include <kern/thread.h>\nextern "C" kern_return_t clear_wait(thread_t, wait_result_t);\n')
    sources = runpy.run_path(str(d / 'compile.py'))['sources']()
    sources.append(tree / 'drivers/common/kext/NativeKextGlue.cpp')
    objects = []
    for src in sources:
        obj = target / (src.stem + '.o')
        # K27 is XNU_TARGET_OS_OSX. An iOS public SDK target drops padding from IOKit vtables.
        subprocess.run([
            cc, '-isysroot', sdk, '-target', 'arm64e-apple-macos26.0', '-std=c++17', '-mkernel',
            '-fno-exceptions', '-fno-rtti', '-fno-common', '-fno-builtin', '-fno-strict-aliasing',
            '-mgeneral-regs-only', '-DKERNEL', '-DKERNEL_EXTENSION', '-nostdinc',
            '-isystem', sdk / 'System/Library/Frameworks/Kernel.framework/Headers',
            '-isystem', resource / 'include', '-I', tree / 'drivers/common/irq',
            '-I', tree / 'drivers/common/include', '-Wframe-larger-than=2048', '-Wall', '-Wextra',
            '-Werror', '-Wno-unused-parameter', '-Wno-missing-field-initializers',
            '-include', private, '-O2', '-c', src, '-o', obj], check=True)
        objects.append(obj)
    symbols = subprocess.check_output(['nm', '-gU', *objects], text=True).splitlines()
    for symbol in ('_native_kext_start', '_native_kext_stop'):
        if sum(line.endswith(' ' + symbol) for line in symbols) != 1:
            raise ValueError('native glue must be linked exactly once')
    cfg = tomllib.loads((tree / 'elden-experimental.toml').read_text())
    prof, = [p for p in cfg['profiles'].values() if 'gunyah_mode' in p]
    data = objects[0].read_bytes()
    if (prof['gunyah_abi'].encode() + b'\0' not in data
            or data.count(b'elden-gunyah-') != 2
            or ('elden-gunyah-' + prof['gunyah_mode']).encode() + b'\0' not in data):
        raise ValueError('compiled mode or ABI does not match the staged profile')
    paths = ['/build/' + p.relative_to(out).as_posix() for p in objects]
    (target / 'objects.json').write_text(json.dumps(paths, indent=1))
    descriptor = (d / 'Sm8750Gunyah.json').read_text().replace('@OUT@', '/build')
    (kexts / 'Sm8750Gunyah.json').write_text(descriptor)
    vmm = out / 'erhai-virt'
    subprocess.run(['xcrun', 'clang', '-arch', 'arm64', '-mmacosx-version-min=15.4', '-std=c11',
                    '-D_DARWIN_C_SOURCE', '-O2', '-Wall', '-Wextra', '-Werror', '-I', d,
                    tree / 'userland/virt/erhai-virt.c', '-framework', 'CoreFoundation',
                    '-framework', 'IOKit', '-framework', 'vmnet', '-o', vmm], check=True)
    subprocess.run(['codesign', '--verify', '--strict', vmm], check=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('tree', type=Path)
    parser.add_argument('out', type=Path)
    args = parser.parse_args()
    build(args.tree.resolve(), args.out.resolve())
