# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Shared Mainline Linux (`elden-linux`) prebuilt downloader, firmware injector & ext4 sparse packager.

Used by BOTH:
  - Plan A PC-side one-click wizard (`elden.py` / `scripts/elden_multiboot.py`):
      Downloads zero-proprietary-firmware `elden-linux-rootfs-fwfree.tar.zst`, injects the user's
      locally extracted TB322FC firmware into `/lib/firmware`, and builds a 4K-aligned Android
      sparse ext4 image (`linux_rootfs.sparse`) ready for single-session `qdl` flashing.
  - Plan B On-device touch installer (`scripts/installer/elden_on_device_engine.py`):
      Formats `/dev/disk/by-partlabel/linux_rootfs` as ext4 (`-L linux_rootfs`), streams
      `elden-linux-rootfs-fwfree.tar.zst` directly onto UFS, injects the tablet's own read-only
      extracted firmware (`vendor_a`, `modem_a`, `bluetooth_a`), and verifies `/boot/elden/*` +
      `boot-switch` health guard before reboot.

Zero-Proprietary-Firmware Compliance:
  - Never embeds Qualcomm/Lenovo/Novatek/Awinic-speaker firmware in this repo or Release archives.
  - Hard-rejects banned OnePlus (`erhai`) firmware hashes.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import tomllib
import urllib.request

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_CONFIG = REPO_ROOT / "config/elden_config.toml"

LINUX_ARCHIVE_NAME = "elden-linux-rootfs-fwfree.tar.zst"
LINUX_MANIFEST_NAME = "linux-prebuilt-manifest.json"
LINUX_SUMS_NAME = "LINUX-PREBUILT-SHA256SUMS"

# Public SHA-256-pinned upstream URLs for optional fallback when a user's PC backup only extracted
# vendor_a/modem_a (zero proprietary blobs shipped in this repo; verified cryptographically at download).
ARMBIAN_FW_BASE = "https://raw.githubusercontent.com/armbian/firmware/master"
ARMBIAN_BT_FALLBACKS: tuple[tuple[str, str, str], ...] = (
    ("qca/brhbtfw20.tlv", f"{ARMBIAN_FW_BASE}/qca/LENOVO/elden/brhbtfw20.tlv", "837aea39d33e95a4ba272ef2a2306e5ecf9848853332d2f7b8002901d6af771d"),
    ("qca/brhbtnv20.bin", f"{ARMBIAN_FW_BASE}/qca/LENOVO/elden/brhbtnv20.bin", "f91354b0872f1f7680142df6852b2c8e67e3151ee2ad406b3d183a2fb539702e"),
    ("qca/brhperifw20.tlv", f"{ARMBIAN_FW_BASE}/qca/LENOVO/elden/brhperifw20.tlv", "9a8de09a127a5943f8c23d4ee6005531b900f085740a292c9ab5a20e76db6cb5"),
    ("qca/brhperinv20.bin", f"{ARMBIAN_FW_BASE}/qca/LENOVO/elden/brhperinv20.bin", "3c73215352ba6422a9f2639124d27f64ec83a4d2aa91b388439ca88ea31098d0"),
    ("ath12k/PEACH/hw2.0/board-2.bin", f"{ARMBIAN_FW_BASE}/ath12k/WCN7860/hw2.0/LENOVO/elden/board-2.bin", ""),
)

UPSTREAM_ADRENO_RAW = "https://raw.githubusercontent.com/yzddmr6/onepluspad-2pro-macos/v0.17.0/firmware/vendor/erhai/Adreno830"

# Mapping from PC-side local firmware filenames -> Linux /lib/firmware relative target path(s).
PC_FW_TO_LINUX: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("gen80000_zap.mbn", ("qcom/sm8750/gen80000_zap.mbn",)),
    ("gen80000_gmu.bin", ("qcom/sm8750/gen80000_gmu.bin",)),
    ("gen80000_sqe.fw", ("qcom/sm8750/gen80000_sqe.fw",)),
    ("gen80000_aqe.fw", ("qcom/sm8750/gen80000_aqe.fw",)),
    ("vpu35_4v.mbn", ("qcom/vpu/vpu35_p4.mbn",)),
    ("vpu35_p4.mbn", ("qcom/vpu/vpu35_p4.mbn",)),
    ("aw882xx_acf.bin", ("awinic/y700-gen4-speakers.bin",)),
    ("y700-gen4-speakers.bin", ("awinic/y700-gen4-speakers.bin",)),
    ("novatek_ts_csot_3k_fw.bin", ("novatek_ts_csot_3k_fw.bin",)),
    ("amss20.bin", ("ath12k/PEACH/hw2.0/amss.bin",)),
    ("phy_ucode20.elf", ("ath12k/PEACH/hw2.0/m3.bin",)),
    ("aux_ucode20.elf", ("ath12k/PEACH/hw2.0/aux_ucode.bin",)),
    ("bdwlan.elf", ("ath12k/PEACH/hw2.0/board.bin",)),
    ("regdb.bin", ("ath12k/PEACH/hw2.0/regdb.bin",)),
    ("qdss_trace_config_v2.cfg", ("ath12k/PEACH/hw2.0/qdss_trace_config.bin",)),
    ("tmel_peach_20.elf", ("ath12k/PEACH/hw2.0/tmel.bin", "qca/tmel_peach_20.elf")),
    ("brhbtfw20.tlv", ("qca/brhbtfw20.tlv",)),
    ("brhbtnv20.bin", ("qca/brhbtnv20.bin",)),
    ("brhperifw20.tlv", ("qca/brhperifw20.tlv",)),
    ("brhperinv20.bin", ("qca/brhperinv20.bin",)),
)

