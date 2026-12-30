# SPDX-License-Identifier: BSD-2-Clause-Patent
"""USB discovery and Windows Qualcomm driver installation and rollback."""
from __future__ import annotations

import io
import os
from pathlib import Path
import platform
import struct
import subprocess
import sys
import tempfile
from typing import Any
import zipfile

from .state import REPO_ROOT


def _classify_windows_9008_driver(label: str, svc: str) -> tuple[bool, bool]:
    """Return (needs_winusb, driver_missing) for a Windows 05c6:9008 PnP device.

    qdl.exe uses libusb/WinUSB and CANNOT open a 9008 device when:
      1. No driver is bound at all (SPDRP_SERVICE == "", usually labeled QUSB_BULK_CID:... with Code 28), OR
      2. A legacy Qualcomm COM serial driver (qcusbser / qcwdfser) is bound instead of WinUSB/libusbK/libusb0/UsbDk.
    """
    svc_l = (svc or "").strip().lower()
    label_u = (label or "").upper()
    if svc_l:
        is_winusb = svc_l in ("winusb", "libusbk", "libusb0", "usbdk")
        return (not is_winusb, False)
    # Empty SPDRP_SERVICE: either no driver at all (QUSB_BULK / yellow '!') or fallback text without service info.
    if "(COM" in label_u:
        return (True, False)
    return (True, True)


def _parse_windows_usb_enum_text(text: str) -> dict[str, Any]:
    """Parse Windows pnputil / PowerShell USB enumeration output for 05c6:9008 and Lenovo 17ef:*."""
    upper = text.upper()
    if "VID_05C6&PID_9008" in upper or "VID_05C6&amp;PID_9008" in upper:
        details = "Qualcomm EDL 05c6:9008"
        for line in text.splitlines():
            ls = line.strip()
            if "9008" in ls or "QDLoader" in ls or "QUSB_BULK" in ls:
                if ":" in ls and "VID_05C6" not in ls.upper():
                    val = ls.split(":", 1)[1].strip()
                    if val:
                        details = val
                        break
        du = details.upper()
        driver_missing = "QUSB_BULK" in du
        needs_winusb = driver_missing or ("(COM" in du)
        return {
            "connected": True,
            "details": details,
            "lenovo_normal": False,
            "driver_service": "",
            "driver_missing": driver_missing,
            "needs_winusb": needs_winusb,
        }
    lenovo = "VID_17EF" in upper
    return {"connected": False, "details": "", "lenovo_normal": lenovo}


