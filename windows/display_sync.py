"""Mirror quotas, today's tokens and the shortcut tools to the ESP32 desk display over the local network.

Same protocol as macos/Sources/Features/Display/DisplaySync.swift. Messages are single-line JSON over a TCP
connection to the display's port 7788 (the display must be on the same Wi-Fi; no Bluetooth is used).
Pairing exchanges X25519 keys and proves the 6-digit code on both sides, so neither the code nor the key
ever goes over the network:
    {"cmd":"pair","pub":"<our public key>","name":"<computer>","device":"<id>"} -> {"pair":"pub","pub":"<display's>"}
    K = HMAC-SHA256(SHA256("qitai-pair\n<code>"), X25519 secret || our public key || display's public key)
    {"cmd":"pair2","proof":HMAC(K,"computer")} -> {"pair":"ok","proof":HMAC(K,"display")}; the key is HMAC(K,"key")
    failures: {"pair":"fail","reason":"code"|"not_pairing"|"full"|"bad"}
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
The display does not announce itself. We broadcast a signed question on UDP port 7788 and it answers
only computers it knows, and only accepts TCP connections from an address that just asked correctly:
    {"q":"find","t":<unix seconds>,"nonce":"<hex>","sig":HMAC(key,"find\n<t>\n<nonce>")}
        -> {"a":"here","t":<t>,"nonce":"<nonce>","sig":HMAC(key,"here\n<t>\n<nonce>")}
    {"q":"pair"} -> {"a":"pairing"} while it shows a pairing code
While sync is on and the display is not connected we ask again every 10 s. Sync is off until turned on.
The network runs on its own thread and asyncio loop so the wx UI never waits on it.
"""
import asyncio
import base64
import hashlib
import hmac
import ipaddress
import json
import os
import platform
import uuid
import re
import threading
import time
from datetime import datetime
from pathlib import Path

KEY_TARGET = "Agent Daily Tools/Display pairing key"
HEARTBEAT = 60  # seconds; the display shows Offline after 150 s without data
LAN_PORT = 7788
SEARCH_INTERVAL = 10  # seconds between questions to the network while the display is not connected
FIND_TIMEOUT = 1.5  # seconds to wait for the display to answer a broadcast question
LAN_TIMEOUT = 4  # seconds; the display answers well within this, silence means it is gone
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


# X25519 (RFC 7748), small enough to carry here instead of a crypto package.
_P = 2 ** 255 - 19
_A24 = 121665


def x25519(scalar, u_bytes=(9).to_bytes(32, "little")):
    """scalar * u on Curve25519; with the default u, our public key."""
    k = bytearray(scalar)
    k[0] &= 248
    k[31] &= 127
    k[31] |= 64
    k = int.from_bytes(k, "little")
    u = int.from_bytes(u_bytes, "little") & ((1 << 255) - 1)
    x2, z2, x3, z3, swap = 1, 0, u, 1, 0
    for t in reversed(range(255)):
        bit = (k >> t) & 1
        swap ^= bit
        if swap:
            x2, x3, z2, z3 = x3, x2, z3, z2
        swap = bit
        a, b = (x2 + z2) % _P, (x2 - z2) % _P
        aa, bb = a * a % _P, b * b % _P
        e = (aa - bb) % _P
        c, d = (x3 + z3) % _P, (x3 - z3) % _P
        da, cb = d * a % _P, c * b % _P
        x3 = (da + cb) ** 2 % _P
        z3 = u * (da - cb) ** 2 % _P
        x2 = aa * bb % _P
        z2 = e * (aa + _A24 * e) % _P
    if swap:
        x2, z2 = x3, z3
    return (x2 * pow(z2, _P - 2, _P) % _P).to_bytes(32, "little")


def pairing_secret(code, shared, our_pub, their_pub):
    """K: the same on both sides only when both used the same code."""
    code_key = hashlib.sha256(f"qitai-pair\n{code}".encode()).digest()
    return hmac.new(code_key, shared + our_pub + their_pub, hashlib.sha256).digest()


def label_mac(key, label):
    return hmac.new(key, label.encode(), hashlib.sha256).hexdigest()


def find_question(key_hex):
    """A broadcast question only the display that knows key_hex answers; with its expected answer's signature."""
    t, nonce = int(time.time()), os.urandom(16).hex()
    key = bytes.fromhex(key_hex)
    question = {"q": "find", "t": t, "nonce": nonce,
                "sig": hmac.new(key, f"find\n{t}\n{nonce}".encode(), hashlib.sha256).hexdigest()}
    return question, hmac.new(key, f"here\n{t}\n{nonce}".encode(), hashlib.sha256).hexdigest()


