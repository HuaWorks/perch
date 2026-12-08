"""Mirror quotas, today's tokens and the shortcut tools to the ESP32 desk display over Bluetooth LE.

Same protocol as Sources/Features/Display/DisplaySync.swift. Messages are single-line JSON
written to RX (split by MTU) and answered on TX notifications:
    {"cmd":"pair","code":"123456","name":"<computer>","device":"<id>"} -> {"pair":"ok","key":"<hex>"}
        | {"pair":"fail","reason":"code"|"not_pairing"|"full"}
The display keeps a key for each of up to 4 computers; pairing again with the same device id
replaces this computer's key instead of taking another place.
    {"cmd":"snap","seq":N,"body":"<snapshot>","sig":"<hex>"} -> {"ok":N} | {"ok":N,"need":["vscode"]} | {"err":"auth"}
sig = HMAC-SHA256(key, f"{seq}\\n{body}"), seq is a millisecond timestamp and must increase.
"need" lists tool icons the display does not have yet. Each is sent as a few messages to its 栖台 app:
    {"cmd":"msg","app":"qitai","seq":N,"body":"<part>","sig":"<hex>"}, sig = HMAC-SHA256(key, f"{seq}\\nqitai\\n{body}")
    part = {"icon":"vscode","part":0,"parts":3,"data":"<base64>"}; the parts together are 48x48 straight RGBA.
Tapping a tool on the display sends an unsolicited TX line:
    {"open":"Codex","nonce":N,"n":K,"sig":"<hex>"}, sig = HMAC-SHA256(key, f"open\\n{N}\\n{K}\\nCodex")
where N is one of our recent snap seqs and K a counter, so a recorded tap cannot be replayed.
Over Bluetooth, answers also carry "host":"qitai-xxxxxx" and "ip":"a.b.c.d" while the display is on Wi-Fi.
We then connect to ip:7788 over TCP, or <host>.local:7788 when the IP does not answer (mDNS is not reliable
on busy networks; Windows resolves .local names itself), send the same lines there and let go of
Bluetooth for other computers; if the network goes quiet we go back to Bluetooth and try it again a minute later.
Pairing always goes over Bluetooth.
Bluetooth and the network run on their own thread and asyncio loop so the wx UI never waits on them.
"""
import asyncio
import base64
import hashlib
import hmac
import ipaddress
import json
import platform
import uuid
import re
import threading
import time
from datetime import datetime
from pathlib import Path

SERVICE = "6e1f0001-5a8c-4d3a-9b1e-3c7a2f9d4b10"
RX = "6e1f0002-5a8c-4d3a-9b1e-3c7a2f9d4b10"
TX = "6e1f0003-5a8c-4d3a-9b1e-3c7a2f9d4b10"
KEY_TARGET = "Agent Daily Tools/Display pairing key"
HEARTBEAT = 60  # seconds; the display shows Offline after 150 s without data
LAN_PORT = 7788
LAN_RETRY = 60  # seconds between attempts to reach the display over the network
LAN_TIMEOUT = 4  # seconds; the display answers over the network well within this, silence means it is gone
MIN_INTERVAL = 5  # seconds between sends when the data keeps changing (the panel re-renders often)

LABELS = (("5 小时", "5h"), ("每周", "Week"), ("每天", "Day"), ("每月", "Month"), ("主额度", "Main"), ("次额度", "2nd"))
NAMES = {"智谱 GLM Coding Plan": "Zhipu"}
# Icon names on the display, same as the macOS Tool.iconName.
ICONS = {"Claude Code": "claude", "Codex": "codex", "DeepSeek Harness": "deepseek", "Cursor": "cursor",
         "Antigravity": "antigravity", "ZCode": "zcode", "VS Code": "vscode"}
# The display has a black background, so it gets the dark-theme icons.
DISPLAY_ICONS = Path(__file__).resolve().with_name("tool-icons-dark")
if not DISPLAY_ICONS.is_dir():
    DISPLAY_ICONS = Path(__file__).resolve().parents[1] / "shared/tool-icons/dark"
ICON_SIZE = 48
ICON_PART_BYTES = 3072  # 3 parts per icon; each message stays well under the display's 8 KB line limit