def _detect_9008_windows_setupapi() -> dict[str, Any] | None:
    """Fast (<2ms), zero-subprocess Win32 SetupAPI USB check (works with WinUSB/Zadig, libusbK, and Qualcomm COM)."""
    import ctypes
    from ctypes import wintypes

    DIGCF_PRESENT = 0x00000002
    DIGCF_ALLCLASSES = 0x00000004
    SPDRP_DEVICEDESC = 0x00000000
    SPDRP_SERVICE = 0x00000004
    SPDRP_FRIENDLYNAME = 0x0000000C
    INVALID_HANDLE_VALUE = ctypes.c_void_p(-1).value

    class SP_DEVINFO_DATA(ctypes.Structure):
        _fields_ = [
            ("cbSize", ctypes.c_uint32),
            ("ClassGuid", ctypes.c_ubyte * 16),
            ("DevInst", ctypes.c_uint32),
            ("Reserved", ctypes.c_size_t),
        ]

    setupapi = ctypes.WinDLL("setupapi", use_last_error=True)
    setupapi.SetupDiGetClassDevsW.argtypes = [ctypes.c_void_p, wintypes.LPCWSTR, wintypes.HWND, wintypes.DWORD]
    setupapi.SetupDiGetClassDevsW.restype = ctypes.c_void_p
    setupapi.SetupDiEnumDeviceInfo.argtypes = [ctypes.c_void_p, wintypes.DWORD, ctypes.POINTER(SP_DEVINFO_DATA)]
    setupapi.SetupDiEnumDeviceInfo.restype = wintypes.BOOL
    setupapi.SetupDiGetDeviceInstanceIdW.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(SP_DEVINFO_DATA),
        wintypes.LPWSTR,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
    ]
    setupapi.SetupDiGetDeviceInstanceIdW.restype = wintypes.BOOL
    setupapi.SetupDiGetDeviceRegistryPropertyW.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(SP_DEVINFO_DATA),
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
        ctypes.c_void_p,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
    ]
    setupapi.SetupDiGetDeviceRegistryPropertyW.restype = wintypes.BOOL
    setupapi.SetupDiDestroyDeviceInfoList.argtypes = [ctypes.c_void_p]
    setupapi.SetupDiDestroyDeviceInfoList.restype = wintypes.BOOL

    hdev = setupapi.SetupDiGetClassDevsW(None, "USB", None, DIGCF_PRESENT | DIGCF_ALLCLASSES)
    if not hdev or hdev == INVALID_HANDLE_VALUE:
        return None

    lenovo_normal = False
    try:
        idx = 0
        id_buf = ctypes.create_unicode_buffer(512)
        prop_buf = ctypes.create_unicode_buffer(512)
        while True:
            info = SP_DEVINFO_DATA()
            info.cbSize = ctypes.sizeof(info)
            if not setupapi.SetupDiEnumDeviceInfo(hdev, idx, ctypes.byref(info)):
                break
            idx += 1
            if not setupapi.SetupDiGetDeviceInstanceIdW(hdev, ctypes.byref(info), id_buf, len(id_buf), None):
                continue
            inst = id_buf.value.upper()
            if "VID_05C6&PID_9008" in inst:
                label = ""
                for prop_id in (SPDRP_FRIENDLYNAME, SPDRP_DEVICEDESC):
                    if setupapi.SetupDiGetDeviceRegistryPropertyW(
                        hdev,
                        ctypes.byref(info),
                        prop_id,
                        None,
                        prop_buf,
                        ctypes.sizeof(prop_buf),
                        None,
                    ):
                        val = prop_buf.value.strip()
                        if val:
                            label = val
                            break
                svc = ""
                if setupapi.SetupDiGetDeviceRegistryPropertyW(
                    hdev,
                    ctypes.byref(info),
                    SPDRP_SERVICE,
                    None,
                    prop_buf,
                    ctypes.sizeof(prop_buf),
                    None,
                ):
                    svc = prop_buf.value.strip()
                needs_winusb, driver_missing = _classify_windows_9008_driver(label, svc)
                return {
                    "connected": True,
                    "details": label or "Qualcomm EDL 05c6:9008",
                    "lenovo_normal": False,
                    "driver_service": svc,
                    "driver_missing": driver_missing,
                    "needs_winusb": needs_winusb,
                }
            if "VID_17EF" in inst:
                lenovo_normal = True
    finally:
        setupapi.SetupDiDestroyDeviceInfoList(hdev)
    return {"connected": False, "details": "", "lenovo_normal": lenovo_normal}


