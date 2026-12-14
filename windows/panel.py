import json
import os
import threading
from datetime import date
from pathlib import Path

import wx
import wx.adv

import display_sync
import launcher
import provider_keys
import quota
import updater
from usage import SERVICES, compact, read_report

DEFAULT_QUOTA_SERVICES = (*SERVICES[:-1], "Antigravity")
QUOTA_SERVICES = (*DEFAULT_QUOTA_SERVICES, "智谱 GLM Coding Plan", "MiMo")

TITLE = "栖台 Perch"
# Stable WM_COMMAND ID shared by the running frame and a second launch.
RESTORE_PANEL_COMMAND = 16001
# Existing installations keep their usage history and panel settings here across renames.
DATA = Path(os.environ["LOCALAPPDATA"]) / "Agent Daily Tools"
DB = DATA / "usage.sqlite3"
PREFS = DATA / "panel.json"
TOOL_ICONS = Path(__file__).resolve().with_name("tool-icons")
if not TOOL_ICONS.is_dir():
    TOOL_ICONS = Path(__file__).resolve().parents[1] / "shared/tool-icons/light"

BRAND_ICON = Path(__file__).resolve().with_name("brand") / "perch.ico"
if not BRAND_ICON.is_file():
    BRAND_ICON = Path(__file__).resolve().parents[1] / "shared/brand/perch.ico"

TOOL_ICON_NAMES = {
    "Claude Code": "claude", "Codex": "codex", "DeepSeek Harness": "deepseek",
    "Cursor": "cursor", "Antigravity": "antigravity", "ZCode": "zcode", "VS Code": "vscode",
}


def button(parent, label, action):
    control = wx.Button(parent, label=label, style=wx.BU_EXACTFIT)
    control.Bind(wx.EVT_BUTTON, lambda _: action())
    return control


class ReorderFeedback:
    def __init__(self, owner):
        self.owner = owner
        self.preview = None
        self.marker = None

    def start(self, parent, name, bitmap=None):
        self.clear()
        preview = self.preview = wx.PopupWindow(self.owner, flags=wx.BORDER_SIMPLE)
        preview.SetBackgroundColour("#eff4f8")
        row = wx.BoxSizer(wx.HORIZONTAL)
        padding = preview.FromDIP(8)
        if bitmap and bitmap.IsOk():
            icon = wx.StaticBitmap(preview, bitmap=bitmap)
            row.Add(icon, 0, wx.ALIGN_CENTER_VERTICAL | wx.LEFT, padding)
        label = wx.StaticText(preview, label=name)
        label.SetForegroundColour("#1c2a35")
        label.SetFont(label.GetFont().Bold())
        row.Add(label, 0, wx.ALL | wx.ALIGN_CENTER_VERTICAL, padding)
        preview.SetSizerAndFit(row)
        self.marker = wx.Window(parent)
        self.marker.SetBackgroundColour(wx.SystemSettings.GetColour(wx.SYS_COLOUR_HIGHLIGHT))
        self.marker.Hide()

    def track(self, point, target, after, horizontal):
        if not self.preview:
            return
        offset = self.owner.FromDIP(14)
        self.preview.Position(point, wx.Size(offset, offset))
        if not self.preview.IsShown():
            self.preview.Show()
        if not target:
            self.marker.Hide()
            return
        parent = self.marker.GetParent()
        rect = target.GetScreenRect()
        origin = parent.ScreenToClient(rect.GetPosition())
        inset = self.owner.FromDIP(4)
        thickness = self.owner.FromDIP(3)
        if horizontal:
            x = origin.x + (rect.width - thickness if after else 0)
            self.marker.SetSize(x, origin.y + inset, thickness, max(1, rect.height - 2 * inset))
        else:
            y = origin.y + (rect.height - thickness if after else 0)
            self.marker.SetSize(origin.x + inset, y, max(1, rect.width - 2 * inset), thickness)
        self.marker.Show()
        self.marker.Raise()

    def clear(self):
        for control in (self.preview, self.marker):
            if control:
                control.Hide()
                control.Destroy()
        self.preview = self.marker = None


def insertion_index(order, source, target, after):
    index = order.index(target)
    return index - int(order.index(source) < index) + int(after)


