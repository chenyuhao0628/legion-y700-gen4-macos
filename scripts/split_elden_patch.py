#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Split or verify the monolithic elden v1.0.0 patch into subsystem-ordered patches.

Guarantees 100% byte-for-byte per-file equivalence between a monolithic diff
(e.g. z2_elden_v1.0.0.patch) and the subsystem patch series under patches/v1.0.0-elden/.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

DIFF_HEADER_RE = re.compile(r"^diff --git a/(.+?) b/(.+?)$")

# Top-level board files live directly in boards/elden/ (Single Source of Truth)
# rather than being duplicated inside patches/v0.15.0-elden/01-board-and-pins.patch.
EXCLUDED_BOARD_PREFIX = "boards/elden/"

SUBSYSTEM_RULES: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("01-board-and-pins.patch", ("boards/", "pins/", "image/", "kernel/config/")),
    (
        "02-display-dpu-backlight.patch",
        (
            "drivers/board/erhai/backlight/",
            "drivers/common/include/",
            "drivers/soc/display/",
            "drivers/soc/frametrace/",
            "userland/gop-shot/",
        ),
    ),
    ("03-touch-pen-vkbd.patch", ("drivers/board/erhai/touch/", "drivers/common/touch/")),
    (
        "04-audio-aw88461-mic.patch",
        ("drivers/soc/audio/", "drivers/soc/audio-input/", "drivers/soc/audio-output/"),
    ),
    (
        "05-power-charge-thermal.patch",
        (
            "drivers/soc/power/",
            "drivers/common/policy/",
            "drivers/common/platform/",
            "drivers/soc/thermal/",
            "drivers/soc/sensors/",
        ),
    ),
    (
        "06-wifi-bt-usb-dp-gpu.patch",
        (
            "drivers/board/erhai/gpu/",
            "drivers/soc/wifi/",
            "drivers/soc/bluetooth/",
            "drivers/soc/usb/",
            "drivers/soc/dp/",
            "drivers/soc/gpu/",
            "drivers/soc/video/",
            "userland/video-service/",
            "userland/metal/",
        ),
    ),
    (
        "07-haptics-camera-ota-ufs.patch",
        (
            "drivers/board/erhai/input/",
            "drivers/soc/input/",
            "drivers/soc/camera/",
            "userland/camera/",
            "userland/camera-extension/",
            "drivers/soc/torch/",
            "drivers/common/ramblock/",
            "drivers/soc/ufs/",
        ),
    ),
    ("08-build-tools-and-signing.patch", ("firmware/", "tools/", "kernel/patches/", "tests/")),
    (
        "09-fairplay-kext.patch",
        ("drivers/common/fairplay/", "drivers/common/boot-mailbox/ErhaiBootMailbox.json"),
    ),
)


def parse_file_diffs(patch_text: str) -> dict[str, str]:
    """Parse a unified git diff into an ordered mapping of {rel_path: raw_diff_block}."""
    sections: dict[str, str] = {}
    cur_path: str | None = None
    cur_lines: list[str] = []

    def flush() -> None:
        if cur_path is not None:
            if cur_path in sections:
                raise ValueError(f"Duplicate file diff entry for {cur_path}")
            sections[cur_path] = "".join(cur_lines)

    for line in patch_text.splitlines(keepends=True):
        m = DIFF_HEADER_RE.match(line.rstrip("\r\n"))
        if m:
            flush()
            a_path, b_path = m.group(1), m.group(2)
            cur_path = b_path if b_path != "/dev/null" else a_path
            cur_lines = [line]
        else:
            if cur_path is None:
                if line.strip():
                    raise ValueError(f"Unexpected preamble before first diff header: {line!r}")
                continue
            cur_lines.append(line)
    flush()
    return sections


def classify_path(rel_path: str) -> str:
    for patch_name, prefixes in SUBSYSTEM_RULES:
        if any(rel_path.startswith(pref) for pref in prefixes):
            return patch_name
    raise ValueError(f"Unclassified path in elden patch: {rel_path}")


def load_series_diffs(patch_dir: Path) -> tuple[list[str], dict[str, str]]:
    series_file = patch_dir / "series"
    if not series_file.is_file():
        raise FileNotFoundError(f"Missing series file: {series_file}")
    series = [
        line.strip()
        for line in series_file.read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ]
    disk_patches = sorted(p.name for p in patch_dir.glob("*.patch"))
    if sorted(series) != disk_patches:
        raise ValueError(
            f"series mismatch in {patch_dir}: series={sorted(series)} vs disk={disk_patches}"
        )
    combined: dict[str, str] = {}
    for name in series:
        p = patch_dir / name
        txt = p.read_text(encoding="utf-8")
        if not txt.strip():
            raise ValueError(f"Empty subsystem patch: {p}")
        sub = parse_file_diffs(txt)
        for rel_path, block in sub.items():
            if rel_path in combined:
                raise ValueError(f"Overlapping file diff across subsystem patches: {rel_path}")
            combined[rel_path] = block
    return series, combined


