#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Build a zero-proprietary-firmware TB322FC (`elden`) on-device Linux RAM installer (`elden-installer.img`).

Outputs:
  - `<out>/elden-installer.img`: Android bootimg v2 payload (<= 96 MiB - 64 KiB) ready for:
      * Route 1 (Locked BL green boot): sign via `scripts/elden-installer-prep.py --stock-boot <boot_a.img>`
      * Route 2 (Unlocked BL): `fastboot boot elden-installer.img`
  - `<out>/elden-installer-build.json`: exact component sizes, SHA-256 digests, and 96 MiB headroom report
  - `<out>/elden-installer.sha256`: deterministic SHA-256 manifest

Zero-Proprietary-Firmware Compliance Contract:
  - NEVER embeds Lenovo/Qualcomm firmware blobs (`.mbn`, `amss20.bin`, `bdwlan.elf`, `novatek_ts_*`,
    `aw882xx_acf.bin`, `vpu35_4v.mbn`, `tmel*`) or Apple binaries into `elden-installer.img`.
  - At boot on the tablet, `/init` mounts the tablet's OWN local `super/vendor_a` and `modem_a`
    strictly read-only via `elden_fw_extract.py` into tmpfs `/lib/firmware` before loading
    `novatek-nvt36xxx-spi.ko` (touch) and `ath12k*.ko` (Wi-Fi).
"""
from __future__ import annotations

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import gzip
import hashlib
import json
import lzma
import os
from pathlib import Path
import re
import runpy
import shutil
import struct
import subprocess
import sys
import tempfile
import tomllib
import zipfile

REPO_ROOT = Path(__file__).resolve().parents[2]
BOOT_PARTITION_BYTES = 100_663_296  # 96 MiB (24,576 x 4096 B)
MAX_PAYLOAD_BYTES = BOOT_PARTITION_BYTES - 65_536

DEFAULT_RELEASE_URL = (
    "https://github.com/chenyuhao0628/legion-y700-gen4-macos/releases/download/v1.0.5-elden"
)

# Strictly banned patterns inside the zero-proprietary-firmware initramfs staging tree
BANNED_NAME_SUBSTRINGS = (
    "gen80000_zap",
    "vpu35_4v",
    "novatek_ts_csot",
    "aw882xx_acf",
    "amss20",
    "phy_ucode20",
    "aux_ucode20",
    "bdwlan",
    "qdss_trace_config",
    "tmel_peach",
    "desktop_collection",
    "kernelcache",
    "kernelcollection",
    "identity.bin",
    "erhai-sensors.pack",
    "testkey_rsa",
)
BANNED_SUFFIXES = (".mbn", ".mdt", ".ipsw", ".dmg", ".aea", ".pkg")
PRIVACY_RE = re.compile(r"/Users/(?!Shared\b)[A-Za-z0-9._-]+|/home/[A-Za-z0-9._-]+")

PROGRAMS = {
    "sbin/sgdisk": "sgdisk",
    "usr/sbin/mke2fs": "mke2fs",
    "usr/sbin/e2fsck": "e2fsck",
    "usr/sbin/resize2fs": "resize2fs",
    "usr/sbin/tune2fs": "tune2fs",
    "usr/sbin/dumpe2fs": "dumpe2fs",
    "usr/sbin/mkfs.fat": "mkfs.fat",
    "usr/sbin/fsck.fat": "fsck.fat",
    "usr/sbin/fatlabel": "fatlabel",
    "usr/sbin/losetup": "losetup",
    "usr/sbin/blkdiscard": "blkdiscard",
    "usr/sbin/blkid": "blkid",
    "usr/sbin/wipefs": "wipefs",
    "usr/bin/lsblk": "lsblk",
    "usr/bin/mountpoint": "mountpoint",
    "usr/bin/zstd": "zstd",
    "usr/bin/cpio": "cpio",
    "usr/sbin/wpa_supplicant": "wpa_supplicant",
    "usr/bin/tar": "tar",
    "usr/bin/unshare": "unshare",
}
LINKS = {
    "mkfs.ext4": "mke2fs",
    "fsck.ext4": "e2fsck",
    "mkfs.vfat": "mkfs.fat",
    "unzstd": "zstd",
    "python3": "../usr/bin/python3.12",
    "python3.12": "../usr/bin/python3.12",
}
APPLETS = (
    "sh mount umount mkdir ln cat sed head tail tr awk sleep sync stty watchdog blockdev dd base64 gzip gunzip "
    "sha256sum stat cp mv rm printf reboot poweroff insmod rmmod lsmod readlink ls ip udhcpc date chown du "
    "env grep cut wc kill ps pidof dmesg chmod touch mktemp unxz timeout hexdump find sort uniq df free"
).split()
STDLIB_DROP = (
    "test",
    "idlelib",
    "tkinter",
    "turtledemo",
    "ensurepip",
    "lib2to3",
    "pydoc_data",
    "unittest",
    "config-3.12-aarch64-linux-gnu",
    "venv",
    "distutils",
)
PYTHON_SMOKE = """
import ctypes, os, sys, ssl, lzma
from pathlib import Path
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
AESGCM(bytes(32)).encrypt(bytes(12), b'', b'')
ctypes.CDLL('liblzfse.so.1')
assert Path('/opt/erhai/keys/aosp_testkey_rsa4096.pem').is_file(), 'missing /opt/erhai/keys/aosp_testkey_rsa4096.pem'
sys.path.insert(0, '/opt/erhai/elden/scripts/installer')
sys.path.insert(0, '/opt/erhai/elden/scripts')
import elden_fw_extract, elden_tablet_install, elden_on_device_engine, elden_setup_server, elden_gpt_carve, elden_sensor_pack
from multiboot import gpt_planner, menu_builder, boot_hook_elden, linux_packager
elden_on_device_engine.DeviceOps(elden_on_device_engine.EngineConfig()).check_assembly()
assert elden_on_device_engine.main(['--self-test']) == 0
assert elden_setup_server.main(['--self-test']) == 0
print('PYTHON_SMOKE_OK')
"""

PUBLIC_AOSP_TESTKEY_SHA1 = "2597c218aae470a130f61162feaae70afd97f011"
ALLOWED_PUBLIC_KEY_REL = "opt/erhai/keys/aosp_testkey_rsa4096.pem"
BUNDLED_AOSP_TESTKEY_REL = "keys/aosp_testkey_rsa4096.pem"


def _extract_rsa_ne_from_pem(pem_bytes: bytes) -> tuple[int, int] | None:
    """Pure-Python stdlib ASN.1 DER parser extracting (n, e) from PKCS#1 or PKCS#8 RSA PEM."""
    lines = [l.strip() for l in pem_bytes.decode("ascii", errors="ignore").splitlines() if l.strip() and not l.startswith("-----")]
    if not lines:
        return None
    der = base64.b64decode("".join(lines))

    def read_tlv(buf: bytes, off: int) -> tuple[int, bytes, int]:
        tag = buf[off]
        length = buf[off + 1]
        pos = off + 2
        if length & 0x80:
            nb = length & 0x7F
            length = int.from_bytes(buf[pos : pos + nb], "big")
            pos += nb
        return tag, buf[pos : pos + length], pos + length

    def parse_pkcs1(seq_body: bytes) -> tuple[int, int] | None:
        pos = 0
        ints = []
        while pos < len(seq_body) and len(ints) < 3:
            t, v, pos = read_tlv(seq_body, pos)
            if t != 0x02:
                return None
            ints.append(int.from_bytes(v, "big"))
        if len(ints) == 3 and ints[0] == 0 and ints[1].bit_length() == 4096:
            return ints[1], ints[2]
        return None

    tag, body, _ = read_tlv(der, 0)
    if tag != 0x30:
        return None
    direct = parse_pkcs1(body)
    if direct is not None:
        return direct
    # PKCS#8 PrivateKeyInfo: SEQUENCE { version INTEGER, alg SEQUENCE, privateKey OCTET STRING }
    pos = 0
    t0, _, pos = read_tlv(body, pos)
    t1, _, pos = read_tlv(body, pos)
    t2, octets, _ = read_tlv(body, pos)
    if t0 == 0x02 and t1 == 0x30 and t2 == 0x04:
        it, ibody, _ = read_tlv(octets, 0)
        if it == 0x30:
            return parse_pkcs1(ibody)
    return None


def verify_public_aosp_testkey_pem(pem_path: Path) -> bool:
    """Return True iff pem_path is the exact public AOSP RSA-4096 testkey (SHA-1 2597c218...)."""
    try:
        ne = _extract_rsa_ne_from_pem(pem_path.read_bytes())
        if not ne:
            return False
        n, e = ne
        if e != 65537 or n.bit_length() != 4096:
            return False
        n_bytes = n.to_bytes(512, "big")
        n0inv = (-pow(n, -1, 1 << 32)) & 0xFFFFFFFF
        rr = pow(1 << 4096, 2, n).to_bytes(512, "big")
        pk_blob = struct.pack(">II", 4096, n0inv) + n_bytes + rr
        return hashlib.sha1(pk_blob).hexdigest() == PUBLIC_AOSP_TESTKEY_SHA1
    except Exception:
        return False


