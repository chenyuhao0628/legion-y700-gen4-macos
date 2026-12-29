#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Offline TB322FC relink. Accept a local, matching prebuilt assembly, never install it."""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tomllib

ROOT = Path(__file__).resolve().parents[3]
KC = "kernelcollection-persistent.bin"
PROFILE = "gpu_touch_wifi_usb_v017_dpuflip"
SDK = Path("/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk")
HID = {  # apple-oss-distributions/IOHIDFamily 777ccd9698845aadf711e32d843c8c9b777431d9
    "IOHIDEventServiceKeys_Private.h": "f9e49bef394b9b1adaa72faf35fe50eb2099d0f5183ebee33c732bc107bbbed2",
    "IOHIDPrivateKeys.h": "bce56d04f39b441a33315bf6d8a459d29e9dd81b8c80454a3e5b5ca732ba3823",
    "IOHIDTimeSyncKeys.h": "2a550f641fca3e0916cd91ca5bb79c5458c3e003635b4c7a1e1530be5715ef9d",
}


def bundle(original, reference, candidate):
    if len(original) < 1040:
        raise ValueError("short Darwin bundle")
    sizes = struct.unpack_from("<4I", original)
    if sum(sizes) + 1040 != len(original) or sizes[0] != len(reference):
        raise ValueError("invalid bundle spans")
    if original[1040:1040+len(reference)] != reference:
        raise ValueError("control link did not reproduce the installed kernel collection")
    if len(candidate) != len(reference) or candidate[:4] != b"\xcf\xfa\xed\xfe":
        raise ValueError("unexpected collection layout")
    return original[:1040] + candidate + original[1040+len(reference):]


def compile_objects(tree, hid, dest):
    drivers = tree / "drivers"
    soc = drivers / "soc"
    sensors = soc / "sensors/Sm8750Sensors"
    power = soc / "power/Sm8750Power"
    inc = dest / "inc"
    folder = inc / "IOKit/hid"
    folder.mkdir(parents=True)
    for file, digest in HID.items():
        data = (hid / "IOHIDFamily" / file).read_bytes()
        if sha256(data).hexdigest() != digest:
            raise ValueError("wrong IOHID header " + file)
        (folder / file).write_bytes(data)
    subprocess.run([sys.executable, sensors.parent/"board-header.py", tree/"boards/elden/board.toml",
                    inc/"ErhaiSensorsBoard.h"], check=True)
    # The public SDK omits typed kernel allocators. Use the corresponding zeroed
    # general heap for the two pointer-bearing structs, paired with IOFree.
    (inc/"sdk.h").write_text('''#include <IOKit/IOLib.h>
#include <kern/thread.h>
#include <IOKit/hid/IOHIDEvent.h>
extern "C" kern_return_t clear_wait(thread_t, wait_result_t);
#ifndef IOMallocType
#define IOMallocType(T) static_cast<T *>(IOMallocZero(sizeof(T)))
#define IOFreeType(p,T) IOFree(p,sizeof(T))
#endif
''')
    resource = subprocess.check_output(["xcrun","clang","-print-resource-dir"], text=True).strip()
    common = ["-isysroot",SDK,"-target","arm64e-apple-macosx26.5","-Os","-mkernel",
              "-fstack-protector-strong","-ffreestanding","-nostdinc","-DKERNEL","-DKERNEL_EXTENSION",
              "-D__APPLE_API_PRIVATE","-D__APPLE_API_UNSTABLE","-Wall","-Wextra","-Werror",
              "-Wno-unused-parameter","-Wno-deprecated-declarations","-Wno-missing-designated-field-initializers",
              "-Wno-deprecated-enum-enum-conversion","-isystem",SDK/"System/Library/Frameworks/Kernel.framework/Headers",
              "-isystem",resource+"/include","-I"+str(inc),"-I"+str(sensors),"-I"+str(sensors/"../Sm8750Rotate"),
              "-I"+str(power)]
    common += ["-I"+str(drivers/"common"/item) for item in ("include","smmu","log","fat","mdt","scm","hid")]
    # The stock GPU kext owns an inline A830Dcvs. Keep its arm64e layout: the
    # two AB fields occupy alignment holes in v1, and require no new provider.
    gpu = soc / "gpu/Sm8750Gpu/adreno830"
    (inc/"dcvs.h").write_text('#include "A830Dcvs.h"\n'
                              'static_assert(sizeof(A830Dcvs)==968 && alignof(A830Dcvs)==8,"v1 DCVS ABI");\n')
    srcs = [gpu/"A830Dcvs.cpp", sensors/"Sm8750Sensors.cpp", sensors/"SensorsPolicy.c", sensors/"SensorsRpc.c"]
    if (power/"CdspProbe.cpp").exists():
        srcs += [power/"CdspProbe.cpp",drivers/"common/scm/Sm8750Scm.c"]
    for src in srcs:
        cpp = src.suffix == ".cpp"
        flags = (["-std=c++17","-fno-exceptions","-fno-rtti","-fno-c++-static-destructors"] if cpp else ["-std=gnu11"])
        if src.parent == gpu:
            flags += ["-mgeneral-regs-only", "-include",inc/"dcvs.h"]
            flags += ["-I"+str(path) for path in (gpu, gpu/"platform/sm8750", gpu.parent/"board",
                                                   soc/"gpu", soc/"frametrace")]
        elif src.parent == sensors:
            flags += ["-UTARGET_OS_OSX","-DTARGET_OS_OSX=1"]
            if cpp:
                flags += ["-include",inc/"sdk.h"]
        elif cpp:
            flags += ["-mgeneral-regs-only"]
        subprocess.run(["xcrun","clang++" if cpp else "clang",*common,*flags,"-c",src,"-o",dest/(src.stem+".o")],check=True)


