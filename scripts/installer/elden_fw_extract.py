#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Read-only on-device stock firmware extractor for Lenovo Legion Y700 Gen 4 (TB322FC / elden).

Runs inside the zero-proprietary-firmware elden-installer.img RAM environment (or standalone on
extracted directories during unit tests):
  1. Parses Android Dynamic Partition (liblp) metadata from the tablet's local `super` partition
     (sda15) strictly read-only to locate `vendor_a` (or `vendor_b`) linear extents.
  2. Mounts `vendor_a` (erofs / ext4, ro/noload) and `modem_a` (vfat, ro) strictly read-only.
  3. Extracts the tablet's own 10 Lenovo/Qualcomm firmware blobs (plus `tmel_peach_20.elf` for
     Linux ath12k PEACH/hw2.0) into:
       - `--linux-fw-out` (default `/lib/firmware`): enables live Linux NT36536 touch & WCN7851 Wi-Fi
         after `/init` extracts local firmware without shipping any proprietary blobs in installer.img;
       - `--macos-out` (default `/run/elden-fw`): stages the exact directory layout expected by
         `check_firmware_pins.py` and macOS `project.img` assembly (`EldenAudio`, `Sm8750Video-elden`,
         `Adreno830`, `novatek`, `WCN7860`).
  4. Validates SHA-256 digests against `config/elden_config.toml` and HARD-REJECTS banned OnePlus
     Pad 2 Pro (`erhai`) firmware hashes.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import tomllib

LP_GEOM_MAGIC = 0x616C4467  # LpMetadataGeometry ("gDla")
LP_HDR_MAGIC = 0x414C5030   # LpMetadataHeader   ("0PLA")
LP_GEOM_OFFSET = 4096
LP_GEOM_SIZE = 52
LP_META_OFFSET = 12288      # 4096 reserved + 4096 primary geom + 4096 backup geom
LP_SECTOR = 512

EROFS_MAGIC_OFFSET = 1024
EROFS_MAGIC = 0xE0F5E1E2
EXT4_MAGIC_OFFSET = 1080
EXT4_MAGIC = 0xEF53

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_CONFIG = REPO_ROOT / "config/elden_config.toml"