def audit_novatek_module_pid_guard(ko_path: Path) -> list[str]:
    """Fail closed if novatek-nvt36xxx-spi.ko hardcodes single-batch PID 0x6097 (Pitfall #130).

    Newer TB322FC ZUXOS batches (e.g. 1.5.10.251 v07.01, PID 0x609f) fail with -ENODEV if
    nvt36xxx_check_firmware_info() compiles `mov w*, #0x6097` (`0x528c12e0..0x528c12ff`).
    """
    data = ko_path.read_bytes()
    hits = 0
    for off in range(0, len(data) - 3, 4):
        insn = struct.unpack_from("<I", data, off)[0]
        # ARM64 MOVZ (32-bit or 64-bit, hw=0) with imm16 == 0x6097
        if (insn & 0x7FE00000) == 0x52800000 and ((insn >> 5) & 0xFFFF) == 0x6097:
            hits += 1
    if hits:
        return [
            f"DRIVER_GUARD: {ko_path.name} contains {hits} ARM64 MOVZ #0x6097 instruction(s); "
            "remove hardcoded NVT_EXPECTED_PID 0x6097 check so multi-batch ZUXOS touch FW (e.g. 0x609f) works"
        ]
    return []


def resolve_aosp_testkey_path(aosp_testkey: Path | str | None, elden_repo: Path) -> Path:
    """Resolve explicit --aosp-testkey or default to the repo's bundled public AOSP testkey."""
    return Path(aosp_testkey) if aosp_testkey else (Path(elden_repo) / BUNDLED_AOSP_TESTKEY_REL)


def stage_public_aosp_testkey(root: Path, elden_repo: Path, aosp_testkey: Path | str | None = None) -> Path:
    """Stage the SHA-1-verified public AOSP RSA-4096 testkey into opt/erhai/keys/aosp_testkey_rsa4096.pem."""
    kp = resolve_aosp_testkey_path(aosp_testkey, elden_repo)
    if not kp.is_file() or not verify_public_aosp_testkey_pem(kp):
        raise ValueError(f"--aosp-testkey does not match public AOSP testkey SHA-1 {PUBLIC_AOSP_TESTKEY_SHA1}: {kp}")
    key_dst = root / ALLOWED_PUBLIC_KEY_REL
    key_dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(kp, key_dst)
    os.chmod(key_dst, 0o644)
    return key_dst


def audit_initramfs_compliance(root: Path, *, require_public_aosp_testkey: bool = False) -> list[str]:
    """Fail-closed compliance & privacy audit over the staged initramfs tree."""
    errors: list[str] = []
    if require_public_aosp_testkey:
        key_p = root / ALLOWED_PUBLIC_KEY_REL
        if not key_p.is_file() or not verify_public_aosp_testkey_pem(key_p):
            errors.append(
                f"MISSING_KEY: required public AOSP testkey missing or invalid at {ALLOWED_PUBLIC_KEY_REL} "
                f"(expected SHA-1 {PUBLIC_AOSP_TESTKEY_SHA1})"
            )
    nvt_ko = root / "lib/modules/novatek-nvt36xxx-spi.ko"
    if nvt_ko.is_file():
        errors.extend(audit_novatek_module_pid_guard(nvt_ko))
    for p in sorted(root.rglob("*")):
        if p.is_symlink() or not p.is_file():
            continue
        rel = p.relative_to(root).as_posix()
        low = rel.lower()
        for bad in BANNED_NAME_SUBSTRINGS:
            if bad in low:
                # Allow open-source Python helper scripts whose filenames discuss kernelcache/kernelcollection
                if bad in ("kernelcache", "kernelcollection") and p.suffix.lower() in (".py", ".md", ".txt"):
                    continue
                # Allow ONLY the exact public AOSP testkey at opt/erhai/keys/aosp_testkey_rsa4096.pem
                if bad == "testkey_rsa" and rel == ALLOWED_PUBLIC_KEY_REL and verify_public_aosp_testkey_pem(p):
                    continue
                errors.append(f"COMPLIANCE: banned proprietary/secret file in initramfs: {rel} (matched '{bad}')")
        if p.suffix.lower() in BANNED_SUFFIXES:
            errors.append(f"COMPLIANCE: banned binary suffix in initramfs: {rel}")
        if low.startswith("lib/firmware/") and p.stat().st_size > 0:
            errors.append(f"COMPLIANCE: /lib/firmware must be empty in zero-FW installer.img: {rel}")
        # Privacy check on text scripts/configs under /opt/erhai/elden and /etc
        if rel.startswith(("opt/erhai/elden/", "etc/", "init")) and p.stat().st_size < 512_000:
            txt = p.read_text(encoding="utf-8", errors="ignore")
            m = PRIVACY_RE.search(txt)
            if m:
                errors.append(f"PRIVACY: personal path '{m.group(0)}' leaked in {rel}")
    return errors


def generate_elden_init_script(session_seconds: int = 1800) -> str:
    """Generate TB322FC zero-proprietary-firmware `/init` script."""
    return f"""#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Lenovo Legion Y700 Gen 4 (TB322FC / elden) zero-proprietary-firmware RAM installer /init
export PATH=/bin:/usr/bin:/usr/sbin:/sbin LC_ALL=C.UTF-8 HOME=/run
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
mount -t pstore pstore /sys/fs/pstore 2>/dev/null || :
mkdir -p /run /tmp /dev/shm /sys/kernel/config /dev/disk/by-partlabel /lib/firmware /run/erhai /run/elden-fw
mount -t tmpfs tmpfs /run
mount -t tmpfs tmpfs /tmp
mount -t tmpfs tmpfs /dev/shm
mount -t tmpfs tmpfs /lib/firmware
mkdir -p /run/erhai /run/elden-fw
exec </dev/console >/dev/console 2>&1
. /etc/installer-board

echo "[elden-init] Lenovo Legion Y700 Gen 4 (TB322FC) RAM installer starting..."
installer-mark
(
    while sleep 10; do
        read -r up _ </proc/uptime; read -r last </run/installer-active || last=
        [ -e /run/elden-installer-busy ] || [ -e /run/installer-hold ] || [ -z "$last" ] || [ "$((${{up%.*}} - last))" -lt "$SESSION_SECONDS" ] || break
    done
    sync
    if [ -e /run/installer-host ] || ! pidof erhai-installer-ui >/dev/null; then
        reboot-bootloader
    fi
    reboot -f
) &

for wd in /sys/class/watchdog/watchdog*; do
    [ -f "$wd/identity" ] || continue
    if [ "$(cat "$wd/identity")" = 'Gunyah Watchdog' ]; then
        watchdog -T 30 -t 5 "/dev/${{wd##*/}}"
    fi
done

if grep -q 'androidboot\\.' /proc/cmdline; then
    cat /proc/cmdline >/run/erhai/abl-cmdline
else
    tr -d '\\000' </proc/device-tree/chosen/erhai,abl-bootargs >/run/erhai/abl-cmdline 2>/dev/null || :
fi

# Wait for UFS storage (sda + sde) and USB controller
i=0
until [ -b "$DISK" ] && [ -e /sys/class/udc/* ]; do
    i=$((i+1)); [ "$i" -lt 60 ] || break
    sleep 1
done

for entry in /sys/class/block/*/uevent; do
    name=$(sed -n 's/^PARTNAME=//p' "$entry")
    dev=$(sed -n 's/^DEVNAME=//p' "$entry")
    [ -z "$name" ] || ln -sf "/dev/$dev" "/dev/disk/by-partlabel/$name"
done

# Lock LUN0 read-only until an explicit confirmed write transaction
[ -b "$DISK" ] && blockdev --setro "$DISK"

# Load socinfo early (zero /lib/firmware dependency) so /sys/devices/soc0 is live for erhai-sensors.pack
if [ -f /lib/modules/socinfo.ko ]; then
    insmod /lib/modules/socinfo.ko 2>/run/erhai/mod-socinfo.ko.err || echo "[elden-init] insmod socinfo.ko rc=$?"
fi

# Stage 1: Detect active A/B slot (_a or _b) and extract tablet's OWN stock firmware + erhai-sensors.pack strictly read-only
SLOT=$(python3 /opt/erhai/elden/scripts/installer/elden_on_device_engine.py --detect-slot)
if [ "$SLOT" = "a" ] || [ "$SLOT" = "b" ]; then
    export ELDEN_INSTALLER_SLOT="$SLOT"
    echo "[elden-init] Active slot=_${{SLOT}}; extracting local TB322FC stock firmware & sensors pack (read-only)..."
    python3 /opt/erhai/elden/scripts/installer/elden_fw_extract.py \\
        --config /opt/erhai/elden/config/elden_config.toml \\
        --slot "$SLOT" \\
        --super-dev /dev/disk/by-partlabel/super \\
        --modem-dev "/dev/disk/by-partlabel/modem_${{SLOT}}" \\
        --persist-dev /dev/disk/by-partlabel/persist \\
        --soc0-dir /sys/devices/soc0 \\
        --macos-out /run/elden-fw \\
        --linux-fw-out /lib/firmware \\
        --report-json /run/erhai/fw-extract.json >/run/erhai/fw-extract.log 2>&1 || \\
        echo "[elden-init] WARN: stock firmware auto-extraction incomplete (see /run/erhai/fw-extract.log)"

else
    echo "[elden-init] Cannot determine active slot, skipping firmware extraction" >&2
fi

# Stage 2: Load firmware-dependent kernel modules AFTER /lib/firmware is populated
for ko in apfs.ko pci-pwrctrl-pwrseq.ko novatek-nvt36xxx-spi.ko ath.ko ath12k.ko ath12k_wifi7.ko; do
    if [ -f "/lib/modules/$ko" ]; then
        insmod "/lib/modules/$ko" 2>/run/erhai/mod-$ko.err || echo "[elden-init] insmod $ko rc=$?"
    fi
done

# Kick ADSP remoteproc if adsp.mdt was staged (enables live battery % via qcom_battmgr)
if [ -f /lib/firmware/qcom/sm8750/adsp.mdt ]; then
    for rp in /sys/class/remoteproc/remoteproc*; do
        [ -f "$rp/firmware" ] || continue
        case "$(cat "$rp/firmware" 2>/dev/null)" in
            *adsp*) echo start >"$rp/state" 2>/dev/null || : ;;
        esac
    done
fi

# WCN7851 PEACH PCIe bind retry (matches elden-linux ath12k-rescan workaround)
if [ -d /sys/bus/pci/drivers/ath12k_pci ]; then
    sleep 1
    echo 1 >/sys/bus/pci/rescan 2>/dev/null || :
fi

# Stage 3: Set performance CPU governor for snappy UI, raise backlight, launch TB322FC FreeType UI
for gov in /sys/devices/system/cpu/cpufreq/policy*/scaling_governor; do
    [ -w "$gov" ] && echo performance >"$gov" 2>/dev/null || :
done
for bl in /sys/class/backlight/*/brightness; do
    [ -w "$bl" ] && echo 2600 >"$bl" 2>/dev/null || :
done
if [ -f /opt/erhai/elden/scripts/installer/elden_setup_server.py ]; then
    python3 /opt/erhai/elden/scripts/installer/elden_setup_server.py \\
        --font /opt/erhai/ui/NotoSansCJKsc-Regular.otf </dev/null >/run/erhai/setup.log 2>&1 &
fi

# Stage 4: USB Gadget ACM (/dev/ttyGS0 framed host installer / debug channel)
mount -t configfs configfs /sys/kernel/config 2>/dev/null || :
g=/sys/kernel/config/usb_gadget/erhai-installer
mkdir -p "$g"
echo "$USB_VENDOR" >"$g/idVendor"
echo "$USB_PRODUCT" >"$g/idProduct"
mkdir -p "$g/strings/0x409" "$g/configs/c.1/strings/0x409"
serial=$(tr ' ' '\\n' </run/erhai/abl-cmdline | sed -n 's/^\\(oplusboot.serialno\\|androidboot.serialno\\)=//p' | head -n 1)
echo "${{serial:-ELDEN-INST}}" >"$g/strings/0x409/serialnumber"
echo 'Legion Y700 Gen 4 macOS Installer' >"$g/strings/0x409/product"
echo 'Linux USB gadget' >"$g/strings/0x409/manufacturer"
echo 'Installer ACM' >"$g/configs/c.1/strings/0x409/configuration"
echo 100 >"$g/configs/c.1/MaxPower"
mkdir -p "$g/functions/acm.GS0"
ln -sf "$g/functions/acm.GS0" "$g/configs/c.1/acm.GS0"

i=0
until [ -e /sys/class/typec/port0-partner ] || [ "$i" -ge 10 ]; do
    i=$((i+1)); sleep 1
done
set -- /sys/class/udc/*
[ -e "$1" ] && echo "${{1##*/}}" >"$g/UDC" 2>/dev/null || :

while :; do
    if [ -c /dev/ttyGS0 ]; then
        {{ stty raw -echo; installer-server; }} </dev/ttyGS0 >/dev/ttyGS0 2>&1
    fi
    sleep 1
done
"""


