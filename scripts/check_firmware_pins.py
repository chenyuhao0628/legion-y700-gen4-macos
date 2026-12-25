#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Verify locally extracted Lenovo TB322FC stock firmware files against pinned SHA-256 digests.

Users must extract these firmware blobs from their own tablet's vendor_a and modem_a partitions.
This repository NEVER distributes proprietary Lenovo/Qualcomm firmware binaries.
"""
from __future__ import annotations

import argparse
import hashlib
import sys
import tomllib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_CONFIG = REPO_ROOT / "config/elden_config.toml"
TROUBLESHOOTING_REF = "docs/TROUBLESHOOTING.md#firmware-pins"


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def check_firmware_dir(
    fw_root: Path,
    cfg: dict,
    require_video: bool = False,
    require_audio: bool = False,
) -> tuple[list[str], list[str], int, int]:
    """Check firmware files under fw_root against cfg['firmware'].

    Returns (status_lines, hint_lines, passed_count, failed_count).
    """
    fw = cfg["firmware"]
    banned_map = {
        fw[k]: label
        for k, label in (
            ("oplus_zap_sha256_banned", "OnePlus Pad 2 Pro (erhai) gen80000_zap.mbn"),
            ("oplus_amss_sha256_banned", "OnePlus Pad 2 Pro (erhai) amss20.bin"),
            ("oplus_vpu35_sha256_banned", "OnePlus Pad 2 Pro (erhai) vpu35_4v.mbn"),
            ("oplus_aw88261_acf_sha256_banned", "OnePlus Pad 2 Pro (erhai) AW88261 aw882xx_acf.bin"),
        )
        if k in fw
    }

    expected = [
        ("elden_gpu_fw/gen80000_zap.mbn", fw["zap_mbn_sha256"], None),
        ("elden_gpu_fw/gen80000_gmu.bin", fw["gmu_bin_sha256"], None),
        ("elden_gpu_fw/gen80000_sqe.fw", fw["sqe_fw_sha256"], fw.get("sqe_fw_lenovo_stock_sha256")),
        ("elden_gpu_fw/gen80000_aqe.fw", fw["aqe_fw_sha256"], fw.get("aqe_fw_lenovo_stock_sha256")),
        ("elden_touch_fw/novatek_ts_csot_3k_fw.bin", fw["touch_fw_sha256"], None),
        ("elden_wifi_fw/amss20.bin", fw["wifi_amss_sha256"], None),
        ("elden_wifi_fw/phy_ucode20.elf", fw["wifi_phy_ucode_sha256"], None),
        ("elden_wifi_fw/aux_ucode20.elf", fw["wifi_aux_ucode_sha256"], None),
        ("elden_wifi_fw/bdwlan.elf", fw["wifi_bdwlan_sha256"], None),
        ("elden_wifi_fw/regdb.bin", fw["wifi_regdb_sha256"], None),
        ("elden_wifi_fw/qdss_trace_config_v2.cfg", fw["wifi_qdss_sha256"], None),
    ]
    vpu_rel = "elden_video_fw/vpu35_4v.mbn"
    if "vpu35_mbn_sha256" in fw and (require_video or (fw_root / vpu_rel).is_file()):
        expected.append((vpu_rel, fw["vpu35_mbn_sha256"], None))
    aud_rel = "elden_audio_fw/aw882xx_acf.bin"
    if "aw88461_acf_sha256" in fw and (require_audio or (fw_root / aud_rel).is_file()):
        expected.append((aud_rel, fw["aw88461_acf_sha256"], None))

    lines: list[str] = []
    missing_wifi = False
    missing_vendor = False
    signed_mbn_mismatch = False
    other_mismatch = False
    banned_hits: list[str] = []

    failed = 0
    for rel, want, alt_ref in expected:
        p = fw_root / rel
        if not p.is_file():
            lines.append(f"[MISSING] {rel}")
            failed += 1
            if rel.startswith("elden_wifi_fw/"):
                missing_wifi = True
            else:
                missing_vendor = True
            continue
        got = sha256_file(p)
        if got == want:
            lines.append(f"[PASS]    {rel} ({got[:16]}...)")
        elif alt_ref and got == alt_ref:
            lines.append(
                f"[PASS*]   {rel} ({got[:16]}... — raw Lenovo vendor_a dump; "
                "keep upstream StockFirmware.h copy unless you also update StockFirmware.h)"
            )
        elif got in banned_map:
            lines.append(f"[BANNED]  {rel}: matches BANNED {banned_map[got]} ({got[:16]}...)!")
            banned_hits.append(f"{rel} ({banned_map[got]})")
            failed += 1
        else:
            lines.append(f"[FAIL]    {rel}: got {got[:16]}... expected {want[:16]}...")
            failed += 1
            if rel in ("elden_gpu_fw/gen80000_zap.mbn", "elden_video_fw/vpu35_4v.mbn"):
                signed_mbn_mismatch = True
            else:
                other_mismatch = True

    hints: list[str] = []
    if banned_hits:
        hints.append(
            "Hint [BANNED OnePlus firmware]: Never mix OnePlus Pad 2 Pro (erhai) blobs onto Lenovo TB322FC (elden) "
            f"(detected: {', '.join(banned_hits)}). Re-extract from your own TB322FC vendor_a / modem_a partitions."
        )
    if missing_wifi:
        hints.append(
            "Hint [Wi-Fi firmware]: The 6 WCN7851 files live inside the tablet's 'modem_a' partition (not 'vendor_a'), "
            "typically under '/image/peach/' (or the modem firmware tree)."
        )
    if missing_vendor:
        hints.append(
            "Hint [vendor_a firmware]: GPU, Touch, Video (vpu35_4v.mbn), and Audio (aw882xx_acf.bin) blobs live inside "
            "the tablet's 'vendor_a' partition under '/firmware/'."
        )
    if signed_mbn_mismatch:
        hints.append(
            "Hint [ZAP / VPU35 mismatch]: Repo default pins come from ZUXOS 1.5.10.096 (Android 15). Newer ZUXOS builds "
            "(e.g. Android 16 1.5.10.358) re-sign these Qualcomm PIL .mbn files so the trailing signature hash differs. "
            "Option A (zero code edits): 9008 full-flash official ZUXOS 1.5.10.096 and extract from its vendor_a. "
            "Option B (stay on current ZUXOS): update the SHA-256 in config/elden_config.toml, "
            "drivers/soc/gpu/erhai/StockFirmware.h (ZAP), and manifest.toml (VPU35) before rebuilding."
        )
    if other_mismatch:
        hints.append(
            "Hint [firmware mismatch]: Verify the file was extracted cleanly from a Lenovo TB322FC (Y700 Gen 4) ROM "
            "(not TB321FU or OnePlus Pad 2 Pro)."
        )
    if hints:
        hints.append(f"More details: {TROUBLESHOOTING_REF}")

    return lines, hints, len(expected) - failed, failed


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--config", type=Path, default=DEFAULT_CONFIG, help="Path to elden_config.toml")
    ap.add_argument(
        "--fw-root",
        type=Path,
        required=True,
        help="Directory containing elden_gpu_fw/, elden_touch_fw/, elden_wifi_fw/ (and optional elden_video_fw/, elden_audio_fw/)",
    )
    ap.add_argument(
        "--require-video",
        action="store_true",
        help="Fail if elden_video_fw/vpu35_4v.mbn is missing (required for sm8750-video>=3)",
    )
    ap.add_argument(
        "--require-audio",
        action="store_true",
        help="Fail if elden_audio_fw/aw882xx_acf.bin is missing (required for dual AW88461 speaker profiles)",
    )
    args = ap.parse_args()

    cfg = tomllib.loads(args.config.read_text())
    lines, hints, passed, failed = check_firmware_dir(
        args.fw_root,
        cfg,
        require_video=args.require_video,
        require_audio=args.require_audio,
    )
    for line in lines:
        print(line)
    print(f"\nChecked {passed + failed} firmware pins: {passed} passed, {failed} failed.")
    if hints:
        print()
        for h in hints:
            print(h)
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