async def find_display(key_hex=None, known_ip=None, timeout=FIND_TIMEOUT):
    """The display's IP on the local network, or None. key_hex None asks for a display showing a pairing code."""
    if key_hex:
        question, expected = find_question(key_hex)
    else:
        question, expected = {"q": "pair"}, None
    loop = asyncio.get_running_loop()
    found = loop.create_future()

    class Answers(asyncio.DatagramProtocol):
        def datagram_received(self, data, addr):
            try:
                answer = json.loads(data)
            except ValueError:
                return
            if not isinstance(answer, dict) or found.done():
                return
            if expected is None:
                ok = answer.get("a") == "pairing"
            else:
                ok = (answer.get("a") == "here" and answer.get("nonce") == question["nonce"]
                      and hmac.compare_digest(str(answer.get("sig", "")), expected))
            if ok:
                found.set_result(addr[0])

    try:
        transport, _ = await loop.create_datagram_endpoint(Answers, local_addr=("0.0.0.0", 0), allow_broadcast=True)
    except OSError:
        return None
    data = json.dumps(question, separators=(",", ":")).encode()
    targets = ([known_ip] if known_ip else []) + ["255.255.255.255"]
    try:
        for _ in range(3):  # a broadcast can get lost on Wi-Fi: ask a few times
            for target in targets:
                try:
                    transport.sendto(data, (target, LAN_PORT))
                except OSError:
                    pass
            try:
                return await asyncio.wait_for(asyncio.shield(found), timeout / 3)
            except asyncio.TimeoutError:
                continue
        return None
    finally:
        transport.close()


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
    """Keeps one network connection to the display while enabled or pairing.

    on_change() is called from the network thread whenever status_text() may have changed;
    wrap it with wx.CallAfter. load_key/save_key read and write the pairing key (hex string).
    on_open(name) is called from the network thread when the display asks to open a tool.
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
        self.pair_request = None  # (code, ip or None, callback)
        self.ip = None  # the display's address on the local network, once found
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

    # Configuration and network callbacks share one loop. In particular, a late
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

    def pair(self, text, callback):
        """text is the 6-digit code, optionally followed by the IP the display shows.
        callback(None) on success, otherwise callback(message); called on the network thread."""
        code, ip = parse_pair_input(text)
        if not code:
            callback("请输入屏幕上的 6 位数字配对码")
            return
        self.loop.call_soon_threadsafe(self.begin_pairing, code, ip, callback)

    def begin_pairing(self, code, ip, callback):
        if self.pair_request:
            callback("已有配对正在进行")
            return
        self.pair_request = (code, ip, callback)
        self.notify()

    def status_text(self):
        status = self.status
        if status == "connected":
            if self.key is None:
                return "已连接，尚未配对"
            last_sync = self.last_sync
            return "已通过 Wi-Fi 连接" + (f" · {last_sync:%H:%M} 已同步" if last_sync else "")
        return {"key-unavailable": "配对密钥暂不可读，请检查 Windows 凭据管理器后点「恢复同步」",
                "unpaired": "尚未配对屏幕", "off": "未开启",
                "searching": "正在寻找屏幕…（屏幕和电脑要在同一个 Wi-Fi）",
                "rejected": "配对已失效，请重新配对屏幕"}[status]

    def close(self):
        self.loop.call_soon_threadsafe(self.shutdown)

    def shutdown(self):
        self.closing = True
        self.configure(False, None)

    # ---- Network thread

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
            if not (self.pair_request or (self.enabled and self.key and self.status != "rejected")):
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
        except Exception:
            if self.pair_request:
                self.finish_pairing("屏幕没有响应，请重试")
            await asyncio.sleep(5)
        finally:
            if not self.enabled and not self.pair_request:
                self.set_status("off")
            elif self.enabled and not self.key and self.status != "key-unavailable":
                self.set_status("unpaired")

    async def session(self):
        if self.pair_request:
            lan = await self.open_lan_for_pairing()
            if not lan:
                self.finish_pairing(NOT_FOUND)
                return
        else:
            lan = await self.open_lan()
            if not lan:
                if self.status != "rejected":
                    self.set_status("searching")
                try:  # ask again in a while, or sooner when something changes (pairing, sync turned off)
                    await asyncio.wait_for(self.wake.wait(), SEARCH_INTERVAL)
                except asyncio.TimeoutError:
                    pass
                self.wake.clear()
                return
        try:
            await self.serve(lan)
        finally:
            lan.close()

    async def open_lan(self):
        """A link to the paired display, or None (not paired, or not found on the network)."""
        if not (self.enabled and self.key):
            return None
        ip = await find_display(self.key, self.ip)
        if ip:
            self.ip = ip
        return await self.connect_lan(ip)

    async def open_lan_for_pairing(self):
        """A link to a display that shows a pairing code, or None."""
        _, ip, _ = self.pair_request
        return await self.connect_lan(await find_display(None, ip) or ip)

    async def connect_lan(self, ip):
        if not ip:
            return None
        try:
            reader, writer = await asyncio.wait_for(asyncio.open_connection(ip, LAN_PORT), 3)
        except (OSError, asyncio.TimeoutError):
            return None
        return LanLink(reader, writer, self.handle_open, self.wake.set)

    async def serve(self, link):
        """Sends snapshots until the connection drops, sync is turned off or pairing ends without sync."""
        if self.status != "rejected":
            self.set_status("connected")
        sent = 0.0
        while not link.closed and not self.closing and (self.enabled or self.pair_request):
            self.wake.clear()
            if self.pair_request:
                await self.do_pair(link)
            if not self.pair_request and (not self.enabled or not self.key):
                return
            wait = HEARTBEAT
            if self.enabled and self.latest and self.key:
                # Changed data goes out at most every MIN_INTERVAL; unchanged data as a heartbeat.
                due = sent + (MIN_INTERVAL if self.latest is not link.sent else HEARTBEAT)
                if time.time() >= due:
                    ok = await self.send(link)
                    if self.status == "rejected" or not ok:
                        return  # the display is gone (or refused us): look for it again
                    sent = time.time()
                else:
                    wait = min(wait, due - time.time())
            try:
                await asyncio.wait_for(self.wake.wait(), wait)
            except asyncio.TimeoutError:
                pass

    async def do_pair(self, link):
        code, _, _ = self.pair_request
        secret = os.urandom(32)
        our_pub = x25519(secret)
        answer = await link.request({"cmd": "pair", "pub": our_pub.hex(), "name": computer_name(),
                                     "device": device_id()})
        if answer and answer.get("pair") == "pub" and valid_key(answer.get("pub")):
            their_pub = bytes.fromhex(answer["pub"])
            shared = x25519(secret, their_pub)
            if shared == bytes(32):
                self.finish_pairing("屏幕的应答不对，请重试")
                return
            k = pairing_secret(code, shared, our_pub, their_pub)
            answer = await link.request({"cmd": "pair2", "proof": label_mac(k, "computer")})
            if answer and answer.get("pair") == "ok":
                if not hmac.compare_digest(str(answer.get("proof", "")), label_mac(k, "display")):
                    # The code was right for the display we talked to, but its answer is not: someone in between.
                    self.finish_pairing("屏幕的应答不对，可能有别的设备在干扰，请重试")
                    return
                self.paired(link, label_mac(k, "key"))
                return
        self.pair_failed(answer)

    def paired(self, link, key):
        try:
            self.save_key(key)
        except OSError:
            self.finish_pairing("无法把配对密钥保存到 Windows 凭据管理器")
            return
        self.key = key
        self.recent_seqs.clear()
        self.used_opens.clear()
        self.enabled = True
        self.status = "connected"
        link.sent = None
        self.finish_pairing(None)

    def pair_failed(self, answer):
        if answer and answer.get("reason") == "full":
            self.finish_pairing("屏幕已经配对了 4 台电脑。请先在屏幕的设置页删掉一台，再重试")
        elif answer and answer.get("reason") == "not_pairing":
            self.finish_pairing("屏幕不在配对模式。请在屏幕的设置页点「配对」，出现配对码后重试")
        elif answer:
            self.finish_pairing("配对码不正确，请核对屏幕上的数字")
        else:
            self.finish_pairing("屏幕没有响应，请重试")

    def finish_pairing(self, failure):
        _, _, callback = self.pair_request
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


NOT_FOUND = ("没有找到屏幕。请确认屏幕正显示配对码，并且和电脑在同一个 Wi-Fi。"
             "还是找不到时，在配对码后面空一格，加上屏幕上显示的 IP")


def parse_pair_input(text):
    """(code, ip): the 6-digit code, and the display's IP if one was typed after it (else None)."""
    words = re.split(r"[\s,，]+", text.strip())
    ips = [word for word in words if valid_ip(word)]
    digits = "".join(ch for word in words if word not in ips for ch in word if ch.isdigit())
    return (digits if len(digits) == 6 else None), (ips[0] if ips else None)


def valid_ip(ip):
    try:
        return isinstance(ipaddress.ip_address(ip), ipaddress.IPv4Address)
    except ValueError:
        return False


class LanLink:
    """Line-based request/response over a TCP connection to the display."""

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