# Android sparse format constants (compatible with Qualcomm Firehose qdl)
SPARSE_MAGIC = 0xED26FF3A
SPARSE_HDR_SIZE = 28
CHUNK_HDR_SIZE = 12
CHUNK_TYPE_RAW = 0xCAC1
CHUNK_TYPE_DONT_CARE = 0xCAC3
MAX_RAW_CHUNK_BLOCKS = 16384  # 64 MiB @ 4096 B blocks
MAX_DONT_CARE_CHUNK_BLOCKS = 262144  # 1 GiB @ 4096 B blocks (prevents Windows QFIL/fh_loader 32-bit overflow, Pitfall #118)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def parse_linux_prebuilt_sums(sums_path: Path) -> dict[str, str]:
    """Parse LINUX-PREBUILT-SHA256SUMS into {filename: sha256}."""
    out: dict[str, str] = {}
    for line in sums_path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) != 2 or not re.fullmatch(r"[a-fA-F0-9]{64}", parts[0]) or parts[1].lstrip("*") in out:
            raise ValueError(f"Malformed {LINUX_SUMS_NAME} line: {line!r}")
        out[parts[1].lstrip("*")] = parts[0].lower()
    for req in (LINUX_MANIFEST_NAME, LINUX_ARCHIVE_NAME):
        if req not in out:
            raise ValueError(f"{LINUX_SUMS_NAME} missing required entry '{req}'")
    return out


GITHUB_MIRROR_PREFIXES: tuple[str, ...] = (
    "https://gh-proxy.org/",
    "https://wget.la/",
    "https://hk.gh-proxy.org/",
)
_PREFERRED_GITHUB_MIRROR: str | None = None


def _candidate_github_urls(url: str) -> list[str]:
    if not url.startswith(("https://github.com/", "https://raw.githubusercontent.com/")):
        return [url]
    cands: list[str] = []
    if _PREFERRED_GITHUB_MIRROR is not None:
        cands.append((_PREFERRED_GITHUB_MIRROR + url) if _PREFERRED_GITHUB_MIRROR else url)
    if url not in cands:
        cands.append(url)
    for prefix in GITHUB_MIRROR_PREFIXES:
        m = prefix + url
        if m not in cands:
            cands.append(m)
    return cands


def _remember_github_mirror(original_url: str, succeeded_url: str) -> None:
    global _PREFERRED_GITHUB_MIRROR
    if not original_url.startswith(("https://github.com/", "https://raw.githubusercontent.com/")):
        return
    if succeeded_url == original_url:
        _PREFERRED_GITHUB_MIRROR = ""
    elif succeeded_url.endswith(original_url):
        _PREFERRED_GITHUB_MIRROR = succeeded_url[: -len(original_url)]


