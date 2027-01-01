#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Resolve the same build layout for compilation, relinking and Mac staging."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tomllib


ROOT = Path(__file__).resolve().parents[2]
DEFAULT_CONFIG = ROOT / "config/elden_config.toml"
sys.path.insert(0, str(ROOT / "scripts"))
from elden_wizard import upstream

POLICY_MARKERS = (
    b"sm8750_policy_sleep_protocol",
    b"sm8750-policy-display-sleep-request",
    b"sm8750_policy_sleep_cancel",
)


def build_settings(config: Path) -> dict[str, str]:
    hosts = tomllib.loads(DEFAULT_CONFIG.read_text())["hosts"]
    if config != DEFAULT_CONFIG:
        hosts.update(tomllib.loads(config.read_text()).get("hosts", {}))
    root = Path(os.environ.get("ELDEN_BUILD_ROOT") or hosts["build_root"]).absolute()
    version = hosts["upstream_version"]

    def directory(env: str, key: str, default: str) -> str:
        path = os.environ.get(env) or hosts.get(key) or root / default
        return str(Path(path).absolute())

    return {
        "BUILD_ROOT": str(root),
        "BUILD_SSH": os.environ.get("ELDEN_BUILD_HOST") or hosts["build_ssh"],
        "BUILD_VERSION": version,
        "UPSTREAM_COMMIT": hosts["upstream_revision"],
        "DEFAULT_PROFILE": hosts["default_profile"],
        "REPO": directory("ELDEN_REPO", "repo_dir", f"onepluspad-2pro-macos-v{version}"),
        "OUT": directory("ELDEN_OUT", "out_dir", f"out-v{version}"),
        "REL": directory("ELDEN_REL", "release_dir", f"elden-v{version}-release"),
        "INP": directory("ELDEN_INP", "inputs_dir", "inputs"),
        "DOCKER_IMG": os.environ.get("ELDEN_DOCKER_IMG") or hosts["docker_image"],
        "CONFIG": str(config),
    }


def patch_series(settings: dict[str, str]) -> list[str]:
    directory = ROOT / f"patches/v{settings['BUILD_VERSION']}-elden"
    if directory != upstream.PATCH_SERIES_DIR or settings["UPSTREAM_COMMIT"] != upstream.UPSTREAM_PINNED_COMMIT:
        raise SystemExit("Builder upstream pin differs from the wizard patch series")
    return [line.strip() for line in (directory / "series").read_text().splitlines()
            if line.strip() and not line.lstrip().startswith("#")]


def check_policy(path: Path) -> None:
    if not path.is_file():
        raise SystemExit(f"Missing Sm8750Policy input: {path}")
    data = path.read_bytes()
    if path.name == "BOOT.BIN":
        from verify_release import _kernel_payload_slice
        data = _kernel_payload_slice(data)
    missing = [marker.decode() for marker in POLICY_MARKERS if marker not in data]
    if missing:
        raise SystemExit(f"{path}: missing Sm8750Policy sleep protocol v2: {', '.join(missing)}")
    if path.suffix == ".cpp" and not re.search(rb"int sysctlSleepProtocol\([^{}]+\)\s*\{\s*int version\s*=\s*2;", data):
        raise SystemExit(f"{path}: expected sysctlSleepProtocol version 2")


