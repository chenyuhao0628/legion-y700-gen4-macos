#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Report whether a tree already contains the PR #858 Gunyah virt port.

Two tree layouts are recognised:
  * patch repo  : has patches/v1.0.0-elden/series and boards/elden/modules.toml
  * source tree : has tools/build, boot/darwin or drivers/

Usage:
  python3 scripts/check_virt_port.py                        # this repo (patch mode)
  python3 scripts/check_virt_port.py --tree /path/to/tree   # any tree
  python3 scripts/check_virt_port.py --strict               # exit 1 if anything is missing
  python3 scripts/check_virt_port.py --json

Exit codes: 0 ok (or incomplete without --strict); 1 incomplete with --strict;
2 unknown tree layout or unreadable tree.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent

DRIVER_FILES = (
    "drivers/soc/virt/Sm8750Gunyah.cpp",
    "drivers/soc/virt/GunyahRm.cpp",
    "drivers/soc/virt/GunyahMachine.cpp",
    "drivers/soc/virt/GunyahAbi.h",
)
VMM_FILES = ("userland/virt/Virtio.h", "userland/virt/Devices.h")


class TreeError(RuntimeError):
    pass


def detect_mode(tree: Path) -> str:
    if (tree / "tools/build").is_file() or (tree / "boot/darwin/DarwinLoader.c").is_file() or (tree / "drivers").is_dir():
        return "source"
    if (
        (tree / "patches/v1.1.0-elden/series").is_file()
        or (tree / "patches/v1.0.0-elden/series").is_file()
        or (tree / "boards/elden/modules.toml").is_file()
    ):
        return "patch"
    return "unknown"


def patch_text(tree: Path) -> str:
    series = tree / "patches/v1.1.0-elden/series"
    if not series.is_file():
        series = tree / "patches/v1.0.0-elden/series"
    if not series.is_file():
        return ""
    parts: list[str] = []
    for line in series.read_text(encoding="utf-8", errors="replace").splitlines():
        name = line.strip()
        if not name or name.startswith("#"):
            continue
        candidate = series.parent / name
        if not candidate.is_file() and (tree / name).is_file():
            candidate = tree / name
        if candidate.is_file():
            parts.append(candidate.read_text(encoding="utf-8", errors="replace"))
    return "\n".join(parts)