def detect_9008_device() -> dict[str, Any]:
    """Read-only per-device check for Qualcomm 9008 (05c6:9008) and Lenovo normal USB (17ef:*)."""
    sys_name = platform.system()
    lenovo_normal = False
    try:
        if sys_name == "Darwin":
            res = subprocess.run(
                ["ioreg", "-p", "IOUSB", "-l", "-w", "0"],
                capture_output=True,
                text=True,
                timeout=3,
            )
            res.check_returncode()
            for block in res.stdout.split("+-o "):
                bl = block.lower()
                is_qcom_vid = ('"idvendor" = 1478' in bl) or ("0x5c6" in bl)
                is_9008_pid = ('"idproduct" = 36872' in bl) or ("0x9008" in bl)
                if is_qcom_vid and is_9008_pid:
                    return {"connected": True, "details": "Qualcomm EDL 05c6:9008", "lenovo_normal": False}
                if '"idvendor" = 6127' in bl or "0x17ef" in bl:
                    lenovo_normal = True
            return {"connected": False, "details": "", "lenovo_normal": lenovo_normal}

        if sys_name == "Linux":
            usb_root = Path("/sys/bus/usb/devices")
            for dev in usb_root.iterdir():
                vid_f = dev / "idVendor"
                pid_f = dev / "idProduct"
                if vid_f.is_file() and pid_f.is_file():
                    vid = vid_f.read_text(encoding="utf-8", errors="ignore").strip().lower()
                    pid = pid_f.read_text(encoding="utf-8", errors="ignore").strip().lower()
                    if vid == "05c6" and pid == "9008":
                        return {"connected": True, "details": f"Qualcomm EDL 05c6:9008 ({dev.name})", "lenovo_normal": False}
                    if vid == "17ef":
                        lenovo_normal = True
            return {"connected": False, "details": "", "lenovo_normal": lenovo_normal}

        if sys_name == "Windows":
            # 1. Primary: native Win32 SetupAPI (<2ms, zero subprocess, works with WinUSB/Zadig & Qualcomm COM)
            try:
                api_res = _detect_9008_windows_setupapi()
                if api_res is not None:
                    return api_res
            except Exception:
                pass

            no_win = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)

            # 2. Fallback 1: native pnputil.exe (~80ms, no PowerShell cold start)
            try:
                res = subprocess.run(
                    ["pnputil", "/enum-devices", "/connected"],
                    capture_output=True,
                    text=True,
                    errors="replace",
                    timeout=6,
                    creationflags=no_win,
                )
                if res.returncode == 0 and res.stdout:
                    return _parse_windows_usb_enum_text(res.stdout)
            except Exception:
                pass

            # 3. Fallback 2: PowerShell (checks InstanceId directly; never fails on null FriendlyName)
            res = subprocess.run(
                [
                    "powershell",
                    "-NoProfile",
                    "-Command",
                    "$d = Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -match 'VID_05C6&PID_9008' } | Select-Object -First 1; "
                    "if ($d) { $n = if ($d.FriendlyName) { $d.FriendlyName } elseif ($d.Name) { $d.Name } else { $d.InstanceId }; Write-Output ('EDL:' + $n) } else { "
                    "$l = Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -match 'VID_17EF' } | Select-Object -First 1; "
                    "if ($l) { Write-Output 'LENOVO' } }",
                ],
                capture_output=True,
                text=True,
                errors="replace",
                timeout=8,
                creationflags=no_win,
            )
            res.check_returncode()
            out = res.stdout.strip()
            if out.startswith("EDL:"):
                details = out[4:].strip() or "Qualcomm EDL 05c6:9008"
                du = details.upper()
                driver_missing = "QUSB_BULK" in du
                needs_winusb = driver_missing or ("(COM" in du)
                return {
                    "connected": True,
                    "details": details,
                    "lenovo_normal": False,
                    "driver_service": "",
                    "driver_missing": driver_missing,
                    "needs_winusb": needs_winusb,
                }
            if out == "LENOVO":
                lenovo_normal = True
            return {"connected": False, "details": "", "lenovo_normal": lenovo_normal}
    except Exception as exc:
        return {"connected": False, "details": "", "lenovo_normal": False, "probe_error": type(exc).__name__}
    return {"connected": False, "details": "", "lenovo_normal": False, "probe_error": "unsupported_platform"}


def _find_bundled_windows_qcom_driver() -> Path | None:
    """Locate bundled Qualcomm WHQL-signed WinUSB 9008 driver installer inside EldenWizard-Windows-x64."""
    names = ("qcom_usb_userspace_drivers_x64.exe", "qcom_usb_userspace_drivers_arm64.exe")
    for base in (
        REPO_ROOT.parent / "drivers",
        REPO_ROOT / "drivers",
        Path(sys.executable).resolve().parent.parent / "drivers",
    ):
        if not base.is_dir():
            continue
        for nm in names:
            cand = base / nm
            if cand.is_file():
                return cand
    return None


def detect_windows_qcom_driver() -> dict[str, Any]:
    """Fast (<2ms) read-only check for Qualcomm 9008 WinUSB (qcserlib.inf) driver on Windows.

    Note: qdl.exe uses libusb/WinUSB (`qcserlib.inf` or Zadig WinUSB) and CANNOT open a 9008 device
    bound to legacy Qualcomm COM serial port drivers (`qcwdfser.inf` / `qcusbser.sys`).
    """
    if platform.system() != "Windows":
        return {"applicable": False, "installed": True, "infs": [], "legacy_com_infs": [], "bundled_installer": ""}
    bundled = _find_bundled_windows_qcom_driver()
    found_infs: list[str] = []
    legacy_infs: list[str] = []
    sys_root = Path(os.environ.get("SystemRoot") or r"C:\Windows")
    repo_dir = sys_root / "System32" / "DriverStore" / "FileRepository"
    if repo_dir.is_dir():
        try:
            if any(repo_dir.glob("qcserlib.inf_*")):
                found_infs.append("qcserlib.inf")
        except OSError:
            pass
        for inf in ("qcwdfser.inf", "qcser.inf", "qcusbser.inf"):
            try:
                if any(repo_dir.glob(f"{inf}_*")):
                    legacy_infs.append(inf)
            except OSError:
                continue
    return {
        "applicable": True,
        "installed": bool(found_infs),
        "infs": found_infs,
        "legacy_com_infs": legacy_infs,
        "can_revert_to_com": bool(found_infs and legacy_infs),
        "bundled_installer": str(bundled) if bundled else "",
    }