def check_source(settings: dict[str, str], prebuilt: dict) -> None:
    repo = Path(settings["REPO"])
    pin = settings["UPSTREAM_COMMIT"]
    series = patch_series(settings)
    stamp = upstream._source_stamp(ROOT / "boards/elden", series)
    stamp_file = repo / ".elden-wizard-stamp"
    check_policy(repo / "drivers/common/policy/Sm8750Policy/Sm8750Policy.cpp")
    if upstream._source_stamp(repo / "boards/elden", series) != stamp:
        raise SystemExit(f"{repo}: boards/elden differs from the pinned board")
    if stamp_file.exists() and stamp_file.read_text().strip() != stamp:
        raise SystemExit(f"{stamp_file}: stale upstream, board or patch series")
    if prebuilt.get("source_stamp", stamp) != stamp:
        raise SystemExit("prebuilt-manifest.json: source_stamp differs from the active patch series")

    git = ["git", "-C", str(repo)]
    has_git = (repo / ".git").exists()
    revision = pin
    if has_git:
        revision = subprocess.check_output([*git, "rev-parse", "HEAD"], text=True).strip()
        if subprocess.run([*git, "merge-base", "--is-ancestor", pin, revision]).returncode:
            raise SystemExit(f"{repo}: HEAD {revision} does not descend from upstream {pin}")
    if not stamp_file.exists():
        if not has_git:
            raise SystemExit(f"{repo}: missing Git history or .elden-wizard-stamp for upstream {pin}")
        # A manually maintained checkout may have additional uncommitted experiments.
        # Match the patch series against the working tree or its staged baseline.
        patches = [upstream.PATCH_SERIES_DIR / name for name in reversed(series)]
        reverse = [*git, "apply", "--reverse", "--check"]
        worktree = subprocess.run([*reverse, *patches], capture_output=True, text=True)
        if worktree.returncode and subprocess.run([*reverse, "--cached", *patches], capture_output=True).returncode:
            raise SystemExit(f"{repo}: patch series mismatch\n{worktree.stderr.strip()}")

    # Older prebuilt bundles recorded either a short upstream pin or a patched Git HEAD.
    commit = prebuilt.get("upstream_commit", pin)
    if commit not in (pin, pin[:12]):
        if (not has_git or not isinstance(commit, str) or not re.fullmatch(r"[a-f0-9]{12,40}", commit)
                or subprocess.run([*git, "merge-base", "--is-ancestor", pin, commit], capture_output=True).returncode
                or subprocess.run([*git, "merge-base", "--is-ancestor", commit, revision], capture_output=True).returncode):
            raise SystemExit(f"prebuilt-manifest.json: unexpected upstream_commit {commit}")
    settings["BUILD_REVISION"] = revision
    settings["SOURCE_STAMP"] = stamp


def requires_policy(settings: dict[str, str], profile: str) -> bool:
    profiles = tomllib.loads(Path(settings["CONFIG"]).read_text())["profiles"]
    if profile not in profiles:
        raise SystemExit(f"Unknown profile {profile}")
    return "Sm8750Policy" in profiles[profile]["modules"]


def check_version(settings: dict[str, str], profile: str = "", *, source_only: bool = False) -> None:
    version = settings["BUILD_VERSION"]
    src = Path(settings["REPO"]) / "VERSION"
    if not src.is_file():
        raise SystemExit(f"Missing upstream version file: {src}")
    if src.read_text().strip() != version:
        raise SystemExit(f"{src}: expected upstream {version}")
    out = Path(settings["OUT"])
    # Older standalone output trees predate the hydrated manifest.
    named_version = re.fullmatch(r"out-v(\d+\.\d+\.\d+)", out.name)
    if named_version and named_version[1] != version:
        raise SystemExit(f"{out}: expected upstream {version}")
    manifest = out / "prebuilt-manifest.json"
    prebuilt = {}
    if manifest.is_file():
        prebuilt = json.loads(manifest.read_text())
        if prebuilt.get("upstream_version") != version:
            raise SystemExit(f"{manifest}: expected upstream {version}")
        if not prebuilt.get("upstream_commit"):
            raise SystemExit(f"{manifest}: missing upstream_commit")
    check_source(settings, prebuilt)
    if not source_only and requires_policy(settings, profile or settings["DEFAULT_PROFILE"]):
        check_policy(out / "native-kexts/Sm8750Policy/Sm8750Policy.o")


