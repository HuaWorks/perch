"""Inno installs carry an authenticated Windows update channel next to the runtime."""
import ctypes
import json
from pathlib import Path
import re
import threading
from urllib.request import urlopen
import xml.etree.ElementTree as ET


RELEASES = "https://github.com/HuaWorks/perch/releases/latest"
FEED = RELEASES + "/download/windows-appcast.xml"


class Updater:
    def __init__(self, runtime, details, on_shutdown, can_shutdown, feed=FEED):
        # The WinSparkle API and callbacks use cdecl; callbacks can run on its worker thread.
        self.dll = ctypes.CDLL(str(Path(runtime).resolve() / "WinSparkle.dll"))
        string = ctypes.c_char_p
        wide = ctypes.c_wchar_p
        integer = ctypes.c_int
        can_quit = ctypes.CFUNCTYPE(integer)
        quit_app = ctypes.CFUNCTYPE(None)
        self.feed = feed
        self.version = details["version"]
        self.dialog_open = threading.Event()
        self.callbacks = (can_quit(can_shutdown), quit_app(on_shutdown), quit_app(self.dialog_open.clear))

        def bind(name, result, *args):
            fn = getattr(self.dll, "win_sparkle_" + name)
            fn.argtypes, fn.restype = args, result
            return fn

        bind("set_app_details", None, wide, wide, wide)("HuaWorks", "Perch", details["version"])
        bind("set_registry_path", None, string)(br"Software\HuaWorks\Agent Daily Tools\WinSparkle")
        bind("set_appcast_url", None, string)(feed.encode("ascii"))
        if not bind("set_eddsa_public_key", integer, string)(details["public_key"].encode("ascii")):
            raise ValueError("Windows 更新公钥无效")
        bind("set_can_shutdown_callback", None, can_quit)(self.callbacks[0])
        bind("set_shutdown_request_callback", None, quit_app)(self.callbacks[1])
        bind("set_update_dismissed_callback", None, quit_app)(self.callbacks[2])
        self._check = bind("check_update_with_ui", None)
        self._install = bind("check_update_with_ui_and_install", None)
        self.close = bind("cleanup", None)
        # The panel schedules installation. The DLL's separate scheduler would also prompt.
        bind("set_automatic_check_for_updates", None, integer)(0)
        bind("init", None)()

    def newer_version_available(self):
        # Probe only the version. WinSparkle rechecks the feed and verifies the installer itself.
        try:
            with urlopen(self.feed, timeout=15) as response:
                feed = ET.fromstring(response.read(65537))
            version = feed.findtext("channel/item/{http://www.andymatuschak.org/xml-namespaces/sparkle}version", "")
            if re.fullmatch(r"[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}", version):
                return tuple(map(int, version.split("."))) > tuple(map(int, self.version.split(".")))
        except (OSError, ET.ParseError, ValueError):
            pass
        return False

    def check(self, install=False):
        if self.dialog_open.is_set():
            return
        self.dialog_open.set()
        if install:
            self._install()
        else:
            self._check()


def installed_updater(on_shutdown, can_shutdown):
    runtime = Path(__file__).resolve().parent
    config = runtime / "installed-update.json"
    if not config.exists():
        return None
    details = json.loads(config.read_bytes())
    return Updater(runtime, details, on_shutdown, can_shutdown)
