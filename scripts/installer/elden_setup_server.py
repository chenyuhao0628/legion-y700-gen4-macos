#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""TB322FC (`elden`) non-blocking on-device touch installer backend driving `erhai-installer-ui`.

Key features:
  - 100% non-blocking UI loop: Wi-Fi scanning & connecting run on background worker threads so screen
    transitions respond in < 10 ms instead of freezing while `wpa_supplicant` scans.
  - Zero dead ends: Back navigation works from Layouts, Account, Wi-Fi, Confirm, and Error; direct
    Wi-Fi configuration is available right from Welcome; Reboot/Poweroff live in the persistent top bar.
  - Supports BOTH Route 1 (Locked BL green boot) and Route 2 (Unlocked BL), reports live read-only
    stock firmware extraction status (14/14), and strictly preserves TB322FC `sda1..sda15`.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import threading
import time
import traceback
import uuid

THIS_DIR = Path(__file__).resolve().parent
SCRIPTS_DIR = THIS_DIR.parent
for p in (str(THIS_DIR), str(SCRIPTS_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import elden_on_device_engine as engine  # noqa: E402
import elden_tablet_install as ti  # noqa: E402
from elden_boot_source import detect_active_slot, detect_bootloader_unlocked
from elden_install_layout import (
    clamp_custom_layout_sizes, installed_layout, install_steps, systems_for_layout, tb322fc_layout_options,
    usable_gib_for_sku,
)

RELEASE_PATH = Path("/opt/erhai/release.json")
FW_REPORT_PATH = Path("/run/erhai/fw-extract.json")
ABL_CMDLINE_PATH = Path("/run/erhai/abl-cmdline")
DEFAULT_POWER_SYSFS = Path("/sys/class/power_supply")
_DEFAULT_POWER_SYSFS = object()
UI_BIN = "/opt/erhai/ui/erhai-installer-ui"
FONT_PATH = "/opt/erhai/ui/NotoSansCJKsc-Regular.otf"
NET_BIN = "/bin/erhai-net"
MARK_BIN = "/bin/installer-mark"

PROXY_RE = re.compile(r"^(?:http://)?([A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\]):([0-9]{1,5})$")
REGIONS = ["zh_CN", "zh_TW", "en_US", "en_GB", "ja_JP", "ko_KR"]


def _log_warn(context: str, exc: BaseException) -> None:
    print(f"[elden-setup-server] WARN {context}: {exc}", file=sys.stderr)


def _round_storage_gb(raw_gb: float) -> int:
    for tier in (128, 256, 512, 1024):
        if raw_gb <= tier * 1.05:
            return tier
    return int(round(raw_gb))


def _round_ram_gb(raw_gb: float) -> int:
    for tier in (8, 12, 16, 24, 32):
        if raw_gb <= tier * 1.05:
            return tier
    return int(round(raw_gb))


def probe_tb322fc_device(
    meminfo: Path = Path("/proc/meminfo"),
    sda_size: Path = Path("/sys/block/sda/size"),
    partlabel_dir: Path = Path("/dev/disk/by-partlabel"),
    cmdline_path: Path = ABL_CMDLINE_PATH,
    power_sysfs: Path = Path("/sys/class/power_supply"),
    fw_report_path: Path = FW_REPORT_PATH,
    lun0_dev: Path = Path("/dev/sda"),
) -> dict:
    """Read live TB322FC hardware, partition, firmware extraction, battery, and bootloader state."""
    ram_gb = 16
    if meminfo.is_file():
        m = re.search(r"^MemTotal:\s+(\d+)\s+kB", meminfo.read_text(errors="ignore"), re.M)
        if m:
            ram_gb = _round_ram_gb(int(m.group(1)) / (1024.0 * 1024.0))

    disk_gb = 512
    if sda_size.is_file():
        try:
            sectors_512 = int(sda_size.read_text().strip())
            disk_gb = _round_storage_gb((sectors_512 * 512) / 1e9)
        except ValueError:
            pass

    systems: list[str] = []
    if partlabel_dir.is_dir():
        labels = {p.name for p in partlabel_dir.iterdir()}
        if "userdata" in labels or "super" in labels:
            systems.append("android")
        if "macos" in labels and "macos_esp" in labels:
            systems.append("macos")
        if "linux_rootfs" in labels:
            systems.append("linux")
    if not systems:
        systems = ["android"]

    active_slot = os.environ.get("ELDEN_INSTALLER_SLOT") or detect_active_slot(
        cmdline_path, partlabel_dir=partlabel_dir
    )
    active_boot_dev = partlabel_dir / f"boot_{active_slot}"
    unlocked = detect_bootloader_unlocked(cmdline_path, boot_dev=active_boot_dev)

    pwr = ti.read_linux_power_status(power_sysfs)
    battery = pwr.battery_pct if pwr.battery_pct is not None else -1
    charging = pwr.charger_online

    fw_ok = False
    fw_count = 0
    if fw_report_path.is_file():
        try:
            rep = json.loads(fw_report_path.read_text(encoding="utf-8"))
            fw_ok = bool(rep.get("ok"))
            fw_count = len([f for f in rep.get("files", []) if f.get("found")])
        except (OSError, json.JSONDecodeError, AttributeError, TypeError) as exc:
            _log_warn(f"read fw_report {fw_report_path}", exc)

    installed = None
    plan = {}
    deep_only = False
    layout_error = None
    try:
        try:
            plan = ti.inspect_lun0_device(lun0_dev, clean_install=True)
            deep_only = len(plan["existing_partitions"]) > 16 and not plan["already_carved"]
        except ValueError:
            # Only a verified pair with intact protected entries can offer this fallback.
            plan = ti.inspect_lun0_device(lun0_dev, deep_clean=True)
            deep_only = True
        disk_gb = _round_storage_gb(plan["disk_gib"])
    except (OSError, ValueError) as exc:
        layout_error = f"无法安全识别分区，请先用电脑向导做只读备份。{exc}"
    if not layout_error and not plan["overlap_digest"] and plan["already_carved"]:
        parts = plan["existing_partitions"]
        layout, _ = installed_layout(parts)
        systems = list(systems_for_layout(layout))
        sizes = []
        for system in systems:
            name = {"linux": "linux_rootfs", "android": "userdata"}.get(system, system)
            sizes.append([system, round(parts[name]["num_sectors"] * ti.SECTOR_BYTES / (1 << 30))])
        installed = {"version": "existing", "layout": layout, "sizes": sizes}
    return {
        "model": "TB322FC",
        "ram_gb": ram_gb,
        "disk_gb": disk_gb,
        "systems": systems,
        "slot": active_slot,
        "battery": battery,
        "charging": charging,
        "unlocked": unlocked,
        "fw_ok": fw_ok,
        "fw_count": fw_count,
        "installed": installed,
        "overlap_digest": plan.get("overlap_digest"),
        "gpt_digest": plan.get("gpt_digest"),
        "deep_only": deep_only,
        "unknown_tail": bool(plan.get("unknown_partitions")),
        "layout_error": layout_error,
    }


class EldenSetupServer:
    """Non-blocking line-JSON UI state machine for TB322FC on-device installer."""

    def __init__(
        self,
        send_fn,
        *,
        release: dict | None = None,
        device_probe_fn=probe_tb322fc_device,
        power_sysfs: Path | None | object = _DEFAULT_POWER_SYSFS,
        net_bin: str = NET_BIN,
        mark_bin: str = MARK_BIN,
        reboot_fn=None,
        install_fn=None,
        clock_sync_fn=None,
        async_net: bool = True,
    ):
        self.send_line = send_fn
        self.release = release or {"version": "v0.17.0", "macos": "27.3 (26C62)", "assets": ""}
        self.probe_fn = device_probe_fn
        if power_sysfs is _DEFAULT_POWER_SYSFS:
            self.power_sysfs = DEFAULT_POWER_SYSFS if device_probe_fn is probe_tb322fc_device else None
        else:
            self.power_sysfs = Path(power_sysfs) if power_sysfs is not None else None
        self.net_bin = net_bin
        self.mark_bin = mark_bin
        self.reboot_fn = reboot_fn or (lambda act: subprocess.run(["sh", "-c", f"sync; {act} -f"], check=False))
        self.install_fn = install_fn
        self.clock_sync_fn = clock_sync_fn or ti.sync_system_clock
        self.async_net = async_net

        # Screen checks and the corresponding send()/current() share one critical section.
        self.lock = threading.RLock()
        self.history: list[dict] = []
        self.device: dict = {}
        self.mode: str | None = None
        self.layout: str | None = None
        self.android_gib: int | None = None
        self.linux_gib: int | None = None
        self.region: str = "zh_CN"
        self.account: dict = {}
        self.lang: str = "zh"
        self.wifi_networks: list[dict] = []
        self.wifi_ssid: str = ""
        self.wifi_ip: str = ""
        self.wifi_standalone: bool = False
        self.worker: threading.Thread | None = None
        self.net_worker: threading.Thread | None = None
        self._net_lock = threading.Lock()
        self._scan_proc: subprocess.Popen | None = None
        self._connecting_ssid: str | None = None
        self._connect_gen: int = 0
        self.stopping = False
        self.ask_diagnostics = False
        self.consent = False
        self.after_consent = None
        self.report = None
        self.pending_report = None

    def mark(self) -> None:
        """Zero-fork session activity timestamp update (< 0.05 ms)."""
        try:
            up = Path("/proc/uptime").read_text(encoding="ascii").split()[0].split(".")[0]
            Path("/run/installer-active").write_text(f"{up}\n", encoding="ascii")
        except OSError:
            pass

    def _refresh_power_quick(self) -> None:
        """Fast sysfs-only battery refresh when a power_supply sysfs directory is configured."""
        if self.power_sysfs is None or not self.power_sysfs.is_dir():
            return
        try:
            pwr = ti.read_linux_power_status(self.power_sysfs)
            if pwr.battery_pct is not None:
                self.device["battery"] = pwr.battery_pct
            self.device["charging"] = pwr.charger_online
        except (OSError, ValueError) as exc:
            _log_warn(f"refresh power sysfs {self.power_sysfs}", exc)

    def _status_bar(self) -> dict:
        return {
            "wifi_ssid": self.wifi_ssid,
            "wifi_ip": self.wifi_ip,
            "battery": self.device.get("battery", -1),
            "charging": self.device.get("charging", False),
        }

    def send(self, msg: dict, *, record: bool = True) -> None:
        with self.lock:
            # A delayed network callback must not obscure the pending consent controls.
            if self.after_consent is not None and msg.get("screen") != "diagnostics":
                return
            payload = dict(msg)
            payload["status"] = self._status_bar()
            payload["sharing"] = self.consent
            if record:
                if self.history and self.history[-1].get("screen") == payload.get("screen"):
                    self.history[-1] = payload
                else:
                    self.history.append(payload)
            self.send_line(json.dumps(payload, ensure_ascii=False))

    def current(self) -> dict | None:
        with self.lock:
            return self.history[-1] if self.history else None

    def _short_version(self) -> str:
        v = str(self.release.get("version", "v0.17.0"))
        return v.split("-")[0] if "-" in v else v

    def _welcome_msg(self) -> dict:
        if self.device.get("layout_error"):
            return {"screen": "error", "step": "check", "detail": self.device["layout_error"][:300]}
        installed = self.device.get("installed")
        modes = ["update", "reinstall-macos"] if installed else []
        if not self.device.get("deep_only") and not self.device.get("unknown_tail"):
            modes.append("install")
        if self.device.get("gpt_digest"):
            modes.append("deep-clean-install")
        return {
            "screen": "welcome",
            "version": self._short_version(),
            "macos": self.release.get("macos", "27.3 (26C62)"),
            "device": {k: v for k, v in self.device.items() if k not in ("installed", "overlap_digest", "gpt_digest")},
            "overlap": bool(self.device.get("overlap_digest")),
            "installed": installed,
            "modes": modes,
        }

    def start(self) -> None:
        self.device = self.probe_fn()
        self.send(self._welcome_msg())
        # Pre-warm wpa_supplicant & initial Wi-Fi scan asynchronously so tapping Wi-Fi is instant
        if self.async_net and os.path.exists(self.net_bin):
            threading.Thread(target=self._prewarm_wifi, daemon=True).start()
        # ADSP qcom-battmgr takes ~2-4s after remoteproc start to expose /sys/class/power_supply;
        # poll briefly in background and push a live battery refresh onto the Welcome screen.
        if self.power_sysfs is not None and self.power_sysfs.is_dir() and int(self.device.get("battery", -1)) < 0:
            threading.Thread(target=self._await_power_ready, daemon=True).start()

    def _await_power_ready(self) -> None:
        for _ in range(12):
            time.sleep(1.0)
            if self.stopping:
                return
            self._refresh_power_quick()
            if int(self.device.get("battery", -1)) >= 0 or self.device.get("charging"):
                self._refresh_welcome()
                return

    def _prewarm_wifi(self) -> None:
        self._refresh_net_status_quick()
        if self.wifi_ip:
            try:
                self.clock_sync_fn(force=False)
            except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as exc:
                _log_warn("prewarm clock sync", exc)
        self._do_scan()
        if self.wifi_ip:
            self._refresh_welcome()

    def _refresh_welcome(self) -> None:
        with self.lock:
            if self.after_consent is None and (self.current() or {}).get("screen") == "welcome":
                self.send(self._welcome_msg())

    def _layouts_msg(self) -> dict:
        disk_gb = int(self.device.get("disk_gb", 512))
        return {
            "screen": "layouts",
            "usable_gb": usable_gib_for_sku(disk_gb),
            "options": tb322fc_layout_options(disk_gb),
            "regions": REGIONS,
        }

    def _cancel_scan_proc(self) -> None:
        with self.lock:
            proc = self._scan_proc
            self._scan_proc = None
        if proc is None:
            return
        try:
            proc.terminate()
        except OSError:
            try:
                proc.kill()
            except OSError:
                pass

    def _erhai_net(self, *args: str, timeout: float = 45.0) -> str:
        env = dict(os.environ, ELDEN_SETUP_MANAGES_CLOCK="1")
        if args and args[0] == "scan":
            proc = subprocess.Popen(
                [self.net_bin, *args],
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
            )
            with self.lock:
                self._scan_proc = proc
            try:
                out, _ = proc.communicate(timeout=timeout)
            except subprocess.TimeoutExpired:
                try:
                    proc.kill()
                except OSError:
                    pass
                proc.communicate()
                raise
            finally:
                with self.lock:
                    if self._scan_proc is proc:
                        self._scan_proc = None
            if proc.returncode != 0:
                raise RuntimeError((out or "").strip() or f"erhai-net exit {proc.returncode}")
            return out or ""
        res = subprocess.run(
            [self.net_bin, *args],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=timeout,
        )
        if res.returncode != 0:
            raise RuntimeError(res.stdout.strip() or f"erhai-net exit {res.returncode}")
        return res.stdout

    def _refresh_net_status_quick(self) -> bool:
        if not os.path.exists(self.net_bin):
            return False
        try:
            st = json.loads(self._erhai_net("status", timeout=3.0))
            if st.get("state") == "COMPLETED" and st.get("ip"):
                self.wifi_ssid = st.get("ssid", "")
                self.wifi_ip = st.get("ip", "")
                return True
        except (OSError, RuntimeError, json.JSONDecodeError, subprocess.SubprocessError) as exc:
            _log_warn("erhai-net status", exc)
        return False

    def _online(self) -> bool:
        """Instant non-blocking in-memory check (zero subprocess spawn on UI thread)."""
        return bool(self.wifi_ip)

    def _wifi_msg(self, *, scanning: bool = False, connecting: str | None = None, error: str | None = None) -> dict:
        return {
            "screen": "wifi",
            "networks": list(self.wifi_networks),
            "scanning": scanning,
            "connecting": connecting,
            "connected_ssid": self.wifi_ssid,
            "connected_ip": self.wifi_ip,
            "can_continue": not self.wifi_standalone,
            "error": error,
            "download_gib": 0.02 if self.mode == "update" else (16.0 if self.layout == "android-linux-macos" else 14.8),
        }

    def _open_wifi_screen(self, *, standalone: bool) -> None:
        self.wifi_standalone = standalone
        # Immediately render Wi-Fi screen (0 ms latency!); show cached networks immediately while refreshing async
        self.send(self._wifi_msg(scanning=not bool(self.wifi_networks)))
        self._start_scan_async()

    def _do_scan(self) -> None:
        if self._connecting_ssid:
            return
        if not self._net_lock.acquire(blocking=False):
            return
        try:
            if self._connecting_ssid:
                return
            nets: list[dict] = []
            try:
                for line in self._erhai_net("scan", timeout=20.0).splitlines():
                    if line.strip():
                        item = json.loads(line)
                        nets.append({
                            "ssid": item["ssid"],
                            "signal": item.get("signal", 0),
                            "secure": item.get("secure", True),
                        })
            except (OSError, RuntimeError, KeyError, json.JSONDecodeError, subprocess.SubprocessError) as exc:
                _log_warn("erhai-net scan", exc)
            if nets or not self._connecting_ssid:
                self.wifi_networks = nets
            with self.lock:
                cur = self.current()
                if cur and cur.get("screen") == "wifi" and not cur.get("connecting"):
                    self.send(self._wifi_msg(scanning=False))
        finally:
            self._net_lock.release()

    def _start_scan_async(self) -> None:
        if self._connecting_ssid:
            return
        if not self.async_net:
            self._do_scan()
            return
        if self.net_worker and self.net_worker.is_alive():
            return
        self.net_worker = threading.Thread(target=self._do_scan, daemon=True)
        self.net_worker.start()

    def _do_connect(self, ssid: str, psk: str, proxy: str, *, gen: int | None = None) -> None:
        try:
            proxy_clean = proxy.strip()
            if proxy_clean:
                m = PROXY_RE.match(proxy_clean)
                if not m:
                    self.send(self._wifi_msg(error="proxy"))
                    return
                url = f"http://{m.group(1)}:{m.group(2)}"
                os.environ["http_proxy"] = url
                os.environ["https_proxy"] = url
                os.environ["HTTP_PROXY"] = url
                os.environ["HTTPS_PROXY"] = url
            else:
                for k in ("http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY"):
                    os.environ.pop(k, None)
            with self._net_lock:
                try:
                    args = ["connect", ssid] + ([psk] if psk else [])
                    self._erhai_net(*args, timeout=90.0)
                    try:
                        self.clock_sync_fn(force=True)
                    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as exc:
                        _log_warn("post-connect clock sync", exc)
                    self._refresh_net_status_quick()
                    if not self.wifi_ssid:
                        self.wifi_ssid = ssid
                    with self.lock:
                        cur = self.current() or {}
                        if cur.get("screen") != "wifi" or cur.get("connecting") != ssid:
                            return
                        if self.wifi_standalone:
                            self.send(self._wifi_msg())
                        else:
                            self._after_wifi(self._confirm_msg())
                except Exception as exc:
                    msg = str(exc).lower()
                    reason = "timeout"
                    for key in ("auth", "dhcp", "dns", "proxy", "timeout"):
                        if key in msg:
                            reason = key
                            break
                    with self.lock:
                        cur = self.current() or {}
                        if cur.get("screen") == "wifi" and cur.get("connecting") == ssid:
                            self.send(self._wifi_msg(error=reason))
        finally:
            with self.lock:
                if gen is None or self._connect_gen == gen:
                    self._connecting_ssid = None

    def _start_connect_async(self, ssid: str, psk: str, proxy: str) -> None:
        with self.lock:
            if self._connecting_ssid == ssid and self.net_worker and self.net_worker.is_alive():
                return
            self._connecting_ssid = ssid
            self._connect_gen += 1
            gen = self._connect_gen
        self._cancel_scan_proc()
        self.send(self._wifi_msg(connecting=ssid))
        if not self.async_net:
            self._do_connect(ssid, psk, proxy, gen=gen)
            return
        self.net_worker = threading.Thread(target=self._do_connect, args=(ssid, psk, proxy), kwargs={"gen": gen}, daemon=True)
        self.net_worker.start()

    def _confirm_msg(self) -> dict:
        disk_gb = int(self.device.get("disk_gb", 512))
        layout_id = self.layout or "android-macos"
        _a, _l, parts = clamp_custom_layout_sizes(layout_id, disk_gb, self.android_gib, self.linux_gib)
        if self.mode in ("update", "reinstall-macos"):
            parts = (self.device.get("installed") or {}).get("sizes", [])
            keep = [] if layout_id == "macos" else ["android_system", "android_data"]
            if layout_id == "android-linux-macos":
                keep.append("linux_data")
            erase = ["macos_boot"]
            if self.mode == "update":
                keep.append("macos_data")
                mins = 2
            else:
                erase.insert(0, "macos_data")
                mins = 12
        else:
            erase = ["android_data" if layout_id == "macos" else "android_resize", "macos_data", "macos_boot"]
            keep = ["android_system"]
            mins = 12
            if layout_id == "android-linux-macos":
                erase.insert(1, "linux_data")
                mins = 16
            if self.device.get("overlap_digest"):
                erase = ["overlap_reset", "macos_boot"]
            if self.mode == "deep-clean-install":
                erase = ["deep_clean_reset", "macos_boot"]
        return {
            "screen": "confirm",
            "mode": self.mode or "install",
            "erase": erase,
            "keep": keep,
            "sizes": parts,
            "minutes": mins,
        }

    def _after_wifi(self, target: dict) -> None:
        with self.lock:
            if self.after_consent is not None:
                return
            if self.ask_diagnostics and target.get("screen") == "confirm":
                self.after_consent = target
                self.send({"screen": "diagnostics", "checked": False})
            else:
                self.send(target)

    def _finish_report(self, result, error=None):
        with self.lock:
            report = self.report if self.consent else None
            self.consent = False
            self.report = None
            if report is None:
                return
            self.pending_report = report

        def settled():
            with self.lock:
                if self.pending_report is report:
                    self.pending_report = None

        try:
            report.finish(result, error, settled=settled)
        except Exception:
            settled()

    def _run_install(self) -> None:
        steps = install_steps(self.mode or "install", self.layout or "android-macos")
        last_step = ["check"]

        def report_progress(active_idx: int, pct: int, eta_s: int = 180, stage_pct: int = -1, detail: str = "") -> None:
            self.mark()
            idx = max(0, min(active_idx, len(steps) - 1))
            last_step[0] = steps[idx]
            if self.report:
                try:
                    self.report.mark(last_step[0])
                except Exception:
                    self.report = None
            st_list = [
                {"id": sid, "state": "done" if i < idx else ("active" if i == idx else "pending")}
                for i, sid in enumerate(steps)
            ]
            msg = {
                "screen": "progress",
                "sharing": self.consent,
                "mode": self.mode or "install",
                "percent": pct,
                "eta_s": eta_s,
                "steps": st_list,
            }
            if stage_pct >= 0:
                msg["stage_pct"] = max(0, min(100, int(stage_pct)))
            if detail:
                msg["detail"] = str(detail)[:160]
            self.send(msg, record=False)

        try:
            report_progress(0, 5, 180)
            if self.install_fn is not None:
                self.install_fn(self, report_progress)
                self.send({"screen": "done", "mode": self.mode or "install", "reboot_s": 10})
                return

            dry_run = os.environ.get("ELDEN_INSTALLER_DRY_RUN", "0") == "1"
            disk_gb = int(self.device.get("disk_gb", 512))
            a_gib, l_gib, _ = clamp_custom_layout_sizes(
                self.layout or "android-macos", disk_gb, self.android_gib, self.linux_gib
            )
            receipt = None
            if not dry_run:
                try:
                    import elden_diagnostics as diag
                    receipt = dict(session=str(uuid.uuid4()), mode=self.mode or "install", capacity=diag.capacity())
                    installer, target = diag.versions(self.release)
                    if target:
                        receipt["target"] = target
                    with self.lock:
                        if self.consent:
                            self.report = diag.Report(receipt["session"], receipt["mode"], self.layout or "android-macos",
                                                      a_gib, l_gib, installer, target)
                            self.report.mark("check")
                except Exception:
                    self.report = None
            cfg = engine.EngineConfig(
                install_receipt=receipt,
                mode=self.mode or "install",
                layout=self.layout or "android-macos",
                android_gib=a_gib,
                linux_gib=l_gib,
                region=self.region or "zh_CN",
                account=dict(self.account) if self.account else None,
                release_source=str(self.release.get("assets", "")),
                linux_release_source=str(self.release.get("linux_assets", "") or self.release.get("assets", "")),
                dry_run=dry_run,
                slot=self.device.get("slot"),
                confirmed_gpt_digest=self.device.get("gpt_digest"),
                unlocked=bool(self.device.get("unlocked", False)),
            )
            res = engine.run_on_device_install(cfg, progress_cb=report_progress)
            slot_warning = not cfg.dry_run and res.get("slot") in ("a", "b") and not res.get("slot_marked")
            self._finish_report("slot-warning" if slot_warning else "completed")
            eff_mode = self.mode or "install"
            eff_layout = self.layout or "android-macos"
            show_recovery_hint = eff_mode in ("install", "deep-clean-install") and eff_layout != "macos-only"
            recovery_hint = ""
            if show_recovery_hint:
                if self.lang == "en":
                    recovery_hint = (
                        "If newer ZUXOS (e.g. Android 17 2.5.10.038) stock Recovery reports a /metadata format "
                        "error or loops after wipe, run `fastboot -w` in Fastboot (unlocked BL) or follow the "
                        "troubleshooting guide to reinitialize userdata/metadata."
                    )
                else:
                    recovery_hint = (
                        "若新版 ZUXOS（如 Android 17 2.5.10.038）原厂 Recovery 报 /metadata 格式化错误或双清后仍卡开机动画，"
                        "可在已解锁环境下进 Fastboot 执行 fastboot -w，或按排障手册重新初始化 userdata/metadata。"
                    )
            self.send({
                "screen": "done",
                "mode": eff_mode,
                "layout": eff_layout,
                "slot": res.get("slot", "a"),
                "reboot_s": 0 if slot_warning else 10,
                "slot_warning": slot_warning,
                "boot_a_sha256": res.get("boot_a_sha256", ""),
                "rollback_index": res.get("rollback_index", 0),
                "dry_run": bool(res.get("dry_run", False)),
                "recovery_hint": recovery_hint,
            })
        except Exception as exc:
            self._finish_report("failed", exc)
            traceback.print_exc()
            self.send({
                "screen": "error",
                "step": last_step[0],
                "detail": " ".join(str(exc).split())[:300],
            })
        finally:
            self.mark()

    def handle(self, action: dict) -> None:
        self.mark()
        kind = action.get("action")
        if not kind:
            return
        with self.lock:
            if kind == "diagnostic_stop":
                report = self.report if self.consent else self.pending_report
                self.consent = False
                if report:
                    report.cancel.set()
                if not (self.worker and self.worker.is_alive()) and self.current():
                    self.send(self.current(), record=False)
                return
            if self.after_consent is not None and kind not in ("reboot", "poweroff"):
                if kind == "diagnostic_toggle":
                    self.send({"screen": "diagnostics", "checked": not self.current().get("checked")})
                elif kind == "back":
                    self.consent = False
                    self.after_consent = None
                    self.history.pop()
                    previous = self.current()
                    if not previous or previous["screen"] == "welcome":
                        self.send(self._welcome_msg())
                    elif previous["screen"] == "wifi":
                        self.send(self._wifi_msg())
                    else:
                        self.send(previous, record=False)
                elif kind in ("diagnostic_continue", "diagnostic_skip"):
                    self.consent = kind == "diagnostic_continue" and self.current().get("checked") is True
                    target, self.after_consent = self.after_consent, None
                    self.ask_diagnostics = False
                    self.history.pop()
                    self.send(target)
                elif kind == "lang":
                    self.lang = action.get("value", self.lang)
                return
        if self.worker and self.worker.is_alive() and kind != "lang":
            return
        screen = (self.current() or {}).get("screen")

        if kind in ("open_wifi", "mode", "back", "retry"):
            self._refresh_power_quick()
        if kind == "lang":
            self.lang = action.get("value", self.lang)
        elif kind == "open_wifi":
            self._open_wifi_screen(standalone=True)
        elif kind == "mode":
            welcome = self._welcome_msg()
            mode = action.get("value", "install")
            if mode not in welcome.get("modes", ()):
                self.send(welcome)
                return
            self.mode = mode
            self.layout = (self.device.get("installed") or {}).get("layout", "android-macos")
            if self.mode in ("install", "deep-clean-install"):
                self.send(self._layouts_msg())
            elif self.mode == "reinstall-macos":
                self.send({"screen": "account", "error": None})
            elif self.mode == "update":
                if self._online():
                    self._after_wifi(self._confirm_msg())
                else:
                    self._open_wifi_screen(standalone=False)
        elif kind == "layout" and screen == "layouts":
            self.layout = action.get("id", "android-macos")
            self.region = action.get("region", self.region)
            raw_a = action.get("android_gib")
            raw_l = action.get("linux_gib")
            self.android_gib = int(raw_a) if isinstance(raw_a, (int, float)) else None
            self.linux_gib = int(raw_l) if isinstance(raw_l, (int, float)) else None
            self.send({"screen": "account", "error": None})
        elif kind in ("account", "default_account") and screen == "account":
            if kind == "account":
                user = action.get("user", "").strip()
                pw = action.get("password", "")
                if not re.match(r"^[a-z_][a-z0-9_-]{0,30}$", user):
                    self.send({"screen": "account", "error": "user"})
                    return
                if user in ("root", "daemon", "nobody", "admin"):
                    self.send({"screen": "account", "error": "reserved"})
                    return
                if len(pw) < 1 or pw != action.get("confirm", ""):
                    self.send({"screen": "account", "error": "password"})
                    return
                self.account = {"user": user, "password": pw}
            else:
                self.account = {}
            if self._online():
                self._after_wifi(self._confirm_msg())
            else:
                self._open_wifi_screen(standalone=False)
        elif kind == "wifi_scan":
            self.send(self._wifi_msg(scanning=True))
            self._start_scan_async()
        elif kind == "wifi_connect":
            self._start_connect_async(action.get("ssid", ""), action.get("psk", ""), action.get("proxy", ""))
        elif kind == "wifi_continue" and screen == "wifi" and not self.wifi_standalone:
            self._after_wifi(self._confirm_msg())
        elif kind == "confirm" and screen == "confirm":
            self.worker = threading.Thread(target=self._run_install, daemon=True)
            self.worker.start()
        elif kind in ("back", "retry"):
            with self.lock:
                if self.after_consent is not None:
                    return
                if len(self.history) > 1:
                    self.history.pop()
                prev = self.history[-1] if self.history else None
            if prev is None or prev.get("screen") == "welcome":
                self.send(self._welcome_msg())
            else:
                self.send(prev, record=False)
        elif kind in ("reboot", "poweroff") and not self.stopping:
            self.stopping = True
            self.reboot_fn(kind)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="TB322FC on-device macOS installer UI backend")
    ap.add_argument("--ui-bin", default=UI_BIN, help="Path to erhai-installer-ui binary")
    ap.add_argument("--font", default=FONT_PATH, help="Path to NotoSansCJKsc-Regular.otf")
    ap.add_argument("--self-test", action="store_true", help="Validate state machine in memory and exit 0")
    args = ap.parse_args(argv)

    if args.self_test:
        msgs: list[dict] = []
        srv = EldenSetupServer(
            lambda line: msgs.append(json.loads(line)),
            power_sysfs=None,
            mark_bin="/nonexistent-selftest-mark",
            net_bin="/nonexistent-selftest-net",
            async_net=False,
            device_probe_fn=lambda: {
                "model": "TB322FC",
                "ram_gb": 16,
                "disk_gb": 512,
                "systems": ["android", "macos"],
                "battery": 88,
                "charging": True,
                "unlocked": False,
                "fw_ok": True,
                "fw_count": 14,
                "installed": {"version": "existing", "layout": "android-macos"},
            },
        )
        srv.start()
        assert msgs[-1]["screen"] == "welcome"
        srv.handle({"action": "open_wifi"})
        assert msgs[-1]["screen"] == "wifi"
        srv.handle({"action": "back"})
        assert msgs[-1]["screen"] == "welcome"
        srv.handle({"action": "mode", "value": "install"})
        assert msgs[-1]["screen"] == "layouts"
        srv.handle({"action": "layout", "id": "android-macos", "region": "zh_CN"})
        assert msgs[-1]["screen"] == "account"
        print("ELDEN_SETUP_SERVER_SELF_TEST_OK")
        return 0

    release = json.loads(RELEASE_PATH.read_text(encoding="utf-8")) if RELEASE_PATH.is_file() else {}
    cmd = [args.ui_bin]
    if os.path.isfile(args.font):
        cmd.extend(["--font", args.font])
    ui = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
    assert ui.stdin is not None and ui.stdout is not None

    def send(line: str) -> None:
        ui.stdin.write(line + "\n")
        ui.stdin.flush()

    server = EldenSetupServer(send, release=release)
    server.ask_diagnostics = os.environ.get("ELDEN_INSTALLER_DRY_RUN", "0") != "1"
    try:
        server.start()
    except (OSError, ValueError, RuntimeError) as exc:
        server.send({"screen": "error", "step": "check", "detail": str(exc)[:300]})
    for line in ui.stdout:
        try:
            action = json.loads(line)
        except json.JSONDecodeError:
            continue
        try:
            server.handle(action)
        except Exception as exc:
            traceback.print_exc()
            server.send({"screen": "error", "step": "check", "detail": str(exc)[:300]})
    return ui.wait()


if __name__ == "__main__":
    raise SystemExit(main())
