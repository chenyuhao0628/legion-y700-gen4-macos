#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Assemble the offline toolbox and fingerprint each installable payload."""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

# The first entry is the installed executable. Include sidecars in the revision,
# so daemon-only fixes are visible even when the app's Info.plist is unchanged.
PAYLOADS = {
    "status": ("EldenStatus", "EldenStatus.app/Contents/MacOS/EldenStatus",
               "EldenStatus.app/Contents/Helpers/elden-pad-worker",
               "EldenStatus.app/Contents/Helpers/elden-kbd-worker",
               "elden-refreshd", "elden-npud", "elden-shader-warmup",
               "org.elden.refreshd.plist", "org.elden.npud.plist"),
    "keyboard": ("EldenKeyboard", "EldenKeyboard.app/Contents/MacOS/EldenKeyboard",
                 "EldenKeyboard.app/Contents/Resources/Pinyin.txt"),
    "unlock": ("EldenUnlock", "EldenUnlock.app/Contents/MacOS/EldenUnlock",
               "EldenUnlockPlugin.bundle/Contents/MacOS/EldenUnlockPlugin",
               "EldenAdmin.bundle/Contents/MacOS/EldenAdmin", "pam_elden.so",
               "elden-unlockd", "elden-unlock-ctl", "restore_authdb.sh", "org.elden.unlockd.plist"),
    "powerkey": ("EldenPowerKeySleep", "elden-powerkey-sleep", "org.elden.powerkey-sleep.plist"),
    "ota": ("EldenOta", "elden-ota", "elden-self-update.py", "org.elden.boot-healthy.plist"),
    "haptics": ("EldenHaptics", "elden-haptic"),
}


def fingerprint(root: Path) -> str:
    digest = hashlib.sha256()
    for path in sorted(root.rglob("*")):
        if path.is_file():
            digest.update(path.relative_to(root).as_posix().encode() + b"\0")
            digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def prepare_face(face: Path) -> None:
    # The arm64 wheel embeds CI __FILE__ strings. Only change the staged copy,
    # preserving byte offsets, then exercise the signed library with its models.
    library = face / "libonnxruntime.1.24.4.dylib"
    original = library.read_bytes()
    sanitized = re.sub(rb"/Users/[\w.-]+/vss/", lambda m: b"/build/ci".ljust(len(m[0]), b"/"), original)
    if sanitized != original:
        library.write_bytes(sanitized)
        subprocess.run(["codesign", "--force", "--sign", os.getenv("ELDEN_CODESIGN_ID") or "-", library], check=True)
    subprocess.run(["codesign", "--verify", "--strict", library], check=True)
    subprocess.run([face / "elden-face", "--self-test"], check=True)


def bundle_runtime(stage: Path) -> None:
    # Older installs can have only the /usr/bin/python3 Command Line Tools stub.
    sys.path.insert(0, str(stage / "scripts"))
    import elden_runtime

    ota = stage / "tools/EldenOta"
    archive = elden_runtime.ensure_runtime_archive(arch="arm64")
    shutil.copyfile(archive, ota / "runtime.tar.gz")
    digest = elden_runtime.PBS_SPECS["arm64"]["sha256"]
    (ota / "runtime.sha256").write_text(f"{digest}  runtime.tar.gz\n")


def helper_digests(payload: Path) -> dict[str, dict[str, str]]:
    # Only track readable installed files. Login agents are optional and
    # the private unlock directory belongs to the daemon.
    result = {}
    for code, (directory, *required) in PAYLOADS.items():
        for name in required[1:]:
            if name.endswith(".plist") or name in ("elden-unlockd", "restore_authdb.sh", "elden-self-update.py"):
                continue
            if ".app/" in name:
                target = "Applications/" + name
            elif ".bundle/" in name:
                target = "Library/Security/SecurityAgentPlugins/" + name
            elif name == "pam_elden.so":
                target = "Library/Security/EldenUnlock/" + name
            else:
                target = "usr/local/bin/" + name
            path = payload / "tools" / directory / name
            result.setdefault(code, {})[target] = hashlib.sha256(path.read_bytes()).hexdigest()

    wrapper = payload / "scripts/elden-self-update.sh"
    result["ota"] = {"usr/local/bin/elden-self-update": hashlib.sha256(wrapper.read_bytes()).hexdigest()}
    for raw_rel in (payload / "scripts/elden-ota-files.txt").read_text().splitlines():
        rel = raw_rel.strip()
        if not rel or rel.startswith("#"):
            continue
        src = payload / rel
        if not src.exists():
            raise FileNotFoundError(f"ota manifest entry missing from embedded Toolkit: {rel}")
        for path in sorted(src.rglob("*")) if src.is_dir() else [src]:
            if path.is_file():
                target = "opt/elden/repo/" + path.relative_to(payload).as_posix()
                result["ota"][target] = hashlib.sha256(path.read_bytes()).hexdigest()
    return result


