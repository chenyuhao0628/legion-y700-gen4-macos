#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Read-only AVB / ABL / Qualcomm MBN anti-rollback diagnostic tool for TB322FC (elden).

100% offline, 100% read-only, pure Python 3 stdlib (zero external packages), and
privacy-safe (redacts host paths and never emits device serial numbers).

Designed to resolve locked-BL cross-version downgrade boot failures (e.g. ZUXOS
1.5.10.259 -> 1.1.11.073) by inspecting all four independent verification layers:
  1. AVB 2.0 chain & per-location rollback indices (`vbmeta@0`, `recovery@1`,
     `vbmeta_system@2`, `boot@3`, plus hash descriptors for `init_boot`/`vendor_boot`/
     `dtbo`/`pvmfw`).
  2. Qualcomm `abl.elf` static PE inspection (decompresses embedded LZMA `LinuxLoader`,
     extracts embedded AVB RSA root key SHA-1, and detects whether ABL contains the
     AVB rollback-index rejection branch).
  3. Qualcomm ELF/MBN (v3/v5/v6/v7/v8) Hash Segment metadata (`sw_id`, QTI/OEM
     `anti_rollback_version`) across `xbl`/`xbl_config`/`tz`/`hyp`/`abl`/`aop`/
     `devcfg`/`uefi`/`shrm`/`keymint`/etc.
  4. `rawprogram*.xml` / `patch*.xml` coverage and optional LUN4 GPT A/B slot flags.

Examples:
  # Compare two extracted official ROM directories (.073 vs .259) and emit Issue-ready Markdown:
  python3 scripts/elden_avb_downgrade_diag.py compare --old /path/to/073 --new /path/to/259 --markdown

  # Inspect a single ROM directory or dumped partition folder:
  python3 scripts/elden_avb_downgrade_diag.py inspect-dir /path/to/073 --markdown

  # Inspect a single abl.elf or MBN/ELF file or AVB image:
  python3 scripts/elden_avb_downgrade_diag.py inspect-abl /path/to/abl.elf
  python3 scripts/elden_avb_downgrade_diag.py inspect-mbn /path/to/xbl_s.melf
  python3 scripts/elden_avb_downgrade_diag.py inspect-avb /path/to/vbmeta_system.img
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
import lzma
from pathlib import Path
import struct
import sys
import xml.etree.ElementTree as ET

AOSP_TESTKEY_4096_SHA1 = "2597c218aae470a130f61162feaae70afd97f011"
AOSP_TESTKEY_2048_SHA1 = "cdbb77177f731920bbe0a0f94f84d9038ae0617d"
LENOVO_OEM_KEY_SHA1 = "8fcb864f11f53ed11284615fb67685522085d3a2"

KNOWN_KEYS = {
    AOSP_TESTKEY_4096_SHA1: "AOSP_testkey_rsa4096",
    AOSP_TESTKEY_2048_SHA1: "AOSP_testkey_rsa2048",
    LENOVO_OEM_KEY_SHA1: "Lenovo_OEM_8fcb864f",
}

AVB_ALGORITHMS = {
    0: "NONE",
    1: "SHA256_RSA2048",
    2: "SHA256_RSA4096",
    3: "SHA256_RSA8192",
    4: "SHA512_RSA2048",
    5: "SHA512_RSA4096",
    6: "SHA512_RSA8192",
}

# ABL static rollback-protection markers (matching LTBox abl/rollback.rs)
ABL_COMPARE_MESSAGE = b": Image rollback index is less than the stored rollback index."
ABL_READ_LOCATION = b"ReadRollbackIndex Location %d, RollbackIndex %d"
ABL_WRITE_LOCATION = b"WriteRollbackIndex Location %d, RollbackIndex %d"
ABL_READ_NOT_INIT = b"ReadRollbackIndex DeviceInfo not initalized"
ABL_WRITE_NOT_INIT = b"WriteRollbackIndex DeviceInfo not initalized"
ABL_NOT_UPDATING_SKIP = b"Not updating rollbackindex as current slot is unbootable"
ABL_VBRW_DEVICE_STATE = b"VBRwDeviceState"
ABL_UPDATING_INDEX = b"Updating rollback index %d, for location %d"
ABL_VB2_UPDATE_FLAG = b"VB2: UpdateRollbackIndex flag set"
ABL_VB2_UPDATE_DONE = b"VB2: UpdateRollbackIndex done."

MAX_DECOMPRESSED_BYTES = 64 * 1024 * 1024
MAX_LZMA_CANDIDATES = 128
MAX_PE_CANDIDATES = 64

AVB_CANDIDATE_NAMES = (
    ("vbmeta", ("vbmeta.img", "vbmeta_a.img")),
    ("vbmeta_system", ("vbmeta_system.img", "vbmeta_system_a.img")),
    ("boot", ("boot.img", "boot_a.img")),
    ("recovery", ("recovery.img", "recovery_a.img")),
    ("init_boot", ("init_boot.img", "init_boot_a.img")),
    ("vendor_boot", ("vendor_boot.img", "vendor_boot_a.img")),
    ("dtbo", ("dtbo.img", "dtbo_a.img")),
    ("pvmfw", ("pvmfw.img", "pvmfw_a.img", "pvmfe_a.img")),
)

LOWLEVEL_FIRMWARE_CANDIDATES = (
    ("xbl", ("xbl_s.melf", "xbl_s.elf", "xbl.elf", "xbl_a.img", "xbl_a.elf")),
    ("xbl_config", ("xbl_config.elf", "xbl_config_a.img", "xbl_config.mbn")),
    ("xbl_ramdump", ("XblRamdump.elf", "xbl_ramdump.elf", "xbl_ramdump_a.img")),
    ("uefi", ("uefi.elf", "uefi_a.img")),
    ("abl", ("abl.elf", "abl_a.img", "abl_a.elf")),
    ("tz", ("tz.mbn", "tz_a.img", "tz.elf")),
    ("hyp", ("hypvm.mbn", "hypvmperformance.mbn", "hyp.mbn", "hyp_a.img")),
    ("aop", ("aop.mbn", "aop_a.img")),
    ("aop_config", ("aop_devcfg.mbn", "aop_config_a.img")),
    ("devcfg", ("devcfg.mbn", "devcfg_a.img")),
    ("shrm", ("shrm.elf", "shrm_a.img")),
    ("cpucp", ("cpucp.elf", "cpucp_a.img")),
    ("qupfw", ("qupv3fw.elf", "qupfw_a.img")),
    ("keymint", ("km41.mbn", "keymint.mbn", "keymaster64.mbn", "keymaster_a.img")),
    ("storsec", ("storsec.mbn", "storsec_a.img")),
    ("uefisecapp", ("uefi_sec.mbn", "uefisecapp_a.img")),
    ("featenabler", ("featenabler.mbn", "featenabler_a.img")),
    ("imagefv", ("imagefv.elf", "imagefv_a.img")),
    ("multiimgoem", ("multi_image.mbn", "multiimgoem_a.img")),
    ("multiimgqti", ("multi_image_qti.mbn", "multiimgqti_a.img")),
    ("secdata", ("sec.dat",)),
    ("prog_firehose", ("prog_firehose_ddr.elf", "xbl_s_devprg_ns.melf")),
)