def adapt_ui_sources_for_elden(src_ui_dir: Path, dst_ui_dir: Path) -> None:
    """Copy upstream boot/installer/ui and adapt geometry (3040x1904) + Lenovo TB322FC branding."""
    if dst_ui_dir.exists():
        shutil.rmtree(dst_ui_dir)
    shutil.copytree(src_ui_dir, dst_ui_dir)

    main_c = dst_ui_dir / "main.c"
    mc = main_c.read_text(encoding="utf-8")
    mc = mc.replace("#define SCREEN_W 3392", "#define SCREEN_W 3040")
    mc = mc.replace("#define SCREEN_H 2400", "#define SCREEN_H 1904")
    main_c.write_text(mc, encoding="utf-8")

    ui_c = dst_ui_dir / "ui.c"
    uc = ui_c.read_text(encoding="utf-8")
    replacements = [
        # Canvas & margin (3392x2400 -> 3040x1904 landscape)
        ("#define W 3392", "#define W 3040"),
        ("#define H 2400", "#define H 1904"),
        ("#define M 200", "#define M 120"),
        # Lenovo Legion Y700 Gen 4 branding & URLs
        (
            '#define REPO_URL "github.com/yzddmr6/onepluspad-2pro-macos"',
            '#define REPO_URL "github.com/chenyuhao0628/legion-y700-gen4-macos"',
        ),
        (
            '#define LINUX_URL "github.com/yzddmr6/onepluspad-2pro-mainline"',
            '#define LINUX_URL "github.com/xiaquwan1001/lenovo-legion-y700-gen4-tb322fc-elden-linux"',
        ),
        (
            '[S_HEADER] = { "一加平板 2 Pro · macOS 安装", "OnePlus Pad 2 Pro · macOS Installer" },',
            '[S_HEADER] = { "联想拯救者 Y700 四代 · macOS 安装", "Lenovo Legion Y700 Gen 4 · macOS Installer" },',
        ),
        (
            '[S_PRODUCT] = { "一加平板 2 Pro", "OnePlus Pad 2 Pro" },',
            '[S_PRODUCT] = { "联想拯救者 Y700 四代", "Lenovo Legion Y700 Gen 4" },',
        ),
        (
            '[S_LINUX_LATER] = { "Ubuntu：预留分区，之后用一加 Linux 项目安装\\n" LINUX_URL,\n                        "Ubuntu: partitions reserved; install it later with the OnePlus Linux project\\n" LINUX_URL },',
            '[S_LINUX_LATER] = { "Ubuntu：预留分区，之后用联想 Y700 四代 Linux 项目安装\\n" LINUX_URL,\n                        "Ubuntu: partitions reserved; install it later with the Legion Y700 Gen 4 Linux project\\n" LINUX_URL },',
        ),
        # Welcome screen sizing
        ("lv_obj_t *row = box(card, 0, 0, 1112, 128, -1, -1, 0, 0);", "lv_obj_t *row = box(card, 0, 0, 1000, 108, -1, -1, 0, 0);"),
        ("text(left, T(S_HERO), F128, C_FG, 1560);", "text(left, T(S_HERO), F128, C_FG, 1380);"),
        ("text(left, T(S_MAINTAIN), F128, C_FG, 1560);", "text(left, T(S_MAINTAIN), F128, C_FG, 1380);"),
        ("lv_obj_t *card = box(left, 0, 0, 1500, 190, C_IDLE, C_BDR, 2, 24);", "lv_obj_t *card = box(left, 0, 0, 1340, 160, C_IDLE, C_BDR, 2, 24);"),
        ("lv_obj_t *card = box(root, 0, 0, 1192, LV_SIZE_CONTENT, C_IDLE, C_BDR, 2, 32);", "lv_obj_t *card = box(root, 0, 0, 1080, LV_SIZE_CONTENT, C_IDLE, C_BDR, 2, 32);"),
        ("hline(card, 1112);", "hline(card, 1000);"),
        # Layouts screen (fits cleanly within H=1904 with header & footer breathing room)
        ("lv_obj_set_pos(l, M, 200);", "lv_obj_set_pos(l, M, 160);"),
        ("int cw = 1460, ch = 520;", "int cw = 1360, ch = 410;"),
        (
            "lv_obj_t *card = box(root, M + (i % 2) * (cw + 72), 400 + (i / 2) * (ch + 56), cw, ch,",
            "lv_obj_t *card = box(root, M + (i % 2) * (cw + 64), 296 + (i / 2) * (ch + 36), cw, ch,",
        ),
        ("lv_obj_set_pos(l, 64, 56);", "lv_obj_set_pos(l, 56, 38);"),
        ("lv_obj_set_pos(l, 64, 170);", "lv_obj_set_pos(l, 56, 132);"),
        ("lv_obj_set_pos(l, M, 1580);", "lv_obj_set_pos(l, M, 1210);"),
        ("lv_obj_set_pos(row, M, 1660);", "lv_obj_set_pos(row, M, 1280);"),
        ("lv_obj_t *chip = box(row, 0, 0, LV_SIZE_CONTENT, 128,", "lv_obj_t *chip = box(row, 0, 0, LV_SIZE_CONTENT, 104,"),
        ("lv_obj_set_pos(bk, M, 1990);", "lv_obj_set_pos(bk, M, 1620);"),
        ("lv_obj_set_pos(go, W - M - 560, 1990);", "lv_obj_set_pos(go, W - M - 560, 1620);"),
        # Text field height & padding (compact for H=1904)
        ("lv_obj_set_size(t, w, 140);", "lv_obj_set_size(t, w, 110);"),
        ("lv_obj_set_style_pad_ver(t, 36, 0);", "lv_obj_set_style_pad_ver(t, 22, 0);"),
        # Wi-Fi screen + virtual keyboard (1004 + 736 = 1740, well clear of bottom footer)
        ("lv_obj_set_pos(l, M, 190);", "lv_obj_set_pos(l, M, 158);"),
        ("lv_obj_set_pos(l, M, 330);", "lv_obj_set_pos(l, M, 272);"),
        ("lv_obj_set_pos(scan, M + 1500 - 300, 200);", "lv_obj_set_pos(scan, M + 1360 - 300, 158);"),
        ("lv_obj_t *list = box(root, M, 450, 1500, 760, C_IDLE, C_BDR, 2, 28);", "lv_obj_t *list = box(root, M, 356, 1360, 608, C_IDLE, C_BDR, 2, 28);"),
        ("lv_obj_t *row = box(list, 0, 0, 1464, 128,", "lv_obj_t *row = box(list, 0, 0, 1324, 104,"),
        ("lv_obj_set_width(l, 1080);", "lv_obj_set_width(l, 940);"),
        ("int rx = 1820, rw = W - M - rx;", "int rx = 1600, rw = W - M - rx;"),
        ("lv_obj_set_pos(l, rx, 200);", "lv_obj_set_pos(l, rx, 158);"),
        ("lv_obj_set_pos(l, rx, 260);", "lv_obj_set_pos(l, rx, 214);"),
        ("lv_obj_set_pos(l, rx, 400);", "lv_obj_set_pos(l, rx, 318);"),
        ("ta = field(rx, 470, rw - 300, psk, !typing_proxy);", "ta = field(rx, 372, rw - 300, psk, !typing_proxy);"),
        ("lv_obj_t *show = button(root, 276, 140, T(psk_shown ? S_HIDE : S_SHOW), 0, on_show, NULL);", "lv_obj_t *show = button(root, 276, 110, T(psk_shown ? S_HIDE : S_SHOW), 0, on_show, NULL);"),
        ("lv_obj_set_pos(show, W - M - 276, 470);", "lv_obj_set_pos(show, W - M - 276, 372);"),
        ("lv_obj_set_pos(l, rx, 650);", "lv_obj_set_pos(l, rx, 508);"),
        ("proxy_ta = field(rx, 720, rw, proxy, typing_proxy);", "proxy_ta = field(rx, 562, rw, proxy, typing_proxy);"),
        ("lv_obj_t *go = button(root, rw, 150, T(S_CONNECT), 1, on_connect, NULL);", "lv_obj_t *go = button(root, rw, 120, T(S_CONNECT), 1, on_connect, NULL);"),
        ("lv_obj_set_pos(go, rx, 910);", "lv_obj_set_pos(go, rx, 712);"),
        ("lv_obj_set_pos(l, rx, 1100);", "lv_obj_set_pos(l, rx, 858);"),
        ("lv_obj_set_pos(kb, M, 1250);", "lv_obj_set_pos(kb, M, 1004);"),
        ("lv_obj_set_size(kb, W - 2 * M, 960);", "lv_obj_set_size(kb, W - 2 * M, 736);"),
        # Account screen (above keyboard at y=1004)
        ("int right = 1820, width = W - M - right;", "int right = 1600, width = W - M - right;"),
        ('lv_obj_set_pos(text(root, T(S_ACCOUNT), F96, C_FG, 0), M, 200);', 'lv_obj_set_pos(text(root, T(S_ACCOUNT), F96, C_FG, 0), M, 160);'),
        ('lv_obj_set_pos(text(root, "erhai / yzddmr6", F64, C_FG, 0), M, 480);', 'lv_obj_set_pos(text(root, "erhai / yzddmr6", F64, C_FG, 0), M, 330);'),
        ("lv_obj_set_pos(text(root, T(S_PUBLIC), F44, C_AMBER, 1400), M, 590);", "lv_obj_set_pos(text(root, T(S_PUBLIC), F44, C_AMBER, 1340), M, 420);"),
        ('lv_obj_set_pos(button(root, 800, 140, T(S_DEFAULT), 0, on_action, "default_account"), M, 760);', 'lv_obj_set_pos(button(root, 760, 120, T(S_DEFAULT), 0, on_action, "default_account"), M, 570);'),
        ('lv_obj_set_pos(button(root, 360, 140, T(S_BACK), 0, on_action, "back"), M, 990);', 'lv_obj_set_pos(button(root, 360, 120, T(S_BACK), 0, on_action, "back"), M, 780);'),
        ("username = field(right, 200, width, NULL, 1);", "username = field(right, 160, width, NULL, 1);"),
        ("password = field(right, 400, width, NULL, 0);", "password = field(right, 304, width, NULL, 0);"),
        ("repeat_password = field(right, 600, width, NULL, 0);", "repeat_password = field(right, 448, width, NULL, 0);"),
        ("F44, C_AMBER, width), right, 780);", "F44, C_AMBER, width), right, 580);"),
        ("lv_obj_set_pos(button(root, width, 140, T(S_CONTINUE), 1, on_account, NULL), right, 990);", "lv_obj_set_pos(button(root, width, 120, T(S_CONTINUE), 1, on_account, NULL), right, 780);"),
        # Confirm, Progress, Done, Error refinements
        ("lv_obj_t *card = box(root, 0, 0, 1900, LV_SIZE_CONTENT, C_IDLE, C_BDR, 2, 40);", "lv_obj_t *card = box(root, 0, 0, 1800, LV_SIZE_CONTENT, C_IDLE, C_BDR, 2, 40);"),
        ("lv_obj_set_style_pad_all(card, 96, 0);", "lv_obj_set_style_pad_all(card, 64, 0);"),
        ("lv_obj_t *row = box(card, 0, 0, 1708, 150, -1, -1, 0, 0);", "lv_obj_t *row = box(card, 0, 0, 1672, 136, -1, -1, 0, 0);"),
        ("lv_obj_set_size(pg_bar, 1400, 24);", "lv_obj_set_size(pg_bar, 1300, 24);"),
        ("lv_obj_t *hint = box(left, 0, 0, 1400, LV_SIZE_CONTENT, -1, C_AMBER, 2, 24);", "lv_obj_t *hint = box(left, 0, 0, 1300, LV_SIZE_CONTENT, -1, C_AMBER, 2, 24);"),
        ("text(hint, T(S_CHARGER), F44, C_AMBER, 1316);", "text(hint, T(S_CHARGER), F44, C_AMBER, 1216);"),
        ("lv_obj_set_width(l, 2400);", "lv_obj_set_width(l, 2200);"),
        ("text(col, T(S_LINUX_LATER), F44, C_MUTED, 2400);", "text(col, T(S_LINUX_LATER), F44, C_MUTED, 2200);"),
        ("text(col, T(S_UNMARKED), F44, C_AMBER, 2400);", "text(col, T(S_UNMARKED), F44, C_AMBER, 2200);"),
    ]
    for old, new in replacements:
        if old in uc:
            uc = uc.replace(old, new)
    ui_c.write_text(uc, encoding="utf-8")