def _extract_qcserlib_from_qcom_exe(exe_path: Path, out_dir: Path) -> Path | None:
    """Extract only the Microsoft WHQL-signed qcserlib.inf + qcserlib.cat from Qualcomm's signed self-extractor.

    Why: qcom_usb_userspace_drivers_x64.exe runs qpm-cli/qsc-cli, qdclr.exe (which can remove existing Qualcomm
    drivers), and `qdinstall.exe` -> `pnputil /add-driver *.inf /subdirs /install /force`, which exits with code 1
    on Windows 10 / older Windows 11 builds that reject `/force` on `/add-driver` (or if any unrelated INF fails).
    qcserlib.inf itself only references inbox winusb.inf + qcserlib.cat (Microsoft WHQL attested).
    """
    try:
        blob = exe_path.read_bytes()
    except OSError:
        return None
    eocd = blob.rfind(b"PK\x05\x06")
    if eocd < 0 or eocd + 22 > len(blob):
        return None
    comment_len = struct.unpack_from("<H", blob, eocd + 20)[0]
    zip_end = eocd + 22 + comment_len
    if zip_end > len(blob):
        return None

    pos = 0
    while True:
        idx = blob.find(b"PK\x03\x04", pos, eocd)
        if idx < 0:
            return None
        pos = idx + 4
        try:
            with zipfile.ZipFile(io.BytesIO(blob[idx:zip_end])) as zf:
                inf_member = None
                cat_member = None
                for nm in zf.namelist():
                    base = Path(nm.replace("\\", "/")).name.lower()
                    if base == "qcserlib.inf":
                        inf_member = nm
                    elif base == "qcserlib.cat":
                        cat_member = nm
                if not inf_member or not cat_member:
                    continue
                inf_bytes = zf.read(inf_member)
                cat_bytes = zf.read(cat_member)
                if b"VID_05C6&PID_9008" not in inf_bytes or b"winusb.inf" not in inf_bytes.lower() or not cat_bytes:
                    continue
                out_dir.mkdir(parents=True, exist_ok=True)
                inf_out = out_dir / "qcserlib.inf"
                cat_out = out_dir / "qcserlib.cat"
                inf_out.write_bytes(inf_bytes)
                cat_out.write_bytes(cat_bytes)
                return inf_out
        except (zipfile.BadZipFile, OSError, KeyError, struct.error):
            continue


def _build_elevated_ps1_runas_cmd(ps1_path: Path) -> str:
    """Build a PowerShell command that runs ps1_path elevated via single UAC, safely quoting spaces in path
    and translating Win32 ERROR_CANCELLED (1223) locale-independently (works on zh-CN & en-US Windows)."""
    ps1_s = str(ps1_path).replace("'", "''")
    return (
        f"try {{ "
        f"$p = Start-Process -FilePath 'powershell.exe' "
        f"-ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File','\"{ps1_s}\"' "
        f"-Verb RunAs -Wait -PassThru; "
        f"exit $p.ExitCode "
        f"}} catch {{ "
        f"$e = $_.Exception; "
        f"$code = if ($e.PSObject.Properties['NativeErrorCode'] -and $e.NativeErrorCode) {{ [int]$e.NativeErrorCode }} "
        f"elseif ($e.InnerException -and $e.InnerException.PSObject.Properties['NativeErrorCode'] -and $e.InnerException.NativeErrorCode) {{ [int]$e.InnerException.NativeErrorCode }} "
        f"else {{ 1 }}; "
        f"if ($code -eq 1223) {{ exit 1223 }}; "
        f"Write-Error $_; exit $code }}"
    )


def _is_windows_uac_cancelled(returncode: int, stderr: str) -> bool:
    s = (stderr or "").lower()
    return (
        returncode == 1223
        or "canceled by the user" in s
        or "cancelled by the user" in s
        or "用户取消" in (stderr or "")
    )


