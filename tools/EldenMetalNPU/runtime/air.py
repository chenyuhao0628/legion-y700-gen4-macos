# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Build the matching TurnipMetal AIR plug-in on macOS from pinned sources."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess

from . import driver

HERE = Path(__file__).resolve().parent
COMPILER = "627778903c55a500865a1a6eb077d0a44bb42015fb0b53eb428068b821c418e7"
LLVM = ("BitReader", "ScalarOpts", "TransformUtils", "Analysis", "ProfileData",
        "Core", "Remarks", "BitstreamReader", "BinaryFormat", "TargetParser",
        "Support", "Demangle")


def stage(root, work):
    if driver.tree_digest(root / "compiler") != COMPILER:
        raise ValueError("need compiler sources for TurnipMetal " + driver.PIN)
    if work.exists() or work.is_relative_to(root):
        raise ValueError("use a fresh external compiler directory")
    for name, digest in driver.HEADERS.items():
        if hashlib.sha256((root / name).read_bytes()).hexdigest() != digest:
            raise ValueError("unexpected ABI header " + name)
    shutil.copytree(root / "compiler", work / "compiler")
    for name in driver.HEADERS:
        shutil.copyfile(root / name, work / name)
    subprocess.run(["git", "apply", "--no-index", "--whitespace=error", HERE / "compiler.patch"],
                   cwd=work, check=True, env={**os.environ, "GIT_CEILING_DIRECTORIES": str(work.parent)})


def toolchain(backend, llvm):
    config = (llvm / "build/include/llvm/Config/llvm-config.h").read_text()
    defines = dict(re.findall(r"^#define LLVM_VERSION_(MAJOR|MINOR|PATCH) (\d+)$", config, re.M))
    if tuple(defines.get(k) for k in ("MAJOR", "MINOR", "PATCH")) != ("21", "1", "8"):
        raise ValueError("expected the pinned LLVM 21.1.8 build")
    flags = (backend / "flags").read_text().splitlines()
    if not flags or any(not f.startswith(("-isystem", "-D")) for f in flags):
        raise ValueError("unexpected Turnip compiler flags")
    libraries = [backend / "libturnip.a", *(llvm / f"build/lib/libLLVM{name}.a" for name in LLVM)]
    for lib in libraries:
        if not lib.is_file():
            raise ValueError(f"missing arm64e compiler archive {lib}")
    return flags, libraries


def install(root, work, backend, llvm, resources):
    flags, libraries = toolchain(backend, llvm)
    stage(root, work)
    sdk = subprocess.check_output(["xcrun", "--show-sdk-path"], text=True).strip()
    flags.extend(["-target", "arm64e-apple-macos26.0", "-isysroot", sdk, "-fstack-protector-strong",
                  "-std=c++20", "-O2", "-fno-rtti", "-fvisibility=hidden", "-Wall",
                  "-Wno-deprecated-declarations", "-Wno-unguarded-availability-new",
                  "-isystem" + str(llvm / "llvm/include"), "-isystem" + str(llvm / "build/include")])

    def compile_one(src):
        obj = work / (src.stem + ".o")
        subprocess.run(["xcrun", "clang++", *flags, "-c", src, "-o", obj], check=True)
        return obj

    with ThreadPoolExecutor(4) as pool:
        objects = list(pool.map(compile_one, sorted((work / "compiler").glob("*.cpp"))))
    lib = resources / "libAdrenoCompiler.dylib"
    identity = resources / "compiler.identity"
    if not lib.is_file() or not identity.is_file() or lib.is_symlink() or identity.is_symlink():
        raise ValueError("unexpected Metal compiler bundle layout")
    subprocess.run(["ld", "-dylib", "-arch", "arm64e", "-platform_version", "macos", "26.0", "27.0",
                    "-syslibroot", sdk, "-dead_strip", "-S", "-x", "-install_name", "@rpath/" + lib.name,
                    "-exported_symbol", "_MTLCompiler*", "-o", lib, *objects, *libraries,
                    "-lc++", "-lz", "-lSystem"], check=True)
    subprocess.run(["codesign", "-fs", "-", lib], check=True)
    subprocess.run(["codesign", "--verify", "--strict", lib], check=True)
    # The Metal compiler service uses this identity to invalidate cached shaders.
    identity.write_bytes(hashlib.sha256(lib.read_bytes() + (work / "shader_abi.h").read_bytes()).digest())
