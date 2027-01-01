#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Protocol v2.1 example: sidebar inline page, multi-slot menubar widget, and diagnostics report."""
import json
import os
import socket
import sys
import uuid


def send_json(sock: socket.socket, obj: dict) -> None:
    sock.sendall((json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8"))


def main() -> int:
    sock_path = os.environ.get("ELDEN_BROKER_SOCK", "")
    plugin_id = os.environ.get("ELDEN_PLUGIN_ID", "com.elden.example.inline-monitor-demo")
    token = os.environ.get("ELDEN_PLUGIN_TOKEN", "")
    if not sock_path or not token:
        print("Missing ELDEN_BROKER_SOCK or ELDEN_PLUGIN_TOKEN", file=sys.stderr)
        return 1

    compact = False
    pings = 0

    def publish_ui(s: socket.socket, tel: dict) -> None:
        batt = tel.get("battery_percent", "--")
        hz = tel.get("refresh_hz", "--")
        cpu = tel.get("cpu_temp_c", "--")
        watt = tel.get("display_power_w", "--")
        send_json(s, {
            "id": str(uuid.uuid4()),
            "method": "ui.panel.set",
            "params": {
                "title": "内联监视示例",
                "subtitle": f"电量 {batt}% · 刷新率 {hz}Hz",
                "symbol": "waveform.path.ecg",
                "mode": "subpage",
                "embed": "sidebar_inline",
                "spec": {
                    "title": "实时硬件概要",
                    "symbol": "waveform.path.ecg",
                    "placement": "plugins_page",
                    "items": [
                        {"kind": "metric", "symbol": "battery.75percent", "title": "当前电量", "value": f"{batt}%"},
                        {"kind": "metric", "symbol": "display", "title": "刷新率", "value": f"{hz} Hz"},
                        {"kind": "metric", "symbol": "thermometer", "title": "CPU 温度", "value": f"{cpu} ℃"},
                        {"kind": "metric", "symbol": "bolt", "title": "系统功耗", "value": f"{watt} W"},
                        {"kind": "toggle", "id": "compact_mode", "title": "菜单栏精简显示", "bool_value": compact},
                        {"kind": "button", "id": "ping", "title": f"已刷新 {pings} 次", "button_title": "立即测试"},
                    ],
                },
            },
        })
        mb_text = f"{batt}%" if compact else f"{batt}% {hz}Hz"
        send_json(s, {
            "id": str(uuid.uuid4()),
            "method": "ui.menubar.set",
            "params": {
                "id": "inline-monitor",
                "text": mb_text,
                "symbol": "waveform.path.ecg",
                "tooltip": f"电量 {batt}% · CPU {cpu}℃",
                "action_id": "ping",
            },
        })
        send_json(s, {
            "id": str(uuid.uuid4()),
            "method": "diagnostics.report",
            "params": {
                "checks": [
                    {
                        "id": "temp",
                        "title": "核心温度状态",
                        "status": "pass" if (isinstance(cpu, (int, float)) and cpu < 75) else "info",
                        "detail": f"当前 hottest CPU 温度：{cpu} ℃",
                    },
                    {
                        "id": "power",
                        "title": "功耗采样",
                        "status": "pass",
                        "detail": f"当前系统功耗：{watt} W，刷新率 {hz} Hz",
                    },
                ]
            },
        })

    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.connect(sock_path)
        send_json(s, {
            "id": "hello-1",
            "method": "hello",
            "params": {"plugin_id": plugin_id, "token": token},
        })
        last_tel = {}
        buf = b""
        while True:
            chunk = s.recv(4096)
            if not chunk:
                break
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                if not line:
                    continue
                try:
                    msg = json.loads(line.decode("utf-8"))
                except Exception:
                    continue
                if msg.get("id") == "hello-1" and msg.get("ok"):
                    send_json(s, {"id": "tel-1", "method": "telemetry.get"})
                elif msg.get("id") == "tel-1" and msg.get("ok"):
                    last_tel = msg.get("result") or {}
                    publish_ui(s, last_tel)
                elif msg.get("event") == "telemetry.update":
                    last_tel = msg.get("params") or last_tel
                    publish_ui(s, last_tel)
                elif msg.get("event") == "ui.action":
                    if "id" in msg:
                        send_json(s, {"id": msg["id"], "ok": True})
                    params = msg.get("params") or {}
                    aid = params.get("action_id")
                    if aid == "compact_mode":
                        compact = bool(params.get("value"))
                    elif aid == "ping":
                        pings += 1
                    publish_ui(s, last_tel)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