def _build_windows_winusb_switch_ps1(
    exe_path: Path | None,
    log_path: Path,
    *,
    staged_inf_path: Path | None = None,
) -> str:
    """Generate a single-UAC elevated PowerShell script that installs Microsoft WHQL-signed qcserlib.inf
    (directly via pnputil /add-driver /install without /force, avoiding qdinstall.exe's Win10 exit-1 bug
    and qdclr.exe side effects) and force-binds any live USB\\VID_05C6&PID_9008 device (driverless QUSB_BULK
    or legacy COM qcusbser/qcwdfser) to WinUSB via official Win32 newdev.dll::UpdateDriverForPlugAndPlayDevicesW.
    """
    exe_s = str(exe_path).replace("'", "''") if exe_path else ""
    staged_s = str(staged_inf_path).replace("'", "''") if staged_inf_path else ""
    log_s = str(log_path).replace("'", "''")
    return f"""$ErrorActionPreference = 'Continue'
$exe = '{exe_s}'
$stagedInf = '{staged_s}'
$logPath = '{log_s}'
function Write-Log([string]$m) {{ Add-Content -Path $logPath -Value $m -Encoding UTF8 }}

function Find-QcSerLibInf {{
  $repo = Join-Path $env:SystemRoot 'System32\\DriverStore\\FileRepository'
  $hit = Get-ChildItem -Path $repo -Directory -Filter 'qcserlib.inf_*' -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending |
    ForEach-Object {{ Join-Path $_.FullName 'qcserlib.inf' }} |
    Where-Object {{ Test-Path $_ }} |
    Select-Object -First 1
  if ($hit) {{ return $hit }}
  $qRoot = Join-Path $env:ProgramFiles 'Qualcomm'
  if (Test-Path $qRoot) {{
    $pfHit = Get-ChildItem -Path $qRoot -Recurse -File -Filter 'qcserlib.inf' -ErrorAction SilentlyContinue |
      Sort-Object LastWriteTime -Descending |
      Select-Object -First 1
    if ($pfHit) {{ return $pfHit.FullName }}
  }}
  return $null
}}

$inf = Find-QcSerLibInf
if (-not $inf -and $stagedInf -and (Test-Path $stagedInf)) {{
  Write-Log ("Direct WHQL pnputil /add-driver " + $stagedInf)
  & pnputil.exe /add-driver "$stagedInf" /install 2>&1 | ForEach-Object {{ Write-Log $_ }}
  Write-Log ("pnputil exit=" + $LASTEXITCODE)
  $inf = Find-QcSerLibInf
}}

if (-not $inf -and $exe -and (Test-Path $exe)) {{
  Write-Log 'Fallback: running bundled Qualcomm WHQL WinUSB 9008 driver installer...'
  $p = Start-Process -FilePath $exe -WindowStyle Hidden -Wait -PassThru
  Write-Log ("Installer exit=" + $p.ExitCode)
  $inf = Find-QcSerLibInf
  if (-not $inf) {{
    $qRoot = Join-Path $env:ProgramFiles 'Qualcomm'
    $pfHit = if (Test-Path $qRoot) {{ Get-ChildItem -Path $qRoot -Recurse -File -Filter 'qcserlib.inf' -ErrorAction SilentlyContinue | Select-Object -First 1 }} else {{ $null }}
    if ($pfHit) {{
      Write-Log ("Fallback pnputil /add-driver " + $pfHit.FullName)
      & pnputil.exe /add-driver "$($pfHit.FullName)" /install 2>&1 | ForEach-Object {{ Write-Log $_ }}
      $inf = Find-QcSerLibInf
    }}
  }}
}}

if (-not $inf) {{
  Write-Log 'ERROR: qcserlib.inf not found in DriverStore after pnputil /add-driver'
  exit 3
}}

if ($inf -notlike '*DriverStore*') {{
  & pnputil.exe /add-driver "$inf" /install 2>&1 | ForEach-Object {{ Write-Log $_ }}
  Write-Log ("Stage pnputil exit=" + $LASTEXITCODE)
  $ds = Find-QcSerLibInf
  if ($ds) {{ $inf = $ds }}
}}
Write-Log ("Using INF: " + $inf)

try {{
  Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class EldenNewDev {{
    [DllImport("newdev.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool UpdateDriverForPlugAndPlayDevicesW(
        IntPtr hwndParent,
        string HardwareId,
        string FullInfPath,
        uint InstallFlags,
        out bool bRebootRequired
    );
}}
"@

  $reboot = $false
  $ok = [EldenNewDev]::UpdateDriverForPlugAndPlayDevicesW([IntPtr]::Zero, 'USB\\VID_05C6&PID_9008', $inf, 1, [ref]$reboot)
  $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
  $errHex = ([BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$err), 0)).ToString('X8')
  Write-Log ("ForceBind USB\\VID_05C6&PID_9008 ok=$ok err=0x$errHex reboot=$reboot")

  if (-not $ok -and $errHex -ne 'E000020B') {{
    $dev = Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue |
      Where-Object {{ $_.InstanceId -match 'VID_05C6&PID_9008' }} |
      Select-Object -First 1
    if ($dev) {{
      $hwids = (Get-PnpDeviceProperty -InstanceId $dev.InstanceId -KeyName 'DEVPKEY_Device_HardwareIds' -ErrorAction SilentlyContinue).Data
      foreach ($hid in @($hwids)) {{
        if ($hid -and ($hid -match 'VID_05C6&PID_9008')) {{
          $ok2 = [EldenNewDev]::UpdateDriverForPlugAndPlayDevicesW([IntPtr]::Zero, [string]$hid, $inf, 1, [ref]$reboot)
          $err2 = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
          $err2Hex = ([BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$err2), 0)).ToString('X8')
          Write-Log ("Retry HWID=$hid ok=$ok2 err=0x$err2Hex")
          if ($ok2) {{ $ok = $true; break }}
        }}
      }}
    }}
  }}
}} catch {{
  Write-Log ("ForceBind exception: " + $_)
}}

& pnputil.exe /scan-devices 2>&1 | ForEach-Object {{ Write-Log $_ }}
exit 0
"""