class Statistics(wx.Frame):
    def __init__(self, parent):
        super().__init__(parent, title="用量统计", size=(760, 560))
        self.report = {}
        self.SetMinSize((560, 400))
        panel = wx.Panel(self)
        layout = wx.BoxSizer(wx.VERTICAL)
        filters = wx.BoxSizer(wx.HORIZONTAL)
        self.period = wx.Choice(panel, choices=["近 7 天", "近 30 天", "全部历史"])
        self.kind = wx.Choice(panel, choices=["全部服务", *SERVICES, "其他"])
        for control in (self.period, self.kind):
            control.SetSelection(0)
            filters.Add(control, 0, wx.RIGHT, 8)
            control.Bind(wx.EVT_CHOICE, lambda _: self.render())
        self.total = wx.StaticText(panel)
        filters.AddStretchSpacer()
        filters.Add(self.total, 0, wx.ALIGN_CENTER_VERTICAL)
        layout.Add(filters, 0, wx.EXPAND | wx.ALL, 12)
        self.days = wx.ListCtrl(panel, style=wx.LC_REPORT | wx.LC_SINGLE_SEL)
        for i, (label, width) in enumerate((("日期", 130), ("每日用量", 180), ("Token", 130), ("缓存读取", 130))):
            self.days.InsertColumn(i, label, width=width)
        self.days.Bind(wx.EVT_LIST_ITEM_SELECTED, lambda e: self.details(self.days.GetItemText(e.GetIndex())))
        layout.Add(self.days, 1, wx.EXPAND | wx.LEFT | wx.RIGHT, 12)
        line = wx.BoxSizer(wx.HORIZONTAL)
        self.heading = wx.StaticText(panel, label="模型用量")
        line.Add(self.heading, 0, wx.ALIGN_CENTER_VERTICAL)
        line.AddStretchSpacer()
        line.Add(button(panel, "整个时段", self.render))
        layout.Add(line, 0, wx.EXPAND | wx.ALL, 12)
        self.models = wx.ListCtrl(panel, style=wx.LC_REPORT)
        for i, (label, width) in enumerate((("模型", 275), ("Token", 140), ("缓存读取", 140))):
            self.models.InsertColumn(i, label, width=width)
        layout.Add(self.models, 1, wx.EXPAND | wx.LEFT | wx.RIGHT | wx.BOTTOM, 12)
        panel.SetSizer(layout)

    @staticmethod
    def insert(view, cells):
        i = view.InsertItem(view.GetItemCount(), cells[0])
        for col, text in enumerate(cells[1:], 1):
            view.SetItem(i, col, text)

    def render(self):
        period = ("week", "month", "all")[self.period.GetSelection()]
        interval = self.report.get("periods", {}).get(period, {})
        kind = self.kind.GetStringSelection() if self.kind.GetSelection() else "all"
        self.summary = interval.get("summary", {}).get(kind, {})
        self.daily = {day: groups[kind] for day, groups in self.report.get("days", {}).items()
                      if day >= interval.get("start", "") and kind in groups}
        maximum = max((v["total"] for v in self.daily.values()), default=1)
        self.days.DeleteAllItems()
        for day, bucket in sorted(self.daily.items(), reverse=True):
            total, cache = bucket["total"], bucket["cacheRead"]
            self.insert(self.days, (day, "▰" * max(1, round(14 * total / maximum)), f"{total:,}", f"{cache:,}"))
        self.total.SetLabel("合计 " + compact(self.summary.get("total", 0)) + " Token")
        self.details(None)
        self.Layout()

    def details(self, selected):
        self.heading.SetLabel((selected or "整个时段") + " · 模型用量")
        bucket = self.daily.get(selected, {}) if selected else self.summary
        self.models.DeleteAllItems()
        for row in bucket.get("models", []):
            self.insert(self.models, (row["model"], f"{row['total']:,}", f"{row['cacheRead']:,}"))


class Tray(wx.adv.TaskBarIcon):
    def __init__(self, frame):
        super().__init__()
        self.frame = frame
        self.SetIcon(wx.Icon(str(BRAND_ICON), wx.BITMAP_TYPE_ICO, 16, 16), TITLE)
        self.Bind(wx.adv.EVT_TASKBAR_LEFT_UP, lambda _: frame.restore())

    def CreatePopupMenu(self):
        menu = wx.Menu()
        for label, fn in (("显示面板", self.frame.restore), ("用量统计", self.frame.statistics), ("检查更新…", self.frame.check_update)):
            item = menu.Append(wx.ID_ANY, label)
            menu.Bind(wx.EVT_MENU, lambda _, action=fn: action(), item)
        display = wx.Menu()
        display.Append(wx.ID_ANY, self.frame.display.status_text()).Enable(False)
        display.AppendSeparator()
        sync = display.AppendCheckItem(wx.ID_ANY, "同步到屏幕")
        sync.Check(self.frame.display.enabled)
        menu.Bind(wx.EVT_MENU, lambda event: self.frame.toggle_display(event.IsChecked()), sync)
        if self.frame.display.status in ("key-unavailable", "unpaired"):
            resume = display.Append(wx.ID_ANY, "恢复同步…")
            menu.Bind(wx.EVT_MENU, lambda _: self.frame.toggle_display(True), resume)
        pair = display.Append(wx.ID_ANY, "配对屏幕…")
        menu.Bind(wx.EVT_MENU, lambda _: self.frame.pair_display(), pair)
        menu.AppendSubMenu(display, "屏幕同步")
        if self.frame.updater:
            automatic = menu.AppendCheckItem(wx.ID_ANY, "自动下载并安装")
            automatic.Check(self.frame.prefs.get("automaticUpdates", True))
            menu.Bind(wx.EVT_MENU, lambda event: self.frame.set_automatic(event.IsChecked()), automatic)
        menu.AppendSeparator()
        quit_item = menu.Append(wx.ID_ANY, "退出")
        menu.Bind(wx.EVT_MENU, lambda _: self.frame.quit(), quit_item)
        return menu


def visible_panel_position(frame, areas, primary):
    """Keep usable placements, including windows spanning adjacent displays."""
    uncovered = wx.Region(frame)
    target = primary
    largest = 0
    for area in areas:
        uncovered.Subtract(area)
        if uncovered.IsEmpty():
            return frame.GetPosition()
        overlap = wx.Rect(frame).Intersect(area)
        size = overlap.width * overlap.height
        if size > largest:
            largest, target = size, area

    x = max(target.x, min(frame.x, target.x + target.width - frame.width))
    y = max(target.y, min(frame.y, target.y + target.height - frame.height))
    return wx.Point(x, y)