def patch_erhai_net_clock_sync(erhai_net_path: Path) -> None:
    """Upgrade upstream erhai-net set_clock() to use Elden's multi-source SNTP + HTTP Date sync."""
    txt = erhai_net_path.read_text(encoding="utf-8")
    replacement = (
        "def set_clock():\n"
        "    \"\"\"Sync CLOCK_REALTIME via Elden multi-source SNTP + plain-HTTP Date helper.\"\"\"\n"
        "    import os\n"
        "    if os.environ.get('ELDEN_SETUP_MANAGES_CLOCK'):\n"
        "        return\n"
        "    _inst_dir = '/opt/erhai/elden/scripts/installer'\n"
        "    if _inst_dir not in sys.path:\n"
        "        sys.path.insert(0, _inst_dir)\n"
        "    import elden_tablet_install as _ti\n"
        "    return _ti.sync_system_clock(force=True).get('ok')\n\n"
    )
    patched, count = re.subn(r"def set_clock\(\):[\s\S]*?(?=\ndef main\(\):)", replacement, txt, count=1)
    if count != 1:
        raise RuntimeError(f"Failed to patch set_clock() in {erhai_net_path}")
    erhai_net_path.write_text(patched, encoding="utf-8")


def write_newc_cpio(root: Path, out_cpio: Path) -> None:
    """Deterministic POSIX SVR4 newc cpio writer (uid=0, gid=0, mtime=0)."""
    inode = 1
    with out_cpio.open("wb") as out:
        def emit(name: str, mode: int, data: bytes, nlink: int = 1) -> None:
            nonlocal inode
            raw_name = name.encode("utf-8") + b"\x00"
            hdr = (
                f"070701{inode:08x}{mode:08x}{0:08x}{0:08x}{nlink:08x}{0:08x}"
                f"{len(data):08x}{0:08x}{0:08x}{0:08x}{0:08x}{len(raw_name):08x}{0:08x}"
            ).encode("ascii")
            out.write(hdr)
            out.write(raw_name)
            pad = (-len(hdr) - len(raw_name)) % 4
            if pad:
                out.write(b"\x00" * pad)
            if data:
                out.write(data)
                dpad = (-len(data)) % 4
                if dpad:
                    out.write(b"\x00" * dpad)
            inode += 1

        for path in sorted(root.rglob("*")):
            rel = path.relative_to(root).as_posix()
            st = path.lstat()
            if path.is_symlink():
                emit(rel, 0o120777, os.readlink(path).encode("utf-8"))
            elif path.is_dir():
                emit(rel, 0o040000 | (st.st_mode & 0o777), b"", nlink=2)
            elif path.is_file():
                emit(rel, 0o100000 | (st.st_mode & 0o777), path.read_bytes())
        emit("TRAILER!!!", 0, b"")


def write_gki_v4_boot(kernel_image: bytes) -> bytes:
    """Pack deterministic TB322FC GKI v4 boot image (header_version=4, header_size=1584, ramdisk_size=0).

    Matches Pitfall #70 (TB322FC locked-BL ABL requires GKI v4 with uncompressed ARM64 Image
    carrying embedded initramfs + embedded sm8750-lenovo-elden.dtb).
    """
    pg = 4096
    if len(kernel_image) < 64 or kernel_image[56:60] != b"ARMd":
        raise ValueError("GKI v4 kernel payload must be an uncompressed ARM64 Image ('ARMd' magic @ +0x38)")
    hdr = bytearray(pg)
    struct.pack_into(
        "<8sIIII16sI",
        hdr,
        0,
        b"ANDROID!",
        len(kernel_image),
        0,     # ramdisk_size (initramfs embedded inside kernel Image)
        0,     # os_version
        1584,  # GKI v4 header_size
        b"\x00" * 16,
        4,     # header_version = 4
    )
    pad = (-len(kernel_image)) % pg
    return bytes(hdr) + kernel_image + (b"\x00" * pad)