def _build_windows_com_revert_ps1(log_path: Path) -> str:
    """Generate a single-UAC elevated PowerShell script that reverts USB\\VID_05C6&PID_9008 from WinUSB
    (qcserlib.inf) back to the user's existing legacy COM 9008 driver (qcwdfser.inf / qcusbser.inf).

    Uses locale-independent blank-line block matching on `pnputil /enum-drivers` (never hardcodes oemXX.inf
    or English-only labels) and removes ONLY qcserlib.inf from DriverStore so even if the tablet has already
    rebooted/disconnected, the next 9008 connection automatically binds the original COM driver.
    """
    log_s = str(log_path).replace("'", "''")
    return f"""$ErrorActionPreference = 'Continue'
$logPath = '{log_s}'
function Write-Log([string]$m) {{ Add-Content -Path $logPath -Value $m -Encoding UTF8 }}

function Find-LegacyComInf {{
  $repo = Join-Path $env:SystemRoot 'System32\\DriverStore\\FileRepository'
  foreach ($pat in @('qcwdfser.inf_*', 'qcser.inf_*', 'qcusbser.inf_*')) {{
    $hit = Get-ChildItem -Path $repo -Directory -Filter $pat -ErrorAction SilentlyContinue |
      Sort-Object LastWriteTime -Descending |
      ForEach-Object {{ Get-ChildItem -Path $_.FullName -File -Filter '*.inf' -ErrorAction SilentlyContinue }} |
      Select-Object -First 1
    if ($hit) {{ return $hit.FullName }}
  }}
  return $null
}}

$comInf = Find-LegacyComInf
if ($comInf) {{
  Write-Log ("Found legacy COM INF: " + $comInf)
}} else {{
  Write-Log 'No named qc*ser INF matched; will remove qcserlib.inf and trigger pnputil /scan-devices for OS re-bind'
}}

# 1. Locale-independently locate all published oemXX.inf entries for qcserlib.inf and remove them
$enumText = (& pnputil.exe /enum-drivers 2>&1 | Out-String)
$blocks = ($enumText -replace "`r`n", "`n") -split "`n`n+"
$removed = 0
foreach ($blk in $blocks) {{
  if ($blk -match '(?i)\\bqcserlib\\.inf\\b' -and $blk -match '(?i)\\b(oem\\d+\\.inf)\\b') {{
    $oemName = $Matches[1]
    Write-Log ("Deleting published WinUSB driver: " + $oemName)
    & pnputil.exe /delete-driver $oemName /uninstall /force 2>&1 | ForEach-Object {{ Write-Log $_ }}
    $removed++
  }}
}}
Write-Log ("Removed qcserlib published count=" + $removed)

# 2. If a 9008 tablet is currently plugged in and legacy COM INF was located, force-bind it immediately
if ($comInf) {{
  Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class EldenRevertNewDev {{
    [DllImport("newdev.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool UpdateDriverForPlugAndPlayDevicesW(
        IntPtr hwndParent,
        string HardwareId,
        string FullInfPath,
        uint InstallFlags,
        out bool bRebootRequired
    );
}}
"@
  $reboot = $false
  $ok = [EldenRevertNewDev]::UpdateDriverForPlugAndPlayDevicesW([IntPtr]::Zero, 'USB\\VID_05C6&PID_9008', $comInf, 1, [ref]$reboot)
  $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
  $errHex = ([BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$err), 0)).ToString('X8')
  Write-Log ("ForceBind COM ok=$ok err=0x$errHex reboot=$reboot")
}}

& pnputil.exe /scan-devices 2>&1 | ForEach-Object {{ Write-Log $_ }}
exit 0
"""


