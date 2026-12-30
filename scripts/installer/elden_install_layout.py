# SPDX-License-Identifier: BSD-2-Clause-Patent
"""On-device partition sizing, installed layout recovery and progress steps."""
from __future__ import annotations

from pathlib import Path

import elden_tablet_install as ti

def usable_gib_for_sku(disk_gb: int) -> int:
    """Return practical user-allocatable GiB after protected sda1..sda15 (~23 GiB) + ESP/NVRAM."""
    if disk_gb <= 256:
        return 210
    if disk_gb >= 900:
        return 926
    return 448


def tb322fc_layout_options(disk_gb: int) -> list[dict]:
    """Protected-sda1..sda15 layout choices for 256 GB / 512 GB / 1 TB TB322FC."""
    usable = usable_gib_for_sku(disk_gb)
    if disk_gb <= 256:
        dual_and, tri_and, tri_lin = 64, 64, 56
    elif disk_gb >= 900:
        dual_and, tri_and, tri_lin = 256, 256, 128
    else:
        dual_and, tri_and, tri_lin = 128, 128, 96
    return [
        {"id": "android-macos", "parts": [["android", dual_and], ["macos", max(64, usable - dual_and)]]},
        {
            "id": "android-linux-macos",
            "parts": [
                ["android", tri_and],
                ["linux", tri_lin],
                ["macos", max(64, usable - tri_and - tri_lin)],
            ],
        },
        {"id": "macos", "parts": [["android", 1], ["macos", max(64, usable - 1)]]},
    ]


def clamp_custom_layout_sizes(
    layout_id: str,
    disk_gb: int,
    android_gib: int | None = None,
    linux_gib: int | None = None,
) -> tuple[int | None, int | None, list[list]]:
    """Clamp user-selected custom Android / Linux GiB safely within SKU capacity bounds."""
    usable = usable_gib_for_sku(disk_gb)
    if layout_id == "macos":
        return 1, None, [["android", 1], ["macos", max(64, usable - 1)]]

    defaults = {o["id"]: o["parts"] for o in tb322fc_layout_options(disk_gb)}
    def_parts = dict(defaults.get(layout_id, defaults["android-macos"]))
    if layout_id == "android-linux-macos":
        a_val = int(android_gib) if android_gib is not None else int(def_parts.get("android", 128))
        l_val = int(linux_gib) if linux_gib is not None else int(def_parts.get("linux", 96))
        a_val = max(16, min(a_val, usable - 64 - 32))
        l_val = max(32, min(l_val, usable - 64 - a_val))
        m_val = max(64, usable - a_val - l_val)
        return a_val, l_val, [["android", a_val], ["linux", l_val], ["macos", m_val]]

    a_val = int(android_gib) if android_gib is not None else int(def_parts.get("android", 128))
    a_val = max(16, min(a_val, usable - 64))
    m_val = max(64, usable - a_val)
    return a_val, None, [["android", a_val], ["macos", m_val]]


def userdata_gib_for_layout(layout_id: str, disk_gb: int) -> int:
    """Translate UI layout choice ('macos', 'android-macos', or 'android-linux-macos') into LUN0 userdata_gib (>= 1 GiB)."""
    if layout_id == "macos":
        # Maximize macOS APFS space while keeping >= 1 GiB Android userdata (macos_esp >= LBA 6,000,000)
        return 1
    usable = max(120, int(disk_gb) - 26)
    if layout_id == "android-linux-macos":
        # Reserve balanced Android + Linux + macOS split across 256 GB / 512 GB / 1 TB SKUs
        if disk_gb <= 256:
            return 64
        if disk_gb >= 900:
            return 256
        return 128
    # Balanced Android + macOS split: 64 GiB macOS on 256 GB, 128 GiB on 512 GB, 256 GiB on 1 TB SKU
    if disk_gb <= 256:
        mac_gib = 64
    elif disk_gb >= 900:
        mac_gib = 256
    else:
        mac_gib = 128
    return max(32, usable - mac_gib - 2)


def systems_for_layout(layout_id: str) -> tuple[str, ...]:
    """Return canonical multi-OS system list for an on-device installer layout."""
    if layout_id == "macos":
        return ("macos",)
    if layout_id == "android-linux-macos":
        return ("macos", "linux", "android")
    if layout_id == "android-macos":
        return ("macos", "android")
    raise ValueError(f"Unknown install layout {layout_id!r}")


def install_steps(mode: str, layout: str) -> list[str]:
    steps = ["check", "download"]
    if mode != "update":
        steps.append("partition")
    if mode in ("install", "deep-clean-install") and layout == "android-linux-macos":
        steps.append("linux")
    return [*steps, "assemble", "boot"]


def installed_layout(partitions: dict, esp_root: Path | None = None) -> tuple[str, str | None]:
    """Recover the installed menu. The Linux partition survives older updates that dropped its entry."""
    from multiboot.menu_builder import validate_unixnu_toml

    menu = None
    ids = set()
    saved = None
    if esp_root is not None:
        path = esp_root / "EFI/UniXNU/unixnu.toml"
        if path.is_file():
            menu = path.read_text(encoding="utf-8")
            check = validate_unixnu_toml(menu)
            if check["passed"]:
                ids = set(check["summary"]["os_ids"])
        saved = ti.load_resumable_state(esp_root).get("layout")
    if "linux_rootfs" in partitions:
        layout = "android-linux-macos"
    elif ids == {"macos", "android"}:
        layout = "android-macos"
    elif ids == {"macos"}:
        layout = "macos"
    elif saved in ("android-macos", "macos"):
        layout = saved
    else:
        userdata_bytes = partitions["userdata"]["num_sectors"] * ti.SECTOR_BYTES
        layout = "macos" if userdata_bytes <= (1 << 30) else "android-macos"
    return layout, menu if ids == set(systems_for_layout(layout)) else None