def write_v2_boot(kernel_gz: bytes, ramdisk: bytes, dtb: bytes, cmdline: bytes) -> bytes:
    """Pack deterministic Android bootimg v2 (4096 B pages, TB322FC load offsets)."""
    pg = 4096
    hdr = bytearray(pg)
    hdr[0:8] = b"ANDROID!"
    # kernel_size, kernel_addr, ramdisk_size, ramdisk_addr, second_size, second_addr, tags_addr, page_size, header_version
    struct.pack_into(
        "<9I",
        hdr,
        8,
        len(kernel_gz),
        0x00008000,
        len(ramdisk),
        0x01000000,
        0,
        0x00F00000,
        0x00000100,
        pg,
        2,
    )
    # os_version: Android 15.0.0 / 2025-12 -> ((15 << 14) << 11) | ((2025-2000)<<4 | 12)
    os_ver = ((15 << 14) << 11) | (((2025 - 2000) << 4) | 12)
    struct.pack_into("<I", hdr, 44, os_ver)
    if len(cmdline) >= 512:
        raise ValueError(f"cmdline too long ({len(cmdline)} B >= 512 B)")
    hdr[64 : 64 + len(cmdline)] = cmdline
    struct.pack_into("<I", hdr, 1644, 1660)  # v2 header_size
    struct.pack_into("<I", hdr, 1648, len(dtb))
    struct.pack_into("<Q", hdr, 1652, 0x01F00000)

    def pad(blob: bytes) -> bytes:
        rem = len(blob) % pg
        return blob if rem == 0 else blob + b"\x00" * (pg - rem)

    return bytes(hdr) + pad(kernel_gz) + pad(ramdisk) + pad(dtb)


def stage_installer_modules(root: Path, elden_repo: Path) -> None:
    """Copy the installer entry points with their sibling Python modules."""
    dest = root / "opt/erhai/elden/scripts/installer"
    dest.mkdir(parents=True, exist_ok=True)
    shutil.copy2(elden_repo / "scripts/elden_boot_image.py", dest.parent / "elden_boot_image.py")
    for path in (elden_repo / "scripts/installer").glob("elden_*.py"):
        shutil.copy2(path, dest / path.name)


def stage_assembly_sources(root: Path, up_repo: Path, elden_repo: Path) -> None:
    # Minimal upstream pure-Python assembly scripts (no firmware/vendor!)
    for rel in (
        "VERSION",
        "NOTICE",
        "LICENSE",
        "LICENSES",
        "tools/board.py",
        "pins",
        "boot/adt",
        "boot/darwin/shim.c",
        "boot/menu/config.py",
        "drivers/soc/usb/host/tooling/k27/xhci-abi.py",
        "image",
        "tools/build-support",
        "tools/installer",
        "tools/boot-hook.py",
        "tools/boot-build-diagnostics.py",
        "tools/project_identity.py",
        "tools/erhai-memory.py",
        "tools/fetch-inputs.py",
        "tools/apple_aea.py",
        "tools/boot-build-kc.py",
        "kernel/config/desktop-kc-keep.txt",
        "userland/firmware-loader/org.unixnu.adreno-firmware.plist",
    ):
        src = up_repo / rel
        dst = root / "opt/erhai/src" / rel
        if src.is_dir():
            shutil.copytree(
                src,
                dst,
                ignore=shutil.ignore_patterns("__pycache__", "tests", "*.pyc", "vendor"),
                dirs_exist_ok=True,
            )
        else:
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)
    # collection.load_copyrights() needs local descriptors and the imported-tree exclusions.
    for src in (up_repo / "drivers").rglob("*"):
        if src.name not in ("ORIGIN.toml", "LICENSE", "NOTICE", "NOTICE.md") and src.suffix != ".json":
            continue
        if src.is_file():
            dst = root / "opt/erhai/src" / src.relative_to(up_repo)
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(src, dst)
    # Mirror boards/elden into /opt/erhai/src/boards/elden too
    shutil.copytree(elden_repo / "boards/elden", root / "opt/erhai/src/boards/elden", dirs_exist_ok=True)
    # Fail-closed guard: staged /opt/erhai/src MUST carry the Elden system_disk + tablet metadata patches
    sd_p = root / "opt/erhai/src/image/system_disk.py"
    tb_p = root / "opt/erhai/src/tools/build-support/tablet.py"
    sd_txt = sd_p.read_text(encoding="utf-8", errors="ignore") if sd_p.is_file() else ""
    tb_txt = tb_p.read_text(encoding="utf-8", errors="ignore") if tb_p.is_file() else ""
    if "def write_metadata(" not in sd_txt or "def clear_store_header(" not in tb_txt:
        raise RuntimeError(
            "Upstream tree passed to --up-repo is UNPATCHED (missing Elden write_metadata / clear_store_header). "
            "Apply patches/v1.0.0-elden to --up-repo before building elden-installer.img!"
        )


