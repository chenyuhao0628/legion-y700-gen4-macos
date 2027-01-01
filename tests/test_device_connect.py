# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Offline device tests. Never inspect a host disk or contact a server."""
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import mock_open, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/installer"))
import elden_diagnostics as diagnostics
from elden_setup_server import EldenSetupServer


class DeviceConnect(unittest.TestCase):
    def test_smem_vector(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "soc_id").write_text("639")
            serial = root / "serial_number"
            serial.write_text("305419896\n")
            self.assertEqual(diagnostics.soc_digest(root),
                             "sm8750-v1-24952f8f98f4a97b3b5f2a34859aaf4a0308d5b180b57f499181f5c486ca1544")
            for invalid in ("", "0", "-1", "0x12345678", "+2", "2_1", "4294967295", "4294967296"):
                serial.write_text(invalid)
                self.assertIsNone(diagnostics.soc_digest(root))

    def test_only_base_release_tags_leave_device(self):
        base = "v1.0.5-elden"
        for suffix in ("", "-toolkit-npu", "-A.b_2-1", "-" + "a" * 64):
            tag = base + suffix
            self.assertEqual(diagnostics.versions({"version": tag, "assets": "https://host/" + tag + "/"}),
                             (base, base))
        for suffix in ("-", "-.dev", "-x?token", "-x\n", "-x/y?token"):
            self.assertEqual(diagnostics.versions({"version": base + suffix, "assets": base + suffix}),
                             (None, None))

    def test_firmware_markers(self):
        for text, version in [(b"ZUXOS_1.1.11.073", "1.1.11.073"),
                              (b"TB322FC_ZUXOS_1.5.10.358", "1.5.10.358"),
                              (b"ZUXOS_build2.1:user=1.5.10.358", "1.5.10.358"),
                              (b"ZUXOS_build2.version.1.5.10.358", "1.5.10.358"),
                              (b"unknown=1.5.10.358", None), (b"ZUXOS_101.5.10.358", None),
                              (b"ZUXOS_1.5.10.3589", None), (b"ZUXOS_3.1.5.10.358", None),
                              (b"TB322FC_" + b"a" * 29 + b"1.5.10.358", None)]:
            with self.subTest(text=text), patch.object(Path, "open", mock_open(read_data=text)):
                self.assertEqual(diagnostics.firmware("a"), version)

    def test_back_during_consent_does_not_advance(self):
        messages = []
        server = EldenSetupServer(lambda line: messages.append(json.loads(line)), async_net=False)
        server.mark = lambda: None
        server.ask_diagnostics = True
        server.send({"screen": "wifi", "connecting": "test"})
        server._after_wifi({"screen": "confirm"})
        server.handle({"action": "diagnostic_toggle"})
        server.handle({"action": "back"})
        self.assertEqual(messages[-1]["screen"], "wifi")
        self.assertFalse(messages[-1].get("connecting"))
        self.assertFalse(server.consent)
        server._after_wifi({"screen": "confirm"})
        self.assertEqual(messages[-1]["screen"], "diagnostics")
        self.assertFalse(messages[-1]["checked"])

    def test_consent(self):
        for toggle, action, expected in [(False, "diagnostic_continue", False), (True, "diagnostic_skip", False),
                                          (True, "diagnostic_continue", True)]:
            messages = []
            server = EldenSetupServer(lambda line: messages.append(json.loads(line)), async_net=False)
            server.mark = lambda: None
            server.ask_diagnostics = True
            server._after_wifi({"screen": "confirm"})
            self.assertFalse(messages[-1]["checked"])
            if toggle:
                server.handle({"action": "diagnostic_toggle"})
            server.handle({"action": action})
            self.assertEqual(messages[-1]["screen"], "confirm")
            self.assertEqual(server.consent, expected)
            server.handle({"action": "diagnostic_stop"})
            self.assertFalse(server.consent)

    def test_only_confirm_prompts_and_background_refresh_cannot_replace_it(self):
        messages = []
        server = EldenSetupServer(lambda line: messages.append(json.loads(line)), async_net=False,
                                  clock_sync_fn=lambda force: None, power_sysfs=None)
        server.mark = lambda: None
        server.ask_diagnostics = True
        server.wifi_ip = "192.0.2.1"
        server.device = {"installed": {"layout": "android-macos"}, "battery": 75}
        server.send(server._welcome_msg())
        with patch.object(server, "_refresh_net_status_quick"), patch.object(server, "_erhai_net", return_value=""), \
             patch("elden_setup_server.time.sleep"), patch.dict(os.environ):
            server._prewarm_wifi()
            self.assertEqual(messages[-1]["screen"], "welcome")
            server.handle({"action": "open_wifi"})
            server.handle({"action": "wifi_connect", "ssid": "test"})
            self.assertEqual(messages[-1]["screen"], "wifi")
            self.assertIsNone(server.after_consent)
            server.handle({"action": "back"})
            server.handle({"action": "mode", "value": "update"})
            self.assertEqual(messages[-1]["screen"], "diagnostics")
            server._await_power_ready()
            server._prewarm_wifi()
            server._after_wifi({"screen": "welcome"})
            server.send(server._wifi_msg(error="timeout"))
            server.handle({"action": "open_wifi"})
            self.assertEqual(messages[-1]["screen"], "diagnostics")
            server.handle({"action": "diagnostic_skip"})
            self.assertEqual(messages[-1]["screen"], "confirm")
            self.assertFalse(server.consent)

    def test_power_actions_during_consent(self):
        for action in ("reboot", "poweroff"):
            calls = []
            server = EldenSetupServer(lambda line: None, reboot_fn=calls.append)
            server.mark = lambda: None
            server.ask_diagnostics = True
            server._after_wifi({"screen": "confirm"})
            server.handle({"action": "confirm"})
            self.assertIsNone(server.worker)
            server.handle({"action": action})
            self.assertEqual(calls, [action])
            self.assertFalse(server.consent)

    def test_cancel_pending_upload_and_isolate_later_attempt(self):
        queued = []
        server = EldenSetupServer(lambda line: None)
        server.mark = lambda: None
        with patch.object(diagnostics, "snapshot", return_value={"partitions": []}), \
             patch.object(diagnostics.http.client, "HTTPSConnection") as https, \
             patch.object(diagnostics.threading.Thread, "start", lambda thread: queued.append(thread.run)), \
             patch.object(diagnostics.threading.Thread, "join"), \
             patch.dict(os.environ, {"https_proxy": "http://proxy.example:8080"}):
            def finish():
                server.consent = True
                server.report = diagnostics.Report("synthetic", "install", "macos", 0, 0)
                queued.pop(0)()  # Initial probe
                server._finish_report("completed")
                self.assertIsNone(server.report)
                return server.pending_report, queued.pop(0)

            first, send_first = finish()
            server.handle({"action": "diagnostic_stop"})
            self.assertTrue(first.cancel.is_set())
            second, send_second = finish()
            send_first()
            https.assert_not_called()
            self.assertIs(server.pending_report, second)
            self.assertFalse(second.cancel.is_set())
            https.return_value.connect.side_effect = lambda: server.handle({"action": "diagnostic_stop"})
            send_second()
            https.assert_called_once_with("proxy.example", 8080, timeout=5)
            https.return_value.set_tunnel.assert_called_once_with("elden.0v0.live", 443)
            https.return_value.request.assert_not_called()
            self.assertIsNone(server.pending_report)

            https.return_value.connect.side_effect = None
            _, send_third = finish()
            send_third()
            https.return_value.request.assert_called_once()
            self.assertNotIn(b"proxy.example", https.return_value.request.call_args.args[2])
            self.assertIsNone(server.pending_report)

    def test_redaction_and_cancellation(self):
        with patch.object(diagnostics, "snapshot", return_value={"partitions": []}), \
             patch.object(diagnostics.http.client, "HTTPSConnection") as https, \
             patch.object(diagnostics.threading.Thread, "start", lambda thread: thread.run()), \
             patch.object(diagnostics.threading.Thread, "join"), \
             patch.object(diagnostics.threading.Thread, "is_alive", return_value=False), \
             patch.dict(os.environ, {"https_proxy": ""}):
            report = diagnostics.Report("synthetic", "install", "macos", 0, 0)
            report.mark("check")
            report.mark("download")
            report.finish("failed", ValueError("/secret/raw"))
            data = json.loads(https.return_value.request.call_args.args[2])
            self.assertEqual(data["error"], "validation")
            self.assertEqual(data["code"], "download.validation")
            self.assertEqual(data["initial"], "before")
            self.assertEqual(data["timeline"][0]["end"], data["timeline"][1]["start"])
            self.assertEqual(diagnostics.versions({"version": "dev", "assets": "https://host/v1.0.4-elden/"}),
                             (None, "v1.0.4-elden"))
            self.assertNotIn("secret", json.dumps(data))
            report.cancel.set()
            report.finish("failed")
            https.assert_called_once()
