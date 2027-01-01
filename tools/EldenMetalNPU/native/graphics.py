# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Rebuild the GPU in a hydrated Elden 1.1 prebuilt when packaging TurnipMetal 1.2 on macOS."""
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys

# Order matters for weak symbol selection. The source list comes from the
# Elden base's tools/build-support/drivers.py graphics() + NativeKextGlue.
OBJECT_LIST = "406742038f1cfe62e45686a214bed6916ceb98174a8aa059d746ff2ab041cf90"
KERNEL = "1c81a77f445fb0ef06e22140ecc8f6fc5df575a6aecbd1cbdd588e9c96f60100"
# These units are unchanged and don't depend on the changed private GPU structures.
# Keep the original cache maintenance code, board firmware pins and kext entry points.
KEEP = {"GpuCache.o", "VendorFirmware.o", "NativeKextGlue.o"}


def object_list(gpu):
    listing = json.loads((gpu / "objects.json").read_text())
    if sha256("\n".join(listing).encode()).hexdigest() != OBJECT_LIST:
        raise ValueError("unexpected Sm8750Gpu object order or source set")
    objects = [gpu / Path(name).name for name in listing]
    if any(f.is_symlink() or not f.is_file() for f in objects):
        raise ValueError("incomplete Sm8750Gpu base")
    return objects


def sdk_headers(headers, work):
    # SDK copies omit private declarations that are in the kernel used by
    # the pinned board. No new virtual methods or fields. Only the temporary
    # include directory for this build sees these declarations.
    user = Path("IOKit/IOUserClient.h")
    text = (headers / user).read_text()
    anchor = "OSDeclareAbstractStructorsWithDispatch(IOUserClient);"
    if text.count(anchor) != 1 or "copyObjectForPortNameInTask" in text:
        raise ValueError("unexpected IOUserClient SDK header")
    (work / user).parent.mkdir()
    (work / user).write_text(text.replace(anchor, anchor + """
protected:
    static IOReturn copyObjectForPortNameInTask(task_t, mach_port_name_t, OSObject **);
    static IOReturn copyPortNameForObjectInTask(task_t, OSObject *, mach_port_name_t *);
"""))
    (work / "gpu-sdk.h").write_text("""#include <IOKit/IOLib.h>
#include <kern/thread.h>
extern "C" kern_return_t clear_wait(thread_t, wait_result_t);
extern "C" void delay_for_interval(uint32_t, uint32_t);
""")


def rebuild(tree, turnip, out, work):
    from runtime.driver import tree_digest

    core = turnip / "kernel"
    if tree_digest(core) != KERNEL:
        raise ValueError("expected the matching TurnipMetal 1.2 kernel")
    gpu = out / "native-kexts/Sm8750Gpu"
    objects = object_list(gpu)
    drivers = tree / "drivers"
    soc = drivers / "soc/gpu"
    a = soc / "Sm8750Gpu/adreno830"
    common = drivers / "common"
    folders = [core, core / "ArmSmmu4K", a, a / "platform/sm8750", soc / "Sm8750Gpu/board",
               soc / "Sm8750Gpu/kits/AdrenoPM4", common / "scm"]
    sources = {}
    for folder in folders:
        for src in folder.iterdir():
            if src.suffix in (".c", ".cpp"):
                if src.stem in sources:
                    raise ValueError("ambiguous GPU source " + src.name)
                sources[src.stem] = src

    work.mkdir()
    sdk = Path(subprocess.check_output(["xcrun", "--show-sdk-path"], text=True).strip())
    headers = sdk / "System/Library/Frameworks/Kernel.framework/Headers"
    sdk_headers(headers, work)
    resource = subprocess.check_output(["xcrun", "clang", "-print-resource-dir"], text=True).strip()
    includes = [work, turnip, *folders, soc, drivers / "board/erhai/gpu", drivers / "soc/frametrace",
                *(common / name for name in ("include", "irq", "smmu", "mdt", "fat", "rpmh", "hid", "log"))]
    flags = ["-isysroot", sdk, "-target", "arm64e-apple-macos27.0", "-Os", "-mkernel",
             "-ffreestanding", "-fstack-protector-strong", "-nostdinc", "-DKERNEL", "-DKERNEL_EXTENSION",
             "-D__APPLE_API_PRIVATE", "-D__APPLE_API_UNSTABLE", '-DSM8750_KEXT_NAME="Gpu"',
             "-Wframe-larger-than=2048", "-Werror", "-Wno-deprecated-declarations",
             "-Wno-deprecated-enum-enum-conversion", "-Wno-missing-designated-field-initializers",
             "-isystem", headers, "-isystem", resource + "/include", *["-I" + str(x) for x in includes]]

    def compile_object(obj):
        src = sources[obj.stem]
        extra = ["-include", work / "gpu-sdk.h", "-std=c++20", "-fno-rtti", "-fno-exceptions"]
        subprocess.run(["xcrun", "clang", *flags, *(extra if src.suffix == ".cpp" else []),
                        "-c", src, "-o", obj], check=True)

    with ThreadPoolExecutor(4) as pool:
        list(pool.map(compile_object, [f for f in objects if f.name not in KEEP]))
    listing = work / "objects.json"
    listing.write_text(json.dumps([str(f.resolve()) for f in objects]))
    dest = gpu / "coalesced"
    subprocess.run([sys.executable, tree / "tools/build-support/coalesce-weak.py", listing, dest], check=True)
    # The archive is relocatable. Do not retain build-host paths in the KC manifest.
    names = ["/build/native-kexts/Sm8750Gpu/coalesced/" + f.name for f in objects]
    (dest / "objects.json").write_text(json.dumps(names, indent=1) + "\n")