class Board(wx.Frame):
    def __init__(self, offline=False):
        super().__init__(None, title=TITLE, style=wx.DEFAULT_FRAME_STYLE & ~wx.MAXIMIZE_BOX)
        self.prefs = quota.read_json(PREFS)
        self.order = list(dict.fromkeys(s for s in self.prefs.get("services", DEFAULT_QUOTA_SERVICES) if s in QUOTA_SERVICES))
        saved_tools = self.prefs.get("shortcuts")
        names = saved_tools if isinstance(saved_tools, list) else launcher.TOOLS
        self.shortcuts = list(dict.fromkeys(n for n in names if isinstance(n, str) and n in launcher.TOOLS))
        self.paths = self.prefs.get("paths", {})
        self.small = self.prefs.get("collapsed", False)
        self.expanded_style = self.GetWindowStyleFlag() | wx.STAY_ON_TOP
        self.drag_offset = None
        self.pressed_tool = None
        self.dragging_tool = False
        self.drag_feedback = ReorderFeedback(self)
        self.report, self.quotas, self.jobs = {}, {}, set()
        self.pending_key_refresh = set()
        self.stats = None
        self.closing = False
        self.apps = {}
        self.running_tools = {}
        self.tools = {}
        self.offline = offline
        # Desk display sync over the local network (same protocol as the macOS app). Off until turned on.
        self.display = display_sync.DisplaySync(
            on_change=lambda: None,  # the tray menu reads the status each time it opens
            load_key=lambda: provider_keys.load_target(display_sync.KEY_TARGET),
            save_key=lambda key: provider_keys.save_target(display_sync.KEY_TARGET, "display", key),
            on_open=lambda name: wx.CallAfter(self.open_from_display, name))
        if not offline and self.prefs.get("displaySync"):
            self.display.set_enabled(True)
        self.SetIcons(wx.IconBundle(str(BRAND_ICON), wx.BITMAP_TYPE_ICO))
        panel = self.panel = wx.Panel(self)
        panel.SetBackgroundColour("#edf3ef")
        layout = wx.BoxSizer(wx.VERTICAL)
        toolbar = wx.BoxSizer(wx.HORIZONTAL)
        self.drag_area = wx.Window(panel, style=wx.BORDER_NONE)
        self.drag_area.SetMinSize(self.FromDIP((16, 1)))
        self.drag_area.SetName("移动面板")
        self.drag_area.SetToolTip("拖动以移动面板")
        self.drag_area.SetCursor(wx.Cursor(wx.CURSOR_SIZING))
        self.drag_area.Bind(wx.EVT_LEFT_DOWN, self.begin_drag)
        self.drag_area.Bind(wx.EVT_MOTION, self.drag)
        self.drag_area.Bind(wx.EVT_LEFT_UP, self.end_drag)
        self.drag_area.Bind(wx.EVT_MOUSE_CAPTURE_LOST, self.end_drag)
        toolbar.Add(self.drag_area, 0, wx.EXPAND | wx.RIGHT, self.FromDIP(4))
        self.tool_grid = wx.GridSizer(cols=3, vgap=4, hgap=4)
        for name in launcher.TOOLS:
            control = button(panel, {"Claude Code":"Cl", "Codex":"Cx", "DeepSeek Harness":"DS", "Cursor":"Cu", "Antigravity":"Ag", "ZCode":"Zc", "VS Code":"VS"}[name],
                             lambda n=name: self.activate(n))
            control.SetMinSize(self.FromDIP((38, 33)))
            icon = TOOL_ICONS / (TOOL_ICON_NAMES[name] + ".png")
            if icon.is_file():
                image = wx.Image(str(icon), wx.BITMAP_TYPE_PNG)
                if image.IsOk():
                    size = self.FromDIP(24)
                    control.SetBitmap(wx.Bitmap(image.Scale(size, size, wx.IMAGE_QUALITY_HIGH)))
                    control.SetLabel("")
            control.SetName(name)
            control.Bind(wx.EVT_CONTEXT_MENU, lambda _, n=name: self.manage_shortcut(n))
            control.Bind(wx.EVT_LEFT_DOWN, lambda event, n=name: self.press_shortcut(event, n))
            control.Bind(wx.EVT_MOTION, self.drag_shortcut)
            control.Bind(wx.EVT_LEFT_UP, self.release_shortcut)
            control.Bind(wx.EVT_MOUSE_CAPTURE_LOST, lambda _: self.cancel_shortcut_drag())
            self.tools[name] = control
        self.add_tool = button(panel, "＋", self.show_hidden_tools)
        self.add_tool.SetToolTip("添加快捷工具")
        self.add_tool.SetName("添加快捷工具")
        toolbar.Add(self.tool_grid, 1, wx.EXPAND)
        self.expand = button(panel, "⌄", self.toggle)
        self.expand.SetToolTip("展开面板")
        self.expand.SetName("展开面板")
        toolbar.Add(self.expand, 0, wx.ALIGN_CENTER_VERTICAL | wx.LEFT, self.FromDIP(4))
        layout.Add(toolbar, 0, wx.EXPAND | wx.ALL, self.FromDIP(5))
        self.card_area = wx.ScrolledWindow(panel, style=wx.VSCROLL)
        self.card_area.SetBackgroundColour("#edf3ef")
        self.card_area.SetScrollRate(0, self.FromDIP(12))
        self.card_views = {}
        self.pressed_card = None
        self.dragging_card = False
        self.card_area.Bind(wx.EVT_MOTION, self.drag_card)
        self.card_area.Bind(wx.EVT_LEFT_UP, self.release_card)
        self.card_area.Bind(wx.EVT_MOUSE_CAPTURE_LOST, lambda _: self.cancel_card_drag())
        self.cards = wx.BoxSizer(wx.VERTICAL)
        self.card_area.SetSizer(self.cards)
        layout.Add(self.card_area, 1, wx.EXPAND | wx.LEFT | wx.RIGHT, 10)
        actions = wx.BoxSizer(wx.HORIZONTAL)
        self.status = wx.StaticText(panel, label="")
        actions.Add(self.status, 1, wx.ALIGN_CENTER_VERTICAL)
        for label, fn in (("统计", self.statistics), ("＋", self.add), ("刷新", self.refresh)):
            actions.Add(button(panel, label, fn), 0, wx.RIGHT, 4)
        actions.Add(button(panel, "折叠", self.toggle))
        self.action_row = layout.Add(actions, 0, wx.EXPAND | wx.ALL, 10)
        panel.SetSizer(layout)
        self.updater = None
        self.update_timer = wx.Timer(self)
        self.Bind(wx.EVT_TIMER, lambda _: self.check_automatic_update(), self.update_timer)
        self.update_error = ""
        self.tray = Tray(self)
        self.Bind(wx.EVT_CLOSE, self.on_close)
        self.Bind(wx.EVT_CHAR_HOOK, self.cancel_reorder_on_escape)
        self.Bind(wx.EVT_MENU, lambda _: self.restore(), id=RESTORE_PANEL_COMMAND)
        self.Bind(wx.EVT_DISPLAY_CHANGED, self.on_display_change)
        self.Bind(wx.EVT_ICONIZE, self.on_iconize)
        self.refresh_timer = wx.Timer(self)
        self.Bind(wx.EVT_TIMER, lambda _: self.refresh(), self.refresh_timer)
        self.refresh_timer.Start(300_000)
        self.tools_timer = wx.Timer(self)
        self.Bind(wx.EVT_TIMER, lambda _: self.tool_state(), self.tools_timer)
        self.tools_timer.Start(3500)
        # While syncing to the display, keep today's tokens fresh (the panel itself refreshes every 5 minutes).
        self.display_timer = wx.Timer(self)
        self.Bind(wx.EVT_TIMER, lambda _: self.display.enabled and self.refresh_usage(), self.display_timer)
        self.display_timer.Start(60_000)
        self.set_layout_mode()
        area = wx.Display(0).GetClientArea()
        x, y = self.prefs.get("position", [area.GetRight() - self.GetSize().width - 16, area.y + 20])
        self.SetPosition((int(x), int(y)))
        self.ensure_visible_position()
        if not offline:
            try:
                self.report = read_report("history", DB)
                self.render()
            except (OSError, ValueError):
                self.status.SetLabel("暂时无法读取用量历史")
            self.job("applications", launcher.start_apps, self.discovered)
            self.refresh()

    def discovered(self, result):
        self.apps = result
        self.tool_state()

    def ensure_visible_position(self):
        if self.closing or self.IsIconized():
            return
        areas = []
        primary = None
        for index in range(wx.Display.GetCount()):
            display = wx.Display(index)
            area = display.GetClientArea()
            if area.width > 0 and area.height > 0:
                areas.append(area)
                if display.IsPrimary():
                    primary = area
        if not areas:
            return
        frame = self.GetRect()
        position = visible_panel_position(frame, areas, primary if primary is not None else areas[0])
        if position != frame.GetPosition():
            self.SetPosition(position)

    def on_display_change(self, event):
        event.Skip()
        # Wait until wx has refreshed its monitor list and Windows has applied the new geometry.
        wx.CallAfter(self.refit_on_screen)

    def refit_on_screen(self):
        if not self.closing and not self.IsIconized() and wx.Display.GetCount():
            self.render()
            self.ensure_visible_position()

    def on_iconize(self, event):
        event.Skip()
        if not event.IsIconized():
            wx.CallAfter(self.refit_on_screen)

    def restore(self):
        if self.IsIconized():
            self.Iconize(False)
        self.ensure_visible_position()
        self.Show()
        self.Raise()

    def save(self):
        DATA.mkdir(parents=True, exist_ok=True)
        self.prefs.update(services=self.order, shortcuts=self.shortcuts, paths=self.paths, collapsed=self.small, position=list(self.GetPosition()))
        tmp = PREFS.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.prefs, ensure_ascii=False), encoding="utf-8")
        tmp.replace(PREFS)

    def begin_drag(self, event):
        self.drag_offset = wx.GetMousePosition() - self.GetPosition()
        self.drag_area.CaptureMouse()

    def drag(self, event):
        if self.drag_offset is not None and event.Dragging():
            self.Move(wx.GetMousePosition() - self.drag_offset)

    def end_drag(self, event):
        self.drag_offset = None
        if self.drag_area.HasCapture():
            self.drag_area.ReleaseMouse()

    def cancel_reorder_on_escape(self, event):
        if event.GetKeyCode() == wx.WXK_ESCAPE and (self.pressed_tool or self.pressed_card):
            self.cancel_reorder()
        else:
            event.Skip()

    def cancel_reorder(self):
        if self.pressed_tool is not None:
            self.cancel_shortcut_drag()
        if self.pressed_card is not None:
            self.cancel_card_drag()

    def toggle(self):
        self.cancel_reorder()
        self.small = not self.small
        self.set_layout_mode()
        self.save()

    def set_layout_mode(self):
        self.SetWindowStyleFlag(wx.BORDER_SIMPLE | wx.STAY_ON_TOP if self.small else self.expanded_style)
        self.layout_shortcuts()
        self.paint_tool_states()
        self.expand.Show(self.small)
        self.drag_area.Show(self.small)
        self.card_area.Show(not self.small)
        self.action_row.GetSizer().ShowItems(not self.small)
        self.action_row.Show(not self.small)
        self.render()

    def layout_shortcuts(self):
        self.tool_grid.Clear(delete_windows=False)
        can_add = not self.small and len(self.shortcuts) < len(self.tools)
        slots = len(self.shortcuts) + int(can_add)
        self.tool_grid.SetCols(max(1, slots) if self.small else min(3, slots))
        for name, control in self.tools.items():
            control.Show(name in self.shortcuts)
        for name in self.shortcuts:
            self.tool_grid.Add(self.tools[name], 0, wx.EXPAND)
        self.add_tool.Show(can_add)
        if can_add:
            self.add_tool.SetLabel("＋" if self.shortcuts else "＋ 添加工具")
            self.tool_grid.Add(self.add_tool, 0, wx.EXPAND)

    def set_shortcuts(self, order):
        self.shortcuts = order
        self.layout_shortcuts()
        self.push_display()
        self.render()
        self.ensure_visible_position()
        self.save()

    def move_shortcut(self, source, target, after=None):
        if source != target and source in self.shortcuts and target in self.shortcuts:
            order = self.shortcuts.copy()
            index = order.index(target) if after is None else insertion_index(order, source, target, after)
            if index == order.index(source):
                return
            order.remove(source)
            order.insert(index, source)
            self.set_shortcuts(order)

    def show_hidden_tools(self):
        self.menu([(n, lambda name=n: self.set_shortcuts([*self.shortcuts, name]))
                   for n in self.tools if n not in self.shortcuts], self.add_tool)

    def manage_shortcut(self, name):
        if self.small:
            return
        i = self.shortcuts.index(name)
        choices = []
        if i:
            choices.append(("前移一位", lambda: self.move_shortcut(name, self.shortcuts[i - 1])))
        if i + 1 < len(self.shortcuts):
            choices.append(("后移一位", lambda: self.move_shortcut(name, self.shortcuts[i + 1])))
        choices.append(("选择程序…", lambda: self.choose(name)))
        choices.append(("从快捷栏移除", lambda: self.set_shortcuts([n for n in self.shortcuts if n != name])))
        self.menu(choices, self.tools[name])

    def press_shortcut(self, event, name):
        if self.small:
            event.Skip()  # Let the native button handle the launch click.
            return
        control = event.GetEventObject()
        self.pressed_tool = name
        self.press_point = wx.GetMousePosition()
        control.SetFocus()
        control.CaptureMouse()

    def shortcut_at_pointer(self):
        point = wx.GetMousePosition()
        return next((n for n in self.shortcuts if self.tools[n].GetScreenRect().Contains(point)), None)

    def drag_shortcut(self, event):
        if self.pressed_tool is None or not event.Dragging():
            event.Skip()
            return
        delta = wx.GetMousePosition() - self.press_point
        if not self.dragging_tool and max(abs(delta.x), abs(delta.y)) < self.FromDIP(4):
            return
        if not self.dragging_tool:
            self.dragging_tool = True
            name = self.pressed_tool
            self.drag_feedback.start(self.panel, name, self.tools[name].GetBitmap())
        self.update_reorder_feedback()

    def drop_position(self, horizontal):
        point = wx.GetMousePosition()
        if horizontal:
            name = self.shortcut_at_pointer()
            target = self.tools.get(name)
        else:
            name = self.card_at_pointer()
            target = self.card_views.get(name)
        if not target:
            return None, False
        rect = target.GetScreenRect()
        after = point.x >= rect.x + rect.width / 2 if horizontal else point.y >= rect.y + rect.height / 2
        return name, after

    def update_reorder_feedback(self):
        horizontal = self.dragging_tool
        source = self.pressed_tool if horizontal else self.pressed_card
        name, after = self.drop_position(horizontal)
        controls = self.tools if horizontal else self.card_views
        target = controls.get(name) if name != source else None
        self.drag_feedback.track(wx.GetMousePosition(), target, after, horizontal)

    def cancel_shortcut_drag(self):
        source = self.pressed_tool
        self.pressed_tool = None
        self.drag_feedback.clear()
        self.dragging_tool = False
        if source and self.tools[source].HasCapture():
            self.tools[source].ReleaseMouse()
        self.paint_tool_states()

    def release_shortcut(self, event):
        source = self.pressed_tool
        if source is None:
            event.Skip()
            return
        dragging = self.dragging_tool
        target, after = self.drop_position(horizontal=True)
        self.cancel_shortcut_drag()
        if dragging:
            self.move_shortcut(source, target, after)
        elif target == source:
            self.activate(source)

    def render(self):
        self.panel.Freeze()
        try:
            self.card_views.clear()
            self.cards.Clear(delete_windows=True)
            if self.small:
                size = self.panel.GetSizer().GetMinSize()
                self.SetClientSize(size)
                self.Layout()
                self.panel.Layout()
                return
            today = self.report.get("today")
            for name in self.order:
                bucket = self.report.get("days", {}).get(today, {}).get(name, {})
                rows = bucket.get("models", [])
                card = wx.Panel(self.card_area)
                card.SetBackgroundColour("#fbfdfb")
                self.card_views[name] = card
                content = wx.BoxSizer(wx.VERTICAL)
                line = wx.BoxSizer(wx.HORIZONTAL)
                title = wx.StaticText(card, label=name)
                title.SetFont(title.GetFont().Bold())
                title.SetForegroundColour("#183d34")
                line.Add(title, 1, wx.ALIGN_CENTER_VERTICAL)
                summary = "今日 " + compact(bucket.get("total", 0)) + " Token"
                if name in self.jobs:
                    summary = "更新中…  " + summary
                tokens = wx.StaticText(card, label=summary)
                tokens.SetForegroundColour("#386a5b")
                line.Add(tokens, 0, wx.ALIGN_CENTER_VERTICAL)
                content.Add(line, 0, wx.EXPAND | wx.TOP, 4)
                text = self.quotas.get(name, "正在查询…")
                if rows:
                    text += "\n" + "  ·  ".join(f"{r['model']}  {compact(r['total'])}" for r in rows)
                detail = wx.StaticText(card, label=text)
                detail.SetForegroundColour("#374b44")
                detail.Wrap(self.FromDIP(360))
                content.Add(detail, 0, wx.EXPAND | wx.TOP | wx.BOTTOM, 4)
                inset = wx.BoxSizer(wx.VERTICAL)
                inset.Add(content, 0, wx.EXPAND | wx.LEFT | wx.RIGHT, self.FromDIP(9))
                card.SetSizer(inset)
                self.cards.Add(card, 0, wx.EXPAND | wx.BOTTOM, self.FromDIP(5))
                for control in (card, title, tokens, detail):
                    control.SetToolTip("单击刷新额度与今日 Token，拖动排序，右键管理")
                    control.Bind(wx.EVT_LEFT_DOWN, lambda _, n=name: self.press_card(n))
                    control.Bind(wx.EVT_CONTEXT_MENU, lambda _, n=name: self.manage(n))
            self.card_area.FitInside()
            display = wx.Display.GetFromWindow(self)
            area = wx.Display(display if display != wx.NOT_FOUND else 0).GetClientArea()
            height = min(self.cards.GetMinSize().height, max(90, area.height - self.FromDIP(180)))
            self.card_area.SetMinSize((-1, height))
            self.panel.Layout()
            self.SetClientSize((self.FromDIP(398), self.panel.GetSizer().GetMinSize().height))
            self.Layout()
        finally:
            self.panel.Thaw()
        if self.dragging_tool or self.dragging_card:
            self.update_reorder_feedback()

    def menu(self, choices, anchor=None):
        menu = wx.Menu()
        try:
            for label, fn in choices:
                item = menu.Append(wx.ID_ANY, label)
                menu.Bind(wx.EVT_MENU, lambda _, action=fn: wx.CallAfter(action), item)
            (anchor or self).PopupMenu(menu)
        finally:
            menu.Destroy()

    def press_card(self, name):
        self.pressed_card = name
        self.card_press_point = wx.GetMousePosition()
        self.card_area.CaptureMouse()

    def card_at_pointer(self):
        point = wx.GetMousePosition()
        if self.card_area.GetScreenRect().Contains(point):
            return next((n for n, card in self.card_views.items() if card.GetScreenRect().Contains(point)), None)
        return None

    def drag_card(self, event):
        if self.pressed_card is None or not event.Dragging():
            event.Skip()
            return
        delta = wx.GetMousePosition() - self.card_press_point
        if not self.dragging_card and max(abs(delta.x), abs(delta.y)) < self.FromDIP(4):
            return
        if not self.dragging_card:
            self.dragging_card = True
            self.drag_feedback.start(self.card_area, self.pressed_card)
        y = self.card_area.ScreenToClient(wx.GetMousePosition()).y
        edge = self.FromDIP(16)
        if y < edge:
            self.card_area.ScrollLines(-1)
        elif y >= self.card_area.GetClientSize().height - edge:
            self.card_area.ScrollLines(1)
        self.update_reorder_feedback()

    def cancel_card_drag(self):
        self.pressed_card = None
        self.dragging_card = False
        self.drag_feedback.clear()
        if self.card_area.HasCapture():
            self.card_area.ReleaseMouse()

    def release_card(self, event):
        source = self.pressed_card
        if source is None:
            event.Skip()
            return
        dragging = self.dragging_card
        target, after = self.drop_position(horizontal=False)
        self.cancel_card_drag()
        if dragging and target and source != target:
            index = insertion_index(self.order, source, target, after)
            if index != self.order.index(source):
                self.change_card(source, index)
        elif not dragging and target == source:
            self.refresh_card(source)

    def change_card(self, name, index):
        if name not in self.order:
            return
        self.order.remove(name)
        if index is not None:
            self.order.insert(index, name)
        self.save()
        self.render()

    def manage(self, name):
        i = self.order.index(name)
        choices = [("立即刷新", lambda: self.refresh_card(name))]
        if name in provider_keys.PROVIDERS:
            choices.append(("设置 API Key…", lambda: self.configure_key(name)))
        if i:
            choices.append(("前移一位", lambda: self.change_card(name, i - 1)))
        if i + 1 < len(self.order):
            choices.append(("后移一位", lambda: self.change_card(name, i + 1)))
        self.menu(choices + [("隐藏卡片", lambda: self.change_card(name, None))])

    def configure_key(self, name):
        with wx.PasswordEntryDialog(self, "输入官方密钥，保存到本机 Windows 凭据管理器。", name + " API Key") as dialog:
            if dialog.ShowModal() != wx.ID_OK:
                return
            try:
                provider_keys.save(name, dialog.GetValue().strip())
            except (ValueError, OSError) as error:
                message = str(error) if isinstance(error, ValueError) else "无法保存到 Windows 凭据管理器"
                wx.MessageBox(message, TITLE, wx.OK | wx.ICON_ERROR, self)
                return
        if name in self.jobs:
            self.pending_key_refresh.add(name)
        else:
            self.query(name)
            self.render()

    def add(self):
        def append(name):
            self.order.append(name)
            self.save()
            self.render()
            self.query(name)
        self.menu([(n, lambda name=n: append(name)) for n in QUOTA_SERVICES if n not in self.order]
                  or [("所有卡片均已显示", lambda: None)])

    def choose(self, name):
        with wx.FileDialog(self, "选择 " + name, wildcard="Windows 程序 (*.exe)|*.exe",
                           style=wx.FD_OPEN | wx.FD_FILE_MUST_EXIST) as dialog:
            if dialog.ShowModal() == wx.ID_OK:
                self.paths[name] = dialog.GetPath()
                self.save()
                self.tool_state()
                return True
        return False

    def activate(self, name):
        try:
            if not launcher.activate(name, self.paths, self.apps) and self.choose(name):
                launcher.activate(name, self.paths, self.apps)
        except OSError:
            wx.MessageBox("无法打开程序，请右键按钮重新选择可执行文件。", TITLE, parent=self)

    def tool_state(self):
        running = launcher.windows(self.paths)
        changed = running.keys() != self.running_tools.keys()
        self.running_tools = running
        self.paint_tool_states()
        if changed:
            self.push_display()

    def open_from_display(self, name):
        if name in self.shortcuts:
            self.activate(name)

    def paint_tool_states(self):
        for name, control in self.tools.items():
            active = self.running_tools.get(name)
            color = "#99dcc2" if active else "#dce4df"
            control.SetBackgroundColour(color)
            hint = " · 点击切换" if self.small else " · 拖动排序，右键管理"
            control.SetToolTip(name + (" · 已启动" if active else " · 未找到已打开的窗口") + hint)
            control.Refresh()

    def job(self, key, work, done):
        if key in self.jobs or self.closing:
            return
        self.jobs.add(key)
        def finish(result, failed):
            if self.closing:
                return
            self.jobs.discard(key)
            if failed:
                self.status.SetLabel("读取失败，请刷新重试")
            else:
                done(result)
        def run():
            try:
                result = work()
            except Exception:
                wx.CallAfter(finish, None, True)
            else:
                wx.CallAfter(finish, result, False)
        threading.Thread(target=run, daemon=True).start()

    def query(self, name):
        def done(value):
            self.quotas[name] = value
            if name in self.pending_key_refresh:
                self.pending_key_refresh.remove(name)
                if name in self.order:
                    self.query(name)
            self.render()
            self.push_display()
        if not self.offline:
            self.job(name, lambda: quota.query(name), done)

    def refresh_usage(self):
        def done(value):
            self.report = value
            errors = value["issues"]
            self.status.SetLabel("部分日志未同步" if errors else "")
            self.status.SetToolTip("、".join(errors))
            self.render()
            self.push_display()
            if self.stats:
                self.stats.report = self.report
                self.stats.render()
        self.status.SetLabel("同步用量中…")
        self.job("usage", lambda: read_report("sync", DB), done)

    def refresh_card(self, name):
        self.refresh_usage()
        self.query(name)
        self.render()

    def refresh(self):
        self.refresh_usage()
        for name in self.order:
            self.query(name)

    def push_display(self):
        if self.display.enabled:
            self.display.update(display_sync.snapshot(self.report, self.quotas, self.order,
                                                      self.shortcuts, self.running_tools))

    def toggle_display(self, enabled):
        self.display.set_enabled(enabled, on_unpaired=lambda: wx.CallAfter(self.pair_display))
        self.prefs["displaySync"] = enabled
        self.save()
        if enabled:
            self.refresh_usage()
            self.push_display()

    def pair_display(self):
        if self.closing:
            return
        dialog = wx.TextEntryDialog(self, "屏幕没配对过时会直接显示 6 位配对码；配对新电脑时，在屏幕的设置页点「配对」显示配对码。\n"
                                          "找不到屏幕时，可以在配对码后面空一格，加上屏幕上显示的 IP。",
                                    "配对屏幕")
        try:
            if dialog.ShowModal() != wx.ID_OK:
                return
            code = dialog.GetValue()
        finally:
            dialog.Destroy()

        def finished(failure):
            if self.closing:
                return
            if failure is None:
                self.prefs["displaySync"] = True
                self.save()
                self.push_display()
            wx.MessageBox(failure or "配对成功，已开始同步到屏幕", TITLE,
                          wx.OK | (wx.ICON_WARNING if failure else wx.ICON_INFORMATION), self)
        self.display.pair(code, lambda failure: wx.CallAfter(finished, failure))

    def statistics(self):
        if not self.stats:
            self.stats = Statistics(self)
            def closed(event):
                self.stats = None
                event.Skip()
            self.stats.Bind(wx.EVT_CLOSE, closed)
        self.stats.report = self.report
        self.stats.render()
        self.stats.Show()
        self.stats.Raise()

    def start_updater(self):
        try:
            self.updater = updater.installed_updater(
                lambda: wx.CallAfter(self.quit), lambda: not self.closing and "usage" not in self.jobs)
            if self.updater and self.prefs.get("automaticUpdates", True):
                self.check_automatic_update()
        except (OSError, ValueError, KeyError, AttributeError, TypeError):
            self.update_error = "更新组件无法启动，请重新安装 Windows 安装版。"

    def check_update(self):
        if self.updater:
            self.updater.check()
        elif self.update_error:
            wx.MessageBox(self.update_error, TITLE, wx.OK | wx.ICON_ERROR, self)
        else:
            answer = wx.MessageBox("便携版可手动下载新版。要打开发布页获取支持自动更新的安装版吗？",
                                   TITLE, wx.YES_NO | wx.ICON_QUESTION, self)
            if answer == wx.YES:
                wx.LaunchDefaultBrowser(updater.RELEASES)

    def set_automatic(self, enabled):
        self.prefs["automaticUpdates"] = enabled
        self.save()
        if enabled:
            self.check_automatic_update()
        else:
            self.update_timer.Stop()

    def check_automatic_update(self):
        if self.closing or not self.updater or not self.prefs.get("automaticUpdates", True):
            return
        self.update_timer.StartOnce(24 * 60 * 60 * 1000)

        def install_if_ready(available):
            if available and self.prefs.get("automaticUpdates", True):
                if "usage" in self.jobs or any(isinstance(w, wx.Dialog) and w.IsModal() for w in wx.GetTopLevelWindows()):
                    self.update_timer.StartOnce(60_000)
                else:
                    self.updater.check(install=True)

        self.job("update-feed", self.updater.newer_version_available, install_if_ready)

    def on_close(self, event):
        if event.CanVeto() and not self.closing and self.tray.IsIconInstalled():
            self.save()
            event.Veto()
            self.Hide()
        else:
            self.quit()

    def quit(self):
        if self.closing:
            return
        self.closing = True
        self.cancel_reorder()
        self.save()
        self.tools_timer.Stop()
        self.display_timer.Stop()
        self.display.close()
        self.refresh_timer.Stop()
        self.update_timer.Stop()
        if self.updater:
            self.updater.close()
            self.updater = None
        self.tray.RemoveIcon()
        self.tray.Destroy()
        self.Destroy()