def revert_windows_qcom_driver(*, allow_without_named_inf: bool = False) -> dict[str, Any]:
    """One-click revert 9008 WinUSB (qcserlib.inf) back to the PC's existing Qualcomm COM driver (for 刷机匣/QFIL)."""
    if platform.system() != "Windows":
        raise RuntimeError("仅 Windows 系统需要切换 9008 驱动。")
    drv_before = detect_windows_qcom_driver()
    if not drv_before.get("legacy_com_infs") and not allow_without_named_inf:
        raise RuntimeError("未在本机检测到原有 COM 串口 9008 驱动（qcwdfser/qcser/qcusbser），无需回退。")
    no_win = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)
    with tempfile.TemporaryDirectory(prefix="elden-win-revert-") as td:
        td_p = Path(td)
        ps1 = td_p / "revert_9008_com.ps1"
        log_p = td_p / "revert_9008_com.log"
        ps1.write_text(_build_windows_com_revert_ps1(log_p), encoding="utf-8-sig")
        run_ps = _build_elevated_ps1_runas_cmd(ps1)
        res = subprocess.run(
            ["powershell", "-NoProfile", "-Command", run_ps],
            capture_output=True,
            text=True,
            errors="replace",
            timeout=120,
            creationflags=no_win,
        )
        diag_log = log_p.read_text(encoding="utf-8", errors="replace").strip() if log_p.is_file() else ""

    if _is_windows_uac_cancelled(res.returncode, res.stderr):
        raise RuntimeError("已取消管理员授权，保留当前 WinUSB 驱动。")
    if res.returncode != 0:
        tail = [ln.strip() for ln in diag_log.splitlines() if ln.strip()][-3:]
        detail = " | ".join(tail) if tail else res.stderr.strip()
        raise RuntimeError(f"切回 COM 9008 驱动未成功（退出码 {res.returncode}）。{detail}")

    status = detect_windows_qcom_driver()
    edl_after = detect_9008_device()
    return {
        "ok": True,
        "driver": status,
        "edl": edl_after,
        "diag": diag_log,
        "message": "已切回原传统 COM 9008 驱动！即使平板已重启拔线，下次进入 9008 时刷机匣/QFIL 等工具也会自动识别 COM 口。",
    }


