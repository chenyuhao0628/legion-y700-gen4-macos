# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Multi-OS EFI/UniXNU/unixnu.toml generator, validator, and in-place editor for TB322FC.

Encodes exact runtime invariants verified from upstream `UniXNU.efi`,
`firmware/boot-manager/ErhaiBootBridge.c`, `BootHandoff.h`, and `PickerLogic.h`:
  - `fallback_timeout` MUST be in [1, 15] so idle menu wait stays safely inside
    the 30 s Gunyah watchdog bark window (even after a 5 s main-menu feed).
  - Linux entries require `Ext4Dxe.efi` in `[[driver]]` and all 4 files
    (`path`, `initrd`, `dtb`, `args_file`) on `volume` (default `linux_rootfs`),
    otherwise `ErhaiBootBridge.c::ProbeInstalledOs()` silently hides Linux.
  - TB322FC's GOP framebuffer is portrait `1904x3040`, which upgraded `UniXNU.efi`
    rotates 90 deg CW in software to `3040x1904` landscape (`UiPicker.c` + `PickerLogic.h`),
    supporting up to `PICKER_MAX_OS == 6` OS cards with direct touch (`/EFI/UniXNU/touch.bin`)
    and volume/power keys. Menus with >6 OS entries fall back to `default` or `oc-like`.
  - Experimental/Research entries (`ipados`, `windows`) default to `confirm = ...`
    so countdown never accidentally auto-boots an incomplete OS, matching
    `BootHandoff.h::boot_entry_is_bootable_os()`.