def _download_verified(
    url_or_path: str | Path,
    dest: Path,
    expected_sha256: str = "",
    *,
    progress_cb=None,
    timeout_s: float = 120.0,
    wizard_state=None,
) -> Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    want = expected_sha256.lower().strip()
    if dest.is_file() and want and sha256_file(dest) == want:
        if progress_cb:
            sz = dest.stat().st_size
            progress_cb(sz, sz)
        return dest

    src_s = str(url_or_path)
    # The RAM installer has its own clock and transport. Desktop downloads share
    # the wizard's selected mirror, proxy, verified staging and failover order.
    if wizard_state is not None and src_s.startswith(("http://", "https://")):
        from elden_wizard.network import _download_github_with_fallback

        return _download_github_with_fallback(
            src_s, dest, state=wizard_state, expected_sha256=want or None,
            validator=parse_linux_prebuilt_sums if dest.name == LINUX_SUMS_NAME else None,
            progress_cb=progress_cb,
        )
    part = dest.with_name(dest.name + ".part")
    part.unlink(missing_ok=True)
    h = hashlib.sha256()
    done = 0
    total = 0
    try:
        if src_s.startswith(("http://", "https://")):
            _inst_dir = str(Path(__file__).resolve().parents[1] / "installer")
            if _inst_dir not in sys.path:
                sys.path.insert(0, _inst_dir)
            import elden_tablet_install as _ti_mod  # type: ignore

            if src_s.startswith("https://") and time.time() < _ti_mod.MIN_VALID_CLOCK_EPOCH:
                _ti_mod.sync_system_clock()
            urls = _candidate_github_urls(src_s)
            last_err: Exception | None = None
            clock_retried = False
            for idx, cand_url in enumerate(urls):
                while True:
                    h = hashlib.sha256()
                    done = 0
                    total = 0
                    part.unlink(missing_ok=True)
                    eff_timeout = min(timeout_s, 10.0) if (idx == 0 and len(urls) > 1 and cand_url == src_s and _PREFERRED_GITHUB_MIRROR is None) else timeout_s
                    try:
                        req = urllib.request.Request(cand_url, headers={"User-Agent": "elden-multiboot/1.0"})
                        with urllib.request.urlopen(req, timeout=eff_timeout) as resp, part.open("wb") as out:
                            cl = resp.headers.get("Content-Length")
                            total = int(cl) if cl and cl.isdigit() else 0
                            while True:
                                chunk = resp.read(1 << 20)
                                if not chunk:
                                    break
                                out.write(chunk)
                                h.update(chunk)
                                done += len(chunk)
                                if progress_cb:
                                    progress_cb(done, total)
                        got = h.hexdigest()
                        if want and got != want:
                            raise ValueError(f"SHA-256 mismatch for {dest.name}: got {got}, expected {want}")
                        if dest.name == LINUX_SUMS_NAME:
                            parse_linux_prebuilt_sums(part)
                        _remember_github_mirror(src_s, cand_url)
                        os.replace(part, dest)
                        return dest
                    except Exception as exc:
                        last_err = exc
                        part.unlink(missing_ok=True)
                        if _ti_mod.is_cert_time_error(exc) and not clock_retried:
                            clock_retried = True
                            if _ti_mod.sync_system_clock(force=True).get("ok"):
                                continue
                        break
                if idx + 1 < len(urls):
                    continue
            assert last_err is not None
            raise last_err
        else:
            src_p = Path(src_s)
            if not src_p.is_file():
                raise FileNotFoundError(f"Missing local Linux prebuilt file: {src_p}")
            total = src_p.stat().st_size
            with src_p.open("rb") as inp, part.open("wb") as out:
                while True:
                    chunk = inp.read(1 << 20)
                    if not chunk:
                        break
                    out.write(chunk)
                    h.update(chunk)
                    done += len(chunk)
                    if progress_cb:
                        progress_cb(done, total)
            got = h.hexdigest()
            if want and got != want:
                raise ValueError(f"SHA-256 mismatch for {dest.name}: got {got}, expected {want}")
            os.replace(part, dest)
            return dest
    except Exception:
        part.unlink(missing_ok=True)
        raise


def download_and_verify_linux_prebuilt(
    source_base: str | Path,
    dest_dir: Path,
    *,
    mirror_rewrite=None,
    progress_cb=None,
    wizard_state=None,
) -> dict[str, Path]:
    """Download & SHA-256-verify LINUX-PREBUILT-SHA256SUMS + manifest + elden-linux-rootfs-fwfree.tar.zst."""
    dest_dir.mkdir(parents=True, exist_ok=True)
    src_str = str(source_base).rstrip("/")
    is_http = src_str.startswith(("http://", "https://"))

    def _url_for(fname: str) -> str:
        raw = f"{src_str}/{fname}" if is_http else str(Path(src_str) / fname)
        if is_http and mirror_rewrite is not None:
            return str(mirror_rewrite(raw))
        return raw

    sums_path = dest_dir / LINUX_SUMS_NAME
    _download_verified(_url_for(LINUX_SUMS_NAME), sums_path, wizard_state=wizard_state)
    sums = parse_linux_prebuilt_sums(sums_path)

    man_path = _download_verified(_url_for(LINUX_MANIFEST_NAME), dest_dir / LINUX_MANIFEST_NAME,
                                  sums[LINUX_MANIFEST_NAME], wizard_state=wizard_state)
    man = json.loads(man_path.read_text(encoding="utf-8"))
    if not man.get("zero_proprietary_firmware"):
        raise ValueError(f"{LINUX_MANIFEST_NAME} missing zero_proprietary_firmware=true compliance flag")
    if man.get("archive", {}).get("sha256") != sums[LINUX_ARCHIVE_NAME]:
        raise ValueError("Digest conflict between linux-prebuilt-manifest.json and LINUX-PREBUILT-SHA256SUMS")

    arc_path = _download_verified(
        _url_for(LINUX_ARCHIVE_NAME),
        dest_dir / LINUX_ARCHIVE_NAME,
        sums[LINUX_ARCHIVE_NAME],
        progress_cb=progress_cb,
        timeout_s=600.0,
        wizard_state=wizard_state,
    )
    return {
        LINUX_SUMS_NAME: sums_path,
        LINUX_MANIFEST_NAME: man_path,
        LINUX_ARCHIVE_NAME: arc_path,
    }