CRITICAL_XML_PARTITIONS = (
    "xbl_a",
    "xbl_config_a",
    "uefi_a",
    "abl_a",
    "tz_a",
    "hyp_a",
    "vbmeta_a",
    "vbmeta_system_a",
    "boot_a",
    "init_boot_a",
    "vendor_boot_a",
    "recovery_a",
    "dtbo_a",
    "super",
    "userdata",
    "metadata",
    "PrimaryGPT",
    "BackupGPT",
)


def classify_key(sha1: str | None) -> str:
    if not sha1:
        return "NONE"
    return KNOWN_KEYS.get(sha1.lower(), "UNKNOWN")


def format_rollback_index(value: int | None) -> str:
    if value is None:
        return "n/a"
    if 1_500_000_000 <= value <= 2_500_000_000:
        dt = datetime.fromtimestamp(value, tz=timezone.utc).strftime("%Y-%m-%d")
        return f"{value} ({dt})"
    return str(value)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(1 << 20)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


# ---------------------------------------------------------------------------
# Layer 1: AVB 2.0 image & descriptor parser (vbmeta + footer-based images)
# ---------------------------------------------------------------------------

def _parse_avb0_blob(blob: bytes) -> dict:
    if len(blob) < 256 or blob[:4] != b"AVB0":
        return {"error": "not an AVB0 struct"}
    (
        _magic,
        maj,
        minv,
        auth_sz,
        aux_sz,
        alg,
        _h_off,
        _h_sz,
        _s_off,
        _s_sz,
        pk_off,
        pk_sz,
        _pkm_off,
        _pkm_sz,
        desc_off,
        desc_sz,
        rb,
        flags,
        rb_loc,
    ) = struct.unpack_from(">4sIIQQIQQQQQQQQQQQII", blob, 0)

    if 256 + auth_sz + aux_sz > len(blob):
        return {"error": "truncated AVB0 auth/aux block"}

    aux = blob[256 + auth_sz : 256 + auth_sz + aux_sz]
    pk = aux[pk_off : pk_off + pk_sz] if pk_sz > 0 else b""
    pk_sha1 = hashlib.sha1(pk).hexdigest() if pk else None
    rel_str = blob[128:175].split(b"\x00", 1)[0].decode("utf-8", "replace")

    chains: list[dict] = []
    hashes: list[dict] = []
    props: dict[str, str] = {}
    hashtree_count = 0

    pos = desc_off
    end = min(desc_off + desc_sz, len(aux))
    while pos + 16 <= end:
        tag, nb = struct.unpack_from(">QQ", aux, pos)
        body = aux[pos + 16 : pos + 16 + nb]
        if len(body) < nb:
            break
        if tag == 0 and len(body) >= 16:  # Property
            kl, vl = struct.unpack_from(">QQ", body, 0)
            if 16 + kl + 1 + vl <= len(body):
                k = body[16 : 16 + kl].decode("utf-8", "replace")
                v = body[16 + kl + 1 : 16 + kl + 1 + vl].decode("utf-8", "replace")
                props[k] = v
        elif tag == 1:  # Hashtree
            hashtree_count += 1
        elif tag == 2 and len(body) >= 116:  # Hash (56B fields + 60B reserved)
            img_sz, alg_raw, pn_len, salt_len, dig_len, hflags = struct.unpack_from(
                ">Q32sIIII", body, 0
            )
            alg_name = alg_raw.split(b"\x00", 1)[0].decode("utf-8", "replace")
            off = 116
            pname = body[off : off + pn_len].decode("utf-8", "replace")
            off += pn_len
            salt = body[off : off + salt_len].hex()
            off += salt_len
            digest = body[off : off + dig_len].hex()
            hashes.append(
                {
                    "partition": pname,
                    "image_size": img_sz,
                    "hash_algorithm": alg_name,
                    "salt": salt,
                    "digest": digest,
                    "flags": hflags,
                }
            )
        elif tag == 4 and len(body) >= 76:  # Chain partition (16B fields + 60B reserved)
            loc, pn_len, cpk_len, cflags = struct.unpack_from(">IIII", body, 0)
            pname = body[76 : 76 + pn_len].decode("utf-8", "replace")
            cpk = body[76 + pn_len : 76 + pn_len + cpk_len]
            cpk_sha1 = hashlib.sha1(cpk).hexdigest() if cpk else None
            chains.append(
                {
                    "partition": pname,
                    "rollback_index_location": loc,
                    "flags": cflags,
                    "pubkey_sha1": cpk_sha1,
                    "key_class": classify_key(cpk_sha1),
                }
            )
        pos += 16 + nb

    return {
        "libavb_version": f"{maj}.{minv}",
        "algorithm": AVB_ALGORITHMS.get(alg, f"UNKNOWN({alg})"),
        "algorithm_id": alg,
        "rollback_index": rb,
        "rollback_index_fmt": format_rollback_index(rb),
        "flags": flags,
        "rollback_index_location": rb_loc,
        "pubkey_sha1": pk_sha1,
        "key_class": classify_key(pk_sha1),
        "release_string": rel_str,
        "chains": chains,
        "hashes": hashes,
        "hashtree_count": hashtree_count,
        "props": props,
    }


def inspect_avb_image(path: Path) -> dict:
    """Inspect a standalone vbmeta image (AVB0 at offset 0) or footer-signed partition (AVBf)."""
    size = path.stat().st_size
    info: dict = {
        "file": path.name,
        "size": size,
        "sha256_16": sha256_file(path)[:16],
        "format": None,
        "original_image_size": None,
        "payload_hash_valid": None,
    }
    if size < 64:
        info["error"] = "file too small"
        return info

    with path.open("rb") as fh:
        head = fh.read(4)
        fh.seek(max(0, size - 64))
        tail = fh.read(64)

        if head == b"AVB0":
            info["format"] = "vbmeta"
            fh.seek(0)
            blob = fh.read(min(size, 1 << 20))
            parsed = _parse_avb0_blob(blob)
            info.update(parsed)
            return info

        if tail[:4] == b"AVBf":
            info["format"] = "footer"
            f_maj, f_min, orig_size, vb_off, vb_len = struct.unpack_from(">IIQQQ", tail, 4)
            info["footer_version"] = f"{f_maj}.{f_min}"
            info["original_image_size"] = orig_size
            if not (256 <= vb_len <= (1 << 20) and vb_off + vb_len <= size - 64):
                info["error"] = f"invalid footer bounds (orig={orig_size}, vb_off={vb_off}, vb_len={vb_len})"
                return info
            fh.seek(vb_off)
            blob = fh.read(vb_len)
            parsed = _parse_avb0_blob(blob)
            info.update(parsed)

            # Verify hash descriptor digest if sha256/sha1
            if parsed.get("hashes"):
                hdesc = parsed["hashes"][0]
                alg = hdesc.get("hash_algorithm", "").lower()
                if alg in ("sha256", "sha1") and hdesc["image_size"] <= size:
                    hasher = hashlib.new(alg)
                    hasher.update(bytes.fromhex(hdesc["salt"]))
                    fh.seek(0)
                    rem = hdesc["image_size"]
                    while rem > 0:
                        chunk = fh.read(min(rem, 1 << 20))
                        if not chunk:
                            break
                        hasher.update(chunk)
                        rem -= len(chunk)
                    info["payload_hash_valid"] = hasher.hexdigest() == hdesc["digest"]
            return info

    info["error"] = "no AVB0 header or AVBf footer found"
    return info


