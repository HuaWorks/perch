import asyncio
import hashlib
import hmac
import json
import threading
import time
import unittest
from unittest.mock import AsyncMock, Mock, patch

import display_sync
import quota


class FakeBoard:
    """The display's side of pairing, as in the firmware's pairing.cpp."""

    def __init__(self, code):
        self.code, self.k, self.key = code, None, None

    def answer(self, message):
        if message["cmd"] == "pair":
            secret = bytes(range(32))
            pub, their = display_sync.x25519(secret), bytes.fromhex(message["pub"])
            self.k = display_sync.pairing_secret(self.code, display_sync.x25519(secret, their), their, pub)
            return {"pair": "pub", "pub": pub.hex()}
        if hmac.compare_digest(message["proof"], display_sync.label_mac(self.k, "computer")):
            self.key = display_sync.label_mac(self.k, "key")
            return {"pair": "ok", "proof": display_sync.label_mac(self.k, "display")}
        return {"pair": "fail", "reason": "code"}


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
        sync.pair_request = ("123456", None, None)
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

    def test_x25519_matches_rfc_7748(self):
        alice = bytes.fromhex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
        bob = bytes.fromhex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
        self.assertEqual(display_sync.x25519(alice).hex(),
                         "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")
        self.assertEqual(display_sync.x25519(alice, display_sync.x25519(bob)).hex(),
                         "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742")

    def test_pairing_proves_the_code_without_sending_it(self):
        for typed, result in (("123456", None), ("654321", "配对码不正确")):
            board = FakeBoard("123456")
            sync = display_sync.DisplaySync.__new__(display_sync.DisplaySync)
            sync.pair_request, sync.recent_seqs, sync.used_opens = (typed, None, Mock()), [], set()
            sync.finish_pairing, sync.save_key = Mock(), Mock()
            link = Mock(request=AsyncMock(side_effect=board.answer))
            asyncio.run(sync.do_pair(link))
            sent = json.dumps([call.args[0] for call in link.request.await_args_list])
            self.assertNotIn("123456", sent)
            failure = sync.finish_pairing.call_args.args[0]
            if result is None:
                self.assertIsNone(failure)
                self.assertEqual(sync.key, board.key)
                sync.save_key.assert_called_once_with(board.key)
                self.assertNotIn(board.key, sent)
            else:
                self.assertIn(result, failure)
                self.assertIsNone(board.key)

    def test_pairing_rejects_a_display_that_does_not_know_the_code(self):
        board = FakeBoard("123456")
        def lying(message):
            answer = board.answer(message)
            if answer.get("proof"):
                answer["proof"] = "00" * 32
            return answer
        sync = display_sync.DisplaySync.__new__(display_sync.DisplaySync)
        sync.pair_request, sync.finish_pairing, sync.save_key = ("123456", None, Mock()), Mock(), Mock()
        asyncio.run(sync.do_pair(Mock(request=AsyncMock(side_effect=lying))))
        self.assertIn("干扰", sync.finish_pairing.call_args.args[0])
        sync.save_key.assert_not_called()

    def test_pair_input_takes_an_optional_ip(self):
        parse = display_sync.parse_pair_input
        self.assertEqual(parse("123456"), ("123456", None))
        self.assertEqual(parse(" 123 456 "), ("123456", None))
        self.assertEqual(parse("123456 192.168.0.213"), ("123456", "192.168.0.213"))
        self.assertEqual(parse("123 456，192.168.0.213"), ("123456", "192.168.0.213"))
        self.assertEqual(parse("12345"), (None, None))

    def test_display_is_found_only_with_the_right_key(self):
        key, other = "ab" * 32, "cd" * 32

        async def scenario(asking_key):
            loop = asyncio.get_running_loop()
            asked = []

            class Board(asyncio.DatagramProtocol):
                def connection_made(self, transport):
                    self.transport = transport

                def datagram_received(self, data, addr):
                    q = json.loads(data)
                    asked.append(q)
                    text = f"find\n{q['t']}\n{q['nonce']}".encode()
                    if hmac.compare_digest(q["sig"], hmac.new(bytes.fromhex(key), text, hashlib.sha256).hexdigest()):
                        sig = hmac.new(bytes.fromhex(key), f"here\n{q['t']}\n{q['nonce']}".encode(),
                                       hashlib.sha256).hexdigest()
                        self.transport.sendto(json.dumps({"a": "here", "t": q["t"], "nonce": q["nonce"],
                                                          "sig": sig}).encode(), addr)

            transport, _ = await loop.create_datagram_endpoint(Board, local_addr=("127.0.0.1", 0))
            port = transport.get_extra_info("sockname")[1]
            with patch.object(display_sync, "LAN_PORT", port):
                found = await display_sync.find_display(asking_key, "127.0.0.1", timeout=0.6)
            transport.close()
            return found, asked

        found, asked = asyncio.run(scenario(key))
        self.assertEqual(found, "127.0.0.1")
        self.assertNotIn(key, json.dumps(asked))
        found, asked = asyncio.run(scenario(other))
        self.assertIsNone(found)
        self.assertEqual(len(asked), 3)  # asked again when there was no answer

    def test_network_connects_to_where_the_display_answered(self):
        sync = display_sync.DisplaySync.__new__(display_sync.DisplaySync)
        sync.key, sync.enabled, sync.pair_request, sync.ip = "ab" * 32, False, None, None
        with patch.object(display_sync, "find_display", AsyncMock(return_value="192.0.2.1")) as find:
            self.assertIsNone(asyncio.run(sync.open_lan()))  # sync is off: no question at all
            find.assert_not_awaited()
            sync.enabled = True
            with patch.object(display_sync.asyncio, "open_connection", AsyncMock(side_effect=OSError)) as connect:
                self.assertIsNone(asyncio.run(sync.open_lan()))
        self.assertEqual(connect.await_args.args, ("192.0.2.1", display_sync.LAN_PORT))
        self.assertEqual(sync.ip, "192.0.2.1")

    def test_searching_starts_only_when_sync_is_turned_on(self):
        find = AsyncMock(return_value=None)
        with patch.object(display_sync, "find_display", find), patch.object(display_sync, "SEARCH_INTERVAL", 0.05):
            sync = display_sync.DisplaySync(lambda: None, Mock(return_value="ab" * 32), Mock())
            try:
                time.sleep(0.3)
                find.assert_not_awaited()  # off by default: the network is not asked
                sync.set_enabled(True)
                deadline = time.time() + 2
                while find.await_count < 3 and time.time() < deadline:
                    time.sleep(0.02)
                self.assertGreaterEqual(find.await_count, 3)  # asked again while not found
                self.assertIn("正在寻找屏幕", sync.status_text())
                sync.set_enabled(False)
                time.sleep(0.15)
                count = find.await_count
                time.sleep(0.3)
                self.assertEqual(find.await_count, count)  # turned off: no more questions
            finally:
                sync.close()
                sync.thread.join(2)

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
            self.assertIn("已通过 Wi-Fi 连接", sync.status_text())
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


if __name__ == "__main__":
    unittest.main()