def _resolve_firmware_dest_root(rootfs_dir: Path) -> Path:
    """Resolve real /lib/firmware directory inside a usr-merged or split Linux rootfs."""
    lib_p = rootfs_dir / "lib"
    if lib_p.is_symlink():
        target = os.readlink(lib_p)
        resolved = (rootfs_dir / target.lstrip("/")) if target.startswith("/") else (rootfs_dir / target)
        fw = resolved / "firmware"
    else:
        usr_fw = rootfs_dir / "usr/lib/firmware"
        fw = usr_fw if usr_fw.is_dir() else (rootfs_dir / "lib/firmware")
    fw.mkdir(parents=True, exist_ok=True)
    return fw


def _load_banned_hashes(config_path: Path = DEFAULT_CONFIG) -> set[str]:
    if not config_path.is_file():
        return set()
    fw_cfg = tomllib.loads(config_path.read_text(encoding="utf-8")).get("firmware", {})
    return {
        fw_cfg[k].lower()
        for k in (
            "oplus_zap_sha256_banned",
            "oplus_amss_sha256_banned",
            "oplus_vpu35_sha256_banned",
            "oplus_touch_fw_sha256_banned",
            "oplus_aw88261_acf_sha256_banned",
        )
        if k in fw_cfg and fw_cfg[k]
    }


def _copy_fw_checked(src: Path, dst: Path, banned: set[str]) -> str:
    digest = sha256_file(src)
    if digest in banned:
        raise ValueError(f"Refusing banned OnePlus (erhai) firmware ({digest[:12]}...): {src}")
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, dst)
    os.chmod(dst, 0o644)
    return digest


def _maybe_compress_zst(src: Path, dst_zst: Path) -> bool:
    zstd_bin = shutil.which("zstd")
    if not zstd_bin or not src.is_file():
        return False
    dst_zst.parent.mkdir(parents=True, exist_ok=True)
    res = subprocess.run([zstd_bin, "-q", "-f", "-o", str(dst_zst), str(src)], check=False)
    return res.returncode == 0