def check_boot_manifest(settings: dict[str, str], boot: Path, profile: str, local: bool) -> str:
    path = boot.with_name(boot.name + ".manifest.json")
    with boot.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    if local and not path.exists():
        print("Legacy local BOOT.BIN without a manifest", file=sys.stderr)
        return digest
    try:
        manifest = json.loads(path.read_text())
    except (OSError, ValueError) as exc:
        raise SystemExit(f"Invalid BOOT.BIN manifest: {exc}") from exc
    if not isinstance(manifest, dict):
        raise SystemExit("Invalid BOOT.BIN manifest: expected an object")
    expected = {
        "sha256": digest,
        "profile": profile,
        "size_bytes": boot.stat().st_size,
        "upstream_version": settings["BUILD_VERSION"],
        "config_sha256": hashlib.sha256(Path(settings["CONFIG"]).read_bytes()).hexdigest(),
        "upstream_commit": settings["UPSTREAM_COMMIT"],
        "source_stamp": upstream._source_stamp(ROOT / "boards/elden", patch_series(settings)),
    }
    legacy = local and not {"source_stamp", "source_revision", "upstream_commit"}.intersection(manifest)
    for key, value in expected.items():
        if legacy and key not in manifest and key not in ("sha256", "profile"):
            continue
        if manifest.get(key) != value:
            raise SystemExit(f"BOOT.BIN manifest mismatch: {key}={manifest.get(key)}, expected {value}")
    if legacy:
        print("Legacy local BOOT.BIN without a source stamp", file=sys.stderr)
    elif not re.fullmatch(r"[a-f0-9]{40}", str(manifest.get("source_revision", ""))):
        raise SystemExit("BOOT.BIN manifest mismatch: invalid source_revision")
    elif requires_policy(settings, profile):
        check_policy(boot)
    return digest


def check_host(settings: dict[str, str], deployed: bool) -> None:
    repo = Path(settings["REPO"])
    out = Path(settings["OUT"])
    disk = os.environ.get("ELDEN_ROOT_IMAGE") or out / "desktop/volumes/disk.img"
    args = [repo, out, disk, settings["DOCKER_IMG"], settings["BUILD_VERSION"]]
    if deployed:
        stamp = upstream._source_stamp(ROOT / "boards/elden", patch_series(settings))
        args.extend([Path(settings["BUILD_ROOT"]) / "scripts", stamp])
        for path in (DEFAULT_CONFIG, Path(__file__).resolve(), ROOT / "scripts/builder/elden-compile-driver.sh",
                     ROOT / "scripts/builder/elden-pack-boot.sh"):
            args.append(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}")
    script = """set -eu
test "$(cat "$1/VERSION")" = "$5"
grep -Eq 'ELDEN_SAFETY_GUARD_V[12]' "$1/tools/build-support/collection.py"
test -s "$2/builder/out/k27/kernel.macho"
test -s "$2/driver-inputs/desktop_collection.bin"
test -s "$2/desktop/volumes/root-inventory.json"
if [ "$#" -gt 5 ]; then
    test -x "$6/elden-pack-boot.sh"
    test -x "$6/elden-compile-driver.sh"
    (cd "$6" && shift 7 && printf '%s\\n' "$@" | sha256sum --check --status)
    checked=$(ELDEN_REPO="$1" ELDEN_OUT="$2" python3 -B "$6/elden_build.py" --check-version --source-only)
    echo "$checked" | grep -Fxq "SOURCE_STAMP=$7"
fi
docker image inspect "$4" >/dev/null
stat -Lc 'DISK_OK %s' "$3"
"""
    command = shlex.join(["sh", "-s", "--", *map(str, args)])
    result = subprocess.run(["ssh", "-o", "ConnectTimeout=5", settings["BUILD_SSH"], command],
                            input=script, text=True)
    if result.returncode:
        raise SystemExit(f"Build host check failed for {repo} and {out}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    parser.add_argument("--check-host", action="store_true")
    parser.add_argument("--deployed", action="store_true", help="Check shared entry points and config on the host")
    parser.add_argument("--check-version", action="store_true")
    parser.add_argument("--source-only", action="store_true", help="Allow stale driver objects before incremental compilation")
    parser.add_argument("--check-policy", type=Path)
    parser.add_argument("--check-boot", type=Path)
    parser.add_argument("--profile", default="")
    parser.add_argument("--from-local", action="store_true")
    args = parser.parse_args()
    settings = build_settings(args.config.resolve())
    if args.check_host:
        check_host(settings, args.deployed)
        return
    if args.check_policy:
        check_policy(args.check_policy)
        return
    if args.check_boot:
        print(check_boot_manifest(settings, args.check_boot, args.profile or settings["DEFAULT_PROFILE"], args.from_local))
        return
    if args.check_version:
        check_version(settings, args.profile, source_only=args.source_only)
    for key, value in settings.items():
        print(f"{key}={shlex.quote(value)}")


if __name__ == "__main__":
    main()