def ascii_label(label):
    """The display only has Latin fonts, so window labels are mapped to short English names."""
    for zh, en in LABELS:
        label = label.replace(zh, en)
    label = re.sub(r"\s+", " ", re.sub(r"[^\x20-\x7e]", " ", label)).strip(" ·")
    if not label:
        return "Quota"
    return label.split(" ")[-1] if len(label) > 6 else label


def quota_entry(name, text):
    """Convert one card's text from quota.query into the display's quota entry."""
    windows, note = [], ""
    for line in (text or "").splitlines():
        for label, remain in re.findall(r"(.*?)剩余 (\d+(?:\.\d+)?)%", line):
            windows.append({"label": ascii_label(label), "remain": float(remain)})
        plan = re.match(r"剩余 ([\d,]+) / ([\d,]+) 积分", line)
        if plan:
            left, total = (int(n.replace(",", "")) for n in plan.groups())
            if total:
                windows.append({"label": "Quota", "remain": round(left * 100 / total, 1)})
        balance = re.match(r"([A-Z]{3}) (\d[\d.,]*)", line)
        if balance and not note:
            note = f"Balance {balance.group(1)} {balance.group(2)}"
    return {"name": NAMES.get(name, name), "ok": bool(windows or note), "windows": windows, "note": note}


def snapshot(report, quotas, order, shortcuts=(), running=()):
    """The display's data model: see main/snapshot.hpp in the firmware.

    shortcuts is the panel's tool order; running the tools with an open window. Windows only
    knows whether a tool is running, not whether it is working or waiting for a reply.
    """
    result = {"v": 1, "updated": datetime.now().strftime("%H:%M")}
    day = (report or {}).get("days", {}).get((report or {}).get("today"), {})
    if day:
        total = day.get("all", {})
        services = sorted(({"name": k, "total": v["total"]} for k, v in day.items() if k != "all" and v.get("total")),
                          key=lambda s: -s["total"])
        result["tokens"] = {"total": total.get("total", 0), "cache": total.get("cacheRead", 0), "services": services}
    entries = [quota_entry(name, quotas[name]) for name in order if name in quotas]
    if entries:
        result["quotas"] = entries
    result["apps"] = [{"name": name, "icon": ICONS.get(name, ""), "state": "running" if name in running else "closed"}
                      for name in shortcuts]
    return result


def valid_key(value):
    return isinstance(value, str) and re.fullmatch(r"[0-9a-fA-F]{64}", value) is not None


def sign(key_hex, seq, body):
    return hmac.new(bytes.fromhex(key_hex), f"{seq}\n{body}".encode(), hashlib.sha256).hexdigest()


def computer_name():
    """Shown in the display's list of paired computers."""
    return platform.node() or "Windows"


def device_id():
    """Stable for this computer, so pairing again replaces its key on the display instead of taking another place."""
    return hashlib.sha256(f"{uuid.getnode()}/{platform.node()}".encode()).hexdigest()[:32]


def app_message(key_hex, seq, app, body):
    """A message for one app on the display: the app id is signed too, so it cannot be redirected."""
    return {"cmd": "msg", "app": app, "seq": seq, "body": body, "sig": sign(key_hex, seq, f"{app}\n{body}")}


def icon_parts(name, pixels):
    """The signed bodies for one icon: {"icon":..,"part":..,"parts":..,"data":..}."""
    count = (len(pixels) + ICON_PART_BYTES - 1) // ICON_PART_BYTES
    return [json.dumps({"icon": name, "part": i, "parts": count,
                        "data": base64.b64encode(pixels[i * ICON_PART_BYTES:(i + 1) * ICON_PART_BYTES]).decode()},
                       separators=(",", ":")) for i in range(count)]