def main(smoke=False):
    app = wx.App(False)
    checker = wx.SingleInstanceChecker("AgentDailyTools-" + wx.GetUserId())
    if checker.IsAnotherRunning() and not smoke:
        launcher.restore_panel(TITLE, RESTORE_PANEL_COMMAND)
        return
    frame = Board(offline=smoke)
    frame.Show()
    if not smoke:
        frame.start_updater()
    if smoke:
        menu = frame.tray.CreatePopupMenu()
        try:
            assert any(item.GetItemLabelText() == "检查更新…" for item in menu.GetMenuItems())
            assert any(item.GetItemLabelText() == "屏幕同步" and item.GetSubMenu() for item in menu.GetMenuItems())
        finally:
            menu.Destroy()
        frame.tool_state()
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            file = home / ".claude/projects/demo/session.jsonl"
            file.parent.mkdir(parents=True)
            stamp = date.today().isoformat() + "T00:00:00"
            file.write_text(json.dumps({"type":"assistant", "timestamp":stamp, "message":{"id":"fixture",
                            "model":"deepseek-flash", "usage":{"input_tokens":120,"cache_read_input_tokens":60}}}))
            frame.report = read_report("sync", home / "history.db", home=home, isolate=True)
        for small in (True, False, True):
            if frame.small != small:
                frame.toggle()
            frame.render()
            slots = [frame.tools[n] for n in frame.shortcuts]
            if frame.add_tool.IsShown():
                slots.append(frame.add_tool)
            assert len({control.GetPosition().y for control in slots}) == (min(1, len(slots)) if small else (len(slots) + 2) // 3)
            assert frame.expand.IsShown() == small and frame.drag_area.IsShown() == small
            assert frame.card_area.IsShown() != small and frame.status.IsShown() != small
            assert all(btn.IsShown() == (name in frame.shortcuts) for name, btn in frame.tools.items())
            if small:
                assert not frame.cards.GetItemCount()
                assert frame.GetClientSize().height < frame.FromDIP(70)
        frame.statistics()
        frame.stats.kind.SetStringSelection("DeepSeek")
        frame.stats.render()
        assert frame.stats.models.GetItemText(0) == "deepseek-flash"
        frame.stats.Close()
        wx.CallAfter(frame.quit)
    app.MainLoop()