def inject_tb322fc_linux_firmware(
    rootfs_dir: Path,
    *,
    fw_dir: Path | None = None,
    linux_fw_src: Path | None = None,
    vendor_dir: Path | None = None,
    modem_dir: Path | None = None,
    bluetooth_dir: Path | None = None,
    downloads_dir: Path | None = None,
    config_path: Path = DEFAULT_CONFIG,
    allow_public_fallback: bool = True,
    mirror_rewrite=None,
    wizard_state=None,
) -> dict:
    """Populate `rootfs_dir/lib/firmware` from user's own TB322FC firmware sources + verified fallbacks."""
    banned = _load_banned_hashes(config_path)
    fw_cfg = tomllib.loads(config_path.read_text(encoding="utf-8")).get("firmware", {}) if config_path.is_file() else {}
    fw_dst = _resolve_firmware_dest_root(rootfs_dir)
    installed: list[str] = []
    warnings: list[str] = []

    def _record(rel: str) -> None:
        if rel not in installed:
            installed.append(rel)

    # 1. Copy pre-extracted Linux firmware tree (e.g., on-device /lib/firmware from elden_fw_extract.py)
    if linux_fw_src is not None and linux_fw_src.is_dir():
        for p in sorted(linux_fw_src.rglob("*")):
            if not p.is_file() or p.is_symlink():
                continue
            rel = p.relative_to(linux_fw_src).as_posix()
            _copy_fw_checked(p, fw_dst / rel, banned)
            _record(rel)

    # 2. Index PC-side local firmware directory (`fw_dir`) and map known TB322FC files
    if fw_dir is not None and fw_dir.is_dir():
        by_name: dict[str, Path] = {}
        for p in sorted(fw_dir.rglob("*")):
            if p.is_file() and not p.is_symlink():
                by_name.setdefault(p.name.lower(), p)
        for src_name, dst_rels in PC_FW_TO_LINUX:
            cand = by_name.get(src_name.lower())
            if cand is None:
                continue
            for rel in dst_rels:
                _copy_fw_checked(cand, fw_dst / rel, banned)
                _record(rel)

    # 3. Direct read-only modem_a directory (ADSP/CDSP split PIL segments + JSONs + TME-L)
    if modem_dir is not None and modem_dir.is_dir():
        img_dir = modem_dir / "image" if (modem_dir / "image").is_dir() else modem_dir / "IMAGE"
        if img_dir.is_dir():
            for p in sorted(img_dir.iterdir()):
                if not p.is_file():
                    continue
                ln = p.name.lower()
                if (
                    ln.startswith(("adsp.", "adsp_dtb.", "cdsp.", "cdsp_dtb."))
                    or ln in ("adspr.jsn", "adsps.jsn", "adspua.jsn", "adspuo.jsn", "battmgr.jsn", "cdspr.jsn")
                ):
                    rel = f"qcom/sm8750/{ln}"
                    _copy_fw_checked(p, fw_dst / rel, banned)
                    _record(rel)
                elif ln == "tmel_peach_20.elf":
                    for rel in ("ath12k/PEACH/hw2.0/tmel.bin", "qca/tmel_peach_20.elf"):
                        _copy_fw_checked(p, fw_dst / rel, banned)
                        _record(rel)

    # 4. Direct read-only vendor_a directory (sensors config for Linux hexagonrpcd / iio)
    if vendor_dir is not None and vendor_dir.is_dir():
        for sens_sub in ("etc/sensors", "sensors"):
            sroot = vendor_dir / sens_sub
            if sroot.is_dir():
                for p in sorted(sroot.rglob("*")):
                    if p.is_file() and not p.is_symlink():
                        rel = "sm8750/LENOVO/TB322FC/sensors/" + p.relative_to(sroot).as_posix()
                        _copy_fw_checked(p, fw_dst / rel, banned)
                        _record(rel)
                break

    # 5. Direct read-only bluetooth_a directory (WCN7861 Bluetooth TLV/NV blobs)
    if bluetooth_dir is not None and bluetooth_dir.is_dir():
        for p in sorted(bluetooth_dir.rglob("*")):
            if not p.is_file() or p.is_symlink():
                continue
            ln = p.name.lower()
            if ln in ("brhbtfw20.tlv", "brhbtnv20.bin", "brhperifw20.tlv", "brhperinv20.bin"):
                rel = f"qca/{ln}"
                _copy_fw_checked(p, fw_dst / rel, banned)
                _record(rel)

    # 6. Optional SHA-256-pinned public fallbacks (Adreno ucode + armbian/firmware BT blobs when absent locally)
    if allow_public_fallback:
        cache = (downloads_dir or (rootfs_dir.parent / "fw-cache")) / "linux-fw-fallback"
        for key, fname in (
            ("gmu_bin_sha256", "gen80000_gmu.bin"),
            ("sqe_fw_sha256", "gen80000_sqe.fw"),
            ("aqe_fw_sha256", "gen80000_aqe.fw"),
        ):
            target = fw_dst / "qcom/sm8750" / fname
            if not target.is_file() and key in fw_cfg:
                url = f"{UPSTREAM_ADRENO_RAW}/{fname}"
                if mirror_rewrite is not None:
                    url = str(mirror_rewrite(url))
                try:
                    got_p = _download_verified(url, cache / fname, fw_cfg[key], timeout_s=45.0, wizard_state=wizard_state)
                    _copy_fw_checked(got_p, target, banned)
                    _record(f"qcom/sm8750/{fname}")
                except Exception as exc:
                    warnings.append(f"Adreno microcode fallback skipped for {fname}: {exc}")

        for rel, raw_url, want_sha in ARMBIAN_BT_FALLBACKS:
            target = fw_dst / rel
            if target.is_file():
                continue
            url = str(mirror_rewrite(raw_url)) if mirror_rewrite is not None else raw_url
            try:
                got_p = _download_verified(url, cache / Path(rel).name, want_sha, timeout_s=45.0, wizard_state=wizard_state)
                _copy_fw_checked(got_p, target, banned)
                _record(rel)
            except Exception as exc:
                warnings.append(f"Optional Linux firmware fallback skipped for {rel}: {exc}")

    # 7. Create .zst mirrors under qcom/ for Adreno ucode expected by elden-linux 7.3.6
    for fname in ("gen80000_gmu.bin", "gen80000_sqe.fw", "gen80000_aqe.fw"):
        raw_p = fw_dst / "qcom/sm8750" / fname
        zst_p = fw_dst / "qcom" / f"{fname}.zst"
        if raw_p.is_file() and not zst_p.is_file():
            if _maybe_compress_zst(raw_p, zst_p):
                _record(f"qcom/{fname}.zst")

    return {
        "firmware_root": str(fw_dst),
        "installed_count": len(installed),
        "installed": sorted(installed),
        "warnings": warnings,
    }


