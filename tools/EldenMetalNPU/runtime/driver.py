#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Build a class-prefixed test driver or an offline TurnipMetal candidate. No installation."""
import argparse
import hashlib
import importlib.util
import os
from pathlib import Path
import re
import shutil
import subprocess

HERE = Path(__file__).resolve().parent
PIN = "13d1782c909ceb9c2be45ab45d6e3fd8f5826193"
BUILDER = "35a2ce14aaa86a1d72f2a2750b7c6494a2a433d8690ea05d567b0ac55cc6d2f7"
SOURCE = {'driver': '83c59bdbeb34b77f0c091ac1601fec87e1397da166673842aa97ec769d8e2fc6', 'backend': 'c8f9badee16c63c0b0c41e360cc752e137e13d45d58ed758c892c30a16850160'}
HEADERS = {'gpu_abi.h': 'd8d269006c27499da9676130cab4d7661f93544f33b1fc13b017e432132292a3', 'shader_abi.h': '6aad72916736417cd841c0d584202bbde2f17e984a91b45156aaf204d21b2218', 'nir_commands.h': '68d44f780cf0837738a09ef4f93355b7eb9fdc14f7a73791e5c2296133aab825', 'SurfacePixels.h': '92911ed038c0ed6b8dfd97babb2f4c0ab71ba09259aca76c207bc4933fe1af30'}

def tree_digest(root):
    digest = hashlib.sha256()
    for path in sorted(root.rglob("*")):
        if path.is_symlink():
            raise ValueError("unexpected driver symlink")
        if path.is_file():
            digest.update(path.relative_to(root).as_posix().encode() + bytes(1))
            digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def stage(root, out, isolated=True, reference=False, trial=False):
    if reference and not isolated:
        raise ValueError("reference must stay isolated")
    if out.exists() or out.is_relative_to(root):
        raise ValueError("use a fresh directory outside TurnipMetal")
    for name, digest in SOURCE.items():
        if tree_digest(root / name) != digest:
            raise ValueError("need TurnipMetal " + PIN + " (" + name + ")")
    metal = out / "metal"
    driver = metal / "driver"
    for name, digest in HEADERS.items():
        if hashlib.sha256((root / name).read_bytes()).hexdigest() != digest:
            raise ValueError("unexpected ABI header " + name)
    for name in SOURCE:
        shutil.copytree(root / name, metal / name)
    for name in HEADERS:
        shutil.copyfile(root / name, metal / name)
    for name in (["sdk.patch"] if not trial else ["sdk.patch", "v1.patch"]):
        subprocess.run(["git", "apply", "--no-index", "--whitespace=error", HERE / name],
                       cwd=metal, check=True, env={**os.environ, "GIT_CEILING_DIRECTORIES": str(out)})
    if trial:
        for path in ["runtime/SharedArena.h", "runtime/NativeGrid.h", "runtime/Wave.h", "runtime/Hybrid.inc", "runtime/Transport.h", "runtime/BatchGPU.inc", "runtime/BatchQueue.inc", "runtime/Planes.h", "runtime/Queue.inc", "runtime/Vector.inc", "runtime/VectorGPU.inc", "runtime/VectorQueue.inc", "runtime/PanelGPU.inc",
                     "runtime/Dma.h", "runtime/Unified.h", "native/ProbeABI.h"]:
            dest = driver / "elden" / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(HERE.parent / path, dest)
    if not isolated:
        return metal
    # Only use a system with the matching shader ABI for ordinary isolated
    # pipelines. TurnipBench feeds its own paired plug-in synthetic AIR directly.
    compiler = driver / "Compiler.mm"
    text = compiler.read_text()
    key = "[NSBundle bundleForClass:AdrenoDevice.class]"
    if text.count(key) != 1:
        raise ValueError("unexpected compiler resource lookup")
    compiler.write_text(text.replace(key, '[NSBundle bundleWithPath:@"/System/Library/Extensions/TurnipMetal.bundle"]'))
    classes = set()
    for path in driver.rglob("*"):
        if path.suffix in (".h", ".mm", ".inc"):
            classes.update(re.findall(r"\b(?:Adreno[A-Z]\w+|TurnipMetalDevice)\b", path.read_text()))
    (out / "prefix.h").write_text("".join(f"#define {c} Experiment{c}\n" for c in sorted(classes)))
    return metal


def build(root, out, vulkan, backend, isolated=True, reference=False, simdgroup_trial=False, release_npu=False):
    if release_npu and (simdgroup_trial or reference):
        raise ValueError("release cannot advertise trial capabilities")
    if simdgroup_trial and (reference or not isolated):
        raise ValueError("experimental family is restricted to isolated trials")
    builder = root / "tools/metal_driver.py"
    if hashlib.sha256(builder.read_bytes()).hexdigest() != BUILDER:
        raise ValueError("unexpected upstream build helper")
    metal = stage(root, out, isolated, reference, simdgroup_trial or release_npu)
    os.environ["MACOS_SDK"] = subprocess.check_output(["xcrun", "--show-sdk-path"], text=True).strip()
    spec = importlib.util.spec_from_file_location("metal_driver", builder)
    tool = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(tool)
    tool.LLVM = Path("/usr/bin")
    tool.LD = "/usr/bin/ld"
    tool.SDK_VERSION = tool.DEPLOYMENT = "27.0"
    tool.FLAGS[1] = "arm64e-apple-macos27.0"
    tool.FLAGS.extend(['-Wno-deprecated-declarations', '-Wno-unguarded-availability-new'])
    tool.PROJECT = metal
    if release_npu:
        tool.FLAGS.append("-DELDEN_NPU_RELEASE=1")
    if isolated:
        if simdgroup_trial:
            tool.FLAGS.append("-DELDEN_SIMDGROUP_TRIAL=1")
        if not reference:
            tool.FLAGS.append("-DELDEN_UNIFIED_TRACE=1")
        tool.FLAGS.extend(["-include", str(out / "prefix.h")])
        tool.PRINCIPAL = "_OBJC_CLASS_$_ExperimentTurnipMetalDevice"
    objects = tool.compile_units(vulkan, out / "obj")
    dest = out / ("refdriver" if reference else "trialdriver" if isolated else "TurnipMetal")
    tool.link(objects, [backend], out / "frameworks", dest, "-S")
    print(hashlib.sha256(dest.read_bytes()).hexdigest(), dest)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("root", "out", "vulkan", "backend"):
        parser.add_argument(key, type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--reference", action="store_true", help="isolated, no unified compute patch, for GPU comparisons")
    mode.add_argument("--candidate", action="store_true", help="build normal classes for offline packaging")
    mode.add_argument("--simdgroup-trial", action="store_true", help="isolated compute diagnostics only, unsafe for MPS")
    mode.add_argument("--release-npu", action="store_true", help="system driver with runtime opt-in and native GPU families")
    args = parser.parse_args()
    build(args.root.resolve(), args.out.resolve(), args.vulkan.resolve(), args.backend.resolve(), not (args.candidate or args.release_npu), args.reference, args.simdgroup_trial, args.release_npu)