# Exact file mapping verified against TB322FC vendor_a, modem_a, elden-linux ath12k PEACH/hw2.0,
# and legion-y700-gen4-macos check_firmware_pins.py.
MACOS_FW_SPECS: tuple[dict, ...] = (
    {
        "source": "vendor",
        "candidates": ("firmware/gen80000_zap.mbn", "etc/firmware/gen80000_zap.mbn", "firmware/image/gen80000_zap.mbn"),
        "macos_rel": "elden_gpu_fw/gen80000_zap.mbn",
        "linux_rel": "qcom/sm8750/gen80000_zap.mbn",
        "pin_key": "zap_mbn_sha256",
        "alt_list_key": "zap_mbn_alt_sha256",
        "required": True,
    },
    {
        "source": "vendor",
        "candidates": ("firmware/gen80000_gmu.bin", "etc/firmware/gen80000_gmu.bin"),
        "macos_rel": "elden_gpu_fw/gen80000_gmu.bin",
        "linux_rel": "qcom/sm8750/gen80000_gmu.bin",
        "pin_key": "gmu_bin_sha256",
        "required": False,
    },
    {
        "source": "vendor",
        "candidates": ("firmware/gen80000_sqe.fw", "etc/firmware/gen80000_sqe.fw"),
        "macos_rel": "elden_gpu_fw/gen80000_sqe.fw",
        "linux_rel": "qcom/sm8750/gen80000_sqe.fw",
        "pin_key": "sqe_fw_sha256",
        "alt_pin_key": "sqe_fw_lenovo_stock_sha256",
        "required": False,
    },
    {
        "source": "vendor",
        "candidates": ("firmware/gen80000_aqe.fw", "etc/firmware/gen80000_aqe.fw"),
        "macos_rel": "elden_gpu_fw/gen80000_aqe.fw",
        "linux_rel": "qcom/sm8750/gen80000_aqe.fw",
        "pin_key": "aqe_fw_sha256",
        "alt_pin_key": "aqe_fw_lenovo_stock_sha256",
        "required": False,
    },
    {
        "source": "vendor",
        "candidates": ("firmware/vpu35_4v.mbn", "etc/firmware/vpu35_4v.mbn", "firmware/image/vpu35_4v.mbn"),
        "macos_rel": "elden_video_fw/vpu35_4v.mbn",
        "linux_rel": None,
        "pin_key": "vpu35_mbn_sha256",
        "alt_list_key": "vpu35_mbn_alt_sha256",
        "required": True,
    },
    {
        "source": "vendor",
        "candidates": ("firmware/aw882xx_acf.bin", "etc/firmware/aw882xx_acf.bin"),
        "macos_rel": "elden_audio_fw/aw882xx_acf.bin",
        "linux_rel": None,
        "pin_key": "aw88461_acf_sha256",
        "required": True,
    },
    {
        "source": "vendor",
        "candidates": ("firmware/novatek_ts_csot_3k_fw.bin", "etc/firmware/novatek_ts_csot_3k_fw.bin"),
        "macos_rel": "elden_touch_fw/novatek_ts_csot_3k_fw.bin",
        "linux_rel": "novatek_ts_csot_3k_fw.bin",
        "pin_key": "touch_fw_sha256",
        "required": True,
    },
    {
        "source": "modem",
        "candidates": ("image/peach/amss20.bin", "peach/amss20.bin", "amss20.bin"),
        "macos_rel": "elden_wifi_fw/amss20.bin",
        "linux_rel": "ath12k/PEACH/hw2.0/amss.bin",
        "pin_key": "wifi_amss_sha256",
        "required": True,
    },
    {
        "source": "modem",
        "candidates": ("image/peach/phy_ucode20.elf", "peach/phy_ucode20.elf", "phy_ucode20.elf"),
        "macos_rel": "elden_wifi_fw/phy_ucode20.elf",
        "linux_rel": "ath12k/PEACH/hw2.0/m3.bin",
        "pin_key": "wifi_phy_ucode_sha256",
        "required": True,
    },
    {
        "source": "modem",
        "candidates": ("image/peach/aux_ucode20.elf", "peach/aux_ucode20.elf", "aux_ucode20.elf"),
        "macos_rel": "elden_wifi_fw/aux_ucode20.elf",
        "linux_rel": "ath12k/PEACH/hw2.0/aux_ucode.bin",
        "pin_key": "wifi_aux_ucode_sha256",
        "required": True,
    },
    {
        "source": "modem_or_vendor",
        "candidates": (
            "image/peach/bdwlan.elf",
            "peach/bdwlan.elf",
            "firmware/wlan/qca_cld/peach_v2/bdwlan.elf",
            "firmware/bdwlan.elf",
            "bdwlan.elf",
        ),
        "macos_rel": "elden_wifi_fw/bdwlan.elf",
        "linux_rel": "ath12k/PEACH/hw2.0/board.bin",
        "pin_key": "wifi_bdwlan_sha256",
        "required": True,
    },
    {
        "source": "modem_or_vendor",
        "candidates": (
            "image/peach/regdb.bin",
            "peach/regdb.bin",
            "firmware/wlan/qca_cld/peach_v2/regdb.bin",
            "firmware/regdb.bin",
            "regdb.bin",
        ),
        "macos_rel": "elden_wifi_fw/regdb.bin",
        "linux_rel": "ath12k/PEACH/hw2.0/regdb.bin",
        "pin_key": "wifi_regdb_sha256",
        "required": True,
    },
    {
        "source": "modem_or_vendor",
        "candidates": (
            "image/peach/qdss_trace_config_v2.cfg",
            "peach/qdss_trace_config_v2.cfg",
            "firmware/wlan/qca_cld/peach_v2/qdss_trace_config_v2.cfg",
            "qdss_trace_config_v2.cfg",
        ),
        "macos_rel": "elden_wifi_fw/qdss_trace_config_v2.cfg",
        "linux_rel": "ath12k/PEACH/hw2.0/qdss_trace_config.bin",
        "pin_key": "wifi_qdss_sha256",
        "required": True,
    },
    {
        # Linux ath12k PEACH/hw2.0 TME-L patch (non-fatal on macOS; required for Linux Wi-Fi QMI)
        "source": "modem",
        "candidates": ("image/tmel_peach_20.elf", "image/peach/tmel_peach_20.elf", "tmel_peach_20.elf"),
        "macos_rel": None,
        "linux_rel": "ath12k/PEACH/hw2.0/tmel.bin",
        "pin_key": None,
        "required": False,
    },
)


