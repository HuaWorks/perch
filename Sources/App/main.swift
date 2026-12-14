import Cocoa
import SwiftUI
import Combine
#if canImport(Sparkle)
import Sparkle
#endif

enum DailyToolsApp {
    static let name = "栖台 Perch"
}

private final class LauncherPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    let board = Board()
    private var statisticsWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var floatingSubscription: AnyCancellable?
    var panel: NSPanel!
    var host: NSHostingView<DailyToolsPanel>!
    var item: NSStatusItem!
    var resizeSubscription: AnyCancellable?
    var timer: Timer?
    var showing: NSMenuItem!
    var pin: NSMenuItem!
    lazy var display = DisplaySync(board: board)
    private var displayStatusItems: [NSMenuItem] = []
    private var displaySubscription: AnyCancellable?
#if canImport(Sparkle)
    private lazy var updater = SPUStandardUpdaterController(
        startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil
    )

    @objc private func checkForUpdates() { updater.checkForUpdates(nil) }

    @objc private func toggleAutomaticChecks() {
        updater.updater.automaticallyChecksForUpdates.toggle()
    }

    @objc private func toggleAutomaticInstallation() { updater.updater.automaticallyDownloadsUpdates.toggle() }

    private func addUpdateCommands(to menu: NSMenu) {
        for (title, action) in [("检查更新…", #selector(checkForUpdates)),
                                ("自动检查更新", #selector(toggleAutomaticChecks)),
                                ("自动下载并安装", #selector(toggleAutomaticInstallation))] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
    }
#endif
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            if await LegacyInstallation.relaunchIfNeeded() {
                NSApp.terminate(nil)
            } else {
                startPanel()
            }
        }
    }

    private func startPanel() {
        installMainMenu()
        panel = LauncherPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        panel.title = DailyToolsApp.name
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.becomesKeyOnlyIfNeeded = false
        panel.level = board.floating ? .floating : .normal
        host = NSHostingView(rootView: DailyToolsPanel(
            board: board,
            display: display,
            pairDisplay: { [weak self] in self?.pairDisplay() },
            showStatistics: { [weak self] in self?.showStatistics() },
            closePanel: { [weak self] in self?.hidePanel() }
        ))
        panel.contentView = host
        resize()
        panel.setFrameAutosaveName("QuotaBoard")
        let restored = panel.setFrameUsingName("QuotaBoard")
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let mark = Bundle.main.image(forResource: "perch-menu")
        mark?.size = NSSize(width: 19, height: 19)
        mark?.isTemplate = true
        item.button?.image = mark
        item.button?.setAccessibilityLabel(DailyToolsApp.name)
        item.button?.toolTip = DailyToolsApp.name
        let menu = NSMenu()
        showing = menu.addItem(withTitle: "隐藏面板", action: #selector(toggle), keyEquivalent: "")
        pin = menu.addItem(withTitle: "浮在其他窗口上方", action: #selector(togglePin), keyEquivalent: "")
        floatingSubscription = board.$floating.sink { [weak self] enabled in
            self?.panel.level = enabled ? .floating : .normal
            self?.pin.state = enabled ? .on : .off
        }
        menu.addItem(withTitle: "用量统计…", action: #selector(showStatistics), keyEquivalent: "")
        menu.addItem(withTitle: "立即刷新", action: #selector(refresh), keyEquivalent: "r")
        menu.addItem(displayMenu())
#if canImport(Sparkle)
        menu.addItem(.separator())
        addUpdateCommands(to: menu)
        _ = updater // Start Sparkle at launch even when the menus are never opened.
#endif
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 " + DailyToolsApp.name, action: #selector(quit), keyEquivalent: "q")
        for entry in menu.items { entry.target = self }
        item.menu = menu
        presentPanel(useDefaultPosition: !restored)
        resizeSubscription = board.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.resize() }
        timer = Timer.scheduledTimer(timeInterval: 300, target: self, selector: #selector(refresh), userInfo: nil, repeats: true)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refresh), name: NSWorkspace.didWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(dayChanged), name: .NSCalendarDayChanged, object: nil)
        board.refresh()
        _ = display
    }
    private func installMainMenu() {
        let main = NSMenu()
        let application = NSMenu(title: DailyToolsApp.name)
        main.addItem(withTitle: DailyToolsApp.name, action: nil, keyEquivalent: "").submenu = application
        func command(_ menu: NSMenu, _ title: String, _ action: Selector, key: String = "") {
            menu.addItem(withTitle: title, action: action, keyEquivalent: key).target = self
        }
        command(application, "关于 " + DailyToolsApp.name, #selector(showAbout))
        application.addItem(.separator())
        command(application, "设置…", #selector(showSettings), key: ",")
        application.addItem(displayMenu())
#if canImport(Sparkle)
        addUpdateCommands(to: application)
#endif
        application.addItem(.separator())
        application.addItem(withTitle: "隐藏 " + DailyToolsApp.name, action: #selector(NSApplication.hide(_:)), keyEquivalent: "h").target = NSApp
        command(application, "退出 " + DailyToolsApp.name, #selector(quit), key: "q")

        let edit = NSMenu(title: "编辑")
        main.addItem(withTitle: edit.title, action: nil, keyEquivalent: "").submenu = edit
        // Leave the target unset so the active text field handles the command.
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windows = NSMenu(title: "窗口")
        main.addItem(withTitle: windows.title, action: nil, keyEquivalent: "").submenu = windows
        command(windows, "显示面板", #selector(showPanel))
        command(windows, "将面板移到内建显示器", #selector(moveToBuiltInDisplay))
        windows.addItem(.separator())
        command(windows, "立即刷新", #selector(refresh), key: "r")
        command(windows, "用量统计…", #selector(showStatistics))
        command(windows, "关闭窗口", #selector(closeCurrentWindow), key: "w")
        NSApp.mainMenu = main
        NSApp.windowsMenu = windows
    }

    /// "屏幕同步" submenu: mirror quotas and today's tokens to the ESP32 desk display.
    private func displayMenu() -> NSMenuItem {
        let submenu = NSMenu()
        let status = submenu.addItem(withTitle: display.statusText, action: nil, keyEquivalent: "")
        status.isEnabled = false
        displayStatusItems.append(status)
        submenu.addItem(.separator())
        submenu.addItem(withTitle: "同步到屏幕", action: #selector(toggleDisplaySync), keyEquivalent: "").target = self
        submenu.addItem(withTitle: "恢复同步…", action: #selector(resumeDisplaySync), keyEquivalent: "").target = self
        submenu.addItem(withTitle: "配对屏幕…", action: #selector(pairDisplay), keyEquivalent: "").target = self
        if displaySubscription == nil {
            displaySubscription = display.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self else { return }
                for item in self.displayStatusItems { item.title = self.display.statusText }
            }
        }
        let item = NSMenuItem(title: "屏幕同步", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func toggleDisplaySync() {
        if display.enabled { display.stopSync() } else { resumeDisplaySync() }
    }

    @objc private func resumeDisplaySync() {
        if display.startSync(interactive: true) == .unpaired { pairDisplay() }
    }

    @objc private func pairDisplay() {
        let alert = NSAlert()
        alert.messageText = "配对屏幕"
        alert.informativeText = "屏幕没配对过时会直接显示 6 位配对码；配对新电脑时，在屏幕的设置页点「配对」显示配对码。\n"
            + "找不到屏幕时，可以在配对码后面空一格，加上屏幕上显示的 IP。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "6 位配对码（可加 IP）"
        alert.accessoryView = field
        alert.addButton(withTitle: "配对")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let code = field.stringValue
        Task {
            let failure = await display.pair(code: code)
            let notice = NSAlert()
            notice.messageText = failure ?? "配对成功，已开始同步到屏幕"
            if failure != nil { notice.alertStyle = .warning }
            NSApp.activate(ignoringOtherApps: true)
            notice.runModal()
        }
    }

    @objc private func showAbout() {
        let location = NSAttributedString(string: "应用位置\n" + Bundle.main.bundleURL.path)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: location])
    }

    @objc private func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 120),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "设置"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: PanelSettings(board: board))
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func closeCurrentWindow() {
        if NSApp.keyWindow === panel { hidePanel() }
        else { NSApp.keyWindow?.performClose(nil) }
    }

    @objc func showStatistics() {
        if statisticsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 520),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "用量统计"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: UsageStatisticsView(board: board))
            window.setContentSize(NSSize(width: 680, height: 520))
            window.center()
            statisticsWindow = window
        }
        statisticsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc func dayChanged() { board.refreshDailyUsage() }
    private var builtInDisplay: NSScreen? {
        NSScreen.screens.first { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return false
            }
            return CGDisplayIsBuiltin(number.uint32Value) != 0
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
#if canImport(Sparkle)
        if item.action == #selector(toggleAutomaticChecks) {
            item.state = updater.updater.automaticallyChecksForUpdates ? .on : .off
        }
        if item.action == #selector(toggleAutomaticInstallation) {
            item.state = updater.updater.automaticallyDownloadsUpdates ? .on : .off
            return updater.updater.automaticallyChecksForUpdates && updater.updater.allowsAutomaticUpdates
        }
#endif
        if item.action == #selector(resumeDisplaySync) { return display.needsResume }
        if item.action == #selector(toggleDisplaySync) { item.state = display.enabled ? .on : .off }
        if item.action == #selector(moveToBuiltInDisplay) { return builtInDisplay != nil }
        if item.action == #selector(closeCurrentWindow) { return NSApp.keyWindow != nil }
        return true
    }

    @objc private func moveToBuiltInDisplay() {
        guard builtInDisplay != nil else { return }
        presentPanel(useDefaultPosition: true)
    }

    private func presentPanel(useDefaultPosition: Bool = false) {
        if let target = builtInDisplay ?? NSScreen.main ?? NSScreen.screens.first {
            let area = target.visibleFrame
            let frame = panel.frame
            if useDefaultPosition || panel.screen != target || !area.intersects(frame) {
                panel.setFrameTopLeftPoint(NSPoint(x: max(area.minX, area.maxX - frame.width - 20),
                                                   y: area.maxY - 18))
            }
        }
        resize()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        showing.title = "隐藏面板"
    }

    func resize() {
        host.invalidateIntrinsicContentSize()
        let size = host.fittingSize
        var frame = panel.frame
        let top = frame.maxY
        frame.size = size
        frame.origin.y = top - size.height
        if let screen = panel.screen?.visibleFrame {
            frame.origin.x = max(screen.minX, min(frame.minX, screen.maxX - frame.width))
            frame.origin.y = max(screen.minY, min(frame.minY, screen.maxY - frame.height))
        }
        if frame != panel.frame { panel.setFrame(frame, display: true) }
    }
    @objc func refresh() { board.refresh() }
    @objc func toggle() {
        if panel.isVisible {
            hidePanel()
        } else {
            showPanel()
        }
    }
    @objc private func showPanel() {
        presentPanel()
    }

    private func hidePanel() {
        panel.orderOut(nil)
        showing.title = "显示面板"
    }
    @objc func togglePin() {
        board.floating.toggle()
    }
    @objc func quit() { NSApp.terminate(nil) }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard showing != nil else { return true }
        showPanel()
        return false
    }
}

if CommandLine.arguments.contains("--usage-today") {
    do {
        let report = try UsageReport.read("today")
        guard report.issues.isEmpty else { throw QueryError.message("部分日志未同步：" + report.issues.joined(separator: "、")) }
        let usage = report.todayUsage(for: nil)
        print("今日 Token", usage.total, "其中缓存读取", usage.cacheRead)
        for row in usage.models { print(row.model, row.total) }
    } catch {
        print((error as? QueryError)?.text ?? "用量读取失败")
        exit(1)
    }
} else if let mode = CommandLine.arguments.first(where: { $0 == "--display-pair" || $0 == "--display-push" }) {
    // Command-line checks for the desk display: --display-pair <code>, --display-push.
    // Uses a separate preferences domain so it never changes the panel's own sync switch.
    Task { @MainActor in
        let board = Board()
        let display = DisplaySync(board: board, defaults: UserDefaults(suiteName: "local.dailytools.display-check")!)
        if mode == "--display-pair" {
            let code = CommandLine.arguments.drop { $0 != mode }.dropFirst().first ?? ""
            let failure = await display.pair(code: code)
            print(failure ?? "配对成功")
            exit(failure == nil ? 0 : 1)
        }
        display.startSync(interactive: true)
        guard display.paired else { print(display.statusText); exit(1) }
        board.refresh()
        for _ in 0..<60 where display.lastSync == nil || board.cards.values.contains(where: \.busy) {
            try? await Task.sleep(nanoseconds: 500_000_000)
            display.push()
        }
        if let body = try? JSONSerialization.data(withJSONObject: display.snapshot(), options: [.prettyPrinted, .sortedKeys]) {
            print(String(decoding: body, as: UTF8.self))
        }
        print(display.statusText)
        exit(display.lastSync == nil ? 1 : 0)
    }
    dispatchMain()
} else if CommandLine.arguments.contains("--check") {
    Task {
        var failures = 0
        let args = CommandLine.arguments.drop { $0 != "--check" }.dropFirst()
        let selected = args.first.flatMap(Service.init(rawValue:))
        if !args.isEmpty && selected == nil { print("无法识别服务名"); exit(1) }
        for service in selected.map({ [$0] }) ?? Service.allCases {
            do {
                let q = try await query(service)
                print(service.rawValue, q.windows.map { "\($0.label)剩余 \($0.remaining)%" }.joined(separator: "，"), q.credit ?? "", service == .codex ? "可用重置 " + (q.resetCount.map { "\($0) 次" } ?? "暂未获取") : "")
                if service == .antigravity || service == .grok {
                    for window in q.windows {
                        if let reset = window.reset {
                            print(window.label, "重置时间", reset.formatted(date: .numeric, time: .shortened))
                        }
                    }
                }
                if let plan = q.plan {
                    print("剩余积分", plan.remaining, "本期总积分", plan.total, "周期结束",
                          plan.end?.formatted(date: .numeric, time: .shortened) ?? "未提供")
                }
                for balance in q.balances {
                    print("可用余额", balance.total, "充值", balance.toppedUp ?? "—", "赠金", balance.granted ?? "—")
                }
                for (index, credit) in (q.resetCredits ?? []).enumerated() {
                    print("第 \(index + 1) 次", credit.expiryText)
                }
            } catch {
                failures += 1
                print(service.rawValue, (error as? QueryError)?.text ?? "网络连接失败")
            }
        }
        exit(Int32(failures))
    }
    dispatchMain()
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}
