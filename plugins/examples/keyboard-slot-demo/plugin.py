#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Zero-dependency Python 3 example for Protocol v2 `slot.keyboard`."""
import json
import os
import socket
import sys


def send_json(sock: socket.socket, obj: dict) -> None:
    sock.sendall((json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8"))


def main() -> int:
    sock_path = os.environ.get("ELDEN_BROKER_SOCK", "")
    plugin_id = os.environ.get("ELDEN_PLUGIN_ID", "com.elden.example.keyboard-slot-demo")
    token = os.environ.get("ELDEN_PLUGIN_TOKEN", "")
    state_file = os.environ.get("ELDEN_DEMO_LOG", "")
    if not sock_path or not token:
        print("Missing ELDEN_BROKER_SOCK or ELDEN_PLUGIN_TOKEN", file=sys.stderr)
        return 1

    def log_event(entry: dict) -> None:
        if not state_file:
            return
        with open(state_file, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry, ensure_ascii=False) + "\n")

    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.connect(sock_path)
        send_json(s, {
            "id": "hello-1",
            "method": "hello",
            "params": {"plugin_id": plugin_id, "token": token},
        })
        buf = b""
        visible = False
        hello_ok = False
        while True:
            chunk = s.recv(4096)
            if not chunk:
                break
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                if not line:
                    continue
                msg = json.loads(line.decode("utf-8"))
                log_event(msg)
                if msg.get("id") == "hello-1" and msg.get("ok"):
                    hello_ok = True
                    send_json(s, {"id": "sub-focus", "method": "focus.subscribe"})
                    if "--send-key" in sys.argv:
                        idx = sys.argv.index("--send-key")
                        if idx + 1 < len(sys.argv):
                            vk = int(sys.argv[idx + 1])
                            send_json(s, {
                                "id": "key-init",
                                "method": "input.key_event",
                                "params": {"key_code": vk, "event_type": "tap"},
                            })
                    continue
                if not hello_ok:
                    continue
                ev = msg.get("event")
                if ev == "slot.keyboard.show":
                    visible = True
                    send_json(s, {
                        "id": "key-on-show",
                        "method": "input.key_event",
                        "params": {"key_code": 0, "event_type": "tap"},
                    })
                elif ev == "slot.keyboard.hide":
                    visible = False
                elif ev == "slot.keyboard.toggle":
                    visible = not visible
                    log_event({"toggled_visible": visible})
                elif ev == "focus.changed":
                    params = msg.get("params") or {}
                    if params.get("secure_input"):
                        visible = False
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
