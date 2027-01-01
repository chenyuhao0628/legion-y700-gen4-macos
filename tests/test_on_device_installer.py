#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unit tests for Plan B (on-device Linux RAM installer) modules:
  - scripts/installer/elden_fw_extract.py (liblp super parser, FS magic detection, RO fw extraction & bans)
  - scripts/elden-installer-prep.py (bootimg v2 validation, locked-BL AVB signing, LUN4 boot_a-only XML)
  - scripts/installer/elden_tablet_install.py (power preflight, LUN0 GPT carve guard, boot_a readback flash)
"""
from __future__ import annotations

from contextlib import contextmanager
import hashlib
import http.server
import importlib.util
import json
from pathlib import Path
import shutil
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
import tomllib
import unittest
from unittest import mock
import uuid
import xml.etree.ElementTree as ET
import zlib

REPO_ROOT = Path(__file__).resolve().parent.parent
CONFIG_PATH = REPO_ROOT / "config/elden_config.toml"
BOARD_PATH = REPO_ROOT / "boards/elden/board.toml"


def _load(name: str, rel: str):
    p = REPO_ROOT / rel
    spec = importlib.util.spec_from_file_location(name, p)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


FW_EXT = _load("elden_fw_extract", "scripts/installer/elden_fw_extract.py")
PREP = _load("elden_installer_prep", "scripts/elden-installer-prep.py")
TAB = _load("elden_tablet_install", "scripts/installer/elden_tablet_install.py")
ENG = _load("elden_on_device_engine", "scripts/installer/elden_on_device_engine.py")
import elden_clock as CLOCK
import elden_firmware as FIRMWARE
BLD = _load("elden_installer_build", "scripts/builder/elden-installer-build.py")
CARVE = _load("elden_gpt_carve_planb", "scripts/elden_gpt_carve.py")
SIGN = _load("elden_sign_boot_planb", "scripts/elden-sign-boot.py")
PACK = _load("elden_pack_prebuilt_planb", "scripts/builder/elden-pack-prebuilt.py")
VERIFY = _load("verify_release_planb", "scripts/verify_release.py")
CFG = tomllib.loads(CONFIG_PATH.read_text(encoding="utf-8"))


def _make_synthetic_super(path: Path, part_name: str = "vendor_a", ext_offset_sec: int = 2048, ext_num_sec: int = 128) -> None:
    """Build a valid minimal AOSP liblp super image with 1 partition and EROFS superblock at extent 0."""
    meta_max = 65536
    geom = bytearray(52)
    struct.pack_into("<II", geom, 0, FW_EXT.LP_GEOM_MAGIC, 52)
    struct.pack_into("<III", geom, 40, meta_max, 2, 4096)
    geom[8:40] = hashlib.sha256(geom).digest()

    # Tables: 1 partition (52 B) + 1 extent (24 B)
    part_tbl = struct.pack("<36sIIII", part_name.encode().ljust(36, b"\x00"), 1, 0, 1, 0)
    ext_tbl = struct.pack("<QIQI", ext_num_sec, 0, ext_offset_sec, 0)
    tables = part_tbl + ext_tbl

    hdr = bytearray(128)
    struct.pack_into("<IHHI", hdr, 0, FW_EXT.LP_HDR_MAGIC, 10, 0, 128)
    struct.pack_into("<I", hdr, 44, len(tables))
    hdr[48:80] = hashlib.sha256(tables).digest()
    struct.pack_into("<III", hdr, 80, 0, 1, 52)       # partitions
    struct.pack_into("<III", hdr, 92, 52, 1, 24)      # extents
    struct.pack_into("<III", hdr, 104, len(tables), 0, 48)
    struct.pack_into("<III", hdr, 116, len(tables), 0, 64)
    hdr[12:44] = hashlib.sha256(hdr).digest()

    total_bytes = (ext_offset_sec + ext_num_sec) * 512
    buf = bytearray(total_bytes)
    buf[4096 : 4096 + 52] = geom
    buf[8192 : 8192 + 52] = geom
    buf[12288 : 12288 + 128] = hdr
    buf[12288 + 128 : 12288 + 128 + len(tables)] = tables
    # Plant EROFS magic at extent 0 + 1024
    struct.pack_into("<I", buf, ext_offset_sec * 512 + 1024, FW_EXT.EROFS_MAGIC)
    path.write_bytes(buf)


def _make_synthetic_boot_v2(path: Path, kernel_bytes: int = 8192, ramdisk_bytes: int = 8192, dtb_bytes: int = 4096) -> None:
    """Build a minimal valid Android bootimg v2 image."""
    pg = 4096
    hdr = bytearray(pg)
    hdr[0:8] = b"ANDROID!"
    struct.pack_into("<9I", hdr, 8, kernel_bytes, 0x8000, ramdisk_bytes, 0x1000000, 0, 0xF00000, 0x100, pg, 2)
    cmdline = b"rdinit=/init erhai.installer=1 console=tty0"
    hdr[64 : 64 + len(cmdline)] = cmdline
    struct.pack_into("<I", hdr, 1644, 1660)  # v2 header_size
    struct.pack_into("<I", hdr, 1648, dtb_bytes)

    def _pad(data: bytes) -> bytes:
        rem = len(data) % pg
        return data if rem == 0 else data + b"\x00" * (pg - rem)

    blob = bytes(hdr) + _pad(b"K" * kernel_bytes) + _pad(b"R" * ramdisk_bytes) + _pad(b"D" * dtb_bytes)
    path.write_bytes(blob)


from _gpt_fixtures import (
    make_gpt4,
    make_synthetic_android_v4_boot,
    make_synthetic_bootshim,
    make_synthetic_stage0,
    make_synthetic_stock_lun0_gpt,
    overlapping_pair,
)


_E2E_CRYPTO_CACHE: dict | None = None


def _get_e2e_rsa_keys() -> dict:
    global _E2E_CRYPTO_CACHE
    if _E2E_CRYPTO_CACHE is None:
        from cryptography.hazmat.primitives import serialization
        from cryptography.hazmat.primitives.asymmetric import rsa

        priv_key = rsa.generate_private_key(public_exponent=65537, key_size=4096)
        pem_bytes = priv_key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
        test_pk_sha1 = hashlib.sha1(SIGN.encode_avb_pubkey(priv_key.public_key())).hexdigest()
        oem_key = rsa.generate_private_key(public_exponent=65537, key_size=4096)
        _E2E_CRYPTO_CACHE = {
            "priv_key": priv_key,
            "pem_bytes": pem_bytes,
            "test_pk_sha1": test_pk_sha1,
            "oem_key": oem_key,
        }
    return _E2E_CRYPTO_CACHE


def _build_e2e_lun0_gpt(total_sectors: int = 123_500_000) -> tuple[bytes, int]:
    """Create valid TB322FC 512 GB LUN0 primary GPT (24 KiB) matching boards/elden/board.toml."""
    prot = CARVE.load_protected_contract(BOARD_PATH)
    last_usable = total_sectors - 6
    backup_lba = total_sectors - 1
    num_entries = 128
    entries = bytearray(4 * 4096)
    disk_guid = uuid.UUID("11223344-5566-4777-8888-99AABBCCDDEE")
    for idx, p in enumerate(prot):
        entries[idx * 128 : (idx + 1) * 128] = CARVE._pack_entry(
            CARVE.GUID_BASIC_DATA,
            CARVE._deterministic_part_guid(disk_guid, p["name"], p["first"]),
            p["first"],
            p["last"],
            0,
            p["name"],
        )
    entries[15 * 128 : 16 * 128] = CARVE._pack_entry(
        CARVE.GUID_BASIC_DATA,
        CARVE._deterministic_part_guid(disk_guid, "userdata", CARVE.USERDATA_FIRST_LBA),
        CARVE.USERDATA_FIRST_LBA,
        last_usable,
        0,
        "userdata",
    )
    ecrc = zlib.crc32(bytes(entries[: num_entries * 128])) & 0xFFFFFFFF
    hdr_wo = struct.pack(
        CARVE.GPT_HEADER_FMT,
        b"EFI PART", 0x00010000, 92, 0, 0,
        1, backup_lba, 6, last_usable, disk_guid.bytes_le,
        2, num_entries, 128, ecrc,
    )
    hcrc = zlib.crc32(hdr_wo) & 0xFFFFFFFF
    hdr_sec = (hdr_wo[:16] + struct.pack("<I", hcrc) + hdr_wo[20:]).ljust(4096, b"\x00")
    mbr = bytearray(4096)
    mbr[510:512] = b"\x55\xaa"
    return bytes(mbr) + hdr_sec + bytes(entries), backup_lba - 4


def _make_e2e_raw_esp_boot(*, elden_ramoops: bool = True) -> bytes:
    """Create a valid Android v2 raw boot image containing UEFI shim + ramoops constant."""
    shim = bytearray(4096)
    shim[:15] = b"UEFI SHIM armed"
    shim[64:72] = SIGN.ELDEN_RAMOOPS_BASE_U64 if elden_ramoops else SIGN.ERHAI_RAMOOPS_BASE_U64
    fv = b"_FVH" + b"\x00" * 4092
    kernel = bytes(shim) + fv
    hdr = bytearray(4096)
    hdr[0:8] = b"ANDROID!"
    struct.pack_into("<9I", hdr, 8, len(kernel), 0x8000, 0, 0x1000000, 0, 0xF00000, 0x100, 4096, 2)
    struct.pack_into("<I", hdr, 1644, 1660)
    return bytes(hdr) + kernel


def _make_e2e_signed_stock_boot(path: Path, signing_key, rollback_index: int) -> None:
    """Build a valid 96 MiB AVB-signed GKI v4 reference boot_{slot} with chosen key & rollback_index."""
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.asymmetric import padding

    raw = path.with_suffix(".raw")
    kernel = bytearray(8192)
    struct.pack_into("<IIQQQ", kernel, 0, 0xFA405A4D, 0x14000040, 0, len(kernel), 0xA)
    kernel[56:60] = b"ARMd"
    raw.write_bytes(BLD.write_gki_v4_boot(bytes(kernel)))
    payload = raw.read_bytes()
    orig_size = len(payload)
    vb_off = SIGN.round_up(orig_size, 4096)
    salt = b"\x11" * 32
    desc_blob = (
        SIGN.make_hash_desc("boot", payload, salt)
        + SIGN.make_prop_desc("com.android.build.boot.os_version", "15")
        + SIGN.make_prop_desc("com.android.build.boot.security_patch", "2025-12-01")
    )
    pk_blob = SIGN.encode_avb_pubkey(signing_key.public_key())
    aux_raw = desc_blob + pk_blob
    aux_sz = SIGN.round_up(len(aux_raw), 64)
    aux = aux_raw.ljust(aux_sz, b"\0")
    auth_sz = SIGN.round_up(32 + 512, 64)
    header = struct.pack(
        ">4sIIQQIQQQQQQQQQQQII48s80s",
        b"AVB0", 1, 0, auth_sz, aux_sz, 2,
        0, 32, 32, 512,
        len(desc_blob), len(pk_blob), 0, 0,
        0, len(desc_blob),
        rollback_index, 0, 0,
        b"avbtool 1.3.0".ljust(48, b"\0"), b"\0" * 80,
    )
    signed_payload = header + aux
    auth = (
        hashlib.sha256(signed_payload).digest()
        + signing_key.sign(signed_payload, padding.PKCS1v15(), hashes.SHA256())
    ).ljust(auth_sz, b"\0")
    vbmeta = header + auth + aux
    footer = struct.pack(">4sIIQQQ28s", b"AVBf", 1, 0, orig_size, vb_off, len(vbmeta), b"\0" * 28)
    out = bytearray(SIGN.PARTITION_BYTES)
    out[:orig_size] = payload
    out[vb_off : vb_off + len(vbmeta)] = vbmeta
    out[-64:] = footer
    path.write_bytes(out)
    raw.unlink()


class _SyntheticE2EOps(ENG.DeviceOps):
    def __init__(self, cfg, esp_root: Path, *, bad_shim: bool = False):
        super().__init__(cfg)
        self.esp_root = esp_root
        self.bad_shim = bad_shim
        self.formatted_esp = 0
        self.zeroed_nvram = 0
        self.ro_calls: list[bool] = []
        self.last_verified_fw: dict[str, Path] = {}

    def check_assembly(self) -> None:
        pass

    def set_lun0_ro(self, readonly: bool) -> None:
        self.ro_calls.append(readonly)

    def refresh_partlabels(self) -> None:
        pass

    def format_esp_fat32(self) -> None:
        self.formatted_esp += 1
        if self.esp_root.exists():
            shutil.rmtree(self.esp_root)
        self.esp_root.mkdir(parents=True)

    def zero_nvram(self) -> None:
        self.zeroed_nvram += 1
        super().zero_nvram()

    @contextmanager
    def mount_esp(self, *, writable: bool = False):
        self.esp_root.mkdir(parents=True, exist_ok=True)
        yield self.esp_root

    def build_project_and_system(
        self,
        *,
        mode,
        hydrated_out,
        verified_fw,
        recipe_toml,
        downloads_dir,
        work_dir,
        esp_scan_dir,
        progress_cb,
    ):
        assert (hydrated_out / "UniXNU.efi").is_file()
        assert (hydrated_out / "erhai-esp.fd").is_file()
        assert len(verified_fw) == 13
        assert "Library/Firmware/Adreno830/gen80000_sqe.fw" in verified_fw
        assert "Library/Firmware/Adreno830/gen80000_aqe.fw" in verified_fw
        self.last_verified_fw = dict(verified_fw)
        out_d = work_dir / "assembled"
        out_d.mkdir(parents=True, exist_ok=True)
        raw_boot = out_d / "boot-elden-esp-raw.img"
        raw_boot.write_bytes(_make_e2e_raw_esp_boot(elden_ramoops=not self.bad_shim))
        boot_bin = out_d / "BOOT.BIN"
        boot_bin.write_bytes(f"BOOTBIN-{mode}".encode())
        ver_f = out_d / "VERSION"
        ver_f.write_text(json.dumps({"disk_bytes": 1 << 30, "mode": mode}) + "\n")
        scan_disk = out_d / "disk.json"
        scan_disk.write_text('{"main":{"volumes":[{"role":1,"uuid":"AAA"}]}}\n')
        scan_inv = out_d / "root-inventory.json"
        scan_inv.write_text('{"records":[]}\n')
        scan_tc = out_d / "apple.trustcache"
        scan_tc.write_bytes(b"TC")
        if mode == "update":
            assert esp_scan_dir is not None and (esp_scan_dir / "disk.json").is_file()
        progress_cb(3, 85, 20, 100, "assembled")
        return {
            "boot_bin": boot_bin,
            "raw_esp_boot": raw_boot,
            "unixnu_efi": hydrated_out / "UniXNU.efi",
            "version_file": ver_f,
            "scan_files": {
                "disk.json": scan_disk,
                "root-inventory.json": scan_inv,
                "apple.trustcache": scan_tc,
                "recipe.toml": recipe_toml,
            },
        }


class _OnDeviceE2EHarness:
    """Shared self-contained HTTP + GPT + firmware + AVB fixture for split on-device E2E tests."""

    def __enter__(self) -> "_OnDeviceE2EHarness":
        from contextlib import ExitStack

        self._stack = ExitStack()
        keys = _get_e2e_rsa_keys()
        self.priv_key = keys["priv_key"]
        self.oem_key = keys["oem_key"]
        self.test_pk_sha1 = keys["test_pk_sha1"]

        self.root = Path(self._stack.enter_context(tempfile.TemporaryDirectory()))
        self.key_path = self.root / "test_aosp_key.pem"
        self.key_path.write_bytes(keys["pem_bytes"])

        http_dir = self.root / "http-release"
        http_dir.mkdir()
        (http_dir / "adreno").mkdir()
        self.src_stage = self.root / "prebuilt-src"
        for sub in ("boot", "kernel", "userland"):
            (self.src_stage / sub).mkdir(parents=True)
        (self.src_stage / "boot/UniXNU.efi").write_bytes(b"MZ-UNIXNU-TEST")
        (self.src_stage / "boot/erhai-esp.fd").write_bytes(b"FD-TEST")
        (self.src_stage / "kernel/placeholder.o").write_bytes(b"OBJ-TEST")
        (self.src_stage / "userland/helper.sh").write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
        PACK._pack_tar_zst(
            [("UniXNU.efi", self.src_stage / "boot/UniXNU.efi", 0o644),
             ("erhai-esp.fd", self.src_stage / "boot/erhai-esp.fd", 0o644)],
            http_dir / "elden-prebuilt-boot.tar.zst",
        )
        PACK._pack_tar_zst([("native-kexts/placeholder.o", self.src_stage / "kernel/placeholder.o", 0o644)],
                           http_dir / "elden-prebuilt-kernel.tar.zst")
        PACK._pack_tar_zst([("utilities/install/helper.sh", self.src_stage / "userland/helper.sh", 0o755)],
                           http_dir / "elden-prebuilt-userland.tar.zst")
        manifest = {
            "format": 1,
            "board": "elden",
            "profile": "gpu_touch_wifi_usb_s4b6b_dpuflip",
            "upstream_commit": "deadbeef1234",
            "archives": {
                k: {"filename": fn, "bytes": (http_dir / fn).stat().st_size, "sha256": PACK.sha256_file(http_dir / fn)}
                for k, fn in PACK.ARCHIVE_NAMES.items()
            },
        }
        (http_dir / "prebuilt-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        sums_lines = [
            f"{PACK.sha256_file(http_dir / fn)}  {fn}"
            for fn in ("prebuilt-manifest.json", *PACK.ARCHIVE_NAMES.values())
        ]
        (http_dir / "PREBUILT-SHA256SUMS").write_text("\n".join(sums_lines) + "\n", encoding="utf-8")
        self.stale_sums_path = self.root / "STALE-PREBUILT-SHA256SUMS"
        self.stale_sums_path.write_text(
            "\n".join(f"{'0' * 64}  {fn}" for fn in ("prebuilt-manifest.json", *PACK.ARCHIVE_NAMES.values())) + "\n",
            encoding="utf-8",
        )

        self.fw_dir = self.root / "elden_fw"
        for sub in ("elden_gpu_fw", "elden_video_fw", "elden_audio_fw", "elden_touch_fw", "elden_wifi_fw"):
            (self.fw_dir / sub).mkdir(parents=True)
        fw_blobs = {
            "elden_gpu_fw/gen80000_zap.mbn": b"Z" * 12088,
            "elden_gpu_fw/gen80000_gmu.bin": b"G" * 8192,
            "elden_video_fw/vpu35_4v.mbn": b"V" * 2392776,
            "elden_audio_fw/aw882xx_acf.bin": b"A" * 1792,
            "elden_touch_fw/novatek_ts_csot_3k_fw.bin": b"T" * 20000,
            "elden_wifi_fw/amss20.bin": b"M" * 1_050_000,
            "elden_wifi_fw/phy_ucode20.elf": b"P" * 5000,
            "elden_wifi_fw/aux_ucode20.elf": b"X" * 5000,
            "elden_wifi_fw/bdwlan.elf": b"B" * 20000,
            "elden_wifi_fw/regdb.bin": b"R" * 2000,
            "elden_wifi_fw/qdss_trace_config_v2.cfg": b"Q" * 200,
        }
        for rel, data in fw_blobs.items():
            (self.fw_dir / rel).write_bytes(data)
        sqe_blob = b"S" * 111892
        aqe_blob = b"E" * 25340
        (http_dir / "adreno/gen80000_sqe.fw").write_bytes(sqe_blob)
        (http_dir / "adreno/gen80000_aqe.fw").write_bytes(aqe_blob)

        def _h(b: bytes) -> str:
            return hashlib.sha256(b).hexdigest()

        self.test_repo = self.root / "test-elden-repo"
        (self.test_repo / "config").mkdir(parents=True)
        (self.test_repo / "boards").symlink_to(REPO_ROOT / "boards")
        (self.test_repo / "scripts").symlink_to(REPO_ROOT / "scripts")
        cfg_text = CONFIG_PATH.read_text(encoding="utf-8")
        repls = {
            CFG["firmware"]["zap_mbn_sha256"]: _h(fw_blobs["elden_gpu_fw/gen80000_zap.mbn"]),
            CFG["firmware"]["vpu35_mbn_sha256"]: _h(fw_blobs["elden_video_fw/vpu35_4v.mbn"]),
            CFG["firmware"]["aw88461_acf_sha256"]: _h(fw_blobs["elden_audio_fw/aw882xx_acf.bin"]),
            CFG["firmware"]["gmu_bin_sha256"]: _h(fw_blobs["elden_gpu_fw/gen80000_gmu.bin"]),
            CFG["firmware"]["sqe_fw_sha256"]: _h(sqe_blob),
            CFG["firmware"]["aqe_fw_sha256"]: _h(aqe_blob),
            CFG["firmware"]["touch_fw_sha256"]: _h(fw_blobs["elden_touch_fw/novatek_ts_csot_3k_fw.bin"]),
            CFG["firmware"]["wifi_amss_sha256"]: _h(fw_blobs["elden_wifi_fw/amss20.bin"]),
            CFG["firmware"]["wifi_phy_ucode_sha256"]: _h(fw_blobs["elden_wifi_fw/phy_ucode20.elf"]),
            CFG["firmware"]["wifi_aux_ucode_sha256"]: _h(fw_blobs["elden_wifi_fw/aux_ucode20.elf"]),
            CFG["firmware"]["wifi_bdwlan_sha256"]: _h(fw_blobs["elden_wifi_fw/bdwlan.elf"]),
            CFG["firmware"]["wifi_regdb_sha256"]: _h(fw_blobs["elden_wifi_fw/regdb.bin"]),
            CFG["firmware"]["wifi_qdss_sha256"]: _h(fw_blobs["elden_wifi_fw/qdss_trace_config_v2.cfg"]),
        }
        for old_h, new_h in repls.items():
            cfg_text = cfg_text.replace(old_h, new_h)
        (self.test_repo / "config/elden_config.toml").write_text(cfg_text, encoding="utf-8")

        class QuietHandler(http.server.SimpleHTTPRequestHandler):
            def __init__(self, *a, **kw):
                super().__init__(*a, directory=str(http_dir), **kw)

            def log_message(self, fmt, *a):
                pass

        self.httpd = socketserver.TCPServer(("127.0.0.1", 0), QuietHandler)
        self.port = self.httpd.server_address[1]
        self._http_thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self._http_thread.start()
        self._stack.callback(self.httpd.server_close)
        self._stack.callback(self.httpd.shutdown)

        self.lun0_img = self.root / "lun0.img"
        self.pri_gpt, self.bak_start_lba = _build_e2e_lun0_gpt()
        with self.lun0_img.open("wb") as f:
            f.write(self.pri_gpt)
            f.seek(self.bak_start_lba * 4096)
            f.write(self.pri_gpt[8192:])
            tail = bytearray(self.pri_gpt[4096:8192])
            struct.pack_into("<QQ", tail, 24, self.bak_start_lba + 4, 1)
            struct.pack_into("<Q", tail, 72, self.bak_start_lba)
            struct.pack_into("<I", tail, 16, 0)
            struct.pack_into("<I", tail, 16, zlib.crc32(tail[:92]))
            f.write(tail)
        self.orig_protected_bytes = self.pri_gpt[2 * 4096 : 2 * 4096 + 15 * 128]

        self.pl_dir = self.root / "partlabels"
        self.pl_dir.mkdir()
        self.boot_a_img = self.pl_dir / "boot_a"
        self.boot_b_img = self.pl_dir / "boot_b"
        _make_e2e_signed_stock_boot(self.boot_a_img, self.priv_key, rollback_index=0)
        _make_e2e_signed_stock_boot(self.boot_b_img, self.priv_key, rollback_index=0)
        self.cmdline_a = self.root / "abl-cmdline-a"
        self.cmdline_a.write_text("androidboot.slot_suffix=_a androidboot.verifiedbootstate=green\n")
        self.cmdline_b = self.root / "abl-cmdline-b"
        self.cmdline_b.write_text("androidboot.slot_suffix=_b androidboot.verifiedbootstate=green\n")
        self.cmdline_orange = self.root / "abl-cmdline-orange"
        self.cmdline_orange.write_text(
            "androidboot.slot_suffix=_a androidboot.verifiedbootstate=orange androidboot.flash.locked=0\n"
        )

        self.nvram_img = self.root / "nvram.img"
        self.nvram_img.write_bytes(b"\xAA" * (8 * 1024 * 1024))
        self.esp_dir = self.root / "esp_fs"
        self.esp_dir.mkdir()
        self.ps_dir = self.root / "power_supply"
        (self.ps_dir / "bat").mkdir(parents=True)
        (self.ps_dir / "bat/type").write_text("Battery\n")
        (self.ps_dir / "bat/capacity").write_text("88\n")
        (self.ps_dir / "usb").mkdir(parents=True)
        (self.ps_dir / "usb/type").write_text("USB_PD\n")
        (self.ps_dir / "usb/online").write_text("1\n")
        self.fw_report = self.root / "fw-extract.json"
        self.fw_report.write_text(json.dumps({"ok": True, "files": [{"found": True}] * 14}) + "\n")

        slot_tool = self.root / "fake-up/tools/installer/boot_slot.py"
        slot_tool.parent.mkdir(parents=True)
        slot_tool.write_text(
            "from pathlib import Path\n"
            "root = Path(__file__).resolve().parents[3]\n"
            "assert not (root / 'installer-hold').exists()\n"
            "assert (root / 'elden-installer-busy').is_file()\n"
            "print('boot_a marked as started successfully in both copies of the GPT')\n"
        )

        self._stack.enter_context(mock.patch.object(SIGN, "EXPECTED_PUBKEY_SHA1", self.test_pk_sha1))
        self._stack.enter_context(mock.patch.object(PACK, "verify_prebuilt_dist", return_value=[]))
        self._stack.enter_context(mock.patch.object(
            ENG,
            "_load_mod",
            side_effect=lambda name, path: (
                PACK if name == "elden_pack_prebuilt" else _load(name, str(path.resolve().relative_to(REPO_ROOT)))
            ),
        ))
        self._stack.enter_context(mock.patch.object(
            TAB,
            "_load_module",
            side_effect=lambda name, path: (
                SIGN if name == "elden_sign_boot" else (CARVE if name == "elden_gpt_carve" else PACK)
            ),
        ))
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self._stack.close()

    def make_cfg(
        self,
        mode: str,
        work_sub: str,
        *,
        cmdline: Path | None = None,
        unlocked: bool | None = None,
    ) -> ENG.EngineConfig:
        return ENG.EngineConfig(
            mode=mode,
            layout="macos",
            region="zh_CN",
            account={"user": "alice", "password": "secret"},
            release_source=f"http://127.0.0.1:{self.port}",
            upstream_adreno_source=f"http://127.0.0.1:{self.port}/adreno",
            unlocked=unlocked,
            lun0_dev=self.lun0_img,
            lun4_dev=self.root / "lun4.img",
            userdata_dev=self.root / "userdata.img",
            partlabel_dir=self.pl_dir,
            cmdline_path=cmdline or self.cmdline_a,
            esp_dev=self.esp_dir,
            nvram_dev=self.nvram_img,
            macos_dev=self.root / "macos.img",
            power_sysfs=self.ps_dir,
            fw_dir=self.fw_dir,
            fw_report=self.fw_report,
            prebuilt_sums=self.stale_sums_path,
            aosp_testkey=self.key_path,
            elden_repo=self.test_repo,
            upstream_repo=self.root / "fake-up",
            work_root=self.root / work_sub,
            installer_hold_path=self.root / ENG.DEFAULT_INSTALLER_HOLD.name,
            installer_active_path=self.root / ENG.DEFAULT_INSTALLER_ACTIVE.name,
        )

    def make_ops(self, cfg: ENG.EngineConfig, *, bad_shim: bool = False) -> _SyntheticE2EOps:
        return _SyntheticE2EOps(cfg, self.esp_dir, bad_shim=bad_shim)

    @staticmethod
    def read_head(path: Path, n: int) -> bytes:
        with path.open("rb") as fh:
            return fh.read(n)

    def seed_installed_macos(self) -> dict:
        cfg = self.make_cfg("install", "w-seed-install")
        return ENG.run_on_device_install(cfg, ops=self.make_ops(cfg))


class TestPlanBOnDeviceInstaller(unittest.TestCase):
    def test_gunyah_fallback_budget_includes_both_active_boot_copies(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            inputs = dict(unixnu_efi=root / "loader", boot_bin=root / "boot", version_file=root / "version")
            for key, path in inputs.items():
                path.write_text(key)
            size = inputs["boot_bin"].stat().st_size
            for paired, copies, expect_prev in ((False, 2, True), (True, 2, False), (True, 3, True)):
                esp = root / f"esp-{paired}-{copies}"
                usage = mock.Mock(free=32 * 1024 * 1024 + copies * size)
                with mock.patch.object(ENG.shutil, "disk_usage", return_value=usage):
                    ENG._atomic_write_esp_payload(esp, dict(inputs, factory_docker=paired))
                self.assertEqual((esp / "EFI/DARWIN/BOOT.PREV.BIN").exists(), expect_prev)
                self.assertEqual((esp / "EFI/UniXNU/BOOT.BIN").exists(), paired)

    def test_gunyah_esp_checks_every_copy_and_rolls_back_on_mismatch(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            esp = root / "esp"
            inputs = dict(unixnu_efi=root / "loader", boot_bin=root / "boot", version_file=root / "version")
            for key, path in inputs.items():
                path.write_text(key)
            targets = {"EFI/BOOT/BOOTAA64.EFI": "unixnu_efi", "EFI/UniXNU/UniXNU.efi": "unixnu_efi",
                       "EFI/UniXNU/BOOT.BIN": "boot_bin", "EFI/DARWIN/BOOT.BIN": "boot_bin",
                       "EFI/DARWIN/VERSION": "version_file"}
            for name in targets:
                (esp / name).parent.mkdir(parents=True, exist_ok=True)
                (esp / name).write_text("old-" + name)
            digest = ENG._file_sha
            def corrupt(path):
                if path == esp / "EFI/UniXNU/BOOT.BIN":
                    return b"wrong"
                return digest(path)
            with mock.patch.object(ENG, "_file_sha", side_effect=corrupt), self.assertRaisesRegex(RuntimeError, "readback"):
                ENG._atomic_write_esp_payload(esp, dict(inputs, factory_docker=True))
            for name in targets:
                self.assertEqual((esp / name).read_text(), "old-" + name)
            ENG._atomic_write_esp_payload(esp, dict(inputs, factory_docker=True))
            for name, key in targets.items():
                self.assertEqual((esp / name).read_text(), key)

    def test_liblp_super_parser_and_fs_detection(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            img = Path(td) / "super.img"
            _make_synthetic_super(img, "vendor_a", ext_offset_sec=2048, ext_num_sec=128)
            geom, parts = FW_EXT.parse_lp_partitions(img, slot=0)
            self.assertEqual(geom["slot_count"], 2)
            self.assertIn("vendor_a", parts)
            vp = parts["vendor_a"]
            self.assertEqual(len(vp.extents), 1)
            self.assertEqual(vp.extents[0].offset_bytes, 2048 * 512)
            self.assertEqual(vp.extents[0].size_bytes, 128 * 512)
            self.assertEqual(FW_EXT.detect_fs_type(img, vp.extents[0].offset_bytes), "erofs")

            # Corrupt header checksum must fail cleanly
            bad = bytearray(img.read_bytes())
            bad[12288 + 12] ^= 0xFF
            bad_img = Path(td) / "bad_super.img"
            bad_img.write_bytes(bad)
            with self.assertRaises(ValueError):
                FW_EXT.parse_lp_partitions(bad_img, slot=0)

    def test_ro_firmware_extractor_stages_dual_targets_and_blocks_oneplus(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            vdir = root / "vendor"
            mdir = root / "modem"
            (vdir / "firmware").mkdir(parents=True)
            (mdir / "image/peach").mkdir(parents=True)
            for name in ("gen80000_zap.mbn", "vpu35_4v.mbn", "aw882xx_acf.bin", "novatek_ts_csot_3k_fw.bin"):
                (vdir / "firmware" / name).write_bytes(f"elden-{name}".encode())
            for name in ("amss20.bin", "phy_ucode20.elf", "aux_ucode20.elf", "bdwlan.elf", "regdb.bin", "qdss_trace_config_v2.cfg"):
                (mdir / "image/peach" / name).write_bytes(f"peach-{name}".encode())
            (mdir / "image/tmel_peach_20.elf").write_bytes(b"tmel-fw")
            (mdir / "image/adsp.mdt").write_bytes(b"adsp-mdt")

            mac_out = root / "macos-fw"
            lin_out = root / "linux-fw"
            rep = FW_EXT.extract_from_roots(vdir, mdir, macos_out=mac_out, linux_fw_out=lin_out, cfg=CFG, strict_pins=False)
            self.assertTrue(rep["ok"], rep)
            self.assertEqual(rep["missing_required"], [])
            self.assertEqual(rep["banned_hits"], [])
            self.assertEqual(rep["linux_adsp_copied"], 1)
            # Verify dual staging: macOS project.img layout + Linux ath12k PEACH/hw2.0 + novatek
            self.assertTrue((mac_out / "elden_audio_fw/aw882xx_acf.bin").is_file())
            self.assertTrue((mac_out / "elden_video_fw/vpu35_4v.mbn").is_file())
            self.assertTrue((lin_out / "novatek_ts_csot_3k_fw.bin").is_file())
            self.assertTrue((lin_out / "ath12k/PEACH/hw2.0/amss.bin").is_file())
            self.assertTrue((lin_out / "ath12k/PEACH/hw2.0/m3.bin").is_file())
            self.assertTrue((lin_out / "ath12k/PEACH/hw2.0/aux_ucode.bin").is_file())
            self.assertTrue((lin_out / "ath12k/PEACH/hw2.0/board.bin").is_file())
            self.assertTrue((lin_out / "ath12k/PEACH/hw2.0/qdss_trace_config.bin").is_file())
            self.assertTrue((lin_out / "ath12k/PEACH/hw2.0/tmel.bin").is_file())
            self.assertTrue((lin_out / "qcom/sm8750/adsp.mdt").is_file())

            # Hard ban test: inject a banned OnePlus hash in cfg and confirm extractor blocks it
            bad_cfg = {"firmware": dict(CFG["firmware"])}
            bad_cfg["firmware"]["oplus_zap_sha256_banned"] = FW_EXT.sha256_file(vdir / "firmware/gen80000_zap.mbn")
            rep_bad = FW_EXT.extract_from_roots(vdir, mdir, macos_out=root / "m2", linux_fw_out=root / "l2", cfg=bad_cfg)
            self.assertFalse(rep_bad["ok"])
            self.assertEqual(len(rep_bad["banned_hits"]), 1)

            # Registered alternate ZUXOS batch (.063-style *_alt_sha256) must pass strict_pins=True
            alt_cfg = {"firmware": dict(CFG["firmware"])}
            for spec in FW_EXT.MACOS_FW_SPECS:
                pk = spec.get("pin_key")
                if not pk:
                    continue
                if spec["source"] == "vendor":
                    p = vdir / spec["candidates"][0]
                else:
                    p = mdir / spec["candidates"][0]
                if not p.is_file():
                    continue
                h = FW_EXT.sha256_file(p)
                if spec.get("alt_list_key"):
                    alt_cfg["firmware"][pk] = "0" * 64
                    alt_cfg["firmware"][spec["alt_list_key"]] = [h]
                else:
                    alt_cfg["firmware"][pk] = h
            rep_alt = FW_EXT.extract_from_roots(vdir, mdir, macos_out=root / "m3", linux_fw_out=root / "l3", cfg=alt_cfg, strict_pins=True)
            self.assertTrue(rep_alt["ok"], rep_alt)
            self.assertEqual(rep_alt["pin_mismatches"], [])
            alt_statuses = {f["macos_rel"]: f["pin_status"] for f in rep_alt["files"] if f["macos_rel"]}
            self.assertEqual(alt_statuses["elden_gpu_fw/gen80000_zap.mbn"], "registered_alt_pin")
            self.assertEqual(alt_statuses["elden_video_fw/vpu35_4v.mbn"], "registered_alt_pin")

    def test_installer_prep_v2_validation_and_boot_a_only_xml_passes_verify_release(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            img = root / "elden-installer.img"
            _make_synthetic_boot_v2(img)
            info = PREP.inspect_android_boot_v2(img)
            self.assertEqual(info["header_version"], 2)
            self.assertEqual(info["page_size"], 4096)
            self.assertGreater(info["free_avb_bytes"], 90_000_000)

            xml_path = root / "flash_installer_boot_a.xml"
            PREP.write_boot_a_only_xml(xml_path, "elden-installer-signed.img", CFG)
            tree = ET.parse(xml_path)
            progs = tree.findall("program")
            self.assertEqual(len(progs), 1)
            self.assertEqual(progs[0].attrib["physical_partition_number"], "4")
            self.assertEqual(progs[0].attrib["label"], "boot_a")
            self.assertEqual(progs[0].attrib["start_sector"], "113318")
            self.assertEqual(progs[0].attrib["num_partition_sectors"], "24576")
            # Must pass verify_release.py's XML redline gate with allow_boot_a=True (and block without it!)
            errs_blocked, _ = VERIFY.check_qdl_xml(xml_path, CFG)
            self.assertTrue(any("--allow-boot-a" in e for e in errs_blocked), errs_blocked)
            errs, _warns = VERIFY.check_qdl_xml(xml_path, CFG, allow_boot_a=True)
            self.assertEqual(errs, [], errs)

            # Reject oversized payload (> 96 MiB - 64 KiB)
            bad = root / "bad.img"
            bad.write_bytes(b"NOTABOOT" + b"\x00" * 4096)
            with self.assertRaises(ValueError):
                PREP.inspect_android_boot_v2(bad)

    def test_tablet_install_power_guard_prebuilt_sums_and_state_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            # Power sysfs: low battery without charger -> unsafe; with charger -> safe
            ps = root / "power_supply"
            (ps / "battery").mkdir(parents=True)
            (ps / "battery/type").write_text("Battery\n")
            (ps / "battery/capacity").write_text("32\n")
            (ps / "usb").mkdir(parents=True)
            (ps / "usb/type").write_text("USB_PD\n")
            (ps / "usb/online").write_text("0\n")
            self.assertFalse(TAB.read_linux_power_status(ps).safe_to_flash)
            (ps / "usb/online").write_text("1\n")
            self.assertTrue(TAB.read_linux_power_status(ps).safe_to_flash)
            (ps / "usb/online").write_text("0\n")
            (ps / "battery/capacity").write_text("65\n")
            self.assertTrue(TAB.read_linux_power_status(ps).safe_to_flash)

            # PREBUILT-SHA256SUMS parser
            sums = root / "PREBUILT-SHA256SUMS"
            h = "a" * 64
            sums.write_text(
                f"{h}  elden-prebuilt-boot.tar.zst\n"
                f"{h}  elden-prebuilt-kernel.tar.zst\n"
                f"{h}  elden-prebuilt-userland.tar.zst\n"
                f"{h}  prebuilt-manifest.json\n"
            )
            parsed = TAB.parse_prebuilt_sums(sums)
            self.assertEqual(len(parsed), 4)

            # Atomic resumable state round-trip
            esp = root / "esp"
            TAB.save_resumable_state(esp, {"completed": ["extract_fw", "carve_gpt"], "board": "elden"})
            loaded = TAB.load_resumable_state(esp)
            self.assertEqual(loaded["completed"], ["extract_fw", "carve_gpt"])

            # apply_carved_gpt refuses wrong primary GPT size (must be exact 24,576 B = LBA 0..5)
            with self.assertRaises(ValueError):
                TAB.apply_carved_gpt(
                    root / "fake_lun0",
                    {"primary_gpt_bytes": b"\x00" * 28672, "backup_gpt_bytes": b"\x00" * 20480, "backup_start_lba": 120000000},
                    dry_run=True,
                )

    def test_installer_builder_compliance_audit_and_boot_v2_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            # Clean tree passes
            (root / "init").write_text(BLD.generate_elden_init_script(900), encoding="utf-8")
            (root / "lib/firmware").mkdir(parents=True)
            (root / "bin").mkdir()
            (root / "bin/busybox").write_bytes(b"\x7fELF")
            self.assertEqual(BLD.audit_initramfs_compliance(root), [])
            # Injecting proprietary firmware or host path MUST fail
            (root / "lib/firmware/amss20.bin").write_bytes(b"fw")
            (root / "etc").mkdir()
            (root / "etc/bad.conf").write_text("home=/" + "Users/someone/dev\n", encoding="utf-8")
            errs = BLD.audit_initramfs_compliance(root)
            self.assertTrue(any("amss20" in e for e in errs), errs)
            self.assertTrue(any("PRIVACY" in e for e in errs), errs)

            # write_v2_boot <-> inspect_android_boot_v2 round-trip
            img = root / "packed.img"
            img.write_bytes(BLD.write_v2_boot(b"K" * 5000, b"R" * 7000, b"D" * 3000, b"rdinit=/init erhai.installer=1"))
            info = PREP.inspect_android_boot_v2(img)
            self.assertEqual(info["kernel_size"], 5000)
            self.assertEqual(info["ramdisk_size"], 7000)
            self.assertEqual(info["dtb_size"], 3000)
            self.assertIn("erhai.installer=1", info["cmdline"])

            # write_gki_v4_boot <-> inspect_android_boot (Pitfall #70 GKI v4 contract)
            arm64_kernel = bytearray(8192)
            arm64_kernel[56:60] = b"ARMd"
            gki_img = root / "packed_gki_v4.img"
            gki_img.write_bytes(BLD.write_gki_v4_boot(bytes(arm64_kernel)))
            gki_info = PREP.inspect_installer_boot_image(gki_img)
            self.assertEqual(gki_info["header_version"], 4)
            self.assertEqual(gki_info["header_size"], 1584)
            self.assertEqual(gki_info["ramdisk_size"], 0)
            self.assertEqual(gki_info["kernel_size"], 8192)
            with self.assertRaises(ValueError):
                BLD.write_gki_v4_boot(b"\x1f\x8b\x08\x00" + b"\x00" * 4092)  # compressed gzip must be rejected for GKI v4

            # FreeType 2 UI sources, performance CPU governor, & dynamic A/B slot parsing in /init
            init_sh = BLD.generate_elden_init_script(900)
            self.assertIn("scaling_governor", init_sh)
            self.assertIn("performance", init_sh)
            self.assertIn("elden_on_device_engine.py --detect-slot", init_sh)
            self.assertIn("export ELDEN_INSTALLER_SLOT", init_sh)
            self.assertIn("--slot", init_sh)
            self.assertTrue((REPO_ROOT / "scripts/builder/elden-ui/ui.c").is_file())
            self.assertTrue((REPO_ROOT / "scripts/builder/elden-ui/lv_conf.h").is_file())

            compile(BLD.PYTHON_SMOKE, "installer-smoke", "exec")
            # Verify builder stages the upstream helper/shim files.
            bld_src = (REPO_ROOT / "scripts/builder/elden-installer-build.py").read_text(encoding="utf-8")
            for rel_need in (
                "boot/darwin/shim.c",
                "boot/menu/config.py",
                "drivers/soc/usb/host/tooling/k27/xhci-abi.py",
                "tools/boot-build-diagnostics.py",
            ):
                self.assertIn(rel_need, bld_src)
            # Verify elden-installer-prep.py directs .259/.358 users to zero-downgrade testkey resign
            prep_src = (REPO_ROOT / "scripts/elden-installer-prep.py").read_text(encoding="utf-8")
            self.assertIn("elden_resign_testkey_chain.py", prep_src)
            self.assertNotIn("降级回 .073", prep_src)

    def test_setup_server_tb322fc_state_machine_and_locked_bl(self) -> None:
        SRV = _load("elden_setup_server", "scripts/installer/elden_setup_server.py")
        msgs: list[dict] = []
        done_flag = []

        def fake_install(srv, progress_cb):
            progress_cb(0, 15, 300, -1, "")
            progress_cb(4, 95, 10, 100, "")
            done_flag.append((srv.layout, srv.region, srv.account))

        srv = SRV.EldenSetupServer(
            lambda line: msgs.append(json.loads(line)),
            net_bin="/nonexistent-test-net",
            mark_bin="/nonexistent-test-mark",
            async_net=False,
            device_probe_fn=lambda: {
                "model": "TB322FC",
                "ram_gb": 16,
                "disk_gb": 512,
                "systems": ["android"],
                "battery": 85,
                "charging": True,
                "unlocked": False,  # Locked BL MUST be supported (Route 1)
                "fw_ok": True,
                "fw_count": 14,
                "installed": None,
            },
            install_fn=fake_install,
        )
        srv.start()
        self.assertEqual(msgs[-1]["screen"], "welcome")
        self.assertEqual(msgs[-1]["device"]["model"], "TB322FC")
        self.assertFalse(msgs[-1]["device"]["unlocked"])
        self.assertTrue(msgs[-1]["device"]["fw_ok"])
        self.assertEqual(msgs[-1]["status"]["battery"], 85)

        # Direct Wi-Fi setup from Welcome + clean Back navigation (zero dead ends)
        srv.handle({"action": "open_wifi"})
        self.assertEqual(msgs[-1]["screen"], "wifi")
        self.assertFalse(msgs[-1]["can_continue"])
        srv.handle({"action": "back"})
        self.assertEqual(msgs[-1]["screen"], "welcome")

        # Mark online in memory (0 ms non-blocking check) and walk full install flow
        srv.wifi_ssid = "LabWiFi-5G"
        srv.wifi_ip = "198.51.100.42"
        srv.handle({"action": "mode", "value": "install"})
        self.assertEqual(msgs[-1]["screen"], "layouts")
        srv.handle({"action": "layout", "id": "android-macos", "region": "zh_CN"})
        self.assertEqual(msgs[-1]["screen"], "account")

        # Reserved username rejected cleanly
        srv.handle({"action": "account", "user": "root", "password": "pw", "confirm": "pw"})
        self.assertEqual(msgs[-1]["screen"], "account")
        self.assertEqual(msgs[-1]["error"], "reserved")

        # Default account advances directly to confirm (when online)
        srv.handle({"action": "default_account"})
        self.assertEqual(msgs[-1]["screen"], "confirm")
        self.assertIn("android_system", msgs[-1]["keep"])
        self.assertNotIn("android_data", msgs[-1]["keep"])
        self.assertIn("android_resize", msgs[-1]["erase"])

        # Confirm executes worker -> progress -> done
        srv.handle({"action": "confirm"})
        srv.worker.join(timeout=5)
        self.assertEqual(msgs[-1]["screen"], "done")
        self.assertEqual(done_flag, [("android-macos", "zh_CN", {})])

        # Linux host power_supply isolation: custom device_probe_fn must NOT leak host sysfs battery,
        # while explicit power_sysfs injection refreshes live battery as expected.
        with tempfile.TemporaryDirectory() as td:
            host_ps = Path(td) / "power_supply"
            (host_ps / "BAT0").mkdir(parents=True)
            (host_ps / "BAT0/type").write_text("Battery\n")
            (host_ps / "BAT0/capacity").write_text("99\n")
            (host_ps / "AC").mkdir(parents=True)
            (host_ps / "AC/type").write_text("Mains\n")
            (host_ps / "AC/online").write_text("1\n")

            def synth_probe():
                return {
                    "model": "TB322FC",
                    "ram_gb": 16,
                    "disk_gb": 512,
                    "systems": ["android"],
                    "battery": 18,
                    "charging": False,
                    "unlocked": False,
                    "fw_ok": True,
                    "fw_count": 14,
                    "installed": None,
                }

            with mock.patch.object(SRV, "DEFAULT_POWER_SYSFS", host_ps):
                iso_msgs: list[dict] = []
                iso_srv = SRV.EldenSetupServer(
                    lambda line: iso_msgs.append(json.loads(line)),
                    net_bin="/nonexistent-test-net",
                    mark_bin="/nonexistent-test-mark",
                    async_net=False,
                    device_probe_fn=synth_probe,
                )
                self.assertIsNone(iso_srv.power_sysfs)
                iso_srv.start()
                iso_srv.handle({"action": "mode", "value": "install"})
                self.assertEqual(iso_srv.device["battery"], 18)
                self.assertFalse(iso_srv.device["charging"])

                live_srv = SRV.EldenSetupServer(
                    lambda line: None,
                    net_bin="/nonexistent-test-net",
                    mark_bin="/nonexistent-test-mark",
                    async_net=False,
                    device_probe_fn=synth_probe,
                    power_sysfs=host_ps,
                )
                live_srv.start()
                live_srv.handle({"action": "mode", "value": "install"})
                self.assertEqual(live_srv.device["battery"], 99)
                self.assertTrue(live_srv.device["charging"])

    def test_overlap_requires_confirmed_clean_install_and_matching_disk(self):
        server = _load("elden_overlap_setup", "scripts/installer/elden_setup_server.py")
        carved = CARVE.carve_lun0_gpt(make_synthetic_stock_lun0_gpt(), userdata_gib=64)
        primary, tail = overlapping_pair(carved)
        end = carved["layout"]["backup_gpt_start_lba"] * TAB.SECTOR_BYTES
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            disk = root / "lun0"
            cmd = root / "cmdline"
            cmd.write_text("androidboot.slot_suffix=_a")

            def write_pair(main, backup):
                with disk.open("wb") as f:
                    f.write(main)
                    f.seek(end)
                    f.write(backup)

            def probe():
                return server.probe_tb322fc_device(
                    partlabel_dir=root / "labels", cmdline_path=cmd, lun0_dev=disk,
                    sda_size=root / "size", power_sysfs=root, fw_report_path=root / "report",
                )

            write_pair(primary, tail)
            with self.assertRaisesRegex(ValueError, "重叠"):
                TAB.plan_lun0_carve_from_device(disk)
            srv = server.EldenSetupServer(lambda line: None, device_probe_fn=probe, async_net=False)
            srv.start()
            self.assertEqual(srv.current()["modes"], ["install", "deep-clean-install"])
            self.assertTrue(srv.current()["overlap"])
            for mode in ("update", "reinstall-macos"):
                srv.handle({"action": "mode", "value": mode})
                self.assertEqual(srv.current()["screen"], "welcome")
            srv.handle({"action": "mode", "value": "install"})
            srv.handle({"action": "layout", "id": "android-macos"})
            with mock.patch.object(srv, "_online", return_value=True):
                srv.handle({"action": "default_account"})
            self.assertIn("overlap_reset", srv.current()["erase"])
            with mock.patch.object(server.engine, "run_on_device_install", return_value={"slot": "b"}) as run:
                srv.handle({"action": "confirm"})
                srv.worker.join(5)
            self.assertEqual(run.call_args.args[0].confirmed_gpt_digest, hashlib.sha256(primary + tail).hexdigest())

            device = TAB.inspect_lun0_device(disk, clean_install=True)
            self.assertEqual(device["planning_primary"], carved["primary_blob"])
            plan = TAB.plan_lun0_carve(device, board_toml=BOARD_PATH, android_userdata_gib=96)
            wrong = bytearray(tail)
            wrong[-4096 + 16] ^= 1
            write_pair(primary, wrong)
            with self.assertRaisesRegex(ValueError, "已变化"):
                TAB.apply_carved_gpt(disk, plan)
            self.assertIsNotNone(probe()["layout_error"])
            with self.assertRaisesRegex(ValueError, "Backup GPT"):
                TAB.inspect_lun0_device(disk, clean_install=True)
            write_pair(primary, tail)
            with self.assertRaisesRegex(ValueError, "Backup GPT"):
                TAB.apply_carved_gpt(disk, {**plan, "backup_gpt_bytes": tail})
            with disk.open("rb") as f:
                self.assertEqual(f.read(len(primary)), primary)
                f.seek(end)
                self.assertEqual(f.read(), tail)
            TAB.apply_carved_gpt(disk, plan)
            result = TAB.inspect_lun0_device(disk)
            self.assertEqual(result["original_primary_gpt_bytes"][8192:10112], primary[8192:10112])
            self.assertEqual(result["existing_partitions"]["userdata"]["num_sectors"] * 4096, 96 << 30)
            self.assertIsNone(result["overlap_digest"])
            with disk.open("ab") as f:
                f.write(bytes(4096))
            with self.assertRaisesRegex(ValueError, "容量"):
                TAB.inspect_lun0_device(disk, clean_install=True)

    def test_deep_clean_unknown_tail_requires_explicit_mode_and_matched_gpt(self):
        server = _load("elden_deep_clean_setup", "scripts/installer/elden_setup_server.py")
        for sectors in (61_000_000, 123_871_232, 247_800_000):
            stock = make_synthetic_stock_lun0_gpt(sectors)
            carved = CARVE.carve_lun0_gpt(stock, userdata_gib=64)
            primary, tail = overlapping_pair(carved, edit=lambda buf: struct.pack_into(
                "<72s", buf, 18 * 128 + 56, "other".encode("utf-16-le")))
            clean, clean_tail = CARVE.clean_stock_gpt_pair(primary, tail)
            self.assertEqual(clean, stock)
            info = CARVE.inspect_lun0_gpt(clean)
            CARVE.validate_backup_gpt(clean, clean_tail, info)
            self.assertEqual(len(info["partitions"]), 16)
            self.assertEqual(info["partitions"][-1]["last_lba"], sectors - 6)

        missing = overlapping_pair(carved, edit=lambda buf: struct.pack_into("128x", buf, 15 * 128))
        with self.assertRaisesRegex(ValueError, "sda16"):
            CARVE.inspect_lun0_gpt(missing[0])
        rebuilt = CARVE.inspect_lun0_gpt(CARVE.clean_stock_gpt_pair(*missing)[0])
        self.assertEqual(rebuilt["partitions"][-1]["type_guid"], info["partitions"][-1]["type_guid"])
        self.assertEqual(rebuilt["partitions"][-1]["name"], "userdata")
        damaged = overlapping_pair(carved, edit=lambda buf: struct.pack_into("<Q", buf, 32, 9))
        with self.assertRaisesRegex(ValueError, "REDLINE"):
            CARVE.clean_stock_gpt_pair(*damaged)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            disk = root / "lun0"
            cmd = root / "cmdline"
            cmd.write_text("androidboot.slot_suffix=_a")
            with disk.open("wb") as stream:
                stream.write(primary)
                stream.seek(sectors * TAB.SECTOR_BYTES - len(tail))
                stream.write(tail)

            def probe():
                return server.probe_tb322fc_device(
                    partlabel_dir=root / "labels", cmdline_path=cmd, lun0_dev=disk,
                    sda_size=root / "size", power_sysfs=root, fw_report_path=root / "report",
                )

            srv = server.EldenSetupServer(lambda line: None, device_probe_fn=probe, async_net=False)
            srv.start()
            self.assertEqual(srv.current()["modes"], ["deep-clean-install"])
            self.assertNotIn("gpt_digest", srv.current()["device"])
            for mode in ("install", "update", "reinstall-macos"):
                srv.handle({"action": "mode", "value": mode})
                self.assertEqual(srv.current()["screen"], "welcome")
            srv.handle({"action": "mode", "value": "deep-clean-install"})
            srv.handle({"action": "layout", "id": "android-linux-macos"})
            with mock.patch.object(srv, "_online", return_value=True):
                srv.handle({"action": "default_account"})
            self.assertEqual(srv.current()["erase"], ["deep_clean_reset", "macos_boot"])
            with mock.patch.object(server.engine, "run_on_device_install", return_value={"slot": "a", "slot_marked": True}) as run:
                srv.handle({"action": "confirm"})
                srv.worker.join(5)
            self.assertEqual(srv.current()["screen"], "done")
            cfg = run.call_args.args[0]
            self.assertEqual(cfg.mode, "deep-clean-install")
            self.assertEqual(cfg.confirmed_gpt_digest, hashlib.sha256(primary + tail).hexdigest())
            device = TAB.inspect_lun0_device(disk, deep_clean=True)
            self.assertEqual(device["planning_primary"], stock)
            plan = TAB.plan_lun0_carve(device, board_toml=BOARD_PATH, android_userdata_gib=64)
            TAB.apply_carved_gpt(disk, plan)
            self.assertEqual(probe()["installed"]["layout"], "android-macos")
            with disk.open("r+b") as stream:
                stream.seek(-4096, 2)
                stream.write(b"BAD")
            srv.start()
            self.assertEqual(srv.current()["screen"], "error")
            srv.handle({"action": "mode", "value": "deep-clean-install"})
            self.assertEqual(srv.current()["screen"], "error")

    def test_overlap_blocks_unrecognized_or_corrupt_tail(self):
        carved = CARVE.carve_lun0_gpt(make_synthetic_stock_lun0_gpt(), userdata_gib=64)
        esp_start = carved["layout"]["macos_esp"]["start_sector"]
        for edit, error in (
            (lambda buf: struct.pack_into("<72s", buf, 18 * 128 + 56, "other".encode("utf-16-le")), "other"),
            (lambda buf: struct.pack_into("<Q", buf, 17 * 128 + 32, esp_start + 1), "重叠"),
            (lambda buf: struct.pack_into("<Q", buf, 15 * 128 + 40, 1 << 40), "超出"),
            (lambda buf: struct.pack_into("<16s", buf, 16 * 128, CARVE.GUID_LINUX_FS.bytes_le), "类型"),
            (lambda buf: struct.pack_into("<Q", buf, 32, 9), "REDLINE"),
        ):
            primary, _ = overlapping_pair(carved, edit=edit)
            with self.subTest(error=error), self.assertRaisesRegex(ValueError, error):
                CARVE.clean_install_input(primary, CARVE.read_lun0_metadata(primary))

    def test_inspect_lun0_and_probe_with_shared_data_partition(self) -> None:
        from multiboot.gpt_planner import MultiBootSizing, carve_multiboot_gpt

        server = _load("elden_shared_data_setup", "scripts/installer/elden_setup_server.py")
        carved = carve_multiboot_gpt(
            make_synthetic_stock_lun0_gpt(),
            ["android", "macos"],
            sizing=MultiBootSizing(android_gib=64, shared_gib=16),
        )
        total_sectors = carved["inspected"]["total_sectors"]
        tail_off = total_sectors * TAB.SECTOR_BYTES - len(carved["backup_blob"])
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            disk = root / "lun0"
            cmd = root / "cmdline"
            cmd.write_text("androidboot.slot_suffix=_a")

            def write_pair(main: bytes, backup: bytes) -> None:
                with disk.open("wb") as stream:
                    stream.write(main)
                    stream.seek(tail_off)
                    stream.write(backup)

            # 1. Modern shared_data (GUID_LINUX_FS): must not raise NameError and legacy_shared_data is False.
            write_pair(carved["primary_blob"], carved["backup_blob"])
            dev = TAB.inspect_lun0_device(disk)
            self.assertFalse(dev["legacy_shared_data"])
            self.assertTrue(dev["already_carved"])
            probed = server.probe_tb322fc_device(
                partlabel_dir=root / "labels", cmdline_path=cmd, lun0_dev=disk,
                sda_size=root / "size", power_sysfs=root, fw_report_path=root / "report",
            )
            self.assertIsNone(probed["layout_error"])
            self.assertFalse(probed["deep_only"])
            self.assertEqual(probed["installed"]["layout"], "android-macos")

            # 2. Legacy shared_data (GUID_MS_BASIC_DATA): must report legacy_shared_data=True cleanly.
            shared = next(p for p in carved["inspected"]["partitions"] if p["name"] == "shared_data")
            idx0 = shared["number"] - 1
            legacy_main, legacy_tail = overlapping_pair(
                carved,
                extend_to=carved["inspected"]["partitions"][15]["last_lba"],
                edit=lambda entries: entries.__setitem__(
                    slice(idx0 * 128, idx0 * 128 + 16), CARVE.GUID_MS_BASIC_DATA.bytes_le
                ),
            )
            write_pair(legacy_main, legacy_tail)
            dev_legacy = TAB.inspect_lun0_device(disk)
            self.assertTrue(dev_legacy["legacy_shared_data"])

    def test_android_data_confirmation_matches_partition_operation(self) -> None:
        server = _load("elden_setup_server", "scripts/installer/elden_setup_server.py")
        srv = server.EldenSetupServer(lambda line: None, async_net=False)
        srv.device = {"disk_gb": 512}
        for layout in ("android-macos", "android-linux-macos", "macos"):
            srv.layout = layout
            srv.mode = "install"
            msg = srv._confirm_msg()
            self.assertNotIn("android_data", msg["keep"])
            self.assertIn("android_data" if layout == "macos" else "android_resize", msg["erase"])
            for mode in ("update", "reinstall-macos"):
                srv.mode = mode
                msg = srv._confirm_msg()
                self.assertEqual("android_data" in msg["keep"], layout != "macos")
                self.assertEqual("linux_data" in msg["keep"], layout == "android-linux-macos")
                self.assertNotIn("linux_data", msg["erase"])
                self.assertNotIn("android_resize", msg["erase"])
        srv.device["installed"] = {"layout": "android-linux-macos", "sizes": [["linux", 42], ["macos", 93]]}
        srv.handle({"action": "mode", "value": "reinstall-macos"})
        self.assertEqual(srv.current()["screen"], "account")
        self.assertEqual(srv.layout, "android-linux-macos")
        self.assertEqual(srv._confirm_msg()["sizes"], [["linux", 42], ["macos", 93]])
        with mock.patch.object(srv, "_online", return_value=True):
            srv.handle({"action": "mode", "value": "update"})
        self.assertEqual(srv.current()["screen"], "confirm")
        self.assertIn("linux_data", srv.current()["keep"])
        ui = (REPO_ROOT / "scripts/builder/elden-ui/ui.c").read_text()
        self.assertIn('"android_resize"', ui)
        self.assertIn("在 Recovery 执行 Format data", ui)

    def test_resolve_tb322fc_firmware_batches_bans_and_adreno_autofetch(self) -> None:
        """Verify real resolve_tb322fc_firmware(): .096 & .063 alt whitelist, non-banned ZUXOS OTA touch/Wi-Fi
        passthrough with warning, OnePlus hard ban, unregistered .259/.358 diagnostic, and HTTP SQE/AQE auto-fetch."""
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fw_dir = root / "fw"
            (fw_dir / "elden_gpu_fw").mkdir(parents=True)
            (fw_dir / "elden_video_fw").mkdir(parents=True)
            (fw_dir / "elden_audio_fw").mkdir(parents=True)
            (fw_dir / "elden_touch_fw").mkdir(parents=True)
            (fw_dir / "elden_wifi_fw").mkdir(parents=True)
            adreno_http_dir = root / "adreno-upstream"
            adreno_http_dir.mkdir()

            # Create synthetic blobs with realistic sizes matching config/elden_config.toml rules
            zap_096 = b"Z96" + b"\x01" * (12088 - 3)
            zap_063 = b"Z63" + b"\x02" * (12088 - 3)
            zap_259 = b"Z25" + b"\x03" * (12088 - 3)
            zap_opl = b"ZOP" + b"\x04" * (12088 - 3)
            vpu_096 = b"V96" + b"\x11" * (2392776 - 3)
            vpu_063 = b"V63" + b"\x12" * (2392776 - 3)
            acf_096 = b"ACF" + b"\x21" * (1792 - 3)
            gmu_ok = b"GMU" + b"\x31" * 8189
            sqe_ok = b"SQE" + b"\x32" * 111889
            aqe_ok = b"AQE" + b"\x33" * 25337
            touch_096 = b"TCH" + b"\x41" * 20000
            _t_buf = bytearray(253952)
            struct.pack_into("<8I", _t_buf, 0x000, 0x250, 0, 0x1F0A8 - 1, 0x22000, 0x100000, 0x158C0 - 1, 0xB4FDADF3, 0x2D408D74)
            _t_buf[0x100:0x120] = _t_buf[0x000:0x020]
            touch_ota = bytes(_t_buf)
            amss_096 = b"AMS" + b"\x51" * 1_050_000
            phy_096 = b"PHY" + b"\x52" * 5000
            aux_096 = b"AUX" + b"\x53" * 5000
            bdw_096 = b"BDW" + b"\x54" * 20000
            reg_096 = b"REG" + b"\x55" * 2000
            qdss_096 = b"QDS" + b"\x56" * 200

            (fw_dir / "elden_gpu_fw/gen80000_zap.mbn").write_bytes(zap_096)
            (fw_dir / "elden_gpu_fw/gen80000_gmu.bin").write_bytes(gmu_ok)
            (fw_dir / "elden_video_fw/vpu35_4v.mbn").write_bytes(vpu_096)
            (fw_dir / "elden_audio_fw/aw882xx_acf.bin").write_bytes(acf_096)
            (fw_dir / "elden_touch_fw/novatek_ts_csot_3k_fw.bin").write_bytes(touch_096)
            (fw_dir / "elden_wifi_fw/amss20.bin").write_bytes(amss_096)
            (fw_dir / "elden_wifi_fw/phy_ucode20.elf").write_bytes(phy_096)
            (fw_dir / "elden_wifi_fw/aux_ucode20.elf").write_bytes(aux_096)
            (fw_dir / "elden_wifi_fw/bdwlan.elf").write_bytes(bdw_096)
            (fw_dir / "elden_wifi_fw/regdb.bin").write_bytes(reg_096)
            (fw_dir / "elden_wifi_fw/qdss_trace_config_v2.cfg").write_bytes(qdss_096)
            # SQE & AQE are NOT in fw_dir -> must be auto-fetched over HTTP!
            (adreno_http_dir / "gen80000_sqe.fw").write_bytes(sqe_ok)
            (adreno_http_dir / "gen80000_aqe.fw").write_bytes(aqe_ok)

            def _h(b: bytes) -> str:
                return hashlib.sha256(b).hexdigest()

            test_cfg = {
                "firmware": {
                    "zap_mbn_sha256": _h(zap_096),
                    "zap_mbn_alt_sha256": [_h(zap_063)],
                    "zap_mbn_bytes": len(zap_096),
                    "vpu35_mbn_sha256": _h(vpu_096),
                    "vpu35_mbn_alt_sha256": [_h(vpu_063)],
                    "vpu35_mbn_bytes": len(vpu_096),
                    "aw88461_acf_sha256": _h(acf_096),
                    "aw88461_acf_bytes": len(acf_096),
                    "gmu_bin_sha256": _h(gmu_ok),
                    "sqe_fw_sha256": _h(sqe_ok),
                    "aqe_fw_sha256": _h(aqe_ok),
                    "touch_fw_sha256": _h(touch_096),
                    "wifi_amss_sha256": _h(amss_096),
                    "wifi_phy_ucode_sha256": _h(phy_096),
                    "wifi_aux_ucode_sha256": _h(aux_096),
                    "wifi_bdwlan_sha256": _h(bdw_096),
                    "wifi_regdb_sha256": _h(reg_096),
                    "wifi_qdss_sha256": _h(qdss_096),
                    "oplus_zap_sha256_banned": _h(zap_opl),
                }
            }

            class AdrenoHandler(http.server.SimpleHTTPRequestHandler):
                def __init__(self, *a, **kw):
                    super().__init__(*a, directory=str(adreno_http_dir), **kw)

                def log_message(self, fmt, *a):
                    pass

            httpd = socketserver.TCPServer(("127.0.0.1", 0), AdrenoHandler)
            port = httpd.server_address[1]
            threading.Thread(target=httpd.serve_forever, daemon=True).start()
            try:
                adreno_url = f"http://127.0.0.1:{port}"
                # 1. .096 primary set + HTTP SQE/AQE auto-fetch
                ver, warns = ENG.resolve_tb322fc_firmware(
                    fw_dir, root / "no-up", root / "dl1", test_cfg, upstream_adreno_source=adreno_url
                )
                self.assertEqual(warns, [])
                self.assertEqual(len(ver), 13)
                self.assertEqual(TAB.sha256_file(ver["Library/Firmware/Adreno830/gen80000_sqe.fw"]), _h(sqe_ok))
                self.assertEqual(TAB.sha256_file(ver["Library/Firmware/Adreno830/gen80000_aqe.fw"]), _h(aqe_ok))

                # 2. .063 alt ZAP+VPU35 + newer ZUXOS OTA touch hash -> passes with 1 warning
                (fw_dir / "elden_gpu_fw/gen80000_zap.mbn").write_bytes(zap_063)
                (fw_dir / "elden_video_fw/vpu35_4v.mbn").write_bytes(vpu_063)
                (fw_dir / "elden_touch_fw/novatek_ts_csot_3k_fw.bin").write_bytes(touch_ota)
                ver2, warns2 = ENG.resolve_tb322fc_firmware(
                    fw_dir, root / "no-up", root / "dl1", test_cfg, upstream_adreno_source=adreno_url
                )
                self.assertEqual(len(ver2), 13)
                self.assertEqual(len(warns2), 1)
                self.assertIn("novatek_ts_csot_3k_fw.bin", warns2[0])

                # 3. Unregistered .259/.358 ZAP -> fails with actionable Chinese whitelist guidance
                (fw_dir / "elden_gpu_fw/gen80000_zap.mbn").write_bytes(zap_259)
                with self.assertRaises(ValueError) as ctx259:
                    ENG.resolve_tb322fc_firmware(
                        fw_dir, root / "no-up", root / "dl1", test_cfg, upstream_adreno_source=adreno_url
                    )
                self.assertIn("预构建内核驱动白名单", str(ctx259.exception))

                # 4. Banned OnePlus ZAP -> hard-blocked immediately
                (fw_dir / "elden_gpu_fw/gen80000_zap.mbn").write_bytes(zap_opl)
                with self.assertRaises(ValueError) as ctx_opl:
                    ENG.resolve_tb322fc_firmware(
                        fw_dir, root / "no-up", root / "dl1", test_cfg, upstream_adreno_source=adreno_url
                    )
                self.assertIn("禁止的一加(erhai)固件", str(ctx_opl.exception))
            finally:
                httpd.shutdown()
                httpd.server_close()

    def test_on_device_engine_e2e_install_preflight_and_carve(self) -> None:
        """E2E install mode: preflight failures abort before touching GPT/ESP, remote sums refresh,
        real firmware resolution, LUN0 carve preserving sda1..sda15, GKI v4 AVB sign, and 5-arg progress_cb."""
        eng_src = (REPO_ROOT / "scripts/installer/elden_on_device_engine.py").read_text(encoding="utf-8")
        self.assertIn("mount_scratch", eng_src)
        self.assertIn("up_tablet.SCRATCH", eng_src)

        with _OnDeviceE2EHarness() as h:
            cfg_inst = h.make_cfg("install", "w-install")
            ops_inst = h.make_ops(cfg_inst)

            # Assembly preflight failure must leave GPT & ESP untouched
            with mock.patch.object(ops_inst, "check_assembly", side_effect=FileNotFoundError("board.py")):
                with self.assertRaisesRegex(FileNotFoundError, "board.py"):
                    ENG.run_on_device_install(cfg_inst, ops=ops_inst)
                self.assertEqual(ops_inst.formatted_esp, 0)
                self.assertEqual(h.read_head(h.lun0_img, len(h.pri_gpt)), h.pri_gpt)

            # Multiboot preflight failures (missing Android kernel / download error / missing stage0) must abort before GPT write
            cfg_inst.layout = "android-macos"
            with (
                mock.patch.object(ENG, "resolve_android_boot_source", return_value=(None, "missing")),
                self.assertRaisesRegex(RuntimeError, "未找到原厂安卓内核"),
            ):
                ENG.run_on_device_install(cfg_inst, ops=ops_inst)
            with (
                mock.patch.object(TAB, "download_and_verify_prebuilt", side_effect=OSError("download failed")),
                self.assertRaisesRegex(OSError, "download failed"),
            ):
                ENG.run_on_device_install(cfg_inst, ops=ops_inst)
            with self.assertRaisesRegex(FileNotFoundError, "stage0.bin"):
                ENG.run_on_device_install(cfg_inst, ops=ops_inst)
            self.assertEqual(ops_inst.formatted_esp, 0)
            self.assertEqual(ops_inst.zeroed_nvram, 0)
            self.assertEqual(h.read_head(h.lun0_img, len(h.pri_gpt)), h.pri_gpt)

            # A TypeError raised INSIDE progress_cb must propagate immediately without silent retry
            cb_calls = 0

            def broken_progress_cb(step_idx: int, pct: int, eta_s: int, stage_pct: int, detail: str) -> None:
                nonlocal cb_calls
                cb_calls += 1
                raise TypeError("internal callback bug")

            cfg_inst.layout = "macos"
            with self.assertRaisesRegex(TypeError, "internal callback bug"):
                ENG.run_on_device_install(cfg_inst, progress_cb=broken_progress_cb, ops=ops_inst)
            self.assertEqual(cb_calls, 1)

            # Full E2E install with unified 5-argument progress_cb
            prog_events: list[tuple[int, int, int, int, str]] = []
            res_inst = ENG.run_on_device_install(
                cfg_inst,
                progress_cb=lambda s, p, e, sp, det: prog_events.append((s, p, e, sp, det)),
                ops=ops_inst,
            )
            self.assertTrue(prog_events)
            self.assertTrue(res_inst["ok"])
            self.assertEqual(res_inst["slot"], "a")
            self.assertTrue(res_inst["slot_marked"])
            saved = TAB.load_resumable_state(h.esp_dir)
            self.assertTrue(saved["slot_marked"])
            self.assertEqual(saved["android_boot_source"], res_inst["android_boot_source"])
            self.assertTrue(res_inst["boot_signed"])
            self.assertEqual(res_inst["boot_header_version"], 4)
            self.assertEqual(res_inst["rollback_index"], 0)
            self.assertEqual(ops_inst.formatted_esp, 1)
            self.assertEqual(ops_inst.zeroed_nvram, 1)
            self.assertEqual(ops_inst.ro_calls[-1], True)
            self.assertEqual(h.nvram_img.read_bytes()[:4096], b"\x00" * 4096)

            # Verify sda1..sda15 100% byte-identical and sda17..sda19 carved cleanly
            after_gpt = h.read_head(h.lun0_img, 6 * 4096)
            self.assertEqual(after_gpt[2 * 4096 : 2 * 4096 + 15 * 128], h.orig_protected_bytes)
            inspected = CARVE.inspect_lun0_gpt(after_gpt, board_toml=BOARD_PATH)
            self.assertEqual(
                [p["name"] for p in inspected["partitions"][15:19]],
                ["userdata", "macos_esp", "macos_nvram", "macos"],
            )
            self.assertEqual((h.esp_dir / "EFI/DARWIN/BOOT.BIN").read_bytes(), b"BOOTBIN-install")
            self.assertTrue((h.esp_dir / "EFI/elden-installer/backup/boot_a_ref.img").is_file())
            self.assertTrue((h.esp_dir / "EFI/elden-installer/backup/gpt_primary_orig.bin").is_file())
            self.assertEqual(TAB.sha256_file(h.boot_a_img), res_inst["boot_a_sha256"])
            self.assertTrue(SIGN.inspect_avb_boot(h.boot_a_img, expected_rollback_index=0)["passed"])

    def test_on_device_engine_e2e_update_slot_b_and_unlocked_bl(self) -> None:
        """E2E update mode: non-zero rollback inheritance, active slot _b isolation, and Route 2 unlocked BL."""
        with _OnDeviceE2EHarness() as h:
            h.seed_installed_macos()

            # 1. Update with ZUXOS .073 / Android 16 rollback_index=1738713600
            _make_e2e_signed_stock_boot(h.boot_a_img, h.priv_key, rollback_index=1738713600)
            shutil.copyfile(h.boot_a_img, h.esp_dir / "EFI/elden-installer/backup/boot_a_ref.img")
            gpt_before_upd = h.read_head(h.lun0_img, 6 * 4096)
            cfg_upd = h.make_cfg("update", "w-update")
            ops_upd = h.make_ops(cfg_upd)
            res_upd = ENG.run_on_device_install(cfg_upd, ops=ops_upd)
            self.assertTrue(res_upd["ok"])
            self.assertEqual(res_upd["rollback_index"], 1738713600)
            self.assertEqual(ops_upd.formatted_esp, 0)
            self.assertEqual(h.read_head(h.lun0_img, 6 * 4096), gpt_before_upd)
            self.assertEqual((h.esp_dir / "EFI/DARWIN/BOOT.BIN").read_bytes(), b"BOOTBIN-update")
            self.assertTrue(SIGN.inspect_avb_boot(h.boot_a_img, expected_rollback_index=1738713600)["passed"])

            # 2. Active slot _b update must target boot_b only without touching boot_a
            boot_a_before_b = TAB.sha256_file(h.boot_a_img)
            _make_e2e_signed_stock_boot(h.boot_b_img, h.priv_key, rollback_index=0)
            (h.esp_dir / "EFI/elden-installer/backup/boot_a_ref.img").unlink()
            cfg_slot_b = h.make_cfg("update", "w-slot-b", cmdline=h.cmdline_b)
            res_slot_b = ENG.run_on_device_install(cfg_slot_b, ops=h.make_ops(cfg_slot_b))
            self.assertTrue(res_slot_b["ok"])
            self.assertEqual(res_slot_b["slot"], "b")
            self.assertFalse(res_slot_b["slot_marked"])
            self.assertEqual(TAB.sha256_file(h.boot_a_img), boot_a_before_b)
            self.assertEqual(TAB.sha256_file(h.boot_b_img), res_slot_b["boot_a_sha256"])
            self.assertTrue(SIGN.inspect_avb_boot(h.boot_b_img, expected_rollback_index=0)["passed"])

            # 3. OEM-key boot_a: locked BL must refuse, Route 2 unlocked BL succeeds with padded GKI v4
            _make_e2e_signed_stock_boot(h.boot_a_img, h.oem_key, rollback_index=0)
            (h.esp_dir / "EFI/elden-installer/backup/boot_a_ref.img").unlink(missing_ok=True)
            cfg_oem_locked = h.make_cfg("update", "w-oem-locked", cmdline=h.cmdline_a)
            with self.assertRaises(ValueError):
                ENG.run_on_device_install(cfg_oem_locked, ops=h.make_ops(cfg_oem_locked))
            cfg_oem_unlocked = h.make_cfg("update", "w-oem-unlocked", cmdline=h.cmdline_orange)
            res_oem_u = ENG.run_on_device_install(cfg_oem_unlocked, ops=h.make_ops(cfg_oem_unlocked))
            self.assertTrue(res_oem_u["ok"])
            self.assertTrue(res_oem_u["unlocked"])
            self.assertFalse(res_oem_u["boot_signed"])
            self.assertEqual(res_oem_u["boot_header_version"], 4)
            self.assertEqual(h.boot_a_img.stat().st_size, SIGN.PARTITION_BYTES)
            self.assertTrue((cfg_oem_unlocked.work_root / "ram-backup/boot_oem_orig.img").is_file())

    def test_on_device_engine_e2e_reinstall_and_redlines(self) -> None:
        """E2E reinstall-macos & fail-closed redlines: metadata error, OnePlus ramoops, low battery, ESP rollback."""
        with _OnDeviceE2EHarness() as h:
            h.seed_installed_macos()
            gpt_before = h.read_head(h.lun0_img, 6 * 4096)

            # 1. Assembly metadata failure stops before publishing ESP or modifying boot_a
            cfg_fail = h.make_cfg("reinstall-macos", "w-metadata-fail")
            ops_fail = h.make_ops(cfg_fail)
            boot_before = TAB.sha256_file(h.boot_a_img)
            with (
                mock.patch.object(ops_fail, "build_project_and_system", side_effect=OSError("metadata readback")),
                mock.patch.object(ENG, "_atomic_write_esp_payload") as publish,
                self.assertRaisesRegex(OSError, "metadata readback"),
            ):
                ENG.run_on_device_install(cfg_fail, ops=ops_fail)
            publish.assert_not_called()
            self.assertEqual(ops_fail.formatted_esp, 0)
            self.assertEqual(ops_fail.zeroed_nvram, 0)
            self.assertEqual(TAB.sha256_file(h.boot_a_img), boot_before)
            self.assertTrue(ops_fail.ro_calls[-1])

            # 2. Normal reinstall-macos preserves GPT and backup/boot_a_ref.img across ESP reformat
            shutil.copyfile(h.boot_a_img, h.esp_dir / "EFI/elden-installer/backup/boot_a_ref.img")
            cfg_re = h.make_cfg("reinstall-macos", "w-reinstall")
            ops_re = h.make_ops(cfg_re)
            res_re = ENG.run_on_device_install(cfg_re, ops=ops_re)
            self.assertTrue(res_re["ok"])
            self.assertEqual(ops_re.formatted_esp, 1)
            self.assertEqual(h.read_head(h.lun0_img, 6 * 4096), gpt_before)
            self.assertEqual((h.esp_dir / "EFI/DARWIN/BOOT.BIN").read_bytes(), b"BOOTBIN-reinstall-macos")
            self.assertTrue((h.esp_dir / "EFI/elden-installer/backup/boot_a_ref.img").is_file())

            # 3. Pitfall #71 OnePlus ramoops (0xAFFF00000) aborts BEFORE writing boot_a
            boot_before_fail = TAB.sha256_file(h.boot_a_img)
            cfg_bad_shim = h.make_cfg("update", "w-bad-shim")
            with self.assertRaises(ValueError):
                ENG.run_on_device_install(cfg_bad_shim, ops=h.make_ops(cfg_bad_shim, bad_shim=True))
            self.assertEqual(TAB.sha256_file(h.boot_a_img), boot_before_fail)

            # 4. Low battery unplugged aborts at check stage before any write
            (h.ps_dir / "usb/online").write_text("0\n")
            (h.ps_dir / "bat/capacity").write_text("25\n")
            cfg_low = h.make_cfg("update", "w-lowbat")
            with self.assertRaises(RuntimeError):
                ENG.run_on_device_install(cfg_low, ops=h.make_ops(cfg_low))

            # 5. Atomic ESP rollback restores previous BOOT.BIN on mid-write failure
            prev_boot_bin = (h.esp_dir / "EFI/DARWIN/BOOT.BIN").read_bytes()
            with self.assertRaises(FileNotFoundError):
                ENG._atomic_write_esp_payload(
                    h.esp_dir,
                    {
                        "unixnu_efi": h.src_stage / "boot/UniXNU.efi",
                        "boot_bin": h.root / "nonexistent-BOOT.BIN",
                        "version_file": h.root / "nonexistent-VERSION",
                        "scan_files": {},
                    },
                )
            self.assertEqual((h.esp_dir / "EFI/DARWIN/BOOT.BIN").read_bytes(), prev_boot_bin)
            fresh = h.root / "empty-esp"
            with self.assertRaises(FileNotFoundError):
                ENG._atomic_write_esp_payload(
                    fresh,
                    {
                        "unixnu_efi": h.src_stage / "boot/UniXNU.efi",
                        "boot_bin": h.root / "missing-BOOT.BIN",
                        "version_file": h.root / "missing-VERSION",
                    },
                )
            self.assertFalse(any(p.is_file() for p in fresh.rglob("*")))

    def test_on_device_engine_e2e_multiboot_triple_and_overlap_guard(self) -> None:
        """E2E Stage 0 triple-boot on slot B: unconfirmed overlap blocked, confirmed clean/update/reinstall preserve menu."""
        from multiboot import boot_hook_elden, menu_builder

        with _OnDeviceE2EHarness() as h:
            make_gpt4(h.root / "lun4.img", "b")
            _make_e2e_signed_stock_boot(h.boot_b_img, h.priv_key, rollback_index=1738713600)
            hydrate = PACK.hydrate_prebuilt

            def hydrate_triple(src, dest, config):
                hydrate(src, dest, config)
                shim = make_synthetic_bootshim()
                (dest / "boot-inputs").mkdir(exist_ok=True)
                (dest / "boot-inputs/esp-shim.bin").write_bytes(shim[:4096])
                (dest / "erhai-esp.fd").write_bytes(shim[4096:])
                (dest / "stage0.bin").write_bytes(make_synthetic_stage0())
                (dest / "Ext4Dxe.efi").write_bytes(b"EXT4")

            menu = h.esp_dir / "EFI/UniXNU/unixnu.toml"
            custom = menu_builder.generate_multiboot_unixnu_toml(
                ("macos", "linux", "android"), default="linux", timeout=7, lang="zh",
            )
            boot_a_before = TAB.sha256_file(h.boot_a_img)
            overlap_main, overlap_tail = overlapping_pair(
                CARVE.carve_lun0_gpt(h.pri_gpt), extend_to=CARVE.USERDATA_FIRST_LBA + (1 << 18),
            )
            with h.lun0_img.open("r+b") as f:
                f.write(overlap_main)
                f.seek(h.bak_start_lba * 4096)
                f.write(overlap_tail)

            for mode in ("install", "update", "reinstall-macos", "deep-clean-install"):
                stale = h.make_cfg(mode, "w-unconfirmed", cmdline=h.cmdline_b)
                if mode == "deep-clean-install":
                    stale.confirmed_gpt_digest = "0" * 64
                with self.assertRaisesRegex(ValueError, "重叠"):
                    ENG.run_on_device_install(stale, ops=h.make_ops(stale))

            with (
                mock.patch.object(PACK, "hydrate_prebuilt", side_effect=hydrate_triple),
                mock.patch.object(boot_hook_elden, "_load_sign_module", return_value=SIGN),
                mock.patch.object(_SyntheticE2EOps, "install_linux", return_value={"ok": True}) as install_linux,
            ):
                for mode in ("deep-clean-install", "install", "update", "reinstall-macos"):
                    cfg = h.make_cfg(mode, "w-triple", cmdline=h.cmdline_b)
                    fresh = mode in ("install", "deep-clean-install")
                    cfg.layout = "android-linux-macos" if fresh else "android-macos"
                    cfg.android_gib = 240
                    cfg.linux_gib = 40
                    if fresh:
                        source = (overlap_main, overlap_tail)
                        if mode == "deep-clean-install":
                            source = overlapping_pair(
                                CARVE.carve_lun0_gpt(h.pri_gpt),
                                edit=lambda buf: struct.pack_into(
                                    "<72s", buf, 18 * 128 + 56, "other".encode("utf-16-le")
                                ),
                            )
                        with h.lun0_img.open("r+b") as f:
                            f.write(source[0])
                            f.seek(h.bak_start_lba * 4096)
                            f.write(source[1])
                        cfg.userdata_dev.write_bytes(b"old data")
                        cfg.confirmed_gpt_digest = hashlib.sha256(b"".join(source)).hexdigest()
                    result = ENG.run_on_device_install(cfg, ops=h.make_ops(cfg))
                    if fresh:
                        self.assertTrue(result["linux_installed"])
                        folder = "overlap-diagnosis" if mode == "install" else "deep-clean-diagnosis"
                        saved_pair = h.esp_dir / ENG.BACKUP_REL / folder
                        self.assertEqual((saved_pair / "gpt_primary_orig.bin").read_bytes(), source[0])
                        self.assertEqual((saved_pair / "gpt_backup_orig.bin").read_bytes(), source[1])
                        self.assertEqual(cfg.userdata_dev.read_bytes(), bytes(8))
                    self.assertTrue(result["multiboot_stage0_used"])
                    slot_b_ref = h.esp_dir / "EFI/elden-installer/backup/boot_b_ref.img"
                    self.assertEqual(
                        TAB.load_resumable_state(h.esp_dir)["android_ref_sha256"],
                        TAB.sha256_file(slot_b_ref),
                    )
                    self.assertEqual(result["slot"], "b")
                    self.assertEqual(result["rollback_index"], 1738713600)
                    self.assertEqual(result["layout"], "android-linux-macos")
                    self.assertEqual(TAB.sha256_file(h.boot_a_img), boot_a_before)
                    self.assertEqual((menu.parent / "Ext4Dxe.efi").read_bytes(), b"EXT4")
                    if fresh:
                        self.assertIn("linux", menu_builder.validate_unixnu_toml(menu.read_text())["summary"]["os_ids"])
                        menu.write_text(custom)
                    else:
                        self.assertEqual(menu.read_text(), custom)
                        self.assertEqual(result["android_boot_source"], "esp_backup")
                self.assertEqual(install_linux.call_count, 2)

            menu.write_text(menu_builder.generate_multiboot_unixnu_toml(("macos", "android")))
            existing = TAB.plan_lun0_carve_from_device(h.lun0_img)["existing_partitions"]
            self.assertEqual(ENG.installed_layout(existing, h.esp_dir), ("android-linux-macos", None))

    def test_planb_v52_release_closure_touch_ban_1tb_and_gki_v4_writer(self) -> None:
        # 1. 1TB SKU layout split allocates 256 GiB to macOS (remaining to Android userdata)
        self.assertGreaterEqual(ENG.userdata_gib_for_layout("android-macos", 1024), 700)
        self.assertEqual(ENG.userdata_gib_for_layout("macos", 1024), 1)

        # 2. DEFAULT_RELEASE_URL targets latest release & write_gki_v4_boot passes PREP inspector
        self.assertIn("v1.1.3-elden", BLD.DEFAULT_RELEASE_URL)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake_img = bytearray(8192)
            fake_img[56:60] = b"ARMd"
            v4_blob = BLD.write_gki_v4_boot(bytes(fake_img))
            v4_path = root / "elden-installer-gki-v4.img"
            v4_path.write_bytes(v4_blob)
            insp = PREP.inspect_installer_boot_image(v4_path)
            self.assertEqual(insp["header_version"], 4)
            self.assertEqual(insp["header_size"], 1584)
            self.assertEqual(insp["ramdisk_size"], 0)

        # 3. resolve_tb322fc_firmware blocks banned OnePlus touch FW & corrupt unlisted NT36536 headers (Pitfall #76)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fw_dir = root / "fw"
            up_dir = root / "up"
            dl_dir = root / "dl"
            fw_dir.mkdir()
            (up_dir / "firmware/vendor/erhai/Adreno830").mkdir(parents=True)
            dl_dir.mkdir()
            cfg = {"firmware": dict(CFG["firmware"])}
            for sha_key, _alt, fname, _rel, sz_key in FIRMWARE.KERNEL_PINNED_FW:
                blob = f"k-{fname}".encode()
                (fw_dir / fname).write_bytes(blob)
                cfg["firmware"][sha_key] = TAB.sha256_file(fw_dir / fname)
                if sz_key:
                    cfg["firmware"][sz_key] = len(blob)
            for sha_key, fname, _rel, min_b in FIRMWARE.FLEXIBLE_TB322FC_FW:
                blob = (f"f-{fname}".encode()).ljust(min_b + 64, b"\x00")
                (fw_dir / fname).write_bytes(blob)
                cfg["firmware"][sha_key] = TAB.sha256_file(fw_dir / fname)
            for sha_key, fname, _rel in FIRMWARE.ADRENO_MICROCODE_SPECS:
                blob = f"u-{fname}".encode()
                (up_dir / "firmware/vendor/erhai/Adreno830" / fname).write_bytes(blob)
                cfg["firmware"][sha_key] = TAB.sha256_file(up_dir / "firmware/vendor/erhai/Adreno830" / fname)

            # Corrupt unlisted touch FW must fail Pitfall #76 header validation
            bad_touch = fw_dir / "novatek_ts_csot_3k_fw.bin"
            bad_touch.write_bytes(b"BAD_TOUCH".ljust(20000, b"\x00"))
            with self.assertRaisesRegex(ValueError, "Pitfall #76"):
                ENG.resolve_tb322fc_firmware(fw_dir, up_dir, dl_dir, cfg)

            # Banned OnePlus touch FW hash must be hard-blocked
            cfg["firmware"]["oplus_touch_fw_sha256_banned"] = TAB.sha256_file(bad_touch)
            with self.assertRaisesRegex(ValueError, "一加"):
                ENG.resolve_tb322fc_firmware(fw_dir, up_dir, dl_dir, cfg)

    def test_boot_slot_warning_pauses_automatic_restart(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            tool = root / "tools/installer/boot_slot.py"
            tool.parent.mkdir(parents=True)
            tool.write_text("print('WARNING boot_a is not marked as started successfully')\n")
            with mock.patch.object(sys, "stderr"):
                self.assertFalse(TAB.mark_boot_slot_a_successful(root / "esp", root))
            tool.write_text("raise SystemExit('Do not restart')\n")
            with self.assertRaisesRegex(RuntimeError, "Do not restart"):
                TAB.mark_boot_slot_a_successful(root / "esp", root)

        server = _load("elden_setup_server", "scripts/installer/elden_setup_server.py")
        srv = server.EldenSetupServer(lambda line: None, async_net=False)
        for slot, marked, warning in (("a", False, True), ("a", True, False), ("b", False, True), ("b", True, False)):
            result = {"slot": slot, "slot_marked": marked}
            with mock.patch.object(server.engine, "run_on_device_install", return_value=result):
                srv._run_install()
            self.assertEqual(srv.current()["slot_warning"], warning)
            self.assertEqual(srv.current()["reboot_s"], 0 if warning else 10)
            self.assertIn("fastboot -w", srv.current().get("recovery_hint", ""))

    def test_pitfall78_on_device_engine_holds_session_during_install(self) -> None:
        """Pitfall #78: installer_session_hold() must create /run/elden-installer-busy, heartbeat
        /run/installer-active during long downloads/writes, and clean up on both success and failure."""
        import time

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            hold_p = root / ENG.DEFAULT_INSTALLER_HOLD.name
            active_p = root / "installer-active"
            init = BLD.generate_elden_init_script()
            self.assertNotEqual(hold_p.name, "installer-hold")
            self.assertIn(f"[ -e {ENG.DEFAULT_INSTALLER_HOLD} ]", init)
            self.assertIn("[ -e /run/installer-hold ]", init)

            # 1. Normal completion: hold file exists inside context, active timestamp is written, cleaned up on exit
            with ENG.installer_session_hold(hold_p, active_p, heartbeat_interval_s=0.05):
                self.assertTrue(hold_p.is_file())
                self.assertTrue(active_p.is_file())
                t0 = active_p.stat().st_mtime_ns
                time.sleep(0.12)
                self.assertGreaterEqual(active_p.stat().st_mtime_ns, t0)
                self.assertTrue(hold_p.is_file())
            self.assertFalse(hold_p.exists())
            self.assertTrue(active_p.is_file())

            # 2. Exception inside install: hold file MUST still be cleaned up so idle guard recovers
            with self.assertRaisesRegex(RuntimeError, "simulated-mid-flash-error"):
                with ENG.installer_session_hold(hold_p, active_p, heartbeat_interval_s=0.05):
                    self.assertTrue(hold_p.is_file())
                    raise RuntimeError("simulated-mid-flash-error")
            self.assertFalse(hold_p.exists())

            # 3. Pre-existing external hold file MUST NOT be deleted when context exits
            hold_p.write_text("external\n", encoding="ascii")
            with ENG.installer_session_hold(hold_p, active_p, heartbeat_interval_s=0.05):
                self.assertTrue(hold_p.is_file())
            self.assertTrue(hold_p.is_file())
            self.assertEqual(hold_p.read_text(encoding="ascii"), "external\n")

    def test_pitfall82_on_device_extract_and_install_sensors_pack(self) -> None:
        """Pitfall #82: Plan B firmware extraction must auto-generate erhai-sensors.pack from
        read-only vendor_a + persist + /sys/devices/soc0, engine must atomically stage it to
        EFI/DARWIN/erhai-sensors.pack, and installer initramfs must bundle elden_sensor_pack.py."""
        sp_mod = _load("elden_sensor_pack", "scripts/elden_sensor_pack.py")

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            vendor_dir = root / "vendor"
            modem_dir = root / "modem"
            persist_dir = root / "persist"
            soc0_dir = root / "soc0"
            macos_out = root / "macos-fw"

            # Populate vendor_a/etc/sensors + persist/sensors/registry + live soc0
            (vendor_dir / "etc/sensors/config").mkdir(parents=True)
            (vendor_dir / "etc/sensors/sns_reg_config").write_text("version=1\nfile=input=json.lst\n", encoding="utf-8")
            (vendor_dir / "etc/sensors/config/json.lst").write_text("pakala_icm4x6xa_0.json\n", encoding="utf-8")
            (vendor_dir / "etc/sensors/config/pakala_icm4x6xa_0.json").write_text('{"sensor":"icm4x6xa"}\n', encoding="utf-8")
            (persist_dir / "sensors/registry/registry").mkdir(parents=True)
            (persist_dir / "sensors/registry/registry/cal_entry").write_text("cal=1\n", encoding="utf-8")
            soc0_dir.mkdir(parents=True)
            for k, v in sp_mod.TB322FC_DEFAULT_SOC0.items():
                (soc0_dir / k).write_bytes(v)
            modem_dir.mkdir(parents=True)

            rep = FW_EXT.extract_from_roots(
                vendor_dir,
                modem_dir,
                macos_out=macos_out,
                linux_fw_out=None,
                cfg=CFG,
                persist_dir=persist_dir,
                soc0_dir=soc0_dir,
            )
            sp_rep = rep["sensors_pack"]
            self.assertTrue(sp_rep["built"], msg=sp_rep)
            self.assertTrue(sp_rep["has_registry"])
            self.assertEqual(sp_rep["soc0_source"], "live_sysfs")
            pack_path = macos_out / "erhai-sensors.pack"
            self.assertTrue(pack_path.is_file())
            self.assertTrue(sp_mod.inspect_sensor_pack(pack_path)["ok"])

            # Verify _atomic_write_esp_payload stages EFI/DARWIN/erhai-sensors.pack atomically
            esp_root = root / "esp"
            esp_root.mkdir()
            dummy_efi = root / "UniXNU.efi"
            dummy_boot = root / "BOOT.BIN"
            dummy_ver = root / "VERSION"
            dummy_efi.write_bytes(b"EFI")
            dummy_boot.write_bytes(b"BOOT")
            dummy_ver.write_text("{}\n", encoding="utf-8")
            ENG._atomic_write_esp_payload(
                esp_root,
                {
                    "unixnu_efi": dummy_efi,
                    "boot_bin": dummy_boot,
                    "version_file": dummy_ver,
                    "sensors_pack": pack_path,
                    "scan_files": {},
                },
            )
            esp_pack = esp_root / "EFI/DARWIN/erhai-sensors.pack"
            self.assertTrue(esp_pack.is_file())
            self.assertEqual(esp_pack.read_bytes(), pack_path.read_bytes())

            # Verify installer initramfs build script bundles elden_sensor_pack.py and mounts persist RO
            ib_src = (REPO_ROOT / "scripts/builder/elden-installer-build.py").read_text(encoding="utf-8")
            self.assertIn('"scripts/elden_sensor_pack.py"', ib_src)
            self.assertIn("--persist-dev /dev/disk/by-partlabel/persist", ib_src)

    def test_pitfall117_on_device_retry_cleanup_apfsck_dir_and_touch_fw(self) -> None:
        """Pitfall #117: retrying assembly in the same RAM session must clean stale asm-work/proj-build
        and ufs-scratch/work so exclusive-create ('xb'/'x') build_volumes calls never fail with
        [Errno 17] File exists, apfsck-work must be created before build_volumes.check(), and
        EFI/UniXNU/touch.bin must resolve the verified novatek_ts_csot_3k_fw.bin key."""
        eng_src = (REPO_ROOT / "scripts/installer/elden_on_device_engine.py").read_text(encoding="utf-8")
        lin_src = (REPO_ROOT / "scripts/elden-assemble-linux.py").read_text(encoding="utf-8")

        # 1. Source-level invariants for ufs-scratch/work reset, apfsck-work mkdir, and touch_fw key
        self.assertIn("shutil.rmtree(ufs_work)", eng_src)
        self.assertIn("apfsck_work = work_dir / \"apfsck-work\"", eng_src)
        self.assertIn("apfsck_work.mkdir(parents=True, exist_ok=True)", eng_src)
        self.assertIn("apfsck_work = vol_work / \"apfsck-work\"", lin_src)
        self.assertIn("apfsck_work.mkdir(parents=True, exist_ok=True)", lin_src)
        self.assertIn('verified_fw.get("Library/Firmware/novatek/novatek_ts_csot_3k_fw.bin")', eng_src)

        # 2. Functional retry test: pre-populate stale asm-work/proj-build/{project.img,overlay.tar}
        # and verify build_project_and_system wipes them cleanly before invoking exclusive-create empty().
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            work_dir = root / "asm-work"
            proj_tmp = work_dir / "proj-build"
            proj_tmp.mkdir(parents=True)
            stale_proj = proj_tmp / "project.img"
            stale_ovl = proj_tmp / "overlay.tar"
            stale_proj.write_bytes(b"STALE_PROJECT_IMG")
            stale_ovl.write_bytes(b"STALE_OVERLAY_TAR")

            # Minimal synthetic upstream modules mirroring build_volumes.empty('xb') + overlay('x')
            up_dir = root / "up"
            (up_dir / "pins").mkdir(parents=True)
            (up_dir / "pins/kernel-build.lock.toml").write_text('[desktop_collection]\nbuild = "26C62"\n')

            created_exclusively: list[str] = []

            class _FakeApfsVm:
                class Local:
                    def __init__(self, w, ko, prog):
                        self.w = Path(w)
                        self.w.mkdir(parents=True, exist_ok=True)
                    def mkapfs(self):
                        return "/bin/true"
                @staticmethod
                def run(cmd):
                    return None

            class _FakeBuildVolumes:
                UUID = {"Project": "5E1D2B7C-93A4-4F06-8C2E-6B0F4D9A71C3"}
                @staticmethod
                def project_size_mib(_prof):
                    return 64
                @staticmethod
                def empty(path: Path, size: int):
                    # Exact upstream exclusive-create 'xb' behavior that threw [Errno 17]
                    with path.open("xb") as f:
                        f.write(b"\x00" * 4096)
                    created_exclusively.append(path.name)
                @staticmethod
                def project(_tools, _proj_img: Path, tmp: Path, _prof):
                    ovl = tmp / "overlay.tar"
                    with ovl.open("xb") as f:
                        f.write(b"OVL")
                    created_exclusively.append(ovl.name)

            class _FakePackedRamdisk:
                @staticmethod
                def pack(src: Path, dst: Path):
                    with dst.open("xb") as f:
                        f.write(b"DBRDISK1")
                    created_exclusively.append(dst.name)

            class _FakeTablet:
                @staticmethod
                def apple_members(_ver):
                    return "https://example.invalid", {"KernelCache": {"compressed": 1, "file": "kc"}}
                @staticmethod
                def Progress(*_a, **_kw):
                    return None
                @staticmethod
                def download_member(_src, _m, _dl, _prog, _mir):
                    p = root / "kc.bin"
                    p.write_bytes(b"KC")
                    return p

            class _FakeAsmMod:
                @staticmethod
                def compute_boot_args(_cfg, _prof, _flag):
                    return "boot-args", [], True, False
                @staticmethod
                def build_elden_recipe_files(**_kw):
                    return {}, [], []

            cfg = ENG.EngineConfig(
                mode="update",
                upstream_repo=up_dir,
                elden_repo=REPO_ROOT,
                work_root=root,
            )
            ops = ENG.DeviceOps(cfg)

            fake_mods = {
                "apfs_vm": _FakeApfsVm,
                "build_volumes": _FakeBuildVolumes,
                "packed_ramdisk": _FakePackedRamdisk,
                "system_disk": object(),
                "tablet": _FakeTablet,
                "trust_gate": object(),
            }
            orig_load = ENG._load_mod
            with mock.patch.dict(sys.modules, fake_mods), mock.patch.object(
                ENG, "_load_mod", side_effect=lambda name, path: _FakeAsmMod if name == "elden_assemble_macos" else orig_load(name, path)
            ):
                # Expect clean stop at update-mode missing disk.json AFTER proj-build succeeded & freed RAM!
                with self.assertRaisesRegex(RuntimeError, "missing EFI/DARWIN/scan/disk.json"):
                    ops.build_project_and_system(
                        mode="update",
                        hydrated_out=root / "hyd",
                        verified_fw={},
                        recipe_toml=root / "recipe.toml",
                        downloads_dir=root / "dl",
                        work_dir=work_dir,
                        esp_scan_dir=None,
                        progress_cb=None,
                    )

            self.assertEqual(created_exclusively, ["project.img", "overlay.tar", "scratch-project.img"])
            self.assertTrue((work_dir / "scratch-project.img").is_file())
            self.assertFalse(proj_tmp.exists(), "proj-build/ should be removed after packing to free RAM tmpfs")

    def test_github_mirror_failover_and_cold_boot_battery_unknown(self) -> None:
        """Verify GitHub downloads fall back to gh-proxy mirrors with SHA-256 checks and cold-boot missing battery reports -1 (not 0%)."""
        import io
        import urllib.error

        raw_url = "https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases/download/v1.0.2-elden/sample.bin"
        payload = b"elden-mirror-failover-verified-payload"
        want_sha = hashlib.sha256(payload).hexdigest()

        # Apple CDN / non-GitHub URLs must NOT be rewritten through GitHub mirrors
        apple_url = "https://updates.cdn-apple.com/2026/sample.ipsw"
        self.assertEqual(TAB.candidate_download_urls(apple_url), [apple_url])

        seen_urls: list[str] = []

        class _Resp(io.BytesIO):
            headers = {"Content-Length": str(len(payload))}

            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

        def fake_urlopen(req, timeout=10.0):
            u = req.full_url if hasattr(req, "full_url") else str(req)
            seen_urls.append(u)
            if u == raw_url:
                raise urllib.error.URLError("timed out")
            if u.startswith("https://gh-proxy.org/"):
                return _Resp(payload)
            raise AssertionError(f"Unexpected URL: {u}")

        with tempfile.TemporaryDirectory() as td:
            dst = Path(td) / "sample.bin"
            old_pref = TAB._PREFERRED_GITHUB_MIRROR
            try:
                TAB._PREFERRED_GITHUB_MIRROR = None
                with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
                    got = TAB.download_file_verified(raw_url, dst, want_sha)
                self.assertEqual(got.read_bytes(), payload)
                self.assertEqual(seen_urls, [raw_url, "https://gh-proxy.org/" + raw_url])
                self.assertEqual(TAB._PREFERRED_GITHUB_MIRROR, "https://gh-proxy.org/")
            finally:
                TAB._PREFERRED_GITHUB_MIRROR = old_pref

            # Empty /sys/class/power_supply before ADSP battmgr finishes boot must yield battery=-1 (not 0%)
            setup_mod = _load("elden_setup_server_mirror_test", "scripts/installer/elden_setup_server.py")
            empty_ps = Path(td) / "empty_ps"
            empty_ps.mkdir()
            (Path(td) / "missing_cmd").write_text("androidboot.slot_suffix=_a")
            dev = setup_mod.probe_tb322fc_device(
                meminfo=Path(td) / "missing_mem",
                sda_size=Path(td) / "missing_sda",
                partlabel_dir=Path(td) / "missing_pl",
                cmdline_path=Path(td) / "missing_cmd",
                power_sysfs=empty_ps,
                fw_report_path=Path(td) / "missing_fw",
            )
            self.assertEqual(dev["battery"], -1)
            self.assertFalse(dev["charging"])

    def test_wipe_userdata_header_only_on_shrink_and_preserves_on_reinstall(self) -> None:
        """Shrinking userdata in install mode zeroes first 16 MiB of sda16; wipe_userdata_header is safe on file/block devices."""
        with tempfile.TemporaryDirectory() as td:
            ud = Path(td) / "userdata.img"
            ud.write_bytes(b"F2FS_SUPERBLOCK_HDR" + b"\xAB" * (4096 - 19) + b"\xCD" * 4096)
            cfg = ENG.EngineConfig(mode="install", userdata_dev=ud, work_root=Path(td))
            ops = ENG.DeviceOps(cfg)
            self.assertTrue(ops.wipe_userdata_header(wipe_bytes=4096))
            raw = ud.read_bytes()
            self.assertEqual(raw[:4096], b"\x00" * 4096)
            self.assertEqual(raw[4096:], b"\xCD" * 4096)

    def test_resolve_android_boot_source_skips_installer_and_uses_inactive_boot_b(self) -> None:
        """When Plan B installer sits on boot_a, Stage 0 hooking MUST skip installer and pull stock Android from boot_b."""
        def _make_gki_v4(path: Path, payload_tag: bytes) -> None:
            k = bytearray(16384)
            k[56:60] = b"ARMd"
            k[128 : 128 + len(payload_tag)] = payload_tag
            hdr = bytearray(4096)
            struct.pack_into("<8sIIII16sI", hdr, 0, b"ANDROID!", len(k), 0, 0, 1584, b"\x00" * 16, 4)
            path.write_bytes(bytes(hdr) + bytes(k))

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            pl = root / "by-partlabel"
            pl.mkdir()
            ram = root / "ram"
            ram.mkdir()
            boot_a = pl / "boot_a"
            boot_b = pl / "boot_b"
            _make_gki_v4(boot_a, b"Linux version 7.4.0-rc6-elden-inst")
            _make_gki_v4(boot_b, b"Linux version 6.6.82-android15-coloros")

            self.assertTrue(ENG.is_installer_boot_image(boot_a))
            self.assertFalse(ENG.is_installer_boot_image(boot_b))

            resolved, src = ENG.resolve_android_boot_source(
                active_slot="a",
                active_boot_ref=boot_a,
                active_boot_dev=boot_a,
                partlabel_dir=pl,
                ram_backup_dir=ram,
                esp_backup_ref=None,
            )
            self.assertEqual(src, "boot_b")
            self.assertIsNotNone(resolved)
            self.assertIn(b"android15-coloros", resolved.read_bytes())

            _make_gki_v4(boot_b, b"UEFI SHIM armed")
            self.assertFalse(ENG._is_valid_android_gki_boot(boot_b))
            # If boot_b is blank/zeroed as well, MUST fail closed (return None, never hook installer!)
            boot_b.write_bytes(b"\x00" * 16384)
            resolved_none, src_none = ENG.resolve_android_boot_source(
                active_slot="a",
                active_boot_ref=boot_a,
                active_boot_dev=boot_a,
                partlabel_dir=pl,
                ram_backup_dir=ram,
                esp_backup_ref=None,
            )
            self.assertIsNone(resolved_none)
            self.assertEqual(src_none, "missing")

    def test_unlisted_aw88461_acf_validator_and_lun4_active_slot_and_seed_xml(self) -> None:
        """Verify structural AW88461 ACF validator (matching Aw88461.cpp) + LUN4 A/B active slot detection + blank slot seeding."""
        def _build_acf(chip: bytes = b"aw88461\x00", bad_crc: bool = False) -> bytes:
            payload_len = 64 + 4 * 75
            buf = bytearray(256 + 2 * payload_len)
            struct.pack_into("<I", buf, 0, 0x0A15F908)
            struct.pack_into("<4I", buf, 52, 2 * 64, 2, 68, 1)
            for ch in (0, 1):
                poff = 256 + ch * payload_len
                # Populate 74 registers + sentinel
                for k in range(74):
                    r = 0x04 if k == 0 else (0x05 if k == 1 else 0x06)
                    v = 0xF240 if k == 0 else (11 if k == 1 else 0x1234)
                    struct.pack_into("<2H", buf, poff + 64 + 4 * k, r, v)
                struct.pack_into("<2H", buf, poff + 64 + 4 * 74, 0x00FF, 0)
                struct.pack_into("<I", buf, poff + 60, 75)
                bsum = sum(buf[poff + 4 : poff + payload_len]) & 0xFFFFFFFF
                struct.pack_into("<I", buf, poff, bsum)
                crc = FIRMWARE._crc8_maxim(bytes(buf[poff : poff + payload_len]))
                if bad_crc and ch == 0:
                    crc ^= 0x01
                eoff = 68 + ch * 64
                buf[eoff + 4 : eoff + 12] = chip
                struct.pack_into("<H", buf, eoff + 20, ch)
                struct.pack_into("<H", buf, eoff + 26, 0)
                struct.pack_into("<3I", buf, eoff + 28, 4, payload_len, poff)
                struct.pack_into("<I", buf, eoff + 40, crc)
            return bytes(buf)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            good_acf = root / "good_acf.bin"
            good_acf.write_bytes(_build_acf())
            ok, _ = FIRMWARE._verify_unlisted_aw88461_acf_file(good_acf)
            self.assertTrue(ok)

            bad_chip = root / "bad_chip.bin"
            bad_chip.write_bytes(_build_acf(chip=b"aw88261\x00"))
            ok_c, _ = FIRMWARE._verify_unlisted_aw88461_acf_file(bad_chip)
            self.assertFalse(ok_c)

            bad_crc = root / "bad_crc.bin"
            bad_crc.write_bytes(_build_acf(bad_crc=True))
            ok_crc, _ = FIRMWARE._verify_unlisted_aw88461_acf_file(bad_crc)
            self.assertFalse(ok_crc)

            gpt4_a = root / "gpt4_a.bin"
            gpt4_b = root / "gpt4_b.bin"
            make_gpt4(gpt4_a, "a")
            make_gpt4(gpt4_b, "b")
            self.assertEqual(PREP.detect_active_boot_slot_from_gpt4(gpt4_a), "a")
            self.assertEqual(PREP.detect_active_boot_slot_from_gpt4(gpt4_b), "b")

            xml_p = root / "flash_seed.xml"
            PREP.write_boot_a_only_xml(
                xml_p,
                "elden-installer-signed.img",
                CFG,
                slot="b",
                gpt4=gpt4_b,
                seed_inactive_boot_filename="stock_boot_a_seed.img",
            )
            progs = ET.parse(xml_p).findall("program")
            self.assertEqual(len(progs), 2)
            self.assertEqual([(p.attrib["physical_partition_number"], p.attrib["label"], p.attrib["start_sector"]) for p in progs], [
                ("4", "boot_b", "213318"),
                ("4", "boot_a", "113318"),
            ])

    def test_multi_extent_vendor_dm_ioctl_serialization_and_ram_reassembly(self) -> None:
        """Multi-extent ColorOS/OTA super vendor_a must serialize valid Linux dm-linear tables and reassemble byte-identically without dmsetup."""
        self.assertEqual(FW_EXT._DM_IOCTL_SIZE, 312)
        self.assertEqual(FW_EXT._DM_TARGET_SPEC_SIZE, 40)
        extents = (
            FW_EXT.LpExtent(offset_bytes=4096, size_bytes=8192),
            FW_EXT.LpExtent(offset_bytes=32768, size_bytes=4096),
            FW_EXT.LpExtent(offset_bytes=16384, size_bytes=8192),
            FW_EXT.LpExtent(offset_bytes=49152, size_bytes=4096),
        )
        payload = FW_EXT._build_dm_linear_table_payload(8, 15, extents)
        self.assertEqual(len(payload) % 8, 0)
        # Walk all 4 serialized dm_target_spec entries and verify offsets/lengths/params
        pos = 0
        parsed = []
        for _ in range(4):
            sec_start, length, status, nxt, ttype = struct.unpack_from(FW_EXT._DM_TARGET_SPEC_FMT, payload, pos)
            self.assertEqual(status, 0)
            self.assertEqual(ttype.split(b"\x00", 1)[0], b"linear")
            self.assertEqual(nxt % 8, 0)
            params = payload[pos + 40 : pos + nxt].split(b"\x00", 1)[0].decode("ascii")
            parsed.append((sec_start, length, params))
            pos += nxt
        self.assertEqual(pos, len(payload))
        self.assertEqual(parsed, [
            (0, 16, "8:15 8"),
            (16, 8, "8:15 64"),
            (24, 16, "8:15 32"),
            (40, 8, "8:15 96"),
        ])
        # Verify Linux huge_encode_dev decoding
        self.assertEqual(FW_EXT._decode_linux_dm_dev((253 << 8) | 3), (253, 3))

        # Verify RAM extent reassembly produces byte-identical 4-extent image
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            super_img = root / "super.bin"
            raw = bytearray(65536)
            chunks = [b"A" * 8192, b"B" * 4096, b"C" * 8192, b"D" * 4096]
            for ext, ch in zip(extents, chunks):
                raw[ext.offset_bytes : ext.offset_bytes + ext.size_bytes] = ch
            super_img.write_bytes(raw)
            out_img = FW_EXT._reassemble_extents_to_file(super_img, extents, root / "vendor_a.img")
            self.assertEqual(out_img.read_bytes(), b"".join(chunks))

    def test_detect_active_slot_and_unlocked_bl_without_bootconfig(self) -> None:
        """GKI v4 installer must detect active slot_b via LUN4 GPT / installer partition and unlocked BL on OEM .259 boot even when bootargs omit androidboot.*."""
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            empty_cmd = root / "abl-cmdline"
            empty_cmd.write_text("console=tty0\n", encoding="utf-8")

            # 1. LUN4 GPT with boot_b active (0x7F) and boot_a inactive (0x3B)
            gpt4 = root / "sde"
            make_gpt4(gpt4, "b")
            self.assertEqual(ENG.detect_active_slot(empty_cmd, lun4_dev=gpt4), "b")
            with mock.patch.object(Path, "read_bytes", side_effect=AssertionError("unbounded LUN4 read")):
                self.assertEqual(CARVE.resolve_lun4_boot_geometry(slot="b", gpt4_path=gpt4)["start_sector"], 213318)
            make_gpt4(gpt4, "ambiguous")
            with self.assertRaisesRegex(ValueError, "active boot slot"):
                ENG.detect_active_slot(empty_cmd, lun4_dev=gpt4)
            with self.assertRaisesRegex(ValueError, "active boot slot"):
                PREP.detect_active_boot_slot_from_gpt4(gpt4)

            # 2. Installer kernel living in boot_b while boot_a has stock Android
            pdir = root / "by-partlabel"
            pdir.mkdir()
            def _make_gki_v4_dummy(payload: bytes) -> bytes:
                hdr = bytearray(4096)
                hdr[:8] = b"ANDROID!"
                struct.pack_into("<I", hdr, 8, len(payload))
                struct.pack_into("<I", hdr, 40, 4)
                return bytes(hdr) + payload
            (pdir / "boot_a").write_bytes(_make_gki_v4_dummy(b"\x00" * 56 + b"ARMd" + b"Linux version 6.6.56-android15".ljust(4096, b"\x00")))
            (pdir / "boot_b").write_bytes(_make_gki_v4_dummy(b"\x00" * 56 + b"ARMd" + b"Linux version 7.4.0-rc6-elden-inst erhai.installer=1".ljust(4096, b"\x00")))
            self.assertEqual(ENG.detect_active_slot(empty_cmd, partlabel_dir=pdir), "b")
            make_gpt4(gpt4, "a")
            self.assertEqual(ENG.detect_active_slot(empty_cmd, partlabel_dir=pdir, lun4_dev=gpt4), "a")

            # 3. Unlocked BL probe: unsigned/OEM boot on active slot when abl-cmdline has no verifiedbootstate
            self.assertTrue(ENG.detect_bootloader_unlocked(empty_cmd, boot_dev=pdir / "boot_a", probe_boot_dev=True))
            # Explicit green lock in cmdline must stay locked
            green_cmd = root / "abl-cmdline-green"
            green_cmd.write_text("androidboot.verifiedbootstate=green androidboot.slot_suffix=_b\n", encoding="utf-8")
            self.assertFalse(ENG.detect_bootloader_unlocked(green_cmd, boot_dev=pdir / "boot_a", probe_boot_dev=True))
            self.assertEqual(ENG.detect_active_slot(green_cmd), "b")

    def test_staged_installer_modules_are_self_contained(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            BLD.stage_installer_modules(root, REPO_ROOT)
            scripts = root / "opt/erhai/elden/scripts"
            shutil.copyfile(REPO_ROOT / "scripts/elden_gpt_carve.py", scripts / "elden_gpt_carve.py")
            for entry in ("elden_on_device_engine.py", "elden_setup_server.py"):
                with self.subTest(entry=entry):
                    result = subprocess.run(
                        [sys.executable, "-I", "-B", str(scripts / "installer" / entry), "--self-test"],
                        cwd=root, text=True, capture_output=True,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn("SELF_TEST_OK", result.stdout)

    def test_android_reference_is_bound_to_slot_and_live_rom(self):
        from elden_boot_source import save_android_reference, saved_android_reference
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            old, new = root / "boot_a_ref.img", root / "boot_b"
            data, _ = make_synthetic_android_v4_boot()
            old.write_bytes(data)
            new.write_bytes(data[:-4] + b"NEW!")
            self.assertIsNone(saved_android_reference(root, "b", {"slot": "a"}))
            self.assertEqual(saved_android_reference(root, "b", {"slot": "b"}), old)
            slot_b = root / "boot_b_ref.img"
            state = {"slot": "b", "android_ref_sha256": save_android_reference(root, "b", old)}
            self.assertEqual(saved_android_reference(root, "b", state), slot_b)
            kwargs = dict(active_slot="b", active_boot_dev=new, active_boot_ref=new,
                          partlabel_dir=root, ram_backup_dir=root, esp_backup_ref=slot_b, saved_state=state)
            self.assertEqual(ENG.resolve_android_boot_source(**kwargs), (new, "boot_b_ref"))
            self.assertEqual(save_android_reference(root, "b", new), TAB.sha256_file(new))
            self.assertEqual(old.read_bytes(), data)
            self.assertIsNone(saved_android_reference(root, "b", state))
            new.write_bytes(bytes(4096))
            kwargs.update(esp_backup_ref=None, saved_state={"slot": "a"})
            with self.assertRaisesRegex(ValueError, "另一槽位"):
                ENG.resolve_android_boot_source(**kwargs)
            kwargs.update(saved_state={}, standby_bootable=False)
            with self.assertRaisesRegex(ValueError, "可核验"):
                ENG.resolve_android_boot_source(**kwargs)

    def test_bootloop_does_not_redirect_active_slot_to_standby(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            table = root / "gpt_main4.bin"
            make_gpt4(table, "a", unbootable=True)
            for detect in (PREP.detect_active_boot_slot_from_gpt4, CARVE.detect_active_boot_slot_from_gpt4):
                with self.assertRaisesRegex(ValueError, "boot_a.*unbootable.*6"):
                    detect(table)
            with self.assertRaisesRegex(ValueError, "boot_a.*unbootable"):
                ENG.detect_active_slot(root / "cmdline", lun4_dev=table)

    def test_clock_write_failure_clears_previous_success(self) -> None:
        now = TAB.MIN_VALID_CLOCK_EPOCH + 100
        with (
            mock.patch.object(CLOCK, "_CLOCK_SYNCED", True),
            mock.patch.object(TAB.time, "time", return_value=now),
            mock.patch.object(CLOCK, "_query_sntp_epoch", return_value=now + 3600),
        ):
            failed = TAB.sync_system_clock(force=True, http_endpoints=(), set_clock_fn=lambda _: False)
            self.assertFalse(failed["ok"])
            self.assertEqual(failed["after"], now)
            self.assertFalse(CLOCK._CLOCK_SYNCED)
            retry = TAB.sync_system_clock(http_endpoints=(), set_clock_fn=lambda _: True)
            self.assertTrue(retry["applied"])

    def test_clock_sync_sntp_http_fallback_and_ssl_cert_not_yet_valid_retry(self) -> None:
        """Multi-source SNTP/HTTP clock sync must recover from PMIC RTC lag and retry SSL CERTIFICATE_VERIFY_FAILED."""
        import io
        import os
        import ssl
        import urllib.error

        # 1. Cert-time error classification
        cert_err = urllib.error.URLError(
            ssl.SSLCertVerificationError(1, "[SSL: CERTIFICATE_VERIFY_FAILED] certificate verify failed: certificate is not yet valid (_ssl.c:1000)")
        )
        self.assertTrue(TAB.is_cert_time_error(cert_err))
        self.assertFalse(TAB.is_cert_time_error(urllib.error.URLError("timed out")))

        # 2. SNTP primary succeeds when no proxy is configured
        applied_epochs: list[float] = []
        old_synced = CLOCK._CLOCK_SYNCED
        try:
            CLOCK._CLOCK_SYNCED = False
            with mock.patch.dict(os.environ, {}, clear=False):
                os.environ.pop("http_proxy", None)
                os.environ.pop("HTTP_PROXY", None)
                with (
                    mock.patch.object(CLOCK, "_query_sntp_epoch", return_value=1_798_548_600.0) as m_sntp,
                    mock.patch.object(CLOCK, "_query_http_date_epoch", return_value=None) as m_http,
                    mock.patch("time.time", return_value=100.0),
                ):
                    res = TAB.sync_system_clock(force=True, set_clock_fn=lambda ep: applied_epochs.append(ep) or True)
            self.assertTrue(res["ok"])
            self.assertTrue(res["applied"])
            self.assertTrue(res["source"].startswith("sntp:"))
            self.assertEqual(applied_epochs, [1_798_548_600.0])
            self.assertEqual(m_sntp.call_count, 1)
            self.assertEqual(m_http.call_count, 0)

            # 3. HTTP Date fallback works when SNTP fails (e.g. UDP/123 blocked) and parses HTTPError Date + Age
            applied_epochs.clear()
            with (
                mock.patch.object(CLOCK, "_query_sntp_epoch", return_value=None),
                mock.patch.object(CLOCK, "_query_http_date_epoch", side_effect=[None, 1_798_548_700.0]),
                mock.patch("time.time", return_value=100.0),
            ):
                res2 = TAB.sync_system_clock(force=True, set_clock_fn=lambda ep: applied_epochs.append(ep) or True)
            self.assertTrue(res2["ok"])
            self.assertTrue(res2["source"].startswith("http:"))
            self.assertEqual(applied_epochs, [1_798_548_700.0])

            # 4. download_file_verified self-heals on 'certificate is not yet valid' by forcing sync_system_clock and retrying
            raw_url = "https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases/download/v1.0.2-elden/clock-test.bin"
            payload = b"clock-synced-https-payload"
            want_sha = hashlib.sha256(payload).hexdigest()
            calls = [0]

            class _Resp(io.BytesIO):
                headers = {"Content-Length": str(len(payload))}

                def __enter__(self):
                    return self

                def __exit__(self, *a):
                    return False

            def fake_urlopen(req, timeout=10.0):
                calls[0] += 1
                if calls[0] == 1:
                    raise cert_err
                return _Resp(payload)

            with tempfile.TemporaryDirectory() as td:
                dst = Path(td) / "clock-test.bin"
                old_pref = TAB._PREFERRED_GITHUB_MIRROR
                try:
                    TAB._PREFERRED_GITHUB_MIRROR = None
                    with (
                        mock.patch("urllib.request.urlopen", side_effect=fake_urlopen),
                        mock.patch.object(TAB, "sync_system_clock", return_value={"ok": True, "source": "sntp:ntp.aliyun.com"}) as m_sync,
                    ):
                        got = TAB.download_file_verified(raw_url, dst, want_sha)
                    self.assertEqual(got.read_bytes(), payload)
                    self.assertEqual(calls[0], 2)
                    m_sync.assert_called_once_with(force=True)
                finally:
                    TAB._PREFERRED_GITHUB_MIRROR = old_pref

            # 5. EldenSetupServer._do_connect clears stale proxy when empty and syncs clock after erhai-net connect
            setup_mod = _load("elden_setup_server_clock_test", "scripts/installer/elden_setup_server.py")
            clock_calls: list[bool] = []
            msgs: list[dict] = []
            srv = setup_mod.EldenSetupServer(
                lambda line: msgs.append(json.loads(line)),
                async_net=False,
                clock_sync_fn=lambda force=False: clock_calls.append(force) or {"ok": True},
                device_probe_fn=lambda: {
                    "model": "TB322FC", "ram_gb": 16, "disk_gb": 512, "systems": ["android"],
                    "battery": 85, "charging": True, "unlocked": False, "fw_ok": True, "fw_count": 14, "installed": None,
                },
            )
            os.environ["http_proxy"] = "http://10.0.0.1:7890"
            os.environ["https_proxy"] = "http://10.0.0.1:7890"
            try:
                with (
                    mock.patch.object(srv, "_erhai_net", return_value=""),
                    mock.patch.object(srv, "_refresh_net_status_quick", return_value=True),
                ):
                    srv._do_connect("TestWiFi", "secret123", "")
                self.assertNotIn("http_proxy", os.environ)
                self.assertNotIn("https_proxy", os.environ)
                self.assertEqual(clock_calls, [True])
            finally:
                for k in ("http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY"):
                    os.environ.pop(k, None)

            # 6. patch_erhai_net_clock_sync rewrites upstream set_clock() cleanly and stays syntax-valid
            build_mod = _load("elden_installer_build_clock_test", "scripts/builder/elden-installer-build.py")
            with tempfile.TemporaryDirectory() as td:
                fake_net = Path(td) / "erhai-net"
                fake_net.write_text(
                    "import email.utils, http.client, sys, time, urllib.request\n\n"
                    "def set_clock():\n    pass\n\ndef main():\n    pass\n",
                    encoding="utf-8",
                )
                build_mod.patch_erhai_net_clock_sync(fake_net)
                patched_txt = fake_net.read_text(encoding="utf-8")
                self.assertIn("sync_system_clock(force=True)", patched_txt)
                compile(patched_txt, str(fake_net), "exec")
        finally:
            CLOCK._CLOCK_SYNCED = old_synced

    def test_pitfall130_novatek_pid_binary_guard_and_super_zero_extent_fallback(self) -> None:
        """Pitfall #130: guard novatek-nvt36xxx-spi.ko against hardcoded 0x6097 PID rejection, tolerate super ZERO extents, and fall back to vendor_b when vendor_a is empty."""
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            mod_dir = root / "lib/modules"
            mod_dir.mkdir(parents=True)
            ko = mod_dir / "novatek-nvt36xxx-spi.ko"

            # 1. Hardcoded ARM64 `mov w0, #0x6097` (0x528c12e0) must fail closed
            ko.write_bytes(struct.pack("<4I", 0xD503201F, 0x528C12E0, 0x6B00027F, 0xD65F03C0))
            errs = BLD.audit_novatek_module_pid_guard(ko)
            self.assertEqual(len(errs), 1)
            self.assertIn("0x6097", errs[0])
            comp_errs = BLD.audit_initramfs_compliance(root)
            self.assertTrue(any("0x6097" in e for e in comp_errs))

            # 2. Multi-batch PID range check (`mov w0, #0xfffd` = 0x529fffa0) must pass cleanly
            ko.write_bytes(struct.pack("<4I", 0xD503201F, 0x529FFFA0, 0x6B33201F, 0xD65F03C0))
            self.assertEqual(BLD.audit_novatek_module_pid_guard(ko), [])
            self.assertEqual(BLD.audit_initramfs_compliance(root), [])

            # 3. super with an unrelated LP_TARGET_TYPE_ZERO (ttype=1) partition + empty vendor_a + populated vendor_b
            super_img = root / "super_zero_ext.img"
            meta_max = 65536
            geom = bytearray(52)
            struct.pack_into("<II", geom, 0, FW_EXT.LP_GEOM_MAGIC, 52)
            struct.pack_into("<III", geom, 40, meta_max, 2, 4096)
            geom[8:40] = hashlib.sha256(geom).digest()

            # 3 partitions: mi_ext_a (1 ZERO extent), vendor_a (0 extents), vendor_b (1 LINEAR extent)
            part_tbl = (
                struct.pack("<36sIIII", b"mi_ext_a".ljust(36, b"\x00"), 1, 0, 1, 0)
                + struct.pack("<36sIIII", b"vendor_a".ljust(36, b"\x00"), 1, 1, 0, 0)
                + struct.pack("<36sIIII", b"vendor_b".ljust(36, b"\x00"), 1, 1, 1, 0)
            )
            ext_tbl = (
                struct.pack("<QIQI", 64, 1, 0, 0)       # LP_TARGET_TYPE_ZERO on unrelated mi_ext_a
                + struct.pack("<QIQI", 128, 0, 2048, 0)  # LP_TARGET_TYPE_LINEAR on vendor_b
            )
            tables = part_tbl + ext_tbl
            hdr = bytearray(128)
            struct.pack_into("<IHHI", hdr, 0, FW_EXT.LP_HDR_MAGIC, 10, 0, 128)
            struct.pack_into("<I", hdr, 44, len(tables))
            hdr[48:80] = hashlib.sha256(tables).digest()
            struct.pack_into("<III", hdr, 80, 0, 3, 52)
            struct.pack_into("<III", hdr, 92, len(part_tbl), 2, 24)
            struct.pack_into("<III", hdr, 104, len(tables), 0, 48)
            struct.pack_into("<III", hdr, 116, len(tables), 0, 64)
            hdr[12:44] = hashlib.sha256(hdr).digest()

            buf = bytearray((2048 + 128) * 512)
            buf[4096 : 4096 + 52] = geom
            buf[8192 : 8192 + 52] = geom
            buf[12288 : 12288 + 128] = hdr
            buf[12288 + 128 : 12288 + 128 + len(tables)] = tables
            struct.pack_into("<I", buf, 2048 * 512 + 1024, FW_EXT.EROFS_MAGIC)
            super_img.write_bytes(buf)

            _geom, parts = FW_EXT.parse_lp_partitions(super_img, slot=0)
            self.assertTrue(parts["mi_ext_a"].non_linear)
            self.assertEqual(parts["vendor_a"].extents, ())
            self.assertFalse(parts["vendor_b"].non_linear)
            self.assertEqual(len(parts["vendor_b"].extents), 1)
            self.assertEqual(parts["vendor_b"].extents[0].offset_bytes, 2048 * 512)

    def test_toolbox_bundled_in_prebuilt_and_staged_into_data_recipe(self) -> None:
        """Factory EldenToolbox.app inside prebuilt userland must resolve cleanly and populate Data:/Applications/EldenToolbox.app in shared recipe_files."""
        asm_mod = _load("elden_assemble_macos_tb_test", "scripts/elden-assemble-macos.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            hyd = root / "hydrated"
            tb = hyd / "toolbox/EldenToolbox.app"
            (tb / "Contents/MacOS").mkdir(parents=True)
            (tb / "Contents/Resources").mkdir(parents=True)
            (tb / "Contents/Info.plist").write_text("<plist/>", encoding="utf-8")
            exec_p = tb / "Contents/MacOS/EldenToolbox"
            exec_p.write_bytes(b"\xcf\xfa\xed\xfeEldenToolbox-stub")
            exec_p.chmod(0o755)
            (tb / "Contents/Resources/collect_blackbox_logs.sh").write_text("#!/bin/sh\n", encoding="utf-8")

            # 1. resolve_factory_toolbox_app prefers hydrated prebuilt toolbox over repo fallbacks
            resolved = asm_mod.resolve_factory_toolbox_app(None, hydrated_out=hyd)
            self.assertEqual(resolved, tb)

            # 2. append_toolbox_to_recipe_files adds Data-volume entries preserving executable mode
            files: list[dict] = []
            count = asm_mod.append_toolbox_to_recipe_files(files, tb)
            self.assertEqual(count, 3)
            by_path = {f["path"]: f for f in files}
            self.assertIn("Applications/EldenToolbox.app/Contents/MacOS/EldenToolbox", by_path)
            self.assertEqual(by_path["Applications/EldenToolbox.app/Contents/MacOS/EldenToolbox"]["volume"], "Data")
            self.assertEqual(by_path["Applications/EldenToolbox.app/Contents/MacOS/EldenToolbox"]["mode"], 0o755)
            self.assertIn("Applications/EldenToolbox.app/Contents/Resources/collect_blackbox_logs.sh", by_path)
            # Re-running is idempotent (no duplicate entries)
            self.assertEqual(asm_mod.append_toolbox_to_recipe_files(files, tb), 0)

            # 3. _collect_dir_items on userland root includes toolbox/EldenToolbox.app cleanly
            items = PACK._collect_dir_items(hyd, "")
            arcnames = {a for a, _, _ in items}
            self.assertIn("toolbox/EldenToolbox.app/Contents/MacOS/EldenToolbox", arcnames)

    def test_pitfall149_installer_builder_defaults_and_requires_public_aosp_testkey(self) -> None:
        """Pitfall #149: elden-installer-build.py must default --aosp-testkey to bundled keys/aosp_testkey_rsa4096.pem
        and fail closed in both audit_initramfs_compliance(require_public_aosp_testkey=True) and PYTHON_SMOKE if absent."""
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            # 1. Default resolution points to bundled repo public AOSP testkey
            resolved = BLD.resolve_aosp_testkey_path(None, REPO_ROOT)
            self.assertEqual(resolved, REPO_ROOT / "keys/aosp_testkey_rsa4096.pem")
            self.assertTrue(resolved.is_file())

            # 2. Missing key fails closed when require_public_aosp_testkey=True
            missing_errs = BLD.audit_initramfs_compliance(root, require_public_aosp_testkey=True)
            self.assertTrue(any("MISSING_KEY" in e and BLD.ALLOWED_PUBLIC_KEY_REL in e for e in missing_errs), missing_errs)

            # 3. Staging with default (None) copies verified public AOSP testkey and passes compliance audit
            staged = BLD.stage_public_aosp_testkey(root, REPO_ROOT, None)
            self.assertEqual(staged, root / BLD.ALLOWED_PUBLIC_KEY_REL)
            self.assertTrue(BLD.verify_public_aosp_testkey_pem(staged))
            self.assertEqual(BLD.audit_initramfs_compliance(root, require_public_aosp_testkey=True), [])

            # 4. Wrong/corrupt key is rejected by both staging and strict compliance audit
            bad_key = root / "bad_testkey.pem"
            bad_key.write_text("-----BEGIN RSA PRIVATE KEY-----\nnot-a-valid-key\n-----END RSA PRIVATE KEY-----\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                BLD.stage_public_aosp_testkey(root, REPO_ROOT, bad_key)
            staged.write_bytes(bad_key.read_bytes())
            bad_errs = BLD.audit_initramfs_compliance(root, require_public_aosp_testkey=True)
            self.assertTrue(any("MISSING_KEY" in e for e in bad_errs), bad_errs)

        # 5. Source-level contract: build_in_container unconditionally stages + requires key, and PYTHON_SMOKE asserts it
        bld_src = (REPO_ROOT / "scripts/builder/elden-installer-build.py").read_text(encoding="utf-8")
        self.assertIn('stage_public_aosp_testkey(root, elden_repo, options.get("aosp_testkey"))', bld_src)
        self.assertIn("audit_initramfs_compliance(root, require_public_aosp_testkey=True)", bld_src)
        self.assertIn("/opt/erhai/keys/aosp_testkey_rsa4096.pem", BLD.PYTHON_SMOKE)
        compile(BLD.PYTHON_SMOKE, "installer-smoke", "exec")

    def test_pitfall150_embedded_android_seed_end_to_end_and_fail_closed(self) -> None:
        """Pitfall #150: Active-slot ELDENSD1 embedded Android kernel seed works on unbootable standby slots
        across Route 1 locked-BL, Route 2 unlocked-9008, and .259/.358 testkey-chain resign, and fails closed
        on slot mismatch, tamper, or 96 MiB overflow without touching the inactive boot slot."""
        import elden_boot_image as BI

        cfg = tomllib.loads((REPO_ROOT / "config/elden_config.toml").read_text(encoding="utf-8"))
        testkey_pem = REPO_ROOT / "keys/aosp_testkey_rsa4096.pem"
        self.assertTrue(testkey_pem.is_file())

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            # Build synthetic GKI v4 installer image (tagged with erhai.installer=1)
            inst_kern = bytearray(65536)
            inst_kern[56:60] = b"ARMd"
            inst_kern[128:150] = b"Linux 7.4-elden-inst\x00\x00"
            inst_raw_ba = bytearray(BLD.write_gki_v4_boot(bytes(inst_kern)))
            inst_raw_ba[44:61] = b"erhai.installer=1"
            inst_raw_bytes = bytes(inst_raw_ba)
            inst_img = root / "elden-installer-gki-v4.img"
            inst_img.write_bytes(inst_raw_bytes)

            # Build signed synthetic stock Android GKI v4 boot_b image
            stock_raw, _ = make_synthetic_android_v4_boot()
            stock_raw_p = root / "stock_raw.img"
            stock_raw_p.write_bytes(stock_raw)
            stock_boot = root / "boot_b.img"
            SIGN.sign_boot(stock_raw_p, stock_boot, testkey_pem, None, allow_unlocked=True)
            expected_stock_payload = BI.extract_stock_android_gki_v4_payload(stock_boot)
            self.assertIsNotNone(expected_stock_payload)
            assert expected_stock_payload is not None
            expected_stock_sha = hashlib.sha256(expected_stock_payload).hexdigest()

            gpt4 = root / "gpt_main4.bin"
            make_gpt4(gpt4, "b", unbootable=False)

            # 1. Route 1 locked-BL prep embeds ELDENSD1 seed inside active slot boot_b (zero writes to boot_a)
            out_r1 = root / "prep-r1"
            res_r1 = PREP.prepare_locked_bl_installer(
                inst_img, stock_boot, out_r1, cfg=cfg, key_path=testkey_pem, slot="b", gpt4=gpt4,
            )
            self.assertIsNone(res_r1["seeded_inactive_boot"])
            self.assertIsNotNone(res_r1["embedded_android_seed"])
            self.assertEqual(res_r1["embedded_android_seed"]["slot"], "b")
            self.assertEqual(res_r1["embedded_android_seed"]["uncompressed_sha256"], expected_stock_sha)
            signed_r1 = Path(res_r1["signed_image"])
            self.assertEqual(BI.boot_image_kind(signed_r1), "elden_installer")
            avb_r1 = SIGN.inspect_avb_boot(signed_r1, expected_rollback_index=0, check_shim_payload=False)
            self.assertTrue(avb_r1["passed"], avb_r1["issues"])

            # resolve_android_boot_source succeeds EVEN WHEN standby boot_a is unbootable and ESP is absent!
            part_dir = root / "parts"
            part_dir.mkdir()
            (part_dir / "boot_a").write_bytes(bytes(4096))
            resolved, src = ENG.resolve_android_boot_source(
                active_slot="b",
                active_boot_ref=signed_r1,
                active_boot_dev=signed_r1,
                partlabel_dir=part_dir,
                ram_backup_dir=root / "ram1",
                esp_backup_ref=None,
                saved_state={},
                standby_bootable=False,
            )
            self.assertEqual(src, "installer_embedded_boot_b")
            self.assertIsNotNone(resolved)
            assert resolved is not None
            self.assertEqual(hashlib.sha256(resolved.read_bytes()).hexdigest(), expected_stock_sha)
            self.assertEqual(BI.boot_image_kind(resolved), "stock_android")

            # 2. Route 2 unlocked-9008 prep with stock_boot ALSO embeds verified seed cleanly
            out_r2 = root / "prep-r2"
            res_r2 = PREP.prepare_unlocked_bl_installer(
                inst_img, out_r2, cfg=cfg, stock_boot=stock_boot, key_path=testkey_pem, slot="b", gpt4=gpt4,
            )
            self.assertIsNotNone(res_r2["embedded_android_seed"])
            signed_r2 = Path(res_r2["signed_image"])
            resolved2, src2 = ENG.resolve_android_boot_source(
                active_slot="b",
                active_boot_ref=None,
                active_boot_dev=signed_r2,
                partlabel_dir=part_dir,
                ram_backup_dir=root / "ram2",
                esp_backup_ref=None,
                saved_state={},
                standby_bootable=False,
            )
            self.assertEqual(src2, "installer_embedded_boot_b")
            assert resolved2 is not None
            self.assertEqual(hashlib.sha256(resolved2.read_bytes()).hexdigest(), expected_stock_sha)

            # 3. Fail-closed: cross-slot mismatch (slot B seed booted on slot A) must raise ValueError
            with self.assertRaisesRegex(ValueError, "不匹配"):
                ENG.resolve_android_boot_source(
                    active_slot="a",
                    active_boot_ref=signed_r1,
                    active_boot_dev=signed_r1,
                    partlabel_dir=part_dir,
                    ram_backup_dir=root / "ram3",
                    esp_backup_ref=None,
                    saved_state={},
                    standby_bootable=False,
                )

            # 4. Fail-closed: tampered byte in ELDENSD1 container must raise ValueError
            tampered = root / "tampered.img"
            raw_t = bytearray(signed_r1.read_bytes())
            seed_off = int(res_r1["embedded_android_seed"]["offset"])
            raw_t[seed_off + 70] ^= 0xFF
            tampered.write_bytes(raw_t)
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                ENG.resolve_android_boot_source(
                    active_slot="b",
                    active_boot_ref=tampered,
                    active_boot_dev=tampered,
                    partlabel_dir=part_dir,
                    ram_backup_dir=root / "ram4",
                    esp_backup_ref=None,
                    saved_state={},
                    standby_bootable=False,
                )

            # 5. Fail-closed: 96 MiB budget overflow is rejected on PC prep before flashing
            huge_inst = bytearray(BI.BOOT_PARTITION_BYTES - 64 * 1024)
            huge_inst[: len(inst_raw_bytes)] = inst_raw_bytes
            with self.assertRaisesRegex(ValueError, "96 MiB"):
                BI.prepare_installer_with_embedded_android_seed(bytes(huge_inst), stock_boot, "b")

            # 6. .259/.358 testkey-chain builder embeds seed when raw_esp_boot is an elden_installer
            resign_mod = _load("elden_resign_testkey_chain_p150", "scripts/elden_resign_testkey_chain.py")
            stock_boot_info = SIGN.inspect_avb_boot(stock_boot, expected_rollback_index=None, check_shim_payload=False)
            payload_b, seed_meta = BI.prepare_installer_with_embedded_android_seed(inst_raw_bytes, stock_boot, "b")
            out_chain_boot = root / "boot_b_testkey.img"
            resign_mod._sign_boot_inheriting_stock(
                payload_bytes=payload_b,
                out_boot_path=out_chain_boot,
                avb_key_path=testkey_pem,
                stock_boot_info=stock_boot_info,
            )
            BI.embed_android_seed_into_signed_boot(out_chain_boot, seed_meta)
            verified_chain = SIGN.parse_avb_boot(out_chain_boot, expected_rollback_index=0)
            self.assertTrue(verified_chain["signature_valid"])
            self.assertTrue(verified_chain["payload_hash_valid"])
            extracted_chain = BI.extract_embedded_android_seed(out_chain_boot, "b", root / "chain_seed.img")
            assert extracted_chain is not None
            self.assertEqual(hashlib.sha256(extracted_chain.read_bytes()).hexdigest(), expected_stock_sha)

    def test_pitfall151_on_device_esp_boot_prev_bin_and_update_zeros_nvram(self) -> None:
        """Pitfall #151: fresh on-device ESP write seeds EFI/DARWIN/BOOT.PREV.BIN, update preserves
        previous BOOT.BIN as BOOT.PREV.BIN, and mode='update' clears macos_nvram Boot Guard counters."""
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            esp_root = root / "esp"
            esp_root.mkdir()
            efi = root / "UniXNU.efi"
            boot_v1 = root / "BOOT_v1.BIN"
            boot_v2 = root / "BOOT_v2.BIN"
            ver = root / "VERSION"
            efi.write_bytes(b"EFI-V1")
            boot_v1.write_bytes(b"BOOT-V1-PAYLOAD")
            boot_v2.write_bytes(b"BOOT-V2-PAYLOAD")
            ver.write_text('{"v":1}\n', encoding="utf-8")

            # 1. Fresh install: BOOT.BIN and BOOT.PREV.BIN are both seeded with v1
            ENG._atomic_write_esp_payload(
                esp_root,
                {"unixnu_efi": efi, "boot_bin": boot_v1, "version_file": ver, "scan_files": {}},
            )
            self.assertEqual((esp_root / "EFI/DARWIN/BOOT.BIN").read_bytes(), b"BOOT-V1-PAYLOAD")
            self.assertEqual((esp_root / "EFI/DARWIN/BOOT.PREV.BIN").read_bytes(), b"BOOT-V1-PAYLOAD")

            # 2. Update: BOOT.BIN becomes v2 while previous v1 is preserved in BOOT.PREV.BIN
            ENG._atomic_write_esp_payload(
                esp_root,
                {"unixnu_efi": efi, "boot_bin": boot_v2, "version_file": ver, "scan_files": {}},
            )
            self.assertEqual((esp_root / "EFI/DARWIN/BOOT.BIN").read_bytes(), b"BOOT-V2-PAYLOAD")
            self.assertEqual((esp_root / "EFI/DARWIN/BOOT.PREV.BIN").read_bytes(), b"BOOT-V1-PAYLOAD")

            # 3. Verify run_on_device_install source clears macos_nvram right after ESP commit in mode == "update"
            eng_src = (REPO_ROOT / "scripts/installer/elden_on_device_engine.py").read_text(encoding="utf-8")
            anchor = eng_src.index("_atomic_write_esp_payload(esp_rw, assembled)")
            self.assertIn('if cfg.mode == "update":', eng_src[anchor : anchor + 220])
            self.assertIn("ops.zero_nvram()", eng_src[anchor : anchor + 320])

    def test_on_device_update_auto_repairs_legacy_0700_shared_data(self) -> None:
        """On-device update must transparently heal legacy 0700 shared_data Type GUID to Linux FS in place."""
        import elden_gpt_carve as GPT
        from _gpt_fixtures import BOARD_TOML, make_synthetic_stock_lun0_gpt
        from multiboot.gpt_planner import MultiBootSizing, carve_multiboot_gpt

        with _OnDeviceE2EHarness() as h:
            h.seed_installed_macos()
            # Re-seed LUN0 with a dual-boot GPT containing a legacy 0700 shared_data entry
            stock = make_synthetic_stock_lun0_gpt(total_sectors=123_871_232)
            mb = carve_multiboot_gpt(
                stock,
                ("android", "macos"),
                board_toml=BOARD_TOML,
                sizing=MultiBootSizing(android_gib=64, shared_gib=16),
            )
            info_mb = GPT.inspect_lun0_gpt(mb["primary_blob"], BOARD_TOML)
            shared_part = next(p for p in info_mb["partitions"] if p["name"] == "shared_data")
            offset = (shared_part["number"] - 1) * GPT.GPT_ENTRY_SIZE
            ent_size = info_mb["num_entries"] * GPT.GPT_ENTRY_SIZE

            legacy_pri = bytearray(mb["primary_blob"])
            legacy_pri[2 * GPT.SECTOR_SIZE + offset : 2 * GPT.SECTOR_SIZE + offset + 16] = GPT.GUID_MS_BASIC_DATA.bytes_le
            GPT._refresh_gpt_crc(legacy_pri, 2 * GPT.SECTOR_SIZE, GPT.SECTOR_SIZE, ent_size)

            legacy_bak = bytearray(mb["backup_blob"])
            legacy_bak[offset : offset + 16] = GPT.GUID_MS_BASIC_DATA.bytes_le
            GPT._refresh_gpt_crc(legacy_bak, 0, GPT.BACKUP_GPT_BYTES - GPT.SECTOR_SIZE, ent_size)

            bak_off = (info_mb["last_usable_lba"] + 1) * GPT.SECTOR_SIZE
            with h.lun0_img.open("r+b") as disk:
                disk.seek(0)
                disk.write(bytes(legacy_pri))
                disk.seek(bak_off)
                disk.write(bytes(legacy_bak))

            before = TAB.inspect_lun0_device(h.lun0_img, board_toml=BOARD_TOML)
            self.assertTrue(before["legacy_shared_data"])
            old_parts = before["existing_partitions"]

            shutil.copyfile(h.boot_a_img, h.esp_dir / "EFI/elden-installer/backup/boot_a_ref.img")
            cfg = h.make_cfg("update", "w-update-heal-0700")
            ops = h.make_ops(cfg)
            order: list[str] = []
            orig_apply = TAB.apply_carved_gpt
            orig_build = ops.build_project_and_system

            def wrapped_apply(*a, **kw):
                order.append("apply_carved_gpt")
                return orig_apply(*a, **kw)

            def wrapped_build(*a, **kw):
                order.append("build_project_and_system")
                return orig_build(*a, **kw)

            with (
                mock.patch.object(TAB, "apply_carved_gpt", side_effect=wrapped_apply),
                mock.patch.object(ops, "build_project_and_system", side_effect=wrapped_build),
            ):
                res = ENG.run_on_device_install(cfg, ops=ops)
            self.assertTrue(res["ok"])
            self.assertTrue(res["shared_data_repaired"])
            # P2-2 regression: 0700 GPT self-heal runs in Stage 3 BEFORE Stage 4 APFS assembly/writes
            self.assertEqual(order, ["apply_carved_gpt", "build_project_and_system"])

            after = TAB.inspect_lun0_device(h.lun0_img, board_toml=BOARD_TOML)
            self.assertFalse(after["legacy_shared_data"])
            new_parts = after["existing_partitions"]
            self.assertEqual(new_parts["shared_data"]["type_guid"], str(GPT.GUID_LINUX_FS))
            self.assertEqual(new_parts["shared_data"]["first_lba"], old_parts["shared_data"]["first_lba"])
            self.assertEqual(new_parts["shared_data"]["last_lba"], old_parts["shared_data"]["last_lba"])
            for keep in ("userdata", "macos_esp", "macos_nvram", "macos"):
                self.assertEqual(new_parts[keep]["first_lba"], old_parts[keep]["first_lba"])
                self.assertEqual(new_parts[keep]["last_lba"], old_parts[keep]["last_lba"])
            # Protected sda1..sda15 must remain verbatim byte-identical
            prot_slice = slice(2 * GPT.SECTOR_SIZE, 2 * GPT.SECTOR_SIZE + 15 * GPT.GPT_ENTRY_SIZE)
            self.assertEqual(after["original_primary_gpt_bytes"][prot_slice], bytes(legacy_pri)[prot_slice])

    def test_mirror_latest_stays_stable_and_explicit_tags_select_previews(self):
        stable, preview = "v1.0.6-elden", "v1.1.0-elden"
        sha, name = "1" * 64, "PREBUILT-SHA256SUMS"
        def row(tag, pre):
            asset = dict(name=name, size=10, sha256=sha, path=f"/downloads/{tag}/{sha}/{name}")
            return dict(tag=tag, prerelease=pre, assets=[asset])
        index = {"releases": [row(preview, True), row(stable, False)]}
        base = "https://github.com/" + TAB.OFFICIAL_RELEASE_REPO + "/releases/"
        with mock.patch.object(TAB, "_OFFICIAL_MANIFEST_CACHE", index):
            for path, tag in (("latest/download/", stable), ("download/" + preview + "/", preview)):
                url, _, _ = TAB._resolve_official_mirror_asset(base + path + name)
                self.assertIn("/downloads/" + tag + "/", url)
            index["releases"].pop()
            with self.assertRaises(ValueError):
                TAB._resolve_official_mirror_asset(base + "latest/download/" + name)

    def test_pitfall153_low_speed_failover_range_resume_dirty_prefix_and_official_fallback(self) -> None:
        """Pitfall #153: trickle-throttled mirrors trigger read1 low-speed failover, resume via HTTP 206,
        self-heal corrupt partial prefixes, exempt the last source, and fall back to elden.0v0.live in 4 MiB ranges."""
        import io
        import urllib.error

        repo_url = (
            "https://github.com/chenyuhao0628/legion-y700-gen4-macos/"
            "releases/download/v1.0.6-elden/elden-prebuilt-userland.tar.zst"
        )
        third_party_url = (
            "https://raw.githubusercontent.com/yzddmr6/onepluspad-2pro-macos/"
            "v0.17.0/firmware/vendor/erhai/Adreno830/gen80000_sqe.fw"
        )

        # 1. Candidate ordering (Priority 1): direct -> 3 proxies -> official fallback ONLY for this repo
        old_pref = TAB._PREFERRED_GITHUB_MIRROR
        old_cache = TAB._OFFICIAL_MANIFEST_CACHE
        try:
            TAB._PREFERRED_GITHUB_MIRROR = None
            TAB._OFFICIAL_MANIFEST_CACHE = None
            self.assertEqual(
                TAB.candidate_download_urls(repo_url),
                [
                    repo_url,
                    "https://gh-proxy.org/" + repo_url,
                    "https://wget.la/" + repo_url,
                    "https://hk.gh-proxy.org/" + repo_url,
                    TAB.OFFICIAL_MIRROR_SENTINEL + repo_url,
                ],
            )
            self.assertEqual(
                TAB.candidate_download_urls(third_party_url),
                [
                    third_party_url,
                    "https://gh-proxy.org/" + third_party_url,
                    "https://wget.la/" + third_party_url,
                    "https://hk.gh-proxy.org/" + third_party_url,
                ],
            )

            # 2. Low-speed stall on preferred gh-proxy.org -> clears preference, notifies status_cb,
            #    and resumes via HTTP 206 Range on the next mirror (and tests dirty-prefix self-heal!)
            payload = (b"A" * (128 * 1024)) + (b"B" * (256 * 1024))  # 384 KiB >= LOW_SPEED_MIN_FILE_BYTES
            want_sha = hashlib.sha256(payload).hexdigest()
            clock = [100.0]

            class _TrickleResp:
                def __init__(self, chunks: list[tuple[bytes, float]], total: int, status: int = 200, cr: str = "") -> None:
                    self._chunks = list(chunks)
                    self.status = status
                    self.headers = {"Content-Length": str(total)}
                    if cr:
                        self.headers["Content-Range"] = cr

                def read1(self, n: int = 65536) -> bytes:
                    if not self._chunks:
                        return b""
                    data, dt = self._chunks.pop(0)
                    clock[0] += dt
                    return data

                def read(self, n: int = -1) -> bytes:
                    return self.read1(n)

                def __enter__(self):
                    return self

                def __exit__(self, *a):
                    return False

            seen_reqs: list[tuple[str, str | None]] = []
            statuses: list[str] = []

            def fake_urlopen_resume(req, timeout=15.0):
                u = req.full_url if hasattr(req, "full_url") else str(req)
                rng = req.get_header("Range") if hasattr(req, "get_header") else None
                seen_reqs.append((u, rng))
                if u == "https://gh-proxy.org/" + repo_url:
                    # Burst 64 KiB (corrupt bytes to also test dirty-prefix self-heal!), then trickle 1 KiB every 3s -> stalls at ~15s
                    chunks = [(b"X" * 65536, 0.2)] + [(b"X" * 1024, 3.0) for _ in range(10)]
                    return _TrickleResp(chunks, len(payload))
                if u == repo_url:
                    raise urllib.error.URLError("direct blocked")
                if u == "https://wget.la/" + repo_url:
                    if rng == f"bytes={65536 + 5 * 1024}-" or (rng and rng.startswith("bytes=")):
                        off = int(rng.split("=")[1].split("-")[0])
                        rem = payload[off:]
                        return _TrickleResp(
                            [(rem, 0.1)],
                            len(rem),
                            status=206,
                            cr=f"bytes {off}-{len(payload) - 1}/{len(payload)}",
                        )
                    # Clean retry from 0 after dirty-prefix SHA-256 mismatch
                    return _TrickleResp([(payload, 0.1)], len(payload), status=200)
                raise AssertionError(f"Unexpected URL: {u}")

            with tempfile.TemporaryDirectory() as td:
                dst = Path(td) / "userland.tar.zst"
                TAB._PREFERRED_GITHUB_MIRROR = "https://gh-proxy.org/"
                with (
                    mock.patch.object(TAB.time, "monotonic", side_effect=lambda: clock[0]),
                    mock.patch("urllib.request.urlopen", side_effect=fake_urlopen_resume),
                ):
                    got = TAB.download_file_verified(repo_url, dst, want_sha, status_cb=statuses.append)
                self.assertEqual(got.read_bytes(), payload)
                self.assertEqual(TAB._PREFERRED_GITHUB_MIRROR, "https://wget.la/")
                # Must have tried wget.la with Range first, detected corrupt prefix SHA-256, and self-healed from 0 on wget.la
                wget_reqs = [r for r in seen_reqs if r[0] == "https://wget.la/" + repo_url]
                self.assertEqual(len(wget_reqs), 2)
                self.assertIsNotNone(wget_reqs[0][1])
                self.assertIsNone(wget_reqs[1][1])
                self.assertTrue(any("gh-proxy.org" in s for s in statuses))

            # 3. Last-candidate exemption: a non-GitHub single-source URL must NOT abort on slow trickle
            apple_url = "https://updates.cdn-apple.com/2026/slow.bin"
            clock[0] = 200.0
            slow_chunks = [(payload[i : i + 65536], 8.0) for i in range(0, len(payload), 65536)]
            with tempfile.TemporaryDirectory() as td:
                dst = Path(td) / "slow.bin"
                with (
                    mock.patch.object(TAB.time, "monotonic", side_effect=lambda: clock[0]),
                    mock.patch("urllib.request.urlopen", return_value=_TrickleResp(slow_chunks, len(payload))),
                ):
                    got = TAB.download_file_verified(apple_url, dst, want_sha)
                self.assertEqual(got.read_bytes(), payload)

            # 4. Full failover to official mirror (elden.0v0.live) in sequential 4 MiB Range blocks
            big_payload = (b"01234567" * (512 * 1024)) + b"TAIL_BYTES"  # 4 MiB + 10 bytes -> 2 Range blocks
            big_sha = hashlib.sha256(big_payload).hexdigest()
            off_path = f"/downloads/v1.0.6-elden/{big_sha}/elden-prebuilt-userland.tar.zst"
            manifest_bytes = json.dumps({
                "releases": [{
                    "tag": "v1.0.6-elden",
                    "assets": [{
                        "name": "elden-prebuilt-userland.tar.zst",
                        "size": len(big_payload),
                        "sha256": big_sha,
                        "path": off_path,
                    }],
                }],
            }).encode("utf-8")
            off_ranges: list[str] = []
            manifest_hits = [0]

            def fake_urlopen_official(req, timeout=15.0):
                u = req.full_url if hasattr(req, "full_url") else str(req)
                if u == TAB.OFFICIAL_MIRROR_INDEX:
                    manifest_hits[0] += 1
                    r = io.BytesIO(manifest_bytes)
                    r.status = 200
                    r.headers = {"Content-Length": str(len(manifest_bytes))}
                    return r
                if u == TAB.OFFICIAL_MIRROR_SITE + off_path:
                    rng = req.get_header("Range")
                    off_ranges.append(rng)
                    s, e = map(int, rng.split("=")[1].split("-"))
                    slice_b = big_payload[s : e + 1]
                    r = io.BytesIO(slice_b)
                    r.status = 206
                    r.headers = {
                        "Content-Length": str(len(slice_b)),
                        "Content-Range": f"bytes {s}-{e}/{len(big_payload)}",
                    }
                    return r
                raise urllib.error.URLError("upstream blocked")

            with tempfile.TemporaryDirectory() as td:
                dst = Path(td) / "elden-prebuilt-userland.tar.zst"
                TAB._PREFERRED_GITHUB_MIRROR = None
                TAB._OFFICIAL_MANIFEST_CACHE = None
                with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen_official):
                    got = TAB.download_file_verified(repo_url, dst, big_sha)
                self.assertEqual(got.read_bytes(), big_payload)
                self.assertEqual(manifest_hits[0], 1)
                self.assertEqual(off_ranges, ["bytes=0-4194303", f"bytes=4194304-{len(big_payload) - 1}"])
                self.assertEqual(TAB._PREFERRED_GITHUB_MIRROR, TAB.OFFICIAL_MIRROR_SENTINEL)
                # Subsequent third-party download must NOT query official sentinel even when preferred == official:
                self.assertFalse(any(u.startswith(TAB.OFFICIAL_MIRROR_SENTINEL) for u in TAB.candidate_download_urls(third_party_url)))

            # 5. Wizard network._download_github_with_fallback also trips low-speed stall and fails over
            scripts_str = str(REPO_ROOT / "scripts")
            if scripts_str not in sys.path:
                sys.path.insert(0, scripts_str)
            from elden_wizard import network as net_mod, state as state_mod
            with tempfile.TemporaryDirectory() as td:
                st = state_mod.WizardState(work_dir=td, mirror_mode="ghproxy_org")
                st.save = lambda: None  # type: ignore[method-assign]
                clock[0] = 300.0
                wiz_urls: list[str] = []

                def fake_open(req, timeout=15.0):
                    u = req.full_url if hasattr(req, "full_url") else str(req)
                    wiz_urls.append(u)
                    if u.startswith("https://gh-proxy.org/"):
                        return _TrickleResp([(b"Z" * 1024, 3.0) for _ in range(10)], len(payload))
                    return _TrickleResp([(payload, 0.1)], len(payload))

                fake_opener = mock.Mock()
                fake_opener.open.side_effect = fake_open
                dst = Path(td) / "wiz.tar.zst"
                with (
                    mock.patch.object(net_mod.time, "monotonic", side_effect=lambda: clock[0]),
                    mock.patch.object(net_mod, "_build_url_opener", return_value=fake_opener),
                ):
                    got = net_mod._download_github_with_fallback(repo_url, dst, state=st, expected_sha256=want_sha)
                self.assertEqual(got.read_bytes(), payload)
                self.assertEqual(len(wiz_urls), 2)
                self.assertTrue(wiz_urls[0].startswith("https://gh-proxy.org/"))
                self.assertTrue(wiz_urls[1].startswith("https://wget.la/"))
                self.assertEqual(st.mirror_mode, "wget_la")
        finally:
            TAB._PREFERRED_GITHUB_MIRROR = old_pref
            TAB._OFFICIAL_MANIFEST_CACHE = old_cache

    def test_recovery_has_no_kernel_detects_partlabel_and_custom_kernel(self) -> None:
        """P1-1: _recovery_has_no_kernel reads partlabel_dir/recovery_{slot} and disables
        STAGE0_META_FLAG_BC_REQUIRE_FORCE_NORMAL_BOOT when custom recovery carries its own kernel."""
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            pl = root / "by-partlabel"
            pl.mkdir()

            def _write_recovery_hdr(name: str, *, header_version: int, kernel_size: int) -> None:
                hdr = bytearray(64)
                hdr[0:8] = b"ANDROID!"
                struct.pack_into("<I", hdr, 8, kernel_size)
                struct.pack_into("<I", hdr, 40, header_version)
                (pl / name).write_bytes(bytes(hdr))

            # Missing recovery partition -> default True (stock GKI v4 assumption)
            self.assertTrue(ENG._recovery_has_no_kernel("a", pl))

            # Stock TB322FC GKI v4 ramdisk-only recovery (kernel_size == 0) -> True
            _write_recovery_hdr("recovery_a", header_version=4, kernel_size=0)
            self.assertTrue(ENG._recovery_has_no_kernel("a", pl))
            self.assertTrue(ENG._recovery_has_no_kernel("_a", pl))

            # Custom TWRP/kernel-bearing recovery (v4 or v3, kernel_size > 0) -> False
            _write_recovery_hdr("recovery_a", header_version=4, kernel_size=0x100000)
            self.assertFalse(ENG._recovery_has_no_kernel("a", pl))
            _write_recovery_hdr("recovery_b", header_version=3, kernel_size=4096)
            self.assertFalse(ENG._recovery_has_no_kernel("b", pl))

            # Verify _prepare_multiboot threads cfg.partlabel_dir into _recovery_has_no_kernel
            hydrated = root / "hydrated"
            (hydrated / "boot-inputs").mkdir(parents=True)
            for rel in ("stage0.bin", "boot-inputs/esp-shim.bin", "erhai-esp.fd", "UniXNU.efi"):
                (hydrated / rel).write_bytes(b"X" * 64)
            android_boot = root / "android_boot.img"
            android_boot.write_bytes(b"A" * 64)
            cfg = ENG.EngineConfig(
                slot="a",
                partlabel_dir=pl,
                elden_repo=REPO_ROOT,
                aosp_testkey=root / "missing.pem",
            )
            seen_flags: list[bool] = []

            def fake_build(**kw):
                seen_flags.append(bool(kw["bootconfig_require_force_normal_boot"]))
                return {"have_android": True, "total_bytes": TAB.BOOT_PARTITION_BYTES}

            import multiboot.boot_hook_elden as bhe

            with (
                mock.patch.object(bhe, "build_multiboot_boot_a", side_effect=fake_build),
                mock.patch.object(bhe, "compose_bootshim_uefi", return_value=b"SHIM"),
            ):
                ENG._prepare_multiboot(cfg, hydrated, ("android", "macos"), android_boot, None, root / "out1.img", True)
                _write_recovery_hdr("recovery_a", header_version=4, kernel_size=0)
                ENG._prepare_multiboot(cfg, hydrated, ("android", "macos"), android_boot, None, root / "out2.img", True)
            self.assertEqual(seen_flags, [False, True])

    def test_p0_1_embedded_android_seed_idempotent_reextract_and_lz4_root_detection(self) -> None:
        """P0-1 & P1-3: Re-flashing an elden_installer preserves ELDENSD1 seed; LZ4 & rooted boot.img detected."""
        import struct
        import elden_boot_image as ebi
        from elden_wizard.backup import classify_boot_image_content
        from _gpt_fixtures import make_synthetic_android_v4_boot

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            stock_bytes, _ = make_synthetic_android_v4_boot()
            stock_p = root / "stock_boot_a.img"
            stock_p.write_bytes(stock_bytes)

            inst_hdr = bytearray(4096)
            inst_k = b"\x00" * 56 + b"ARMd" + b"\x00" * 4036
            struct.pack_into("<8sIIII", inst_hdr, 0, b"ANDROID!", len(inst_k), 0, 0, 1584)
            struct.pack_into("<I", inst_hdr, 40, 4)
            inst_hdr[44 : 44 + len(b"erhai.installer=1")] = b"erhai.installer=1"
            inst_payload = bytes(inst_hdr) + inst_k

            # Pass 1: pack stock Android seed into installer
            bound1, meta1 = ebi.prepare_installer_with_embedded_android_seed(
                inst_payload, stock_p, "a", partition_bytes=2 << 20
            )
            self.assertIsNotNone(bound1)
            inst_img = root / "elden-installer-seeded.img"
            buf = bytearray(2 << 20)
            buf[: len(bound1)] = bound1
            buf[meta1["offset"] : meta1["offset"] + len(meta1["container"])] = meta1["container"]
            inst_img.write_bytes(bytes(buf))

            cls = classify_boot_image_content(inst_img)
            self.assertEqual(cls["kind"], "elden_installer")
            self.assertTrue(cls["has_embedded_android_seed"])
            self.assertTrue(cls["has_android_kernel"])

            # Pass 2: re-flashing using the already-seeded installer as stock_boot must idempotently inherit seed
            extracted = ebi.extract_stock_android_gki_v4_payload(inst_img, expected_slot="a")
            self.assertIsNotNone(extracted)
            bound2, meta2 = ebi.prepare_installer_with_embedded_android_seed(
                inst_payload, inst_img, "a", partition_bytes=2 << 20
            )
            self.assertEqual(meta2["uncompressed_sha256"], meta1["uncompressed_sha256"])
            self.assertIn(b"elden.seed=v1:a:", bound2[44:1580])

            # LZ4-legacy compressed kernel + non-zero Magisk ramdisk must classify as stock_android + likely_rooted
            raw_k = bytearray(8192)
            raw_k[56:60] = b"ARMd"
            # Encode raw_k as a valid LZ4 legacy literal-only block (token 0xF0 + extended literal length)
            rem = len(raw_k) - 15
            lz4_blk = bytearray([0xF0])
            while rem >= 255:
                lz4_blk.append(255)
                rem -= 255
            lz4_blk.append(rem)
            lz4_blk.extend(raw_k)
            lz4_stream = ebi.LZ4_LEGACY_MAGIC + struct.pack("<I", len(lz4_blk)) + bytes(lz4_blk)
            rd = b"initramfs-magisk-overlay" + b"\x00" * 100
            hdr_r = bytearray(4096)
            struct.pack_into("<8sIIII", hdr_r, 0, b"ANDROID!", len(lz4_stream), len(rd), 0, 1584)
            struct.pack_into("<I", hdr_r, 40, 4)
            k_pad = lz4_stream + b"\x00" * (ebi._align_up(len(lz4_stream)) - len(lz4_stream))
            rd_pad = rd + b"\x00" * (ebi._align_up(len(rd)) - len(rd))
            rooted_p = root / "rooted_lz4_boot.img"
            rooted_p.write_bytes(bytes(hdr_r) + k_pad + rd_pad)

            cls_r = classify_boot_image_content(rooted_p)
            self.assertEqual(cls_r["kind"], "stock_android")
            self.assertEqual(cls_r["kernel_compression"], "lz4")
            self.assertTrue(cls_r["likely_rooted"])
            self.assertIn("android-boot.img", cls_r["advice"])

    def test_p0_2_mark_lun4_slot_b_successful_direct(self) -> None:
        """P0-2: Active slot B must be marked successful (0x7F) in both LUN4 GPT copies with CRC & readback."""
        import os
        import struct
        import zlib
        import elden_gpt_carve as gpt

        sector = 4096
        total_sectors = 65536  # sparse 256 MiB LUN4 disk (realistic 96 MiB boot_a + boot_b)
        ent_count = 128
        ent_size = 128
        ent_sectors = (ent_count * ent_size) // sector  # 4 sectors
        pri_ent_lba = 2
        bak_ent_lba = total_sectors - 1 - ent_sectors
        bak_hdr_lba = total_sectors - 1

        def _write_lun4(path: Path, a_byte: int, b_byte: int) -> None:
            entries = bytearray(ent_count * ent_size)
            for idx, (name, first, last, sbyte) in enumerate((
                ("boot_a", 1000, 1000 + 24576 - 1, a_byte),
                ("boot_b", 30000, 30000 + 24576 - 1, b_byte),
            )):
                attrs = (sbyte & 0xFF) << 48
                struct.pack_into(
                    "<16s16sQQQ72s",
                    entries,
                    idx * ent_size,
                    b"\x11" * 16,
                    bytes([idx + 1]) * 16,
                    first,
                    last,
                    attrs,
                    name.encode("utf-16-le").ljust(72, b"\x00"),
                )
            ent_crc = zlib.crc32(entries) & 0xFFFFFFFF
            with path.open("wb") as f:
                f.truncate(total_sectors * sector)
                for cur_lba, other_lba, e_lba in ((1, bak_hdr_lba, pri_ent_lba), (bak_hdr_lba, 1, bak_ent_lba)):
                    hdr = bytearray(sector)
                    struct.pack_into(
                        "<8sIIIIQQQQ16sQIII",
                        hdr,
                        0,
                        b"EFI PART",
                        0x00010000,
                        92,
                        0,
                        0,
                        cur_lba,
                        other_lba,
                        6,
                        bak_ent_lba - 1,
                        b"\x22" * 16,
                        e_lba,
                        ent_count,
                        ent_size,
                        ent_crc,
                    )
                    hcrc = zlib.crc32(hdr[:16] + b"\x00\x00\x00\x00" + hdr[20:92]) & 0xFFFFFFFF
                    struct.pack_into("<I", hdr, 16, hcrc)
                    f.seek(cur_lba * sector)
                    f.write(hdr)
                    f.seek(e_lba * sector)
                    f.write(entries)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lun4 = root / "sde.img"
            _write_lun4(lun4, a_byte=0x00, b_byte=0x3F)
            bak_dir = root / "esp-bak"

            ok = TAB.mark_boot_slot_successful("b", root / "esp", root, lun4_dev=lun4, backup_dir=bak_dir)
            self.assertTrue(ok)
            self.assertTrue((bak_dir / "lun4-primary-hdr-lba1.bin").is_file())
            self.assertTrue((bak_dir / f"lun4-backup-hdr-lba{bak_hdr_lba}.bin").is_file())

            # Verify both primary and backup GPT copies now mark boot_b = 0x7F with valid CRCs
            entries_after = gpt.read_lun4_entries(lun4)
            st = gpt.boot_slot_status(entries_after)
            self.assertTrue(st["boot_b"]["active"])
            self.assertTrue(st["boot_b"]["successful"])
            self.assertEqual((entries_after["boot_b"][2] >> 48) & 0xFF, 0x7F)
            # Backup header & entries CRC check via internal reader
            fd = os.open(str(lun4), os.O_RDONLY)
            try:
                _ph, pe, _pf = TAB._read_gpt_copy(fd, 1, sector)
                _bh, be, _bf = TAB._read_gpt_copy(fd, bak_hdr_lba, sector)
                self.assertEqual(pe, be)
            finally:
                os.close(fd)

            # Second call is idempotent
            self.assertTrue(TAB.mark_boot_slot_successful("b", root / "esp", root, lun4_dev=lun4))

            # Inactive slot B must fail closed (returns False via wrapper, leaves GPT untouched)
            lun4_bad = root / "sde_inactive_b.img"
            _write_lun4(lun4_bad, a_byte=0x7F, b_byte=0x00)
            with lun4_bad.open("rb") as fb:
                pri_before = fb.read(6 * sector)
            with mock.patch.object(sys, "stderr"):
                self.assertFalse(TAB.mark_boot_slot_successful("b", root / "esp", root, lun4_dev=lun4_bad))
            with lun4_bad.open("rb") as fb:
                self.assertEqual(fb.read(6 * sector), pri_before)

    def test_p1_1_unlocked_avb_marker_and_bootconfig_capture(self) -> None:
        """P1-1: Unlocked installer stamps com.elden.bl_mode=unlocked and init captures /proc/bootconfig."""
        import struct
        import tomllib
        prep = _load("elden_installer_prep_p11", "scripts/elden-installer-prep.py")
        bs = _load("elden_boot_source_p11", "scripts/installer/elden_boot_source.py")

        init_sh = BLD.generate_elden_init_script()
        self.assertIn("/proc/bootconfig", init_sh)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            inst_hdr = bytearray(4096)
            inst_k = b"\x00" * 56 + b"ARMd" + b"\x00" * 4036
            struct.pack_into("<8sIIII", inst_hdr, 0, b"ANDROID!", len(inst_k), 0, 0, 1584)
            struct.pack_into("<I", inst_hdr, 40, 4)
            inst_hdr[44 : 44 + len(b"erhai.installer=1")] = b"erhai.installer=1"
            inst_p = root / "elden-installer.img"
            inst_p.write_bytes(bytes(inst_hdr) + inst_k)

            cfg = tomllib.loads((REPO_ROOT / "config/elden_config.toml").read_text(encoding="utf-8"))
            res = prep.prepare_unlocked_bl_installer(
                inst_p,
                root / "out",
                cfg=cfg,
                image_only=True,
            )
            self.assertEqual(res["props"].get("com.elden.bl_mode"), "unlocked")
            # Even with empty cmdline and valid AOSP-signed image (passed=True), probe detects unlocked=True
            empty_cmd = root / "empty-cmdline"
            empty_cmd.write_text("console=tty0\n", encoding="utf-8")
            self.assertTrue(
                bs.detect_bootloader_unlocked(
                    empty_cmd,
                    boot_dev=Path(res["signed_image"]),
                    probe_boot_dev=True,
                )
            )

    def test_p1_3_and_p2_2_third_party_gpt_and_battery_hints(self) -> None:
        """P1-3 & P2-2: Clear Chinese guidance for third-party LUN4 GPT anomalies and low-battery charger bypass."""
        import elden_gpt_carve as gpt

        # All-zero LUN4 slot attributes -> plain-language third-party ROM hint
        zero_entries = {"boot_a": (1000, 1000 + 24575, 0), "boot_b": (30000, 30000 + 24575, 0)}
        with self.assertRaisesRegex(ValueError, "第三方移植包"):
            gpt.active_boot_slot(zero_entries)

        # 64 MiB boot_a -> mentions 96 MiB and third-party LUN4 hint
        small_entries = {"boot_a": (1000, 1000 + 16383, 0x7F << 48), "boot_b": (30000, 30000 + 24575, 0)}
        with self.assertRaisesRegex(ValueError, "96 MiB"):
            gpt.check_install_slot(small_entries, "a")

        # Low battery message clearly explains plugging charger bypasses 50% wait
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            cfg = ENG.EngineConfig(
                work_root=root,
                power_sysfs=root / "pwr",
                elden_repo=REPO_ROOT,
                slot="a",
                dry_run=True,
            )
            fake_pwr = TAB.PowerStatus(battery_pct=22, charger_online=False)
            with mock.patch.object(TAB, "read_linux_power_status", return_value=fake_pwr):
                with self.assertRaisesRegex(RuntimeError, "插上充电器即可立即开始"):
                    ENG.run_on_device_install(cfg)

    def test_p1_b_lz4_frame_dependent_blocks_and_p2_a_ui_done_screen(self) -> None:
        """P1-B: LZ4 Frame with B.Indep=0 (dependent blocks) supports cross-block 64 KiB back-refs;
        P2-A: ui.c dynamically formats A/B slot warning & renders recovery_hint on install/deep-clean."""
        import struct
        import elden_boot_image as ebi
        from elden_wizard.backup import classify_boot_image_content

        # 1. Build a 2-block LZ4 Frame where Block 2 back-references bytes decoded in Block 1
        blk1_raw = bytearray(128)
        blk1_raw[56:60] = b"ARMd"
        blk1_raw[64:80] = b"ELDEN_CROSS_BLK!"
        # Block 2: 2 literals ("XY") + match referencing offset 66 (64 bytes back into blk1_raw[64:80]), len 16
        # After 2 literals, len(out) = 130; start = 130 - 66 = 64 -> blk1_raw[64:80] == b"ELDEN_CROSS_BLK!"
        blk2_comp = bytes([
            (2 << 4) | 12,  # lit_len=2, match_len=12+4=16
            ord("X"), ord("Y"),
            66 & 0xFF, (66 >> 8) & 0xFF,  # offset=66 > 2 (crosses into block 1!)
        ])
        expected_raw = bytes(blk1_raw) + b"XY" + b"ELDEN_CROSS_BLK!"

        def _make_lz4_frame(flg_byte: int) -> bytes:
            hdr = ebi.LZ4_FRAME_MAGIC + bytes([flg_byte, 0x40, 0x00])  # FLG, BD, HC
            b1 = struct.pack("<I", 0x80000000 | len(blk1_raw)) + bytes(blk1_raw)  # uncompressed block 1
            b2 = struct.pack("<I", len(blk2_comp)) + blk2_comp                    # compressed block 2
            end = struct.pack("<I", 0)
            return hdr + b1 + b2 + end

        # Dependent blocks (FLG=0x40, B.Indep=0) MUST decompress cleanly and classify as stock_android
        dep_stream = _make_lz4_frame(0x40)
        self.assertEqual(ebi._decompress_lz4_kernel(dep_stream), expected_raw)

        # Independent blocks (FLG=0x60, B.Indep=1) MUST reject cross-block offset
        indep_stream = _make_lz4_frame(0x60)
        with self.assertRaisesRegex(ValueError, "Invalid LZ4 match offset"):
            ebi._decompress_lz4_kernel(indep_stream)

        with tempfile.TemporaryDirectory() as td:
            boot_p = Path(td) / "lz4_dep_boot.img"
            hdr = bytearray(4096)
            struct.pack_into("<8sIIII", hdr, 0, b"ANDROID!", len(dep_stream), 0, 0, 1584)
            struct.pack_into("<I", hdr, 40, 4)
            boot_p.write_bytes(bytes(hdr) + dep_stream)
            cls = classify_boot_image_content(boot_p)
            self.assertEqual(cls["kind"], "stock_android")
            self.assertEqual(cls["kernel_compression"], "lz4")

        # 2. P2-A: server emits recovery_hint only when Android userdata may be shrunk/rebuilt,
        #    respects en/zh language, and ui.c dynamically formats slot warning & renders recovery_hint.
        server = _load("elden_setup_server_p2a", "scripts/installer/elden_setup_server.py")
        srv = server.EldenSetupServer(lambda line: None, async_net=False)
        for mode, layout, lang, expect_hint in (
            ("install", "android-macos", "zh", True),
            ("deep-clean-install", "android-linux-macos", "en", True),
            ("install", "macos-only", "zh", False),
            ("update", "android-macos", "zh", False),
            ("reinstall-macos", "android-macos", "zh", False),
        ):
            srv.mode = mode
            srv.layout = layout
            srv.lang = lang
            with mock.patch.object(server.engine, "run_on_device_install", return_value={"slot": "b", "slot_marked": True}):
                srv._run_install()
            done = srv.current()
            self.assertEqual(done["layout"], layout)
            if expect_hint:
                self.assertIn("fastboot -w", done["recovery_hint"])
            else:
                self.assertEqual(done["recovery_hint"], "")

        ui_src = (REPO_ROOT / "scripts/builder/elden-ui/ui.c").read_text(encoding="utf-8")
        self.assertIn("%c 槽未标记为启动成功", ui_src)
        self.assertIn("Slot %c was not marked successful", ui_src)
        self.assertIn('jstr(m, "slot")', ui_src)
        self.assertIn('jstr(m, "recovery_hint")', ui_src)

    def test_update_repairs_legacy_mac_and_preserves_unrecoverable_identity(self) -> None:
        with _OnDeviceE2EHarness() as h:
            def run(mode, name):
                cfg = h.make_cfg(mode, name)
                cfg.layout = "macos"
                result = ENG.run_on_device_install(cfg, ops=h.make_ops(cfg))
                self.assertTrue(result["ok"])
                return result["identity_action"]

            self.assertEqual(run("install", "initial"), "generated")
            live = h.esp_dir / ENG.IDENTITY_REL
            backup = h.esp_dir / ENG.IDENTITY_BACKUP_REL
            original = live.read_bytes()
            body = original[:16] + ENG.ei.PLACEHOLDER_WIFI_MAC + original[22:60]
            legacy = body + struct.pack("<I", zlib.crc32(body))
            live.write_bytes(legacy)
            backup.unlink()
            self.assertEqual(run("update", "legacy"), "repaired_mac")
            fixed = live.read_bytes()
            ENG.ei.unpack_identity(fixed)
            self.assertEqual((fixed[:16], fixed[22:60]), (legacy[:16], legacy[22:60]))
            self.assertEqual(backup.read_bytes(), fixed)
            archive = backup.parent / "identity-originals" / (ENG.ei.fingerprint(legacy) + ".bin")
            self.assertEqual(archive.read_bytes(), legacy)
            self.assertEqual(run("update", "retry"), "preserved")
            self.assertEqual(live.read_bytes(), fixed)
            live.write_bytes(legacy)
            self.assertEqual(run("update", "restore"), "restored_from_backup")
            self.assertEqual(live.read_bytes(), fixed)

            corrupt = legacy[:-1] + bytes([legacy[-1] ^ 1])
            live.write_bytes(corrupt)
            backup.unlink()
            self.assertEqual(run("update", "invalid"), "deferred")
            self.assertEqual(live.read_bytes(), corrupt)
            self.assertFalse(backup.exists())
            self.assertEqual(run("reinstall-macos", "reinstall"), "deferred")
            self.assertEqual(live.read_bytes(), corrupt)

    def test_pitfall158_on_device_identity_generation_preservation_and_builder_staging(self) -> None:
        """Pitfall #158: builder bundles elden_identity.py; on-device install generates DRID v2
        EFI/DARWIN/IDENTITY.BIN; update self-heals when missing and preserves when present;
        reinstall-macos rescues IDENTITY.BIN across ESP reformat without rotating ECID."""
        ei = _load("elden_identity_p158", "scripts/elden_identity.py")

        # 1. Installer builder must bundle scripts/elden_identity.py into stage_installer_modules & PYTHON_SMOKE
        self.assertIn("elden_identity", BLD.PYTHON_SMOKE)
        bld_src = (REPO_ROOT / "scripts/builder/elden-installer-build.py").read_text(encoding="utf-8")
        self.assertIn('"scripts/elden_identity.py"', bld_src)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            BLD.stage_installer_modules(root, REPO_ROOT)
            self.assertTrue((root / "opt/erhai/elden/scripts/elden_identity.py").is_file())

        # 2. Direct _ensure_esp_identity invariants: generate, preserve, mismatch-refusal, corrupt-recovery
        with tempfile.TemporaryDirectory() as td:
            esp = Path(td) / "esp"
            esp.mkdir()
            act1, fp1 = ENG._ensure_esp_identity(esp)
            self.assertEqual(act1, "generated")
            id_path = esp / "EFI/DARWIN/IDENTITY.BIN"
            bak_path = esp / "EFI/elden-installer/backup/IDENTITY.BIN"
            self.assertTrue(id_path.is_file())
            self.assertTrue(bak_path.is_file())
            raw1 = id_path.read_bytes()
            self.assertEqual(bak_path.read_bytes(), raw1)
            ecid1, mac1, serial1, mlb1 = ei.unpack_identity(raw1)
            self.assertEqual(fp1, ei.fingerprint(raw1))

            # Repeat call preserves exact bytes (no ECID rotation)
            act2, fp2 = ENG._ensure_esp_identity(esp)
            self.assertEqual(act2, "preserved")
            self.assertEqual(fp2, fp1)
            self.assertEqual(id_path.read_bytes(), raw1)

            # Conflicting staged identity must refuse to overwrite existing valid ESP identity
            other_staged = Path(td) / "other-IDENTITY.BIN"
            other_staged.write_bytes(ei.generate_identity())
            with self.assertRaisesRegex(ValueError, "IDENTITY MISMATCH"):
                ENG._ensure_esp_identity(esp, staged_identity=other_staged)
            self.assertEqual(id_path.read_bytes(), raw1)

            # Corrupt live IDENTITY.BIN recovers original ECID from backup instead of rotating
            id_path.write_bytes(b"\x00" * 10)
            act3, fp3 = ENG._ensure_esp_identity(esp)
            self.assertEqual(act3, "restored_from_backup")
            self.assertEqual(fp3, fp1)
            self.assertEqual(id_path.read_bytes(), raw1)

            # Non-empty corrupt live IDENTITY.BIN with NO backup refuses to silently rotate ECID
            bak_path.unlink()
            id_path.write_bytes(b"\x00" * 10)
            with self.assertRaisesRegex(ValueError, "Refusing to silently rotate ECID"):
                ENG._ensure_esp_identity(esp)

        # 3. E2E install -> update (preserved) -> legacy update (self-heal) -> reinstall-macos (rescued across reformat)
        with _OnDeviceE2EHarness() as h:
            cfg_inst = h.make_cfg("install", "w-p158-install")
            cfg_inst.layout = "macos"
            res_inst = ENG.run_on_device_install(cfg_inst, ops=h.make_ops(cfg_inst))
            self.assertTrue(res_inst["ok"])
            self.assertEqual(res_inst["identity_action"], "generated")
            id_file = h.esp_dir / "EFI/DARWIN/IDENTITY.BIN"
            bak_file = h.esp_dir / "EFI/elden-installer/backup/IDENTITY.BIN"
            self.assertTrue(id_file.is_file())
            self.assertTrue(bak_file.is_file())
            raw_inst = id_file.read_bytes()
            ecid, mac, serial, mlb = ei.unpack_identity(raw_inst)
            self.assertEqual(bak_file.read_bytes(), raw_inst)
            self.assertEqual(res_inst["identity_fingerprint"], ei.fingerprint(raw_inst))
            # Never leak raw secrets into return summary or state.json
            summary_json = json.dumps(res_inst)
            state_json = json.dumps(TAB.load_resumable_state(h.esp_dir))
            for secret in (serial, mlb, ecid.hex(), mac.hex()):
                self.assertNotIn(secret, summary_json)
                self.assertNotIn(secret, state_json)

            # Update mode preserves existing IDENTITY.BIN byte-for-byte
            cfg_upd = h.make_cfg("update", "w-p158-update")
            res_upd = ENG.run_on_device_install(cfg_upd, ops=h.make_ops(cfg_upd))
            self.assertTrue(res_upd["ok"])
            self.assertEqual(res_upd["identity_action"], "preserved")
            self.assertEqual(id_file.read_bytes(), raw_inst)

            # Reinstall-macos reformats ESP yet rescues and restores exact IDENTITY.BIN without rotating ECID
            cfg_re = h.make_cfg("reinstall-macos", "w-p158-reinstall")
            ops_re = h.make_ops(cfg_re)
            res_re = ENG.run_on_device_install(cfg_re, ops=ops_re)
            self.assertTrue(res_re["ok"])
            self.assertEqual(ops_re.formatted_esp, 1)
            self.assertEqual(res_re["identity_action"], "restored_from_staged")
            self.assertEqual(id_file.read_bytes(), raw_inst)
            self.assertEqual(bak_file.read_bytes(), raw_inst)

            # Legacy installer upgrade: missing both live and backup IDENTITY.BIN self-heals on update
            id_file.unlink()
            bak_file.unlink()
            cfg_heal = h.make_cfg("update", "w-p158-heal")
            res_heal = ENG.run_on_device_install(cfg_heal, ops=h.make_ops(cfg_heal))
            self.assertTrue(res_heal["ok"])
            self.assertEqual(res_heal["identity_action"], "generated")
            healed_raw = id_file.read_bytes()
            ei.unpack_identity(healed_raw)
            self.assertEqual(bak_file.read_bytes(), healed_raw)

    def test_pitfall166_installer_ui_parity_source_stamp_and_nonblank_ppm(self) -> None:
        import lzma

        ui_dir = REPO_ROOT / "scripts/builder/elden-ui"
        src_sha = BLD.compute_elden_ui_source_sha256(ui_dir)
        self.assertRegex(src_sha, r"^[0-9a-f]{64}$")

        srv_src = (REPO_ROOT / "scripts/installer/elden_setup_server.py").read_text(encoding="utf-8")
        screens = BLD.extract_setup_server_screens(srv_src)
        self.assertIn("diagnostics", screens)
        self.assertTrue(
            {"welcome", "layouts", "account", "wifi", "diagnostics", "confirm", "progress", "done", "error"} <= screens,
            screens,
        )

        ui_c = (ui_dir / "ui.c").read_text(encoding="utf-8")
        for sname in sorted(screens):
            self.assertIn(f'"{sname}"', ui_c, f"ui.c missing screen branch {sname!r}")
        self.assertIn("build_unknown_screen", ui_c)
        self.assertIn("lv_obj_set_hidden", ui_c)

        main_c = (ui_dir / "main.c").read_text(encoding="utf-8")
        self.assertIn("ELDEN_UI_SRC_SHA256", main_c)
        self.assertIn('"--version"', main_c)

        def _make_valid_root(root: Path, *, ui_blob: bytes, sums_text: str) -> None:
            root.mkdir(parents=True, exist_ok=True)
            (root / "init").write_text(BLD.generate_elden_init_script(900), encoding="utf-8")
            (root / "lib/firmware").mkdir(parents=True, exist_ok=True)
            (root / "bin").mkdir(parents=True, exist_ok=True)
            (root / "bin/busybox").write_bytes(b"\x7fELF")
            ui_dst = root / "opt/erhai/ui/erhai-installer-ui"
            ui_dst.parent.mkdir(parents=True, exist_ok=True)
            ui_dst.write_bytes(ui_blob)
            BLD.stage_elden_runtime_files(root, REPO_ROOT)
            BLD.stage_public_aosp_testkey(root, REPO_ROOT)
            pb_dst = root / "opt/erhai/prebuilt.sha256"
            pb_dst.parent.mkdir(parents=True, exist_ok=True)
            pb_dst.write_text(sums_text, encoding="utf-8")

        valid_ui = (
            b"\x7fELF\x00"
            + b"".join(s.encode("ascii") + b"\x00" for s in sorted(screens))
            + f"ELDEN_UI_SRC_SHA256={src_sha}\x00".encode("ascii")
        )
        stale_ui = (
            b"\x7fELF\x00"
            + b"".join(s.encode("ascii") + b"\x00" for s in sorted(screens - {"diagnostics"}))
        )
        wrong_stamp_ui = (
            b"\x7fELF\x00"
            + b"".join(s.encode("ascii") + b"\x00" for s in sorted(screens))
            + (b"ELDEN_UI_SRC_SHA256=" + b"0" * 64 + b"\x00")
        )
        sums_txt = "a" * 64 + "  elden-prebuilt-boot.tar.zst\n"

        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            sums_file = td_p / "PREBUILT-SHA256SUMS"
            sums_file.write_text(sums_txt, encoding="utf-8")

            good_root = td_p / "good"
            _make_valid_root(good_root, ui_blob=valid_ui, sums_text=sums_txt)
            self.assertEqual(
                BLD.audit_installer_ui_and_parity(good_root, elden_repo=REPO_ROOT, prebuilt_sums_path=sums_file),
                [],
            )

            stale_root = td_p / "stale"
            _make_valid_root(stale_root, ui_blob=stale_ui, sums_text="b" * 64 + "  old.tar.zst\n")
            errs = BLD.audit_installer_ui_and_parity(stale_root, elden_repo=REPO_ROOT, prebuilt_sums_path=sums_file)
            self.assertTrue(any("diagnostics" in e for e in errs), errs)
            self.assertTrue(any("ELDEN_UI_SRC_SHA256" in e for e in errs), errs)
            self.assertTrue(any("PREBUILT_PARITY" in e for e in errs), errs)

            wrong_root = td_p / "wrong"
            _make_valid_root(wrong_root, ui_blob=wrong_stamp_ui, sums_text=sums_txt)
            errs_w = BLD.audit_installer_ui_and_parity(wrong_root, elden_repo=REPO_ROOT, prebuilt_sums_path=sums_file)
            self.assertTrue(any("mismatch" in e for e in errs_w), errs_w)

            # untracked stamp MUST be rejected even when elden_repo=None
            untracked_ui = (
                b"\x7fELF\x00"
                + b"".join(s.encode("ascii") + b"\x00" for s in sorted(screens))
                + b"ELDEN_UI_SRC_SHA256=untracked\x00"
            )
            untracked_root = td_p / "untracked"
            _make_valid_root(untracked_root, ui_blob=untracked_ui, sums_text=sums_txt)
            errs_u = BLD.audit_installer_ui_and_parity(untracked_root, elden_repo=None)
            self.assertTrue(any("untracked" in e for e in errs_u), errs_u)

            # Expanded SCRIPT_PARITY: stale helper, multiboot module, board config, and /init MUST fail
            drift_root = td_p / "drift"
            _make_valid_root(drift_root, ui_blob=valid_ui, sums_text=sums_txt)
            (drift_root / "opt/erhai/elden/scripts/elden-assemble-macos.py").write_text("# stale\n", encoding="utf-8")
            (drift_root / "opt/erhai/elden/scripts/multiboot/gpt_planner.py").write_text("# stale\n", encoding="utf-8")
            (drift_root / "opt/erhai/elden/boards/elden/board.toml").write_text("# stale\n", encoding="utf-8")
            (drift_root / "init").write_text("#!/bin/sh\necho stale\n", encoding="utf-8")
            errs_d = BLD.audit_installer_ui_and_parity(drift_root, elden_repo=REPO_ROOT, prebuilt_sums_path=sums_file)
            self.assertTrue(any("scripts/elden-assemble-macos.py" in e for e in errs_d), errs_d)
            self.assertTrue(any("scripts/multiboot/gpt_planner.py" in e for e in errs_d), errs_d)
            self.assertTrue(any("boards/elden/board.toml" in e for e in errs_d), errs_d)
            self.assertTrue(any("/init differs" in e for e in errs_d), errs_d)

            # QEMU smoke screen coverage + non-fallback title assertions
            self.assertEqual(BLD.verify_qemu_smoke_covers_server_screens(good_root), [])
            smoke_frames = BLD.build_qemu_ui_smoke_frames()
            self.assertTrue(all(lbl for _fn, _payload, lbl in smoke_frames))
            self.assertEqual(smoke_frames[-1][2], "安装器界面版本不匹配")
            self.assertTrue(all(lbl != "安装器界面版本不匹配" for _fn, _payload, lbl in smoke_frames[:-1]))
            extra_srv_root = td_p / "extra_srv"
            _make_valid_root(extra_srv_root, ui_blob=valid_ui, sums_text=sums_txt)
            srv_copy = extra_srv_root / "opt/erhai/elden/scripts/installer/elden_setup_server.py"
            srv_copy.write_text(srv_copy.read_text(encoding="utf-8") + '\n# {"screen": "brand_new_screen"}\n', encoding="utf-8")
            self.assertEqual(BLD.verify_qemu_smoke_covers_server_screens(extra_srv_root), ["brand_new_screen"])
            with self.assertRaisesRegex(RuntimeError, "UNCOVERED_SCREEN_IN_QEMU_SMOKE"):
                BLD.run_qemu_ui_smoke(extra_srv_root, Path("/bin/false"), td_p / "shots")

            # _parse_newc_cpio_to_dir MUST preserve leading dots on dotfiles (./.hidden -> .hidden)
            dot_src = td_p / "dot_src"
            dot_src.mkdir()
            (dot_src / ".hidden_marker").write_text("ok\n", encoding="utf-8")
            dot_cpio = td_p / "dot.cpio"
            BLD.write_newc_cpio(dot_src, dot_cpio)
            dot_out = td_p / "dot_out"
            dot_out.mkdir()
            BLD._parse_newc_cpio_to_dir(dot_cpio.read_bytes(), dot_out)
            self.assertTrue((dot_out / ".hidden_marker").is_file())
            self.assertFalse((dot_out / "hidden_marker").exists())

            # Verify PPM non-blank detector: header/footer only (blank center) MUST fail
            w, h = 3040, 1904
            bg = bytes((0x0B, 0x0D, 0x12))
            fg = bytes((0xF4, 0xF6, 0xFA))
            hdr_band = fg * (w * 124)
            blank_mid = bg * (w * (1820 - 124))
            ftr_band = fg * (w * (h - 1820))
            blank_ppm = td_p / "blank.ppm"
            blank_ppm.write_bytes(f"P6\n{w} {h}\n255\n".encode("ascii") + hdr_band + blank_mid + ftr_band)
            ok_b, ratio_b = BLD.verify_headless_ppm_nonblank(blank_ppm)
            self.assertFalse(ok_b, f"Expected blank frame failure, got ratio={ratio_b}")
            self.assertEqual(ratio_b, 0.0)

            card_mid = bg * (w * 400) + fg * (w * 300) + bg * (w * (1820 - 124 - 700))
            good_ppm = td_p / "good.ppm"
            good_ppm.write_bytes(f"P6\n{w} {h}\n255\n".encode("ascii") + hdr_band + card_mid + ftr_band)
            ok_g, ratio_g = BLD.verify_headless_ppm_nonblank(good_ppm)
            self.assertTrue(ok_g, f"Expected non-blank frame pass, got ratio={ratio_g}")

            # Verify audit_installer_image_file catches stale UI in both bootimg v2 and GKI v4 images
            def _pack_cpio_xz(src_root: Path) -> bytes:
                cpio_p = td_p / f"{src_root.name}.cpio"
                BLD.write_newc_cpio(src_root, cpio_p)
                return lzma.compress(cpio_p.read_bytes(), format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC32)

            def _make_gki_kernel(rd_xz: bytes) -> bytes:
                k = bytearray(8192)
                k[56:60] = b"ARMd"
                return bytes(k) + rd_xz + b"\x00" * ((-len(rd_xz)) % 4096)

            good_xz = _pack_cpio_xz(good_root)
            stale_xz = _pack_cpio_xz(stale_root)

            v2_good = td_p / "v2_good.img"
            v2_good.write_bytes(BLD.write_v2_boot(b"K" * 4096, good_xz, b"D" * 512, b"rdinit=/init"))
            rep_v2_good = BLD.audit_installer_image_file(v2_good, elden_repo=REPO_ROOT, prebuilt_sums_path=sums_file)
            self.assertTrue(rep_v2_good["ok"], rep_v2_good)
            self.assertTrue(rep_v2_good["prebuilt_sums_match"])

            v2_stale = td_p / "v2_stale.img"
            v2_stale.write_bytes(BLD.write_v2_boot(b"K" * 4096, stale_xz, b"D" * 512, b"rdinit=/init"))
            rep_v2_stale = BLD.audit_installer_image_file(v2_stale, elden_repo=REPO_ROOT, prebuilt_sums_path=sums_file)
            self.assertFalse(rep_v2_stale["ok"])
            self.assertTrue(any("diagnostics" in e for e in rep_v2_stale["errors"]), rep_v2_stale["errors"])

            v4_good = td_p / "v4_good.img"
            v4_good.write_bytes(BLD.write_gki_v4_boot(_make_gki_kernel(good_xz)))
            rep_v4_good = BLD.audit_installer_image_file(v4_good, elden_repo=REPO_ROOT, prebuilt_sums_path=sums_file)
            self.assertTrue(rep_v4_good["ok"], rep_v4_good)
            self.assertEqual(rep_v4_good["format"], "gki_v4")

            v4_stale = td_p / "v4_stale.img"
            v4_stale.write_bytes(BLD.write_gki_v4_boot(_make_gki_kernel(stale_xz)))
            rep_v4_stale = BLD.audit_installer_image_file(v4_stale, elden_repo=REPO_ROOT, prebuilt_sums_path=sums_file)
            self.assertFalse(rep_v4_stale["ok"])
            self.assertTrue(any("diagnostics" in e for e in rep_v4_stale["errors"]), rep_v4_stale["errors"])

    def test_pitfall167_installer_wifi_ath12k_retune_dhcp_and_scan_serialization(self) -> None:
        """Pitfall #167: guard ath12k retune, harden erhai-net Wi-Fi/DHCP retries, serialize scan/connect & ignore double-taps."""
        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            mod_dir = td_p / "lib/modules"
            mod_dir.mkdir(parents=True)
            ath_ko = mod_dir / "ath12k.ko"

            # 1. ELF ath12k.ko without retune string must fail both guard and compliance audit
            ath_ko.write_bytes(b"\x7fELF" + b"\x00" * 64 + b"ath12k_core_init\x00")
            errs_bad = BLD.audit_ath12k_assoc_retune_guard(ath_ko)
            self.assertEqual(len(errs_bad), 1)
            self.assertIn("Pitfall #167", errs_bad[0])
            comp_errs = BLD.audit_initramfs_compliance(td_p)
            self.assertTrue(any("Pitfall #167" in e for e in comp_errs), comp_errs)

            # 2. ELF ath12k.ko with retune marker passes; tiny non-ELF mock is skipped
            ath_ko.write_bytes(b"\x7fELF" + b"\x00" * 64 + b"assoc retune: off-channel %u MHz for %u ms\x00")
            self.assertEqual(BLD.audit_ath12k_assoc_retune_guard(ath_ko), [])
            ath_ko.write_bytes(b"MOCK")
            self.assertEqual(BLD.audit_ath12k_assoc_retune_guard(ath_ko), [])

            # 3. patch_erhai_net_wifi_resilience is syntax-valid, idempotent, and satisfies parity gate
            upstream_net = (
                "#!/usr/bin/env python3\n"
                "import ipaddress, json, os, re, socket, subprocess, sys, time, urllib.parse, urllib.request\n"
                "from pathlib import Path\n"
                "CTRL = Path('/run/wpa_supplicant')\n"
                "CONF = Path('/run/erhai/wpa_supplicant.conf')\n"
                "RESOLV = Path('/run/resolv.conf')\n"
                "class Supplicant:\n"
                "    def __init__(self, ifname):\n"
                "        CONF.write_text(f'ctrl_interface={CTRL}\\nupdate_config=0\\n')\n"
                "def connect(wpa, ssid, psk):\n"
                "    pass\n"
                "def by_address(url):\n"
                "    return False\n"
                "def set_clock():\n"
                "    pass\n"
                "def main():\n"
                "    pass\n"
            )
            net_p = td_p / "erhai-net"
            net_p.write_text(upstream_net, encoding="utf-8")
            BLD.patch_erhai_net_clock_sync(net_p)
            BLD.patch_erhai_net_wifi_resilience(net_p)
            once_txt = net_p.read_text(encoding="utf-8")
            # Idempotent second pass
            BLD.patch_erhai_net_wifi_resilience(net_p)
            twice_txt = net_p.read_text(encoding="utf-8")
            self.assertEqual(once_txt, twice_txt)
            compile(twice_txt, str(net_p), "exec")
            for tok in ("sae_pwe=2", "'-B'", "hostname:elden", "SCAN freq=", "ieee80211w", "/run/erhai/net.log", "time.sleep(0.4)", "wpa.events.clear()"):
                self.assertIn(tok, twice_txt, f"Patched erhai-net missing {tok!r}")

            # 3b. Behavioral check on patched erhai-net: stale wpa.events do not poison legacy WPA2 retry,
            # ATTACH is issued once, and 3rd DHCP attempt after off-channel nudge uses broadcast '-B'.
            ns: dict = {}
            exec(compile(twice_txt, str(net_p), "exec"), ns)

            class _FakeSock:
                def __init__(self) -> None:
                    self.timeouts: list[float] = []

                def settimeout(self, t: float) -> None:
                    self.timeouts.append(t)

            class _FakeWpa:
                def __init__(self) -> None:
                    self.ifname = "wlan0"
                    self.sock = _FakeSock()
                    self.events: list[str] = []
                    self.cmds: list[str] = []
                    self.attempt = 0
                    self.state = "SCANNING"

                def request(self, cmd: str) -> str:
                    self.cmds.append(cmd)
                    if cmd == "ADD_NETWORK":
                        self.attempt += 1
                        return str(self.attempt - 1)
                    if cmd.startswith("SELECT_NETWORK"):
                        if self.attempt == 1:
                            # Inject TWO reject events so one remains stale after attempt 1 returns retry_legacy
                            self.events.extend(["CTRL-EVENT-AUTH-REJECT status=1", "CTRL-EVENT-AUTH-REJECT stale"])
                        else:
                            self.state = "COMPLETED"
                    return "OK"

                def status(self) -> dict:
                    return {"wpa_state": self.state, "freq": "5180"}

                def event(self):
                    return self.events.pop(0) if self.events else None

            fake_wpa = _FakeWpa()
            udhcpc_cmds: list[list[str]] = []

            def _fake_subproc_run(cmd, **kwargs):
                udhcpc_cmds.append(list(cmd))
                # Fail attempts 1 & 2, succeed on attempt 3 after off-channel SCAN nudge
                rc = 0 if len(udhcpc_cmds) >= 3 else 1
                return subprocess.CompletedProcess(cmd, rc, stdout="lease ok" if rc == 0 else "no lease")

            with (
                mock.patch.object(ns["subprocess"], "run", side_effect=_fake_subproc_run),
                mock.patch.object(ns["time"], "sleep", return_value=None),
                mock.patch.dict(ns, {"check_names": lambda: None, "set_clock": lambda: None, "NET_LOG": td_p / "net.log"}),
            ):
                ns["connect"](fake_wpa, "HomeWiFi", "secret123")
            self.assertEqual(fake_wpa.cmds.count("ATTACH"), 1)
            self.assertTrue(any(c.startswith("SCAN freq=2412") for c in fake_wpa.cmds), fake_wpa.cmds)
            self.assertEqual(len(udhcpc_cmds), 3)
            self.assertNotIn("-B", udhcpc_cmds[0])
            self.assertIn("-B", udhcpc_cmds[1])
            self.assertIn("-B", udhcpc_cmds[2])

            # 4. audit_installer_ui_and_parity catches unpatched bin/erhai-net and accepts patched one
            ui_dir = REPO_ROOT / "scripts/builder/elden-ui"
            src_sha = BLD.compute_elden_ui_source_sha256(ui_dir)
            srv_src = (REPO_ROOT / "scripts/installer/elden_setup_server.py").read_text(encoding="utf-8")
            screens = BLD.extract_setup_server_screens(srv_src)
            ui_dst = td_p / "opt/erhai/ui/erhai-installer-ui"
            ui_dst.parent.mkdir(parents=True, exist_ok=True)
            ui_dst.write_bytes(
                b"\x7fELF\x00"
                + b"".join(s.encode("ascii") + b"\x00" for s in sorted(screens))
                + f"ELDEN_UI_SRC_SHA256={src_sha}\x00".encode("ascii")
            )
            BLD.stage_elden_runtime_files(td_p, REPO_ROOT)
            bin_net = td_p / "bin/erhai-net"
            bin_net.parent.mkdir(parents=True, exist_ok=True)
            bin_net.write_text(upstream_net, encoding="utf-8")
            errs_unpatched = BLD.audit_installer_ui_and_parity(td_p, elden_repo=REPO_ROOT)
            self.assertTrue(any("WIFI_PARITY" in e for e in errs_unpatched), errs_unpatched)
            bin_net.write_text(twice_txt, encoding="utf-8")
            self.assertEqual(BLD.audit_installer_ui_and_parity(td_p, elden_repo=REPO_ROOT), [])

        # 5. EldenSetupServer serializes scan/connect, cancels in-flight scan, ignores duplicate connect, uses timeout=65.0
        setup_mod = _load("elden_setup_server_p167", "scripts/installer/elden_setup_server.py")
        msgs: list[dict] = []
        srv = setup_mod.EldenSetupServer(
            lambda line: msgs.append(json.loads(line)),
            async_net=False,
            clock_sync_fn=lambda force=False: {"ok": True},
            device_probe_fn=lambda: {
                "model": "TB322FC", "ram_gb": 16, "disk_gb": 512, "systems": ["android"],
                "battery": 85, "charging": True, "unlocked": False, "fw_ok": True, "fw_count": 14, "installed": None,
            },
        )
        srv.wifi_networks = [{"ssid": "CachedAP", "signal": 4, "secure": False}]
        srv.send({"screen": "wifi", "networks": srv.wifi_networks})

        # _do_scan skips while _connecting_ssid is active
        srv._connecting_ssid = "HomeWiFi"
        with mock.patch.object(srv, "_erhai_net") as m_net:
            srv._do_scan()
            m_net.assert_not_called()
            srv._start_scan_async()
            m_net.assert_not_called()
        srv._connecting_ssid = None

        # _start_connect_async cancels active scan proc and passes timeout=90.0
        fake_proc = mock.MagicMock()
        srv._scan_proc = fake_proc
        observed_timeouts: list[float] = []

        def _fake_erhai_net(*args, timeout=45.0):
            if args and args[0] == "connect":
                observed_timeouts.append(timeout)
            return ""

        with (
            mock.patch.object(srv, "_erhai_net", side_effect=_fake_erhai_net),
            mock.patch.object(srv, "_refresh_net_status_quick", return_value=True),
        ):
            srv._start_connect_async("HomeWiFi", "pw123456", "")
        fake_proc.terminate.assert_called_once()
        self.assertIsNone(srv._scan_proc)
        self.assertEqual(observed_timeouts, [90.0])
        self.assertIsNone(srv._connecting_ssid)

        # Duplicate connect for same SSID while async net_worker is alive is ignored
        srv.async_net = True
        gate = threading.Event()
        started = threading.Event()
        calls: list[str] = []

        def _slow_connect(*args, timeout=45.0):
            if args and args[0] == "connect":
                calls.append(args[1])
                started.set()
                gate.wait(2.0)
            return ""

        with (
            mock.patch.object(srv, "_erhai_net", side_effect=_slow_connect),
            mock.patch.object(srv, "_refresh_net_status_quick", return_value=True),
        ):
            srv._start_connect_async("HomeWiFi", "pw123456", "")
            self.assertTrue(started.wait(1.0))
            srv._start_connect_async("HomeWiFi", "pw123456", "")
            gate.set()
            assert srv.net_worker is not None
            srv.net_worker.join(timeout=2.0)
        self.assertEqual(calls, ["HomeWiFi"])
        self.assertIsNone(srv._connecting_ssid)

        # ui.c guards duplicate Connect taps while connecting
        self.assertIn('jstr(cur, "connecting")', (REPO_ROOT / "scripts/builder/elden-ui/ui.c").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