def verify_linux_rootfs_boot_ready(rootfs_dir: Path, *, partlabel: str = "linux_rootfs") -> dict:
    """Verify all 4 UniXNU EFI-stub boot files and Boot Guard health service in an installed rootfs."""
    errors: list[str] = []
    boot_dir = rootfs_dir / "boot/elden"
    for fname in ("vmlinuz", "initrd.img", "dtb", "cmdline"):
        p = boot_dir / fname
        if not p.is_file() or p.stat().st_size == 0:
            errors.append(f"Missing or empty /boot/elden/{fname}")

    vmlinuz = boot_dir / "vmlinuz"
    if vmlinuz.is_file() and vmlinuz.read_bytes()[:2] != b"MZ":
        errors.append("/boot/elden/vmlinuz lacks PE/COFF 'MZ' EFI stub header")

    cmdline_p = boot_dir / "cmdline"
    if cmdline_p.is_file():
        cmd_txt = cmdline_p.read_text(encoding="utf-8", errors="ignore").strip()
        if f"PARTLABEL={partlabel}" not in cmd_txt and f"LABEL={partlabel}" not in cmd_txt:
            errors.append(f"/boot/elden/cmdline does not reference {partlabel}: {cmd_txt!r}")

    bs = rootfs_dir / "usr/local/bin/boot-switch"
    if not bs.is_file():
        errors.append("Missing /usr/local/bin/boot-switch (Boot Guard will pause Linux after 2 boots)")
    else:
        hdr = bs.read_bytes()[:20]
        if len(hdr) < 20 or hdr[:4] != b"\x7fELF" or int.from_bytes(hdr[18:20], "little") != 183:
            errors.append("/usr/local/bin/boot-switch is not aarch64 ELF")

    unit = rootfs_dir / "etc/systemd/system/elden-linux-boot-healthy.service"
    if not unit.is_file():
        errors.append("Missing /etc/systemd/system/elden-linux-boot-healthy.service")

    return {"ok": not errors, "errors": errors}


def extract_linux_tar_zst(archive_path: Path, dest_dir: Path) -> None:
    """Stream-extract a `.tar.zst` rootfs archive into `dest_dir` preserving permissions/symlinks."""
    dest_dir.mkdir(parents=True, exist_ok=True)
    zstd_bin = shutil.which("zstd") or shutil.which("unzstd")
    tar_bin = shutil.which("tar")
    if not zstd_bin or not tar_bin:
        raise RuntimeError("Missing 'zstd' or 'tar' required to extract Linux rootfs archive")
    p_z = subprocess.Popen([zstd_bin, "-dc", str(archive_path)], stdout=subprocess.PIPE)
    tar_cmd = [tar_bin, "-xpf", "-", "-C", str(dest_dir)]
    if os.geteuid() == 0:
        tar_cmd.insert(1, "--numeric-owner")
    p_t = subprocess.Popen(tar_cmd, stdin=p_z.stdout)
    assert p_z.stdout is not None
    p_z.stdout.close()
    rc_t = p_t.wait()
    rc_z = p_z.wait()
    if rc_z != 0 or rc_t != 0:
        raise RuntimeError(f"Failed to extract {archive_path} (zstd rc={rc_z}, tar rc={rc_t})")


def install_linux_to_block_device(
    *,
    linux_dev: Path,
    archive_path: Path | None = None,
    release_source: str | Path | None = None,
    partlabel: str = "linux_rootfs",
    work_dir: Path,
    fw_dir: Path | None = None,
    linux_fw_src: Path | None = None,
    vendor_dir: Path | None = None,
    modem_dir: Path | None = None,
    bluetooth_dir: Path | None = None,
    downloads_dir: Path | None = None,
    config_path: Path = DEFAULT_CONFIG,
    allow_public_fallback: bool = True,
    mirror_rewrite=None,
    progress_cb=None,
) -> dict:
    """Format `linux_dev` as ext4 (-L linux_rootfs), download/extract rootfs on UFS (0 tmpfs OOM), inject FW, and verify."""
    if archive_path is None and not release_source:
        raise ValueError("Specify either archive_path or release_source for Linux installation")
    mkfs = shutil.which("mkfs.ext4") or shutil.which("mke2fs")
    if not mkfs:
        raise RuntimeError("Missing mkfs.ext4/mke2fs in installer environment")
    if linux_dev.is_block_device():
        subprocess.run(["blockdev", "--setrw", str(linux_dev)], check=True)
    subprocess.run([mkfs, "-t", "ext4", "-F", "-b", "4096", "-L", partlabel, str(linux_dev)], check=True)

    mnt = work_dir / "mnt-linux-rootfs"
    mnt.mkdir(parents=True, exist_ok=True)
    subprocess.run(["mount", "-t", "ext4", str(linux_dev), str(mnt)], check=True)
    dl_tmp = mnt / ".elden-linux-dl"
    try:
        use_archive = archive_path
        if use_archive is None:
            assert release_source is not None
            dl_files = download_and_verify_linux_prebuilt(
                release_source,
                dl_tmp,
                mirror_rewrite=mirror_rewrite,
                progress_cb=progress_cb,
            )
            use_archive = dl_files[LINUX_ARCHIVE_NAME]
        extract_linux_tar_zst(use_archive, mnt)
        if dl_tmp.exists():
            shutil.rmtree(dl_tmp, ignore_errors=True)
        fw_res = inject_tb322fc_linux_firmware(
            mnt,
            fw_dir=fw_dir,
            linux_fw_src=linux_fw_src,
            vendor_dir=vendor_dir,
            modem_dir=modem_dir,
            bluetooth_dir=bluetooth_dir,
            downloads_dir=downloads_dir or (mnt / ".elden-fw-cache"),
            config_path=config_path,
            allow_public_fallback=allow_public_fallback,
            mirror_rewrite=mirror_rewrite,
        )
        shutil.rmtree(mnt / ".elden-fw-cache", ignore_errors=True)
        ver = verify_linux_rootfs_boot_ready(mnt, partlabel=partlabel)
        if not ver["ok"]:
            raise RuntimeError("Installed Linux rootfs failed boot verification: " + "; ".join(ver["errors"]))
        subprocess.run(["sync"], check=False)
        return {"ok": True, "partlabel": partlabel, "firmware": fw_res, "boot_check": ver}
    finally:
        if dl_tmp.exists():
            shutil.rmtree(dl_tmp, ignore_errors=True)
        subprocess.run(["umount", str(mnt)], check=False)