def _read(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


def _state(have: int, want: int) -> str:
    if have <= 0:
        return "missing"
    if have >= want:
        return "present"
    return "partial"


def _item(item_id: str, label: str, state: str, detail: str) -> dict:
    return {"id": item_id, "label": label, "state": state, "detail": detail}


def collect_source(tree: Path) -> list[dict]:
    items: list[dict] = []

    have = [rel for rel in DRIVER_FILES if (tree / rel).is_file()]
    missing = [Path(rel).name for rel in DRIVER_FILES if not (tree / rel).is_file()]
    items.append(
        _item(
            "driver",
            "Sm8750Gunyah kext (drivers/soc/virt)",
            _state(len(have), len(DRIVER_FILES)),
            f"{len(have)}/{len(DRIVER_FILES)} files" + (f"; missing {', '.join(missing)}" if missing else ""),
        )
    )

    vmm_dir = tree / "userland/virt"
    vmm_c = sorted(p.name for p in vmm_dir.glob("*.c")) if vmm_dir.is_dir() else []
    vmm_have = sum(1 for rel in VMM_FILES if (tree / rel).is_file())
    vmm_state = "present" if vmm_have == len(VMM_FILES) and vmm_c else ("partial" if vmm_dir.is_dir() else "missing")
    items.append(
        _item(
            "vmm",
            "userland VMM (userland/virt)",
            vmm_state,
            f"headers {vmm_have}/{len(VMM_FILES)}, sources {len(vmm_c)}",
        )
    )

    boot_dir = tree / "boot/darwin"
    boot_txt = "\n".join(_read(p) for p in sorted(boot_dir.glob("*.[ch]"))) if boot_dir.is_dir() else ""
    has_node = "gunyah-resource-manager" in boot_txt and ("em_find_gunyah_rm" in boot_txt or "gunyah_rm" in boot_txt)
    has_partial = "gunyah-resource-manager" in boot_txt or "em_find_gunyah_rm" in boot_txt
    items.append(
        _item(
            "boot-rm",
            "boot/darwin hands the RM node to XNU",
            "present" if has_node else ("partial" if has_partial else "missing"),
            "ADT /chosen property found" if has_node else ("marker only" if has_partial else "no RM node handoff markers"),
        )
    )

    manifest = tree / "boards/elden/modules.toml"
    if manifest.is_file():
        ok = "Sm8750Gunyah" in _read(manifest)
        items.append(_item("module", "Sm8750Gunyah in boards/elden/modules.toml", "present" if ok else "missing",
                           "listed" if ok else "not listed"))
    else:
        items.append(_item("module", "Sm8750Gunyah in boards/elden/modules.toml", "missing", "boards/elden/modules.toml not found"))

    build_txt = _read(tree / "tools/build")
    drv_txt = _read(tree / "tools/build-support/drivers.py")
    build_ok = "Sm8750Gunyah" in build_txt and ("'virt'" in build_txt or '"virt"' in build_txt)
    drv_ok = ("'virt'" in drv_txt or '"virt"' in drv_txt)
    items.append(
        _item(
            "build-virt",
            "virt driver group in tools/build + drivers.py",
            "present" if build_ok and drv_ok else ("partial" if build_ok or drv_ok else "missing"),
            f"tools/build={'yes' if build_ok else 'no'}, drivers.py={'yes' if drv_ok else 'no'}",
        )
    )

    keep = _read(tree / "kernel/config/desktop-kc-keep.txt")
    ok = "com.apple.iokit.IOUserEthernet" in keep
    items.append(_item("kc-ioethernet", "IOUserEthernet in desktop-kc-keep.txt", "present" if ok else "missing",
                       "kept" if ok else "not listed"))
    return items


def collect_patch(tree: Path) -> list[dict]:
    text = patch_text(tree)
    items: list[dict] = []

    markers = [f"diff --git a/{rel}" for rel in DRIVER_FILES]
    found = sum(1 for m in markers if m in text)
    missing = [Path(rel).name for rel, m in zip(DRIVER_FILES, markers) if m not in text]
    items.append(
        _item(
            "driver",
            "Sm8750Gunyah kext (drivers/soc/virt)",
            _state(found, len(DRIVER_FILES)),
            f"{found}/{len(DRIVER_FILES)} diff headers" + (f"; missing {', '.join(missing)}" if missing else ""),
        )
    )

    vmm_diff = "diff --git a/userland/virt/" in text
    vmm_have = sum(1 for rel in VMM_FILES if f"diff --git a/{rel}" in text)
    items.append(
        _item(
            "vmm",
            "userland VMM (userland/virt)",
            "present" if vmm_diff and vmm_have == len(VMM_FILES) else ("partial" if vmm_diff else "missing"),
            f"userland/virt diff={'yes' if vmm_diff else 'no'}, headers {vmm_have}/{len(VMM_FILES)}",
        )
    )

    has_node = "gunyah-resource-manager" in text and "em_find_gunyah_rm" in text
    has_partial = "gunyah-resource-manager" in text or "em_find_gunyah_rm" in text
    items.append(
        _item(
            "boot-rm",
            "boot/darwin hands the RM node to XNU",
            "present" if has_node else ("partial" if has_partial else "missing"),
            "patch adds RM node handoff" if has_node else ("marker only" if has_partial else "no RM node handoff markers in patches"),
        )
    )

    manifest = tree / "boards/elden/modules.toml"
    if manifest.is_file() and "Sm8750Gunyah" in _read(manifest):
        items.append(_item("module", "Sm8750Gunyah in boards/elden/modules.toml", "present", "listed"))
    else:
        items.append(_item("module", "Sm8750Gunyah in boards/elden/modules.toml", "missing", "not in board manifest or patch series"))

    build_marker = "extra_version('virt')" in text or ("tools/build-support/drivers.py" in text and "'virt'" in text)
    items.append(
        _item(
            "build-virt",
            "virt driver group in tools/build + drivers.py",
            "present" if build_marker else "missing",
            "patch adds virt group" if build_marker else "no virt group in patch series",
        )
    )

    ok = "com.apple.iokit.IOUserEthernet" in text
    items.append(_item("kc-ioethernet", "IOUserEthernet in desktop-kc-keep.txt", "present" if ok else "missing",
                       "patch keeps it" if ok else "not in patch series"))
    return items


def evaluate(tree: Path) -> dict:
    tree = Path(tree).resolve()
    if not tree.is_dir():
        raise TreeError(f"not a directory: {tree}")
    mode = detect_mode(tree)
    if mode == "source":
        items = collect_source(tree)
    elif mode == "patch":
        items = collect_patch(tree)
    else:
        raise TreeError(f"unrecognised tree layout: {tree} (expected patch repo or full source checkout)")
    complete = all(i["state"] == "present" for i in items)
    return {"tree": str(tree), "mode": mode, "complete": complete, "items": items}


def render_text(report: dict) -> str:
    lines = [f"tree: {report['tree']} (mode: {report['mode']})"]
    for i in report["items"]:
        lines.append(f"[{i['state']:7s}] {i['id']:15s} {i['label']}: {i['detail']}")
    missing = [i["id"] for i in report["items"] if i["state"] != "present"]
    lines.append("result: complete" if report["complete"] else f"result: missing/partial: {', '.join(missing)}")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--tree", type=Path, default=REPO_ROOT, help="patch repo or full source tree (default: this repo)")
    parser.add_argument("--strict", action="store_true", help="exit 1 unless every port item is present")
    parser.add_argument("--json", action="store_true", help="emit a machine-readable JSON report")
    args = parser.parse_args(argv)
    try:
        report = evaluate(args.tree)
    except TreeError as exc:
        print(f"check_virt_port: {exc}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(report, indent=2, ensure_ascii=False))
    else:
        print(render_text(report))
    if args.strict and not report["complete"]:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
