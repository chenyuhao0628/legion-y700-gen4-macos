#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Unified Multi-OS Coexistence Toolkit CLI for Lenovo Legion Y700 Gen 4 (TB322FC / elden).

Supports planning, Stage 0 boot_a hooking/signing, UniXNU menu generation,
ESP + Linux helper staging, and offline safety auditing for combinations of:
  - Tier 1 (Production, Locked-BL safe): Android (ZUXOS), macOS 27.3, Mainline Linux (elden-linux)
  - Tier 2 (Experimental, --allow-experimental): iPadOS (UniXNU-elden)
  - Tier 3 (Pre-Alpha / Research, --allow-research): Windows 11 ARM64 (WOA slot + chainload)

Subcommands:
  matrix         Show 5-OS feasibility matrix, maturity tiers, presets, and known blockers
  plan           Carve safe LUN0 4K GPT (LBA 0..5 only, sda1..sda15 verbatim) + qdl XMLs
  menu           Generate, validate, or update default OS in EFI/UniXNU/unixnu.toml
  hook-boot      Hook Stage 0 + BootShim/UEFI onto stock Android v4 boot_a (or standalone GKI v4)
  inspect-boot   Inspect a TB322FC boot_a image (GKI v4, Stage 0 metadata, Pitfall #71, AVB)
  unhook-boot    Recover the byte-exact original Android kernel from a Stage 0 hooked boot_a
  stage          End-to-end offline multi-OS bundle assembly (GPT + boot_a + ESP + Linux kit + runbook)
  doctor         Run full offline preflight redline & consistency audit on a staged bundle
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

# Allow running directly via `python3 scripts/elden_multiboot.py`
_SCRIPT_DIR = Path(__file__).resolve().parent
if str(_SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(_SCRIPT_DIR))

from multiboot.boot_hook_elden import (  # noqa: E402
    DEFAULT_BOARD_TOML,
    build_multiboot_boot_a,
    compose_bootshim_uefi,
    inspect_elden_boot_image,
    load_prebuilt_boot_archive,
    strip_avb_footer_if_present,
    try_unhook_kernel,
)
from multiboot.doctor import audit_multiboot_bundle  # noqa: E402
from multiboot.esp_packager import render_deployment_runbook, stage_multiboot_esp_and_kits  # noqa: E402
from multiboot.gpt_planner import (  # noqa: E402
    MultiBootSizing,
    carve_multiboot_gpt,
    inspect_lun0_gpt,
    write_carve_outputs,
)
from multiboot.menu_builder import (  # noqa: E402
    InstallerMenuSpec,
    LinuxMenuSpec,
    generate_multiboot_unixnu_toml,
    set_default_in_toml,
    validate_unixnu_toml,
)
from multiboot.os_catalog import OS_CATALOG, OS_ORDER, PRESETS, format_matrix_markdown  # noqa: E402


def _resolve_requested_systems(preset: str | None, os_csv: str | None) -> tuple[list[str], str | None]:
    if preset:
        spec = PRESETS[preset]
        return list(spec["systems"]), spec["default"]
    if os_csv:
        items = [x.strip() for x in os_csv.split(",") if x.strip()]
        return items, None
    raise ValueError("Specify either --preset or --os")


def _load_stage0_and_uefi(args) -> tuple[bytes, bytes]:
    if getattr(args, "prebuilt_boot", None):
        pb = load_prebuilt_boot_archive(args.prebuilt_boot)
        stage0_bytes = pb["stage0.bin"]
        bootshim_uefi = compose_bootshim_uefi(pb["boot-inputs/esp-shim.bin"], pb["erhai-esp.fd"])
        return stage0_bytes, bootshim_uefi
    if not getattr(args, "stage0", None):
        raise ValueError("Provide --prebuilt-boot <elden-prebuilt-boot.tar.zst> or --stage0 + (--uefi | --esp-shim + --esp-fd)")
    stage0_bytes = args.stage0.read_bytes()
    if getattr(args, "uefi", None):
        bootshim_uefi = args.uefi.read_bytes()
    elif getattr(args, "esp_shim", None) and getattr(args, "esp_fd", None):
        bootshim_uefi = compose_bootshim_uefi(args.esp_shim.read_bytes(), args.esp_fd.read_bytes())
    else:
        raise ValueError("Provide --uefi OR both --esp-shim and --esp-fd")
    return stage0_bytes, bootshim_uefi


def cmd_matrix(args) -> int:
    if args.json:
        payload = {
            "os_order": list(OS_ORDER),
            "targets": {
                k: {
                    "display_name": v.display_name,
                    "tier": v.tier,
                    "boot_mechanism": v.boot_mechanism,
                    "locked_bl_supported": v.locked_bl_supported,
                    "min_gib": v.min_gib,
                    "recommended_gib_512": v.recommended_gib_512,
                    "recommended_gib_256": v.recommended_gib_256,
                    "partition_names": list(v.partition_names),
                    "gpt_type_guid": v.gpt_type_guid,
                    "unixnu_entry_type": v.unixnu_entry_type,
                    "summary": v.summary,
                    "prerequisites": list(v.prerequisites),
                    "known_blockers": list(v.known_blockers),
                }
                for k, v in OS_CATALOG.items()
            },
            "presets": {k: {"systems": list(v["systems"]), "default": v["default"], "description": v["description"]} for k, v in PRESETS.items()},
        }
        print(json.dumps(payload, indent=2, ensure_ascii=False))
        return 0
    print(format_matrix_markdown())
    print("\nPresets:")
    for name, spec in PRESETS.items():
        print(f"  - {name:<26} ({'+'.join(spec['systems'])}): {spec['description']}")
    return 0


def cmd_plan(args) -> int:
    raw = args.gpt_main.read_bytes()
    if args.inspect_only:
        print(json.dumps(inspect_lun0_gpt(raw, board_toml=args.board_toml), indent=2))
        return 0
    if not args.out_dir:
        raise ValueError("--out-dir is required unless --inspect-only is set")
    systems, _ = _resolve_requested_systems(args.preset, args.os)
    sizing = MultiBootSizing(
        android_gib=args.android_gib,
        linux_gib=args.linux_gib,
        linux_split_data=args.linux_split_data,
        linux_rootfs_name=args.linux_rootfs_name,
        ipados_gib=args.ipados_gib,
        windows_gib=args.windows_gib,
        shared_gib=args.shared_gib,
        esp_mib=args.esp_mib,
        nvram_mib=args.nvram_mib,
        grow_target=args.grow_target,
    )
    carved = carve_multiboot_gpt(
        raw,
        systems,
        board_toml=args.board_toml,
        sizing=sizing,
        allow_experimental=args.allow_experimental,
        allow_research=args.allow_research,
        keep_existing=args.keep_existing,
        boot_slot=args.slot,
        gpt4_path=args.gpt4,
        rawprogram4_path=args.rawprogram4,
    )
    write_carve_outputs(carved, args.out_dir, signed_boot_filename=args.signed_boot_name)
    lay = carved["layout"]
    print(f"PASS: carved TB322FC ({lay['sku_guess']}) multi-OS LUN0 GPT ({' + '.join(lay['systems'])}):")
    for p in lay["partitions"]:
        extra = f" | --disk-size-mib {p['macos_disk_size_mib']}" if "macos_disk_size_mib" in p else ""
        print(f"  {p['partition']:<6} {p['name']:<14} LBA {p['start_sector']:>10}..{p['end_sector']:>10}  {p['size_gib']:>6.2f} GiB  {p['type_guid']}{extra}")
    print(f"Outputs written to: {args.out_dir}")
    return 0


def cmd_menu(args) -> int:
    if args.menu_cmd == "generate":
        systems, preset_def = _resolve_requested_systems(args.preset, args.os)
        text = generate_multiboot_unixnu_toml(
            systems,
            default=args.default or preset_def,
            remember_last=args.remember_last,
            timeout=args.timeout,
            fallback_timeout=args.fallback_timeout,
            theme=args.theme,
            lang=args.lang,
            rotation=args.rotation,
            invert=True if args.invert else (False if args.theme == "minimal" else None),
            include_edl=args.include_edl,
            linux=LinuxMenuSpec(volume=args.linux_rootfs_name),
            installer=InstallerMenuSpec(enabled=args.include_installer),
            allow_experimental=args.allow_experimental,
            allow_research=args.allow_research,
        )
        if args.output:
            args.output.parent.mkdir(parents=True, exist_ok=True)
            args.output.write_text(text, encoding="utf-8")
            print(f"PASS: wrote validated unixnu.toml to {args.output}")
        else:
            sys.stdout.write(text)
        return 0
    if args.menu_cmd == "validate":
        res = validate_unixnu_toml(args.config.read_text(encoding="utf-8"))
        print(json.dumps(res, indent=2))
        return 0 if res["passed"] else 1
    if args.menu_cmd == "set-default":
        updated = set_default_in_toml(args.config.read_text(encoding="utf-8"), args.system)
        args.config.write_text(updated, encoding="utf-8")
        print(f"PASS: set [boot].default = {args.system!r} in {args.config}")
        return 0
    return 2


def cmd_hook_boot(args) -> int:
    stage0_bytes, bootshim_uefi = _load_stage0_and_uefi(args)
    report = build_multiboot_boot_a(
        stage0_bytes=stage0_bytes,
        bootshim_uefi_bytes=bootshim_uefi,
        out_path=args.output,
        android_boot_path=args.android,
        board_toml=args.board_toml,
        gop_toml=args.gop_toml,
        avb_key_path=args.avb_key,
        reference_boot_path=args.reference_boot,
        match_reference_rollback=not args.force_rb0,
        unsigned_avb=args.unsigned_avb,
        raw_only=args.raw_only,
    )
    print(json.dumps(report, indent=2))
    return 0


def cmd_inspect_boot(args) -> int:
    report = inspect_elden_boot_image(args.image.read_bytes(), board_toml=args.board_toml, gop_toml=args.gop_toml)
    print(json.dumps(report, indent=2))
    return 0 if report["passed"] else 1


def cmd_unhook_boot(args) -> int:
    raw = args.image.read_bytes()
    body = strip_avb_footer_if_present(raw)["body"]
    if len(body) < 4096 or body[:8] != b"ANDROID!":
        raise ValueError("Not an Android boot image")
    ksz = int.from_bytes(body[8:12], "little")
    kernel = body[4096 : 4096 + ksz]
    res = try_unhook_kernel(kernel)
    if not res or not res["have_android"] or res["orig_kernel"] is None:
        raise ValueError("Image does not contain a hooked Android kernel")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(res["orig_kernel"])
    print(f"PASS: restored original Android kernel ({len(res['orig_kernel'])} B) to {args.output}")
    return 0


def cmd_stage(args) -> int:
    systems, preset_def = _resolve_requested_systems(args.preset, args.os)
    out_dir: Path = args.out_dir
    out_dir.mkdir(parents=True, exist_ok=True)

    sizing = MultiBootSizing(
        android_gib=args.android_gib,
        linux_gib=args.linux_gib,
        linux_split_data=args.linux_split_data,
        linux_rootfs_name=args.linux_rootfs_name,
        ipados_gib=args.ipados_gib,
        windows_gib=args.windows_gib,
        shared_gib=args.shared_gib,
        esp_mib=args.esp_mib,
        nvram_mib=args.nvram_mib,
        grow_target=args.grow_target,
    )
    carved = carve_multiboot_gpt(
        args.gpt_main.read_bytes(),
        systems,
        board_toml=args.board_toml,
        sizing=sizing,
        allow_experimental=args.allow_experimental,
        allow_research=args.allow_research,
        keep_existing=args.keep_existing,
        boot_slot=args.slot,
        gpt4_path=args.gpt4,
        rawprogram4_path=args.rawprogram4,
    )
    signed_name = (
        "boot-elden-multiboot-signed.img"
        if args.avb_key
        else ("boot-elden-multiboot-unlocked.img" if args.unsigned_avb else "boot-elden-multiboot-raw.img")
    )
    write_carve_outputs(carved, out_dir, signed_boot_filename=signed_name)

    boot_report = None
    if args.prebuilt_boot or args.stage0:
        stage0_bytes, bootshim_uefi = _load_stage0_and_uefi(args)
        use_android = args.android_boot if "android" in carved["layout"]["systems"] else None
        if "android" in carved["layout"]["systems"] and use_android is None:
            raise ValueError("Android is selected: provide --android-boot <stock_boot_a.img> to embed stock Android in Stage 0")
        seal_unsigned = args.unsigned_avb
        seal_raw = args.raw_only or (not args.avb_key and not args.unsigned_avb)
        boot_report = build_multiboot_boot_a(
            stage0_bytes=stage0_bytes,
            bootshim_uefi_bytes=bootshim_uefi,
            out_path=out_dir / signed_name,
            android_boot_path=use_android,
            board_toml=args.board_toml,
            gop_toml=args.gop_toml,
            avb_key_path=args.avb_key,
            reference_boot_path=args.reference_boot or args.android_boot,
            match_reference_rollback=not args.force_rb0,
            unsigned_avb=seal_unsigned,
            raw_only=seal_raw,
        )

    manifest = stage_multiboot_esp_and_kits(
        out_dir=out_dir,
        layout=carved["layout"],
        prebuilt_boot_archive=args.prebuilt_boot,
        unixnu_efi_path=args.unixnu_efi,
        ext4_dxe_path=args.ext4_dxe,
        boot_bin_path=args.boot_bin,
        identity_bin_path=args.identity_bin,
        sensors_pack_path=args.sensors_pack,
        touch_fw_path=args.touch_fw,
        ipados_efi_path=args.ipados_efi,
        windows_efi_path=args.windows_efi,
        default_os=args.default or preset_def,
        remember_last=args.remember_last,
        timeout=args.timeout,
        theme=args.theme,
        lang=args.lang,
        rotation=args.rotation,
        invert=True if args.invert else (False if args.theme == "minimal" else None),
        include_edl=args.include_edl,
        include_installer_entry=args.include_installer,
        build_esp_fat=args.build_esp_fat,
        allow_experimental=args.allow_experimental,
        allow_research=args.allow_research,
    )

    menu_check = validate_unixnu_toml((out_dir / "esp_root/EFI/UniXNU/unixnu.toml").read_text(encoding="utf-8"))
    runbook = render_deployment_runbook(
        carved["layout"],
        boot_report=boot_report,
        esp_built=bool(manifest.get("esp_fat")),
        menu_summary=menu_check["summary"],
    )
    (out_dir / "MULTIBOOT_RUNBOOK.md").write_text(runbook, encoding="utf-8")

    audit = audit_multiboot_bundle(out_dir, board_toml=args.board_toml, gop_toml=args.gop_toml)
    print(json.dumps({"staged_dir": str(out_dir), "systems": carved["layout"]["systems"], "doctor": audit}, indent=2))
    return 0 if audit["passed"] else 1


def cmd_doctor(args) -> int:
    report = audit_multiboot_bundle(
        args.bundle,
        board_toml=args.board_toml,
        gop_toml=args.gop_toml,
        require_user_payloads=args.require_user_payloads,
    )
    print(json.dumps(report, indent=2))
    return 0 if report["passed"] else 1


def _add_os_selection_args(p: argparse.ArgumentParser) -> None:
    grp = p.add_mutually_exclusive_group(required=False)
    grp.add_argument("--preset", choices=tuple(PRESETS), help="Named multi-OS combination preset")
    grp.add_argument("--os", help="Comma-separated OS list (android,macos,linux,ipados,windows)")
    p.add_argument("--allow-experimental", action="store_true", help="Opt in to Tier 2 experimental OSes (ipados)")
    p.add_argument("--allow-research", action="store_true", help="Opt in to Tier 3 research OSes (windows WOA)")


def _add_sizing_args(p: argparse.ArgumentParser) -> None:
    p.add_argument("--android-gib", type=int, default=None, help="Android sda16 userdata GiB (>=16 with android, >=1 placeholder without)")
    p.add_argument("--linux-gib", type=int, default=None, help="Total Linux GiB (>=32)")
    p.add_argument("--linux-split-data", action="store_true", help="Split Linux into 60 GiB linux_rootfs + linux_data")
    p.add_argument("--linux-rootfs-name", default="linux_rootfs", help="Linux root GPT partition name (default: linux_rootfs)")
    p.add_argument("--ipados-gib", type=int, default=None, help="Experimental iPadOS partition GiB (>=32)")
    p.add_argument("--windows-gib", type=int, default=None, help="Research Windows NTFS partition GiB (>=64)")
    p.add_argument("--shared-gib", type=int, default=0, help="Optional shared exFAT data partition GiB (0 or >=4)")
    p.add_argument("--esp-mib", type=int, default=1024, help="macos_esp FAT32 size in MiB (default: 1024)")
    p.add_argument("--nvram-mib", type=int, default=8, help="macos_nvram size in MiB (must be 8)")
    p.add_argument("--grow-target", default="auto", help="OS/partition absorbing remaining space (auto|macos|linux|android|ipados|windows|shared)")
    p.add_argument("--keep-existing", action="store_true", help="Refuse moving/resizing any existing OS partition in input GPT")
    p.add_argument("--slot", choices=("a", "b"), default="a", help="Active Android A/B boot slot on LUN4 (default: a; slot b requires --gpt4 or --rawprogram4)")
    p.add_argument("--gpt4", type=Path, default=None, help="Backed-up LUN4 primary GPT (gpt_main4.bin) to resolve exact boot_a/boot_b LBA")
    p.add_argument("--rawprogram4", type=Path, default=None, help="Optional stock rawprogram4.xml to resolve exact boot_a/boot_b LBA")


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_mat = sub.add_parser("matrix", help="Display TB322FC 5-OS feasibility matrix and presets")
    p_mat.add_argument("--json", action="store_true", help="Emit machine-readable JSON")
    p_mat.set_defaults(func=cmd_matrix)

    p_plan = sub.add_parser("plan", help="Inspect or carve safe LUN0 multi-OS GPT + qdl XMLs")
    p_plan.add_argument("--gpt-main", type=Path, required=True, help="Backed-up LUN0 primary GPT (gpt_main0.bin)")
    p_plan.add_argument("--board-toml", type=Path, default=DEFAULT_BOARD_TOML)
    p_plan.add_argument("--inspect-only", action="store_true", help="Inspect GPT & verify sda1..sda15 without writing")
    p_plan.add_argument("--out-dir", type=Path, help="Output directory")
    p_plan.add_argument("--signed-boot-name", default="boot-elden-multiboot-signed.img")
    _add_os_selection_args(p_plan)
    _add_sizing_args(p_plan)
    p_plan.set_defaults(func=cmd_plan)

    p_menu = sub.add_parser("menu", help="Generate, validate, or update EFI/UniXNU/unixnu.toml")
    msub = p_menu.add_subparsers(dest="menu_cmd", required=True)
    mg = msub.add_parser("generate", help="Generate validated multi-OS unixnu.toml")
    _add_os_selection_args(mg)
    mg.add_argument("--default", help="Default fallback entry ID")
    mg.add_argument("--remember-last", dest="remember_last", action=argparse.BooleanOptionalAction, default=None, help="Remember last started OS in macos_nvram slot 2 (default: enabled for multi-OS)")
    mg.add_argument("--timeout", type=int, default=None, help="Menu countdown seconds (default: 10 for multi-OS, 0 for single-OS)")
    mg.add_argument("--fallback-timeout", type=int, default=15, help="Idle fallback seconds (1..15)")
    mg.add_argument("--theme", choices=("default", "picker", "minimal", "oc-like"), default=None)
    mg.add_argument("--lang", choices=("en", "zh"), default="en")
    mg.add_argument("--rotation", type=int, choices=(90, 270), default=None, help="Portrait GOP to landscape picker rotation (90 or 270)")
    mg.add_argument("--invert", action="store_true", help="Use dark inverted palette for theme='minimal'")
    mg.add_argument("--include-edl", action="store_true", help="Add 9008 (EDL) utility entry (minimal/default/oc-like themes)")
    mg.add_argument("--linux-rootfs-name", default="linux_rootfs")
    mg.add_argument("--include-installer", action="store_true", help="Add on-device installer rescue entry")
    mg.add_argument("-o", "--output", type=Path, help="Output file (stdout if omitted)")
    mv = msub.add_parser("validate", help="Validate an existing unixnu.toml")
    mv.add_argument("config", type=Path)
    md = msub.add_parser("set-default", help="Update [boot].default in place")
    md.add_argument("config", type=Path)
    md.add_argument("system")
    p_menu.set_defaults(func=cmd_menu)

    p_hook = sub.add_parser("hook-boot", help="Build Stage 0 + BootShim/UEFI GKI v4 boot_a image")
    p_hook.add_argument("--prebuilt-boot", type=Path, help="Path to elden-prebuilt-boot.tar.zst")
    p_hook.add_argument("--stage0", type=Path, help="Path to stage0.bin (if not using --prebuilt-boot)")
    p_hook.add_argument("--uefi", type=Path, help="Path to composed BootShim+UEFI image")
    p_hook.add_argument("--esp-shim", type=Path, help="Path to esp-shim.bin (used with --esp-fd)")
    p_hook.add_argument("--esp-fd", type=Path, help="Path to erhai-esp.fd (used with --esp-shim)")
    p_hook.add_argument("--android", type=Path, default=None, help="Stock TB322FC Android v4 boot_a.img to embed")
    p_hook.add_argument("--board-toml", type=Path, default=DEFAULT_BOARD_TOML)
    p_hook.add_argument("--gop-toml", type=Path, default=None)
    p_hook.add_argument("--avb-key", type=Path, default=None, help="AOSP testkey_rsa4096.pem for Route 1 Locked-BL green boot")
    p_hook.add_argument("--reference-boot", type=Path, default=None, help="Reference stock boot_a.img for AVB props & rollback_index")
    p_hook.add_argument("--force-rb0", action="store_true", help="Force rollback_index=0 instead of inheriting reference rollback_index")
    p_hook.add_argument("--unsigned-avb", action="store_true", help="Seal with AVB algorithm=NONE (Route 2 Unlocked BL)")
    p_hook.add_argument("--raw-only", action="store_true", help="Write unsealed GKI v4 payload only")
    p_hook.add_argument("-o", "--output", type=Path, required=True)
    p_hook.set_defaults(func=cmd_hook_boot)

    p_insp = sub.add_parser("inspect-boot", help="Inspect TB322FC Stage 0 & AVB boot_a image")
    p_insp.add_argument("image", type=Path)
    p_insp.add_argument("--board-toml", type=Path, default=DEFAULT_BOARD_TOML)
    p_insp.add_argument("--gop-toml", type=Path, default=None)
    p_insp.set_defaults(func=cmd_inspect_boot)

    p_unh = sub.add_parser("unhook-boot", help="Recover original stock Android kernel from Stage 0 boot_a")
    p_unh.add_argument("image", type=Path)
    p_unh.add_argument("-o", "--output", type=Path, required=True)
    p_unh.set_defaults(func=cmd_unhook_boot)

    p_stg = sub.add_parser("stage", help="Assemble a complete offline multi-OS deployment workspace")
    p_stg.add_argument("--gpt-main", type=Path, required=True, help="Backed-up LUN0 primary GPT (gpt_main0.bin)")
    p_stg.add_argument("--out-dir", type=Path, required=True, help="Bundle output directory")
    p_stg.add_argument("--board-toml", type=Path, default=DEFAULT_BOARD_TOML)
    p_stg.add_argument("--gop-toml", type=Path, default=None)
    p_stg.add_argument("--prebuilt-boot", type=Path, default=None, help="Path to elden-prebuilt-boot.tar.zst")
    p_stg.add_argument("--stage0", type=Path, default=None)
    p_stg.add_argument("--uefi", type=Path, default=None)
    p_stg.add_argument("--esp-shim", type=Path, default=None)
    p_stg.add_argument("--esp-fd", type=Path, default=None)
    p_stg.add_argument("--unixnu-efi", type=Path, default=None)
    p_stg.add_argument("--ext4-dxe", type=Path, default=None)
    p_stg.add_argument("--android-boot", type=Path, default=None, help="Stock TB322FC Android v4 boot_a.img")
    p_stg.add_argument("--avb-key", type=Path, default=None, help="AOSP testkey_rsa4096.pem (Route 1 Locked BL)")
    p_stg.add_argument("--reference-boot", type=Path, default=None)
    p_stg.add_argument("--force-rb0", action="store_true")
    p_stg.add_argument("--unsigned-avb", action="store_true")
    p_stg.add_argument("--raw-only", action="store_true")
    p_stg.add_argument("--boot-bin", type=Path, default=None, help="Optional locally assembled macOS BOOT.BIN")
    p_stg.add_argument("--identity-bin", type=Path, default=None, help="Optional per-device IDENTITY.BIN")
    p_stg.add_argument("--sensors-pack", type=Path, default=None, help="Optional erhai-sensors.pack")
    p_stg.add_argument("--touch-fw", type=Path, default=None, help="Optional local TB322FC novatek_ts_csot_3k_fw.bin -> EFI/UniXNU/touch.bin")
    p_stg.add_argument("--ipados-efi", type=Path, default=None, help="Optional UniXNU-iPadOS.efi")
    p_stg.add_argument("--windows-efi", type=Path, default=None, help="Optional Windows bootmgfw.efi")
    p_stg.add_argument("--default", default=None, help="Default fallback boot entry ID")
    p_stg.add_argument("--remember-last", dest="remember_last", action=argparse.BooleanOptionalAction, default=None, help="Remember last started OS in macos_nvram slot 2 (default: enabled for multi-OS)")
    p_stg.add_argument("--timeout", type=int, default=None)
    p_stg.add_argument("--theme", choices=("picker", "minimal", "default", "oc-like"), default=None, help="UniXNU menu theme (default: picker)")
    p_stg.add_argument("--lang", choices=("en", "zh"), default="en")
    p_stg.add_argument("--rotation", type=int, choices=(90, 270), default=None, help="Portrait GOP to landscape picker rotation (90 or 270)")
    p_stg.add_argument("--invert", action="store_true", help="Use dark inverted palette for theme='minimal'")
    p_stg.add_argument("--include-edl", action="store_true", help="Add 9008 (EDL) utility entry (minimal/default/oc-like themes)")
    p_stg.add_argument("--include-installer", action="store_true")
    p_stg.add_argument("--build-esp-fat", action="store_true", help="Pack 4096B-sector FAT32 esp.fat")
    _add_os_selection_args(p_stg)
    _add_sizing_args(p_stg)
    p_stg.set_defaults(func=cmd_stage)

    p_doc = sub.add_parser("doctor", help="Audit a staged multi-OS bundle against all TB322FC redlines")
    p_doc.add_argument("--bundle", type=Path, required=True, help="Staged multi-OS bundle directory")
    p_doc.add_argument("--board-toml", type=Path, default=DEFAULT_BOARD_TOML)
    p_doc.add_argument("--gop-toml", type=Path, default=None)
    p_doc.add_argument("--require-user-payloads", action="store_true", help="Require the macOS sparse pair and all user-supplied boot files for a full install")
    p_doc.set_defaults(func=cmd_doctor)

    return ap


def main(argv: list[str] | None = None) -> int:
    ap = build_parser()
    args = ap.parse_args(argv)
    try:
        return int(args.func(args))
    except Exception as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
