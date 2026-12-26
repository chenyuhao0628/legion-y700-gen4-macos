#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Reproducible Stage 2B media packager for Lenovo Legion Y700 Gen 4 (TB322FC / elden).

Assembles local build outputs into verified, 9008-flashable Stage 2B images without
requiring any redistributable proprietary archive:
  1. `esp.fat` (default 1024 MiB FAT32, 4096B logical sectors):
       - `/EFI/BOOT/BOOTAA64.EFI` + `/EFI/UNIXNU/UniXNU.efi`
       - `/EFI/UNIXNU/unixnu.toml`
       - `/EFI/DARWIN/BOOT.BIN` (and `/EFI/UNIXNU/BOOT.BIN`)
       - `/EFI/DARWIN/IDENTITY.BIN` (per-device deterministic/random identity via `elden_identity.py`)
       - optional `/EFI/DARWIN/erhai-sensors.pack`
  2. `macos_nvram.img` (8 MiB zeroed boot-guard / NVRAM partition image)
  3. Optional `disk.sparse` + `disk-header.sparse` (pure-Python streaming Android Sparse
     encoder `0xed26ff3a`, 4096B blocks; zero external `img2simg` binary required; holds
     blocks 0..15 back until `disk-header.sparse` so an interrupted flash never exposes
     a half-written APFS container superblock)
  4. Optional AVB-signed 96 MiB `boot-elden-esp-signed.img` (via `elden-sign-boot.py sign`,
     supporting both `rb=0` `.096` and `--match-reference-rollback` `.073` locked-BL green boot)
  5. Mandatory pre-flash gate verification (`verify_release.py --boot-bin ... --esp-fat ...`).
"""
from __future__ import annotations

import argparse
import shutil
import struct
import subprocess
import sys
from pathlib import Path

SPARSE_MAGIC = 0xED26FF3A
CHUNK_TYPE_RAW = 0xCAC1
CHUNK_TYPE_DONT_CARE = 0xCAC3
BLOCK_SIZE = 4096
HEADER_HOLD_BLOCKS = 16  # Hold first 64 KiB (APFS NXSB superblock) for disk-header.sparse

_SCRIPT_DIR = Path(__file__).resolve().parent
_REPO_ROOT = _SCRIPT_DIR.parent
DEFAULT_CONFIG = _REPO_ROOT / "config/elden_config.toml"

DEFAULT_UNIXNU_TOML = """# SPDX-License-Identifier: BSD-2-Clause-Patent
version = 1

[boot]
default = "macos"
timeout = 0
fallback_timeout = 15
connect_all = true

[ui]
title = "Lenovo Y700 Gen 4"
console = "graphics"
layout = "auto"

[[entry]]
id = "macos"
title = "macOS"
type = "xnu"
path = "/EFI/DARWIN/BOOT.BIN"

[[entry]]
id = "reset"
title = "Restart"
type = "action"
action = "reset"

[[entry]]
id = "shutdown"
title = "Power off"
type = "action"
action = "shutdown"