def embed(stage: Path, version: str) -> None:
    tools = stage / "tools"
    face = tools / "EldenUnlock/Face"
    if face.is_dir():
        prepare_face(face)
    app = tools / "EldenToolbox/EldenToolbox.app"
    payload = app / "Contents/Resources/Toolkit"
    (payload / "tools").mkdir(parents=True)
    shutil.copy2(tools / "install_elden_toolkit.sh", payload / "tools")
    if (tools / "elden_codesign.sh").is_file():
        shutil.copy2(tools / "elden_codesign.sh", payload / "tools")
    revisions = {}
    executables = {}
    for code, (directory, *required) in PAYLOADS.items():
        src = tools / directory
        for name in required:
            if not (src / name).is_file():
                raise FileNotFoundError(f"{code}: missing {directory}/{name}")
        shutil.copytree(src, payload / "tools" / directory)
        executables[code] = hashlib.sha256((src / required[0]).read_bytes()).hexdigest()
        revisions[code] = fingerprint(src)

    files = "scripts/elden-ota-files.txt"
    ota_entries = [
        line.strip()
        for line in (stage / files).read_text().splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    for rel in [files, "scripts/elden-install-runtime.sh", "scripts/elden-self-update.sh", *ota_entries]:
        src, dst = stage / rel, payload / rel
        if not src.exists():
            raise FileNotFoundError(f"ota manifest entry missing in stage: {rel}")
        if dst.exists():
            continue
        dst.parent.mkdir(parents=True, exist_ok=True)
        if src.is_dir():
            shutil.copytree(src, dst)
        else:
            shutil.copy2(src, dst)
    ota_parts = [revisions["ota"], hashlib.sha256((payload / "elden.py").read_bytes()).hexdigest()]
    ota_parts.extend(fingerprint(payload / sub) for sub in ("scripts", "boards", "patches", "config"))
    for rel in sorted(ota_entries):
        if rel.startswith("tools/") and not rel.startswith("tools/EldenOta/"):
            entry_path = payload / rel
            if entry_path.is_dir():
                ota_parts.append(fingerprint(entry_path))
            else:
                ota_parts.append(hashlib.sha256(entry_path.read_bytes()).hexdigest())
    revisions["ota"] = hashlib.sha256("".join(ota_parts).encode()).hexdigest()
    # Do this before adding the catalog and final signature to avoid self-reference.
    center_app = tools / "EldenCenter/EldenCenter.app"
    if (center_app / "Contents/MacOS/EldenCenter").is_file():
        center_payload = center_app / "Contents/Resources/Toolkit"
        if center_payload.exists():
            shutil.rmtree(center_payload)
        # Embed a clean EldenCenter.app (without nested Toolkit) inside legacy EldenToolbox.app so
        # offline alignment from legacy EldenToolbox.app still migrates into EldenCenter.app instead
        # of deploying 5 legacy split apps.
        tb_embedded_center = payload / "tools/EldenCenter/EldenCenter.app"
        if tb_embedded_center.exists():
            shutil.rmtree(tb_embedded_center)
        tb_embedded_center.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(center_app, tb_embedded_center, symlinks=True)
        revisions["toolbox"] = fingerprint(app)

        # Copy toolkit payload into EldenCenter.app without duplicating tools/EldenCenter inside itself.
        shutil.copytree(
            payload,
            center_payload,
            symlinks=True,
            ignore=lambda directory, names: ["EldenCenter"] if Path(directory) == payload / "tools" else [],
        )
        revisions["center"] = fingerprint(center_app)
        executables["center"] = hashlib.sha256((center_app / "Contents/MacOS/EldenCenter").read_bytes()).hexdigest()
    else:
        revisions["toolbox"] = fingerprint(app)
    catalog = json.dumps({"tag": version, "built": int(time.time()), "revisions": revisions,
                          "executables": executables, "helpers": helper_digests(payload)},
                         sort_keys=True, separators=(",", ":")) + "\n"
    (tools / "components.json").write_text(catalog)
    (payload / "tools/components.json").write_text(catalog)
    if (center_app / "Contents/Resources/Toolkit/tools").is_dir():
        (center_app / "Contents/Resources/Toolkit/tools/components.json").write_text(catalog)


if __name__ == "__main__":
    bundle_runtime(Path(sys.argv[1]))
    embed(Path(sys.argv[1]), sys.argv[2])