# ---------------------------------------------------------------------------
# Layer 2: Qualcomm ELF/MBN (v3/v5/v6/v7/v8) Hash Segment & ARB parser
# ---------------------------------------------------------------------------

def inspect_mbn_elf(path: Path) -> dict:
    """Parse Qualcomm ELF32/ELF64 Hash Table Segment (MBN v3/v5/v6/v7/v8) metadata."""
    data = path.read_bytes()
    info: dict = {
        "file": path.name,
        "size": len(data),
        "sha256_16": hashlib.sha256(data).hexdigest()[:16],
        "is_elf": False,
        "hash_segment": None,
    }
    if len(data) < 64 or data[:4] != b"\x7fELF":
        return info

    info["is_elf"] = True
    ei_class = data[4]
    info["elf_class"] = "ELF64" if ei_class == 2 else ("ELF32" if ei_class == 1 else f"UNKNOWN({ei_class})")

    phs: list[tuple[int, int, int, int]] = []
    if ei_class == 2 and len(data) >= 64:
        e_phoff = struct.unpack_from("<Q", data, 32)[0]
        e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)
        for i in range(e_phnum):
            off = e_phoff + i * e_phentsize
            if off + 56 > len(data):
                break
            p_type, p_flags, p_offset, _va, _pa, p_filesz, _msz, _al = struct.unpack_from(
                "<IIQQQQQQ", data, off
            )
            phs.append((p_type, p_flags, p_offset, p_filesz))
    elif ei_class == 1 and len(data) >= 52:
        e_phoff = struct.unpack_from("<I", data, 28)[0]
        e_phentsize, e_phnum = struct.unpack_from("<HH", data, 42)
        for i in range(e_phnum):
            off = e_phoff + i * e_phentsize
            if off + 32 > len(data):
                break
            p_type, p_offset, _va, _pa, p_filesz, _msz, p_flags, _al = struct.unpack_from(
                "<IIIIIIII", data, off
            )
            phs.append((p_type, p_flags, p_offset, p_filesz))

    info["program_headers"] = len(phs)

    hash_seg_bounds = None
    for p_type, p_flags, p_offset, p_filesz in phs:
        qcom_seg_type = (p_flags >> 24) & 0x7
        if p_type == 0 and qcom_seg_type == 2 and p_filesz >= 28 and p_offset + p_filesz <= len(data):
            hash_seg_bounds = (p_offset, p_filesz)
            break

    if hash_seg_bounds is None:
        return info

    off, fsz = hash_seg_bounds
    seg = data[off : off + fsz]
    _res, ver = struct.unpack_from("<II", seg, 0)
    if ver not in (3, 5, 6, 7, 8):
        info["hash_segment"] = {"version": ver, "error": "unsupported MBN hash segment version"}
        return info

    if ver in (7, 8):
        hdr_sz = 56 if ver == 8 else 40
        if len(seg) < hdr_sz:
            info["hash_segment"] = {"version": ver, "error": "truncated v7/v8 header"}
            return info
        cm_sz, qti_sz, oem_sz, ht_sz, qsig, qcert, osig, ocert = struct.unpack_from("<8I", seg, 8)
    elif ver in (5, 6):
        hdr_sz = 40
        if len(seg) < hdr_sz:
            info["hash_segment"] = {"version": ver, "error": "truncated v5/v6 header"}
            return info
        ht_sz, qsig, qcert, osig, ocert, cm_sz, qti_sz, oem_sz = struct.unpack_from("<8I", seg, 8)
    else:  # v3
        hdr_sz = 28
        ht_sz, qsig, qcert, osig, ocert = struct.unpack_from("<5I", seg, 8)
        cm_sz = qti_sz = oem_sz = 0

    cur = hdr_sz
    sw_id = None
    sec_sw_id = None
    hash_algo = None
    if cm_sz >= 24 and cur + cm_sz <= len(seg):
        _cm_maj, _cm_min, sw_id, sec_sw_id, hash_algo, _mrc = struct.unpack_from("<6I", seg, cur)
    cur += cm_sz

    def _parse_meta(sz: int) -> dict | None:
        nonlocal cur
        if sz == 0 or cur + sz > len(seg):
            cur += sz
            return None
        meta = seg[cur : cur + sz]
        cur += sz
        if len(meta) < 12:
            return None
        maj, minv = struct.unpack_from("<II", meta, 0)
        if (maj, minv) in ((0, 0), (1, 0)):
            if len(meta) >= 120:
                m_sw_id = struct.unpack_from("<I", meta, 8)[0]
                oem_id, oem_pid = struct.unpack_from("<II", meta, 16)
                arb = struct.unpack_from("<I", meta, 116)[0]
                return {
                    "version": f"{maj}.{minv}",
                    "arb_version": arb,
                    "software_id": hex(m_sw_id),
                    "oem_id": hex(oem_id),
                    "oem_product_id": hex(oem_pid),
                }
            return {"version": f"{maj}.{minv}", "arb_version": None}
        if (maj, minv) in ((2, 0), (3, 0), (3, 1)):
            arb = struct.unpack_from("<I", meta, 8)[0]
            mrc = struct.unpack_from("<I", meta, 12)[0] if len(meta) >= 16 else 0
            oem_id = struct.unpack_from("<I", meta, 136)[0] if len(meta) >= 140 else None
            oem_pid = struct.unpack_from("<I", meta, 140)[0] if len(meta) >= 144 else None
            return {
                "version": f"{maj}.{minv}",
                "arb_version": arb,
                "mrc_index": mrc,
                "oem_id": hex(oem_id) if oem_id is not None else None,
                "oem_product_id": hex(oem_pid) if oem_pid is not None else None,
            }
        # Fallback matching arb_inspector Metadata::from_bytes
        arb = struct.unpack_from("<I", meta, 8)[0]
        return {
            "version": f"{maj}.{minv}",
            "arb_version": arb if arb <= 127 else None,
        }

    qti_meta = _parse_meta(qti_sz)
    oem_meta = _parse_meta(oem_sz)

    # Note: zero-filled metadata slots when unsigned are marked clearly
    signed_qti = qsig > 0
    signed_oem = osig > 0
    info["hash_segment"] = {
        "mbn_version": ver,
        "software_id": hex(sw_id) if sw_id is not None else (qti_meta or oem_meta or {}).get("software_id"),
        "secondary_software_id": hex(sec_sw_id) if sec_sw_id is not None else None,
        "hash_table_size": ht_sz,
        "hash_algo": hash_algo,
        "signed_qti": signed_qti,
        "signed_oem": signed_oem,
        "qti_metadata": qti_meta if (signed_qti or (qti_meta and qti_meta.get("version") != "0.0")) else None,
        "oem_metadata": oem_meta if (signed_oem or (oem_meta and oem_meta.get("version") != "0.0")) else None,
        "qti_arb": (qti_meta or {}).get("arb_version") if signed_qti else None,
        "oem_arb": (oem_meta or {}).get("arb_version") if signed_oem else None,
    }
    return info


# ---------------------------------------------------------------------------
# Layer 3: Qualcomm abl.elf static PE, AVB pubkey, and rollback-branch analyzer
# (ported faithfully from miner7222/LTBox abl/{pe,key,rollback,efisp}.rs)
# ---------------------------------------------------------------------------

def _sign_extend(val: int, bits: int) -> int:
    sign_bit = 1 << (bits - 1)
    return (val & (sign_bit - 1)) - (val & sign_bit)


