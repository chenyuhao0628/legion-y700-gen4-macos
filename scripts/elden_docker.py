# SPDX-License-Identifier: BSD-2-Clause-Patent
"""The optional factory files are separate from the stock OTA inputs.

Only full installs select them. The project volume never carries a guest
disk, private key or launcher, and no LaunchAgent is installed.
"""
from __future__ import annotations

import gzip
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import struct
import tempfile

if __package__:
    from . import elden_gunyah_kc as kc, verify_release as gate
else:
    import elden_gunyah_kc as kc
    import verify_release as gate

PREFIX = "factory-docker/"
DRIVER = "native-kexts/Sm8750Gunyah"
OTA_SUFFIX = "Contents/Resources/Toolkit/tools/EldenOta/elden-ota"
OTA_APPS = (("center", "EldenCenter.app"), ("toolbox", "EldenToolbox.app"))
ARCHIVE_UPDATERS = {f"{folder}/{app}/{OTA_SUFFIX}".casefold() for folder, app in OTA_APPS}
DATA_UPDATERS = {f"Applications/{app}/{OTA_SUFFIX}".casefold() for _, app in OTA_APPS}
OBJECTS = ("Sm8750Gunyah.o", "GunyahRm.o", "GunyahMachine.o", "NativeKextGlue.o")
FILE_MODES = {name: 0o755 for name in (
    "docker", "bin/docker", "bin/crane", "bin/erhai-virt", "bin/elden-docker", "bin/elden-init", "bin/spawn-guest")}
FILE_MODES.update({name: 0o644 for name in (
    "Image", "guest.ext4.gz", "bin/Docker-LICENSE", "bin/Docker-README.md", "bin/crane-LICENSE",
    "SOURCES.txt", "kernel.config")})
FILES = {"UniXNU.efi": "boot", DRIVER + ".json": "kernel", DRIVER + "/objects.json": "kernel",
         **{DRIVER + "/" + name: "kernel" for name in OBJECTS},
         **{"install/" + name: "userland" for name in FILE_MODES}}


def metadata(cfg, digests):
    spec = cfg["gunyah_experiment"]
    if set(digests) != set(FILES) or not all(isinstance(d, str) and re.fullmatch("[0-9a-f]{64}", d)
                                            for d in digests.values()):
        raise ValueError("Incomplete Docker factory file list or invalid digest")
    return dict(format=1, abi=spec["factory_abi"], engine=spec["docker_engine"], default_install=True,
                autostart=False, files=digests)


def enabled(cfg, manifest, profile, *, fresh, disabled=False):
    if "docker" not in manifest:
        return False  # Old dist or explicit --without-docker.
    spec = cfg.get("gunyah_experiment", {})
    entry = manifest["docker"]
    if (not isinstance(entry, dict) or not isinstance(entry.get("files"), dict)
            or profile != spec.get("base_profile") or manifest.get("profile") != profile
            or entry.get("default_install") is not True or entry.get("autostart") is not False
            or type(entry.get("format")) is not int or entry != metadata(cfg, entry["files"])):
        raise ValueError("Mismatched Docker payload, policy, engine or loader ABI")
    return fresh and not disabled and spec.get("factory_default") is True


def _sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def _mode(path):
    return FILE_MODES[path[8:]] if path.startswith("install/") else 0o644


def check_updater(data):
    """Reject standalone EFI/BOOT updaters in both the unified and legacy companion apps."""
    if (b"Installed Gunyah pair requires a paired update or restore" not in data
            or b"Gunyah requires a matched UniXNU.efi and BOOT.BIN transaction" not in data):
        raise ValueError("Rebuild EldenCenter or EldenToolbox with the matching elden-ota pair guards")


def check_seed(path):
    """The only publishable seed is an empty, unbooted 8 GiB ext4 image."""
    marks = [f"ELDEN-EMPTY-{kind}-v1".ljust(1024).encode() for kind in ("host", "client")]
    counts = [0, 0]
    with gzip.open(path, "rb") as src:
        previous = b""
        for i in range(8192):
            block = src.read(1 << 20)
            if len(block) != 1 << 20 or (i == 0 and block[1080:1082] != b"\x53\xef"):
                raise ValueError("Invalid Docker seed filesystem")
            if b"-----BEGIN OPENSSH PRIVATE KEY-----" in previous + block:
                raise ValueError("Docker seed contains a private SSH key")
            previous = block[-64:]
            for n, mark in enumerate(marks):
                at = block.find(mark)
                if at != -1:
                    if at % 4096 or block.find(mark, at + 1) != -1:
                        raise ValueError("Malformed Docker key slot")
                    counts[n] += 1
        if src.read(1) or counts != [1, 1]:
            raise ValueError("Docker seed is not a fresh keyless disk")


