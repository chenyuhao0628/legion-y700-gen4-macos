# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Single-attempt, opt-in TB322FC installation reports. No raw log strings."""
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import threading
from urllib.parse import urlsplit
import uuid
import time


def soc_digest(root=None):
    if root is None:
        root = Path("/sys/devices/soc0")
        if not root.exists():
            root = Path("/sys/bus/soc/devices/soc0")
    try:
        if int((root / "soc_id").read_text().strip()) not in (618, 639):
            return None
        raw = (root / "serial_number").read_bytes().removesuffix(b"\n")
        if not re.fullmatch(rb"[0-9]{1,10}", raw):
            return None
        number = int(raw, 10)
        if 0 < number < 0xffffffff:
            domain = b"elden.0v0.live/hardware/sm8750/v1/"
            return "sm8750-v1-" + hashlib.sha256(domain + number.to_bytes(4, "little")).hexdigest()
    except (OSError, ValueError):
        pass
    return None


def capacity():
    try:
        size = int(Path("/sys/block/sda/size").read_text()) * 512
        if 0 < size < 2048 * 2**30:
            return size
    except (OSError, ValueError):
        pass
    return None


def firmware(active):
    sources = [Path("/run/erhai/abl-cmdline"), Path("/proc/bootconfig"), Path("/proc/cmdline")]
    if active in ("a", "b"):
        sources.append(Path("/dev/disk/by-partlabel/vbmeta_" + active))
    for path in sources:
        try:
            with path.open("rb") as f:
                # Only an explicitly named ZUXOS build, never infer from a firmware hash.
                m = re.search(rb"(?:ZUXOS|TB322FC)[_ :A-Za-z0-9.=-]{0,28}?(?<![0-9])(?<![0-9]\.)"
                              rb"(\d{1,2}\.\d{1,2}\.\d{1,2}\.\d{3})(?![0-9]|\.\d)", f.read(65536), re.I)
            if m:
                return m[1].decode("ascii")
        except OSError:
            pass
    return None


def partitions():
    rows = []
    incomplete = False
    for path in Path("/sys/block/sda").glob("sda[0-9]*"):
        try:
            data = dict(line.split("=", 1) for line in (path / "uevent").read_text().splitlines() if "=" in line)
            name = data.get("PARTNAME")
            if name not in {"userdata", "macos", "macos_esp", "macos_nvram", "linux_rootfs", "shared_data", "super"}:
                name = "other"
            rows.append(dict(kind=name, start=int((path / "start").read_text()), sectors=int((path / "size").read_text())))
        except (ValueError, OSError):
            incomplete = True
    return sorted(rows, key=lambda r: r["start"])[:64], incomplete or len(rows) > 64


def snapshot():
    import elden_gpt_carve as gpt
    slots = {}
    try:
        slots = gpt.boot_slot_status(gpt.read_lun4_entries(Path("/dev/sde")))
    except Exception:
        pass
    active = [name[-1] for name, info in slots.items() if info["active"]]
    slot = active[0] if len(active) == 1 else None
    def flags(key):
        if key in slots:
            return {k: slots[key][k] for k in ("active", "successful", "unbootable")}
    rows, partial = partitions()
    return dict(capacity=capacity(), hardware=soc_digest(), active=slot, a=flags("boot_a"), b=flags("boot_b"),
                firmware=firmware(slot), partitions=rows, partial=partial)


def versions(release):
    def tag(value):
        # Match TabletInspection.releaseTag. Only official base tags go to the website.
        if isinstance(value, str):
            match = re.fullmatch(r"(v[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}-elden)"
                                 r"(?:-[A-Za-z0-9][A-Za-z0-9._-]*)?", value)
            if match:
                return match[1]
    source = str(release.get("assets") or "").rstrip("/")
    return tag(release.get("version")), tag(source.rsplit("/", 1)[-1])


class Report:
    def __init__(self, session, mode, layout, android, linux, installer=None, target=None):
        self.cancel = threading.Event()
        self.proxy = os.environ.get("https_proxy")
        self.fields = dict(model="TB322FC", consent=True, session=session, event=str(uuid.uuid4()),
                           mode=mode, layout=layout, android=android, linux=linux)
        self.fields.update(installer=installer, target=target)
        self.started = time.monotonic()
        self.steps = []
        self.offsets = []
        self.before = False
        self.probe = threading.Thread(target=self._read, daemon=True)
        self.probe.start()

    def _read(self):
        try:
            if not self.cancel.is_set():
                self.fields.update(snapshot())
        except Exception:
            pass

    def mark(self, stage):
        if stage in self.steps:
            return
        if stage == "download":
            # Only call it a pre-partition snapshot if the probe finished during checks.
            self.before = not self.probe.is_alive()
        self.steps.append(stage)
        self.offsets.append(int((time.monotonic() - self.started) * 1000))

    def finish(self, result, exc=None, *, settled=None):
        if self.cancel.is_set():
            if settled:
                settled()
            return
        error = None
        if exc is not None:
            error = next((name for cls, name in ((TimeoutError, "timeout"), (ValueError, "validation"),
                          (OSError, "io"), (RuntimeError, "runtime")) if isinstance(exc, cls)), "other")

        end = int((time.monotonic() - self.started) * 1000)
        timeline = [dict(stage=stage, start=start, end=stop, duration=stop-start)
                    for stage, start, stop in zip(self.steps, self.offsets, self.offsets[1:] + [end])]
        code = "slot-warning" if result == "slot-warning" else error
        if code and self.steps:
            code = self.steps[-1] + "." + code

        def send():
            try:
                self.probe.join(2)
                if self.probe.is_alive() or self.cancel.is_set() or "partitions" not in self.fields:
                    return
                after = None
                try:
                    final = snapshot()
                    after = {k: final[k] for k in ("partitions", "partial", "active", "a", "b")}
                except Exception:
                    pass
                data = json.dumps(dict(self.fields, steps=self.steps, result=result, error=error, code=code,
                                       timeline=timeline, initial="before" if self.before else "during",
                                       after=after), separators=(",", ":")).encode()
                if self.cancel.is_set() or len(data) > 16384:
                    return
                host = "elden.0v0.live"
                if self.proxy:
                    proxy = urlsplit(self.proxy)
                    if proxy.scheme != "http" or not proxy.hostname or not proxy.port or proxy.username is not None:
                        return
                    conn = http.client.HTTPSConnection(proxy.hostname, proxy.port, timeout=5)
                    conn.set_tunnel(host, 443)
                else:
                    conn = http.client.HTTPSConnection(host, timeout=5)
                try:
                    if self.cancel.is_set():
                        return
                    conn.connect()
                    if not self.cancel.is_set():
                        conn.request("POST", "/api/v1/toolbox/diagnostics", data, {"Content-Type": "application/json"})
                        conn.getresponse().read(256)
                finally:
                    conn.close()
            except Exception:
                pass  # Never retry, print, or block installation.
            finally:
                if settled:
                    settled()
        threading.Thread(target=send, daemon=True).start()