def icon_pixels(path):
    """A tool icon as the display wants it: 48x48 straight (not premultiplied) RGBA, rows top to bottom."""
    import wx  # The panel's wx.App is already running; only the image classes are used here.

    image = wx.Image(str(path), wx.BITMAP_TYPE_PNG)
    if not image.IsOk():
        return None
    if not image.HasAlpha():
        image.InitAlpha()
    image = image.Scale(ICON_SIZE, ICON_SIZE, wx.IMAGE_QUALITY_HIGH)
    rgb, alpha = bytes(image.GetData()), bytes(image.GetAlpha())
    pixels = bytearray(ICON_SIZE * ICON_SIZE * 4)
    for i in range(ICON_SIZE * ICON_SIZE):
        pixels[4 * i:4 * i + 3] = rgb[3 * i:3 * i + 3]
        pixels[4 * i + 3] = alpha[i]
    return bytes(pixels)


def open_is_signed(key_hex, nonce, counter, name, sig):
    expected = hmac.new(bytes.fromhex(key_hex), f"open\n{nonce}\n{counter}\n{name}".encode(), hashlib.sha256).hexdigest()
    return hmac.compare_digest(expected, str(sig))


class DisplaySync:
    """Keeps one Bluetooth connection to the display while enabled or pairing.

    on_change() is called from the Bluetooth thread whenever status_text() may have changed;
    wrap it with wx.CallAfter. load_key/save_key read and write the pairing key (hex string).
    on_open(name) is called from the Bluetooth thread when the display asks to open a tool.
    """

    def __init__(self, on_change, load_key, save_key, on_open=lambda _name: None):
        self.on_change, self.load_key, self.save_key, self.on_open = on_change, load_key, save_key, on_open
        self.recent_seqs = []  # nonces the display may use for "open" requests
        self.used_opens = set()  # (nonce, counter) already acted on
        self.enabled = False
        self.key = None
        self.session_task = None
        self.status = "off"
        self.last_sync = None
        self.latest = None
        self.pair_request = None  # (code, callback)
        self.host = None  # the display's name on the local network, learned over Bluetooth
        self.ip = None  # and its address there
        self.lan_retry = 0.0
        self.pending_lan = None  # a network link opened during a Bluetooth session, used by the next session
        self.via = None  # "lan" or "ble" while connected
        self.loop = asyncio.new_event_loop()
        self.wake = None
        self.closing = False
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def run(self):
        asyncio.set_event_loop(self.loop)
        try:
            self.loop.run_until_complete(self.main())
        finally:
            self.loop.close()

    # Configuration and Bluetooth callbacks share one loop. In particular, a late
    # pairing reply cannot overwrite a subsequent request to turn off sync.
    def set_enabled(self, enabled, on_unpaired=None):
        self.loop.call_soon_threadsafe(self.configure, enabled, on_unpaired)

    def configure(self, enabled, on_unpaired):
        self.enabled = enabled
        if not enabled:
            if self.session_task:
                self.session_task.cancel()
            if self.pair_request:
                self.finish_pairing("配对已取消")
            self.key = None
            self.last_sync = None
            self.recent_seqs.clear()
            self.used_opens.clear()
            self.set_status("off")
        else:
            if self.key is None:
                try:
                    key = self.load_key()
                    self.key = key if valid_key(key) else None
                except (OSError, UnicodeError):
                    self.set_status("key-unavailable")
                    return
                if self.key is None:
                    self.set_status("unpaired")
                    if on_unpaired:
                        on_unpaired()
                    return
            if self.status != "connected":
                self.set_status("searching")
        self.notify()

    def update(self, data):
        """Hand over the latest snapshot; it is sent shortly after (coalescing bursts)."""
        self.latest = data
        self.notify()

    def pair(self, code, callback):
        """callback(None) on success, otherwise callback(message); called on the Bluetooth thread."""
        code = "".join(ch for ch in code if ch.isdigit())
        if len(code) != 6:
            callback("请输入屏幕上的 6 位数字配对码")
            return
        self.loop.call_soon_threadsafe(self.begin_pairing, code, callback)

    def begin_pairing(self, code, callback):
        if self.pair_request:
            callback("已有配对正在进行")
            return
        self.pair_request = (code, callback)
        self.notify()

    def status_text(self):
        status = self.status
        if status == "connected":
            if self.key is None:
                return "已连接，尚未配对"
            last_sync = self.last_sync
            via = "已通过 Wi-Fi 连接" if self.via == "lan" else "已通过蓝牙连接"
            return via + (f" · {last_sync:%H:%M} 已同步" if last_sync else "")
        return {"key-unavailable": "配对密钥暂不可读，请检查 Windows 凭据管理器后点「恢复同步」",
                "unpaired": "尚未配对屏幕", "denied": "蓝牙访问受限，请在 Windows 允许访问后点「恢复同步」",
                "off": "未开启", "bluetooth-off": "找不到可用的蓝牙，请确认蓝牙已打开",
                "searching": "正在寻找屏幕…", "rejected": "配对已失效，请重新配对屏幕"}[status]

    def close(self):
        self.loop.call_soon_threadsafe(self.shutdown)

    def shutdown(self):
        self.closing = True
        self.configure(False, None)

    # ---- Bluetooth thread

    def notify(self):
        if self.wake:
            self.loop.call_soon_threadsafe(self.wake.set)

    def set_status(self, status):
        if status != self.status:
            self.status = status
            self.on_change()

    async def main(self):
        self.wake = asyncio.Event()
        while not self.closing:
            if not (self.pair_request or (self.enabled and self.key and self.status not in ("denied", "rejected"))):
                await self.wake.wait()
                self.wake.clear()
                continue
            self.session_task = self.loop.create_task(self.run_session())
            try:
                await self.session_task
            except asyncio.CancelledError:
                pass
            finally:
                self.session_task = None

    async def run_session(self):
        try:
            await self.session()
        except Exception as error:
            reason = getattr(getattr(error, "reason", None), "name", "")
            denied = (reason.startswith("DENIED_") or isinstance(error, PermissionError)
                      or getattr(error, "winerror", None) in (5, -2147024891))
            if self.pair_request:
                self.finish_pairing("蓝牙访问受限，请在 Windows 中允许访问" if denied else
                                    "没有找到屏幕。请确认屏幕通电、在电脑旁边，并且蓝牙已打开")
            if denied:
                self.set_status("denied")
                return
            unavailable = reason in ("POWERED_OFF", "NO_BLUETOOTH", "NO_BLE_CENTRAL_ROLE")
            self.set_status("bluetooth-off" if unavailable else "searching")
            await asyncio.sleep(5)
        finally:
            if not self.enabled and not self.pair_request:
                self.set_status("off")
            elif self.enabled and not self.key and self.status not in ("denied", "key-unavailable"):
                self.set_status("unpaired")

    async def session(self):
        lan, self.pending_lan = self.pending_lan or await self.open_lan(), None
        if lan:
            try:
                await self.serve(lan, "lan")
            finally:
                lan.close()
            return

        from bleak import BleakClient, BleakScanner

        if self.status != "rejected":
            self.set_status("searching")
        device = await BleakScanner.find_device_by_filter(
            lambda _d, adv: SERVICE in [u.lower() for u in adv.service_uuids], timeout=10)
        if not device:
            if self.pair_request:
                self.finish_pairing("没有找到屏幕。请确认屏幕通电、在电脑旁边，并且正显示配对码")
            return
        gone = asyncio.Event()

        def disconnected(_client):
            gone.set()
            self.wake.set()

        async with BleakClient(device, disconnected_callback=disconnected) as client:
            link = Link(client, self.handle_open)
            await client.start_notify(TX, link.on_notify)
            await self.serve(link, "ble", gone)

    async def open_lan(self):
        """A link to the display over the network, or None (no host yet, too soon to retry, or unreachable)."""
        if not (self.host and self.enabled and self.key) or self.pair_request or time.time() < self.lan_retry:
            return None
        self.lan_retry = time.time() + LAN_RETRY
        for target in ([self.ip] if self.ip else []) + [f"{self.host}.local"]:
            try:
                reader, writer = await asyncio.wait_for(asyncio.open_connection(target, LAN_PORT), 3)
            except (OSError, asyncio.TimeoutError):
                continue
            return LanLink(reader, writer, self.handle_open, self.wake.set)
        return None

    async def serve(self, link, via, gone=None):
        """Sends snapshots over one link until it drops, sync is turned off or another link takes over."""
        lan = via == "lan"
        changed = via != self.via
        self.via = via
        if self.status != "rejected":
            self.set_status("connected")
        if changed:
            self.on_change()  # "via Bluetooth" / "via Wi-Fi" in the status text
        sent = 0.0
        while not (gone and gone.is_set()) and not link.closed and not self.closing and (self.enabled or self.pair_request):
            self.wake.clear()
            if self.pair_request:
                if lan:
                    return  # pairing goes over Bluetooth: the next session uses it
                await self.do_pair(link)
            if not self.pair_request and (not self.enabled or not self.key):
                return
            if not lan:
                self.pending_lan = await self.open_lan()
                if self.pending_lan:
                    return  # the network works: let go of Bluetooth
            wait = min(HEARTBEAT, LAN_RETRY)
            if self.enabled and self.latest and self.key:
                # Changed data goes out at most every MIN_INTERVAL; unchanged data as a heartbeat.
                due = sent + (MIN_INTERVAL if self.latest is not link.sent else HEARTBEAT)
                if time.time() >= due:
                    ok = await self.send(link)
                    if self.status == "rejected":
                        return
                    if lan and not ok:
                        return  # the network went quiet: back to Bluetooth
                    sent = time.time()
                else:
                    wait = min(wait, due - time.time())
            try:
                await asyncio.wait_for(self.wake.wait(), wait)
            except asyncio.TimeoutError:
                pass

    async def do_pair(self, link):
        code, _ = self.pair_request
        answer = await link.request({"cmd": "pair", "code": code, "name": computer_name(), "device": device_id()})
        if answer and answer.get("pair") == "ok" and valid_key(answer.get("key")):
            try:
                self.save_key(answer["key"])
            except OSError:
                self.finish_pairing("无法把配对密钥保存到 Windows 凭据管理器")
                return
            self.key = answer["key"]
            self.recent_seqs.clear()
            self.used_opens.clear()
            self.enabled = True
            self.status = "connected"
            link.sent = None
            self.finish_pairing(None)
        elif answer and answer.get("reason") == "full":
            self.finish_pairing("屏幕已经配对了 4 台电脑。请先在屏幕的设置页删掉一台，再重试")
        elif answer and answer.get("reason") == "not_pairing":
            self.finish_pairing("屏幕不在配对模式。请在屏幕的设置页点「配对」，出现配对码后重试")
        elif answer:
            self.finish_pairing("配对码不正确，请核对屏幕上的数字")
        else:
            self.finish_pairing("屏幕没有响应，请重试")

    def finish_pairing(self, failure):
        _, callback = self.pair_request
        self.pair_request = None
        callback(failure)
        self.on_change()

    async def send(self, link):
        snapshot = self.latest
        data = dict(snapshot, updated=datetime.now().strftime("%H:%M"))
        body = json.dumps(data, separators=(",", ":"))
        seq = int(time.time() * 1000)
        self.recent_seqs = [*self.recent_seqs, seq][-10:]
        self.used_opens = {used for used in self.used_opens if used[0] in self.recent_seqs}
        answer = await link.request({"cmd": "snap", "seq": seq, "body": body, "sig": sign(self.key, seq, body)})
        link.sent = snapshot
        if answer and answer.get("err") == "auth":
            self.set_status("rejected")
        elif answer and "ok" in answer:
            host, ip = answer.get("host"), answer.get("ip")
            ip = ip if isinstance(ip, str) and valid_ip(ip) else None
            if isinstance(host, str) and valid_host(host) and (host, ip) != (self.host, self.ip):
                self.host, self.ip = host, ip
                self.lan_retry = 0.0
            self.last_sync = datetime.now()
            self.status = "connected"
            self.on_change()
            if isinstance(answer.get("need"), list):
                await self.send_icons(link, answer["need"])
            return True
        return False

    def next_seq(self):
        """A millisecond timestamp that is always larger than the last one sent."""
        seq = max(int(time.time() * 1000), (self.recent_seqs[-1] + 1) if self.recent_seqs else 0)
        self.recent_seqs = [*self.recent_seqs, seq][-10:]
        self.used_opens = {used for used in self.used_opens if used[0] in self.recent_seqs}
        return seq

    async def send_icons(self, link, names):
        """Sends the tool icons the display asked for, one signed message per part."""
        for name in names:
            if name not in ICONS.values() or name in link.icons_sent:
                continue
            try:
                pixels = icon_pixels(DISPLAY_ICONS / f"{name}.png")
            except Exception:
                pixels = None
            if not pixels:
                link.icons_sent.add(name)  # Nothing to send; do not read the file again on this connection.
                continue
            for body in icon_parts(name, pixels):
                if not self.key:
                    return
                answer = await link.request(app_message(self.key, self.next_seq(), "qitai", body))
                if not answer or "ok" not in answer:
                    return  # Old firmware or a failure: the display asks again with its next answer.
            link.icons_sent.add(name)


    def handle_open(self, request):
        """The display asks to open or switch to one of the shortcut tools."""
        try:
            name, nonce, counter = request["open"], int(request["nonce"]), int(request["n"])
            key = self.key
        except (KeyError, TypeError, ValueError, OSError):
            return
        if (not key or nonce not in self.recent_seqs or (nonce, counter) in self.used_opens
                or not open_is_signed(key, nonce, counter, name, request.get("sig", ""))):
            return
        self.used_opens.add((nonce, counter))
        self.on_open(name)