"""
from __future__ import annotations

import re
import tomllib
from dataclasses import dataclass
from pathlib import Path
from typing import Sequence

from .os_catalog import OS_ORDER, TIER_EXPERIMENTAL, TIER_RESEARCH, OS_CATALOG, normalize_systems

SCHEMA_VERSION = 1
DEFAULT_MULTI_TIMEOUT = 10
DEFAULT_FALLBACK_TIMEOUT = 15
MAX_SAFE_FALLBACK_TIMEOUT = 15  # Gunyah watchdog bark = 30 s
PICKER_MAX_OS = 6
EXT4_DRIVER_PATH = "/EFI/UniXNU/Ext4Dxe.efi"
DEFAULT_LINUX_BOOT_DIR = "/boot/elden"

UTILITY_ACTIONS = (
    ("reset", "Restart", "reset"),
    ("shutdown", "Power off", "shutdown"),
    ("fastboot", "Fastboot", "fastboot"),
)
EDL_UTILITY_ACTION = ("edl", "9008", "edl")

# USB debug tokens (SECURITY.md): release configs keep these off unless explicitly requested
DEBUG_ARGS = "sm8750-usb-shell=1 sm8750-usb-hid=1 erhai-touch-inject=1 erhai-keyboard-sim=1"
_DEBUG_KEYS = frozenset(tok.split("=", 1)[0] for tok in DEBUG_ARGS.split())


@dataclass(frozen=True)
class MacosMenuSpec:
    title: str = "macOS"
    path: str = "/EFI/DARWIN/BOOT.BIN"
    args: str | None = None


@dataclass(frozen=True)
class LinuxMenuSpec:
    title: str = "Linux (elden)"
    volume: str = "linux_rootfs"
    path: str = f"{DEFAULT_LINUX_BOOT_DIR}/vmlinuz"
    initrd: str = f"{DEFAULT_LINUX_BOOT_DIR}/initrd.img"
    dtb: str = f"{DEFAULT_LINUX_BOOT_DIR}/dtb"
    args_file: str = f"{DEFAULT_LINUX_BOOT_DIR}/cmdline"
    args: str | None = None


@dataclass(frozen=True)
class IpadosMenuSpec:
    title: str = "iPadOS (Experimental)"
    path: str = "/EFI/IPADOS/UniXNU-iPadOS.efi"
    args: str | None = None
    confirm: str | None = "Boot experimental UniXNU-elden iPadOS?"


@dataclass(frozen=True)
class WindowsMenuSpec:
    title: str = "Windows 11 ARM (R&D)"
    path: str = "/EFI/Microsoft/Boot/bootmgfw.efi"
    args: str | None = None
    confirm: str | None = "Chainload Windows ARM64 (requires ACPI-enabled UEFI)?"
    acpi_tables: tuple[str, ...] = ()


@dataclass(frozen=True)
class InstallerMenuSpec:
    enabled: bool = False
    title: str = "Install and update"
    path: str = "/EFI/elden-installer/Image"
    initrd: str = "/EFI/elden-installer/initramfs.img"
    dtb: str = "/EFI/elden-installer/elden.dtb"
    args_file: str = "/EFI/elden-installer/cmdline"


def _toml_quote(value: str, field: str) -> str:
    if not isinstance(value, str):
        raise ValueError(f"{field} must be a string")
    out = ['"']
    for ch in value:
        code = ord(ch)
        if code < 0x20 or code >= 0x7F:
            raise ValueError(f"{field} must be printable ASCII (got U+{code:04X})")
        if ch == "\\":
            out.append("\\\\")
        elif ch == '"':
            out.append('\\"')
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def _require_abs_path(path: str, field: str) -> str:
    if not path or path[0] not in ("/", "\\"):
        raise ValueError(f"{field} must start with '/' or '\\': got {path!r}")
    return path


def generate_multiboot_unixnu_toml(
    systems: Sequence[str],
    *,
    default: str | None = None,
    remember_last: bool | None = None,
    timeout: int | None = None,
    fallback_timeout: int = DEFAULT_FALLBACK_TIMEOUT,
    title: str = "Lenovo Legion Y700 Gen 4",
    theme: str | None = None,
    lang: str = "en",
    rotation: int | None = None,
    invert: bool | None = None,
    include_edl: bool = False,
    scale: int | None = None,
    macos: MacosMenuSpec | None = None,
    linux: LinuxMenuSpec | None = None,
    ipados: IpadosMenuSpec | None = None,
    windows: WindowsMenuSpec | None = None,
    installer: InstallerMenuSpec | None = None,
    allow_experimental: bool = False,
    allow_research: bool = False,
) -> str:
    """Render a validated multi-OS EFI/UniXNU/unixnu.toml for TB322FC."""
    installed = normalize_systems(
        list(systems),
        allow_experimental=allow_experimental,
        allow_research=allow_research,
    )
    inst_spec = installer or InstallerMenuSpec()

    # Default system must be installed; prefer Tier 1 OS when default omitted
    if default is None:
        tier1 = [s for s in installed if s in ("macos", "linux", "android")]
        chosen_default = tier1[0] if tier1 else installed[0]
    else:
        chosen_default = default.strip().lower()
        if chosen_default not in installed:
            raise ValueError(f"Default system {default!r} is not in installed systems {installed}")

    if remember_last is None:
        chosen_remember_last = len(installed) > 1
    else:
        if not isinstance(remember_last, bool):
            raise ValueError("remember_last must be a boolean")
        chosen_remember_last = remember_last

    if timeout is None:
        chosen_timeout = 0 if (len(installed) == 1 and not inst_spec.enabled) else DEFAULT_MULTI_TIMEOUT
    else:
        if isinstance(timeout, bool) or not isinstance(timeout, int) or timeout < -1:
            raise ValueError("timeout must be an integer >= -1")
        chosen_timeout = timeout

    if isinstance(fallback_timeout, bool) or not isinstance(fallback_timeout, int) or not (1 <= fallback_timeout <= MAX_SAFE_FALLBACK_TIMEOUT):
        raise ValueError(
            f"fallback_timeout={fallback_timeout} must be in 1..{MAX_SAFE_FALLBACK_TIMEOUT} s "
            "(Gunyah watchdog barks at 30 s)"
        )

    os_card_count = len(installed) + (1 if inst_spec.enabled else 0)
    if theme is None:
        chosen_theme = "default" if os_card_count > PICKER_MAX_OS else "picker"
    else:
        chosen_theme = theme.strip().lower()
        if chosen_theme not in ("default", "picker", "minimal", "oc-like"):
            raise ValueError(f"Unsupported [ui] theme {theme!r}; expected default, picker, minimal, or oc-like")
        if chosen_theme in ("picker", "minimal") and os_card_count > PICKER_MAX_OS:
            raise ValueError(
                f"[ui] theme={chosen_theme!r} supports at most {PICKER_MAX_OS} OS entries (PICKER_MAX_OS), "
                f"but {os_card_count} entries were requested; use 'default' or 'oc-like'"
            )
    if include_edl and chosen_theme == "picker":
        raise ValueError(
            "include_edl=True is not supported with [ui] theme='picker' "
            "(UiPicker.c does not classify 'edl' as a utility); "
            "use theme='minimal', 'default', or 'oc-like'"
        )

    chosen_lang = lang.strip().lower()
    if chosen_lang not in ("en", "zh"):
        raise ValueError(f"Unsupported [ui] lang {lang!r}; expected 'en' or 'zh'")

    if rotation is not None:
        if isinstance(rotation, bool) or not isinstance(rotation, int) or rotation not in (90, 270):
            raise ValueError(f"Unsupported [ui] rotation {rotation!r}; expected 90 or 270")

    mac_spec = macos or MacosMenuSpec()
    lin_spec = linux or LinuxMenuSpec()
    ipa_spec = ipados or IpadosMenuSpec()
    win_spec = windows or WindowsMenuSpec()

    lines = [
        "# SPDX-License-Identifier: BSD-2-Clause-Patent",
        f"# Generated by scripts/elden_multiboot.py for TB322FC ({' + '.join(installed)})",
        f"version = {SCHEMA_VERSION}",
        "",
        "[boot]",
        f"default = {_toml_quote(chosen_default, 'boot.default')}",
    ]
    if chosen_remember_last or len(installed) > 1:
        lines.append(f"remember_last = {'true' if chosen_remember_last else 'false'}")
    lines.extend([
        f"timeout = {chosen_timeout}",
        f"fallback_timeout = {fallback_timeout}",
        "connect_all = true",
        "",
        "[ui]",
        f"title = {_toml_quote(title, 'ui.title')}",
        'console = "graphics"',
        'layout = "auto"',
        f"theme = {_toml_quote(chosen_theme, 'ui.theme')}",
        f"lang = {_toml_quote(chosen_lang, 'ui.lang')}",
    ])
    if rotation is not None:
        lines.append(f"rotation = {rotation}")
    if invert is not None:
        if not isinstance(invert, bool):
            raise ValueError("ui.invert must be a boolean")
        lines.append(f"invert = {'true' if invert else 'false'}")
    if scale is not None:
        if isinstance(scale, bool) or not isinstance(scale, int) or not (0 <= scale <= 10):
            raise ValueError("ui.scale must be an integer in 0..10")
        lines.append(f"scale = {scale}")

    if "linux" in installed:
        lines.extend([
            "",
            "[[driver]]",
            f"path = {_toml_quote(EXT4_DRIVER_PATH, 'driver.path')}",
            "connect = true",
        ])

    if "windows" in installed and win_spec.acpi_tables:
        quoted = ", ".join(_toml_quote(_require_abs_path(p, "acpi.add"), "acpi.add") for p in win_spec.acpi_tables)
        lines.extend([
            "",
            "[acpi]",
            f"add = [{quoted}]",
        ])

    for sid in installed:
        lines.append("")
        lines.append("[[entry]]")
        if sid == "macos":
            lines.append('id = "macos"')
            lines.append(f"title = {_toml_quote(mac_spec.title, 'macos.title')}")
            lines.append('type = "xnu"')
            lines.append(f"path = {_toml_quote(_require_abs_path(mac_spec.path, 'macos.path'), 'macos.path')}")
            if mac_spec.args:
                lines.append(f"args = {_toml_quote(mac_spec.args, 'macos.args')}")
        elif sid == "linux":
            lines.append('id = "linux"')
            lines.append(f"title = {_toml_quote(lin_spec.title, 'linux.title')}")
            lines.append('type = "linux"')
            lines.append(f"volume = {_toml_quote(lin_spec.volume, 'linux.volume')}")
            lines.append(f"path = {_toml_quote(_require_abs_path(lin_spec.path, 'linux.path'), 'linux.path')}")
            lines.append(f"initrd = {_toml_quote(_require_abs_path(lin_spec.initrd, 'linux.initrd'), 'linux.initrd')}")
            lines.append(f"dtb = {_toml_quote(_require_abs_path(lin_spec.dtb, 'linux.dtb'), 'linux.dtb')}")
            lines.append(f"args_file = {_toml_quote(_require_abs_path(lin_spec.args_file, 'linux.args_file'), 'linux.args_file')}")
            if lin_spec.args:
                lines.append(f"args = {_toml_quote(lin_spec.args, 'linux.args')}")
        elif sid == "android":
            lines.append('id = "android"')
            lines.append('title = "Android"')
            lines.append('type = "action"')
            lines.append('action = "android"')
        elif sid == "ipados":
            lines.append('id = "ipados"')
            lines.append(f"title = {_toml_quote(ipa_spec.title, 'ipados.title')}")
            lines.append('type = "efi"')
            lines.append(f"path = {_toml_quote(_require_abs_path(ipa_spec.path, 'ipados.path'), 'ipados.path')}")
            if ipa_spec.args:
                lines.append(f"args = {_toml_quote(ipa_spec.args, 'ipados.args')}")
            if ipa_spec.confirm:
                lines.append(f"confirm = {_toml_quote(ipa_spec.confirm, 'ipados.confirm')}")
        elif sid == "windows":
            lines.append('id = "windows"')
            lines.append(f"title = {_toml_quote(win_spec.title, 'windows.title')}")
            lines.append('type = "efi"')
            lines.append(f"path = {_toml_quote(_require_abs_path(win_spec.path, 'windows.path'), 'windows.path')}")
            if win_spec.args:
                lines.append(f"args = {_toml_quote(win_spec.args, 'windows.args')}")
            if win_spec.confirm:
                lines.append(f"confirm = {_toml_quote(win_spec.confirm, 'windows.confirm')}")

    if inst_spec.enabled:
        lines.extend([
            "",
            "[[entry]]",
            'id = "installer"',
            f"title = {_toml_quote(inst_spec.title, 'installer.title')}",
            'type = "linux"',
            f"path = {_toml_quote(_require_abs_path(inst_spec.path, 'installer.path'), 'installer.path')}",
            f"initrd = {_toml_quote(_require_abs_path(inst_spec.initrd, 'installer.initrd'), 'installer.initrd')}",
            f"dtb = {_toml_quote(_require_abs_path(inst_spec.dtb, 'installer.dtb'), 'installer.dtb')}",
            f"args_file = {_toml_quote(_require_abs_path(inst_spec.args_file, 'installer.args_file'), 'installer.args_file')}",
        ])

    util_entries = [*UTILITY_ACTIONS, EDL_UTILITY_ACTION] if include_edl else list(UTILITY_ACTIONS)
    for eid, etitle, act in util_entries:
        lines.extend([
            "",
            "[[entry]]",
            f"id = {_toml_quote(eid, 'entry.id')}",
            f"title = {_toml_quote(etitle, 'entry.title')}",
            'type = "action"',
            f"action = {_toml_quote(act, 'entry.action')}",
        ])

    rendered = "\n".join(lines) + "\n"
    res = validate_unixnu_toml(rendered)
    if res["errors"]:
        raise ValueError(f"Generated unixnu.toml failed self-validation: {res['errors']}")
    return rendered


def validate_unixnu_toml(text: str) -> dict:
    """Audit a unixnu.toml document against UniXNU.efi & TB322FC multi-OS invariants."""
    errors: list[str] = []
    warnings: list[str] = []
    try:
        doc = tomllib.loads(text)
    except Exception as exc:
        return {"passed": False, "errors": [f"TOML syntax error: {exc}"], "warnings": [], "summary": {}}

    if doc.get("version") != SCHEMA_VERSION:
        errors.append(f"Unsupported unixnu.toml version={doc.get('version')!r} (expected {SCHEMA_VERSION})")

    boot = doc.get("boot") or {}
    ui = doc.get("ui") or {}
    drivers = doc.get("driver") or []
    entries = doc.get("entry") or []

    remember_last_raw = boot.get("remember_last")
    if remember_last_raw is not None and not isinstance(remember_last_raw, bool):
        errors.append(f"[boot].remember_last={remember_last_raw!r} must be a boolean")
        remember_last_val = False
    else:
        remember_last_val = bool(remember_last_raw) if remember_last_raw is not None else False

    fb_tmo = boot.get("fallback_timeout", DEFAULT_FALLBACK_TIMEOUT)
    if not isinstance(fb_tmo, int) or fb_tmo < 1 or fb_tmo > MAX_SAFE_FALLBACK_TIMEOUT:
        errors.append(
            f"[boot].fallback_timeout={fb_tmo!r} must be in 1..{MAX_SAFE_FALLBACK_TIMEOUT} s "
            "(Gunyah watchdog barks at 30 s)"
        )

    ui_theme = str(ui.get("theme", "picker")).lower()
    seen_ids: set[str] = set()
    os_entries: list[dict] = []
    # Match firmware utility classification: stock UiPicker.c::IsUtil() only classifies
    # reset/shutdown/fastboot (+ exit/tools); only minimal/text themes support action="edl".
    util_actions = {"reset", "shutdown", "fastboot", "exit", "tools"}
    if ui_theme != "picker":
        util_actions.add("edl")
    for idx, e in enumerate(entries, 1):
        eid = e.get("id")
        if not eid or not isinstance(eid, str):
            errors.append(f"entry #{idx}: missing string id")
            continue
        if eid in seen_ids:
            errors.append(f"duplicate entry id '{eid}'")
        seen_ids.add(eid)
        etype = e.get("type", "efi")
        if etype == "action" and e.get("action") == "edl" and e.get("enabled", True) and ui_theme == "picker":
            errors.append(
                "[ui].theme='picker' does not support action='edl' utility entries "
                "(UiPicker.c counts it as an OS card); use theme='minimal', 'default', or 'oc-like'"
            )
        is_util = etype == "action" and e.get("action") in util_actions
        if not is_util and e.get("enabled", True):
            os_entries.append(e)

        if eid == "linux" and etype == "linux":
            for req in ("volume", "path", "initrd", "dtb", "args_file"):
                if not e.get(req):
                    errors.append(
                        f"entry 'linux' missing '{req}' (ErhaiBootBridge.c ProbeInstalledOs hides Linux unless all 4 files + volume are set)"
                    )
        if eid == "macos":
            if etype != "xnu" or not e.get("path"):
                errors.append("entry 'macos' must have type='xnu' and path='/EFI/DARWIN/BOOT.BIN'")
            args_str = str(e.get("args") or "")
            dbg_toks = [tok for tok in args_str.split() if tok.split("=", 1)[0] in _DEBUG_KEYS]
            if dbg_toks:
                warnings.append(f"macOS entry enables USB debug tokens ({' '.join(dbg_toks)}); disable for daily use")
        if eid in ("ipados", "windows"):
            if etype != "efi" or not e.get("path"):
                errors.append(f"entry '{eid}' must use type='efi' with a chainload path")
            tier = OS_CATALOG[eid].tier
            if tier == TIER_EXPERIMENTAL:
                warnings.append("iPadOS (UniXNU-elden) is Tier 2 Experimental; verify /EFI/IPADOS/ loader & ipados partition before booting")
            elif tier == TIER_RESEARCH:
                warnings.append("Windows 11 ARM64 is Tier 3 Research; erhai-esp.fd lacks AcpiTableDxe & SM8750 lacks PEP/WDDM drivers")

    os_ids = [e["id"] for e in os_entries]
    if not os_ids:
        errors.append("No enabled OS entries found")

    default_id = boot.get("default")
    if default_id is not None and default_id not in seen_ids:
        errors.append(f"[boot].default={default_id!r} does not match any entry id ({sorted(seen_ids)})")
    if default_id in ("ipados", "windows"):
        warnings.append(
            f"[boot].default={default_id!r}: BootHandoff.h excludes custom IDs from automatic fallback boot; "
            "prefer a Tier 1 OS ('macos', 'linux', or 'android') as default"
        )

    if "linux" in os_ids:
        driver_paths = [str(d.get("path", "")) for d in drivers if d.get("enabled", True)]
        if not any(p.lower().endswith("ext4dxe.efi") for p in driver_paths):
            errors.append("Linux entry present without Ext4Dxe.efi in [[driver]]")

    if ui_theme not in ("default", "picker", "minimal", "oc-like"):
        errors.append(f"[ui].theme={ui_theme!r} is unsupported (expected default, picker, minimal, or oc-like)")
    if ui_theme in ("picker", "minimal") and len(os_entries) > PICKER_MAX_OS:
        errors.append(
            f"[ui].theme={ui_theme!r} cannot render {len(os_entries)} OS entries (PICKER_MAX_OS={PICKER_MAX_OS})"
        )
    ui_invert = ui.get("invert")
    if ui_invert is not None and not isinstance(ui_invert, bool):
        errors.append(f"[ui].invert={ui_invert!r} must be a boolean")

    ui_rotation = ui.get("rotation", 90)
    if isinstance(ui_rotation, bool) or not isinstance(ui_rotation, int) or ui_rotation not in (90, 270):
        errors.append(f"[ui].rotation={ui_rotation!r} must be 90 or 270")
        ui_rotation = 90

    return {
        "passed": len(errors) == 0,
        "errors": errors,
        "warnings": warnings,
        "summary": {
            "default": default_id,
            "remember_last": remember_last_val,
            "timeout": boot.get("timeout"),
            "fallback_timeout": fb_tmo,
            "theme": ui_theme,
            "invert": ui_invert,
            "rotation": ui_rotation,
            "os_ids": os_ids,
            "driver_paths": [d.get("path") for d in drivers],
            "esp_referenced_paths": _collect_esp_paths(doc),
        },
    }


def _collect_esp_paths(doc: dict) -> list[str]:
    """Return every file path that must live on macos_esp (excluding external-volume Linux files)."""
    paths: list[str] = []
    for d in doc.get("driver") or []:
        if d.get("enabled", True) and d.get("path"):
            paths.append(str(d["path"]))
    for a in (doc.get("acpi") or {}).get("add") or []:
        paths.append(str(a))
    for e in doc.get("entry") or []:
        if not e.get("enabled", True):
            continue
        if e.get("volume"):
            # Files live on an external GPT partition (e.g., linux_rootfs), not on macos_esp
            continue
        for key in ("path", "initrd", "dtb", "args_file"):
            if e.get(key):
                paths.append(str(e[key]))
    return paths


_DEFAULT_LINE_RE = re.compile(r'^(\s*default\s*=\s*)(?:"(?:\\.|[^"\\])*"|\'[^\']*\')(\s*(?:#.*)?)$', re.M)
_REMEMBER_LAST_LINE_RE = re.compile(r'^(\s*remember_last\s*=\s*)(?:true|false)(\s*(?:#.*)?)$', re.M)


def set_default_in_toml(text: str, system_id: str) -> str:
    """Update [boot].default (or enable remember_last when system_id=='last') in place."""
    check = validate_unixnu_toml(text)
    if not check["passed"]:
        raise ValueError(f"Invalid unixnu.toml: {check['errors']}")
    target = system_id.strip().lower()
    if target == "last":
        if _REMEMBER_LAST_LINE_RE.search(text):
            updated = _REMEMBER_LAST_LINE_RE.sub(r"\g<1>true\g<2>", text, count=1)
        else:
            updated, count = _DEFAULT_LINE_RE.subn(r"\g<0>\nremember_last = true", text, count=1)
            if count != 1:
                raise ValueError('Could not locate [boot] default = "..." line in unixnu.toml')
        recheck = validate_unixnu_toml(updated)
        if not recheck["passed"] or not recheck["summary"]["remember_last"]:
            raise ValueError(f"Updated unixnu.toml failed re-validation: {recheck['errors']}")
        return updated

    if target not in check["summary"]["os_ids"]:
        raise ValueError(f"System {system_id!r} not in unixnu.toml OS entries {check['summary']['os_ids']}")
    updated, count = _DEFAULT_LINE_RE.subn(rf'\g<1>{_toml_quote(target, "default")}\g<2>', text, count=1)
    if count != 1:
        raise ValueError("Could not locate [boot] default = \"...\" line in unixnu.toml")
    if _REMEMBER_LAST_LINE_RE.search(updated):
        updated = _REMEMBER_LAST_LINE_RE.sub(r"\g<1>false\g<2>", updated, count=1)
    recheck = validate_unixnu_toml(updated)
    if not recheck["passed"] or recheck["summary"]["default"] != target or recheck["summary"]["remember_last"]:
        raise ValueError(f"Updated unixnu.toml failed re-validation: {recheck['errors']}")
    return updated