@dataclass(frozen=True)
class LpExtent:
    offset_bytes: int
    size_bytes: int
    source_bdev: int = 0


@dataclass(frozen=True)
class LpPartition:
    name: str
    attributes: int
    extents: tuple[LpExtent, ...]

    @property
    def total_bytes(self) -> int:
        return sum(e.size_bytes for e in self.extents)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def parse_lp_geometry(f) -> dict:
    """Parse Android liblp LpMetadataGeometry (tries primary @4096, falls back to backup @8192)."""
    last_err = None
    for off in (LP_GEOM_OFFSET, LP_GEOM_OFFSET + 4096):
        f.seek(off)
        data = f.read(4096)
        if len(data) < LP_GEOM_SIZE:
            last_err = ValueError(f"short geometry read at {off}: {len(data)} B")
            continue
        magic, struct_size = struct.unpack_from("<II", data, 0)
        if magic != LP_GEOM_MAGIC or struct_size != LP_GEOM_SIZE:
            last_err = ValueError(f"bad liblp geometry at {off}: magic={magic:#x} size={struct_size}")
            continue
        checksum = data[8:40]
        zeroed = bytearray(data[:LP_GEOM_SIZE])
        zeroed[8:40] = b"\x00" * 32
        if hashlib.sha256(zeroed).digest() != checksum:
            last_err = ValueError(f"liblp geometry SHA-256 mismatch at {off}")
            continue
        meta_max_size, slot_count, lbs = struct.unpack_from("<III", data, 40)
        if meta_max_size < 128 or slot_count < 1 or lbs == 0:
            last_err = ValueError(f"invalid liblp geometry values: max={meta_max_size} slots={slot_count} lbs={lbs}")
            continue
        return {
            "offset": off,
            "metadata_max_size": meta_max_size,
            "slot_count": slot_count,
            "logical_block_size": lbs,
        }
    raise last_err or ValueError("failed to parse liblp geometry")


def parse_lp_partitions(super_path: Path, slot: int = 0) -> tuple[dict, dict[str, LpPartition]]:
    """Read-only Android dynamic partition (liblp) metadata parser for `super`."""
    with super_path.open("rb") as f:
        geom = parse_lp_geometry(f)
        if not (0 <= slot < geom["slot_count"]):
            raise ValueError(f"slot {slot} out of range (slot_count={geom['slot_count']})")
        base = LP_META_OFFSET + slot * geom["metadata_max_size"]
        f.seek(base)
        blob = f.read(geom["metadata_max_size"])
        if len(blob) < 128:
            raise ValueError(f"short liblp header read at {base}")
        magic, major, minor, hdr_size = struct.unpack_from("<IHHI", blob, 0)
        if magic != LP_HDR_MAGIC or hdr_size < 128 or hdr_size > len(blob):
            raise ValueError(f"bad liblp header at {base}: magic={magic:#x} size={hdr_size}")
        hdr_checksum = blob[12:44]
        tables_size = struct.unpack_from("<I", blob, 44)[0]
        tables_checksum = blob[48:80]
        hz = bytearray(blob[:hdr_size])
        hz[12:44] = b"\x00" * 32
        if hashlib.sha256(hz).digest() != hdr_checksum:
            raise ValueError("liblp header SHA-256 mismatch")
        tables = blob[hdr_size : hdr_size + tables_size]
        if len(tables) != tables_size or hashlib.sha256(tables).digest() != tables_checksum:
            raise ValueError("liblp tables SHA-256 mismatch")

        def desc(off: int) -> tuple[int, int, int]:
            return struct.unpack_from("<III", blob, off)

        p_off, p_num, p_esz = desc(80)
        e_off, e_num, e_esz = desc(92)
        if p_esz != 52 or e_esz != 24:
            raise ValueError(f"unexpected liblp entry sizes: part={p_esz} ext={e_esz}")

        extents_raw = [struct.unpack_from("<QIQI", tables, e_off + i * e_esz) for i in range(e_num)]
        parts: dict[str, LpPartition] = {}
        for i in range(p_num):
            raw_name, attrs, first_ext, num_ext, _grp = struct.unpack_from("<36sIIII", tables, p_off + i * p_esz)
            name = raw_name.split(b"\x00", 1)[0].decode("utf-8", errors="replace")
            exts: list[LpExtent] = []
            for j in range(first_ext, first_ext + num_ext):
                num_sec, ttype, tdata, tsrc = extents_raw[j]
                if ttype != 0:
                    raise ValueError(f"partition '{name}' has unsupported non-linear extent type {ttype}")
                exts.append(LpExtent(offset_bytes=tdata * LP_SECTOR, size_bytes=num_sec * LP_SECTOR, source_bdev=tsrc))
            parts[name] = LpPartition(name=name, attributes=attrs, extents=tuple(exts))
        return geom, parts