[[entry]]
id = "fastboot"
title = "Fastboot"
type = "action"
action = "fastboot"
"""


def write_android_sparse_pair(
    raw_disk_path: Path,
    body_sparse_path: Path,
    header_sparse_path: Path,
    *,
    block_size: int = BLOCK_SIZE,
    header_blocks: int = HEADER_HOLD_BLOCKS,
) -> dict:
    """Stream-encode a raw APFS disk.img into disk.sparse + disk-header.sparse (4096B blocks)."""
    total_bytes = raw_disk_path.stat().st_size
    if total_bytes == 0 or total_bytes % block_size != 0:
        raise ValueError(f"{raw_disk_path}: size {total_bytes} must be non-zero and {block_size}-byte aligned")
    total_blocks = total_bytes // block_size
    if total_blocks <= header_blocks:
        raise ValueError(f"{raw_disk_path}: total_blocks={total_blocks} must exceed header_blocks={header_blocks}")

    zero_block = b"\x00" * block_size
    header_bytes = header_blocks * block_size

    # 1. Write disk-header.sparse: blocks [0..header_blocks-1] RAW + [header_blocks..total_blocks-1] DONT_CARE.
    with raw_disk_path.open("rb") as rf:
        head_raw = rf.read(header_bytes)
    if len(head_raw) != header_bytes:
        raise ValueError(f"Short read on header of {raw_disk_path}")

    with header_sparse_path.open("wb") as hf:
        hf.write(struct.pack("<I4H4I", SPARSE_MAGIC, 1, 0, 28, 12, block_size, total_blocks, 2, 0))
        hf.write(struct.pack("<2H2I", CHUNK_TYPE_RAW, 0, header_blocks, 12 + header_bytes))
        hf.write(head_raw)
        rem = total_blocks - header_blocks
        hf.write(struct.pack("<2H2I", CHUNK_TYPE_DONT_CARE, 0, rem, 12))

    # 2. Stream-write disk.sparse:
    #    - First chunk: blocks [0..header_blocks-1] as RAW zeros (wipes any stale NXSB superblock on UFS!).
    #    - Remaining blocks [header_blocks..total_blocks-1]: coalesced RAW and DONT_CARE runs.
    chunk_count = 0
    raw_blocks_written = header_blocks

    with raw_disk_path.open("rb") as rf, body_sparse_path.open("wb") as bf:
        # Placeholder 28-byte sparse file header; patched with final chunk_count at end.
        bf.write(b"\x00" * 28)

        # Chunk #1: zero out the first header_blocks on target partition until disk-header.sparse runs last.
        bf.write(struct.pack("<2H2I", CHUNK_TYPE_RAW, 0, header_blocks, 12 + header_bytes))
        bf.write(zero_block * header_blocks)
        chunk_count += 1

        rf.seek(header_bytes)
        cur_kind: int | None = None
        cur_blocks = 0
        raw_hdr_pos = 0
        batch_bytes = 256 * block_size  # 1 MiB streaming buffer

        def _flush_run() -> None:
            nonlocal cur_kind, cur_blocks, raw_hdr_pos, chunk_count
            if cur_kind is None or cur_blocks == 0:
                return
            if cur_kind == CHUNK_TYPE_RAW:
                end_pos = bf.tell()
                bf.seek(raw_hdr_pos)
                bf.write(struct.pack("<2H2I", CHUNK_TYPE_RAW, 0, cur_blocks, 12 + cur_blocks * block_size))
                bf.seek(end_pos)
            else:
                bf.write(struct.pack("<2H2I", CHUNK_TYPE_DONT_CARE, 0, cur_blocks, 12))
            chunk_count += 1
            cur_kind = None
            cur_blocks = 0

        while True:
            buf = rf.read(batch_bytes)
            if not buf:
                break
            n_blks = len(buf) // block_size
            for i in range(n_blks):
                blk = buf[i * block_size : (i + 1) * block_size]
                is_zero = blk == zero_block
                want_kind = CHUNK_TYPE_DONT_CARE if is_zero else CHUNK_TYPE_RAW
                # Cap individual RAW chunks at 65536 blocks (256 MiB) so total_sz stays well under uint32 max.
                if cur_kind != want_kind or (cur_kind == CHUNK_TYPE_RAW and cur_blocks >= 65536):
                    _flush_run()
                    cur_kind = want_kind
                    if want_kind == CHUNK_TYPE_RAW:
                        raw_hdr_pos = bf.tell()
                        bf.write(b"\x00" * 12)
                if want_kind == CHUNK_TYPE_RAW:
                    bf.write(blk)
                    raw_blocks_written += 1
                cur_blocks += 1

        _flush_run()
        bf.seek(0)
        bf.write(struct.pack("<I4H4I", SPARSE_MAGIC, 1, 0, 28, 12, block_size, total_blocks, chunk_count, 0))

    return {
        "total_blocks": total_blocks,
        "raw_blocks_written": raw_blocks_written,
        "chunks": chunk_count,
        "body_sparse_bytes": body_sparse_path.stat().st_size,
        "header_sparse_bytes": header_sparse_path.stat().st_size,
    }


def _format_fat32_image(esp_path: Path, esp_mib: int) -> None:
    size_bytes = esp_mib * 1024 * 1024
    with esp_path.open("wb") as f:
        f.truncate(size_bytes)

    mkfs_fat = shutil.which("mkfs.fat") or shutil.which("mkfs.vfat")
    newfs_msdos = shutil.which("newfs_msdos")
    mformat = shutil.which("mformat")

    if mkfs_fat:
        subprocess.run([mkfs_fat, "-F", "32", "-S", "4096", "-s", "8", "-n", "MACOS_ESP", str(esp_path)], check=True)
    elif newfs_msdos:
        subprocess.run(
            [newfs_msdos, "-F", "32", "-S", "4096", "-c", "8", "-v", "MACOS_ESP", str(esp_path)],
            check=True,
            stdout=subprocess.DEVNULL,
        )
    elif mformat:
        tot_4k = size_bytes // 4096
        subprocess.run([mformat, "-i", str(esp_path), "-F", "-M", "4096", "-T", str(tot_4k), "-v", "MACOS_ESP", "::"], check=True)
    else:
        raise RuntimeError(
            "No FAT32 formatter found (install 'dosfstools' + 'mtools' on Linux, or 'brew install mtools' on macOS)"
        )


def build_esp_fat(
    esp_path: Path,
    *,
    boot_bin: Path,
    unixnu_efi: Path,
    identity_file: Path,
    unixnu_toml_text: str = DEFAULT_UNIXNU_TOML,
    sensors_pack: Path | None = None,
    esp_mib: int = 1024,
) -> None:
    mmd = shutil.which("mmd")
    mcopy = shutil.which("mcopy")
    if not mmd or not mcopy:
        raise RuntimeError("Missing 'mmd'/'mcopy' from mtools (install via 'apt install mtools' or 'brew install mtools')")

    _format_fat32_image(esp_path, esp_mib)
    for d in ("::/EFI", "::/EFI/BOOT", "::/EFI/UNIXNU", "::/EFI/DARWIN"):
        subprocess.run([mmd, "-i", str(esp_path), d], check=True)

    toml_tmp = esp_path.parent / "unixnu.toml"
    toml_tmp.write_text(unixnu_toml_text, encoding="utf-8")

    subprocess.run([mcopy, "-o", "-i", str(esp_path), str(unixnu_efi), "::/EFI/BOOT/BOOTAA64.EFI"], check=True)
    subprocess.run([mcopy, "-o", "-i", str(esp_path), str(unixnu_efi), "::/EFI/UNIXNU/UniXNU.efi"], check=True)
    subprocess.run([mcopy, "-o", "-i", str(esp_path), str(toml_tmp), "::/EFI/UNIXNU/unixnu.toml"], check=True)
    subprocess.run([mcopy, "-o", "-i", str(esp_path), str(boot_bin), "::/EFI/DARWIN/BOOT.BIN"], check=True)
    if esp_mib >= 512:
        subprocess.run([mcopy, "-o", "-i", str(esp_path), str(boot_bin), "::/EFI/UNIXNU/BOOT.BIN"], check=True)
    if sensors_pack:
        subprocess.run([mcopy, "-o", "-i", str(esp_path), str(sensors_pack), "::/EFI/DARWIN/erhai-sensors.pack"], check=True)

    subprocess.run(
        [sys.executable, str(_SCRIPT_DIR / "elden_identity.py"), "ensure", "--file", str(identity_file), "--esp-fat", str(esp_path)],
        check=True,
    )


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--work-dir", type=Path, required=True, help="Output directory for Stage 2B flash artifacts")
    ap.add_argument("--boot-bin", type=Path, required=True, help="Path to built BOOT.BIN")
    ap.add_argument("--unixnu-efi", type=Path, required=True, help="Path to built UniXNU.efi ($OUT/UniXNU.efi)")
    ap.add_argument("--config", type=Path, default=DEFAULT_CONFIG, help="Path to config/elden_config.toml")
    ap.add_argument("--profile", default="gpu_touch_wifi_usb_s4b6b_dpuflip", help="Profile in elden_config.toml")
    ap.add_argument("--disk-img", type=Path, default=None, help="Optional $OUT/desktop/volumes/disk.img to encode into disk.sparse + disk-header.sparse")
    ap.add_argument("--raw-esp-boot", type=Path, default=None, help="Optional unsigned ESP-loader boot image ($REL/boot-elden-esp-raw.img) to AVB-sign")
    ap.add_argument("--stock-boot", type=Path, default=None, help="Backed-up stock boot_a.img (--reference for elden-sign-boot.py)")
    ap.add_argument("--avb-key", type=Path, default=None, help="AOSP testkey_rsa4096.pem private key for Route 1 locked-BL signing")
    ap.add_argument("--match-reference-rollback", action="store_true", help="Inherit non-zero stock rollback_index (e.g. 1738713600 on ZUXOS 1.1.11.073)")
    ap.add_argument("--signed-boot-name", default="boot-elden-esp-signed.img", help="Output filename for signed 96 MiB boot_a image")
    ap.add_argument("--sensors-pack", type=Path, default=None, help="Optional erhai-sensors.pack for ::/EFI/DARWIN/")
    ap.add_argument("--esp-mib", type=int, default=1024, help="esp.fat size in MiB (default: 1024)")
    ap.add_argument("--nvram-mib", type=int, default=8, help="macos_nvram.img size in MiB (default: 8)")
    ap.add_argument("--skip-gate", action="store_true", help="Skip verify_release.py gate (for synthetic unit tests only)")
    args = ap.parse_args()

    for req_label, req_p in (("BOOT.BIN", args.boot_bin), ("UniXNU.efi", args.unixnu_efi)):
        if not req_p.is_file():
            sys.exit(f"ERROR: {req_label} not found: {req_p}")

    work = args.work_dir.resolve()
    work.mkdir(parents=True, exist_ok=True)

    esp_path = work / "esp.fat"
    nvram_path = work / "macos_nvram.img"
    id_path = work / "IDENTITY.BIN"

    print(f"[1/4] Building {args.esp_mib} MiB FAT32 esp.fat + {args.nvram_mib} MiB macos_nvram.img...")
    build_esp_fat(
        esp_path,
        boot_bin=args.boot_bin,
        unixnu_efi=args.unixnu_efi,
        identity_file=id_path,
        sensors_pack=args.sensors_pack,
        esp_mib=args.esp_mib,
    )
    with nvram_path.open("wb") as nf:
        nf.truncate(args.nvram_mib * 1024 * 1024)

    if args.disk_img:
        if not args.disk_img.is_file():
            sys.exit(f"ERROR: --disk-img not found: {args.disk_img}")
        print(f"[2/4] Streaming {args.disk_img} into disk.sparse + disk-header.sparse...")
        sp = write_android_sparse_pair(args.disk_img, work / "disk.sparse", work / "disk-header.sparse")
        print(
            f"  Encoded {sp['total_blocks']} x 4K blocks -> disk.sparse ({sp['body_sparse_bytes']:,} B, {sp['chunks']} chunks) "
            f"+ disk-header.sparse ({sp['header_sparse_bytes']:,} B)"
        )
    else:
        print("[2/4] Skipping disk.sparse (pass --disk-img $OUT/desktop/volumes/disk.img for full Stage 2B).")

    signed_boot = None
    if args.raw_esp_boot:
        if not args.stock_boot or not args.avb_key:
            sys.exit("ERROR: --raw-esp-boot requires both --stock-boot and --avb-key")
        signed_boot = work / args.signed_boot_name
        print(f"[3/4] Signing 96 MiB ESP-loader boot_a -> {signed_boot.name}...")
        sign_cmd = [
            sys.executable,
            str(_SCRIPT_DIR / "elden-sign-boot.py"),
            "sign",
            "--input",
            str(args.raw_esp_boot),
            "--output",
            str(signed_boot),
            "--key",
            str(args.avb_key),
            "--reference",
            str(args.stock_boot),
        ]
        if args.match_reference_rollback:
            sign_cmd.append("--match-reference-rollback")
        subprocess.run(sign_cmd, check=True)
    else:
        print("[3/4] Skipping boot_a signing (pass --raw-esp-boot + --stock-boot + --avb-key to build signed boot_a).")

    if not args.skip_gate:
        print("[4/4] Running mandatory pre-flash gate (verify_release.py)...")
        gate_cmd = [
            sys.executable,
            str(_SCRIPT_DIR / "verify_release.py"),
            "--config",
            str(args.config),
            "--boot-bin",
            str(args.boot_bin),
            "--profile",
            args.profile,
            "--esp-fat",
            str(esp_path),
        ]
        if signed_boot and not args.match_reference_rollback:
            gate_cmd.extend(["--boot-a", str(signed_boot)])
        subprocess.run(gate_cmd, check=True)

    print(f"PASS ✅ Stage 2B artifacts ready in {work}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