def valid_host(host):
    """Host names are what the display sends: letters, digits and dashes."""
    return 0 < len(host) <= 32 and all(ch.isascii() and (ch.isalnum() or ch == "-") for ch in host)


def valid_ip(ip):
    """The address the display sends: four dotted numbers."""
    try:
        return isinstance(ipaddress.ip_address(ip), ipaddress.IPv4Address)
    except ValueError:
        return False


class LanLink:
    """The same line-based request/response as Link, over a TCP connection on the local network."""

    def __init__(self, reader, writer, on_open=lambda _request: None, on_closed=lambda: None):
        self.reader, self.writer = reader, writer
        self.on_open, self.on_closed = on_open, on_closed
        self.replies = asyncio.Queue()
        self.sent = None
        self.icons_sent = set()
        self.closed = False
        self.reading = asyncio.get_running_loop().create_task(self.read())

    async def read(self):
        try:
            while True:
                line = await self.reader.readline()
                if not line.endswith(b"\n"):
                    break  # closed by the display
                try:
                    message = json.loads(line)
                except ValueError:
                    continue
                if isinstance(message, dict) and "open" in message:
                    self.on_open(message)
                else:
                    self.replies.put_nowait(message)
        except (OSError, ValueError, asyncio.LimitOverrunError):
            pass
        finally:
            self.closed = True
            self.on_closed()

    async def request(self, message, timeout=LAN_TIMEOUT):
        if self.closed:
            return None
        while not self.replies.empty():
            self.replies.get_nowait()
        try:
            self.writer.write((json.dumps(message, separators=(",", ":")) + "\n").encode())
            await self.writer.drain()
            return await asyncio.wait_for(self.replies.get(), timeout)
        except (OSError, asyncio.TimeoutError):
            return None

    def close(self):
        self.closed = True
        self.reading.cancel()
        self.writer.close()


class Link:
    """Line-based request/response over the RX and TX characteristics."""

    def __init__(self, client, on_open=lambda _request: None):
        self.client = client
        self.on_open = on_open
        self.pending = b""
        self.replies = asyncio.Queue()
        self.sent = None
        self.icons_sent = set()
        self.closed = False  # Bluetooth reports a drop through the client's disconnected callback

    def on_notify(self, _sender, data):
        self.pending += bytes(data)
        *lines, self.pending = self.pending.split(b"\n")
        for line in lines:
            try:
                message = json.loads(line)
            except ValueError:
                continue
            # Taps on the display arrive unsolicited; everything else answers our last request.
            if isinstance(message, dict) and "open" in message:
                self.on_open(message)
            else:
                self.replies.put_nowait(message)

    async def request(self, message, timeout=10):
        while not self.replies.empty():
            self.replies.get_nowait()
        data = (json.dumps(message, separators=(",", ":")) + "\n").encode()
        chunk = max(20, self.client.mtu_size - 3)
        for i in range(0, len(data), chunk):
            await self.client.write_gatt_char(RX, data[i:i + chunk], response=True)
        try:
            return await asyncio.wait_for(self.replies.get(), timeout)
        except asyncio.TimeoutError:
            return None
