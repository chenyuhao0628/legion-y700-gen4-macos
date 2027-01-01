#!/usr/bin/env -S /opt/elden/python/bin/python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
# 50-line zero-dependency Python plugin template for EldenStatus Stage 3 Broker.
# Note: on the Y700 tablet use /opt/elden/python/bin/python3 (system python3 is absent);
# on a standard Mac dev host you may change the shebang to `#!/usr/bin/env python3`.
import json, os, socket, uuid

sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sock.connect(os.environ["ELDEN_BROKER_SOCK"])
reader = sock.makefile("r", encoding="utf-8")

def send(obj):
    sock.sendall((json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8"))

clicks = 0
def render(tel):
    send({"id": str(uuid.uuid4()), "method": "ui.card.set", "params": {
        "title": "Python 极简模板",
        "symbol": "chevron.left.forwardslash.chevron.right",
        "placement": "plugins_page",
        "items": [
            {"kind": "metric", "symbol": "battery.75percent", "title": "当前电量",
             "value": f"{tel.get('battery_percent', '--')}% · {tel.get('refresh_hz', '--')}Hz"},
            {"kind": "button", "id": "ping", "symbol": "hand.tap",
             "title": f"已点击 {clicks} 次", "button_title": "点我测试"},
        ],
    }})

send({"id": "hello", "method": "hello", "params": {
    "plugin_id": os.environ["ELDEN_PLUGIN_ID"], "token": os.environ["ELDEN_PLUGIN_TOKEN"]
}})
send({"id": "init", "method": "telemetry.get"})

last_tel = {}
for line in reader:
    msg = json.loads(line)
    if msg.get("id") == "init" and msg.get("ok"):
        last_tel = msg.get("result") or {}
        render(last_tel)
    elif msg.get("event") == "telemetry.update":
        last_tel = msg.get("params") or last_tel
        render(last_tel)
    elif msg.get("event") == "ui.action":
        if "id" in msg:
            send({"id": msg["id"], "ok": True})
        if (msg.get("params") or {}).get("action_id") == "ping":
            clicks += 1
            render(last_tel)
            send({"id": str(uuid.uuid4()), "method": "ui.overlay.show", "params": {
                "title": f"Python 插件已响应（第 {clicks} 次）", "symbol": "checkmark.circle.fill", "duration_ms": 1500
            }})
