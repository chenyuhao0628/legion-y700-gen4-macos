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
PIN = "20f51840c8c2849e208c6e60def9065c5ec51d14"
BUILDER = "35a2ce14aaa86a1d72f2a2750b7c6494a2a433d8690ea05d567b0ac55cc6d2f7"
SOURCE = {'driver': 'e493fb29d42ed654632c853d0ce9c3acb9ddbffb37e6aaa18f53806ca10de334', 'backend': 'a6d5d815d406d86432aa4fc0d8ea3d6fe70665b639a826cedfcd5ace2b6d4f51'}
HEADERS = {'gpu_abi.h': '9b728dd731afaec5b3227cf357efe9eee04835a94e219fe732af1a2a4135f363', 'shader_abi.h': '8dc1f876544a8a1f8ebdd797eb4c9e22ef0210678874d245197a4fe775f34cfd', 'nir_commands.h': '68d44f780cf0837738a09ef4f93355b7eb9fdc14f7a73791e5c2296133aab825', 'SurfacePixels.h': '5c26b46faf4d4eeaa64c8fe8e3e30971a2ac5223f2a957801bfb8cce5ca73680'}

def tree_digest(root):
    digest = hashlib.sha256()
    for path in sorted(root.rglob("*")):
        if path.is_symlink():
            raise ValueError("unexpected driver symlink")
        if path.is_file():
            digest.update(path.relative_to(root).as_posix().encode() + bytes(1))
            digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def stage(root, out, isolated=True, reference=False, trial=False, profile_gpu=False):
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
        files = (
            "native/ProbeABI.h", "runtime/BandQueue.inc", "runtime/BatchGPU.inc",
            "runtime/BatchQueue.inc", "runtime/Dma.h", "runtime/Graph.h",
            "runtime/Hybrid.inc", "runtime/Layers.inc", "runtime/NativeGrid.h",
            "runtime/PanelGPU.inc", "runtime/Planes.h", "runtime/Queue.inc",
            "runtime/SharedArena.h", "runtime/Stream.h", "runtime/Transport.h",
            "runtime/Unified.h", "runtime/Vector.inc", "runtime/VectorGPU.inc",
            "runtime/VectorQueue.inc", "runtime/Wave.h",
        )
        if profile_gpu:
            files += ("runtime/IR3Stats.h", "runtime/GPUProfile.h")
        for path in files:
            dest = driver / "elden" / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(HERE.parent / path, dest)
    if not isolated:
        return metal
    # Use the already installed matching compiler. Keep both driver class sets distinct.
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


def build(root, out, vulkan, backend, isolated=True, reference=False, simdgroup_trial=False, release_npu=False, profile_gpu=False):
    if profile_gpu and (not isolated or not release_npu):
        raise ValueError("GPU counters require an isolated comparison build")
    if release_npu and (simdgroup_trial or reference):
        raise ValueError("release cannot advertise trial capabilities")
    if simdgroup_trial and (reference or not isolated):
        raise ValueError("experimental family is restricted to isolated trials")
    builder = root / "tools/metal_driver.py"
    if hashlib.sha256(builder.read_bytes()).hexdigest() != BUILDER:
        raise ValueError("unexpected upstream build helper")
    metal = stage(root, out, isolated, reference, simdgroup_trial or release_npu, profile_gpu)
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
        if release_npu:
            tool.FLAGS.append("-DELDEN_ISOLATED_COMPARE=1")
        if simdgroup_trial:
            tool.FLAGS.append("-DELDEN_SIMDGROUP_TRIAL=1")
        if profile_gpu:
            tool.FLAGS.append("-DELDEN_GPU_PROFILE=1")
        elif not reference:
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
    mode.add_argument("--compare-npu", action="store_true", help="isolated A/B build with fixed compute capabilities")
    mode.add_argument("--profile-gpu", action="store_true", help="isolated GPU-only driver with opt-in IR3 and dispatch samples")
    args = parser.parse_args()
    build(args.root.resolve(), args.out.resolve(), args.vulkan.resolve(), args.backend.resolve(),
          isolated=not (args.candidate or args.release_npu), reference=args.reference,
          simdgroup_trial=args.simdgroup_trial, profile_gpu=args.profile_gpu,
          release_npu=args.release_npu or args.compare_npu or args.profile_gpu)