def check_slots(old, new, caps):
    def slots(path):
        raw = subprocess.check_output(["otool","-rv",path], text=True)
        return [(int(o,16),s) for o,s in re.findall(r"^([0-9a-f]+) .*? AUTH +False +(\S+)$",raw,re.M)]
    original = slots(old)
    if len(original) != 686:
        raise ValueError("unrecognized sensor ABI")
    got = slots(new)
    # Adding a client can prepend its own table to the relocation listing.
    if caps:
        original = [(o, s.replace("__ZN9IOService13newUserClient","__ZN13Sm8750Sensors13newUserClient")
                     if o == 0x1320 else s) for o,s in original]
    if got[-len(original):] != original:
        raise ValueError("unexpected sensor virtual method or callback layout")


def install_objects(out, objects):
    native = out/"native-kexts"
    caps = (objects/"CdspProbe.o").is_file()
    check_slots(native/"Sm8750Sensors/Sm8750Sensors.o", objects/"Sm8750Sensors.o", caps)
    for obj in objects.glob("*.o"):
        if obj.name == "A830Dcvs.o":
            # The linker consumes coalesced/objects.json. A830Dcvs has no
            # redirected weak definition on this baseline, so both must match.
            gpu = native/"Sm8750Gpu"
            if (gpu/obj.name).read_bytes() != (gpu/"coalesced"/obj.name).read_bytes():
                raise ValueError("unexpected coalescing of the DCVS object")
            for directory in (gpu, gpu/"coalesced"):
                shutil.copyfile(obj, directory/obj.name)
            continue
        target = "Sm8750Sensors" if obj.stem.startswith(("Sensors","Sm8750Sensors")) else "ErhaiAdsp"
        shutil.copyfile(obj,native/target/obj.name)
    if caps:
        listing = native/"ErhaiAdsp/objects.json"
        paths = json.loads(listing.read_text())
        if any(Path(path).name == "CdspProbe.o" for path in paths):
            raise ValueError("already contains CDSP objects")
        paths.append("/build/native-kexts/ErhaiAdsp/CdspProbe.o")
        listing.write_text(json.dumps(paths))
        spec = native/"ErhaiAdsp.json"
        config = json.loads(spec.read_text())
        config["libraries"]["org.erhai.driver.ARMPlatformStandIn"] = "1.0.0"
        spec.write_text(json.dumps(config))


def build(a):
    base = a.assembly.resolve()
    tree, out = a.tree.resolve(), a.output.resolve()
    if out.exists() or out.is_relative_to(base) or out.is_relative_to(tree):
        raise ValueError("use a new output directory outside both inputs")
    boot = base/"release/BOOT.BIN"
    old = boot.read_bytes()
    if sha256(old).hexdigest() != a.installed_sha:
        raise ValueError("baseline differs from device digest")
    out.mkdir(parents=True)
    for name in ("persistent-kexts","native-kexts"):
        shutil.copytree(base/"out"/name, out/name)
    for name in ("builder","driver-inputs"):
        (out/name).symlink_to(base/"out"/name,target_is_directory=True)
    modules = tomllib.loads((ROOT/"boards/elden/modules.toml").read_text())["modules"]
    env = dict(os.environ, ERHAI_BOARD="elden", ELDEN_MODULES=",".join(modules),
               ELDEN_AUDIO_AW88461="1", PYTHONDONTWRITEBYTECODE="1")
    env.pop("ELDEN_ALLOW_HAZARD",None)

    def link():
        subprocess.run([sys.executable,tree/"tools/build-support/collection.py",out,"--persistent-data"],
                       cwd=tree,check=True,env=env)
        return (out/KC).read_bytes()

    def verify(path):
        subprocess.run([sys.executable,ROOT/"scripts/verify_release.py","--boot-bin",path,"--config",a.config,
                        "--profile",PROFILE,"--diff-against",boot],check=True)

    verify(boot)
    reference = link()
    bundle(old,reference,reference)
    print("PASS control kernel reproduces BOOT.BIN",flush=True)
    objects = out/"changed"
    objects.mkdir()
    compile_objects(tree,a.hid,objects)
    install_objects(out, objects)
    linked = link()
    if linked == reference:
        raise ValueError("unexpected unmodified kernel")
    contents = bundle(old,reference,linked)
    candidate = out/"candidate.bin"
    candidate.write_bytes(contents)
    verify(candidate)
    candidate.rename(out/"BOOT.BIN")
    print("PASS",sha256(contents).hexdigest(),out/"BOOT.BIN")


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("tree",type=Path,help="stage.py output")
    p.add_argument("assembly",type=Path,help="local mac-work with out/ and release/")
    p.add_argument("hid",type=Path,help="Apple IOHIDFamily checkout")
    p.add_argument("installed_sha",help="original full BOOT.BIN SHA-256 from elden-ota status")
    p.add_argument("output",type=Path)
    p.add_argument("--config",type=Path,default=ROOT/"config/elden_config.toml")
    build(p.parse_args())