def detect_fs_type(image_path: Path, offset_bytes: int = 0) -> str:
    """Detect erofs / ext4 / vfat at byte offset inside a block device or raw image."""
    with image_path.open("rb") as f:
        f.seek(offset_bytes)
        head = f.read(2048)
    if len(head) >= EROFS_MAGIC_OFFSET + 4:
        if struct.unpack_from("<I", head, EROFS_MAGIC_OFFSET)[0] == EROFS_MAGIC:
            return "erofs"
    if len(head) >= EXT4_MAGIC_OFFSET + 2:
        if struct.unpack_from("<H", head, EXT4_MAGIC_OFFSET)[0] == EXT4_MAGIC:
            return "ext4"
    if len(head) >= 512 and head[510:512] == b"\x55\xaa":
        if b"FAT" in head[54:90]:
            return "vfat"
    return "unknown"


def _find_case_insensitive(root: Path, rel_candidates: tuple[str, ...]) -> Path | None:
    """Locate the first matching relative path under root (case-insensitive for FAT modem_a)."""
    if not root or not root.is_dir():
        return None
    for rel in rel_candidates:
        direct = root / rel
        if direct.is_file():
            return direct
    # Case-insensitive fallback (needed on VFAT with uppercase IMAGE/PEACH or short names)
    lower_targets = {r.lower() for r in rel_candidates}
    basenames = {Path(r).name.lower() for r in rel_candidates}
    for dirpath, _dirnames, filenames in os.walk(root):
        dp = Path(dirpath)
        for fn in filenames:
            if fn.lower() in basenames:
                full = dp / fn
                rel_posix = full.relative_to(root).as_posix().lower()
                if rel_posix in lower_targets:
                    return full
    # Broad basename search inside firmware/ or image/ if OEM shifted a subfolder
    for dirpath, _dirnames, filenames in os.walk(root):
        dp = Path(dirpath)
        for fn in filenames:
            if fn.lower() in basenames:
                return dp / fn
    return None