class _PeImage:
    def __init__(self, data: bytes, sections: list[dict]):
        self.data = data
        self.sections = sections

    def raw_to_rva(self, raw_off: int) -> int | None:
        for sec in self.sections:
            start = sec["raw_offset"]
            end = start + sec["raw_size"]
            if start <= raw_off < end:
                return sec["virtual_address"] + (raw_off - start)
        return None

    def text_ranges(self) -> list[tuple[int, int, int]]:
        named = [s for s in self.sections if s["name"] == ".text"]
        executable = [s for s in self.sections if s["executable"]]
        selected = named or executable or self.sections
        out = []
        for s in selected:
            if s["raw_size"] == 0 or s["raw_offset"] >= len(self.data):
                continue
            end = min(s["raw_offset"] + s["raw_size"], len(self.data))
            out.append((s["raw_offset"], end, s["virtual_address"]))
        return out


def _find_pe_candidates(data: bytes) -> list[tuple[int, int, list[dict]]]:
    candidates: list[tuple[int, int, list[dict]]] = []
    cursor = 0
    n = len(data)
    while cursor < n and len(candidates) < MAX_PE_CANDIDATES:
        mz = data.find(b"MZ", cursor)
        if mz < 0:
            break
        cursor = mz + 2
        if mz + 0x40 > n:
            continue
        e_lfanew = struct.unpack_from("<I", data, mz + 0x3C)[0]
        pe_hdr = mz + e_lfanew
        if pe_hdr < mz or pe_hdr + 24 > n or data[pe_hdr : pe_hdr + 4] != b"PE\x00\x00":
            continue
        num_sec = struct.unpack_from("<H", data, pe_hdr + 6)[0]
        opt_sz = struct.unpack_from("<H", data, pe_hdr + 20)[0]
        if not (1 <= num_sec <= 96) or opt_sz < 0x60:
            continue
        opt_off = pe_hdr + 24
        if opt_off + opt_sz > n:
            continue
        opt_magic = struct.unpack_from("<H", data, opt_off)[0]
        if opt_magic not in (0x10B, 0x20B):
            continue
        sec_table = opt_off + opt_sz
        table_end = sec_table + num_sec * 40
        if table_end > n:
            continue
        size_of_headers = struct.unpack_from("<I", data, opt_off + 60)[0]
        real_size = max(size_of_headers, table_end - mz)
        sections = []
        valid = True
        for i in range(num_sec):
            so = sec_table + i * 40
            name = data[so : so + 8].split(b"\x00", 1)[0].decode("ascii", "replace")
            va = struct.unpack_from("<I", data, so + 12)[0]
            raw_sz = struct.unpack_from("<I", data, so + 16)[0]
            raw_off = struct.unpack_from("<I", data, so + 20)[0]
            chars = struct.unpack_from("<I", data, so + 36)[0]
            if raw_sz != 0 and raw_off + raw_sz > n - mz:
                valid = False
                break
            real_size = max(real_size, raw_off + raw_sz)
            sections.append(
                {
                    "name": name,
                    "virtual_address": va,
                    "raw_offset": raw_off,
                    "raw_size": raw_sz,
                    "executable": (chars & 0x2000_0000) != 0,
                }
            )
        if not valid or real_size == 0 or mz + real_size > n:
            continue
        candidates.append((mz, mz + real_size, sections))
    return candidates


def _decompress_lzma_stream(stream: bytes) -> bytes | None:
    """Decompress a raw LZMA-alone stream (handling unknown/headerless sizes)."""
    # Try as-is first when size field looks plausible
    if len(stream) >= 13:
        size_val = struct.unpack_from("<Q", stream, 5)[0]
        if size_val == 0xFFFFFFFFFFFFFFFF or size_val <= MAX_DECOMPRESSED_BYTES:
            try:
                dec = lzma.LZMADecompressor(format=lzma.FORMAT_ALONE)
                out = dec.decompress(stream, max_length=MAX_DECOMPRESSED_BYTES)
                if 64 <= len(out) <= MAX_DECOMPRESSED_BYTES:
                    return out
            except lzma.LZMAError:
                pass
    # Fallback: 5-byte props + 8-byte unknown size header + payload
    if len(stream) >= 6 and stream[0] == 0x5D:
        patched = stream[:5] + (b"\xff" * 8) + stream[5:]
        try:
            dec = lzma.LZMADecompressor(format=lzma.FORMAT_ALONE)
            out = dec.decompress(patched, max_length=MAX_DECOMPRESSED_BYTES)
            if 64 <= len(out) <= MAX_DECOMPRESSED_BYTES:
                return out
        except lzma.LZMAError:
            pass
    return None


def _load_linuxloader_pe(raw: bytes) -> _PeImage | None:
    """Locate the largest LinuxLoader PE either directly or inside LZMA-compressed FV layers."""
    # 1. Raw PE directly?
    direct = _find_pe_candidates(raw)
    if direct:
        s, e, secs = max(direct, key=lambda c: c[1] - c[0])
        # Only short-circuit if it looks like a real PE (not tiny stub) and raw starts with MZ
        if raw[:2] == b"MZ":
            return _PeImage(raw[s:e], secs)

    # 2. Scan candidate LZMA stream starts (typical Qualcomm ABL uses 0x5d 0x00 0x00 ...)
    starts: list[int] = []
    if len(raw) > 0x1078 and raw[0x1078] == 0x5D:
        starts.append(0x1078)
    pos = 0
    while len(starts) < MAX_LZMA_CANDIDATES:
        idx = raw.find(b"\x5d\x00\x00", pos)
        if idx < 0:
            break
        if idx not in starts:
            starts.append(idx)
        pos = idx + 1

    best_buf: bytes | None = None
    best_cand: tuple[int, int, list[dict]] | None = None
    if direct:
        best_buf = raw
        best_cand = max(direct, key=lambda c: c[1] - c[0])

    for st in starts:
        dec = _decompress_lzma_stream(raw[st:])
        if not dec:
            continue
        cands = _find_pe_candidates(dec)
        if not cands:
            continue
        cand = max(cands, key=lambda c: c[1] - c[0])
        if best_cand is None or (cand[1] - cand[0]) >= (best_cand[1] - best_cand[0]):
            best_buf = dec
            best_cand = cand

    if best_buf is None or best_cand is None:
        return None
    s, e, secs = best_cand
    return _PeImage(best_buf[s:e], secs)