def _reconstruct_added_file(diff_block: str) -> str:
    """Reconstruct a newly added file's contents from a unified git diff block."""
    out: list[str] = []
    in_hunk = False
    no_newline = False
    for line in diff_block.splitlines(keepends=True):
        if line.startswith("@@ "):
            in_hunk = True
            continue
        if not in_hunk:
            continue
        if line.startswith("+"):
            out.append(line[1:])
        elif line.startswith("\\ No newline at end of file"):
            no_newline = True
    text = "".join(out)
    if no_newline and text.endswith("\n"):
        text = text[:-1]
    return text


def _default_board_dir(patch_dir: Path) -> Path | None:
    cand = patch_dir.resolve().parent.parent / "boards/elden"
    return cand if cand.is_dir() else None


def split_patch(mono_patch: Path, out_dir: Path, *, board_dir: Path | None = None) -> None:
    sections = parse_file_diffs(mono_patch.read_text(encoding="utf-8"))
    grouped: dict[str, list[tuple[str, str]]] = {name: [] for name, _ in SUBSYSTEM_RULES}
    skipped_board = 0
    for rel_path, block in sections.items():
        if rel_path.startswith(EXCLUDED_BOARD_PREFIX):
            skipped_board += 1
            continue
        bucket = classify_path(rel_path)
        grouped[bucket].append((rel_path, block))

    out_dir.mkdir(parents=True, exist_ok=True)
    for stale in out_dir.glob("*.patch"):
        stale.unlink()

    series: list[str] = []
    for patch_name, _ in SUBSYSTEM_RULES:
        items = grouped[patch_name]
        if not items:
            continue
        series.append(patch_name)
        content = "".join(block for _, block in items)
        (out_dir / patch_name).write_text(content, encoding="utf-8")
        print(f"  {patch_name:34s} {len(items):3d} files  {len(content.encode('utf-8')):7d} B")

    (out_dir / "series").write_text("\n".join(series) + "\n", encoding="utf-8")
    if skipped_board:
        print(f"  (excluded {skipped_board} top-level {EXCLUDED_BOARD_PREFIX}* files; Single Source of Truth in boards/elden/)")
    check_parity(mono_patch, out_dir, board_dir=board_dir)


def check_parity(mono_patch: Path, patch_dir: Path, *, board_dir: Path | None = None) -> None:
    mono_sections = parse_file_diffs(mono_patch.read_text(encoding="utf-8"))
    series, split_sections = load_series_diffs(patch_dir)
    dup_board = sorted(k for k in split_sections if k.startswith(EXCLUDED_BOARD_PREFIX))
    if dup_board:
        raise AssertionError(
            f"Duplicate {EXCLUDED_BOARD_PREFIX}* entries must not exist in {patch_dir}: {dup_board}"
        )

    board_sections = {k: v for k, v in mono_sections.items() if k.startswith(EXCLUDED_BOARD_PREFIX)}
    mono_non_board = {k: v for k, v in mono_sections.items() if not k.startswith(EXCLUDED_BOARD_PREFIX)}

    mono_keys = set(mono_non_board.keys())
    split_keys = set(split_sections.keys())
    if mono_keys != split_keys:
        missing = sorted(mono_keys - split_keys)
        extra = sorted(split_keys - mono_keys)
        raise AssertionError(f"File set mismatch: missing={missing}, extra={extra}")
    for rel_path in sorted(mono_keys):
        if mono_non_board[rel_path] != split_sections[rel_path]:
            raise AssertionError(f"Byte diff mismatch for {rel_path}")

    resolved_board_dir = board_dir if board_dir is not None else _default_board_dir(patch_dir)
    if board_sections and resolved_board_dir is not None:
        disk_files = {
            f"{EXCLUDED_BOARD_PREFIX}{p.relative_to(resolved_board_dir).as_posix()}": p
            for p in resolved_board_dir.rglob("*")
            if p.is_file()
        }
        if set(board_sections.keys()) != set(disk_files.keys()):
            raise AssertionError(
                f"boards/elden/ file set mismatch: patch={sorted(board_sections)} vs disk={sorted(disk_files)}"
            )
        for rel_path, block in sorted(board_sections.items()):
            expected = _reconstruct_added_file(block)
            actual = disk_files[rel_path].read_text(encoding="utf-8")
            if expected != actual:
                raise AssertionError(
                    f"DRIFT in {rel_path}: z2 patch copy ({len(expected)} B) != top-level {disk_files[rel_path]} ({len(actual)} B)"
                )

    print(
        f"PASS: {len(series)} subsystem patches in {patch_dir} match "
        f"{mono_patch} ({len(mono_keys)} files, 100% byte-identical per file; "
        f"{len(board_sections)} boards/elden/ files verified against top-level)"
    )


def main() -> int:
    ap = argparse.ArgumentParser(description="Split or verify elden v1.0.0 subsystem patches")
    group = ap.add_mutually_exclusive_group(required=True)
    group.add_argument("--split", type=Path, help="Monolithic patch file to split")
    group.add_argument("--check", type=Path, help="Monolithic patch file to verify parity against")
    ap.add_argument(
        "--out-dir",
        "--patch-dir",
        dest="patch_dir",
        type=Path,
        default=Path(__file__).resolve().parent.parent / "patches/v1.0.0-elden",
        help="Target subsystem patch directory",
    )
    args = ap.parse_args()
    if args.split:
        split_patch(args.split, args.patch_dir)
    else:
        check_parity(args.check, args.patch_dir)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
