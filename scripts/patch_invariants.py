#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Static patch-diff invariant, compliance, and kernel-glue lint checks for legion-y700-gen4-macos.

Separated from scripts/verify_release.py so verify_release.py stays focused on binary/artifact
release gates (BOOT.BIN, esp.fat, qdl XML, AVB, project.img, boot-args). Pure behavioral C/C++
invariants live in ASan+UBSan host suites executed by scripts/run_upstream_host_tests.sh.
"""
from __future__ import annotations

import re
from pathlib import Path

# Exact 3 NOTICE-disclosed GPL-2.0-only camera register/CSIPHY headers permitted in patches/v0.17.0-elden/ (Pitfall #58).
GPL_2_0_ONLY_ALLOWLIST = frozenset({
    "drivers/soc/camera/EldenCamssC2.h",
    "drivers/soc/camera/Gc08a8Regs.h",
    "drivers/soc/camera/S5kjnsRegs.h",
})


def load_elden_patch_text(patch_or_dir: Path) -> str:
    """Load unified diff text from either a monolithic .patch file or a subsystem series directory."""
    if patch_or_dir.is_file():
        return patch_or_dir.read_text(encoding="utf-8", errors="replace")
    if not patch_or_dir.is_dir():
        raise FileNotFoundError(f"Patch path not found: {patch_or_dir}")
    series_file = patch_or_dir / "series"
    if not series_file.is_file():
        raise FileNotFoundError(f"Missing series manifest in patch dir: {series_file}")
    series = [
        line.strip()
        for line in series_file.read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ]
    disk = sorted(p.name for p in patch_or_dir.glob("*.patch"))
    if sorted(series) != disk:
        raise ValueError(f"Patch series mismatch in {patch_or_dir}: series={sorted(series)} vs disk={disk}")
    parts: list[str] = []
    for name in series:
        p = patch_or_dir / name
        txt = p.read_text(encoding="utf-8", errors="replace")
        if not txt.strip():
            raise ValueError(f"Empty subsystem patch: {p}")
        parts.append(txt if txt.endswith("\n") else txt + "\n")
    return "".join(parts)


def _extract_patch_section(patch_text: str, rel_path: str) -> str | None:
    marker = f"diff --git a/{rel_path} b/{rel_path}\n"
    idx = patch_text.find(marker)
    if idx < 0:
        return None
    nxt = patch_text.find("\ndiff --git ", idx + len(marker))
    return patch_text[idx:] if nxt < 0 else patch_text[idx:nxt]


def check_thermal_board_source(text: str) -> list[str]:
    """Validate 8.8-inch elden passive thermal trips (block 13.2-inch erhai 118C/88C defaults)."""
    errors: list[str] = []
    # Strip removed diff lines so unified diffs check only active/added thresholds.
    active = "\n".join(
        l[1:] if l.startswith("+") and not l.startswith("+++") else l
        for l in text.splitlines()
        if not (l.startswith("-") and not l.startswith("---"))
    )
    limits = [
        ("cpuPassive", 95000, "8.8-inch elden trips HW thermal reset ~110-115C; keep cpuPassive <= 95C (rec 85C)"),
        ("gpuPassive", 95000, "keep gpuPassive <= 95C (rec 85C)"),
        ("xoPassive0", 65000, "keep xoPassive0 <= 65C (rec 52C)"),
        ("xoPassive1", 70000, "keep xoPassive1 <= 70C (rec 56C)"),
    ]
    found_any = False
    for name, max_mc, hint in limits:
        m = re.search(rf"\b{name}\s*\{{\s*(\d+)\s*,\s*(\d+)\s*\}}", active)
        if m:
            found_any = True
            val = int(m.group(1))
            if val > max_mc:
                errors.append(f"THERMAL REDLINE: {name}={val} mC exceeds {max_mc} mC ({hint})")
    if not found_any:
        errors.append("THERMAL CHECK: could not locate cpuPassive/gpuPassive/xoPassive trips")
    return errors


def check_compose_band_zero_alloc(text: str) -> list[str]:
    """Catch per-frame >32 KB IOMalloc(lineBytes * 16 / lineAlloc) inside NativeGopDisplay::composeBand()."""
    errors: list[str] = []
    active = "\n".join(
        l[1:] if l.startswith("+") and not l.startswith("+++") else l
        for l in text.splitlines()
        if not (l.startswith("-") and not l.startswith("---"))
    )
    bad_patterns = (
        (r"IOMalloc\s*\(\s*lineAlloc\s*\)", "per-frame IOMalloc(lineAlloc) (~194 KB) causes kernel_map contention & TLB shootdowns"),
        (r"IOMalloc\s*\([^)]*lineBytes\s*\*\s*16", "per-frame IOMalloc(lineBytes * 16) (~194 KB) causes kernel_map contention & TLB shootdowns"),
    )
    for pat, msg in bad_patterns:
        if re.search(pat, active):
            errors.append(f"DISPLAY ALLOC REDLINE: {msg}; pre-allocate per-worker buffer at init")
    return errors


def check_bt_vsc_and_ibs_patch(patch_text: str) -> list[str]:
    """Verify WCN7861 Bluetooth patch keeps all 6 _BCM_ByteStreamEventParser VSCs and live capturePeri=true."""
    errors: list[str] = []
    shim = _extract_patch_section(patch_text, "drivers/soc/bluetooth/ErhaiBtHciShim.h")
    bt_cpp = _extract_patch_section(patch_text, "drivers/soc/bluetooth/Sm8750Bluetooth.cpp")
    if shim is not None:
        required_vscs = ("0xfce2", "0xfc4d", "0xfd1b", "0xfd21", "0xfe07", "0xfe64")
        missing = [op for op in required_vscs if op not in shim.lower()]
        if missing:
            errors.append(f"BT VSC REDLINE: ErhaiBtHciShim.h missing _BCM_ByteStreamEventParser VSC(s): {missing}")
    if bt_cpp is not None:
        if "capturePeri = true" not in bt_cpp:
            errors.append("BT IBS REDLINE: Sm8750Bluetooth.cpp missing live H4 'capturePeri = true' for WCN7861 IBS 0xfd->0xfc")
    return errors


def check_aw99706_patch(patch_text: str) -> list[str]:
    """Verify AW99706 backlight patch enforces register whitelist, zero-slider clamp, and clear-on-read inspect."""
    errors: list[str] = []
    bl_cpp = _extract_patch_section(patch_text, "drivers/board/erhai/backlight/Backlight.cpp")
    bl_hdr = _extract_patch_section(patch_text, "drivers/board/erhai/backlight/BacklightLogic.h")
    if bl_cpp is not None:
        if "aw99706WritableReg(" not in bl_cpp:
            errors.append("BACKLIGHT REDLINE: Backlight.cpp missing aw99706WritableReg() register whitelist guard")
        if "kPanel[kMinLevel].code" not in bl_cpp:
            errors.append("BACKLIGHT REDLINE: Backlight.cpp missing awake minimum clamp (kPanel[kMinLevel].code)")
    if bl_hdr is not None:
        if "inspectAw99706(" not in bl_hdr:
            errors.append("BACKLIGHT REDLINE: BacklightLogic.h missing inspectAw99706() clear-on-read safety inspect")
    return errors


def check_wifi_link_cookie_patch(text: str) -> list[str]:
    """Catch WCN7861 paged link-descriptor cookie OOB deref in WifiDp.h (Pitfall #22).

    When idle link descriptors use paged cookies `(((i/32)+0x400)<<9)|(i&31)`,
    raw `cookieOf(...)` is >= 0x80000; multiplying by kDpLinkDescBytes (128) jumps
    +64 MiB past dp.linkVa and triggers an immediate Kernel data abort.
    """
    errors: list[str] = []
    active = "\n".join(
        l[1:] if l.startswith("+") and not l.startswith("+++") else l
        for l in text.splitlines()
        if not (l.startswith("-") and not l.startswith("---"))
    )
    uses_paged = "0x400u" in active or "decodeLinkCookie(" in active
    if not uses_paged:
        return errors
    bad_patterns = (
        (r"dp\.linkVa\s*\+\s*uint64_t\s*\(\s*cookieOf\s*\(", "raw cookieOf() used to index dp.linkVa (+64 MiB OOB panic in countOwnedLinkChain)"),
        (r"const\s+uint32_t\s+index\s*=\s*cookieOf\s*\(\s*e\s*\)\s*;", "raw cookieOf(e) used as link index (breaks isOwnedLinkDesc/reoExc)"),
        (r"const\s+uint32_t\s+index\s*=\s*curHi\s*>>\s*12\s*;", "raw curHi >> 12 used as link index (+64 MiB OOB panic in errDst chain walk)"),
    )
    for pat, msg in bad_patterns:
        if re.search(pat, active):
            errors.append(f"WIFI LINK COOKIE REDLINE: {msg}; decode via decodeLinkCookie()")
    if "decodeLinkCookie(" not in active:
        errors.append("WIFI LINK COOKIE REDLINE: paged 0x400u link cookies active without unified decodeLinkCookie() helper")
    return errors


def check_compose_band_strict_zero_alloc(text: str) -> list[str]:
    """Stage 4 N2 guard: catch ANY per-frame IOMalloc() inside NativeGopDisplay::composeBand()
    (including 24 KB scratchBytes and 12 KB overlayScratch, not just 194 KB lineAlloc)."""
    errors = check_compose_band_zero_alloc(text)
    active = "\n".join(
        l[1:] if l.startswith("+") and not l.startswith("+++") else l
        for l in text.splitlines()
        if not (l.startswith("-") and not l.startswith("---"))
    )
    m = re.search(r"void\s+NativeGopDisplay::composeBand\s*\([^)]*\)\s*\{([\s\S]*?)^\}", active, re.M)
    body = m.group(1) if m else active
    strict_patterns = (
        (r"IOMalloc\s*\(\s*scratchBytes\s*\)", "per-frame IOMalloc(scratchBytes) (24 KB) in composeBand(); pre-allocate per-worker buffer"),
        (r"overlayScratch\s*=\s*static_cast<[^>]+>\s*\(\s*IOMalloc\s*\(", "per-frame IOMalloc(overlayScratch) (12 KB) in composeBand(); pre-allocate per-worker buffer"),
    )
    for pat, msg in strict_patterns:
        if re.search(pat, body):
            errors.append(f"DISPLAY STRICT ALLOC REDLINE: {msg}")
    return errors


def check_virtual_kbd_hid_patch(patch_text: str) -> list[str]:
    """Verify kernel Virtual HID keyboard (EldenVirtualKbdHID 0x1af4:0x4b42 + EldenKbdCtrlHID 0x1af4:0x4b43)
    remains intact so userland EldenKeyboard works with zero TCC and inside Secure Event Input."""
    errors: list[str] = []
    hdr = _extract_patch_section(patch_text, "drivers/board/erhai/touch/VirtualKbdHid.h")
    if not hdr:
        return ["VIRTUAL KBD HID REDLINE: missing drivers/board/erhai/touch/VirtualKbdHid.h in source patch"]
    for tok in (
        "kKbdProductId   = 0x4b42u",
        "kCtrlProductId  = 0x4b43u",
        "kInjectReportId    = 0x07u",
    ):
        if tok not in hdr:
            errors.append(f"VIRTUAL KBD HID REDLINE: VirtualKbdHid.h missing {tok}")
    nt = _extract_patch_section(patch_text, "drivers/board/erhai/touch/Nt36536.cpp")
    for cls in ("EldenVirtualKbdHID", "EldenKbdCtrlHID"):
        if cls not in nt:
            errors.append(f"VIRTUAL KBD HID REDLINE: Nt36536.cpp missing {cls} service registration")
    return errors


def check_wls_rx_whitelist_patch(patch_text: str) -> list[str]:
    """Verify short-edge WLS (0x34) RX whitelist & Lenovo battery identity in ErhaiPower/BatteryWire.h,
    preventing the 1,968-timeout storm (BatteryTimeouts > 0) while preserving ELDEN_POWER_READONLY."""
    errors: list[str] = []
    bw = _extract_patch_section(patch_text, "drivers/soc/power/BatteryWire.h")
    if not bw:
        errors.append("POWER WLS REDLINE: missing drivers/soc/power/BatteryWire.h in source patch")
    elif "PBM_OP_WLS_GET" not in bw:
        errors.append("POWER WLS REDLINE: BatteryWire.h missing PBM_OP_WLS_GET (0x34) RX whitelist (causes BatteryTimeouts storm)")
    ps = _extract_patch_section(patch_text, "drivers/soc/power/PowerSource.cpp")
    if not ps or "lenovo-battmgr" not in ps:
        errors.append("POWER IDENTITY REDLINE: PowerSource.cpp missing Lenovo 'lenovo-battmgr' battery identity")
    return errors


def check_policy_sleep_transition_guard(patch_text: str) -> list[str]:
    """Verify Sm8750Policy/Policy.h wakes display on Screen::off with sm8750-sleep=0 AND cancels
    in-flight display sleep transitions (kSleepTransitionMs) instead of double-sleeping."""
    errors: list[str] = []
    pol = _extract_patch_section(patch_text, "drivers/common/policy/Sm8750Policy/Policy.h")
    if not pol:
        return ["POLICY GUARD: missing drivers/common/policy/Sm8750Policy/Policy.h in source patch"]
    idx_off = pol.find("if (in.screen == Screen::off)")
    idx_sleep_added = pol.find("+    if (!in.sleepOn")
    if idx_off == -1:
        errors.append("POLICY GUARD: Policy.h missing Screen::off wake check")
    if "kSleepTransitionMs" not in pol:
        errors.append("POLICY GUARD: Policy.h missing kSleepTransitionMs pending-sleep cancellation guard")
    if idx_off != -1 and idx_sleep_added != -1 and idx_off > idx_sleep_added:
        errors.append("POLICY GUARD: Screen::off check must precede !in.sleepOn")
    return errors


def check_aw88461_audio_patch(patch_text: str) -> list[str]:
    """Verify dual AW88461 + Secondary MI2S SD1 audio patch enforces anti-burnout attenuation
    (>= 53 with on-chip Hardware RMS AGC HAGCE=1|RMSE=1 + hagc=rms, or >= 107 legacy open-loop),
    sticky fault detection (0x080a), soft-reset recovery (0x55aa), and I2S Sink 0x0700100A / PRM 0x102."""
    errors: list[str] = []
    logic = _extract_patch_section(patch_text, "drivers/soc/audio/Aw88461Logic.h")
    aw_cpp = _extract_patch_section(patch_text, "drivers/soc/audio/Aw88461.cpp")
    uses_hw_rms_agc = bool(logic and "kHagcRmsMask" in logic)
    if not logic:
        errors.append("AUDIO PATCH REDLINE: missing drivers/soc/audio/Aw88461Logic.h in source patch")
    else:
        req_toks = [
            "kChipId        = 0x2308u",
            "kSoftResetVal  = 0x55aau",
            "kSysstFaults     = 0x080au",
            "clampAttenuation(",
            "parseAcfProfile(",
            "sameSha256(",
        ]
        if uses_hw_rms_agc:
            req_toks.extend([
                "kMinHardwareAtten     = 53u",
                "kBitHagce      = 0x0400u",
                "kBitRmse       = 0x0800u",
                "kHagcRmsMask   = kBitHagce | kBitRmse",
                "kDefaultDaccfg1 = 0x3940u",
                "isSafeDaccfg1(",
            ])
        else:
            req_toks.append("kMinHardwareAtten     = 107u")
        for tok in req_toks:
            if tok not in logic:
                errors.append(f"AUDIO PATCH REDLINE: Aw88461Logic.h missing {tok}")
    if aw_cpp:
        for tok in ("loadRuntimeAcf(", "vnode_lookup("):
            if tok not in aw_cpp:
                errors.append(f"AUDIO PATCH REDLINE: Aw88461.cpp missing runtime VFS ACF loader {tok}")
        if uses_hw_rms_agc and "EldenAw88461: stereo running, hagc=rms" not in aw_cpp:
            errors.append("AUDIO PATCH REDLINE: Aw88461.cpp missing 'EldenAw88461: stereo running, hagc=rms' binary gate marker for Hardware RMS AGC")
    aw_py = _extract_patch_section(patch_text, "drivers/soc/audio/aw-profile.py")
    if aw_py:
        if "elden_aw88461_acf_path" not in aw_py:
            errors.append("AUDIO PATCH REDLINE: aw-profile.py missing runtime elden_aw88461_acf_path pin emitter")
        for forbidden in ("elden_aw88461_profile", "LicenseRef-Lenovo-TB322FC-Stock"):
            for ln in aw_py.splitlines():
                if ln.startswith("+") and not ln.startswith("+++") and forbidden in ln:
                    errors.append(f"AUDIO PATCH REDLINE: aw-profile.py must NOT embed compile-time {forbidden} (breaks zero-firmware prebuilt)")
                    break
    ar_h = _extract_patch_section(patch_text, "drivers/soc/audio/Sm8750Audio/Sm8750AudioReach.h")
    if not ar_h or "0x0700100Au" not in ar_h or "0x102u" not in ar_h:
        errors.append("AUDIO PATCH REDLINE: Sm8750AudioReach.h missing I2S Sink 0x0700100A or PRM clock 0x102")
    ar_c = _extract_patch_section(patch_text, "drivers/soc/audio/Sm8750Audio/Sm8750AudioReach.c")
    if not ar_c or "0x08001019u" not in ar_c:
        errors.append("AUDIO PATCH REDLINE: Sm8750AudioReach.c missing PARAM_I2S_INTF 0x08001019")
    return errors


def check_elden_charge_limit_patch(patch_text: str) -> list[str]:
    """Verify Lenovo TB322FC BATTMGR charge-limit & Option 2A patch enforces 0x31 prop=10 ({0, 13000000} uA)
    plus explicit one-shot 0x31 prop=24 = 0 (BATT_CHG_CTRL_EN disable only; value!=0 and 0x61 strictly refused),
    13000000 uA forced restore on stop/poweroff/restart/transport-reset, 45C/42C thermal hold,
    real PE_parse_boot_argn('elden-charge-ctrl') parsing (not comments), and keeps ELDEN_POWER_READONLY."""
    errors: list[str] = []
    hdr = _extract_patch_section(patch_text, "drivers/soc/power/EldenChargeLimit.h")
    if not hdr:
        errors.append("CHARGE LIMIT PATCH REDLINE: missing drivers/soc/power/EldenChargeLimit.h in source patch")
    else:
        for tok in (
            "kEldenFccStockUA = 13000000u",
            "kEldenFccHoldUA = 0u",
            "kEldenBattChgCtrlDisable = 0u",
            "PBM_OP_BATTERY_SET",
            "PbmPropChargeControlLimit",
            "PbmPropBattChgCtrlEn",
            "onTransportReset(",
            "kEldenEmergencySocCenti = 1000u",
            "kEldenOverTempHoldCentiC",
            "kEldenOverTempResumeCentiC",
            "evaluateThermalHold(",
            "evaluateFirmwareProtection(",
        ):
            if tok not in hdr:
                errors.append(f"CHARGE LIMIT PATCH REDLINE: EldenChargeLimit.h missing {tok}")
    ep = _extract_patch_section(patch_text, "drivers/soc/power/ErhaiPower.cpp")
    if not ep:
        errors.append("CHARGE LIMIT PATCH REDLINE: missing drivers/soc/power/ErhaiPower.cpp in source patch")
    else:
        # Strip diff deletions and C/C++ comments so a comment mentioning 'elden-charge-ctrl'
        # can never satisfy the boot-arg parsing check (Pitfall from #60 c117949d).
        ep_active = "\n".join(
            l[1:] if l.startswith("+") and not l.startswith("+++") else l
            for l in ep.splitlines()
            if not (l.startswith("-") and not l.startswith("---"))
        )
        ep_code = re.sub(r"/\*[\s\S]*?\*/", "", ep_active)
        ep_code = re.sub(r"//[^\n]*", "", ep_code)
        for tok in (
            "ELDEN_POWER_READONLY",
            "eldenForceRestoreSync(",
            "kIOMessageSystemWillPowerOff",
            "kIOMessageSystemWillRestart",
            "elden-clear-fw-charge-ctrl",
            "eldenFwCtrlClearReq",
            "kEldenBattChgCtrlDisable",
        ):
            if tok not in ep_code:
                errors.append(f"CHARGE LIMIT PATCH REDLINE: ErhaiPower.cpp missing {tok}")
        if not re.search(r'PE_parse_boot_argn\s*\(\s*"elden-charge-ctrl"', ep_code):
            errors.append(
                'CHARGE LIMIT PATCH REDLINE: ErhaiPower.cpp missing active PE_parse_boot_argn("elden-charge-ctrl", ...) '
                '(comment-only mention does not enable charge control!)'
            )
        if re.search(r"static\s+bool\s+eldenFwCtrlClearReq\s*=\s*true\b", ep_code):
            errors.append(
                "CHARGE LIMIT PATCH REDLINE: eldenFwCtrlClearReq must NOT default to true (never auto-write on boot)"
            )
    bm = _extract_patch_section(patch_text, "drivers/soc/power/protocol/BatteryBattmgr.c")
    if not bm:
        errors.append("CHARGE LIMIT PATCH REDLINE: missing drivers/soc/power/protocol/BatteryBattmgr.c in source patch")
    else:
        bm_active = "\n".join(
            l[1:] if l.startswith("+") and not l.startswith("+++") else l
            for l in bm.splitlines()
            if not (l.startswith("-") and not l.startswith("---"))
        )
        bm_code = re.sub(r"/\*[\s\S]*?\*/", "", bm_active)
        bm_code = re.sub(r"//[^\n]*", "", bm_code)
        if "PbmPropBattChgCtrlEn && value != 0u) return -2" not in bm_code:
            errors.append(
                "CHARGE LIMIT PATCH REDLINE: BatteryBattmgr.c missing value != 0u refusal (-2) for PbmPropBattChgCtrlEn"
            )
        if re.search(r"0x61\b|PBM_OP_LENOVO_SET", bm_code):
            errors.append(
                "CHARGE LIMIT PATCH REDLINE: BatteryBattmgr.c must NEVER enable Lenovo OEM 0x61 SET"
            )
    bw = _extract_patch_section(patch_text, "drivers/soc/power/BatteryWire.h")
    if bw:
        bw_active = "\n".join(
            l[1:] if l.startswith("+") and not l.startswith("+++") else l
            for l in bw.splitlines()
            if not (l.startswith("-") and not l.startswith("---"))
        )
        bw_code = re.sub(r"/\*[\s\S]*?\*/", "", bw_active)
        bw_code = re.sub(r"//[^\n]*", "", bw_code)
        if re.search(r"0x61\b|PBM_OP_LENOVO_SET", bw_code):
            errors.append(
                "CHARGE LIMIT PATCH REDLINE: BatteryWire.h must NEVER accept Lenovo OEM 0x61 SET"
            )
    return errors


def check_touch_se4_dma_patch(patch_text: str) -> list[str]:
    """Enforce Track 3 / Pitfall #54 invariants: isolated Stage-1 SMMU CB (never CB0), zero S2CR write on detach, GCC serialization, automatic bit-bang fallback."""
    errors: list[str] = []
    ej = _extract_patch_section(patch_text, "drivers/board/erhai/touch/ErhaiTouch.json") or ""
    sm = _extract_patch_section(patch_text, "drivers/board/erhai/touch/TouchDmaSmmu.h") or ""
    gs = _extract_patch_section(patch_text, "drivers/board/erhai/touch/GeniSpi.h") or ""
    nt = _extract_patch_section(patch_text, "drivers/board/erhai/touch/Nt36536.cpp") or ""
    if '"org.erhai.driver.ARMPlatformStandIn": "1.0.0"' not in ej:
        errors.append("TOUCH DMA PATCH REDLINE: ErhaiTouch.json missing ARMPlatformStandIn dependency")
    if not sm:
        return errors + ["TOUCH DMA PATCH REDLINE: missing drivers/board/erhai/touch/TouchDmaSmmu.h"]
    for tok in (
        "kTouchSeDmaSid = 0x00a3u",
        "minBank = p.firstS1Bank > 1u ? p.firstS1Bank : 1u",
        "asidInUse(",
        "verifyPageTables(",
        "kGuardIova",
    ):
        if tok not in sm:
            errors.append(f"TOUCH DMA PATCH REDLINE: TouchDmaSmmu.h missing invariant {tok}")
    if "inline bool detach(" in sm and "inline FaultInfo readFault(" in sm:
        detach_body = sm.split("inline bool detach(", 1)[1].split("inline FaultInfo readFault(", 1)[0]
        if "s2crOffset(p.slot)" in detach_body:
            errors.append("TOUCH DMA PATCH REDLINE: detach() must NEVER write S2CR (0x0300006e TB322FC panic)")
    for tok in ("kSpiCmdDmaTxRx", "chooseDmaSpiClock(", "dmaConfigureSe(", "dmaTransfer(", "dmaQuiesce("):
        if tok not in gs:
            errors.append(f"TOUCH DMA PATCH REDLINE: GeniSpi.h missing {tok}")
    for tok in (
        "#include <Sm8750SmmuLock.h>",
        "Sm8750AppsSmmuGuard",
        'bootArgU32("elden-touch-dma", 0u)',
        "smmuMmioWr(",
        "fallbackToBitbang(",
        "dmaEnsureSmmuReady(",
    ):
        if tok not in nt:
            errors.append(f"TOUCH DMA PATCH REDLINE: Nt36536.cpp missing {tok}")
    return errors


def _iter_patch_sections(patch_text: str) -> list[tuple[str, str]]:
    """Split unified diff text into [(rel_path, section_text), ...]."""
    sections: list[tuple[str, str]] = []
    matches = list(re.finditer(r"^diff --git a/([^\n]+) b/([^\n]+)$", patch_text, re.M))
    for i, m in enumerate(matches):
        rel_path = m.group(2)
        start = m.start()
        end = matches[i + 1].start() if i + 1 < len(matches) else len(patch_text)
        sections.append((rel_path, patch_text[start:end]))
    return sections


def _active_diff_code(section: str, *, added_only: bool = False) -> str:
    """Extract active (or added-only) lines from a unified diff section with C/C++ comments stripped."""
    lines: list[str] = []
    for line in section.splitlines():
        if added_only:
            if line.startswith("+") and not line.startswith("+++"):
                lines.append(line[1:])
        else:
            if line.startswith("-") and not line.startswith("---"):
                continue
            if line.startswith("+") and not line.startswith("+++"):
                lines.append(line[1:])
            elif line.startswith(" "):
                lines.append(line[1:])
            elif not line.startswith(("diff --git ", "index ", "--- ", "+++ ", "@@ ")):
                lines.append(line)
    raw = "\n".join(lines)
    raw = re.sub(r"/\*[\s\S]*?\*/", "", raw)
    return re.sub(r"//[^\n]*", "", raw)


def check_patch_license_and_redlines(
    patch_text: str,
    *,
    tools_dir: Path | None = None,
    notice_text: str | None = None,
) -> list[str]:
    """Static license & hardware redline scan across patches/v0.15.0-elden/ and tools/ (Pitfall #58).

    Enforces:
      (a) Zero GPL-2.0/GPLv2/GPL-3.0/MPL-2.0/AGPL/LGPL contamination in added lines of patches
          (outside the exact 3 NOTICE-disclosed GPL-2.0-only camera register headers) and tools/.
      (b) Zero Lenovo BATTMGR OEM 0x61 / PBM_OP_LENOVO_SET writes across all drivers/soc/power/
          and zero boot-time auto-clear of 0x31 prop=24=0 (eldenFwCtrlClearReq).
      (c) Zero hardcoded apps-smmu 0x0300006e or CB0/slot-7 bypass hacks in touch SE-DMA code.
      (d) Zero Aw88261.o / ErhaiPump re-introduction in drivers/soc/audio/compile.py or collection.py.
    """
    errors: list[str] = []
    forbidden_any_re = re.compile(
        r"\b(?:GPL-3\.0(?:-only|-or-later)?|GPLv3|MPL-2\.0|AGPL(?:v3|-3\.0)?|LGPL-?[23](?:\.[01])?)\b",
        re.I,
    )
    gpl2_re = re.compile(r"\b(?:GPL-2\.0(?:-only|-or-later)?|GPLv2)\b", re.I)
    gpl2_non_only_re = re.compile(r"\b(?:GPL-2\.0-or-later|GPLv2|GPL-2\.0(?!-only\b))\b", re.I)

    sections = _iter_patch_sections(patch_text)
    sec_map = {p: s for p, s in sections}

    # (a) Added-line license scan on all patch sections
    for rel_path, sec in sections:
        added_lines = [l[1:] for l in sec.splitlines() if l.startswith("+") and not l.startswith("+++")]
        added_text = "\n".join(added_lines)
        m_any = forbidden_any_re.search(added_text)
        if m_any:
            errors.append(
                f"LICENSE REDLINE in patch {rel_path}: forbidden license marker '{m_any.group(0)}' in added lines"
            )
        if rel_path in GPL_2_0_ONLY_ALLOWLIST:
            m_non_only = gpl2_non_only_re.search(added_text)
            if m_non_only:
                errors.append(
                    f"LICENSE REDLINE in allowlisted {rel_path}: found '{m_non_only.group(0)}' "
                    f"(only exact 'GPL-2.0-only' is permitted in NOTICE-disclosed camera register headers)"
                )
        else:
            m_gpl2 = gpl2_re.search(added_text)
            if m_gpl2:
                errors.append(
                    f"LICENSE REDLINE in patch {rel_path}: unexpected '{m_gpl2.group(0)}' in added lines "
                    f"(only NOTICE-disclosed {sorted(GPL_2_0_ONLY_ALLOWLIST)} may carry GPL-2.0-only)"
                )

    if tools_dir is not None and tools_dir.is_dir():
        skip_exts = {".png", ".jpg", ".jpeg", ".gif", ".webp", ".icns", ".ico", ".pdf", ".o", ".dylib"}
        for p in sorted(tools_dir.rglob("*")):
            if not p.is_file() or p.suffix.lower() in skip_exts or ".build" in p.parts or "build" in p.parts:
                continue
            txt = p.read_text(encoding="utf-8", errors="replace")
            m = forbidden_any_re.search(txt) or gpl2_re.search(txt)
            if m:
                errors.append(
                    f"LICENSE REDLINE in tools/{p.relative_to(tools_dir)}: forbidden license marker '{m.group(0)}'"
                )

    if notice_text is not None:
        for rel_path in sorted(GPL_2_0_ONLY_ALLOWLIST):
            base = Path(rel_path).name
            if base not in notice_text:
                errors.append(f"LICENSE DISCLOSURE REDLINE: NOTICE missing GPL-2.0-only disclosure for {base}")

    # (b) BATTMGR OEM 0x61 writes & boot-time auto 0x31 prop=24=0 clears across all drivers/soc/power/
    oem61_re = re.compile(r"\b(?:PBM_OP_LENOVO_SET|0x0*61(?:u|ul|ull)?)\b", re.I)
    clear_true_re = re.compile(
        r"\beldenFwCtrlClearReq\s*(?:=\s*true|\{\s*true\s*\})"
        r"|__atomic_store_n\s*\(\s*&\s*(?:erhaipower::)?eldenFwCtrlClearReq\s*,\s*true\b"
    )
    non_setprop_fn_re = re.compile(r"\b(?:bool\s+start|void\s+(?:stop|reset|worker|charge))\s*\(")
    for rel_path, sec in sections:
        if not rel_path.startswith("drivers/soc/power/") or "/tests/" in rel_path:
            continue
        code = _active_diff_code(sec)
        if oem61_re.search(code):
            errors.append(
                f"POWER REDLINE in {rel_path}: forbidden Lenovo OEM BATTMGR 0x61 / PBM_OP_LENOVO_SET write marker"
            )
        if rel_path == "drivers/soc/power/ErhaiPower.cpp":
            for hunk in re.split(r"(?m)^(?=@@ )", sec):
                if not hunk.startswith("@@ "):
                    continue
                hunk_code = _active_diff_code(hunk)
                sp_idx = hunk_code.find("setProperties(")
                for m_true in clear_true_re.finditer(hunk_code):
                    in_setprops = (
                        sp_idx >= 0
                        and m_true.start() > sp_idx
                        and not non_setprop_fn_re.search(hunk_code[sp_idx : m_true.start()])
                    )
                    if not in_setprops:
                        errors.append(
                            "POWER REDLINE in drivers/soc/power/ErhaiPower.cpp: "
                            "eldenFwCtrlClearReq may ONLY be set true inside ErhaiPower::setProperties() "
                            "(never at boot/start/reset/stop/worker)"
                        )
                        break

    # (c) Hardcoded apps-smmu 0x0300006e / CB0 / slot-7 bypass hacks in touch SE-DMA code
    for rel_path, sec in sections:
        if not rel_path.startswith("drivers/board/erhai/touch/") or "/tests/" in rel_path:
            continue
        code = _active_diff_code(sec)
        for pat, desc in (
            (r"\b0x0?300006eu?\b", "hardcoded opaque firmware S2CR 0x0300006e (triggers TB322FC external abort panic)"),
            (r"\bcbOffset\s*\(\s*0u?\s*\)", "hardcoded SMMU CB0 reuse (forbidden; must allocate unused bank >= 1)"),
            (r"\b(?:s2crOffset|smrOffset)\s*\(\s*7u?\s*\)", "hardcoded SMMU slot 7 hack (must dynamically allocate unused slot)"),
            (r"\bkS2crTypeBypass\b", "hardcoded SMMU bypass S2CR hack (must use isolated Stage-1 CB)"),
        ):
            if re.search(pat, code, re.I):
                errors.append(f"TOUCH SMMU REDLINE in {rel_path}: {desc}")

    # (d) Aw88261.o / ErhaiPump re-introduction in compile.py / collection.py (both sections mandatory)
    if "drivers/soc/audio/compile.py" not in sec_map:
        errors.append("AUDIO BUILD REDLINE: missing drivers/soc/audio/compile.py in patch")
    else:
        ac_code = _active_diff_code(sec_map["drivers/soc/audio/compile.py"])
        m_elden_aud = re.search(
            r"if\s+(?:board(?:_name)?|os\.environ\.get\(['\"]ERHAI_BOARD['\"][^)]*\))\s*==\s*['\"]elden['\"]:([\s\S]*?)(?:\n\s*else:|$)",
            ac_code,
        )
        if not m_elden_aud:
            errors.append("AUDIO BUILD REDLINE: drivers/soc/audio/compile.py missing explicit board == 'elden' branch")
        else:
            eb = "\n".join(line.split("#", 1)[0] for line in m_elden_aud.group(1).splitlines())
            if "Aw88461.cpp" not in eb:
                errors.append("AUDIO BUILD REDLINE: drivers/soc/audio/compile.py elden branch missing Aw88461.cpp")
            if "Aw88261" in eb:
                errors.append("AUDIO BUILD REDLINE: drivers/soc/audio/compile.py elden branch must NEVER compile Aw88261!")
    if "tools/build-support/collection.py" not in sec_map:
        errors.append("COLLECTION REDLINE: missing tools/build-support/collection.py in patch")
    else:
        col_code = _active_diff_code(sec_map["tools/build-support/collection.py"])
        m_ban = re.search(r"_ELDEN_BANNED\s*=\s*frozenset\(\{([^}]*)\}\)", col_code)
        if not m_ban or "ErhaiPump" not in m_ban.group(1):
            errors.append("COLLECTION REDLINE: tools/build-support/collection.py missing 'ErhaiPump' inside _ELDEN_BANNED")
        for tok, desc in (
            ("(_aud_dir / 'Aw88261.o').exists()", "Aw88261.o link refusal"),
            ("(_aud_dir / 'Aw88461.o').is_file()", "Aw88461.o presence check"),
        ):
            if tok not in col_code:
                errors.append(f"COLLECTION REDLINE: tools/build-support/collection.py missing {desc}")

    return errors


def check_xnu_macro_collisions_patch(patch_text: str) -> list[str]:
    """Reject XNU osfmk/arm/machine_routines.h macro collisions (e.g. typename CacheClean/CacheInval) in C++ patches (#22, Pitfall #58)."""
    errors: list[str] = []
    macros = (
        r"(?:CacheConfig(?:CCSIDR|Size)?|CacheControl(?:Enable)?|"
        r"CacheClean(?:Inv|Region|Flush|FlushRegion)?|CacheInval|CacheShutdown)"
    )
    decl_re = re.compile(rf"\b(?:typename|class|struct|enum|using)\s+({macros})\b")
    param_re = re.compile(
        rf"[(,]\s*(?:const\s+)?({macros})(?:\s+const)?(?:\s*[&*]+|\s+)[A-Za-z_][A-Za-z0-9_]*\s*(?:[,)=]|$)"
    )
    for rel_path, sec in _iter_patch_sections(patch_text):
        if not rel_path.startswith("drivers/") or "/tests/" in rel_path:
            continue
        if not rel_path.endswith((".h", ".hpp", ".c", ".cc", ".cpp", ".mm")):
            continue
        code = _active_diff_code(sec, added_only=True)
        for pat in (decl_re, param_re):
            m = pat.search(code)
            if m:
                errors.append(
                    f"XNU MACRO COLLISION REDLINE in {rel_path}: identifier '{m.group(1)}' collides with "
                    f"XNU osfmk/arm/machine_routines.h #define macro (rename e.g. CleanFn/InvFn)"
                )
                break
    return errors


def check_turnip_metal_texture_usage_patch(patch_text: str) -> list[str]:
    """Ensure TurnipMetal Texture.mm resolves MTLTextureUsageUnknown (0) to 0x17 in -(MTLTextureUsage)usage
    without mutating internal _shape.usage (which breaks UBWC anyView & YCbCr/XR read-only surfaces, Pitfall #61)."""
    errors: list[str] = []
    sec = _extract_patch_section(patch_text, "userland/metal/driver/Texture.mm")
    if not sec:
        return ["TURNIP METAL USAGE GUARD: missing userland/metal/driver/Texture.mm in elden patch (Pitfall #61)"]
    added = _active_diff_code(sec, added_only=True)
    for tok in (
        "_shape.usage ?:",
        "MTLTextureUsageShaderRead",
        "MTLTextureUsageShaderWrite",
        "MTLTextureUsageRenderTarget",
        "MTLTextureUsagePixelFormatView",
    ):
        if tok not in added:
            errors.append(
                f"TURNIP METAL USAGE GUARD: userland/metal/driver/Texture.mm missing '{tok}' in -(MTLTextureUsage)usage (Pitfall #61)"
            )
    if re.search(r"\.usage\s*=\s*descriptor\.usage\s*\?:", added):
        errors.append(
            "TURNIP METAL USAGE GUARD: do not overwrite _shape.usage in shapeOf() (breaks UBWC anyView & coded YCbCr/XR surfaces)"
        )
    return errors


def check_camera_auto_rotate_patch(patch_text: str) -> list[str]:
    """Ensure ErhaiCameraExtension.m follows live built-in display 90/270 rotation via cfprefsd
    and keeps unified TB322FC parity (rotate180=0 at 270 deg, rotate180=1 at 90 deg for BOTH front & rear, Pitfall #62)."""
    errors: list[str] = []
    sec = _extract_patch_section(patch_text, "userland/camera-extension/ErhaiCameraExtension.m")
    if not sec:
        return ["CAMERA AUTO-ROTATE GUARD: missing userland/camera-extension/ErhaiCameraExtension.m in elden patch (Pitfall #62)"]
    added = _active_diff_code(sec, added_only=True)
    for tok in (
        "erhaiPreferredAutoRotate",
        "erhaiBuiltinDisplayRotationDeg",
        "erhaiEffectiveRotate180",
        "com.apple.windowserver.displays",
        "4E474F50-4449-5350-0000-000000008750",
        "erhaiIspDenoiseReset",
        "erhaiIspRenderCoreChromatix",
    ):
        if tok not in added:
            errors.append(
                f"CAMERA AUTO-ROTATE GUARD: ErhaiCameraExtension.m missing '{tok}' (Pitfall #62)"
            )
    return errors


def check_build_board_forwarding_patch(patch_text: str, *, repo_root: Path | None = None) -> list[str]:
    """Ensure boards/elden/elden.dts is present and tools/build forwards ERHAI_BOARD into Docker with board-isolated cache keys (Pitfall #63)."""
    errors: list[str] = []
    dts = _extract_patch_section(patch_text, "boards/elden/elden.dts")
    if not dts:
        candidates: list[Path] = []
        if repo_root is not None:
            candidates.append(repo_root / "boards/elden/elden.dts")
        here_root = Path(__file__).resolve().parent.parent
        candidates.append(here_root / "boards/elden/elden.dts")
        candidates.append(here_root.parent / "legion-y700-gen4-macos/boards/elden/elden.dts")
        for cand in candidates:
            if cand.is_file():
                dts = cand.read_text(encoding="utf-8", errors="replace")
                break
    if not dts:
        errors.append("BUILD BOARD-LEAK GUARD: missing boards/elden/elden.dts (Pitfall #63)")
    else:
        for tok in (
            "/* XNU_RAM_REG */",
            "ramoops@c2000000",
            "0xc2000000",
            "0x400000",
            "0xfc800000",
            "lost-reg-mem@9b09c000",
            "lost-reg-mem2@9eb80000",
        ):
            if tok not in dts:
                errors.append(f"BUILD BOARD-LEAK GUARD: boards/elden/elden.dts missing '{tok}' (Pitfall #63)")
    tb = _extract_patch_section(patch_text, "tools/build")
    if tb:
        has_legacy = (
            "def _board_env_args():" in tb
            and tb.count("*_board_env_args()") >= 5
            and "ERHAI_BOARD" in tb
            and "ELDEN_MODULES" in tb
        )
        has_v017 = (
            "*board_files()['docker_args']()" in tb
            and "ERHAI_BOARD" in tb
            and "ELDEN_MODULES" in tb
        )
        if not (has_legacy or has_v017):
            errors.append(
                "BUILD BOARD-LEAK GUARD: tools/build must forward ERHAI_BOARD & ELDEN_MODULES into Docker builders "
                "(via *board_files()['docker_args']() or *_board_env_args(), Pitfall #63)"
            )
    else:
        errors.append("BUILD BOARD-LEAK GUARD: missing tools/build in elden patch (Pitfall #63)")
    aud = _extract_patch_section(patch_text, "tools/build-support/audio.py")
    if not aud or "meta['erhai_board'] = board_name" not in aud:
        errors.append("BUILD BOARD-LEAK GUARD: tools/build-support/audio.py missing board-isolated compiler_inputs cache key (Pitfall #63)")
    desk = _extract_patch_section(patch_text, "tools/build-support/desktop.py")
    if not desk or "Library/Firmware/Sm8750Video-elden" not in desk:
        errors.append("BUILD BOARD-LEAK GUARD: tools/build-support/desktop.py missing Sm8750Video-elden Project staging (Pitfall #63)")
    vs = _extract_patch_section(patch_text, "userland/video-service/build.py")
    if vs is not None and "ERHAI_BOARD" not in vs and "BOARD" not in vs:
        errors.append("BUILD BOARD-LEAK GUARD: userland/video-service/build.py missing ERHAI_BOARD board.toml selection (Pitfall #63)")
    return errors


def check_usb_sleep_hold_and_bt_park_patch(patch_text: str) -> list[str]:
    """Ensure Sm8750Policy inhibits powerd auto-sleep while USB host/DP dock is active and Sm8750Bluetooth handles WCN7861 IBS park + runtime kill-switch (Pitfall #64)."""
    errors: list[str] = []
    pol = _extract_patch_section(patch_text, "drivers/common/policy/Sm8750Policy/Sm8750Policy.cpp")
    if not pol:
        errors.append("USB SLEEP HOLD GUARD: missing Sm8750Policy.cpp in elden patch (Pitfall #64)")
    else:
        pol_added = _active_diff_code(pol, added_only=True)
        for tok in (
            "syncUsbSleepHold",
            "createPMAssertion",
            "org.elden.policy.usbhost-dock",
            "cancelSystemSleep",
            "sm8750-policy-usb-sleep-hold",
            "sm8750-policy-display-sleep-seq",
            "Sm8750UsbHost",
            "Sm8750Dp",
        ):
            if tok not in pol_added:
                errors.append(f"USB SLEEP HOLD GUARD: Sm8750Policy.cpp missing '{tok}' (Pitfall #64)")
    usb = _extract_patch_section(patch_text, "drivers/soc/usb/host/Sm8750UsbHost/Sm8750UsbHost.cpp")
    if not usb or "messageClients(kIOMessageServicePropertyChange" not in _active_diff_code(usb, added_only=True):
        errors.append("USB SLEEP HOLD GUARD: Sm8750UsbHost.cpp missing messageClients notification on role change (Pitfall #64)")
    dp = _extract_patch_section(patch_text, "drivers/soc/dp/Sm8750Dp.cpp")
    if not dp or "messageClients(kIOMessageServicePropertyChange" not in _active_diff_code(dp, added_only=True):
        errors.append("USB SLEEP HOLD GUARD: Sm8750Dp.cpp missing messageClients notification on AltMode/HPD change (Pitfall #64)")
    bth = _extract_patch_section(patch_text, "drivers/soc/bluetooth/BtBringup.h")
    if not bth:
        errors.append("BT PARK GUARD: missing BtBringup.h in elden patch (Pitfall #64)")
    else:
        bth_added = _active_diff_code(bth, added_only=True)
        for tok in ("bool parkAllowed = true", "p.chipSleeping = true;"):
            if tok not in bth_added:
                errors.append(f"BT PARK GUARD: BtBringup.h missing '{tok}' (Pitfall #64)")
    btc = _extract_patch_section(patch_text, "drivers/soc/bluetooth/Sm8750Bluetooth.cpp")
    if not btc:
        errors.append("BT PARK GUARD: missing Sm8750Bluetooth.cpp in elden patch (Pitfall #64)")
    else:
        btc_added = _active_diff_code(btc, added_only=True)
        for tok in ('"sm8750-bt-park"', '"sm8750_bt_park"', "sysctlBtPark"):
            if tok not in btc_added:
                errors.append(f"BT PARK GUARD: Sm8750Bluetooth.cpp missing '{tok}' (Pitfall #64)")
    return errors


def check_video_pre_pas_powerdown_and_project_mount_patch(patch_text: str) -> list[str]:
    """Ensure desktop.py strictly stages Sm8750Video-elden without erhai fallback, and VideoBringup.h
    tears down VPU power/clocks/SMMU/DMA before latching quarantineReason on pre-PAS firmware errors (Pitfall #66)."""
    errors: list[str] = []
    desk = _extract_patch_section(patch_text, "tools/build-support/desktop.py")
    if not desk:
        errors.append("VIDEO PROJECT-MOUNT GUARD: missing tools/build-support/desktop.py in elden patch (Pitfall #66)")
    else:
        desk_added = _active_diff_code(desk, added_only=True)
        if "('Library/Firmware/Sm8750Video-elden' if os.environ.get('ERHAI_BOARD') == 'elden' else 'Library/Firmware/Sm8750Video')" not in desk_added:
            errors.append(
                "VIDEO PROJECT-MOUNT GUARD: desktop.py missing Sm8750Video-elden conditional PROJECT_MOUNTS entry (Pitfall #66)"
            )
        if "boards/erhai/board.toml" in desk_added:
            errors.append(
                "VIDEO PROJECT-MOUNT GUARD: desktop.py must not silently fall back to boards/erhai/board.toml (Pitfall #66)"
            )
    vb = _extract_patch_section(patch_text, "drivers/soc/video/VideoBringup.h")
    if not vb:
        errors.append("VIDEO PRE-PAS TEARDOWN GUARD: missing drivers/soc/video/VideoBringup.h in elden patch (Pitfall #66)")
    else:
        vb_added = _active_diff_code(vb, added_only=True)
        for tok in (
            "prePasFwFail",
            "stepNo >= kStepFwFile && stepNo <= kStepFwMeta",
            "!fst.initDone && !fst.loaded && !watchdogSeen && !rep.fsr",
        ):
            if tok not in vb_added:
                errors.append(f"VIDEO PRE-PAS TEARDOWN GUARD: VideoBringup.h missing '{tok}' (Pitfall #66)")
        has_v15_q = (
            "if (opt.level == 6 && !prePasFwFail) quarantineReason = rc;" in vb_added
            and "if (opt.level == 6 && prePasFwFail) quarantineReason = teardownRc ? teardownRc : rc;" in vb_added
        )
        has_v17_f = (
            "if (opt.level == 6 && !prePasFwFail) failure = rc;" in vb_added
            and "if (opt.level == 6 && prePasFwFail)" in vb_added
            and "failure = teardownRc ? teardownRc : rc;" in vb_added
        )
        if not (has_v15_q or has_v17_f):
            errors.append(
                "VIDEO PRE-PAS TEARDOWN GUARD: VideoBringup.h missing prePasFwFail teardown-before-quarantine/failure latch (Pitfall #66)"
            )
    vbt = _extract_patch_section(patch_text, "drivers/soc/video/tests/bringup_host.cpp")
    if not vbt:
        errors.append(
            "VIDEO PRE-PAS TEARDOWN GUARD: missing drivers/soc/video/tests/bringup_host.cpp regression test in elden patch (Pitfall #66)"
        )
    else:
        vbt_added = _active_diff_code(vbt, added_only=True)
        for tok in (
            "level-6 pre-PAS firmware failure powers down cleanly",
            "x.m->allOff() && !x.b->pst.on && !x.b->dmaHeld",
        ):
            if tok not in vbt_added:
                errors.append(f"VIDEO PRE-PAS TEARDOWN GUARD: bringup_host.cpp missing '{tok}' (Pitfall #66)")
    return errors


def check_cursor_superseded_retire_and_show_dirty_patch(patch_text: str) -> list[str]:
    """Ensure NativeGopDisplay retires superseded unstarted cursor-only swaps cleanly (completing/releasing
    IOFence & releasing/nulling IOSurface* BEFORE swap_complete_gated(false) so IOMFB's hardcoded non-virtual
    surface_unmap() cannot underflow _wireCount/prepareCount) and Sm8750Dpu accepts kSm8750DpuCursorShowDirty
    in both checkCursor() and prepareCursor() (Issue #5, Pitfall #67)."""
    errors: list[str] = []
    gc = _extract_patch_section(patch_text, "drivers/soc/display/NativeGopDisplay/GopCompose.h")
    if not gc:
        errors.append("HW CURSOR POOL GUARD: missing NativeGopDisplay/GopCompose.h in elden patch (Pitfall #67)")
    else:
        gc_added = _active_diff_code(gc, added_only=True)
        for tok in (
            "bool cursorOnly = false;",
            "takeSupersededCursor(uint64_t takenSerial",
        ):
            if tok not in gc_added:
                errors.append(f"HW CURSOR POOL GUARD: GopCompose.h missing '{tok}' (Pitfall #67)")

    ngd = _extract_patch_section(patch_text, "drivers/soc/display/NativeGopDisplay/NativeGopDisplay.cpp")
    if not ngd:
        errors.append("HW CURSOR POOL GUARD: missing NativeGopDisplay/NativeGopDisplay.cpp in elden patch (Pitfall #67)")
    else:
        ngd_added = _active_diff_code(ngd, added_only=True)
        for tok in (
            "static constexpr size_t kSwapLayerFence = 3304;",
            '__asm("__ZN7IOFence8completeEi")',
            '__asm("__ZN25IOMobileFramebufferLegacy19swap_complete_gatedEb")',
            "takeSupersededCursor(fTakenSerial, superseded",
            "releaseSwapSurfacesForDrop(oldSwap);",
            "iomfbSwapCompleteGated(this, false);",
            "ioFenceComplete(fence, kIOReturnSuccess);",
            "kSm8750DpuCursorShowDirty",
        ):
            if tok not in ngd_added:
                errors.append(f"HW CURSOR POOL GUARD: NativeGopDisplay.cpp missing '{tok}' (Pitfall #67)")
        rel_idx = ngd_added.find("releaseSwapSurfacesForDrop(oldSwap);")
        cmp_idx = ngd_added.find("iomfbSwapCompleteGated(this, false);")
        if rel_idx >= 0 and cmp_idx >= 0 and rel_idx > cmp_idx:
            errors.append(
                "HW CURSOR POOL GUARD: releaseSwapSurfacesForDrop(oldSwap) must run BEFORE "
                "iomfbSwapCompleteGated(this, false) to avoid surface_unmap() _wireCount underflow panic (Pitfall #67)"
            )

    fc = _extract_patch_section(patch_text, "drivers/soc/display/Sm8750Dpu/Sm8750DpuFlipClient.h")
    if not fc or "kSm8750DpuCursorShowDirty = 3" not in _active_diff_code(fc, added_only=True):
        errors.append("HW CURSOR POOL GUARD: Sm8750DpuFlipClient.h missing kSm8750DpuCursorShowDirty = 3 (Pitfall #67)")

    df = _extract_patch_section(patch_text, "drivers/soc/display/Sm8750Dpu/DpuFlip.h")
    if not df:
        errors.append("HW CURSOR POOL GUARD: missing Sm8750Dpu/DpuFlip.h in elden patch (Pitfall #67)")
    else:
        df_added = _active_diff_code(df, added_only=True)
        if df_added.count("c.op != kSm8750DpuCursorShow && c.op != kSm8750DpuCursorShowDirty") < 2:
            errors.append(
                "HW CURSOR POOL GUARD: DpuFlip.h must accept kSm8750DpuCursorShowDirty in BOTH "
                "checkCursor() and prepareCursor() (Pitfall #67)"
            )
        if "pc.target.dirtyPixels" not in df_added:
            errors.append("HW CURSOR POOL GUARD: DpuFlip.h curNewProgram missing pc.target.dirtyPixels (Pitfall #67)")

    gh = _extract_patch_section(patch_text, "drivers/soc/display/NativeGopDisplay/tests/gop_host.cpp")
    if gh and "testSupersededCursorInFlight" not in _active_diff_code(gh, added_only=True) and "overlayChanged" not in _active_diff_code(gh):
        errors.append("HW CURSOR POOL GUARD: gop_host.cpp missing superseded/overlayChanged regression test (Pitfall #67)")

    dfh = _extract_patch_section(patch_text, "drivers/soc/display/Sm8750Dpu/tests/dpu_flip_host.cpp")
    if dfh and "kSm8750DpuCursorShowDirty" not in _active_diff_code(dfh) and "scaleReady" not in _active_diff_code(dfh) and "2-LM" not in dfh:
        errors.append("HW CURSOR POOL GUARD: dpu_flip_host.cpp missing cursor/2-LM regression test (Pitfall #67)")
    return errors


def check_usb_power_only_pd_charger_patch(patch_text: str) -> list[str]:
    """Ensure Sm8750UsbHost keeps pure power-only PD wall chargers (provider=0, PD, partnerFlags=0)
    in Device mode so they neither wake xHCI nor assert Sm8750Policy sm8750-policy-usb-sleep-hold
    (Pitfall #69)."""
    errors: list[str] = []
    pr = _extract_patch_section(patch_text, "drivers/soc/usb/host/Sm8750UsbHost/PortRole.h")
    cpp = _extract_patch_section(patch_text, "drivers/soc/usb/host/Sm8750UsbHost/Sm8750UsbHost.cpp")
    cpp_added = _active_diff_code(cpp, added_only=True) if cpp else ""
    uses_v17_port_role = "isPowerOnlyPdCharger()" in cpp_added
    if pr is not None:
        pr_added = _active_diff_code(pr, added_only=True)
        for tok in ("ucsiIsPowerOnlyPdCharger", "partnerFlags", "powerMode", "UCSI: power-only PD charger"):
            if tok not in pr_added:
                errors.append(f"USB PD CHARGER GUARD: PortRole.h missing '{tok}' (Pitfall #69)")
    elif not uses_v17_port_role:
        errors.append("USB PD CHARGER GUARD: missing Sm8750UsbHost/PortRole.h or isPowerOnlyPdCharger() in elden patch (Pitfall #69)")

    mux = _extract_patch_section(patch_text, "drivers/soc/usb/host/Sm8750UsbHost/EldenUsbMux.h")
    if not mux:
        errors.append("USB PD CHARGER GUARD: missing Sm8750UsbHost/EldenUsbMux.h in elden patch (Pitfall #69)")
    else:
        mux_added = _active_diff_code(mux, added_only=True)
        for tok in ("hasHostDataPartner", "long-edge device (power-only PD charger)"):
            if tok not in mux_added:
                errors.append(f"USB PD CHARGER GUARD: EldenUsbMux.h missing '{tok}' (Pitfall #69)")
        if "long-edge UFP (fallback)" in mux_added:
            errors.append(
                "USB PD CHARGER GUARD: EldenUsbMux.h still contains buggy 'long-edge UFP (fallback)' "
                "host branch for power-only PD wall chargers (Pitfall #69)"
            )

    if not cpp or ("muxSuppressedHost" not in cpp_added and not uses_v17_port_role):
        errors.append("USB PD CHARGER GUARD: Sm8750UsbHost.cpp missing muxSuppressedHost or isPowerOnlyPdCharger() guard (Pitfall #69)")

    ut = _extract_patch_section(patch_text, "drivers/soc/usb/host/Sm8750UsbHost/tests/ucsi_host.cpp")
    if ut is not None and "testPowerOnlyPdCharger" not in _active_diff_code(ut, added_only=True):
        errors.append("USB PD CHARGER GUARD: ucsi_host.cpp missing testPowerOnlyPdCharger test (Pitfall #69)")

    mt = _extract_patch_section(patch_text, "drivers/soc/usb/host/Sm8750UsbHost/tests/mux_host.cpp")
    if not mt or "decideMuxTarget(MuxPolicy::Auto, true, pdChargerUfpNoUsb, empty)" not in _active_diff_code(mt, added_only=True):
        errors.append("USB PD CHARGER GUARD: mux_host.cpp missing pure PD charger alone regression test (Pitfall #69)")
    return errors


def check_touch_dynamic_fw_header_patch(patch_text: str) -> list[str]:
    """Ensure ErhaiTouch parses Novatek NT36536 ILM/DLM/INFO partition tables dynamically from the
    firmware binary header (no hardcoded .096 0x1fc2c/0xc9bbe411/0x47059e2f table), supports
    multi-ZUXOS (.073/.096/unlisted), and XOR-0x5A bans OnePlus nt36536-xn242.bin (Pitfall #76)."""
    errors: list[str] = []
    hdr = _extract_patch_section(patch_text, "drivers/board/erhai/touch/Nt36536FwHeader.h")
    if not hdr:
        errors.append("TOUCH FW HEADER GUARD: missing drivers/board/erhai/touch/Nt36536FwHeader.h (Pitfall #76)")
    else:
        hdr_added = _active_diff_code(hdr, added_only=True)
        for tok in (
            "nt36536_parse_fw_parts(",
            "NT36536_FW_MIN_BYTES",
            "NT36536_FW_MAX_BYTES",
        ):
            if tok not in hdr_added:
                errors.append(f"TOUCH FW HEADER GUARD: Nt36536FwHeader.h missing '{tok}' (Pitfall #76)")

    nt = _extract_patch_section(patch_text, "drivers/board/erhai/touch/Nt36536.cpp")
    if not nt:
        errors.append("TOUCH FW HEADER GUARD: missing drivers/board/erhai/touch/Nt36536.cpp (Pitfall #76)")
    else:
        nt_active = _active_diff_code(nt)
        for tok in (
            '#include "Nt36536FwHeader.h"',
            "nt36536_parse_fw_parts(",
            "isBannedOplusTouchDigest(",
            "ErhaiTouch: accepting unlisted Lenovo ZUXOS touch FW",
            "ErhaiTouch: fw header ilm=",
        ):
            if tok not in nt_active:
                errors.append(f"TOUCH FW HEADER GUARD: Nt36536.cpp missing '{tok}' (Pitfall #76)")
        for forbidden in ("0xc9bbe411", "0x47059e2f", "0x1fc2c"):
            if forbidden in nt_active.lower():
                errors.append(
                    f"TOUCH FW HEADER GUARD: Nt36536.cpp still hardcodes .096 partition literal '{forbidden}' "
                    f"(breaks ZUXOS .073 and other versions; Pitfall #76)"
                )

    cp = _extract_patch_section(patch_text, "drivers/board/erhai/touch/compile.py")
    if not cp:
        errors.append("TOUCH FW HEADER GUARD: missing drivers/board/erhai/touch/compile.py (Pitfall #76)")
    else:
        cp_added = _active_diff_code(cp, added_only=True)
        for tok in ("alt_sha256", "kBannedOplusTouchSha256Xor5A", "kBannedOplusTouchXorMask"):
            if tok not in cp_added:
                errors.append(f"TOUCH FW HEADER GUARD: touch/compile.py missing '{tok}' (Pitfall #76)")

    proto = _extract_patch_section(patch_text, "drivers/board/erhai/touch/Nt36536Protocol.h")
    if not proto or "nt36536_parse_fw_parts(" not in _active_diff_code(proto):
        errors.append("TOUCH FW HEADER GUARD: Nt36536Protocol.h missing dynamic nt36536_parse_fw_parts() (Pitfall #76)")

    bsd = _extract_patch_section(patch_text, "tools/boot-stage-darwin.py")
    if not bsd or "Nt36536FwHeader.h" not in _active_diff_code(bsd, added_only=True):
        errors.append("TOUCH FW HEADER GUARD: tools/boot-stage-darwin.py must copy Nt36536FwHeader.h for UEFI build (Pitfall #76)")

    fht = _extract_patch_section(patch_text, "drivers/board/erhai/touch/tests/fw_header_host.cpp")
    if not fht or "0xb4fdadf3" not in fht.lower():
        errors.append("TOUCH FW HEADER GUARD: missing drivers/board/erhai/touch/tests/fw_header_host.cpp .073 regression test (Pitfall #76)")
    return errors


def check_aw86937_haptics_bitfields_patch(patch_text: str) -> list[str]:
    """Ensure AW86937 haptics driver uses verified stock haptic.ko bitfields:
    PLAYCFG3 AUTO_BST = bit 4 (0x10, NOT bit 2 = BRK_BST_MD), explicit PLAYCFG1 BOOST mode + 7.0 V cap,
    VBATCTRL SW mode (0x4c bit 6 = 0), CONTCFG10 = 0x04, and DETCFG2 d2s_gain = 2 (Pitfall #80)."""
    errors: list[str] = []
    eh = _extract_patch_section(patch_text, "drivers/soc/input/ErhaiButtons/EldenHaptics.h")
    if not eh:
        return ["AW86937 HAPTICS GUARD: missing drivers/soc/input/ErhaiButtons/EldenHaptics.h (Pitfall #80)"]
    added = _active_diff_code(eh, added_only=True)
    for tok in (
        "kBoost7000mV = 0x09u",
        "kMaxGain = 0x60u",
        "kPlayCfg1BstModeBoost = 0x20u",
        "kPlayCfg3BrkBstMdMask = 0x04u",
        "kPlayCfg3AutoBstMask = 0x10u",
        "kContBrkTimeDefault = 0x04u",
        "kRegVbatCtrl = 0x4cu",
        "kRegDetCfg2 = 0x4eu",
    ):
        if tok not in added:
            errors.append(f"AW86937 HAPTICS GUARD: EldenHaptics.h missing '{tok}' (Pitfall #80)")
    if re.search(r"updateBits\s*\(\s*addr\s*,\s*kRegPlayCfg3\s*,\s*0x07u\s*,\s*0x04u\s*\)", added):
        errors.append(
            "AW86937 HAPTICS GUARD: PLAYCFG3 bit 2 (0x04) is BRK_BST_MD, not AUTO_BST (bit 4 = 0x10) (Pitfall #80)"
        )
    if "kRegContCfg10, 0x08u" in added:
        errors.append("AW86937 HAPTICS GUARD: CONTCFG10 must use TB322FC stock 0x04u (not AW86927 0x08u) (Pitfall #80)")
    return errors


def check_elden_pen_f1_and_sc8541_ibus_patch(patch_text: str) -> list[str]:
    """Ensure AP501U stylus decoder accepts stock 0xF1 pen info frames, AW88461 ACF parser verifies
    CRC-8/MAXIM + inner byte-sum, NT36536 protocol provides pure tuning encoders, and dual-SC8541
    read-only HQ_IBUS_TOTAL telemetry stays on PBM_OP_LENOVO_GET (0x60) (Pitfall #81)."""
    errors: list[str] = []
    pen = _extract_patch_section(patch_text, "drivers/board/erhai/touch/EldenPen.h")
    if not pen:
        errors.append("AP501U PEN GUARD: missing drivers/board/erhai/touch/EldenPen.h (Pitfall #81)")
    else:
        pen_added = _active_diff_code(pen, added_only=True)
        if "0xf1u" not in pen_added or "lastPenType" not in pen_added:
            errors.append("AP501U PEN GUARD: EldenPen.h must decode stock 0xF1 pen info opcode and lastPenType (Pitfall #81)")
        if "lastInfoBattery" in pen_added:
            errors.append("AP501U PEN GUARD: 0xF1 byte p[9] is pen_type (e.g. 2=PICASSO), NOT battery (Pitfall #81)")

    nt_cpp = _extract_patch_section(patch_text, "drivers/board/erhai/touch/Nt36536.cpp")
    if not nt_cpp:
        errors.append("AP501U PEN GUARD: missing drivers/board/erhai/touch/Nt36536.cpp (Pitfall #81)")
    else:
        nt_cpp_added = _active_diff_code(nt_cpp, added_only=True)
        if "eldenPenVendorId" not in nt_cpp_added or "EldenPenType" not in nt_cpp_added:
            errors.append("AP501U PEN GUARD: Nt36536.cpp must cache/deduplicate EldenPenVendorId/ProductId/Type (Pitfall #81)")
        if "lastInfoBattery" in nt_cpp_added:
            errors.append("AP501U PEN GUARD: Nt36536.cpp must never overwrite EldenPenLastBattery from 0xF1 p[9] (Pitfall #81)")

    aw = _extract_patch_section(patch_text, "drivers/soc/audio/Aw88461Logic.h")
    if not aw:
        errors.append("AW88461 ACF CRC GUARD: missing drivers/soc/audio/Aw88461Logic.h (Pitfall #81)")
    else:
        aw_added = _active_diff_code(aw, added_only=True)
        for tok in ("crc8Maxim(", "acfSectionByteSum("):
            if tok not in aw_added:
                errors.append(f"AW88461 ACF CRC GUARD: Aw88461Logic.h missing '{tok}' (Pitfall #81)")

    nt = _extract_patch_section(patch_text, "drivers/board/erhai/touch/Nt36536Protocol.h")
    if not nt:
        errors.append("NT36536 TUNING GUARD: missing drivers/board/erhai/touch/Nt36536Protocol.h (Pitfall #81)")
    else:
        nt_added = _active_diff_code(nt, added_only=True)
        for tok in ("nt36536_pack_ext_cmd(", "nt36536_edge_reject_for_rotation("):
            if tok not in nt_added:
                errors.append(f"NT36536 TUNING GUARD: Nt36536Protocol.h missing '{tok}' (Pitfall #81)")

    bm = _extract_patch_section(patch_text, "drivers/soc/power/protocol/BatteryBattmgr.c")
    pm = _extract_patch_section(patch_text, "drivers/soc/power/PowerSourceMap.h")
    if not bm or not pm:
        errors.append("SC8541 IBUS GUARD: missing BatteryBattmgr.c or PowerSourceMap.h (Pitfall #81)")
    else:
        bm_added = _active_diff_code(bm, added_only=True)
        for tok in (
            "[PbmLenovoIbusTotal] = {PBM_OP_LENOVO_GET, 0x30u, 0x30u, F_OPTIONAL}",
            "[PbmLenovoCp1Ibus] = {PBM_OP_LENOVO_GET, 0x2eu, 0x2eu, F_SLOW | F_OPTIONAL}",
            "[PbmLenovoCp2Ibus] = {PBM_OP_LENOVO_GET, 0x2fu, 0x2fu, F_SLOW | F_OPTIONAL}",
            "[PbmLenovoPpsStatus] = {PBM_OP_LENOVO_GET, 0x34u, 0x34u, F_SLOW | F_OPTIONAL}",
        ):
            if tok not in bm_added:
                errors.append(f"SC8541 IBUS GUARD: BatteryBattmgr.c missing '{tok}' (Pitfall #81)")
        if "PbmLenovoIbusTotal" not in _active_diff_code(pm, added_only=True):
            errors.append("SC8541 IBUS GUARD: PowerSourceMap.h missing PbmLenovoIbusTotal input wattage promotion (Pitfall #81)")
    return errors


def check_hidpi_ubwc_override_patch(patch_text: str) -> list[str]:
    """Ensure DisplayProductID-8750 HiDPI backing sizes keep SM8750 UBWC 5.0 within macOS AGX '&BGA'
    allocation limits (Pitfall #87: 250% 1524x2432 falls 12 KiB short of UBWC; must nudge to 1524x2434)
    and dpu_flip_host.cpp covers 2-LM QSEED4 + UBWC 5.0 on 1524x2434."""
    errors: list[str] = []
    dp = _extract_patch_section(patch_text, "tools/build-support/desktop.py")
    if not dp:
        errors.append("UBWC HIDPI GUARD: missing tools/build-support/desktop.py in patch series (Pitfall #87)")
    else:
        dp_added = _active_diff_code(dp, added_only=True)
        for tok in ("_ubwc_safe_hidpi_backing", "align_up(height, 64) + 2"):
            if tok not in dp_added:
                errors.append(f"UBWC HIDPI GUARD: desktop.py missing '{tok}' (Pitfall #87)")

    dfh = _extract_patch_section(patch_text, "drivers/soc/display/Sm8750Dpu/tests/dpu_flip_host.cpp")
    if not dfh or "testScaledUbwc250" not in _active_diff_code(dfh, added_only=True):
        errors.append("UBWC HIDPI GUARD: dpu_flip_host.cpp missing testScaledUbwc250() regression test (Pitfall #87)")
    return errors


def check_policy_no_kernel_dw_force_idle_patch(patch_text: str) -> list[str]:
    """Ensure Sm8750Policy.cpp never writes IODisplayWrangler::IORequestIdle from kernel_task
    (DW forceIdle desyncs WindowServer/IOMFB on subsequent wake, leaving the panel stuck black)
    and instead hands off display-only sleep via sm8750-policy-display-sleep-seq (Pitfall #152)."""
    errors: list[str] = []
    pol = _extract_patch_section(patch_text, "drivers/common/policy/Sm8750Policy/Sm8750Policy.cpp")
    if not pol:
        errors.append("POLICY DISPLAY-SLEEP GUARD: missing Sm8750Policy.cpp in elden patch (Pitfall #152)")
        return errors
    pol_added = _active_diff_code(pol, added_only=True)
    for banned in ("IORequestIdle", "IODisplayWrangler"):
        if banned in pol_added:
            errors.append(
                f"POLICY DISPLAY-SLEEP GUARD: Sm8750Policy.cpp must not reference {banned} from kernel_task "
                "(triggers DW forceIdle black-screen lockout on wake; hand off via sm8750-policy-display-sleep-seq, Pitfall #152)"
            )
    if "sm8750-policy-display-sleep-seq" not in pol_added:
        errors.append(
            "POLICY DISPLAY-SLEEP GUARD: Sm8750Policy.cpp missing sm8750-policy-display-sleep-seq userspace handoff (Pitfall #152)"
        )
    for tok in ("__ZN14IOPMrootDomain15reportUserInputEv", "iopmRootDomainReportUserInput(root)"):
        if tok not in pol_added:
            errors.append(
                f"POLICY DARKWAKE WAKE GUARD: Sm8750Policy.cpp missing '{tok}' "
                "(required so DarkWake promotes to FullWake on power-key wake even when UserIsActive/PreventSystemSleep is held)"
            )
    return errors


def check_thermal_warning_no_emergency_sleep_patch(patch_text: str) -> list[str]:
    """Ensure Sm8750Thermal always publishes kIOPMThermalLevelNormal (0) via iopmThermalWarningLevel().

    macOS 27.3 powerd treats ANY non-0, non-0xff IOPMGetThermalWarningLevel() value (including
    Danger=5 and Critical=10) observed on kIOMessageCanSystemSleep as emergency sleep
    (gEmergencySleep=1), permanently blocking FullWake display-on if the system remains in
    DarkWake (kern.wake_abs_time <= lastcall_ts) (Pitfall #164).
    """
    errors: list[str] = []
    te = _extract_patch_section(patch_text, "drivers/soc/thermal/ThermalEnvelope.h")
    if not te:
        return ["THERMAL WARNING GUARD: missing drivers/soc/thermal/ThermalEnvelope.h in elden patch (Pitfall #164)"]
    te_active = _active_diff_code(te, added_only=False)
    m = re.search(
        r"iopmThermalWarningLevel\s*\([^)]*\)\s*\{([\s\S]*?)^\}",
        te_active,
        re.M,
    )
    if not m:
        errors.append("THERMAL WARNING GUARD: could not locate iopmThermalWarningLevel() body in ThermalEnvelope.h (Pitfall #164)")
    else:
        body = m.group(1)
        if not re.search(r"\breturn\s+0u?\s*;", body):
            errors.append("THERMAL WARNING GUARD: iopmThermalWarningLevel() must return 0u (Pitfall #164)")
        bad_ret = re.findall(r"\breturn\s+(?:5|10|100|110)u?\s*;", body)
        if bad_ret:
            errors.append(
                f"THERMAL WARNING GUARD: iopmThermalWarningLevel() returns non-zero level(s) {bad_ret}, "
                "which triggers macOS 27.3 powerd emergency sleep lockout in DarkWake (Pitfall #164)"
            )
    pf = _extract_patch_section(patch_text, "drivers/soc/thermal/tests/pressure_filter.cpp")
    if not pf or "iopmThermalWarningLevel" not in _active_diff_code(pf, added_only=True):
        errors.append(
            "THERMAL WARNING GUARD: drivers/soc/thermal/tests/pressure_filter.cpp missing "
            "iopmThermalWarningLevel regression assertion (Pitfall #164)"
        )
    return errors