def build_in_container(work: Path, up_repo: Path, elden_repo: Path, options: dict) -> None:
    """Container-side stage: extract Ubuntu sysroot, cross-build arm64 tools/UI, smoke-test under qemu, pack."""
    deb_extract = runpy.run_path(str(up_repo / "tools/build-support/deb_extract.py"))["extract"]
    lock1 = tomllib.loads((up_repo / "pins/installer.lock.toml").read_text())
    lock2 = tomllib.loads((up_repo / "pins/installer-ui.lock.toml").read_text())
    inputs = work / "inputs"

    sysroot = work / "sysroot"
    build_sysroot = work / "build-sysroot"
    tools = work / "tools"
    ui_sysroot = work / "ui-sysroot"
    for d in (sysroot, build_sysroot, tools, ui_sysroot):
        if d.exists():
            shutil.rmtree(d)
        d.mkdir(parents=True)

    for deb in lock1["deb"]:
        deb_extract(inputs / deb["filename"], sysroot)
    for deb in lock1["build"]:
        deb_extract(inputs / deb["filename"], build_sysroot)
    for tool in lock1["tool"]:
        deb_extract(inputs / tool["filename"], tools)
    for deb in lock2["deb"]:
        deb_extract(inputs / deb["filename"], ui_sysroot)
    ft_deb_dir = inputs / "freetype-debs"
    if not ft_deb_dir.is_dir() or not list(ft_deb_dir.glob("libfreetype6_*.deb")):
        raise FileNotFoundError(
            f"Missing Noble arm64 FreeType debs under {ft_deb_dir} "
            "(libfreetype6, libfreetype-dev, libpng16-16t64, libbrotli1)"
        )
    for ft_deb in sorted(ft_deb_dir.glob("*.deb")):
        deb_extract(ft_deb, ui_sysroot)
        if "-dev_" not in ft_deb.name:
            deb_extract(ft_deb, sysroot)
    for extra_deb in (
        sorted(inputs.glob("libc6_*.deb"))
        + sorted(inputs.glob("libgcc-s1_*.deb"))
        + sorted(inputs.glob("libbz2-1.0_*.deb"))
        + sorted(inputs.glob("zlib1g_*.deb"))
    ):
        deb_extract(extra_deb, ui_sysroot)
    if not (ui_sysroot / "lib").exists() and (ui_sysroot / "usr/lib").is_dir():
        (ui_sysroot / "lib").symlink_to("usr/lib")
    elif (ui_sysroot / "lib").is_dir() and not (ui_sysroot / "lib/aarch64-linux-gnu").exists():
        (ui_sysroot / "lib/aarch64-linux-gnu").symlink_to("../usr/lib/aarch64-linux-gnu")

    root = work / "initramfs-root"
    if root.exists():
        shutil.rmtree(root)
    for d in (
        "bin",
        "dev",
        "etc/ssl/certs",
        "lib/aarch64-linux-gnu",
        "lib/firmware",
        "lib/modules",
        "opt/erhai/bin",
        "opt/erhai/elden/scripts/installer",
        "opt/erhai/elden/config",
        "opt/erhai/elden/boards/elden",
        "opt/erhai/ui",
        "proc",
        "run",
        "sys",
        "tmp",
        "usr/bin",
        "usr/lib/ssl",
        "usr/sbin",
    ):
        (root / d).mkdir(parents=True, exist_ok=True)
    (root / "usr/lib/aarch64-linux-gnu").symlink_to("../../lib/aarch64-linux-gnu")

    # 1. BusyBox + applets + /usr/bin/env
    bb_src = sysroot / "usr/bin/busybox"
    if not bb_src.exists():
        bb_src = sysroot / "bin/busybox"
    shutil.copy2(bb_src, root / "bin/busybox")
    os.chmod(root / "bin/busybox", 0o755)
    for applet in APPLETS:
        dst = root / "bin" / applet
        if not dst.exists():
            dst.symlink_to("busybox")
    (root / "usr/bin/env").symlink_to("../../bin/busybox")

    # 2. Programs + shared libs
    for rel, alias in PROGRAMS.items():
        src = sysroot / rel
        if not src.exists():
            raise FileNotFoundError(f"Missing program in Ubuntu sysroot: {rel}")
        dst = root / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)
        link = root / "bin" / alias
        if not link.exists():
            link.symlink_to(os.path.relpath(dst, root / "bin"))
    for alias, target in LINKS.items():
        link = root / "bin" / alias
        if not link.exists():
            link.symlink_to(target)

    # Copy all aarch64 shared libraries + OpenSSL legacy provider + dynamic linker
    for libdir in ("lib/aarch64-linux-gnu", "usr/lib/aarch64-linux-gnu"):
        sdir = sysroot / libdir
        if not sdir.is_dir():
            continue
        for item in sorted(sdir.glob("*.so*")):
            target_path = root / "lib/aarch64-linux-gnu" / item.name
            if target_path.exists() or target_path.is_symlink():
                continue
            if item.is_symlink():
                target_path.symlink_to(os.readlink(item))
            elif item.is_file():
                shutil.copyfile(item, target_path)
                target_path.chmod(0o755 if item.name.startswith("ld-linux") else 0o644)
    ossl_src = sysroot / "usr/lib/aarch64-linux-gnu/ossl-modules"
    if ossl_src.is_dir():
        shutil.copytree(ossl_src, root / "lib/aarch64-linux-gnu/ossl-modules", dirs_exist_ok=True)
    (root / "lib/ld-linux-aarch64.so.1").symlink_to("aarch64-linux-gnu/ld-linux-aarch64.so.1")

    # 3. Python 3.12 + stdlib + dist-packages + Mozilla CA bundle + /etc essentials
    shutil.copy2(sysroot / "usr/bin/python3.12", root / "usr/bin/python3.12")
    shutil.copytree(
        sysroot / "usr/lib/python3.12",
        root / "usr/lib/python3.12",
        symlinks=True,
        ignore=shutil.ignore_patterns("__pycache__", *STDLIB_DROP),
    )
    shutil.copytree(
        sysroot / "usr/lib/python3/dist-packages",
        root / "usr/lib/python3/dist-packages",
        symlinks=True,
        ignore=shutil.ignore_patterns("__pycache__"),
    )
    certs = sorted((sysroot / "usr/share/ca-certificates/mozilla").glob("*.crt"))
    (root / "etc/ssl/certs/ca-certificates.crt").write_bytes(
        b"".join(c.read_bytes().rstrip(b"\n") + b"\n" for c in certs)
    )
    (root / "usr/lib/ssl/cert.pem").symlink_to("/etc/ssl/certs/ca-certificates.crt")
    (root / "usr/lib/ssl/certs").symlink_to("/etc/ssl/certs")
    for name, text in (
        ("hosts", "127.0.0.1 localhost\n"),
        ("nsswitch.conf", "hosts: files dns\n"),
        ("passwd", "root:x:0:0:root:/root:/bin/sh\n"),
        ("group", "root:x:0:\n"),
    ):
        (root / "etc" / name).write_text(text, encoding="utf-8")
    (root / "etc/resolv.conf").symlink_to("/run/resolv.conf")

    # 4. Static arm64 apfsprogs (mkapfs, apfsck) + macho-inventory + reboot-bootloader
    # Fail-closed guard: apfsprogs MUST carry all 3 pinned upstream macOS 27 patches
    apfs_dir = work / "apfsprogs"
    apfs_checks = (
        (apfs_dir / "mkapfs/dir.c", "cpu_to_le32(0)", "apfsprogs-root-owner.patch"),
        (apfs_dir / "apfsck/super.c", "APFS_NX_MAX_FILE_SYSTEMS", "apfsprogs-volume-limit.patch"),
        (apfs_dir / "apfsck/compress.c", 'report_weird("Resource compressed file: block metadata is too big")', "0001-apfsck-weird-compressed-metadata.patch"),
    )
    for chk_path, needle, patch_name in apfs_checks:
        txt = chk_path.read_text(encoding="utf-8", errors="ignore") if chk_path.is_file() else ""
        if needle not in txt:
            raise RuntimeError(f"work/apfsprogs is missing required upstream patch {patch_name} ({chk_path})")
    flags = f"--sysroot={build_sysroot} -O2"
    for tool in ("mkapfs", "apfsck"):
        subprocess.run(["make", "-s", "-C", str(work / "apfsprogs" / tool), "clean"], check=True)
        subprocess.run(
            [
                "make",
                "-s",
                "-C",
                str(work / "apfsprogs" / tool),
                "CC=aarch64-linux-gnu-gcc",
                "AR=aarch64-linux-gnu-ar",
                f"CFLAGS={flags}",
                f"LDFLAGS={flags} -static",
                "GIT_COMMIT=1bd1c1c2",
            ],
            check=True,
        )
        shutil.copy2(work / "apfsprogs" / tool / tool, root / "opt/erhai/bin" / tool)
    subprocess.run(
        [
            "aarch64-linux-gnu-gcc",
            *flags.split(),
            "-static",
            str(up_repo / "image/macho_inventory.c"),
            "-o",
            str(root / "opt/erhai/bin/macho-inventory"),
        ],
        check=True,
    )
    for prog in (root / "opt/erhai/bin").iterdir():
        subprocess.run(["aarch64-linux-gnu-strip", str(prog)], check=True)
    subprocess.run(
        [
            "clang",
            "--target=aarch64-linux-gnu",
            "-nostdlib",
            "-static",
            "-fuse-ld=lld",
            "-Wl,-s",
            "-Wl,--build-id=none",
            str(up_repo / "boot/installer/reboot-bootloader.S"),
            "-o",
            str(root / "bin/reboot-bootloader"),
        ],
        check=True,
    )

    # 5. Cross-compile purpose-built TB322FC 8.8" 3040x1904 FreeType 2 LVGL erhai-installer-ui
    elden_ui_src = elden_repo / "scripts/builder/elden-ui"
    if not (elden_ui_src / "ui.c").is_file():
        raise FileNotFoundError(f"Missing purpose-built TB322FC UI sources: {elden_ui_src}")
    ui_src = work / "ui-src"
    if ui_src.exists():
        shutil.rmtree(ui_src)
    shutil.copytree(elden_ui_src, ui_src)

    lvgl_dir = work / "lvgl-unpack"
    lvgl_root = lvgl_dir / f"lvgl-v{lock2['lvgl']['version']}-lite"
    if not (lvgl_root / "src").is_dir():
        if lvgl_dir.exists():
            shutil.rmtree(lvgl_dir)
        lvgl_dir.mkdir()
        with zipfile.ZipFile(inputs / lock2["lvgl"]["filename"]) as zf:
            zf.extractall(lvgl_dir)
    cjson_dir = work / "cjson"
    cjson_dir.mkdir(exist_ok=True)
    for name in ("cJSON.c", "cJSON.h"):
        shutil.copyfile(inputs / name, cjson_dir / name)

    ui_obj = work / "ui-obj"
    ui_obj.mkdir(exist_ok=True)
    c_sources = sorted(lvgl_root.glob("src/**/*.c")) + [cjson_dir / "cJSON.c", ui_src / "main.c", ui_src / "ui.c"]
    ft_inc = ui_sysroot / "usr/include/freetype2"
    ft_lib = ui_sysroot / "usr/lib/aarch64-linux-gnu"
    cflags = (
        f"-std=gnu11 -O2 -g0 -ffunction-sections -fdata-sections -DLV_CONF_INCLUDE_SIMPLE "
        f"-DERHAI_UI_DEVICE -I{ui_src} -I{lvgl_root} -I{cjson_dir} -I{ft_inc}"
    )
    cc = f"clang --target=aarch64-linux-gnu --sysroot={ui_sysroot}"
    ldflags = (
        f"--sysroot={ui_sysroot} -fuse-ld=lld -Wl,--gc-sections -Wl,-s -Wl,--build-id=none "
        f"-L{ft_lib} -Wl,-rpath-link,{ft_lib} -lfreetype -lm -lpthread"
    )
    ninja_lines = [
        f"rule cc\n  command = {cc} {cflags} -MD -MF $out.d -c $in -o $out\n  depfile = $out.d\n",
        f"rule link\n  command = {cc} -o $out $in {ldflags}\n",
    ]
    objs = []
    for idx, src_f in enumerate(c_sources):
        obj = f"o/{idx:04d}-{src_f.stem}.o"
        objs.append(obj)
        ninja_lines.append(f"build {obj}: cc {src_f}\n")
    ninja_lines.append(f"build erhai-installer-ui: link {' '.join(objs)}\n")
    ninja_txt = "".join(ninja_lines)
    ninja_file = ui_obj / "build.ninja"
    if not ninja_file.is_file() or ninja_file.read_text() != ninja_txt:
        ninja_file.write_text(ninja_txt)
    subprocess.run(["ninja", "-C", str(ui_obj), "-j", str(options["jobs"])], check=True)
    # Place UI binary beside NotoSansCJKsc-Regular.otf in /opt/erhai/ui and symlink /bin/erhai-installer-ui
    shutil.copy2(ui_obj / "erhai-installer-ui", root / "opt/erhai/ui/erhai-installer-ui")
    os.chmod(root / "opt/erhai/ui/erhai-installer-ui", 0o755)
    shutil.copy2(inputs / "NotoSansCJKsc-Regular.otf", root / "opt/erhai/ui/NotoSansCJKsc-Regular.otf")
    (root / "bin/erhai-installer-ui").symlink_to("../opt/erhai/ui/erhai-installer-ui")

    # 6. Copy upstream installer helper scripts (device, server, erhai-net, udhcpc.script, installer-mark, erhai-self-image)
    for src_name, dst_rel in (
        ("device", "bin/installer-device"),
        ("server", "bin/installer-server"),
        ("erhai-net", "bin/erhai-net"),
        ("installer-mark", "bin/installer-mark"),
        ("erhai-self-image", "bin/erhai-self-image"),
        ("udhcpc.script", "etc/udhcpc.script"),
    ):
        dst = root / dst_rel
        shutil.copy2(up_repo / "boot/installer" / src_name, dst)
        if src_name == "erhai-net":
            patch_erhai_net_clock_sync(dst)
        os.chmod(dst, 0o755)

    # 7. Copy kernel modules (.ko) built in B3
    for ko in sorted((work / "out-modules").glob("*.ko")):
        shutil.copy2(ko, root / "lib/modules" / ko.name)

    # 8. Stage TB322FC installer engine + multiboot toolkit + configs + upstream pure-Python assembly sources (ZERO vendor FW!)
    stage_installer_modules(root, elden_repo)
    for rel in (
        "scripts/builder/elden-pack-prebuilt.py",
        "scripts/builder/elden-pack-linux-prebuilt.py",
        "scripts/elden-assemble-macos.py",
        "scripts/elden_docker.py",
        "scripts/elden_gunyah_kc.py",
        "scripts/elden_gpt_carve.py",
        "scripts/elden_multiboot.py",
        "scripts/elden_sensor_pack.py",
        "scripts/elden-sign-boot.py",
        "scripts/check_firmware_pins.py",
        "scripts/verify_release.py",
        "config/elden_config.toml",
        "boards/elden/board.toml",
        "boards/elden/gop.toml",
        "boards/elden/modules.toml",
    ):
        src = elden_repo / rel
        if src.is_file():
            dst = root / "opt/erhai/elden" / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)
    # Stage full scripts/multiboot package (gpt_planner, menu_builder, boot_hook_elden, linux_packager, os_catalog)
    mb_src = elden_repo / "scripts/multiboot"
    if mb_src.is_dir():
        shutil.copytree(
            mb_src,
            root / "opt/erhai/elden/scripts/multiboot",
            ignore=shutil.ignore_patterns("__pycache__", "*.pyc"),
            dirs_exist_ok=True,
        )
    # Always stage verified public AOSP testkey (SHA-1 2597c218...) for Route 1 locked-BL boot_{a,b} signing.
    # Defaults to <elden-repo>/keys/aosp_testkey_rsa4096.pem when --aosp-testkey is omitted.
    stage_public_aosp_testkey(root, elden_repo, options.get("aosp_testkey"))
    stage_assembly_sources(root, up_repo, elden_repo)

    # 9. Board config, release metadata, PREBUILT-SHA256SUMS, and TB322FC /init
    board_cfg = tomllib.loads((elden_repo / "boards/elden/board.toml").read_text())
    inst_cfg = board_cfg["installer"]
    (root / "etc/installer-board").write_text(
        f"BOARD=elden\n"
        f"DISK={inst_cfg.get('disk', '/dev/sda')}\n"
        f"USB_VENDOR={inst_cfg.get('usb_vendor', '0x1d6b')}\n"
        f"USB_PRODUCT={inst_cfg.get('usb_product', '0x0104')}\n"
        f"SDAM_OFFSET=0x50\n"
        f"SESSION_SECONDS={options['session_seconds']}\n",
        encoding="utf-8",
    )
    shutil.copyfile(work / "prebuilt.sha256", root / "opt/erhai/prebuilt.sha256")
    (root / "opt/erhai/release.json").write_text(
        json.dumps(
            {
                "board": "elden",
                "product": "Lenovo Legion Y700 Gen 4 (TB322FC)",
                "version": options["version"],
                "revision": os.environ.get("PROJECT_REVISION") or subprocess.check_output(
                    ["git", "-C", up_repo, "rev-parse", "--short=12", "HEAD"], text=True
                ).strip(),
                "macos": "27.3 (26C62)",
                "assets": options["release_url"],
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )
    init_p = root / "init"
    init_p.write_text(generate_elden_init_script(options["session_seconds"]), encoding="utf-8")
    os.chmod(init_p, 0o755)

    # 10. MANDATORY GATE 1: Zero-proprietary-firmware, required public AOSP testkey & privacy compliance audit
    comp_errs = audit_initramfs_compliance(root, require_public_aosp_testkey=True)
    if comp_errs:
        raise RuntimeError("Initramfs compliance audit FAILED:\n  - " + "\n  - ".join(comp_errs))
    print("PASS ✅ Initramfs compliance audit: 0 proprietary FW, 0 Apple files, 0 personal paths", flush=True)

    # 11. MANDATORY GATE 2: ELF dynamic-link audit + qemu-aarch64-static smoke check + headless UI screenshots
    libs_dir = root / "lib/aarch64-linux-gnu"
    for p in sorted(root.rglob("*")):
        if not p.is_file() or p.is_symlink() or p.suffix == ".ko":
            continue
        with p.open("rb") as f:
            if f.read(4) != b"\x7fELF":
                continue
        rep = subprocess.run(["llvm-readelf", "-ldW", str(p)], check=True, capture_output=True, text=True).stdout
        for interp in re.findall(r"program interpreter: (\S+)\]", rep):
            loader = root / interp.lstrip("/")
            if not loader.exists() or not (loader.resolve().stat().st_mode & 0o111):
                raise RuntimeError(f"ELF audit failed: {p.relative_to(root)} missing/non-exec loader {interp}")
        for needed in re.findall(r"\(NEEDED\)\s+Shared library: \[([^]]+)\]", rep):
            if not (libs_dir / needed).exists():
                raise RuntimeError(f"ELF audit failed: {p.relative_to(root)} missing library {needed}")
    print("PASS ✅ ELF dynamic-linker audit: all arm64 binaries have valid loaders and shared libraries", flush=True)

    qemu = tools / "usr/bin/qemu-aarch64-static"
    if not qemu.is_file():
        raise FileNotFoundError(f"Missing qemu-aarch64-static in {tools}")
    pycache_dir = work / "pycache"
    pycache_dir.mkdir(exist_ok=True)
    qenv = {
        "PATH": "/bin:/usr/bin:/usr/sbin:/sbin",
        "LC_ALL": "C.UTF-8",
        "PYTHONPYCACHEPREFIX": str(pycache_dir),
    }

    def qrun(cmd: list[str], expect: str | None = None, *, stdin_text: str | None = None) -> None:
        p = subprocess.run(
            [str(qemu), "-L", str(root), *cmd],
            env=qenv,
            input=stdin_text,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=600,
        )
        out = p.stdout + p.stderr
        if expect is not None:
            if expect not in out or (expect == "PYTHON_SMOKE_OK" and p.returncode != 0):
                raise RuntimeError(f"QEMU smoke failed for {cmd}: rc={p.returncode}, expected {expect!r}, got:\n{out[-500:]}")
        elif p.returncode != 0:
            raise RuntimeError(f"QEMU smoke failed for {cmd}: rc={p.returncode}\n{out[-500:]}")

    qrun([str(root / "bin/busybox"), "--help"], "BusyBox v")
    qrun([str(root / "sbin/sgdisk"), "--version"], "GPT fdisk")
    qrun([str(root / "usr/sbin/mkfs.fat"), "--help"], "Usage:")
    qrun([str(root / "usr/sbin/mke2fs"), "-V"], "mke2fs 1.")
    qrun([str(root / "usr/sbin/wpa_supplicant"), "-v"], "wpa_supplicant")
    qrun([str(root / "opt/erhai/bin/mkapfs"), "-v"], "mkapfs ")
    qrun([str(root / "opt/erhai/bin/apfsck"), "-v"], "apfsck ")
    qrun([str(root / "opt/erhai/bin/macho-inventory"), "/tmp"], "inventory: 0 files")
    qrun([str(root / "opt/erhai/ui/erhai-installer-ui"), "--help"], "usage: erhai-installer-ui")
    qrun([str(root / "bin/busybox"), "sh", "-n", str(root / "init")])
    qrun([str(root / "usr/bin/python3.12"), "-c", PYTHON_SMOKE], "PYTHON_SMOKE_OK")

    # Render the actual FreeType 2 UI under qemu-aarch64-static.
    shots_dir = work / "dist/ui-shots"
    shots_dir.mkdir(parents=True, exist_ok=True)
    status_online = {"wifi_ssid": "LabWiFi-5G", "wifi_ip": "10.0.0.42", "battery": 86, "charging": True}
    status_offline = {"wifi_ssid": "", "wifi_ip": "", "battery": 86, "charging": True}
    ui_script = "\n".join(
        [
            json.dumps(
                {
                    "screen": "welcome",
                    "version": "v0.17.0",
                    "macos": "27.3 (26C62)",
                    "status": status_offline,
                    "device": {
                        "model": "TB322FC",
                        "ram_gb": 16,
                        "disk_gb": 512,
                        "systems": ["android"],
                        "battery": 86,
                        "charging": True,
                        "unlocked": False,
                        "fw_ok": True,
                        "fw_count": 14,
                    },
                    "installed": None,
                    "modes": ["install", "deep-clean-install"],
                }
            ),
            json.dumps({"shot": str(shots_dir / "01_welcome_fresh.ppm")}),
            json.dumps(
                {
                    "screen": "welcome",
                    "version": "v0.17.0",
                    "macos": "27.3 (26C62)",
                    "status": status_online,
                    "device": {
                        "model": "TB322FC",
                        "ram_gb": 16,
                        "disk_gb": 512,
                        "systems": ["android", "macos"],
                        "battery": 86,
                        "charging": True,
                        "unlocked": False,
                        "fw_ok": True,
                        "fw_count": 14,
                    },
                    "installed": {"version": "existing", "layout": "android-macos"},
                    "modes": ["update", "reinstall-macos", "install", "deep-clean-install"],
                }
            ),
            json.dumps({"shot": str(shots_dir / "02_welcome_installed.ppm")}),
            json.dumps(
                {
                    "screen": "layouts",
                    "status": status_online,
                    "usable_gb": 448,
                    "options": [
                        {"id": "android-macos", "parts": [["android", 128], ["macos", 320]]},
                        {"id": "android-linux-macos", "parts": [["android", 128], ["linux", 96], ["macos", 224]]},
                        {"id": "macos", "parts": [["android", 1], ["macos", 447]]},
                    ],
                    "regions": ["zh_CN", "zh_TW", "en_US", "en_GB", "ja_JP", "ko_KR"],
                }
            ),
            json.dumps({"shot": str(shots_dir / "03_layouts.ppm")}),
            json.dumps(
                {
                    "screen": "wifi",
                    "status": status_online,
                    "networks": [
                        {"ssid": "LabWiFi-5G", "signal": 4, "secure": True},
                        {"ssid": "Office-WiFi7", "signal": 3, "secure": True},
                        {"ssid": "GuestNet", "signal": 2, "secure": False},
                    ],
                    "scanning": False,
                    "connected_ssid": "LabWiFi-5G",
                    "connected_ip": "10.0.0.42",
                    "can_continue": True,
                    "download_gib": 14.8,
                }
            ),
            json.dumps({"shot": str(shots_dir / "04_wifi.ppm")}),
            json.dumps({"screen": "account", "status": status_online, "error": None}),
            json.dumps({"shot": str(shots_dir / "05_account.ppm")}),
            json.dumps(
                {
                    "screen": "confirm",
                    "status": status_online,
                    "mode": "update",
                    "erase": ["macos_boot"],
                    "keep": ["android_system", "android_data", "macos_data"],
                    "sizes": [["android", 356], ["macos", 128]],
                    "minutes": 2,
                }
            ),
            json.dumps({"shot": str(shots_dir / "06_confirm.ppm")}),
            json.dumps({
                "screen": "confirm", "status": status_online, "mode": "deep-clean-install",
                "erase": ["deep_clean_reset", "macos_boot"], "keep": ["android_system"],
                "sizes": [["android", 128], ["linux", 96], ["macos", 224]], "minutes": 16,
            }),
            json.dumps({"shot": str(shots_dir / "07_deep_clean.ppm")}),
        ]
    ) + "\n"
    qrun(
        [
            str(root / "opt/erhai/ui/erhai-installer-ui"),
            "--headless",
            "--lang",
            "zh",
            "--font",
            str(root / "opt/erhai/ui/NotoSansCJKsc-Regular.otf"),
        ],
        stdin_text=ui_script,
    )
    expected_ppms = (
        "01_welcome_fresh.ppm",
        "02_welcome_installed.ppm",
        "03_layouts.ppm",
        "04_wifi.ppm",
        "05_account.ppm",
        "06_confirm.ppm",
        "07_deep_clean.ppm",
    )
    for ppm in expected_ppms:
        p_ppm = shots_dir / ppm
        if not p_ppm.is_file() or not p_ppm.read_bytes().startswith(b"P6\n3040 1904\n"):
            raise RuntimeError(f"Headless 3040x1904 UI screenshot failed: {p_ppm}")
    print(
        "PASS ✅ QEMU aarch64 smoke gate: busybox, sgdisk, mkfs.fat, mke2fs, wpa_supplicant, mkapfs, apfsck, "
        "macho-inventory, 3040x1904 FreeType 2 LVGL UI (7 screens rendered), /init, Python3.12 + AESGCM + liblzfse",
        flush=True,
    )

    # 12. Pack initramfs.img (XZ extreme CRC32) + Image.gz (gzip -9) + Android bootimg v2
    kernel_raw = (work / "Image").read_bytes()
    dtb_raw = (work / "sm8750-lenovo-elden.dtb").read_bytes()
    kernel_gz = gzip.compress(kernel_raw, compresslevel=9, mtime=0)

    (root / "etc/erhai-installer.json").write_text(
        json.dumps(
            {
                "board": "elden",
                "version": options["version"],
                "url": f"{options['release_url']}/elden-installer.img",
                "kernel_sha256": hashlib.sha256(kernel_raw).hexdigest(),
                "dtb_sha256": hashlib.sha256(dtb_raw).hexdigest(),
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )

    cpio_path = work / "initramfs.cpio"
    write_newc_cpio(root, cpio_path)
    initramfs_xz = lzma.compress(
        cpio_path.read_bytes(),
        format=lzma.FORMAT_XZ,
        check=lzma.CHECK_CRC32,
        preset=9 | lzma.PRESET_EXTREME,
    )
    cpio_path.unlink()
    (work / "initramfs.cpio.xz").write_bytes(initramfs_xz)
    initrd_sha = hashlib.sha256(initramfs_xz).hexdigest()

    cmdline = (
        f"rdinit=/init erhai.installer=1 console=tty0 panic=10 softlockup_panic=1 "
        f"cpuidle.off=1 deferred_probe_timeout=-1 erhai.initrd_sha256={initrd_sha}"
    ).encode("ascii")
    payload = write_v2_boot(kernel_gz, initramfs_xz, dtb_raw, cmdline)
    if len(payload) > MAX_PAYLOAD_BYTES:
        raise RuntimeError(
            f"elden-installer.img payload {len(payload):,} B exceeds 96 MiB AVB ceiling ({MAX_PAYLOAD_BYTES:,} B)!"
        )

    out_dir = work / "dist"
    out_dir.mkdir(parents=True, exist_ok=True)
    img_path = out_dir / "elden-installer.img"
    img_path.write_bytes(payload)
    img_sha = hashlib.sha256(payload).hexdigest()
    (out_dir / "elden-installer.sha256").write_text(f"{img_sha}  elden-installer.img\n", encoding="utf-8")
    meta = {
        "board": "elden",
        "version": options["version"],
        "kernel_raw_bytes": len(kernel_raw),
        "kernel_gz_bytes": len(kernel_gz),
        "kernel_sha256": hashlib.sha256(kernel_raw).hexdigest(),
        "dtb_bytes": len(dtb_raw),
        "dtb_sha256": hashlib.sha256(dtb_raw).hexdigest(),
        "initramfs_xz_bytes": len(initramfs_xz),
        "initramfs_sha256": initrd_sha,
        "payload_bytes": len(payload),
        "payload_sha256": img_sha,
        "boot_partition_bytes": BOOT_PARTITION_BYTES,
        "free_avb_bytes": BOOT_PARTITION_BYTES - len(payload),
        "modules": sorted(p.name for p in (work / "out-modules").glob("*.ko")),
        "cmdline": cmdline.decode("ascii"),
    }
    (out_dir / "elden-installer-build.json").write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(meta, indent=2), flush=True)
    print(f"PASS ✅ Built zero-FW elden-installer.img ({len(payload):,} B; {BOOT_PARTITION_BYTES - len(payload):,} B free in 96 MiB)", flush=True)

    # 13. Optional: pack TB322FC single-payload GKI v4 boot image (embedded initramfs + DTB, Pitfall #70)
    gki_v4_kernel = options.get("gki_v4_image")
    if gki_v4_kernel is not None:
        gki_p = Path(gki_v4_kernel)
        if not gki_p.is_file():
            raise FileNotFoundError(f"Missing --gki-v4-image kernel Image: {gki_p}")
        kernel_image = gki_p.read_bytes()
        if initramfs_xz not in kernel_image:
            raise ValueError("GKI kernel must be relinked with this build's initramfs.cpio.xz")
        v4_payload = write_gki_v4_boot(kernel_image)
        if len(v4_payload) > MAX_PAYLOAD_BYTES:
            raise RuntimeError(
                f"elden-installer-gki-v4.img payload {len(v4_payload):,} B exceeds 96 MiB AVB ceiling ({MAX_PAYLOAD_BYTES:,} B)!"
            )
        v4_path = out_dir / "elden-installer-gki-v4.img"
        v4_path.write_bytes(v4_payload)
        v4_sha = hashlib.sha256(v4_payload).hexdigest()
        (out_dir / "elden-installer-gki-v4.sha256").write_text(f"{v4_sha}  elden-installer-gki-v4.img\n", encoding="utf-8")
        meta["gki_v4_payload_bytes"] = len(v4_payload)
        meta["gki_v4_payload_sha256"] = v4_sha
        meta["gki_v4_free_avb_bytes"] = BOOT_PARTITION_BYTES - len(v4_payload)
        (out_dir / "elden-installer-build.json").write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
        print(
            f"PASS ✅ Built TB322FC GKI v4 elden-installer-gki-v4.img "
            f"({len(v4_payload):,} B; {BOOT_PARTITION_BYTES - len(v4_payload):,} B free in 96 MiB)",
            flush=True,
        )


def main() -> int:
    ap = argparse.ArgumentParser(description="Build zero-proprietary-firmware TB322FC elden-installer.img")
    ap.add_argument("--work", type=Path, required=True, help="Working directory (with inputs/, apfsprogs/, out-modules/, Image, dtb, prebuilt.sha256)")
    ap.add_argument("--up-repo", type=Path, required=True, help="Upstream onepluspad-2pro-macos repo path")
    ap.add_argument("--elden-repo", type=Path, default=REPO_ROOT, help="legion-y700-gen4-macos repo path")
    ap.add_argument("--version", default="v1.0.5-elden")
    ap.add_argument("--release-url", default=DEFAULT_RELEASE_URL)
    ap.add_argument("--session-seconds", type=int, default=1800)
    ap.add_argument("--aosp-testkey", type=Path, default=None, help="Public AOSP testkey_rsa4096.pem (verified against SHA-1 2597c218...; defaults to <elden-repo>/keys/aosp_testkey_rsa4096.pem)")
    ap.add_argument("--gki-v4-image", type=Path, default=None, help="Optional uncompressed ARM64 Image-gki-v4 (with embedded initramfs & DTB) to emit dist/elden-installer-gki-v4.img directly")
    ap.add_argument("--jobs", type=int, default=max(1, os.cpu_count() or 4))
    args = ap.parse_args()

    build_in_container(
        args.work.resolve(),
        args.up_repo.resolve(),
        args.elden_repo.resolve(),
        {
            "version": args.version,
            "release_url": args.release_url,
            "session_seconds": args.session_seconds,
            "aosp_testkey": args.aosp_testkey,
            "gki_v4_image": args.gki_v4_image,
            "jobs": args.jobs,
        },
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