def _copy_file(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(src, dst)


def _load_sensor_pack_mod():
    import importlib.util

    path = Path(__file__).resolve().parents[1] / "elden_sensor_pack.py"
    spec = importlib.util.spec_from_file_location("elden_sensor_pack", path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Cannot load {path}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def extract_from_roots(
    vendor_dir: Path | None,
    modem_dir: Path | None,
    *,
    macos_out: Path | None,
    linux_fw_out: Path | None,
    cfg: dict,
    strict_pins: bool = False,
    persist_dir: Path | None = None,
    soc0_dir: Path | None = None,
    sensors_pack_out: Path | None = None,
    build_sensors_pack: bool = True,
) -> dict:
    """Extract & verify TB322FC firmware from mounted (or test) vendor_a and modem_a roots."""
    fw_cfg = cfg.get("firmware", {})
    banned = {
        fw_cfg[k]: k
        for k in (
            "oplus_zap_sha256_banned",
            "oplus_amss_sha256_banned",
            "oplus_vpu35_sha256_banned",
            "oplus_aw88261_acf_sha256_banned",
        )
        if k in fw_cfg
    }

    report: dict = {
        "files": [],
        "missing_required": [],
        "banned_hits": [],
        "pin_mismatches": [],
        "linux_adsp_copied": 0,
        "sensors_pack": {"built": False, "path": None},
        "ok": False,
    }

    for spec in MACOS_FW_SPECS:
        src_kind = spec["source"]
        found: Path | None = None
        if src_kind == "vendor":
            found = _find_case_insensitive(vendor_dir, spec["candidates"])
        elif src_kind == "modem":
            found = _find_case_insensitive(modem_dir, spec["candidates"])
        else:
            found = _find_case_insensitive(modem_dir, spec["candidates"]) or _find_case_insensitive(
                vendor_dir, spec["candidates"]
            )

        entry = {
            "macos_rel": spec["macos_rel"],
            "linux_rel": spec["linux_rel"],
            "required": spec["required"],
            "found": str(found) if found else None,
            "sha256": None,
            "pin_status": "missing",
        }
        if not found:
            if spec["required"]:
                report["missing_required"].append(spec["macos_rel"] or spec["linux_rel"])
            report["files"].append(entry)
            continue

        digest = sha256_file(found)
        entry["sha256"] = digest
        if digest in banned:
            entry["pin_status"] = f"BANNED:{banned[digest]}"
            report["banned_hits"].append(f"{spec['macos_rel'] or spec['linux_rel']} matched {banned[digest]} ({digest[:16]})")
            report["files"].append(entry)
            continue

        pin_key = spec.get("pin_key")
        alt_key = spec.get("alt_pin_key")
        alt_list_key = spec.get("alt_list_key")
        want = fw_cfg.get(pin_key) if pin_key else None
        alt_want = fw_cfg.get(alt_key) if alt_key else None
        alt_list = tuple(fw_cfg.get(alt_list_key, ())) if alt_list_key else ()
        if want is None:
            entry["pin_status"] = "unpinned_ok"
        elif digest == want:
            entry["pin_status"] = "exact_pin"
        elif digest in alt_list:
            entry["pin_status"] = "registered_alt_pin"
        elif alt_want and digest == alt_want:
            entry["pin_status"] = "alt_stock_pin"
        else:
            entry["pin_status"] = "alt_zuxos_version"
            report["pin_mismatches"].append(
                f"{spec['macos_rel']}: got {digest[:16]}... (096 pin {want[:16]}...)"
            )

        if macos_out and spec["macos_rel"]:
            _copy_file(found, macos_out / spec["macos_rel"])
        if linux_fw_out and spec["linux_rel"]:
            _copy_file(found, linux_fw_out / spec["linux_rel"])
        report["files"].append(entry)

    # Optional: copy split ADSP firmware (adsp.mdt / adsp_dtb.mdt / adsp.b*) into Linux /lib/firmware
    # so Linux pmic_glink + qcom_battmgr can read battery percentage & charger online status live.
    if linux_fw_out and modem_dir and modem_dir.is_dir():
        img_dir = modem_dir / "image"
        if not img_dir.is_dir():
            img_dir = modem_dir / "IMAGE"
        if img_dir.is_dir():
            qcom_dst = linux_fw_out / "qcom/sm8750"
            for p in sorted(img_dir.iterdir()):
                lname = p.name.lower()
                if p.is_file() and (lname.startswith("adsp.") or lname.startswith("adsp_dtb.")):
                    _copy_file(p, qcom_dst / lname)
                    report["linux_adsp_copied"] += 1

    # Build TB322FC EFI/DARWIN/erhai-sensors.pack from read-only vendor_a/etc/sensors (+ optional persist + soc0)
    # so fresh installs have working Sm8750Sensors auto-rotation and ALS auto-brightness (Pitfall #82).
    pack_target = sensors_pack_out if sensors_pack_out is not None else (macos_out / "erhai-sensors.pack" if (build_sensors_pack and macos_out is not None) else None)
    if build_sensors_pack and pack_target is not None and vendor_dir is not None and vendor_dir.is_dir():
        try:
            sp_mod = _load_sensor_pack_mod()
            v_sensors = sp_mod.resolve_vendor_sensors_root(vendor_dir)
            p_reg: Path | None = None
            persist_warn: str | None = None
            if persist_dir is not None and persist_dir.is_dir():
                try:
                    p_reg = sp_mod.resolve_persist_registry_root(persist_dir)
                except FileNotFoundError as exc:
                    persist_warn = str(exc)
            sp_summary = sp_mod.build_elden_sensor_pack(
                vendor_sensors_root=v_sensors,
                out_path=pack_target,
                persist_root=p_reg,
                soc0_dir=soc0_dir,
            )
            report["sensors_pack"] = {
                "built": True,
                "path": str(pack_target),
                "size_bytes": sp_summary["size_bytes"],
                "file_count": sp_summary["file_count"],
                "vendor_json_count": sp_summary["vendor_json_count"],
                "has_registry": sp_summary["has_registry"],
                "registry_file_count": sp_summary["registry_file_count"],
                "soc0_source": sp_summary["soc0_source"],
                "sha256": sp_summary["sha256"],
                **({"warning": persist_warn} if persist_warn else {}),
            }
        except FileNotFoundError:
            report["sensors_pack"] = {"built": False, "path": None, "reason": "no_vendor_sensors_config"}
        except Exception as exc:
            report["sensors_pack"] = {"built": False, "path": None, "error": str(exc)}

    ok = not report["missing_required"] and not report["banned_hits"]
    if strict_pins and report["pin_mismatches"]:
        ok = False
    report["ok"] = ok
    return report


def _set_ro(dev: Path) -> None:
    subprocess.run(["blockdev", "--setro", str(dev)], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def mount_and_extract_devices(
    super_dev: Path | None,
    modem_dev: Path | None,
    *,
    slot: str,
    macos_out: Path | None,
    linux_fw_out: Path | None,
    cfg: dict,
    strict_pins: bool = False,
    persist_dev: Path | None = None,
    soc0_dir: Path | None = None,
    sensors_pack_out: Path | None = None,
    build_sensors_pack: bool = True,
) -> dict:
    """Mount TB322FC super/vendor_{a,b}, modem_{a,b}, and optional persist (sda6) strictly read-only, extract, and unmount cleanly."""
    slot_idx = 0 if slot == "a" else 1
    cleanups: list[list[str]] = []
    tmp = Path(tempfile.mkdtemp(prefix="elden-fw-mnt-"))
    vendor_mnt: Path | None = None
    modem_mnt: Path | None = None
    persist_mnt: Path | None = None
    persist_mount_warn: str | None = None
    try:
        if super_dev and super_dev.exists():
            _set_ro(super_dev)
            _geom, parts = parse_lp_partitions(super_dev, slot=slot_idx)
            vname = f"vendor_{slot}"
            part = parts.get(vname) or parts.get("vendor_a") or parts.get("vendor")
            if part and part.extents:
                if len(part.extents) == 1:
                    ext = part.extents[0]
                    fstype = detect_fs_type(super_dev, ext.offset_bytes)
                    loop_dev = subprocess.check_output(
                        [
                            "losetup",
                            "--find",
                            "--show",
                            "--read-only",
                            "--offset",
                            str(ext.offset_bytes),
                            "--sizelimit",
                            str(ext.size_bytes),
                            str(super_dev),
                        ],
                        text=True,
                    ).strip()
                    cleanups.append(["losetup", "-d", loop_dev])
                    vendor_mnt = tmp / "vendor"
                    vendor_mnt.mkdir()
                    mopts = "ro,noload" if fstype == "ext4" else "ro"
                    mcmd = ["mount", "-o", mopts]
                    if fstype in ("erofs", "ext4"):
                        mcmd += ["-t", fstype]
                    mcmd += [loop_dev, str(vendor_mnt)]
                    subprocess.run(mcmd, check=True)
                    cleanups.append(["umount", str(vendor_mnt)])
                else:
                    # Multi-extent vendor_a: create read-only dm-linear map if dmsetup is present
                    dm_name = f"elden_ro_{part.name}_{os.getpid()}"
                    table_lines = []
                    logical_sec = 0
                    for ext in part.extents:
                        n_sec = ext.size_bytes // LP_SECTOR
                        p_sec = ext.offset_bytes // LP_SECTOR
                        table_lines.append(f"{logical_sec} {n_sec} linear {super_dev} {p_sec}")
                        logical_sec += n_sec
                    subprocess.run(
                        ["dmsetup", "create", "--readonly", dm_name],
                        input=("\n".join(table_lines) + "\n").encode(),
                        check=True,
                    )
                    cleanups.append(["dmsetup", "remove", dm_name])
                    dm_path = Path(f"/dev/mapper/{dm_name}")
                    fstype = detect_fs_type(dm_path, 0)
                    vendor_mnt = tmp / "vendor"
                    vendor_mnt.mkdir()
                    mopts = "ro,noload" if fstype == "ext4" else "ro"
                    mcmd = ["mount", "-o", mopts]
                    if fstype in ("erofs", "ext4"):
                        mcmd += ["-t", fstype]
                    mcmd += [str(dm_path), str(vendor_mnt)]
                    subprocess.run(mcmd, check=True)
                    cleanups.append(["umount", str(vendor_mnt)])

        if modem_dev and modem_dev.exists():
            _set_ro(modem_dev)
            modem_mnt = tmp / "modem"
            modem_mnt.mkdir()
            subprocess.run(["mount", "-t", "vfat", "-o", "ro,shortname=lower", str(modem_dev), str(modem_mnt)], check=True)
            cleanups.append(["umount", str(modem_mnt)])

        if persist_dev and persist_dev.exists():
            # Strictly read-only mount of protected partition sda6 (`persist`) for factory IMU calibration
            _set_ro(persist_dev)
            pfst = detect_fs_type(persist_dev, 0)
            pmnt = tmp / "persist"
            pmnt.mkdir()
            popts = "ro,noload" if pfst == "ext4" else "ro"
            pcmd = ["mount", "-o", popts]
            if pfst in ("ext4", "erofs"):
                pcmd += ["-t", pfst]
            pcmd += [str(persist_dev), str(pmnt)]
            rc = subprocess.run(pcmd, check=False, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
            if rc.returncode == 0:
                persist_mnt = pmnt
                cleanups.append(["umount", str(pmnt)])
            else:
                persist_mount_warn = f"read-only mount of persist ({persist_dev}) skipped: {rc.stderr.strip() or rc.returncode}"

        rep = extract_from_roots(
            vendor_mnt,
            modem_mnt,
            macos_out=macos_out,
            linux_fw_out=linux_fw_out,
            cfg=cfg,
            strict_pins=strict_pins,
            persist_dir=persist_mnt,
            soc0_dir=soc0_dir,
            sensors_pack_out=sensors_pack_out,
            build_sensors_pack=build_sensors_pack,
        )
        if persist_mount_warn and isinstance(rep.get("sensors_pack"), dict):
            rep["sensors_pack"].setdefault("warning", persist_mount_warn)
        return rep
    finally:
        for cmd in reversed(cleanups):
            subprocess.run(cmd, check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        shutil.rmtree(tmp, ignore_errors=True)


def main() -> int:
    ap = argparse.ArgumentParser(description="Read-only TB322FC stock firmware extractor for elden-installer")
    ap.add_argument("--config", type=Path, default=DEFAULT_CONFIG, help="Path to elden_config.toml")
    ap.add_argument("--super-dev", type=Path, default=None, help="Block device/image for super (e.g. /dev/disk/by-partlabel/super)")
    ap.add_argument("--modem-dev", type=Path, default=None, help="Block device/image for modem_a (e.g. /dev/disk/by-partlabel/modem_a)")
    ap.add_argument("--persist-dev", type=Path, default=None, help="Optional block device/image for persist sda6 (strictly RO mount for IMU calibration)")
    ap.add_argument("--vendor-dir", type=Path, default=None, help="Pre-mounted/extracted vendor_a root directory")
    ap.add_argument("--modem-dir", type=Path, default=None, help="Pre-mounted/extracted modem_a root directory")
    ap.add_argument("--persist-dir", type=Path, default=None, help="Optional pre-mounted/extracted persist root directory")
    ap.add_argument("--soc0-dir", type=Path, default=Path("/sys/devices/soc0"), help="Optional /sys/devices/soc0 directory (falls back to verified TB322FC defaults)")
    ap.add_argument("--slot", choices=("a", "b"), default="a", help="Active Android A/B slot (default: a)")
    ap.add_argument("--macos-out", type=Path, default=Path("/run/elden-fw"), help="Output dir for macOS project.img firmware")
    ap.add_argument("--linux-fw-out", type=Path, default=Path("/lib/firmware"), help="Output dir for live Linux /lib/firmware")
    ap.add_argument("--sensors-pack-out", type=Path, default=None, help="Optional output path for erhai-sensors.pack (default: <macos-out>/erhai-sensors.pack)")
    ap.add_argument("--no-sensors-pack", action="store_true", help="Skip generating erhai-sensors.pack")
    ap.add_argument("--no-macos-out", action="store_true", help="Skip macOS firmware staging")
    ap.add_argument("--no-linux-fw-out", action="store_true", help="Skip Linux /lib/firmware staging")
    ap.add_argument("--strict-pins", action="store_true", help="Fail if any extracted file differs from .096 SHA-256 pin")
    ap.add_argument("--report-json", type=Path, default=None, help="Optional path to write JSON extraction report")
    args = ap.parse_args()

    cfg = tomllib.loads(args.config.read_text(encoding="utf-8"))
    macos_out = None if args.no_macos_out else args.macos_out
    linux_fw_out = None if args.no_linux_fw_out else args.linux_fw_out
    soc0_dir = args.soc0_dir if (args.soc0_dir and args.soc0_dir.is_dir()) else None

    if args.vendor_dir or args.modem_dir:
        report = extract_from_roots(
            args.vendor_dir,
            args.modem_dir,
            macos_out=macos_out,
            linux_fw_out=linux_fw_out,
            cfg=cfg,
            strict_pins=args.strict_pins,
            persist_dir=args.persist_dir,
            soc0_dir=soc0_dir,
            sensors_pack_out=args.sensors_pack_out,
            build_sensors_pack=not args.no_sensors_pack,
        )
    else:
        super_dev = args.super_dev or Path("/dev/disk/by-partlabel/super")
        modem_dev = args.modem_dev or Path(f"/dev/disk/by-partlabel/modem_{args.slot}")
        persist_dev = args.persist_dev or Path("/dev/disk/by-partlabel/persist")
        report = mount_and_extract_devices(
            super_dev,
            modem_dev,
            slot=args.slot,
            macos_out=macos_out,
            linux_fw_out=linux_fw_out,
            cfg=cfg,
            strict_pins=args.strict_pins,
            persist_dev=persist_dev,
            soc0_dir=soc0_dir,
            sensors_pack_out=args.sensors_pack_out,
            build_sensors_pack=not args.no_sensors_pack,
        )

    if args.report_json:
        args.report_json.parent.mkdir(parents=True, exist_ok=True)
        args.report_json.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    if report["banned_hits"]:
        print("FAIL ❌ Banned OnePlus (erhai) firmware detected:", file=sys.stderr)
        for hit in report["banned_hits"]:
            print(f"  - {hit}", file=sys.stderr)
        return 2
    if report["missing_required"]:
        print("FAIL ❌ Missing required TB322FC stock firmware:", file=sys.stderr)
        for miss in report["missing_required"]:
            print(f"  - {miss}", file=sys.stderr)
        return 1
    if not report["ok"]:
        print("FAIL ❌ Firmware pin mismatch (--strict-pins enabled):", file=sys.stderr)
        for mm in report["pin_mismatches"]:
            print(f"  - {mm}", file=sys.stderr)
        return 1

    ok_count = sum(1 for f in report["files"] if f["found"])
    print(f"PASS ✅ Extracted {ok_count}/{len(report['files'])} TB322FC firmware files (adsp={report['linux_adsp_copied']})")
    if report["pin_mismatches"]:
        print(f"  [INFO] {len(report['pin_mismatches'])} file(s) differ from .096 pin (alternate ZUXOS build):")
        for mm in report["pin_mismatches"]:
            print(f"    - {mm}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
