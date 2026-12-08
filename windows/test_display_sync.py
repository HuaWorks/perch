import asyncio
import hashlib
import hmac
import json
import threading
import unittest
from unittest.mock import AsyncMock, Mock, patch

import display_sync
import quota


class DisplaySyncTests(unittest.TestCase):
    def test_quota_text_becomes_display_entries(self):
        claude = quota.window("5 小时", 6, 1765100000) + "\n" + quota.window("每周", 3, None)
        self.assertEqual(display_sync.quota_entry("Claude", claude), {
            "name": "Claude", "ok": True, "note": "",
            "windows": [{"label": "5h", "remain": 94.0}, {"label": "Week", "remain": 97.0}],
        })
        antigravity = quota.window("Gemini Models · 每周", 0, None)
        self.assertEqual(display_sync.quota_entry("Antigravity", antigravity)["windows"],
                         [{"label": "Week", "remain": 100.0}])
        self.assertEqual(display_sync.quota_entry("DeepSeek", "CNY 35.84 · USD 1.00"),
                         {"name": "DeepSeek", "ok": True, "windows": [], "note": "Balance CNY 35.84"})
        mimo = display_sync.quota_entry("MiMo", "剩余 127,779,910,816 / 132,000,000,000 积分")
        self.assertEqual(mimo["windows"], [{"label": "Quota", "remain": 96.8}])
        zhipu = display_sync.quota_entry("智谱 GLM Coding Plan", "请右键卡片设置国内个人 Coding Plan 的 API Key")
        self.assertEqual(zhipu, {"name": "Zhipu", "ok": False, "windows": [], "note": ""})

    def test_labels_stay_short_and_ascii(self):
        self.assertEqual(display_sync.ascii_label("工具调用"), "Quota")
        self.assertEqual(display_sync.ascii_label("模型额度"), "Quota")
        self.assertEqual(display_sync.ascii_label("Gemini Models · 每周"), "Week")
        self.assertEqual(display_sync.ascii_label("每天"), "Day")

    def test_snapshot_uses_today_and_card_order(self):
        report = {"today": "2026-12-07", "days": {"2026-12-07": {
            "all": {"total": 300, "cacheRead": 120},
            "Claude": {"total": 100, "cacheRead": 20},
            "Codex": {"total": 200, "cacheRead": 100},
            "Grok": {"total": 0, "cacheRead": 0},
        }}}
        quotas = {"Codex": quota.window("每周", 2, None), "DeepSeek": "CNY 7.50"}
        result = display_sync.snapshot(report, quotas, ["DeepSeek", "Claude", "Codex"])
        self.assertEqual(result["v"], 1)
        self.assertEqual(result["tokens"], {"total": 300, "cache": 120, "services": [
            {"name": "Codex", "total": 200}, {"name": "Claude", "total": 100}]})
        self.assertEqual([q["name"] for q in result["quotas"]], ["DeepSeek", "Codex"])
        self.assertNotIn("quotas", display_sync.snapshot(report, {}, ["Codex"]))
        self.assertNotIn("tokens", display_sync.snapshot({}, quotas, ["Codex"]))

    def test_signature_matches_firmware_format(self):
        key = "ab" * 32
        body = json.dumps({"v": 1}, separators=(",", ":"))
        expected = hmac.new(bytes.fromhex(key), b'1765100000000\n{"v":1}', hashlib.sha256).hexdigest()
        self.assertEqual(display_sync.sign(key, 1765100000000, body), expected)

    def test_app_messages_sign_the_app_id(self):
        key = "ab" * 32
        message = display_sync.app_message(key, 1765100000001, "qitai", '{"icon":"x"}')
        expected = hmac.new(bytes.fromhex(key), b'1765100000001\nqitai\n{"icon":"x"}', hashlib.sha256).hexdigest()
        self.assertEqual(message, {"cmd": "msg", "app": "qitai", "seq": 1765100000001,
                                   "body": '{"icon":"x"}', "sig": expected})

    def test_icon_parts_rebuild_the_pixels(self):
        pixels = bytes(range(256)) * 36  # 48 x 48 x 4
        parts = [json.loads(body) for body in display_sync.icon_parts("vscode", pixels)]
        self.assertEqual([(p["icon"], p["part"], p["parts"]) for p in parts],
                         [("vscode", 0, 3), ("vscode", 1, 3), ("vscode", 2, 3)])
        self.assertEqual(b"".join(display_sync.base64.b64decode(p["data"]) for p in parts), pixels)
        self.assertTrue(all(len(body) < 8192 for body in display_sync.icon_parts("vscode", pixels)))

    def test_requested_icons_are_sent_once_per_connection(self):
        sync = display_sync.DisplaySync.__new__(display_sync.DisplaySync)
        sync.key, sync.recent_seqs, sync.used_opens = "ab" * 32, [], set()
        link = Mock(icons_sent=set(), request=AsyncMock(return_value={"ok": 1}))
        with patch.object(display_sync, "icon_pixels", return_value=bytes(9216)):
            asyncio.run(sync.send_icons(link, ["vscode", "not-a-tool", "vscode"]))
            asyncio.run(sync.send_icons(link, ["vscode"]))
        sent = [call.args[0] for call in link.request.await_args_list]
        self.assertEqual(len(sent), 3)
        self.assertTrue(all(m["cmd"] == "msg" and m["app"] == "qitai" for m in sent))
        seqs = [m["seq"] for m in sent]
        self.assertEqual(seqs, sorted(set(seqs)))  # strictly increasing

    def test_icon_sending_stops_when_the_display_refuses(self):
        sync = display_sync.DisplaySync.__new__(display_sync.DisplaySync)
        sync.key, sync.recent_seqs, sync.used_opens = "ab" * 32, [], set()
        link = Mock(icons_sent=set(), request=AsyncMock(return_value={"err": "app"}))
        with patch.object(display_sync, "icon_pixels", return_value=bytes(9216)):
            asyncio.run(sync.send_icons(link, ["vscode", "codex"]))
        self.assertEqual(link.request.await_count, 1)

    def test_failed_icons_are_sent_again_when_asked(self):
        sync = display_sync.DisplaySync.__new__(display_sync.DisplaySync)
        sync.key, sync.recent_seqs, sync.used_opens = "ab" * 32, [], set()
        link = Mock(icons_sent=set(), request=AsyncMock(return_value=None))
        with patch.object(display_sync, "icon_pixels", return_value=bytes(9216)):
            asyncio.run(sync.send_icons(link, ["vscode"]))
            link.request = AsyncMock(return_value={"ok": 1})
            asyncio.run(sync.send_icons(link, ["vscode"]))
        self.assertEqual(link.request.await_count, 3)
        self.assertEqual(link.icons_sent, {"vscode"})

    def test_pairing_names_this_computer(self):
        sync = display_sync.DisplaySync.__new__(display_sync.DisplaySync)
        finished = Mock()
        sync.pair_request = ("123456", None)
        sync.finish_pairing = finished
        link = Mock(request=AsyncMock(return_value={"pair": "fail", "reason": "full"}))
        asyncio.run(sync.do_pair(link))
        message = link.request.await_args.args[0]
        self.assertEqual(message["device"], display_sync.device_id())
        self.assertEqual(len(message["device"]), 32)
        self.assertTrue(message["name"])
        self.assertIn("4 台电脑", finished.call_args.args[0])

    def test_lan_link_answers_requests_and_passes_on_taps(self):
        async def scenario():
            async def board(reader, writer):
                await reader.readline()
                writer.write(b'{"open":"Codex","nonce":1,"n":1,"sig":"00"}\n{"ok":7}\n')
                await writer.drain()
                await reader.readline()  # never answered: the request times out
                await reader.readline()  # returns once the link is closed
                writer.close()
            server = await asyncio.start_server(board, "127.0.0.1", 0)
            port = server.sockets[0].getsockname()[1]
            reader, writer = await asyncio.open_connection("127.0.0.1", port)
            taps, closed = [], []
            link = display_sync.LanLink(reader, writer, taps.append, lambda: closed.append(True))
            first = await link.request({"cmd": "snap"})
            second = await link.request({"cmd": "snap"}, timeout=0.2)
            link.close()
            server.close()
            await asyncio.sleep(0.05)
            return first, second, taps
        first, second, taps = asyncio.run(scenario())
        self.assertEqual(first, {"ok": 7})
        self.assertIsNone(second)
        self.assertEqual(taps[0]["open"], "Codex")

    def test_host_from_the_display_enables_the_network(self):
        sync = display_sync.DisplaySync.__new__(display_sync.DisplaySync)
        sync.key, sync.recent_seqs, sync.used_opens = "ab" * 32, [], set()
        sync.latest, sync.status, sync.on_change = {"v": 1}, "connected", Mock()
        sync.host, sync.ip, sync.lan_retry = None, None, 1e12
        answer = {"ok": 1, "host": "qitai-8c02f4", "ip": "192.168.0.115"}
        link = Mock(icons_sent=set(), request=AsyncMock(return_value=answer))
        self.assertTrue(asyncio.run(sync.send(link)))
        self.assertEqual((sync.host, sync.ip), ("qitai-8c02f4", "192.168.0.115"))
        self.assertEqual(sync.lan_retry, 0.0)
        link.request = AsyncMock(return_value={"ok": 2, "host": "bad host;", "ip": "192.168.0.9"})
        asyncio.run(sync.send(link))
        self.assertEqual((sync.host, sync.ip), ("qitai-8c02f4", "192.168.0.115"))
        sync.lan_retry = 1e12
        link.request = AsyncMock(return_value={"ok": 3, "host": "qitai-8c02f4", "ip": "999.1.1.1"})
        asyncio.run(sync.send(link))
        self.assertEqual((sync.host, sync.ip), ("qitai-8c02f4", None))  # a bad IP is dropped, the name stays
        self.assertEqual(sync.lan_retry, 0.0)

    def test_network_is_tried_at_most_once_a_minute(self):
        sync = display_sync.DisplaySync.__new__(display_sync.DisplaySync)
        sync.key, sync.enabled, sync.pair_request, sync.host, sync.lan_retry = "ab" * 32, True, None, None, 0.0
        sync.ip = None
        self.assertIsNone(asyncio.run(sync.open_lan()))  # no host yet
        sync.host, sync.ip = "qitai-none", "192.0.2.1"
        with patch.object(display_sync.asyncio, "open_connection", AsyncMock(side_effect=OSError)) as connect:
            self.assertIsNone(asyncio.run(sync.open_lan()))
            self.assertIsNone(asyncio.run(sync.open_lan()))
        # the IP first, then the name, and nothing more within the minute
        self.assertEqual([call.args for call in connect.await_args_list],
                         [("192.0.2.1", display_sync.LAN_PORT), ("qitai-none.local", display_sync.LAN_PORT)])

    def test_snapshot_lists_shortcut_tools(self):
        result = display_sync.snapshot({}, {}, [], ["Codex", "VS Code", "Claude Code"],
                                       {"VS Code": (2, "Code.exe"), "Claude Code": (1, "claude.exe")})
        self.assertEqual(result["apps"], [
            {"name": "Codex", "icon": "codex", "state": "closed"},
            {"name": "VS Code", "icon": "vscode", "state": "running"},
            {"name": "Claude Code", "icon": "claude", "state": "running"}])

    def create_sync(self, load_key, opened=None):
        scanning = threading.Event()
        stopped = threading.Event()

        async def session(_sync):
            scanning.set()
            try:
                await asyncio.Event().wait()
            finally:
                stopped.set()

        mock_session = patch.object(display_sync.DisplaySync, "session", session)
        mock_session.start()
        self.addCleanup(mock_session.stop)
        sync = display_sync.DisplaySync(lambda: None, load_key, Mock(), opened or Mock())

        def close():
            sync.close()
            sync.thread.join(2)
            self.assertFalse(sync.thread.is_alive())

        self.addCleanup(close)
        return sync, scanning, stopped

    def flush(self, sync):
        done = threading.Event()
        sync.loop.call_soon_threadsafe(done.set)
        self.assertTrue(done.wait(2))

    def test_one_key_read_for_sync_status_sending_and_display_taps(self):
        key = "cd" * 32
        read, opened = Mock(return_value=key), Mock()
        sync, scanning, stopped = self.create_sync(read, opened)
        sync.set_enabled(True)
        self.assertTrue(scanning.wait(2))
        sync.update({"v": 1})
        link = Mock(request=AsyncMock(return_value={"ok": 1}))
        asyncio.run_coroutine_threadsafe(sync.send(link), sync.loop).result(2)
        nonce = link.request.call_args.args[0]["seq"]
        sig = hmac.new(bytes.fromhex(key), f"open\n{nonce}\n1\nCodex".encode(), hashlib.sha256).hexdigest()
        request = {"open": "Codex", "nonce": nonce, "n": 1, "sig": sig}
        for message in (dict(request, sig="00" * 32), dict(request, nonce=0), request, request):
            sync.loop.call_soon_threadsafe(sync.handle_open, message)
        self.flush(sync)
        opened.assert_called_once_with("Codex")
        for _ in range(4):
            self.assertIn("已通过蓝牙连接", sync.status_text())
        read.assert_called_once_with()
        sync.set_enabled(False)
        self.assertTrue(stopped.wait(2))
        self.assertEqual(sync.status_text(), "未开启")
        self.assertIsNone(sync.key)
        self.assertEqual(sync.recent_seqs, [])
        self.assertFalse(sync.used_opens)

    def test_unavailable_and_missing_credentials_pause_until_explicit_retry(self):
        read = Mock(side_effect=[OSError(), None, "invalid", "ac" * 32])
        sync, scanning, _ = self.create_sync(read)
        self.flush(sync)
        self.assertEqual(sync.status_text(), "未开启")
        read.assert_not_called()
        invalid_code = Mock()
        sync.pair("12a", invalid_code)
        invalid_code.assert_called_once_with("请输入屏幕上的 6 位数字配对码")
        sync.set_enabled(True)
        self.flush(sync)
        self.assertEqual(sync.status, "key-unavailable")
        sync.update({"v": 1})
        self.flush(sync)
        read.assert_called_once_with()
        self.assertFalse(scanning.is_set())
        pair = Mock()
        for _ in range(2):
            sync.set_enabled(True, pair)
            self.flush(sync)
            self.assertEqual(sync.status, "unpaired")
            self.assertFalse(scanning.is_set())
        self.assertEqual(pair.call_count, 2)
        sync.set_enabled(True)
        self.assertTrue(scanning.wait(2))
        self.assertEqual(read.call_count, 4)

    def test_permission_denial_waits_for_resume(self):
        read = Mock(return_value="ab" * 32)
        sync, scanning, _ = self.create_sync(read)
        denied = threading.Event()
        sync.on_change = lambda: denied.set() if sync.status == "denied" else None
        with patch.object(sync, "session", AsyncMock(side_effect=PermissionError())) as scan:
            sync.set_enabled(True)
            self.assertTrue(denied.wait(2))
            sync.update({"v": 1})
            self.flush(sync)
            scan.assert_awaited_once()
        sync.set_enabled(True)
        self.assertTrue(scanning.wait(2))
        read.assert_called_once_with()


if __name__ == "__main__":
    unittest.main()
