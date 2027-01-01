#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""TB322FC (`elden`) complete end-to-end on-device macOS installation & update engine (Plan B).

Check the device and prepare verified public prebuilt inputs and any multiboot
image before changing storage. Only clean installs repartition. Updates reuse
the existing scan, while reinstalls rebuild macOS on the existing layout.
"""
from __future__ import annotations

import argparse
from collections import deque
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass, replace
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import tomllib

THIS_DIR = Path(__file__).resolve().parent
SCRIPTS_DIR = THIS_DIR.parent
REPO_ROOT = SCRIPTS_DIR.parent
for _p in (str(THIS_DIR), str(SCRIPTS_DIR)):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import elden_gpt_carve as gpt  # noqa: E402
import elden_identity as ei  # noqa: E402
import elden_tablet_install as ti  # noqa: E402
from elden_gpt_carve import boot_slot_status, check_install_slot, read_lun4_entries, scan_disk_bytes, set_scan_disk_size
from elden_boot_source import (
    DEFAULT_ABL_CMDLINE, _copy_boot_image_bounded, _is_valid_android_gki_boot, detect_active_slot,
    detect_bootloader_unlocked, is_installer_boot_image, resolve_android_boot_source,
    save_android_reference, saved_android_reference,
)
from elden_firmware import DEFAULT_UPSTREAM_ADRENO_RAW, resolve_tb322fc_firmware
from elden_install_layout import installed_layout, install_steps, systems_for_layout, userdata_gib_for_layout
from elden_tablet_install import _load_module as _load_mod

DEFAULT_PROFILE = "gpu_touch_wifi_usb_v017_dpuflip"
SCAN_REL = Path("EFI/DARWIN/scan")
BACKUP_REL = Path("EFI/elden-installer/backup")
IDENTITY_REL = Path("EFI/DARWIN/IDENTITY.BIN")
IDENTITY_BACKUP_REL = BACKUP_REL / "IDENTITY.BIN"
DEFAULT_AOSP_TESTKEY = Path("/opt/erhai/keys/aosp_testkey_rsa4096.pem")
# Upstream boot_slot.py reserves /run/installer-hold for a damaged GPT.
DEFAULT_INSTALLER_HOLD = Path("/run/elden-installer-busy")
DEFAULT_INSTALLER_ACTIVE = Path("/run/installer-active")


def _format_toml_str(s: str) -> str:
    return json.dumps(s, ensure_ascii=False)


def render_user_recipe_toml(region: str, account: dict | None, *, clean_setup: bool = False) -> str:
    """Render a deterministic recipe.toml for build_elden_recipe_files() / upstream desktop.py."""
    if clean_setup:
        return "[settings]\nskip_setup = false\n"
    user = (account or {}).get("user") or "erhai"
    password = (account or {}).get("password") or "yzddmr6"
    lines = [
        "[settings]",
        f"user = {_format_toml_str(user)}",
        f"password = {_format_toml_str(password)}",
        f"region = {_format_toml_str(region or 'zh_CN')}",
        "auto_login = true",
        "accessibility_keyboard = true",
        "skip_setup = true",
    ]
    return "\n".join(lines) + "\n"


def _touch_installer_active(active_path: Path) -> None:
    """Refresh /run/installer-active with monotonic uptime seconds for /init SESSION_SECONDS guard."""
    if not active_path.parent.is_dir():
        return
    try:
        uptime_p = Path("/proc/uptime")
        if uptime_p.is_file():
            secs = uptime_p.read_text(encoding="ascii").split()[0].split(".")[0]
        else:
            secs = str(int(time.monotonic()))
        active_path.write_text(f"{secs}\n", encoding="ascii")
    except OSError:
        pass


@contextmanager
def installer_session_hold(
    hold_path: Path = DEFAULT_INSTALLER_HOLD,
    active_path: Path = DEFAULT_INSTALLER_ACTIVE,
    *,
    heartbeat_interval_s: float = 30.0,
):
    """Keep /run/elden-installer-busy and refresh /run/installer-active during active installs.

    Prevents /init's SESSION_SECONDS (default 1800 s) idle timeout watchdog from issuing a mid-flash
    `sync; reboot -f` while downloading/decrypting the ~15 GiB Apple OS payload over slow Wi-Fi (Pitfall #78).
    """
    created_hold = False
    if hold_path.parent.is_dir() and not hold_path.exists():
        try:
            hold_path.write_text(f"{os.getpid()}\n", encoding="ascii")
            created_hold = True
        except OSError:
            created_hold = False
    _touch_installer_active(active_path)

    stop_ev = threading.Event()

    def _heartbeat() -> None:
        while not stop_ev.wait(max(0.05, heartbeat_interval_s)):
            _touch_installer_active(active_path)

    hb = threading.Thread(target=_heartbeat, daemon=True)
    hb.start()
    try:
        yield hold_path
    finally:
        stop_ev.set()
        hb.join(timeout=2.0)
        _touch_installer_active(active_path)
        if created_hold:
            try:
                hold_path.unlink(missing_ok=True)
            except OSError:
                pass


@dataclass
class EngineConfig:
    mode: str = "update"
    layout: str = "android-macos"
    android_gib: int | None = None
    linux_gib: int | None = None
    region: str = "zh_CN"
    account: dict | None = None
    release_source: str = ""
    linux_release_source: str = ""
    linux_archive: Path | None = None
    apple_mirror: Path | None = None
    upstream_adreno_source: str | Path = DEFAULT_UPSTREAM_ADRENO_RAW
    profile: str = DEFAULT_PROFILE
    dry_run: bool = False
    install_receipt: dict | None = None
    slot: str | None = None      # None -> auto-detect from abl-cmdline ('a' or 'b')
    unlocked: bool | None = None  # None -> auto-detect from abl-cmdline

    # Hardware / runtime paths (all overridable for synthetic E2E tests!)
    lun0_dev: Path = Path("/dev/sda")
    lun4_dev: Path = Path("/dev/sde")
    boot_a_dev: Path | None = None  # None -> /dev/disk/by-partlabel/boot_{slot}
    userdata_dev: Path = Path("/dev/disk/by-partlabel/userdata")
    esp_dev: Path = Path("/dev/disk/by-partlabel/macos_esp")
    nvram_dev: Path = Path("/dev/disk/by-partlabel/macos_nvram")
    macos_dev: Path = Path("/dev/disk/by-partlabel/macos")
    linux_dev: Path = Path("/dev/disk/by-partlabel/linux_rootfs")
    partlabel_dir: Path = Path("/dev/disk/by-partlabel")
    cmdline_path: Path = DEFAULT_ABL_CMDLINE
    power_sysfs: Path = Path("/sys/class/power_supply")
    fw_dir: Path = Path("/run/elden-fw")
    linux_fw_dir: Path = Path("/lib/firmware")
    fw_report: Path = Path("/run/erhai/fw-extract.json")
    prebuilt_sums: Path = Path("/opt/erhai/prebuilt.sha256")
    aosp_testkey: Path = DEFAULT_AOSP_TESTKEY
    elden_repo: Path = REPO_ROOT
    upstream_repo: Path = Path("/opt/erhai/src")
    programs_dir: Path = Path("/opt/erhai/bin")
    apfs_ko: Path = Path("/lib/modules/apfs.ko")
    work_root: Path = Path("/run/elden-install-work")
    installer_hold_path: Path = DEFAULT_INSTALLER_HOLD
    installer_active_path: Path = DEFAULT_INSTALLER_ACTIVE
    confirmed_gpt_digest: str | None = None

    def resolved_slot(self) -> str:
        if self.slot in ("a", "b"):
            return self.slot
        return detect_active_slot(self.cmdline_path, partlabel_dir=self.partlabel_dir, lun4_dev=self.lun4_dev)

    def resolved_unlocked(self) -> bool:
        if self.unlocked is not None:
            return self.unlocked
        return detect_bootloader_unlocked(self.cmdline_path, boot_dev=self.resolved_boot_dev())

    def resolved_boot_dev(self) -> Path:
        if self.boot_a_dev is not None:
            return self.boot_a_dev
        return self.partlabel_dir / f"boot_{self.resolved_slot()}"


class DeviceOps:
    """Isolates Linux mount/format/blockdev/assembly primitives so tests can inject synthetic backends."""

    def __init__(self, cfg: EngineConfig):
        self.cfg = cfg

    def check_assembly(self) -> None:
        """Resolve the packaged assembly dependencies before any partition changes."""
        upstream = self.cfg.upstream_repo
        release = json.loads((upstream.parent / "release.json").read_text())
        os.environ["ERHAI_BOARD"] = "elden"
        os.environ["BOARD_DIR"] = str(upstream / "boards/elden")
        os.environ["PROJECT_REVISION"] = release["revision"]
        for folder in (upstream / "image", upstream / "tools/build-support"):
            if str(folder) not in sys.path:
                sys.path.insert(0, str(folder))

        import tablet

        if self.cfg.mode != "update" and (
            not callable(getattr(tablet, "clear_store_header", None))
            or not callable(getattr(tablet.system_disk, "write_metadata", None))
        ):
            raise RuntimeError("Rebuild the installer with the Elden system disk metadata patches.")

        identity = runpy.run_path(str(upstream / "tools/project_identity.py"))
        with tempfile.TemporaryDirectory() as tmp:
            identity["stage"](Path(tmp) / "identity")
        self.version = identity["version"]()
        record = self.version_record([], 0, b"")
        if record["macos"] != release["macos"]:
            raise ValueError(f"Installer expects {release['macos']}, got {record['macos']}")
        pins = tomllib.loads((upstream / "pins/kernel-build.lock.toml").read_text())
        tablet.apple_members(pins["desktop_collection"]["build"])

    def version_record(self, roots: list, disk_bytes: int, project: bytes) -> dict:
        import macos_release

        return macos_release.version_record(self.version, roots, disk_bytes, project)

    def set_lun0_ro(self, readonly: bool) -> None:
        if not self.cfg.lun0_dev.is_block_device():
            return
        flag = "--setro" if readonly else "--setrw"
        subprocess.run(["blockdev", flag, str(self.cfg.lun0_dev)], check=False)
        if not readonly:
            # Unlock ONLY carved target partitions (never sda1..sda15) so reinstall/update can write ESP/NVRAM/macOS
            for part in (self.cfg.esp_dev, self.cfg.nvram_dev, self.cfg.macos_dev, self.cfg.linux_dev):
                if part.is_block_device():
                    subprocess.run(["blockdev", "--setrw", str(part)], check=False)

    def refresh_partlabels(self) -> None:
        if not self.cfg.lun0_dev.is_block_device():
            return
        subprocess.run(["blockdev", "--rereadpt", str(self.cfg.lun0_dev)], check=False)
        for entry in sorted(Path("/sys/class/block").glob("*/uevent")):
            txt = entry.read_text(errors="ignore")
            pname = ""
            dname = ""
            for line in txt.splitlines():
                if line.startswith("PARTNAME="):
                    pname = line.split("=", 1)[1].strip()
                elif line.startswith("DEVNAME="):
                    dname = line.split("=", 1)[1].strip()
            if pname and dname:
                link = self.cfg.partlabel_dir / pname
                link.parent.mkdir(parents=True, exist_ok=True)
                if link.is_symlink() or link.exists():
                    link.unlink()
                link.symlink_to(f"/dev/{dname}")

    def format_esp_fat32(self) -> None:
        if self.cfg.lun0_dev.is_block_device():
            subprocess.run(["blockdev", "--setrw", str(self.cfg.lun0_dev)], check=False)
        if self.cfg.esp_dev.is_block_device():
            subprocess.run(["blockdev", "--setrw", str(self.cfg.esp_dev)], check=False)
        subprocess.run(["mkfs.fat", "-F", "32", "-n", "MACOS_ESP", str(self.cfg.esp_dev)], check=True)

    def zero_nvram(self) -> None:
        # Clear 8 MiB macos_nvram so stale boot-guard counters never trigger false rollback
        size = 8 * 1024 * 1024
        if self.cfg.nvram_dev.is_block_device():
            if self.cfg.lun0_dev.is_block_device():
                subprocess.run(["blockdev", "--setrw", str(self.cfg.lun0_dev)], check=False)
            subprocess.run(["blockdev", "--setrw", str(self.cfg.nvram_dev)], check=False)
            size = min(size, int(subprocess.check_output(["blockdev", "--getsize64", str(self.cfg.nvram_dev)], text=True).strip()))
        elif self.cfg.nvram_dev.is_file():
            size = min(size, self.cfg.nvram_dev.stat().st_size)
        with self.cfg.nvram_dev.open("r+b") as f:
            rem = size
            zeros = b"\x00" * (1 << 20)
            while rem > 0:
                n = min(rem, len(zeros))
                f.write(zeros[:n])
                rem -= n
            f.flush()
            os.fsync(f.fileno())

    def wipe_userdata_header(self, wipe_bytes: int = 16 * 1024 * 1024) -> bool:
        """Zero the first 16 MiB of shrunk userdata (sda16, outside protected sda1..sda15).

        Clears stale oversized F2FS/ext4 superblocks so Android's native Recovery prompts for a clean
        F2FS + FBE metadata rebuild on first boot, preventing out-of-bounds F2FS corruption without
        ever touching protected sda1..sda15 (including misc/metadata).
        """
        dev = self.cfg.userdata_dev
        if not (dev.is_block_device() or dev.is_file()):
            return False
        if dev.is_block_device():
            if self.cfg.lun0_dev.is_block_device():
                subprocess.run(["blockdev", "--setrw", str(self.cfg.lun0_dev)], check=False)
            subprocess.run(["blockdev", "--setrw", str(dev)], check=False)
            size = min(wipe_bytes, int(subprocess.check_output(["blockdev", "--getsize64", str(dev)], text=True).strip()))
        else:
            size = min(wipe_bytes, dev.stat().st_size)
        if size <= 0:
            return False
        with dev.open("r+b") as f:
            rem = size
            zeros = b"\x00" * (1 << 20)
            while rem > 0:
                n = min(rem, len(zeros))
                f.write(zeros[:n])
                rem -= n
            f.flush()
            os.fsync(f.fileno())
        return True

    @contextmanager
    def mount_esp(self, *, writable: bool = False):
        mp = self.cfg.work_root / ("mnt-esp-rw" if writable else "mnt-esp-ro")
        mp.mkdir(parents=True, exist_ok=True)
        if writable:
            if self.cfg.lun0_dev.is_block_device():
                subprocess.run(["blockdev", "--setrw", str(self.cfg.lun0_dev)], check=False)
            if self.cfg.esp_dev.is_block_device():
                subprocess.run(["blockdev", "--setrw", str(self.cfg.esp_dev)], check=False)
        opts = "rw" if writable else "ro"
        subprocess.run(["mount", "-t", "vfat", "-o", opts, str(self.cfg.esp_dev), str(mp)], check=True)
        try:
            yield mp
        finally:
            subprocess.run(["umount", str(mp)], check=False)

    def install_linux(self, *, progress_cb=None, status_cb=None) -> dict:
        """Install zero-FW Mainline Linux onto linux_rootfs + inject tablet's own RO-extracted firmware."""
        if self.cfg.dry_run:
            return {"ok": True, "dry_run": True, "partlabel": "linux_rootfs"}
        scripts_dir = str(self.cfg.elden_repo / "scripts")
        if scripts_dir not in sys.path:
            sys.path.insert(0, scripts_dir)
        from multiboot.linux_packager import install_linux_to_block_device  # noqa: E402

        src = self.cfg.linux_release_source or self.cfg.release_source
        return install_linux_to_block_device(
            linux_dev=self.cfg.linux_dev,
            archive_path=self.cfg.linux_archive,
            release_source=src,
            partlabel="linux_rootfs",
            work_dir=self.cfg.work_root / "linux-install",
            fw_dir=self.cfg.fw_dir,
            linux_fw_src=self.cfg.linux_fw_dir if self.cfg.linux_fw_dir.is_dir() else None,
            config_path=self.cfg.elden_repo / "config/elden_config.toml",
            progress_cb=progress_cb,
            status_cb=status_cb,
        )

    def build_project_and_system(
        self,
        *,
        mode: str,
        hydrated_out: Path,
        verified_fw: dict[str, Path],
        recipe_toml: Path,
        downloads_dir: Path,
        work_dir: Path,
        esp_scan_dir: Path | None,
        progress_cb,
    ) -> dict:
        """Execute Linux arm64 APFS + Mach-O inventory + KC + BOOT.BIN + GKI v4 raw boot assembly."""
        import elden_docker

        def _emit(pct: int, eta_s: int, stage_pct: int = -1, detail: str = "") -> None:
            if progress_cb is not None:
                progress_cb(3, pct, eta_s, stage_pct, detail)

        def _make_rate_cb(label: str, pct_lo: int, pct_hi: int, total_hint: int):
            t0 = time.monotonic()
            last_t = [0.0]

            def _cb(_step: str, done_b: int, total_b: int) -> None:
                tot = total_b if total_b > 0 else total_hint
                now = time.monotonic()
                frac = min(1.0, done_b / float(tot)) if tot > 0 else 0.0
                if done_b < tot and (now - last_t[0]) < 0.35:
                    return
                last_t[0] = now
                elapsed = max(0.05, now - t0)
                mb_s = (done_b / 1_000_000.0) / elapsed
                rem_s = int(max(1.0, (tot - done_b) / max(1.0, done_b / elapsed))) if done_b > 0 and tot > done_b else 15
                ov = pct_lo + int(frac * (pct_hi - pct_lo))
                st_pct = int(frac * 100)
                detail = f"{label} · {done_b / (1 << 20):,.0f} / {tot / (1 << 20):,.0f} MiB · {mb_s:.1f} MB/s"
                _emit(ov, rem_s, st_pct, detail)

            return _cb

        # Clean stale assembly artifacts from any prior failed attempt in the same RAM session:
        # upstream build_volumes.empty() ('xb'), build_volumes.overlay() ('x'), and packed_ramdisk.pack() ('xb')
        # open outputs exclusively and fail with [Errno 17] File exists if proj-build/ or asm-work/ is reused.
        stale_scratch_mnt = work_dir / "ufs-scratch"
        if stale_scratch_mnt.exists() and os.path.ismount(stale_scratch_mnt):
            subprocess.run(["umount", "-l", str(stale_scratch_mnt)], check=False)
        if work_dir.exists():
            shutil.rmtree(work_dir)
        work_dir.mkdir(parents=True, exist_ok=True)

        upstream = self.cfg.upstream_repo
        elden_repo = self.cfg.elden_repo
        cfg_toml = tomllib.loads((elden_repo / "config/elden_config.toml").read_text(encoding="utf-8"))
        asm_mod = _load_mod("elden_assemble_macos", elden_repo / "scripts/elden-assemble-macos.py")
        boot_args, mods, allow_aw, hidpi_portrait = asm_mod.compute_boot_args(cfg_toml, self.cfg.profile, False)
        _reconcile_audio = getattr(asm_mod, "reconcile_boot_args_for_hydrated_audio", None)
        if _reconcile_audio is not None:
            boot_args = _reconcile_audio(boot_args, hydrated_out, allow_aw=allow_aw)
        docker = elden_docker.activate(cfg_toml, hydrated_out, self.cfg.profile, mods, fresh=mode == "install")

        # check_assembly initialized this installer process with the embedded board and revision.
        import apfs_vm  # type: ignore
        import build_volumes  # type: ignore
        import packed_ramdisk  # type: ignore
        import system_disk  # type: ignore
        import tablet as up_tablet  # type: ignore
        import trust_gate  # type: ignore

        settings, recipe_files, project_mounts = asm_mod.build_elden_recipe_files(
            upstream=upstream,
            hydrated_out=hydrated_out,
            verified_fw=verified_fw,
            work=work_dir / "recipe-work",
            hidpi_portrait=hidpi_portrait,
            user_recipe=recipe_toml,
        )
        # An offline receipt identifies this run, even when no report was sent.
        if self.cfg.install_receipt:
            try:
                receipt = work_dir / "elden-install.json"
                receipt.write_text(json.dumps(self.cfg.install_receipt))
                recipe_files.append(dict(source=str(receipt), path="opt/erhai/share/elden/install.json",
                                         volume="Project", mode=0o644))
            except OSError:
                pass
        if docker:
            elden_docker.append_data(recipe_files, hydrated_out)
        # Materialize recipe TOML compatible with upstream build_volumes.project() / build_volumes.system()
        profile_dict = {
            "base": work_dir,
            "settings": settings,
            "file": recipe_files,
            "project_mounts": project_mounts,
        }
        tools = apfs_vm.Local(work_dir / "apfs-tools-work", str(self.cfg.apfs_ko), str(self.cfg.programs_dir))
        scanner = self.cfg.programs_dir / "macho-inventory"
        mirror_str = str(self.cfg.apple_mirror) if self.cfg.apple_mirror else None

        # Fetch pinned Apple 27.3 (26C62) members
        if mirror_str is None and time.time() < ti.MIN_VALID_CLOCK_EPOCH:
            ti.sync_system_clock(force=True)
        kbuild_pin = tomllib.loads((upstream / "pins/kernel-build.lock.toml").read_text(encoding="utf-8"))
        build_ver = kbuild_pin["desktop_collection"]["build"]
        ipsw_src, members = up_tablet.apple_members(build_ver)
        kc_member = members["KernelCache"]
        kc_archive = up_tablet.download_member(
            ipsw_src,
            kc_member,
            downloads_dir,
            up_tablet.Progress(_make_rate_cb("下载苹果内核缓存", 52, 55, kc_member["compressed"]), "download", kc_member["compressed"]),
            mirror_str,
        )
        _emit(55, 180, 100, "内核缓存就绪，正在构建驱动包 project.img…")

        # Build containerless APFS project.img + DBRDISK1 scratch-project.img
        proj_tmp = work_dir / "proj-build"
        if proj_tmp.exists():
            shutil.rmtree(proj_tmp)
        proj_tmp.mkdir(parents=True, exist_ok=True)
        proj_img = proj_tmp / "project.img"
        scratch_proj = work_dir / "scratch-project.img"
        scratch_proj.unlink(missing_ok=True)
        try:
            build_volumes.empty(proj_img, max(256, build_volumes.project_size_mib(profile_dict)) << 20)
            apfs_vm.run([tools.mkapfs(), "-L", "Project", "-u", build_volumes.UUID["Project"], proj_img])
            build_volumes.project(tools, proj_img, proj_tmp, profile_dict)
            packed_ramdisk.pack(proj_img, scratch_proj)
        finally:
            # Release the ~256+ MiB uncompressed project.img from RAM tmpfs immediately
            shutil.rmtree(proj_tmp, ignore_errors=True)
        _emit(68, 120)

        anchor = work_dir / "disk.json"
        seed = work_dir / "scratch-disk.img"
        apple_tc_path = work_dir / "apple.trustcache"
        scan_outputs: dict[str, Path] = {}

        if mode == "update":
            if esp_scan_dir is None or not (esp_scan_dir / "disk.json").is_file():
                raise RuntimeError("Existing macos_esp is missing EFI/DARWIN/scan/disk.json; use Reinstall macOS instead.")
            for name in ("disk.json", "root-inventory.json", "apple.trustcache"):
                src = esp_scan_dir / name
                if not src.is_file():
                    raise RuntimeError(f"Existing macos_esp missing {SCAN_REL / name}")
                shutil.copyfile(src, work_dir / name)
            layout_record = json.loads(anchor.read_text(encoding="utf-8"))
            installed_ver_path = esp_scan_dir.parent / "VERSION"
            if installed_ver_path.is_file():
                disk_bytes = json.loads(installed_ver_path.read_text(encoding="utf-8"))["disk_bytes"]
            else:
                disk_bytes = scan_disk_bytes(layout_record)
            set_scan_disk_size(layout_record, disk_bytes)
            anchor.write_text(json.dumps(layout_record, indent=2) + "\n", encoding="utf-8")
            up_tablet.bind(work_dir / "root-inventory.json", anchor)
            system_disk.empty_seed(seed, disk_bytes)
            inventory = trust_gate.scan(
                anchor,
                seed,
                work_dir,
                scanner,
                root_inventory=work_dir / "root-inventory.json",
                project_image=scratch_proj,
                tools=tools,
            )
            scan_outputs = {
                "disk.json": anchor,
                "root-inventory.json": work_dir / "root-inventory.json",
                "apple.trustcache": apple_tc_path,
                "recipe.toml": recipe_toml,
            }
        else:
            # Full install / reinstall-macos: use a temporary ext4 scratch filesystem on the tail of
            # the `macos` (sda19) partition (matching upstream tablet.py::assemble()) so 23+ GiB of
            # Apple OS + Cryptexes NEVER exhaust 12 GB / 16 GB RAM tmpfs!
            partition = self.cfg.macos_dev
            partition_bytes = system_disk.size_of(partition)
            pages = system_disk.store_pages(partition_bytes)
            logical = pages * up_tablet.PAGE
            first = 1 + system_disk.bitmap_blocks(pages)
            workspace = min(up_tablet.WORKSPACE, logical) // up_tablet.PAGE
            _, main_geom = system_disk.geometry(logical)
            grown = (workspace * up_tablet.PAGE - main_geom[0]) // up_tablet.CHUNK * up_tablet.CHUNK
            tail = partition_bytes - (first + workspace) * up_tablet.PAGE
            if tail < up_tablet.SCRATCH:
                raise RuntimeError(
                    f"macos 分区容量不足 ({partition_bytes // (1 << 30)} GiB)，尾部仅剩 {tail // (1 << 30)} GiB 临时空间"
                )
            if partition.is_block_device():
                subprocess.run(["blockdev", "--setrw", str(partition)], check=True)
            up_tablet.clear_store_header(partition)
            up_tablet.zero(partition, first * up_tablet.PAGE, workspace * up_tablet.PAGE)
            disk_loop = up_tablet.loop(partition, first * up_tablet.PAGE, logical)
            scratch_loop = up_tablet.loop(partition, (first + workspace) * up_tablet.PAGE, tail)
            scratch_mnt = work_dir / "ufs-scratch"
            scratch_mnt.mkdir(parents=True, exist_ok=True)
            scratch_mounted = False
            try:
                up_tablet.mount_scratch(
                    scratch_loop,
                    scratch_mnt,
                    dict(offset=(first + workspace) * up_tablet.PAGE, bytes=tail, macos=build_ver),
                )
                scratch_mounted = True
                ufs_cache = scratch_mnt / "apple"
                ufs_work = scratch_mnt / "work"
                ufs_cache.mkdir(parents=True, exist_ok=True)
                # Always start ufs_work fresh on reused scratch ext4 (build_volumes.original_settings/overlay use 'xb'/'x')
                if ufs_work.exists():
                    shutil.rmtree(ufs_work)
                ufs_work.mkdir(parents=True, exist_ok=True)
                ufs_tools = apfs_vm.Local(ufs_work, str(self.cfg.apfs_ko), str(self.cfg.programs_dir))

                apple_tc_comps = ("StaticTrustCache", "Cryptex1,SystemTrustCache", "Cryptex1,AppTrustCache")
                for comp in apple_tc_comps:
                    up_tablet.download_member(
                        ipsw_src, members[comp], ufs_cache,
                        up_tablet.Progress(None, "download", members[comp]["compressed"]), mirror_str,
                    )
                apple_bundle = runpy.run_path(str(upstream / "image/apple_trust.py"))["apple_bundle"](
                    ufs_cache, [members[c] for c in apple_tc_comps]
                )
                apple_tc_path.write_bytes(apple_bundle)

                # Stream-decrypt encrypted Apple OS/Cryptex (.aea) and pass plain .dmg (e.g. Cryptex1,AppOS) directly
                images: dict[str, Path] = {}
                comp_meta = {
                    "OS": ("下载 macOS 主镜像", "解密写入 macOS 系统盘", 56, 66, 66, 72),
                    "Cryptex1,SystemOS": ("下载系统 Cryptex 镜像", "解密系统 Cryptex", 72, 75, 75, 77),
                    "Cryptex1,AppOS": ("下载应用 Cryptex 镜像", "校验应用 Cryptex", 77, 78, 78, 79),
                }
                for comp in ("OS", "Cryptex1,SystemOS", "Cryptex1,AppOS"):
                    m = members[comp]
                    dl_lbl, dec_lbl, dl_lo, dl_hi, dec_lo, dec_hi = comp_meta[comp]
                    plain = ufs_cache / m["plain"] if comp != "OS" and m.get("plain") else None
                    if plain is not None and up_tablet._have(plain, m["plain_bytes"], m["plain_sha256"]):
                        images[comp] = plain
                        _emit(dec_hi, 80, 100, f"{dl_lbl}已命中本地缓存")
                        continue
                    arc = up_tablet.download_member(
                        ipsw_src, m, ufs_cache,
                        up_tablet.Progress(_make_rate_cb(dl_lbl, dl_lo, dl_hi, m["compressed"]), "download", m["compressed"]),
                        mirror_str,
                    )
                    # Plain unencrypted .dmg member (e.g. Cryptex1,AppOS has no `plain` AEA key) — use directly!
                    if comp != "OS" and plain is None:
                        images[comp] = arc
                        _emit(dec_hi, 75, 100, f"{dl_lbl}校验通过")
                        continue
                    key = up_tablet.decryption_key(m, arc, mirror_str)
                    if comp == "OS":
                        up_tablet.decrypt(
                            m, arc, key, disk_loop, main_geom[0],
                            up_tablet.Progress(_make_rate_cb(dec_lbl, dec_lo, dec_hi, m["plain_bytes"]), "assemble", m["plain_bytes"]),
                        )
                    else:
                        assert plain is not None
                        plain.unlink(missing_ok=True)
                        up_tablet.decrypt(
                            m, arc, key, plain, 0,
                            up_tablet.Progress(_make_rate_cb(dec_lbl, dec_lo, dec_hi, m["plain_bytes"]), "assemble", m["plain_bytes"]),
                        )
                        arc.unlink(missing_ok=True)
                        images[comp] = plain
                _emit(79, 70, 20, "正在构建 APFS 系统卷与合并驱动…")

                disk_bytes = logical
                layout_record = build_volumes.system(
                    ufs_tools, Path(disk_loop), logical, images.get, profile_dict, False, tmp=ufs_work, grown=grown
                )
                anchor.write_text(json.dumps(layout_record, indent=2) + "\n", encoding="utf-8")
                _emit(81, 55, 50, "正在扫描系统可执行文件清单 (TrustCache)…")
                system_disk.empty_seed(seed, logical)
                inventory = trust_gate.scan(
                    disk_loop, seed, work_dir, scanner, project_image=scratch_proj, tools=ufs_tools, layout=layout_record
                )
                # Tear down UFS ext4 scratch BEFORE growing APFS container across full partition
                (scratch_mnt / up_tablet.MARKER).unlink(missing_ok=True)
                subprocess.run(["umount", str(scratch_mnt)], check=True)
                scratch_mounted = False
                up_tablet.detach(scratch_loop)
                scratch_loop = None

                _emit(83, 40, 75, "正在扩展 APFS 容器并执行 apfsck 完整性校验…")
                written = system_disk.finish(disk_loop, tools.mkapfs())
                final_layout = system_disk.volumes(disk_loop, tools.mkapfs())
                final_layout["size_mib"] = logical >> 20
                anchor.write_text(json.dumps(final_layout, indent=2) + "\n", encoding="utf-8")
                # The final layout replaces disk.json. Bind both inventories to that exact file.
                up_tablet.bind(work_dir / "root-inventory.json", anchor)
                inventory = up_tablet.bind(work_dir / "inventory.json", anchor)
                apfsck_work = work_dir / "apfsck-work"
                apfsck_work.mkdir(parents=True, exist_ok=True)
                build_volumes.check(tools, disk_loop, final_layout, apfsck_work)
                up_tablet.detach(disk_loop)
                disk_loop = None
                up_tablet.store_commit(partition, pages, (workspace, {p for p in written if p >= workspace}))
                _emit(85, 30, 90, "APFS 校验通过，正在打包 BOOT.BIN…")
                layout_record = final_layout
                scan_outputs = {
                    "disk.json": anchor,
                    "root-inventory.json": work_dir / "root-inventory.json",
                    "apple.trustcache": apple_tc_path,
                    "recipe.toml": recipe_toml,
                }
            finally:
                if scratch_mounted:
                    subprocess.run(["umount", "-l", str(scratch_mnt)], check=False)
                for dev in (scratch_loop, disk_loop):
                    if dev:
                        up_tablet.detach(dev)

        graphics_tc = work_dir / "graphics.trustcache"
        graphics_tc.write_bytes(trust_gate.make_trust(inventory["records"], apple_tc_path.read_bytes()))
        _emit(82, 60)

        # Decompress KernelCache -> desktop_collection.bin & link elden kernelcollection-persistent.bin
        up_tablet.base_collection(kc_archive, hydrated_out)
        kc_archive.unlink(missing_ok=True)
        # Align link order with boards/elden/modules.toml when present (Sm8750Thermal before NativeUfs).
        modules_toml = elden_repo / "boards/elden/modules.toml"
        if modules_toml.is_file():
            mod_order = {m: i for i, m in enumerate(tomllib.loads(modules_toml.read_text(encoding="utf-8")).get("modules", []))}
            mods = sorted(mods, key=lambda m: mod_order.get(m, len(mod_order)))
        elif "Sm8750Thermal" in mods and "NativeUfs" in mods:
            ti_idx, ui_idx = mods.index("Sm8750Thermal"), mods.index("NativeUfs")
            if ti_idx > ui_idx:
                mods.pop(ti_idx)
                mods.insert(ui_idx, "Sm8750Thermal")
        link_env = dict(
            os.environ,
            ERHAI_BOARD="elden",
            ELDEN_AUDIO_AW88461="1" if allow_aw else "0",
            ELDEN_MODULES=",".join(mods),
            PYTHONDONTWRITEBYTECODE="1",
        )
        if docker:
            # Only the staged upstream tree contains the complete board, including its DTS.
            elden_docker.link_env(link_env, hydrated_out, upstream)
        subprocess.run(
            [sys.executable, str(upstream / "tools/build-support/collection.py"), str(hydrated_out), "--persistent-data"],
            cwd=str(upstream),
            env=link_env,
            check=True,
        )
        if docker:
            elden_docker.verify_link(upstream, hydrated_out)
        kc_bin = hydrated_out / "kernelcollection-persistent.bin"
        root_uuid = next(v["uuid"] for v in layout_record["main"]["volumes"] if v["role"] == 1)

        out_dir = work_dir / "assembled"
        out_dir.mkdir(parents=True, exist_ok=True)
        raw_esp_boot = out_dir / "boot-elden-esp-raw.img"
        boot_bin = out_dir / "BOOT.BIN"
        abl_dtb = hydrated_out / "boot-inputs/erhai-abl.dtb"
        kc_cmd = [
            sys.executable,
            str(upstream / "tools/boot-build-kc.py"),
            "--kc", str(kc_bin),
            "--fd", str(hydrated_out / "erhai-esp.fd"),
        ]
        if abl_dtb.is_file():
            kc_cmd.extend(["--dtb", str(abl_dtb)])
        kc_cmd.extend([
            "--abl-splash-region",
            "--board-config", str(elden_repo / "boards/elden/board.toml"),
            "--shim", str(hydrated_out / "boot-inputs/esp-shim.bin"),
            "--board-dtb", str(hydrated_out / "boot-inputs/erhai-hw.dtb"),
            "--root-image", str(anchor),
            "--trust-inventory", str(work_dir / "inventory.json"),
            "--root-volume-uuid", root_uuid,
            "--data-seed", str(seed),
            "--trust-cache", str(graphics_tc),
            "--project-image", str(scratch_proj),
            "--boot-args", boot_args,
            "--output", str(raw_esp_boot),
            "--esp-bundle", str(boot_bin),
        ])
        subprocess.run(
            kc_cmd,
            cwd=str(upstream),
            env=link_env,
            check=True,
        )
        # Mandatory Pitfall #70 & #71 gate: normalize to TB322FC GKI v4 & verify elden ramoops 0xC2000000
        sign_mod = _load_mod("elden_sign_boot", elden_repo / "scripts/elden-sign-boot.py")
        v4_bytes, _ = sign_mod.repack_v2_to_gki_v4(raw_esp_boot.read_bytes())
        raw_esp_boot.write_bytes(v4_bytes)

        # Mandatory verify_release.py gate on BOOT.BIN + scratch-project.img BEFORE touching ESP or boot_{slot}
        subprocess.run(
            [
                sys.executable,
                str(elden_repo / "scripts/verify_release.py"),
                "--config", str(elden_repo / "config/elden_config.toml"),
                "--profile", self.cfg.profile,
                "--boot-bin", str(boot_bin),
                *(["--factory-docker", "--unixnu-efi", str(hydrated_out / "UniXNU.efi")] if docker else []),
                "--project-img", str(scratch_proj),
                "--allow-unlisted-lenovo-mbn",
            ],
            check=True,
        )

        roots = json.loads((work_dir / "root-inventory.json").read_text(encoding="utf-8"))["records"]
        version_rec = self.version_record(roots, disk_bytes, scratch_proj.read_bytes())
        version_file = out_dir / "VERSION"
        version_file.write_text(json.dumps(version_rec, sort_keys=True) + "\n", encoding="utf-8")

        return {
            "boot_bin": boot_bin,
            "factory_docker": docker,
            "raw_esp_boot": raw_esp_boot,
            "unixnu_efi": hydrated_out / "UniXNU.efi",
            "version_file": version_file,
            "scan_files": scan_outputs,
        }


def _file_sha(path: Path) -> bytes:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").digest()


def _atomic_write_bytes(dst: Path, data: bytes) -> None:
    """Atomically write bytes to dst with fsync and POSIX rename."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_name(dst.name + ".tmp")
    with tmp.open("wb") as fh:
        fh.write(data)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, dst)


def _read_valid_identity(path: Path) -> bytes | None:
    """Return validated 64-byte DRID v2 IDENTITY.BIN bytes if path exists and is valid, else None."""
    if not path.is_file():
        return None
    try:
        raw = path.read_bytes()
        ei.unpack_identity(raw)
        return raw
    except (OSError, ValueError):
        return None


def _ensure_esp_identity(esp_root: Path, staged_identity: Path | None = None) -> tuple[str, str]:
    """Ensure a valid DRID v2 EFI/DARWIN/IDENTITY.BIN exists on macos_esp without ever rotating an existing ECID.

    Strict anti-rotation precedence:
      1. Existing valid EFI/DARWIN/IDENTITY.BIN on esp_root
      2. Staged valid IDENTITY.BIN rescued before ESP reformat (reinstall-macos)
      3. Existing valid backup at EFI/elden-installer/backup/IDENTITY.BIN
      4. Newly generated 64-byte DRID v2 record (fresh install or legacy installer self-heal)

    Returns (action, sha256_prefix_12) and never logs or returns raw ECID/MAC/Serial/MLB.
    """
    esp_path = esp_root / IDENTITY_REL
    bak_path = esp_root / IDENTITY_BACKUP_REL

    esp_data = _read_valid_identity(esp_path)
    staged_data = _read_valid_identity(staged_identity) if staged_identity is not None else None
    bak_data = _read_valid_identity(bak_path)

    if esp_data is not None and staged_data is not None and esp_data != staged_data:
        raise ValueError(
            f"IDENTITY MISMATCH: {esp_path} ({ei.fingerprint(esp_data)}) != "
            f"{staged_identity} ({ei.fingerprint(staged_data)}). Refusing to overwrite ECID."
        )

    if esp_data is not None:
        action, data = "preserved", esp_data
    elif staged_data is not None:
        action, data = "restored_from_staged", staged_data
    elif bak_data is not None:
        action, data = "restored_from_backup", bak_data
    else:
        if esp_path.is_file() and esp_path.stat().st_size > 0:
            raise ValueError(
                f"Existing {esp_path} is non-empty ({esp_path.stat().st_size} B) but not a valid DRID v2 record, "
                "and no valid backup exists. Refusing to silently rotate ECID."
            )
        action, data = "generated", ei.generate_identity()

    if esp_data != data:
        _atomic_write_bytes(esp_path, data)
        readback = esp_path.read_bytes()
        ei.unpack_identity(readback)
        if readback != data:
            raise RuntimeError("IDENTITY.BIN readback mismatch after write")

    if bak_data != data:
        _atomic_write_bytes(bak_path, data)

    return action, ei.fingerprint(data)


def _atomic_write_esp_payload(esp_root: Path, assembled: dict) -> None:
    """Install UniXNU.efi, BOOT.BIN, BOOT.PREV.BIN, VERSION, optional touch.bin/unixnu.toml/Ext4Dxe.efi/erhai-sensors.pack, and scan/* onto macos_esp with backup & rollback on failure."""
    new_boot = Path(assembled["boot_bin"])
    boot_dst = esp_root / "EFI/DARWIN/BOOT.BIN"
    prev_dst = esp_root / "EFI/DARWIN/BOOT.PREV.BIN"
    targets = [
        (assembled["unixnu_efi"], esp_root / "EFI/BOOT/BOOTAA64.EFI"),
        (assembled["unixnu_efi"], esp_root / "EFI/UniXNU/UniXNU.efi"),
        (new_boot, boot_dst),
        (assembled["version_file"], esp_root / "EFI/DARWIN/VERSION"),
    ]
    if assembled.get("factory_docker"):
        targets.insert(2, (assembled["boot_bin"], esp_root / "EFI/UniXNU/BOOT.BIN"))
    if assembled.get("unixnu_toml"):
        targets.append((Path(assembled["unixnu_toml"]), esp_root / "EFI/UniXNU/unixnu.toml"))
    if assembled.get("ext4_dxe"):
        targets.append((Path(assembled["ext4_dxe"]), esp_root / "EFI/UniXNU/Ext4Dxe.efi"))
    if assembled.get("touch_fw"):
        targets.append((Path(assembled["touch_fw"]), esp_root / "EFI/UniXNU/touch.bin"))
    if assembled.get("sensors_pack"):
        targets.append((Path(assembled["sensors_pack"]), esp_root / "EFI/DARWIN/erhai-sensors.pack"))
    for name, src in sorted(assembled.get("scan_files", {}).items()):
        targets.append((Path(src), esp_root / SCAN_REL / name))

    backups: list[tuple[Path, Path | None]] = []
    bak_dir = esp_root / BACKUP_REL / "esp-prev"
    bak_dir.mkdir(parents=True, exist_ok=True)
    # Pitfall #151: preserve prior BOOT.BIN as BOOT.PREV.BIN on updates, or seed BOOT.PREV.BIN on
    # fresh installs when ESP has sufficient headroom so 2 interrupted boots never lock onto Not Found.
    prev_src: Path | None = None
    if boot_dst.is_file():
        staged_prev = bak_dir / "boot-prev-source.bin"
        shutil.copyfile(boot_dst, staged_prev)
        prev_src = staged_prev
    elif not prev_dst.is_file():
        prev_src = new_boot
    if prev_src is not None and prev_src.is_file():
        try:
            free_b = shutil.disk_usage(esp_root).free
        except OSError:
            free_b = 0
        reclaim_b = prev_dst.stat().st_size if prev_dst.is_file() else 0
        # A paired install must fit both active BOOT files before seeding the fallback.
        active_copies = 2 if assembled.get("factory_docker") else 1
        need_b = prev_src.stat().st_size + active_copies * new_boot.stat().st_size + 32 * 1024 * 1024
        if free_b + reclaim_b >= need_b:
            targets.append((prev_src, prev_dst))
    try:
        for src, dst in targets:
            dst.parent.mkdir(parents=True, exist_ok=True)
            bak: Path | None = None
            if dst.is_file():
                bak = bak_dir / (dst.relative_to(esp_root).as_posix().replace("/", "__"))
                shutil.copyfile(dst, bak)
            backups.append((dst, bak))
            tmp = dst.with_name(dst.name + ".tmp")
            shutil.copyfile(src, tmp)
            os.replace(tmp, dst)
        for src, dst in targets:
            if src.stat().st_size != dst.stat().st_size or _file_sha(src) != _file_sha(dst):
                raise RuntimeError("ESP readback mismatch: " + dst.name)
    except Exception:
        for dst, bak in reversed(backups):
            dst.with_name(dst.name + ".tmp").unlink(missing_ok=True)
            if bak is None:
                dst.unlink(missing_ok=True)
            else:
                shutil.copyfile(bak, dst)
        raise


def _recovery_has_no_kernel(
    slot: str,
    partlabel_dir: Path = Path("/dev/disk/by-partlabel"),
) -> bool:
    """Read-only check whether recovery_{a,b} is a GKI v3/v4 ramdisk-only partition (kernel_size==0).

    Returns True by default (stock TB322FC GKI v4), or False only when a readable
    recovery partition explicitly carries its own kernel (e.g. TWRP/custom recovery),
    so Stage 0 never mistakes normal boot for recovery when ABL omits force_normal_boot.
    """
    norm_slot = slot.lstrip("_")
    hdr = b""
    for dev in (
        partlabel_dir / f"recovery_{norm_slot}",
        Path(f"/dev/block/by-name/recovery_{norm_slot}"),
    ):
        try:
            with dev.open("rb") as fh:
                hdr = fh.read(64)
            break
        except OSError:
            continue
    if len(hdr) >= 44 and hdr[:8] == b"ANDROID!":
        kernel_size = int.from_bytes(hdr[8:12], "little")
        header_version = int.from_bytes(hdr[40:44], "little")
        if header_version >= 3 and kernel_size > 0:
            return False
    return True


def _prepare_multiboot(
    cfg: EngineConfig,
    hydrated_out: Path,
    target_systems: tuple[str, ...],
    android_boot_for_hook: Path,
    ref_boot: Path | None,
    final_boot: Path,
    unlocked: bool,
) -> dict:
    stage0_bin = hydrated_out / "stage0.bin"
    esp_shim_bin = hydrated_out / "boot-inputs/esp-shim.bin"
    esp_fd_bin = hydrated_out / "erhai-esp.fd"
    required = [stage0_bin, esp_shim_bin, esp_fd_bin, hydrated_out / "UniXNU.efi"]
    if "linux" in target_systems:
        required.append(hydrated_out / "Ext4Dxe.efi")
    for path in required:
        if not path.is_file() or not path.stat().st_size:
            raise FileNotFoundError(f"多系统引导缺少组件 {path.name}")
    board_toml = cfg.elden_repo / "boards/elden/board.toml"
    from multiboot.boot_hook_elden import (  # noqa: E402
        build_multiboot_boot_a,
        compose_bootshim_uefi,
    )

    use_avb_key = cfg.aosp_testkey if (not unlocked and cfg.aosp_testkey.is_file()) else None
    mb_rep = build_multiboot_boot_a(
        stage0_bytes=stage0_bin.read_bytes(),
        bootshim_uefi_bytes=compose_bootshim_uefi(esp_shim_bin.read_bytes(), esp_fd_bin.read_bytes()),
        out_path=final_boot,
        android_boot_path=android_boot_for_hook,
        board_toml=board_toml,
        avb_key_path=use_avb_key,
        reference_boot_path=ref_boot or android_boot_for_hook,
        match_reference_rollback=True,
        unsigned_avb=(use_avb_key is None and unlocked),
        raw_only=False,
        bootconfig_require_force_normal_boot=_recovery_has_no_kernel(
            cfg.resolved_slot(), cfg.partlabel_dir
        ),
    )
    if not mb_rep["have_android"] or mb_rep["total_bytes"] != ti.BOOT_PARTITION_BYTES:
        raise ValueError("多系统引导镜像未通过安卓内核或分区大小校验")
    return mb_rep


def run_on_device_install(
    cfg: EngineConfig,
    *,
    progress_cb=None,
    ops: DeviceOps | None = None,
) -> dict:
    """Execute complete end-to-end TB322FC installation/update transaction.

    Returns a structured JSON-serializable summary dict with SHA-256 digests and rollback_index.
    """
    if cfg.mode not in ("update", "reinstall-macos", "install", "deep-clean-install"):
        raise ValueError(f"Unsupported install mode: {cfg.mode!r}")
    deep_clean = cfg.mode == "deep-clean-install"
    repartition = cfg.mode == "install" or deep_clean

    cfg = replace(cfg, slot=cfg.resolved_slot())
    ops = ops or DeviceOps(cfg)
    elden_cfg = tomllib.loads((cfg.elden_repo / "config/elden_config.toml").read_text(encoding="utf-8"))
    board_toml = cfg.elden_repo / "boards/elden/board.toml"
    pack_mod = _load_mod("elden_pack_prebuilt", cfg.elden_repo / "scripts/builder/elden-pack-prebuilt.py")
    active_slot = cfg.slot
    boot_dev = cfg.resolved_boot_dev()
    unlocked = cfg.resolved_unlocked()

    last_pct = 0

    def emit(step_idx: int, pct: int, eta_s: int, stage_pct: int = -1, detail: str = "") -> None:
        nonlocal last_pct
        pct = last_pct = max(pct, last_pct)
        if progress_cb is not None:
            progress_cb(step_idx, pct, eta_s, stage_pct, detail)

    steps_map = {step: i for i, step in enumerate(install_steps(cfg.mode, cfg.layout))}

    cfg.work_root.mkdir(parents=True, exist_ok=True)
    downloads_dir = cfg.work_root / "downloads"
    prebuilt_dir = downloads_dir / "prebuilt"
    hydrated_out = cfg.work_root / "hydrated-out"
    ram_backup_dir = cfg.work_root / "ram-backup"
    for d in (downloads_dir, prebuilt_dir, ram_backup_dir):
        d.mkdir(parents=True, exist_ok=True)

    hold_stack = ExitStack()
    try:
        hold_stack.enter_context(
            installer_session_hold(cfg.installer_hold_path, cfg.installer_active_path)
        )
        # ---- STAGE 1: CHECK ----
        emit(steps_map["check"], 5, 300 if cfg.mode != "update" else 120)
        pwr = ti.read_linux_power_status(cfg.power_sysfs)
        if not pwr.safe_to_flash:
            raise RuntimeError(
                f"电量不足（当前 {pwr.battery_pct}%，未检测到充电器）：插上充电器即可立即开始（无需等充到 50%），"
                f"或充至 ≥ 50% 后重试。(Battery too low ({pwr.battery_pct}%, charger unplugged); connect charger or charge >= 50%.)"
            )
        if not cfg.fw_report.is_file():
            raise RuntimeError(f"Missing local stock firmware extraction report: {cfg.fw_report}")
        fw_rep = json.loads(cfg.fw_report.read_text(encoding="utf-8"))
        if not fw_rep.get("ok"):
            raise RuntimeError(f"Local stock firmware extraction incomplete: {fw_rep.get('errors')}")

        verified_fw, fw_warnings = resolve_tb322fc_firmware(
            cfg.fw_dir,
            cfg.upstream_repo,
            downloads_dir,
            elden_cfg,
            upstream_adreno_source=cfg.upstream_adreno_source,
        )
        if not cfg.prebuilt_sums.is_file():
            raise RuntimeError(f"Missing embedded PREBUILT-SHA256SUMS: {cfg.prebuilt_sums}")
        ti.parse_prebuilt_sums(cfg.prebuilt_sums)

        if not unlocked and not cfg.aosp_testkey.is_file():
            raise RuntimeError(
                f"Missing public AOSP testkey at {cfg.aosp_testkey}; cannot sign Route 1 locked-BL boot_{active_slot}."
            )

        ops.check_assembly()

        # Verify LUN0 GPT sda1..sda15 redlines and back up verified 96 MiB reference boot_{slot} into RAM first
        plan_check = ti.inspect_lun0_device(
            cfg.lun0_dev,
            board_toml=board_toml,
            clean_install=cfg.mode == "install",
            deep_clean=deep_clean,
        )
        overlap = bool(plan_check["overlap_digest"])
        if (deep_clean or overlap or cfg.confirmed_gpt_digest) and cfg.confirmed_gpt_digest != plan_check["gpt_digest"]:
            raise ValueError("分区表与确认页不符，请重启安装器，重新核对分区重叠和数据清除提示。")
        standby_bootable = True
        if cfg.lun4_dev.exists():
            entries = read_lun4_entries(cfg.lun4_dev)
            check_install_slot(entries, active_slot)
            standby = "boot_b" if active_slot == "a" else "boot_a"
            standby_bootable = not boot_slot_status(entries).get(standby, {}).get("unbootable", True)
        ref_boot = ti.ensure_reference_boot_a(boot_dev, ram_backup_dir, allow_non_aosp=unlocked)
        emit(steps_map["check"], 12, 260 if cfg.mode != "update" else 100)

        layout = cfg.layout
        menu_text = None
        saved_state = {}
        esp_backup_ref = None
        esp_scan_copy = None
        saved_bak = cfg.work_root / "saved-esp-backup"
        saved_sensors_pack = cfg.work_root / "saved-erhai-sensors.pack"
        saved_identity = cfg.work_root / "saved-IDENTITY.BIN"
        partitions = plan_check["existing_partitions"]
        if not repartition:
            if not plan_check["already_carved"]:
                raise RuntimeError("No existing macOS partition layout found on LUN0; choose Clean Install instead.")
            with ops.mount_esp(writable=False) as esp_ro:
                if cfg.mode == "update":
                    from verify_release import requires_gunyah_pair
                    for path in ("EFI/BOOT/BOOTAA64.EFI", "EFI/UniXNU/UniXNU.efi",
                                 "EFI/DARWIN/BOOT.BIN", "EFI/UniXNU/BOOT.BIN"):
                        member = esp_ro / path
                        if member.is_file() and requires_gunyah_pair(member):
                            raise RuntimeError("This installation needs a paired Gunyah update. Existing disk preserved.")
                layout, menu_text = installed_layout(partitions, esp_ro)
                backup = esp_ro / BACKUP_REL
                if cfg.mode == "reinstall-macos" and not cfg.dry_run:
                    if saved_bak.exists():
                        shutil.rmtree(saved_bak)
                    saved_sensors_pack.unlink(missing_ok=True)
                    saved_identity.unlink(missing_ok=True)
                    if backup.is_dir():
                        shutil.copytree(backup, saved_bak)
                        backup = saved_bak
                    if (esp_ro / "EFI/DARWIN/erhai-sensors.pack").is_file():
                        shutil.copyfile(esp_ro / "EFI/DARWIN/erhai-sensors.pack", saved_sensors_pack)
                    rescued_id = _read_valid_identity(esp_ro / IDENTITY_REL) or _read_valid_identity(esp_ro / IDENTITY_BACKUP_REL)
                    if rescued_id is not None:
                        saved_identity.write_bytes(rescued_id)
                saved_state = ti.load_resumable_state(esp_ro)
                esp_backup_ref = saved_android_reference(backup, active_slot, saved_state)
                if esp_backup_ref and backup != saved_bak:
                    esp_backup_ref = _copy_boot_image_bounded(
                        esp_backup_ref, ram_backup_dir / f"esp_boot_{active_slot}_ref.img",
                    )
                if cfg.mode == "update":
                    esp_scan_copy = cfg.work_root / "esp-scan-ro"
                    if esp_scan_copy.exists():
                        shutil.rmtree(esp_scan_copy)
                    shutil.copytree(esp_ro / SCAN_REL, esp_scan_copy)
                    version = cfg.work_root / "VERSION"
                    version.unlink(missing_ok=True)
                    if (esp_ro / "EFI/DARWIN/VERSION").is_file():
                        shutil.copyfile(esp_ro / "EFI/DARWIN/VERSION", version)

        target_systems = systems_for_layout(layout)
        android_boot_for_hook = None
        android_boot_source = "none"
        if "android" in target_systems:
            android_boot_for_hook, android_boot_source = resolve_android_boot_source(
                active_slot=active_slot,
                active_boot_ref=ref_boot,
                active_boot_dev=boot_dev,
                partlabel_dir=cfg.partlabel_dir,
                ram_backup_dir=ram_backup_dir,
                esp_backup_ref=esp_backup_ref,
                saved_state=saved_state,
                standby_bootable=standby_bootable,
            )
            if android_boot_for_hook is None:
                other_slot = "b" if active_slot == "a" else "a"
                raise RuntimeError(
                    f"未找到原厂安卓内核。boot_{active_slot}、boot_{other_slot} 和 ESP 备份中均无有效 Android 内核。"
                    "请先用电脑向导恢复原厂引导。"
                )

        # Stage locally extracted erhai-sensors.pack (Pitfall #82: auto-rotation + ALS) if present and valid
        sensors_pack_sha: str | None = None
        local_sensors_pack = cfg.fw_dir / "erhai-sensors.pack"
        if local_sensors_pack.is_file():
            sp_mod = _load_mod("elden_sensor_pack", cfg.elden_repo / "scripts/elden_sensor_pack.py")
            sp_info = sp_mod.inspect_sensor_pack(local_sensors_pack)
            if not sp_info["ok"]:
                raise RuntimeError("Invalid local erhai-sensors.pack: " + "; ".join(sp_info["errors"]))
            sensors_pack_sha = sp_info["sha256"]

        # ---- STAGE 2: DOWNLOAD & COMPLIANCE AUDIT ----
        emit(steps_map["download"], 14, 180 if cfg.mode != "update" else 80, 0, "正在校时并获取预编译引导与内核包…")
        if not cfg.release_source:
            raise RuntimeError("Missing Plan A prebuilt release_source URL/path in /opt/erhai/release.json.")
        if str(cfg.release_source).startswith(("http://", "https://")) and time.time() < ti.MIN_VALID_CLOCK_EPOCH:
            ti.sync_system_clock()

        dl_last_idx = [-1]
        dl_last_emit = [0.0]
        dl_rate_samples: deque[tuple[float, int]] = deque()
        dl_last_pct = [14]
        dl_last_spct = [0]
        dl_weights = [4_096, 300_000, 7_600_000, 78_000_000]
        dl_manifest_loaded = [False]

        def _window_mb_s(samples: deque[tuple[float, int]], now: float, done_b: int, window_s: float = 2.5) -> float:
            if samples and done_b < samples[-1][1]:
                samples.clear()
            if not samples:
                samples.append((now, done_b))
                return 0.0
            samples.append((now, done_b))
            while len(samples) > 1 and (now - samples[1][0]) >= window_s:
                samples.popleft()
            dt = now - samples[0][0]
            if dt < 0.05:
                return 0.0
            return max(0.0, (done_b - samples[0][1]) / 1_000_000.0 / dt)

        def _dl_prog(fname: str, idx: int, count: int, done_b: int, tot_b: int) -> None:
            now = time.monotonic()
            if idx != dl_last_idx[0]:
                dl_last_idx[0] = idx
                dl_rate_samples.clear()
                dl_rate_samples.append((now, done_b))
            if idx >= 1 and not dl_manifest_loaded[0]:
                man_p = prebuilt_dir / "prebuilt-manifest.json"
                if man_p.is_file():
                    try:
                        man = json.loads(man_p.read_text(encoding="utf-8"))
                        arcs = man.get("archives") or {}
                        dl_weights[0] = max(1, man_p.stat().st_size)
                        for slot_i, key in ((1, "boot"), (2, "kernel"), (3, "userland")):
                            b = (arcs.get(key) or {}).get("bytes")
                            if isinstance(b, int) and b > 0:
                                dl_weights[slot_i] = b
                        dl_manifest_loaded[0] = True
                    except (OSError, ValueError, TypeError):
                        pass
            if 0 <= idx < len(dl_weights) and tot_b > 0:
                dl_weights[idx] = tot_b
            mb_s = _window_mb_s(dl_rate_samples, now, done_b)
            if tot_b > 0 and done_b < tot_b and (now - dl_last_emit[0]) < 0.35:
                return
            dl_last_emit[0] = now
            if count == len(dl_weights):
                total_w = max(1, sum(dl_weights))
                cur_w = min(done_b, dl_weights[idx]) if tot_b > 0 else dl_weights[idx]
                overall_frac = min(1.0, (sum(dl_weights[:idx]) + cur_w) / float(total_w))
            else:
                sub_frac = min(1.0, done_b / float(tot_b)) if tot_b > 0 else 1.0
                overall_frac = (idx + sub_frac) / max(1, count)
            pct = 14 + int(overall_frac * 25)
            spct = int(overall_frac * 100)
            dl_last_pct[0] = pct
            dl_last_spct[0] = spct
            det = f"{fname} ({idx + 1}/{count}) · {done_b / (1 << 20):.1f}/{tot_b / (1 << 20):.1f} MiB · {mb_s:.1f} MB/s" if tot_b > 0 else f"正在校验 {fname}…"
            emit(steps_map["download"], pct, 150 if cfg.mode != "update" else 60, spct, det)

        def _dl_status(msg: str) -> None:
            dl_rate_samples.clear()
            emit(steps_map["download"], dl_last_pct[0], 150 if cfg.mode != "update" else 60, dl_last_spct[0], msg)

        ti.download_and_verify_prebuilt(
            cfg.release_source, cfg.prebuilt_sums, prebuilt_dir, elden_cfg, progress_cb=_dl_prog, status_cb=_dl_status
        )
        if hydrated_out.exists():
            shutil.rmtree(hydrated_out)
        pack_mod.hydrate_prebuilt(prebuilt_dir, hydrated_out, elden_cfg)
        emit(steps_map["download"], 39, 160 if cfg.mode != "update" else 50, 100, "预编译包核验与解压完成")

        final_boot = cfg.work_root / "boot-elden-esp-final.img"
        mb_rep = None
        if android_boot_for_hook is not None:
            from multiboot.menu_builder import generate_multiboot_unixnu_toml

            mb_rep = _prepare_multiboot(
                cfg, hydrated_out, target_systems, android_boot_for_hook, ref_boot, final_boot, unlocked,
            )
            if menu_text is None:
                menu_text = generate_multiboot_unixnu_toml(
                    target_systems, default="macos", theme="picker",
                    lang="zh" if (cfg.region or "").lower().startswith("zh") else "en",
                )
        best_ref = android_boot_for_hook
        if best_ref is None:
            current = ref_boot or ram_backup_dir / "boot_oem_orig.img"
            best_ref = current if _is_valid_android_gki_boot(current) else esp_backup_ref

        # ---- STAGE 3: PARTITION (install / reinstall-macos only) ----
        carve_layout = partitions
        if repartition:
            emit(steps_map["partition"], 42, 240)
            if cfg.android_gib is not None:
                ud_gib = 1 if cfg.layout == "macos" else max(16, int(cfg.android_gib))
            else:
                ud_gib = userdata_gib_for_layout(cfg.layout, int(plan_check["disk_gib"]))
            if cfg.layout == "android-linux-macos":
                scripts_dir = str(cfg.elden_repo / "scripts")
                if scripts_dir not in sys.path:
                    sys.path.insert(0, scripts_dir)
                from multiboot.gpt_planner import MultiBootSizing, carve_multiboot_gpt  # noqa: E402

                mb_carved = carve_multiboot_gpt(
                    plan_check["planning_primary"],
                    target_systems,
                    board_toml=board_toml,
                    sizing=MultiBootSizing(android_gib=ud_gib, linux_gib=cfg.linux_gib),
                    boot_slot=active_slot,
                    gpt4_path=cfg.lun4_dev,
                )
                plan = ti.carve_plan(plan_check, mb_carved)
            else:
                plan = ti.plan_lun0_carve(
                    plan_check, board_toml=board_toml, android_userdata_gib=ud_gib
                )
            carve_layout = plan["layout"]
            original_dir = ram_backup_dir
            if deep_clean or overlap:
                original_dir /= "deep-clean-diagnosis" if deep_clean else "overlap-diagnosis"
            original_dir.mkdir(exist_ok=True)
            originals = {"gpt_primary_orig.bin": plan["original_primary_gpt_bytes"],
                         "gpt_backup_orig.bin": plan["original_backup_gpt_bytes"]}
            for filename, data in originals.items():
                (original_dir / filename).write_bytes(data)
            old_ud_sectors = partitions["userdata"]["num_sectors"]
            new_ud_sectors = carve_layout.get("by_name", carve_layout)["userdata"]["num_sectors"]
            ti.apply_carved_gpt(cfg.lun0_dev, plan, dry_run=cfg.dry_run, board_toml=board_toml)
            if not cfg.dry_run:
                ops.refresh_partlabels()
                if deep_clean or overlap or 0 < new_ud_sectors < old_ud_sectors:
                    emit(steps_map["partition"], 46, 225, 60, "正在清理旧安卓数据区，准备首次格式化…")
                    if not ops.wipe_userdata_header() and cfg.lun0_dev.is_block_device():
                        raise RuntimeError("无法清理安卓数据区，请检查分区是否已刷新。")
                ops.set_lun0_ro(False)
                ops.format_esp_fat32()
                ops.zero_nvram()
                with ops.mount_esp(writable=True) as esp_root:
                    bdir = esp_root / BACKUP_REL
                    bdir.mkdir(parents=True, exist_ok=True)
                    gpt_dir = bdir / original_dir.relative_to(ram_backup_dir)
                    gpt_dir.mkdir(exist_ok=True)
                    for filename in originals:
                        shutil.copyfile(original_dir / filename, gpt_dir / filename)
                    if best_ref is not None:
                        shutil.copyfile(best_ref, bdir / "boot_a_ref.img")
                    ti.save_resumable_state(
                        esp_root,
                        {"board": "elden", "mode": cfg.mode, "layout": layout, "slot": active_slot, "completed": ["check", "download", "partition"]},
                    )
            emit(steps_map["partition"], 49, 220)
        elif cfg.mode == "reinstall-macos":
            emit(steps_map["partition"], 42, 220)
            if not cfg.dry_run:
                ops.set_lun0_ro(False)
            emit(steps_map["partition"], 49, 200)

        # Heal legacy 0700 shared_data Type GUID BEFORE Stage 4 APFS writes & Stage 5 ESP mount
        # so blockdev --rereadpt never runs between sda19 store_commit and sda17 mount.
        shared_data_repaired = False
        if (
            cfg.mode in ("update", "reinstall-macos")
            and plan_check.get("legacy_shared_data")
            and not overlap
            and not plan_check.get("unknown_partitions")
        ):
            repaired_pri, repaired_bak = gpt.repair_shared_data_gpt_pair(
                plan_check["original_primary_gpt_bytes"],
                plan_check["original_backup_gpt_bytes"],
                board_toml=board_toml,
            )
            repaired_info = gpt.inspect_lun0_gpt(repaired_pri, board_toml=board_toml)
            repair_plan = {
                "original_primary_gpt_bytes": plan_check["original_primary_gpt_bytes"],
                "original_backup_gpt_bytes": plan_check["original_backup_gpt_bytes"],
                "primary_gpt_bytes": repaired_pri,
                "backup_gpt_bytes": repaired_bak,
                "backup_start_lba": int(repaired_info["last_usable_lba"]) + 1,
            }
            ti.apply_carved_gpt(cfg.lun0_dev, repair_plan, dry_run=cfg.dry_run, board_toml=board_toml)
            if not cfg.dry_run:
                ops.refresh_partlabels()
                ops.set_lun0_ro(False)
            shared_data_repaired = True

        # ---- STAGE 3.5: MAINLINE LINUX DEPLOYMENT (triple-boot install only) ----
        linux_result: dict | None = None
        if repartition and "linux" in target_systems:
            emit(steps_map["linux"], 50, 150, 0, "正在格式化 linux_rootfs 并下载 Mainline Linux…")
            lin_rate_samples: deque[tuple[float, int]] = deque()
            lin_last_emit = [0.0]
            lin_last_pct = [50]
            lin_last_spct = [0]

            def _lin_prog(done_b: int, total_b: int) -> None:
                if total_b > 0:
                    now = time.monotonic()
                    mb_s = _window_mb_s(lin_rate_samples, now, done_b)
                    if done_b < total_b and (now - lin_last_emit[0]) < 0.35:
                        return
                    lin_last_emit[0] = now
                    frac = min(1.0, done_b / float(total_b))
                    lin_last_pct[0] = 50 + int(frac * 8)
                    lin_last_spct[0] = int(frac * 100)
                    det = f"下载 Linux 7.3.6 · {done_b / (1 << 20):,.0f} / {total_b / (1 << 20):,.0f} MiB · {mb_s:.1f} MB/s"
                    emit(steps_map["linux"], lin_last_pct[0], 140, lin_last_spct[0], det)

            def _lin_status(msg: str) -> None:
                lin_rate_samples.clear()
                emit(steps_map["linux"], lin_last_pct[0], 140, lin_last_spct[0], msg)

            linux_result = ops.install_linux(progress_cb=_lin_prog, status_cb=_lin_status)
            emit(steps_map["linux"], 58, 130, 100, "Mainline Linux 7.3.6 与本机固件注入完成")

        # ---- STAGE 4: ASSEMBLE ----
        emit(steps_map["assemble"], 60 if linux_result else 52, 130 if cfg.mode != "update" else 45)
        recipe_toml = cfg.work_root / "user-recipe.toml"
        recipe_toml.write_text(render_user_recipe_toml(cfg.region, cfg.account), encoding="utf-8")

        assembled = ops.build_project_and_system(
            mode=cfg.mode,
            hydrated_out=hydrated_out,
            verified_fw=verified_fw,
            recipe_toml=recipe_toml,
            downloads_dir=downloads_dir,
            work_dir=cfg.work_root / "asm-work",
            esp_scan_dir=esp_scan_copy,
            progress_cb=lambda _step, pct, eta, sp=-1, det="": emit(steps_map["assemble"], pct, eta, sp, det),
        )
        if sensors_pack_sha:
            assembled["sensors_pack"] = local_sensors_pack

        # Stage local TB322FC touch FW to EFI/UniXNU/touch.bin for 3K rotated graphical picker touch input
        touch_fw_src = (
            verified_fw.get("Library/Firmware/novatek/novatek_ts_csot_3k_fw.bin")
            or verified_fw.get("touch")
        )
        if touch_fw_src is not None and Path(touch_fw_src).is_file():
            assembled["touch_fw"] = Path(touch_fw_src)

        if menu_text is not None:
            unixnu_toml_out = cfg.work_root / "unixnu.toml"
            unixnu_toml_out.write_text(menu_text, encoding="utf-8")
            assembled["unixnu_toml"] = unixnu_toml_out
        if "linux" in target_systems:
            assembled["ext4_dxe"] = hydrated_out / "Ext4Dxe.efi"
        emit(steps_map["assemble"], 86, 30)

        # ---- STAGE 5: ATOMIC ESP + LOCKED-BL GREEN-SIGNED (OR UNLOCKED RAW GKI v4) BOOT + READBACK ----
        emit(steps_map["boot"], 90, 20)
        multiboot_stage0_used = mb_rep is not None
        if mb_rep is not None:
            rb_out = int(mb_rep["avb"]["rollback_index"])
            hv_out = int(mb_rep["boot_header_version"])
            boot_signed = not unlocked
        elif ref_boot is not None and cfg.aosp_testkey.is_file():
            sign_ver = ti.sign_and_verify_final_boot_a(
                assembled["raw_esp_boot"],
                ref_boot,
                final_boot,
                key_path=cfg.aosp_testkey,
            )
            rb_out = int(sign_ver["rollback_index"])
            hv_out = int(sign_ver["boot_header_version"])
            boot_signed = True
        elif unlocked:
            ti.pad_raw_boot_to_partition(assembled["raw_esp_boot"], final_boot)
            rb_out = 0
            hv_out = 4
            boot_signed = False
        else:
            raise RuntimeError(
                f"Locked bootloader requires an AOSP testkey reference boot_{active_slot} and key ({cfg.aosp_testkey})."
            )
        emit(steps_map["boot"], 94, 10)

        identity_action = "dry_run"
        identity_fp: str | None = None
        if not cfg.dry_run:
            if cfg.mode == "reinstall-macos":
                ops.format_esp_fat32()
                ops.zero_nvram()
                if not sensors_pack_sha and saved_sensors_pack.is_file():
                    assembled["sensors_pack"] = saved_sensors_pack
            with ops.mount_esp(writable=True) as esp_rw:
                bdir = esp_rw / BACKUP_REL
                if cfg.mode == "reinstall-macos" and saved_bak.is_dir():
                    shutil.copytree(saved_bak, bdir, dirs_exist_ok=True)
                bdir.mkdir(parents=True, exist_ok=True)
                ref_sha = save_android_reference(bdir, active_slot, best_ref) if best_ref else None
                identity_action, identity_fp = _ensure_esp_identity(
                    esp_rw,
                    staged_identity=saved_identity if (cfg.mode == "reinstall-macos" and saved_identity.is_file()) else None,
                )
                _atomic_write_esp_payload(esp_rw, assembled)
            if cfg.mode == "update":
                # Pitfall #151: clear stale Boot Guard counters after committing updated BOOT.BIN/BOOT.PREV.BIN.
                ops.zero_nvram()

        boot_sha = ti.flash_boot_a_with_readback(boot_dev, final_boot, dry_run=cfg.dry_run)
        slot_marked = False
        if not cfg.dry_run:
            if active_slot == "a":
                slot_marked = ti.mark_boot_slot_successful("a", cfg.esp_dev, cfg.upstream_repo)
            with ops.mount_esp(writable=True) as esp_rw:
                if active_slot == "b":
                    slot_marked = ti.mark_boot_slot_successful(
                        "b",
                        cfg.esp_dev,
                        cfg.upstream_repo,
                        lun4_dev=cfg.lun4_dev,
                        backup_dir=esp_rw / BACKUP_REL / "lun4-gpt",
                    )
                ti.save_resumable_state(
                    esp_rw,
                    {
                        "board": "elden",
                        "mode": cfg.mode,
                        "layout": layout,
                        "slot": active_slot,
                        "unlocked": unlocked,
                        "boot_signed": boot_signed,
                        "completed": list(steps_map),
                        "boot_a_sha256": boot_sha,
                        "rollback_index": rb_out,
                        "slot_marked": slot_marked,
                        "android_boot_source": android_boot_source,
                        "android_ref_sha256": ref_sha,
                        "identity_sha256_prefix": identity_fp,
                    },
                )
        emit(steps_map["boot"], 100, 0)
        return {
            "ok": True,
            "mode": cfg.mode,
            "layout": layout,
            "slot": active_slot,
            "unlocked": unlocked,
            "boot_signed": boot_signed,
            "dry_run": cfg.dry_run,
            "boot_a_sha256": boot_sha,
            "rollback_index": rb_out,
            "boot_header_version": hv_out,
            "slot_marked": slot_marked,
            "sensors_pack_installed": bool(sensors_pack_sha),
            "sensors_pack_sha256": sensors_pack_sha,
            "identity_action": identity_action,
            "identity_fingerprint": identity_fp,
            "multiboot_stage0_used": multiboot_stage0_used,
            "android_boot_source": android_boot_source,
            "linux_installed": bool(linux_result and linux_result.get("ok")),
            "linux_result": linux_result,
            "touch_fw_staged": bool(assembled.get("touch_fw")),
            "shared_data_repaired": shared_data_repaired,
            "fw_warnings": fw_warnings,
            "carve_layout": carve_layout,
        }
    finally:
        # Always release session hold & re-lock LUN0 read-only on exit (success or error)
        hold_stack.close()
        ops.set_lun0_ro(True)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="TB322FC on-device macOS installation & update engine")
    ap.add_argument("--self-test", action="store_true", help="Run pure-Python self-test inside initramfs and exit 0")
    ap.add_argument("--mode", choices=("update", "reinstall-macos", "install"), default="update")
    ap.add_argument("--detect-slot", action="store_true")
    ap.add_argument("--layout", default="android-macos")
    ap.add_argument("--region", default="zh_CN")
    ap.add_argument("--release-source", default="")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args(argv)

    if args.detect_slot:
        print(detect_active_slot())
        return 0
    if args.self_test:
        # Fast pure-Python verification safe inside QEMU aarch64 smoke gate
        txt = render_user_recipe_toml("zh_CN", {"user": "alice", "password": "secret"})
        parsed = tomllib.loads(txt)
        assert parsed["settings"]["user"] == "alice"
        assert parsed["settings"]["region"] == "zh_CN"
        assert userdata_gib_for_layout("macos", 512) == 1
        assert userdata_gib_for_layout("android-macos", 512) >= 300
        assert userdata_gib_for_layout("android-macos", 256) >= 150
        ei.unpack_identity(ei.generate_identity())
        print("ELDEN_ON_DEVICE_ENGINE_SELF_TEST_OK")
        return 0

    cfg = EngineConfig(
        mode=args.mode,
        layout=args.layout,
        region=args.region,
        release_source=args.release_source,
        dry_run=args.dry_run,
    )
    res = run_on_device_install(cfg)
    print(json.dumps(res, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
