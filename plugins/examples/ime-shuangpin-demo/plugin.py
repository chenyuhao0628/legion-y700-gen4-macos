#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Minimal Xiaohe Shuangpin (小鹤双拼) slot.keyboard.ime demo provider for Elden Protocol v2.1."""
import json
import os
import socket
import sys

# Minimal Xiaohe Shuangpin sample lexicon (2 keys -> Chinese word/phrase).
SHUANGPIN_WORDS = {
    "nihk": [("你好", "nǐ hǎo"), ("拟好", "nǐ hǎo")],
    "ni": [("你", "nǐ"), ("呢", "ne"), ("泥", "ní")],
    "hk": [("好", "hǎo"), ("号", "hào"), ("豪", "háo")],
    "vsgo": [("中国", "zhōng guó")],
    "vswf": [("中文", "zhōng wén")],
    "qiyu": [("其余", "qí yú")],
    "jmtm": [("今天", "jīn tiān")],
    "mjtm": [("明天", "míng tiān")],
    "kevi": [("可以", "kě yǐ")],
    "xexe": [("谢谢", "xiè xie")],
    "dfnm": [("电脑", "diàn nǎo")],
    "pjbm": [("平板", "píng bǎn")],
    "jmpm": [("键盘", "jiàn pán")],
    "rfjm": [("软件", "ruǎn jiàn")],
    "yijm": [("硬件", "yìng jiàn")],
}

FALLBACK_SYLLABLES = {
    "vs": ["中", "种", "重"],
    "go": ["国", "过", "果"],
    "wf": ["文", "问", "稳"],
    "jm": ["今", "进", "近", "键"],
    "tm": ["天", "田", "甜"],
    "ke": ["可", "客", "课"],
    "vi": ["以", "已", "意"],
    "xe": ["谢", "写", "些"],
    "df": ["电", "点", "店"],
    "nm": ["脑", "闹", "恼"],
    "pj": ["平", "屏", "评"],
    "bm": ["板", "版", "半"],
    "pm": ["盘", "判", "盼"],
}


def compose(raw: str):
    code = (raw or "").strip().lower()
    if not code:
        return []
    out = []
    seen = set()
    for length in range(len(code), 0, -1):
        prefix = code[:length]
        if prefix in SHUANGPIN_WORDS:
            for word, comment in SHUANGPIN_WORDS[prefix]:
                if word not in seen:
                    seen.add(word)
                    out.append({"text": word, "consumed": length, "comment": comment})
        elif prefix in FALLBACK_SYLLABLES:
            for ch in FALLBACK_SYLLABLES[prefix]:
                if ch not in seen:
                    seen.add(ch)
                    out.append({"text": ch, "consumed": length})
        if len(out) >= 16:
            break
    return out


def send_json(sock: socket.socket, obj: dict) -> None:
    sock.sendall((json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8"))


def main() -> int:
    sock_path = os.environ.get("ELDEN_BROKER_SOCK", "")
    plugin_id = os.environ.get("ELDEN_PLUGIN_ID", "com.elden.example.ime-shuangpin-demo")
    token = os.environ.get("ELDEN_PLUGIN_TOKEN", "")
    if not sock_path or not token:
        print("Missing ELDEN_BROKER_SOCK or ELDEN_PLUGIN_TOKEN", file=sys.stderr)
        return 1

    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.connect(sock_path)
        send_json(s, {
            "id": "hello-1",
            "method": "hello",
            "params": {"plugin_id": plugin_id, "token": token},
        })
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
                if msg.get("event") == "ime.compose":
                    req_id = msg.get("id")
                    params = msg.get("params") or {}
                    if params.get("secure"):
                        send_json(s, {"id": req_id, "ok": False, "error": "secure_input_blocked"})
                        continue
                    raw = str(params.get("raw", ""))
                    send_json(s, {"id": req_id, "ok": True, "result": {"candidates": compose(raw)}})
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