def add_to_archives(root, cfg, profile, groups):
    """Strict allowlist. Never recursively copy a developer's running instance."""
    root = Path(root)
    if not root.is_dir() or root.is_symlink():
        raise ValueError("Build the Docker factory bundle first, or specify --without-docker")
    found = set()
    for p in root.rglob("*"):
        if p.is_symlink() or not (p.is_dir() or p.is_file()):
            raise ValueError("Unsafe Docker bundle entry")
        if p.is_file():
            found.add(p.relative_to(root).as_posix())
    if found != set(FILES):
        raise ValueError("Unexpected or missing Docker files. Never package a provisioned instance.")
    vm = gate.factory_config(cfg, profile)["profiles"]["gunyah_vm"]
    issues, _ = gate.check_unixnu_efi(root / "UniXNU.efi", vm)
    if issues:
        raise ValueError(issues)
    check_seed(root / "install/guest.ext4.gz")
    for name, role in FILES.items():
        groups[role].append((PREFIX + name, root / name, _mode(name)))
    return metadata(cfg, {name: _sha(root / name) for name in FILES})


def _check_member(name, data, vm):
    ident = vm["gunyah_abi"].encode() + b"\0"
    if name == "UniXNU.efi":
        if not data.startswith(b"MZ") or gate.check_gunyah_abi(vm, data, name):
            raise ValueError("Invalid Docker factory EFI handoff")
    elif name == DRIVER + ".json":
        desc = json.loads(data)
        if desc.get("bundle") != kc.BUNDLE or desc.get("objects") != "/build/" + DRIVER + "/objects.json":
            raise ValueError("Invalid Sm8750Gunyah descriptor")
    elif name == DRIVER + "/objects.json":
        if json.loads(data) != ["/build/" + DRIVER + "/" + obj for obj in OBJECTS]:
            raise ValueError("Unexpected Gunyah object list")
    elif name.endswith(".o"):
        if len(data) < 32 or struct.unpack_from("<II", data) != (0xfeedfacf, 0x0100000c):
            raise ValueError("Expected ARM64 Gunyah object")
        if name.endswith("/Sm8750Gunyah.o") and (data.count(ident) != 1 or b"elden-gunyah-vm\0" not in data
                                                or data.count(b"elden-gunyah-") != 2):
            raise ValueError("Mismatched Docker VM driver")
    elif name == "install/bin/erhai-virt":
        kc.check_vmm(data, vm["gunyah_abi"])
    elif name == "install/Image" and data[56:60] != b"ARM\x64":
        raise ValueError("Expected arm64 Linux Image")
    elif name == "install/guest.ext4.gz" and not data.startswith(b"\x1f\x8b"):
        raise ValueError("Expected gzip Docker seed")
    elif name == "install/docker":
        if not data.startswith(b"#!/bin/sh") or any(flag not in data for flag in (b"vm-start", b"--memory", b"vm-reserve")):
            raise ValueError("Invalid or outdated Docker wrapper")
    elif _mode(name) == 0o755 and name.startswith("install/bin/"):
        if len(data) < 32 or struct.unpack_from("<II", data) != (0xfeedfacf, 0x0100000c):
            raise ValueError("Expected ARM64 Docker executable")
        if name == "install/bin/spawn-guest" and b"spawn-guest owner-uid 1024|2048" not in data:
            raise ValueError("Outdated spawn-guest helper with fixed memory")