def install_windows_qcom_driver() -> dict[str, Any]:
    """One-click install Qualcomm WHQL WinUSB 9008 driver AND force-switch any live COM 9008 device to WinUSB in one UAC prompt."""
    if platform.system() != "Windows":
        raise RuntimeError("仅 Windows 系统需要安装高通 9008 驱动。")
    status_before = detect_windows_qcom_driver()
    edl_before = detect_9008_device()
    had_com_before = (
        bool(edl_before.get("connected") and edl_before.get("needs_winusb") and not edl_before.get("driver_missing"))
        or (bool(status_before.get("legacy_com_infs")) and not status_before.get("installed"))
    )
    exe = _find_bundled_windows_qcom_driver()
    if not status_before["installed"] and (exe is None or not exe.is_file()):
        raise FileNotFoundError(
            "未找到内置的高通官方 9008 驱动安装包（drivers/qcom_usb_userspace_drivers_x64.exe）。"
            "请下载最新版 EldenWizard-Windows-x64.zip 完整解压后重试。"
        )
    no_win = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)
    # 1. Verify Qualcomm Authenticode signature whenever bundled installer will be used
    if not status_before["installed"] and exe is not None:
        exe_s = str(exe).replace("'", "''")
        sig_ps = (
            f"$s = Get-AuthenticodeSignature -FilePath '{exe_s}'; "
            "if ($s.Status -ne 'Valid' -or $s.SignerCertificate.Subject -notmatch 'Qualcomm') { "
            "Write-Error ('Invalid signature: ' + $s.Status); exit 2 }"
        )
        chk = subprocess.run(
            ["powershell", "-NoProfile", "-Command", sig_ps],
            capture_output=True,
            text=True,
            errors="replace",
            timeout=15,
            creationflags=no_win,
        )
        if chk.returncode != 0:
            raise RuntimeError(f"高通驱动数字签名校验未通过：{chk.stderr.strip() or chk.stdout.strip()}")

    # 2. Extract WHQL-signed qcserlib.inf + qcserlib.cat directly from verified exe (avoids qdinstall.exe's
    #    Win10 `pnputil /force` exit-1 bug & black console window), then run single-UAC elevated script.
    with tempfile.TemporaryDirectory(prefix="elden-win-drv-") as td:
        td_p = Path(td)
        staged_inf: Path | None = None
        if not status_before["installed"] and exe is not None:
            staged_inf = _extract_qcserlib_from_qcom_exe(exe, td_p / "qcserlib")
        ps1 = td_p / "switch_9008_winusb.ps1"
        log_p = td_p / "switch_9008_winusb.log"
        ps1.write_text(
            _build_windows_winusb_switch_ps1(exe, log_p, staged_inf_path=staged_inf),
            encoding="utf-8-sig",
        )
        run_ps = _build_elevated_ps1_runas_cmd(ps1)
        res = subprocess.run(
            ["powershell", "-NoProfile", "-Command", run_ps],
            capture_output=True,
            text=True,
            errors="replace",
            timeout=180,
            creationflags=no_win,
        )
        diag_log = log_p.read_text(encoding="utf-8", errors="replace").strip() if log_p.is_file() else ""

    if _is_windows_uac_cancelled(res.returncode, res.stderr):
        raise RuntimeError("已取消管理员授权，未安装/切换驱动。")

    status = detect_windows_qcom_driver()
    edl_after = detect_9008_device()
    if not status["installed"]:
        tail = [ln.strip() for ln in diag_log.splitlines() if ln.strip()][-3:]
        detail = " | ".join(tail) if tail else res.stderr.strip()
        raise RuntimeError(f"高通官方 WinUSB 驱动安装未成功（退出码 {res.returncode}）。{detail}")

    if edl_after.get("connected") and not edl_after.get("needs_winusb"):
        msg = (
            "一键切换成功！平板 9008 已切换为高通官方 WinUSB 驱动（未删除原刷机匣驱动，无需拔线），现在直接继续即可！"
            if had_com_before
            else "一键安装成功！平板 9008 已绑定高通官方 WHQL WinUSB 驱动（无需拔线），现在直接点一键备份或继续下一步即可！"
        )
    elif edl_after.get("connected") and edl_after.get("needs_winusb"):
        if edl_after.get("driver_missing"):
            msg = (
                "高通 WinUSB 驱动已写入系统驱动库，但当前平板尚未重新枚举。"
                "请拔掉数据线重进一次 9008，或再点一次本按钮即可亮绿灯！"
            )
        else:
            svc = edl_after.get("driver_service") or "COM"
            msg = (
                f"高通 WinUSB 驱动已就绪，但当前 9008 设备仍被系统锁定在 {svc} 驱动。"
                "请先关闭刷机匣/QFIL 等软件，拔掉数据线重进一次 9008 再点本按钮即可完成切换。"
            )
    else:
        msg = "高通官方 WHQL WinUSB 9008 驱动已安装完成！让平板进入 9008 连线后即可直接备份和刷入。"
    return {
        "ok": True,
        "driver": status,
        "edl": edl_after,
        "switched_from_com": had_com_before,
        "diag": diag_log,
        "message": msg,
    }