def _decode_avb_key_blob(data: bytes, offset: int, bits: int) -> bytes | None:
    mod_sz = bits // 8
    total = 8 + mod_sz * 2
    if offset + total > len(data):
        return None
    blob = data[offset : offset + total]
    if struct.unpack_from(">I", blob, 0)[0] != bits:
        return None
    n0inv = struct.unpack_from(">I", blob, 4)[0]
    mod_bytes = blob[8 : 8 + mod_sz]
    rr_bytes = blob[8 + mod_sz : total]
    n = int.from_bytes(mod_bytes, "big")
    if (n & 1) == 0 or not (bits // 2 < n.bit_length() <= bits):
        return None
    low_word = n & 0xFFFFFFFF
    expected_n0inv = (-pow(low_word, -1, 1 << 32)) & 0xFFFFFFFF
    if n0inv != expected_n0inv:
        return None
    expected_rr = pow(1 << bits, 2, n).to_bytes(mod_sz, "big")
    if rr_bytes != expected_rr:
        return None
    return blob


def _find_all_bytes(data: bytes, needle: bytes) -> list[int]:
    hits = []
    pos = 0
    while True:
        idx = data.find(needle, pos)
        if idx < 0:
            break
        hits.append(idx)
        pos = idx + 1
    return hits


def _scan_arm64_xrefs(pe: _PeImage, target_ranges: list[tuple[int, int]], add_lookahead: int = 9) -> dict[int, list[int]]:
    """Single-pass ARM64 ADR / ADRP+ADD xref scanner over .text sections.

    Returns mapping: range_index -> sorted list of referencing instruction RVAs.
    """
    results: dict[int, list[int]] = {i: [] for i in range(len(target_ranges))}
    if not target_ranges:
        return results

    min_target = min(lo for lo, _ in target_ranges)
    max_target = max(hi for _, hi in target_ranges)

    for raw_start, raw_end, sec_rva in pe.text_ranges():
        first = raw_start + ((4 - (raw_start & 3)) & 3)
        end = raw_end - ((raw_end - first) % 4)
        if end <= first:
            continue
        words = struct.unpack_from(f"<{(end - first) // 4}I", pe.data, first)
        n_words = len(words)
        base_rva = sec_rva + (first - raw_start)

        for idx, word in enumerate(words):
            op = word & 0x9F00_0000
            if op == 0x1000_0000:  # ADR
                pc = base_rva + idx * 4
                imm = _sign_extend((((word >> 5) & 0x7FFFF) << 2) | ((word >> 29) & 3), 21)
                target = pc + imm
                if min_target <= target < max_target:
                    for ri, (lo, hi) in enumerate(target_ranges):
                        if lo <= target < hi:
                            results[ri].append(pc)
            elif op == 0x9000_0000:  # ADRP
                pc = base_rva + idx * 4
                imm = _sign_extend((((word >> 5) & 0x7FFFF) << 2) | ((word >> 29) & 3), 21)
                page = (pc & ~0xFFF) + (imm << 12)
                if page + 0x1000000 < min_target or page > max_target:
                    continue
                rd = word & 0x1F
                lim = min(idx + 1 + add_lookahead, n_words)
                for j in range(idx + 1, lim):
                    add = words[j]
                    if (add & 0x7F00_0000) == 0x1100_0000 and (add & 0x8000_0000) != 0 and ((add >> 5) & 0x1F) == rd:
                        add_imm = (add >> 10) & 0xFFF
                        if (add >> 22) & 1:
                            add_imm <<= 12
                        target = page + add_imm
                        if min_target <= target < max_target:
                            instr_rva = base_rva + j * 4
                            for ri, (lo, hi) in enumerate(target_ranges):
                                if lo <= target < hi:
                                    results[ri].append(instr_rva)
                        break

    for ri in results:
        results[ri] = sorted(set(results[ri]))
    return results


def _has_cmp_bcs_before(pe: _PeImage, xref_rva: int) -> bool:
    """Check for 64-bit CMP + B.CS within 0x60 bytes before xref_rva (LTBox abl/rollback.rs)."""
    for raw_start, raw_end, sec_rva in pe.text_ranges():
        raw = (xref_rva - sec_rva) + raw_start
        if raw_start <= raw < raw_end:
            win_start = max(raw_start, raw - 0x60)
            ins = win_start + ((4 - (win_start & 3)) & 3)
            while ins + 8 <= raw:
                w1, w2 = struct.unpack_from("<II", pe.data, ins)
                is_cmp_64 = (w1 & 0xFFE0_FC1F) == 0xEB00_001F
                is_bcs = (w2 & 0xFF00_0010) == 0x5400_0000 and (w2 & 0xF) == 2
                if is_cmp_64 and is_bcs:
                    return True
                ins += 4
            return False
    return False


def inspect_abl_image(path: Path) -> dict:
    """Inspect a Qualcomm abl.elf for embedded AVB root key, ARB branch, and MBN metadata."""
    raw = path.read_bytes()
    mbn_info = inspect_mbn_elf(path)
    result: dict = {
        "file": path.name,
        "size": len(raw),
        "sha256": hashlib.sha256(raw).hexdigest(),
        "mbn": mbn_info.get("hash_segment"),
        "linuxloader_found": False,
        "avb_key_sha1": None,
        "avb_key_class": "UNKNOWN",
        "avb_keys": [],
        "rollback_protection": "UNDETERMINED",
        "rollback_evidence": {},
    }

    pe = _load_linuxloader_pe(raw)
    if pe is None:
        result["error"] = "LinuxLoader PE not found inside abl image"
        return result

    result["linuxloader_found"] = True
    result["linuxloader_size"] = len(pe.data)

    # 1. Discover embedded AVB RSA public key blobs
    found_keys: list[dict] = []
    seen_sha1: set[str] = set()
    for bits in (2048, 4096, 8192):
        marker = struct.pack(">I", bits)
        for off in _find_all_bytes(pe.data, marker):
            blob = _decode_avb_key_blob(pe.data, off, bits)
            if blob is None:
                continue
            rva = pe.raw_to_rva(off)
            if rva is None:
                continue
            ksha1 = hashlib.sha1(blob).hexdigest()
            if ksha1 in seen_sha1:
                continue
            seen_sha1.add(ksha1)
            found_keys.append(
                {
                    "sha1": ksha1,
                    "bits": bits,
                    "key_class": classify_key(ksha1),
                    "raw_offset": off,
                    "rva": rva,
                    "size": len(blob),
                }
            )

    # 2. Collect marker string RVAs for rollback-protection analysis
    markers = {
        "compare": ABL_COMPARE_MESSAGE,
        "read_loc": ABL_READ_LOCATION,
        "write_loc": ABL_WRITE_LOCATION,
        "read_noinit": ABL_READ_NOT_INIT,
        "write_noinit": ABL_WRITE_NOT_INIT,
        "not_updating": ABL_NOT_UPDATING_SKIP,
        "vbrw": ABL_VBRW_DEVICE_STATE,
        "updating": ABL_UPDATING_INDEX,
        "vb2_flag": ABL_VB2_UPDATE_FLAG,
        "vb2_done": ABL_VB2_UPDATE_DONE,
    }

    target_ranges: list[tuple[int, int]] = []
    key_range_indices: list[int] = []
    for k in found_keys:
        key_range_indices.append(len(target_ranges))
        target_ranges.append((k["rva"], k["rva"] + k["size"]))

    marker_range_map: dict[str, list[int]] = {}
    for mname, mbytes in markers.items():
        idxs = []
        for off in _find_all_bytes(pe.data, mbytes):
            rva = pe.raw_to_rva(off)
            if rva is not None:
                idxs.append(len(target_ranges))
                target_ranges.append((rva, rva + 1))
        marker_range_map[mname] = idxs

    xrefs = _scan_arm64_xrefs(pe, target_ranges, add_lookahead=9)

    for k, ri in zip(found_keys, key_range_indices):
        k["references"] = len(xrefs.get(ri, []))

    if found_keys:
        # Select highest-reference key, tie-breaking by earliest raw offset (LTBox key::select_key)
        selected = min(found_keys, key=lambda x: (-x["references"], x["raw_offset"]))
        result["avb_key_sha1"] = selected["sha1"]
        result["avb_key_class"] = selected["key_class"]
        result["avb_keys"] = [
            {
                "sha1": k["sha1"],
                "bits": k["bits"],
                "key_class": k["key_class"],
                "references": k["references"],
            }
            for k in sorted(found_keys, key=lambda x: x["raw_offset"])
        ]

    def _marker_xrefs(mname: str) -> list[int]:
        out: list[int] = []
        for ri in marker_range_map.get(mname, []):
            out.extend(xrefs.get(ri, []))
        return sorted(set(out))

    compare_marker = ABL_COMPARE_MESSAGE in pe.data
    compare_xrefs = _marker_xrefs("compare")
    compare_branch = compare_marker and any(_has_cmp_bcs_before(pe, xr) for xr in compare_xrefs)
    callbacks = all(
        bool(_marker_xrefs(m)) for m in ("read_loc", "write_loc", "read_noinit", "write_noinit")
    )
    write_path = all(
        bool(_marker_xrefs(m)) for m in ("write_loc", "write_noinit", "vbrw", "not_updating")
    )
    update_path = bool(_marker_xrefs("updating")) or (
        bool(_marker_xrefs("vb2_flag")) and bool(_marker_xrefs("vb2_done"))
    )

    if compare_branch and callbacks and write_path and update_path:
        verdict = "YES"
    elif (not compare_marker) and callbacks and write_path and update_path:
        verdict = "NO"
    else:
        verdict = "UNDETERMINED"

    result["rollback_protection"] = verdict
    result["rollback_evidence"] = {
        "compare_marker": compare_marker,
        "compare_branch": compare_branch,
        "callbacks": callbacks,
        "write_path": write_path,
        "update_path": update_path,
    }
    return result


# ---------------------------------------------------------------------------
# Layer 4: Rawprogram/Patch XML & LUN4 GPT A/B slot attribute inspector
# ---------------------------------------------------------------------------

def inspect_qdl_xmls(rom_dir: Path) -> dict:
    raw_xmls = sorted(set(rom_dir.glob("rawprogram*.xml")) | set(rom_dir.glob("*/rawprogram*.xml")))
    patch_xmls = sorted(set(rom_dir.glob("patch*.xml")) | set(rom_dir.glob("*/patch*.xml")))
    enc_x = sorted(set(rom_dir.glob("*.x")) | set(rom_dir.glob("*/*.x")))
    found_labels: dict[str, list[dict]] = {}
    for xp in raw_xmls:
        try:
            root = ET.parse(xp).getroot()
        except Exception:
            continue
        for elem in root.iter("program"):
            label = elem.attrib.get("label", "")
            fname = elem.attrib.get("filename", "")
            lun = elem.attrib.get("physical_partition_number", "")
            if label:
                found_labels.setdefault(label, []).append(
                    {"xml": xp.name, "lun": lun, "has_filename": bool(fname), "filename": fname}
                )
    coverage = {}
    for part in CRITICAL_XML_PARTITIONS:
        entries = found_labels.get(part, [])
        coverage[part] = {
            "in_xml": bool(entries),
            "flashes_file": any(e["has_filename"] for e in entries),
            "luns": sorted({e["lun"] for e in entries}),
        }
    return {
        "rawprogram_xmls": [p.name for p in raw_xmls],
        "patch_xmls": [p.name for p in patch_xmls],
        "encrypted_x_files": [p.name for p in enc_x],
        "critical_partition_coverage": coverage,
    }


def inspect_lun4_gpt_slots(gpt_path: Path, sector_size: int = 4096) -> dict:
    """Inspect boot_a / boot_b A/B slot attributes from a LUN4 gpt_main4.bin dump."""
    data = gpt_path.read_bytes()
    if len(data) < sector_size * 2 or data[sector_size : sector_size + 8] != b"EFI PART":
        return {"file": gpt_path.name, "error": "invalid GPT header at LBA 1"}
    num_entries, entry_sz = struct.unpack_from("<II", data, sector_size + 80)
    entries_lba = struct.unpack_from("<Q", data, sector_size + 72)[0]
    base = entries_lba * sector_size
    slots: dict[str, dict] = {}
    for i in range(num_entries):
        off = base + i * entry_sz
        if off + 128 > len(data):
            break
        type_guid = data[off : off + 16]
        if type_guid == b"\x00" * 16:
            continue
        name = data[off + 56 : off + 128].decode("utf-16-le", "replace").rstrip("\x00")
        if name in ("boot_a", "boot_b", "abl_a", "abl_b", "vbmeta_a", "vbmeta_b", "xbl_a", "xbl_b"):
            attrs = struct.unpack_from("<Q", data, off + 48)[0]
            b6 = (attrs >> 48) & 0xFF
            slots[name] = {
                "attr_hex": f"0x{attrs:016x}",
                "byte6_hex": f"0x{b6:02x}",
                "active": bool(b6 & 0x04),
                "retry_count": (b6 >> 3) & 0x07,
                "successful": bool(b6 & 0x40),
                "unbootable": bool(b6 & 0x80),
            }
    return {"file": gpt_path.name, "slots": slots}


# ---------------------------------------------------------------------------
# Directory scanner & side-by-side comparison
# ---------------------------------------------------------------------------

def _find_candidate(root: Path, names: tuple[str, ...]) -> Path | None:
    lower_map: dict[str, Path] = {}
    # Shallow search up to depth 2 to handle archive layouts with nested images/ folders
    for p in root.iterdir():
        if p.is_file():
            lower_map.setdefault(p.name.lower(), p)
        elif p.is_dir():
            for sub in p.iterdir():
                if sub.is_file():
                    lower_map.setdefault(sub.name.lower(), sub)
    for cand in names:
        hit = lower_map.get(cand.lower())
        if hit is not None:
            return hit
    return None


def inspect_rom_dir(rom_dir: Path, label: str | None = None, gpt4: Path | None = None) -> dict:
    report: dict = {
        "label": label or rom_dir.name,
        "avb": {},
        "abl": None,
        "lowlevel_mbn": {},
        "qdl_xml": inspect_qdl_xmls(rom_dir),
    }

    for part, names in AVB_CANDIDATE_NAMES:
        hit = _find_candidate(rom_dir, names)
        if hit is not None:
            report["avb"][part] = inspect_avb_image(hit)

    abl_hit = _find_candidate(rom_dir, ("abl.elf", "abl_a.img", "abl_a.elf"))
    if abl_hit is not None:
        report["abl"] = inspect_abl_image(abl_hit)

    for name, cands in LOWLEVEL_FIRMWARE_CANDIDATES:
        hit = _find_candidate(rom_dir, cands)
        if hit is not None:
            mbn = inspect_mbn_elf(hit)
            if mbn.get("is_elf") and mbn.get("hash_segment"):
                report["lowlevel_mbn"][name] = mbn

    # Cross-check vbmeta chain & hash consistency inside this ROM directory
    vb = report["avb"].get("vbmeta")
    consistency: list[str] = []
    if vb and not vb.get("error"):
        for ch in vb.get("chains", []):
            pname = ch["partition"]
            target = report["avb"].get(pname)
            if target and not target.get("error"):
                if target.get("pubkey_sha1") != ch.get("pubkey_sha1"):
                    consistency.append(
                        f"CHAIN_KEY_MISMATCH({pname}): vbmeta expects {ch['pubkey_sha1']} != image {target.get('pubkey_sha1')}"
                    )
        if report["abl"] and report["abl"].get("avb_key_sha1"):
            if report["abl"]["avb_key_sha1"] != vb.get("pubkey_sha1"):
                consistency.append(
                    f"ABL_ROOT_KEY_MISMATCH: abl embeds {report['abl']['avb_key_sha1']} != vbmeta {vb.get('pubkey_sha1')}"
                )
    report["consistency_issues"] = consistency

    if gpt4 is not None:
        report["lun4_gpt_slots"] = inspect_lun4_gpt_slots(gpt4)

    return report


def compare_roms(old_rep: dict, new_rep: dict) -> dict:
    avb_diff: list[dict] = []
    for part in ("vbmeta", "recovery", "vbmeta_system", "boot"):
        o = old_rep["avb"].get(part) or {}
        n = new_rep["avb"].get(part) or {}
        o_rb = o.get("rollback_index")
        n_rb = n.get("rollback_index")
        rb_regression = (o_rb is not None and n_rb is not None and o_rb < n_rb)
        avb_diff.append(
            {
                "partition": part,
                "old_rb": o_rb,
                "old_rb_fmt": format_rollback_index(o_rb),
                "new_rb": n_rb,
                "new_rb_fmt": format_rollback_index(n_rb),
                "old_below_new": rb_regression,
                "old_key": o.get("key_class"),
                "new_key": n.get("key_class"),
            }
        )

    mbn_diff: list[dict] = []
    all_fw = sorted(set(old_rep["lowlevel_mbn"].keys()) | set(new_rep["lowlevel_mbn"].keys()))
    for name in all_fw:
        o_hs = (old_rep["lowlevel_mbn"].get(name) or {}).get("hash_segment") or {}
        n_hs = (new_rep["lowlevel_mbn"].get(name) or {}).get("hash_segment") or {}
        o_qti, n_qti = o_hs.get("qti_arb"), n_hs.get("qti_arb")
        o_oem, n_oem = o_hs.get("oem_arb"), n_hs.get("oem_arb")
        arb_bump = (
            (o_qti is not None and n_qti is not None and o_qti < n_qti)
            or (o_oem is not None and n_oem is not None and o_oem < n_oem)
        )
        mbn_diff.append(
            {
                "firmware": name,
                "sw_id": n_hs.get("software_id") or o_hs.get("software_id"),
                "old_mbn_ver": o_hs.get("mbn_version"),
                "new_mbn_ver": n_hs.get("mbn_version"),
                "old_qti_arb": o_qti,
                "new_qti_arb": n_qti,
                "old_oem_arb": o_oem,
                "new_oem_arb": n_oem,
                "arb_regression": arb_bump,
            }
        )

    # Synthesize diagnostic findings
    findings: list[str] = []
    old_abl = old_rep.get("abl") or {}
    new_abl = new_rep.get("abl") or {}
    if old_abl.get("rollback_protection") == "NO":
        findings.append(
            "OLD ABL (`rollback_protection=NO`): static PE analysis confirms the older ABL has NO AVB "
            "rollback-index rejection branch (matches LTBox TB322FC findings). AVB rollback index alone "
            "should NOT make the old ABL reject slot A."
        )
    elif old_abl.get("rollback_protection") == "YES":
        findings.append(
            "OLD ABL (`rollback_protection=YES`): the older ABL DOES enforce AVB rollback-index rejection; "
            "any AVB partition with old_rb < stored RPMB floor will be rejected in locked state."
        )

    avb_regs = [d["partition"] for d in avb_diff if d["old_below_new"]]
    if avb_regs:
        findings.append(
            f"AVB rollback index delta: old < new on {', '.join(avb_regs)}."
        )

    mbn_regs = [d["firmware"] for d in mbn_diff if d["arb_regression"]]
    if mbn_regs:
        findings.append(
            f"Qualcomm MBN hardware ARB bump detected (old < new) on: {', '.join(mbn_regs)}! "
            "Downgrading these low-level ELF/MBN images can be blocked by PBL/XBL/TZ QFPROM fuses."
        )
    elif all_fw:
        findings.append(
            "Qualcomm MBN hardware ARB: no old < new OEM/QTI anti_rollback_version bump detected "
            f"across {len(all_fw)} parsed ELF/MBN firmware images."
        )

    if old_abl.get("avb_key_class") != new_abl.get("avb_key_class"):
        findings.append(
            f"ABL root key changed ({old_abl.get('avb_key_class')} -> {new_abl.get('avb_key_class')}): "
            "if `abl_a` is not updated together with `vbmeta_a`, locked-BL boot will fail with key mismatch."
        )

    return {
        "old_label": old_rep["label"],
        "new_label": new_rep["label"],
        "avb_diff": avb_diff,
        "old_abl": old_abl,
        "new_abl": new_abl,
        "mbn_diff": mbn_diff,
        "old_xml": old_rep["qdl_xml"],
        "new_xml": new_rep["qdl_xml"],
        "findings": findings,
    }


def render_single_markdown(rep: dict) -> str:
    lines = [f"### AVB / ABL / MBN Read-Only Diagnostic: `{rep['label']}`", ""]
    lines.append("#### 1. AVB Partitions")
    lines.append("| Partition | File | Alg | Key Class | Rollback Index | Flags | Hash OK |")
    lines.append("| --- | --- | --- | --- | --- | --- | --- |")
    for part, info in rep["avb"].items():
        if info.get("error"):
            lines.append(f"| `{part}` | `{info.get('file')}` | ERROR | {info['error']} | - | - | - |")
        else:
            lines.append(
                f"| `{part}` | `{info.get('file')}` | `{info.get('algorithm')}` | "
                f"`{info.get('key_class')}` (`{(info.get('pubkey_sha1') or '')[:8]}`) | "
                f"`{info.get('rollback_index_fmt')}` | `{info.get('flags')}` | `{info.get('payload_hash_valid')}` |"
            )

    vb = rep["avb"].get("vbmeta") or {}
    if vb.get("chains"):
        lines.append("")
        lines.append("`vbmeta` chain descriptors:")
        for ch in vb["chains"]:
            lines.append(
                f"- `{ch['partition']}` @ `loc {ch['rollback_index_location']}` -> "
                f"`{ch['key_class']}` (`{(ch['pubkey_sha1'] or '')[:12]}`)"
            )

    abl = rep.get("abl")
    if abl:
        lines.append("")
        lines.append("#### 2. `abl.elf` Static PE Analysis")
        lines.append(
            f"- SHA-256: `{abl['sha256'][:16]}...` ({abl['size']} B) | "
            f"Embedded AVB Key: `{abl['avb_key_class']}` (`{(abl.get('avb_key_sha1') or 'none')[:12]}`) | "
            f"AVB Rollback Protection: **`{abl['rollback_protection']}`**"
        )
        ev = abl.get("rollback_evidence") or {}
        if ev:
            lines.append(
                f"- Evidence: `compare_marker={ev.get('compare_marker')}`, "
                f"`compare_branch={ev.get('compare_branch')}`, `callbacks={ev.get('callbacks')}`, "
                f"`write_path={ev.get('write_path')}`, `update_path={ev.get('update_path')}`"
            )

    if rep["lowlevel_mbn"]:
        lines.append("")
        lines.append("#### 3. Qualcomm ELF/MBN Anti-Rollback Versions")
        lines.append("| Firmware | File | MBN | SW_ID | QTI ARB | OEM ARB | Signed |")
        lines.append("| --- | --- | --- | --- | --- | --- | --- |")
        for name, m in sorted(rep["lowlevel_mbn"].items()):
            hs = m["hash_segment"]
            signed = "+".join(
                s for s, ok in (("QTI", hs["signed_qti"]), ("OEM", hs["signed_oem"])) if ok
            ) or "none"
            lines.append(
                f"| `{name}` | `{m['file']}` | v{hs['mbn_version']} | `{hs['software_id']}` | "
                f"`{hs['qti_arb']}` | `{hs['oem_arb']}` | `{signed}` |"
            )

    if rep.get("lun4_gpt_slots"):
        lines.append("")
        lines.append("#### 4. LUN4 GPT Slot Attributes")
        for sname, sinfo in rep["lun4_gpt_slots"].get("slots", {}).items():
            lines.append(
                f"- `{sname}`: `byte6={sinfo['byte6_hex']}` active={sinfo['active']} "
                f"retry={sinfo['retry_count']} successful={sinfo['successful']} unbootable={sinfo['unbootable']}"
            )

    if rep.get("consistency_issues"):
        lines.append("")
        lines.append("#### Consistency Warnings")
        for w in rep["consistency_issues"]:
            lines.append(f"- {w}")

    return "\n".join(lines)


def render_compare_markdown(cmp_rep: dict) -> str:
    ol = cmp_rep["old_label"]
    nl = cmp_rep["new_label"]
    lines = [f"### Cross-Version Downgrade Diagnostic: `{nl}` -> `{ol}`", ""]

    lines.append("#### 1. AVB Rollback Indices & Signing Keys")
    lines.append(f"| Partition | `{ol}` RB | `{nl}` RB | Old < New? | `{ol}` Key | `{nl}` Key |")
    lines.append("| --- | --- | --- | --- | --- | --- |")
    for row in cmp_rep["avb_diff"]:
        flag = "**YES**" if row["old_below_new"] else "no"
        lines.append(
            f"| `{row['partition']}` | `{row['old_rb_fmt']}` | `{row['new_rb_fmt']}` | "
            f"{flag} | `{row['old_key']}` | `{row['new_key']}` |"
        )

    lines.append("")
    lines.append("#### 2. `abl.elf` Static PE Rollback Protection & Root Key")
    lines.append("| ROM | SHA-256[:16] | Embedded AVB Key | AVB Rollback Protection | MBN OEM ARB | MBN QTI ARB |")
    lines.append("| --- | --- | --- | --- | --- | --- |")
    for lbl, abl in ((ol, cmp_rep["old_abl"]), (nl, cmp_rep["new_abl"])):
        if not abl:
            lines.append(f"| `{lbl}` | *(missing)* | - | - | - | - |")
        else:
            mbn = abl.get("mbn") or {}
            lines.append(
                f"| `{lbl}` | `{abl['sha256'][:16]}` | `{abl['avb_key_class']}` (`{(abl.get('avb_key_sha1') or '')[:8]}`) | "
                f"**`{abl['rollback_protection']}`** | `{mbn.get('oem_arb')}` | `{mbn.get('qti_arb')}` |"
            )

    if cmp_rep["mbn_diff"]:
        lines.append("")
        lines.append("#### 3. Qualcomm Low-Level ELF/MBN Hardware ARB Versions")
        lines.append(f"| Firmware | SW_ID | `{ol}` QTI/OEM ARB | `{nl}` QTI/OEM ARB | Old < New? |")
        lines.append("| --- | --- | --- | --- | --- |")
        for row in cmp_rep["mbn_diff"]:
            flag = "**YES (BLOCK RISK)**" if row["arb_regression"] else "no"
            lines.append(
                f"| `{row['firmware']}` | `{row['sw_id']}` | "
                f"`{row['old_qti_arb']}/{row['old_oem_arb']}` | "
                f"`{row['new_qti_arb']}/{row['new_oem_arb']}` | {flag} |"
            )

    ox = cmp_rep["old_xml"]
    if ox["rawprogram_xmls"]:
        cov = ox["critical_partition_coverage"]
        missing_flash = [p for p, c in cov.items() if not c["flashes_file"]]
        lines.append("")
        lines.append("#### 4. Target ROM `rawprogram*.xml` / `patch*.xml` Check")
        lines.append(
            f"- `{ol}` XMLs: {len(ox['rawprogram_xmls'])} rawprogram, {len(ox['patch_xmls'])} patch"
        )
        lines.append(
            f"- Critical partitions NOT populated with filename in `{ol}` rawprogram XMLs: "
            + (", ".join(f"`{p}`" for p in missing_flash) if missing_flash else "*(none)*")
        )

    lines.append("")
    lines.append("#### 5. Automated Diagnostic Summary")
    for f in cmp_rep["findings"]:
        lines.append(f"- {f}")

    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Read-only AVB / ABL / Qualcomm MBN anti-rollback diagnostic for TB322FC."
    )
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_avb = sub.add_parser("inspect-avb", help="Inspect a single AVB image (vbmeta/boot/vbmeta_system/etc.)")
    p_avb.add_argument("image", type=Path)

    p_abl = sub.add_parser("inspect-abl", help="Inspect a single Qualcomm abl.elf for AVB key & rollback branch")
    p_abl.add_argument("image", type=Path)

    p_mbn = sub.add_parser("inspect-mbn", help="Inspect a single Qualcomm ELF/MBN Hash Segment for ARB version")
    p_mbn.add_argument("image", type=Path)

    p_gpt = sub.add_parser("inspect-gpt4", help="Inspect LUN4 gpt_main4.bin A/B slot attributes")
    p_gpt.add_argument("gpt", type=Path)

    p_dir = sub.add_parser("inspect-dir", help="Inspect an extracted ROM directory or partition dump folder")
    p_dir.add_argument("rom_dir", type=Path)
    p_dir.add_argument("--label", default=None)
    p_dir.add_argument("--gpt4", type=Path, default=None)
    p_dir.add_argument("--markdown", action="store_true")

    p_cmp = sub.add_parser("compare", help="Compare two ROM directories (e.g. --old 073 --new 259)")
    p_cmp.add_argument("--old", type=Path, required=True, help="Older target ROM directory (e.g. .073)")
    p_cmp.add_argument("--new", type=Path, required=True, help="Newer source ROM directory (e.g. .259)")
    p_cmp.add_argument("--old-label", default="old")
    p_cmp.add_argument("--new-label", default="new")
    p_cmp.add_argument("--markdown", action="store_true")

    args = parser.parse_args(argv)

    if args.cmd == "inspect-avb":
        print(json.dumps(inspect_avb_image(args.image), indent=2))
    elif args.cmd == "inspect-abl":
        print(json.dumps(inspect_abl_image(args.image), indent=2))
    elif args.cmd == "inspect-mbn":
        print(json.dumps(inspect_mbn_elf(args.image), indent=2))
    elif args.cmd == "inspect-gpt4":
        print(json.dumps(inspect_lun4_gpt_slots(args.gpt), indent=2))
    elif args.cmd == "inspect-dir":
        rep = inspect_rom_dir(args.rom_dir, label=args.label, gpt4=args.gpt4)
        print(render_single_markdown(rep) if args.markdown else json.dumps(rep, indent=2))
    elif args.cmd == "compare":
        old_rep = inspect_rom_dir(args.old, label=args.old_label)
        new_rep = inspect_rom_dir(args.new, label=args.new_label)
        cmp_rep = compare_roms(old_rep, new_rep)
        print(render_compare_markdown(cmp_rep) if args.markdown else json.dumps(cmp_rep, indent=2))

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