def check_archive(cfg, manifest, role, archive):
    active = "docker" in manifest
    expected = {p for p, kind in FILES.items() if kind == role} if active else set()
    if active:
        enabled(cfg, manifest, manifest.get("profile"), fresh=True)
        vm = gate.factory_config(cfg, manifest["profile"])["profiles"]["gunyah_vm"]
    for item in archive.getmembers():
        path = PurePosixPath(item.name)
        if active and path.as_posix().casefold() in ARCHIVE_UPDATERS:
            if role != "userland" or not item.isfile() or not 0 < item.size <= 8 << 20:
                raise ValueError("Invalid elden-ota archive member")
            with archive.extractfile(item) as stream:
                check_updater(stream.read())
        if not path.parts or path.parts[0].casefold() != PREFIX[:-1]:
            continue
        name = item.name.removeprefix(PREFIX)
        if (name not in expected or not item.isfile() or item.mode != _mode(name) or not 0 < item.size <= 256 << 20):
            raise ValueError("Unexpected, duplicate or unsafe Docker archive entry")
        expected.remove(name)
        with archive.extractfile(item) as stream:
            data = stream.read()
        if hashlib.sha256(data).hexdigest() != manifest["docker"]["files"][name]:
            raise ValueError("Docker component digest mismatch: " + name)
        _check_member(name, data, vm)
    if expected:
        raise ValueError("Missing Docker factory files in " + role)


def activate(cfg, out, profile, mods, *, fresh, disabled=False):
    """Select the matched EFI/driver from a verified, hydrated prebuilt."""
    if not fresh:
        return False
    manifest = json.loads((out / "prebuilt-manifest.json").read_text())
    if not enabled(cfg, manifest, profile, fresh=fresh, disabled=disabled):
        if fresh and not disabled and "docker" not in manifest:
            print("This release has no Docker bundle. Using its original boot pair.")
        return False
    root = out / PREFIX
    if root.is_symlink() or "Sm8750Gunyah" in mods or set(mods) != set(cfg["profiles"][profile]["modules"]):
        raise ValueError("Unexpected base profile for Docker")
    for name in FILES:
        src = root / name
        if (not src.is_file() or src.is_symlink() or not src.resolve().is_relative_to(root.resolve())
                or _sha(src) != manifest["docker"]["files"][name]):
            raise ValueError("Stale hydrated Docker input: " + name)
    vm = gate.factory_config(cfg, profile)["profiles"]["gunyah_vm"]
    issues, _ = gate.check_unixnu_efi(root / "UniXNU.efi", vm)
    if issues:
        raise ValueError(issues)
    for name, role in FILES.items():
        if role == "userland":
            continue
        dest = out / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        if dest.is_symlink() or not dest.resolve().is_relative_to(out.resolve()):
            raise ValueError("Unsafe hydrated Docker target")
        with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as tmp:
            with (root / name).open("rb") as source:
                shutil.copyfileobj(source, tmp)
        os.replace(tmp.name, dest)
    mods.append("Sm8750Gunyah")
    print("Fresh install: native Gunyah VM driver and Docker Engine (manual start only).")
    return True


def append_data(files, out):
    dest = "Library/EldenDocker"
    entry = "usr/local/bin/docker"
    for item in files:
        path = PurePosixPath(item["path"].casefold())
        if path.as_posix() in DATA_UPDATERS:
            if "link" in item or not item.get("source"):
                raise ValueError("Expected the guarded elden-ota executable")
            check_updater(Path(item["source"]).read_bytes())
        if any(path.is_relative_to(p.casefold()) or PurePosixPath(p.casefold()).is_relative_to(path)
               for p in (dest, entry)):
            raise ValueError("Docker Data recipe collision")
    for name, mode in FILE_MODES.items():
        files.append(dict(source=str((out / PREFIX / "install" / name).resolve()),
                          path=dest + "/" + name, volume="Data", mode=mode))
    files.append(dict(path=entry, link="/" + dest + "/docker", volume="Data"))


def link_env(env, out, root):
    """Give collection.py the extra copyright descriptor without editing upstream."""
    overlay = Path(tempfile.mkdtemp(dir=out, prefix=".docker-board-"))
    board = overlay / "boards/elden"
    shutil.copytree(root / "boards/elden", board)
    metadata_dir = overlay / "drivers/board/erhai"
    metadata_dir.mkdir(parents=True)
    shutil.copyfile(out / (DRIVER + ".json"), metadata_dir / "Sm8750Gunyah.json")
    env.pop("ELDEN_ALLOW_HAZARD", None)
    env["BOARD_DIR"] = str(board.resolve())


def verify_link(upstream, out):
    return kc.verify(upstream, out, "vm")