def encode_raw_to_android_sparse(
    raw_path: Path,
    out_sparse: Path,
    *,
    block_size: int = 4096,
    max_dont_care_blocks: int = MAX_DONT_CARE_CHUNK_BLOCKS,
) -> dict:
    """Pure-Python streaming Android sparse encoder (4096 B blocks, zero-block & SEEK_HOLE aware)."""
    total_bytes = raw_path.stat().st_size
    if total_bytes == 0 or total_bytes % block_size != 0:
        raise ValueError(f"Raw image {raw_path} size ({total_bytes} B) must be non-zero and {block_size}-byte aligned")
    max_dc_limit = 0x7FFFFFFF // block_size
    if max_dont_care_blocks < 1 or max_dont_care_blocks > max_dc_limit:
        raise ValueError(f"max_dont_care_blocks must be in 1..{max_dc_limit} (< 2 GiB), got {max_dont_care_blocks}")
    total_blocks = total_bytes // block_size
    zero_blk = b"\x00" * block_size

    # Pass 1: discover non-zero block runs (streaming 4 MiB windows; skips filesystem holes via SEEK_DATA)
    runs: list[tuple[bool, int, int]] = []  # (is_raw, start_blk, count_blks)

    def _append_dont_care(start_blk: int, count: int) -> None:
        cur = start_blk
        rem = count
        while rem > 0:
            if runs and not runs[-1][0] and runs[-1][2] < max_dont_care_blocks:
                take = min(max_dont_care_blocks - runs[-1][2], rem)
                runs[-1] = (False, runs[-1][1], runs[-1][2] + take)
            else:
                take = min(max_dont_care_blocks, rem)
                runs.append((False, cur, take))
            cur += take
            rem -= take

    win_blocks = 1024  # 4 MiB
    fd = os.open(str(raw_path), os.O_RDONLY)
    try:
        blk = 0
        has_seek_data = hasattr(os, "SEEK_DATA") and hasattr(os, "SEEK_HOLE")
        while blk < total_blocks:
            if has_seek_data:
                try:
                    data_off = os.lseek(fd, blk * block_size, os.SEEK_DATA)
                except OSError:
                    # Remaining tail is all hole (zeros)
                    rem = total_blocks - blk
                    if rem > 0:
                        _append_dont_care(blk, rem)
                    break
                data_blk = data_off // block_size
                if data_blk > blk:
                    skip = min(data_blk, total_blocks) - blk
                    _append_dont_care(blk, skip)
                    blk += skip
                    if blk >= total_blocks:
                        break
                try:
                    hole_off = os.lseek(fd, blk * block_size, os.SEEK_HOLE)
                    end_blk = min(total_blocks, (hole_off + block_size - 1) // block_size)
                except OSError:
                    end_blk = total_blocks
            else:
                end_blk = total_blocks

            os.lseek(fd, blk * block_size, os.SEEK_SET)
            while blk < end_blk:
                take = min(win_blocks, end_blk - blk)
                buf = os.read(fd, take * block_size)
                if not buf:
                    break
                mv = memoryview(buf)
                n_read = len(buf) // block_size
                for i in range(n_read):
                    is_nz = mv[i * block_size : (i + 1) * block_size] != zero_blk
                    if is_nz:
                        if runs and runs[-1][0] and runs[-1][2] < MAX_RAW_CHUNK_BLOCKS:
                            runs[-1] = (True, runs[-1][1], runs[-1][2] + 1)
                        else:
                            runs.append((True, blk + i, 1))
                    else:
                        _append_dont_care(blk + i, 1)
                blk += n_read
    finally:
        os.close(fd)

    out_sparse.parent.mkdir(parents=True, exist_ok=True)
    raw_blocks_written = 0
    max_emitted_dont_care_blocks = 0
    with raw_path.open("rb") as inp, out_sparse.open("wb") as out:
        hdr = struct.pack(
            "<IHHHHIIII",
            SPARSE_MAGIC,
            1,  # major
            0,  # minor
            SPARSE_HDR_SIZE,
            CHUNK_HDR_SIZE,
            block_size,
            total_blocks,
            len(runs),
            0,  # image_checksum (0 = ignored by qdl/simg2img)
        )
        out.write(hdr)
        for is_raw, start_blk, count in runs:
            if not is_raw:
                out.write(struct.pack("<HHII", CHUNK_TYPE_DONT_CARE, 0, count, CHUNK_HDR_SIZE))
                if count > max_emitted_dont_care_blocks:
                    max_emitted_dont_care_blocks = count
                continue
            data_bytes = count * block_size
            out.write(struct.pack("<HHII", CHUNK_TYPE_RAW, 0, count, CHUNK_HDR_SIZE + data_bytes))
            inp.seek(start_blk * block_size)
            rem = data_bytes
            while rem > 0:
                chunk = inp.read(min(1 << 20, rem))
                if not chunk:
                    raise IOError(f"Unexpected EOF reading {raw_path} at block {start_blk}")
                out.write(chunk)
                rem -= len(chunk)
            raw_blocks_written += count

    return {
        "sparse_path": str(out_sparse),
        "sparse_bytes": out_sparse.stat().st_size,
        "total_blocks": total_blocks,
        "raw_blocks": raw_blocks_written,
        "max_dont_care_blocks": max_emitted_dont_care_blocks,
        "chunk_count": len(runs),
    }


def find_mke2fs_binary() -> str | None:
    """Locate mke2fs / mkfs.ext4 (including Homebrew keg-only e2fsprogs on macOS)."""
    for cand in (
        shutil.which("mke2fs"),
        shutil.which("mkfs.ext4"),
        "/opt/homebrew/opt/e2fsprogs/sbin/mke2fs",
        "/usr/local/opt/e2fsprogs/sbin/mke2fs",
    ):
        if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


def build_linux_ext4_sparse(
    *,
    archive_path: Path,
    partition_sectors: int,
    out_sparse: Path,
    work_dir: Path,
    partlabel: str = "linux_rootfs",
    fw_dir: Path | None = None,
    vendor_dir: Path | None = None,
    modem_dir: Path | None = None,
    bluetooth_dir: Path | None = None,
    downloads_dir: Path | None = None,
    config_path: Path = DEFAULT_CONFIG,
    allow_public_fallback: bool = True,
    mirror_rewrite=None,
    wizard_state=None,
) -> dict:
    """Build a 4K-aligned Android sparse ext4 `linux_rootfs.sparse` on macOS or Linux (zero-sudo)."""
    mke2fs = find_mke2fs_binary()
    if not mke2fs:
        raise RuntimeError(
            "Missing 'mke2fs' (e2fsprogs). Install via 'brew install e2fsprogs' on macOS or 'sudo apt install e2fsprogs' on Linux."
        )
    work_dir.mkdir(parents=True, exist_ok=True)
    stage_dir = work_dir / "linux-rootfs-stage"
    if stage_dir.exists():
        shutil.rmtree(stage_dir)
    stage_dir.mkdir(parents=True)

    extract_linux_tar_zst(archive_path, stage_dir)
    fw_res = inject_tb322fc_linux_firmware(
        stage_dir,
        fw_dir=fw_dir,
        vendor_dir=vendor_dir,
        modem_dir=modem_dir,
        bluetooth_dir=bluetooth_dir,
        downloads_dir=downloads_dir,
        config_path=config_path,
        allow_public_fallback=allow_public_fallback,
        mirror_rewrite=mirror_rewrite,
        wizard_state=wizard_state,
    )
    ver = verify_linux_rootfs_boot_ready(stage_dir, partlabel=partlabel)
    if not ver["ok"]:
        raise RuntimeError("Linux rootfs staging failed boot readiness check: " + "; ".join(ver["errors"]))

    raw_img = work_dir / "linux_rootfs.ext4"
    raw_img.unlink(missing_ok=True)
    total_bytes = int(partition_sectors) * 4096
    with raw_img.open("wb") as f:
        f.truncate(total_bytes)

    # Zero-sudo ext4 population via mke2fs -d (works identically on macOS Homebrew e2fsprogs & Linux!)
    subprocess.run(
        [
            mke2fs,
            "-t", "ext4",
            "-b", "4096",
            "-L", partlabel,
            "-d", str(stage_dir),
            "-F",
            str(raw_img),
        ],
        check=True,
    )
    sp_info = encode_raw_to_android_sparse(raw_img, out_sparse, block_size=4096)
    raw_img.unlink(missing_ok=True)
    return {
        "ok": True,
        "partlabel": partlabel,
        "partition_sectors": int(partition_sectors),
        "firmware": fw_res,
        "boot_check": ver,
        "sparse": sp_info,
    }
