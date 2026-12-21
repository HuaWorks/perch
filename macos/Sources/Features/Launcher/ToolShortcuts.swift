import SwiftUI
import AppKit
import CoreImage

final class ToolShortcutButton: NSButton, NSDraggingSource {
    static let dragType = NSPasteboard.PasteboardType("local.dailytools.tool-shortcut")
    var tool: Tool?
    var moveHere: ((Tool, Bool) -> Void)?
    private var insertAfter: Bool? {
        didSet { if oldValue != insertAfter { needsDisplay = true } }
    }

    override func mouseDown(with event: NSEvent) {
        guard moveHere != nil, !event.modifierFlags.contains(.control), let window else {
            super.mouseDown(with: event)
            return
        }
        highlight(true)
        defer { highlight(false) }
        let start = event.locationInWindow
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let point = next.locationInWindow
            if next.type == .leftMouseUp {
                if bounds.contains(convert(point, from: nil)) { sendAction(action, to: target) }
                return
            }
            guard hypot(point.x - start.x, point.y - start.y) >= 4 else { continue }
            let payload = NSPasteboardItem()
            payload.setString(tool?.rawValue ?? "", forType: Self.dragType)
            let item = NSDraggingItem(pasteboardWriter: payload)
            let icon = image.map(Image.init(nsImage:)) ?? Image(systemName: "app")
            let renderer = ImageRenderer(content: ReorderPreview(title: tool?.rawValue ?? "", icon: icon))
            renderer.scale = window.backingScaleFactor
            let preview = renderer.nsImage ?? image
            let size = preview?.size ?? bounds.size
            let anchor = convert(point, from: nil)
            item.setDraggingFrame(NSRect(x: anchor.x - 14, y: anchor.y - size.height / 2,
                                         width: size.width, height: size.height), contents: preview)
            alphaValue = 0.45
            beginDraggingSession(with: [item], event: next, source: self)
            return
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        alphaValue = 1
    }

    private func sourceButton(_ sender: NSDraggingInfo) -> ToolShortcutButton? {
        guard let source = sender.draggingSource as? ToolShortcutButton, source !== self,
              source.window === window else { return nil }
        return source
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sourceButton(sender) != nil else { insertAfter = nil; return [] }
        insertAfter = convert(sender.draggingLocation, from: nil).x >= bounds.midX
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { insertAfter = nil }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        insertAfter = nil
        guard let tool = sourceButton(sender)?.tool else { return false }
        moveHere?(tool, convert(sender.draggingLocation, from: nil).x >= bounds.midX)
        return true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var showsLaunchIndicator = false {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let insertAfter {
            NSColor.controlAccentColor.setFill()
            let x = insertAfter ? bounds.maxX - 4 : bounds.minX + 1
            let line = NSRect(x: x, y: bounds.minY + 5, width: 3, height: bounds.height - 10)
            NSBezierPath(roundedRect: line, xRadius: 1.5, yRadius: 1.5).fill()
        }
        guard showsLaunchIndicator else { return }
        let bar = NSRect(x: bounds.midX - 9, y: isFlipped ? bounds.maxY - 5 : bounds.minY + 2,
                         width: 18, height: 3)
        NSColor(srgbRed: 0.59, green: 0.88, blue: 0.76, alpha: 1).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
    }
}

/// Keep the shortcuts outside the quota card list so they're available in both layouts.
struct ToolShortcuts: NSViewRepresentable {
    let board: Board
    let compact: Bool
    private static let spacing: CGFloat = 4
    static func height(compact: Bool, shown: Int) -> CGFloat {
        if compact { return 38 }
        let rows = (min(shown + 1, Tool.allCases.count) + 2) / 3
        return CGFloat(rows) * 44 + CGFloat(rows - 1) * spacing
    }

    func makeNSView(context: Context) -> NSStackView {
        let grid = NSStackView()
        grid.orientation = .vertical
        grid.alignment = .leading
        grid.distribution = .fillEqually
        grid.spacing = Self.spacing
        let canAdd = !compact && board.shortcuts.count < Tool.allCases.count
        let slots = board.shortcuts.count + (canAdd ? 1 : 0)
        guard slots > 0 else { return grid }
        let columns = compact ? slots : 3
        var row = NSStackView()
        for index in 0..<slots {
            if index % columns == 0 {
                row = NSStackView()
                row.orientation = .horizontal
                row.distribution = .fillEqually
                row.spacing = Self.spacing
                grid.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
            }
            let button: NSButton
            if index < board.shortcuts.count {
                let tool = board.shortcuts[index]
                let shortcut = ToolShortcutButton(title: "", target: context.coordinator, action: #selector(Coordinator.openTool(_:)))
                shortcut.tool = tool
                if !compact {
                    shortcut.menu = context.coordinator.actions(for: tool)
                    shortcut.registerForDraggedTypes([ToolShortcutButton.dragType])
                    shortcut.moveHere = { [board] source, after in
                        board.moveShortcut(source, to: tool, after: after)
                    }
                }
                let icon = Bundle.main.url(forResource: tool.iconName, withExtension: "png", subdirectory: "ToolIcons")
                    .flatMap { NSImage(contentsOf: $0) } ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil)
                shortcut.imageScaling = .scaleProportionallyDown
                shortcut.wantsLayer = true
                context.coordinator.register(shortcut, icon: icon, for: tool)
                button = shortcut
            } else {
                button = NSButton(title: slots == 1 ? "＋ 添加工具" : "＋", target: context.coordinator, action: #selector(Coordinator.showAddMenu(_:)))
                button.toolTip = "添加快捷工具"
                button.setAccessibilityLabel("添加快捷工具")
            }
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 7
            button.layer?.borderColor = NSColor(white: 0.49, alpha: 1).cgColor
            button.appearance = NSAppearance(named: .darkAqua)
            row.addArrangedSubview(button)
            button.heightAnchor.constraint(equalTo: row.heightAnchor).isActive = true
        }
        let remaining = slots % columns
        if remaining > 0 {
            for _ in remaining..<columns { row.addArrangedSubview(NSView()) }
        }
        context.coordinator.start()
        return grid
    }

    func updateNSView(_ grid: NSStackView, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(board: board, compact: compact) }

    static func dismantleNSView(_ grid: NSStackView, coordinator: Coordinator) { coordinator.stop() }

    @MainActor final class Coordinator: NSObject {
        private let compact: Bool
        private let board: Board
        init(board: Board, compact: Bool) {
            self.board = board
            self.compact = compact
        }

        func actions(for tool: Tool) -> NSMenu {
            let menu = NSMenu()
            for (title, action) in [("前移一位", #selector(moveEarlier(_:))), ("后移一位", #selector(moveLater(_:))),
                                    ("从快捷栏移除", #selector(hideTool(_:)))] {
                if action == #selector(moveEarlier(_:)), tool == board.shortcuts.first { continue }
                if action == #selector(moveLater(_:)), tool == board.shortcuts.last { continue }
                let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                item.target = self
                item.representedObject = tool.rawValue
            }
            return menu
        }

        private func tool(for item: NSMenuItem) -> Tool? {
            (item.representedObject as? String).flatMap(Tool.init(rawValue:))
        }

        private func move(_ item: NSMenuItem, by offset: Int) {
            guard let tool = tool(for: item), let i = board.shortcuts.firstIndex(of: tool),
                  board.shortcuts.indices.contains(i + offset) else { return }
            board.moveShortcut(tool, to: board.shortcuts[i + offset])
        }
        @objc private func moveEarlier(_ item: NSMenuItem) { move(item, by: -1) }
        @objc private func moveLater(_ item: NSMenuItem) { move(item, by: 1) }
        @objc private func hideTool(_ item: NSMenuItem) { if let tool = tool(for: item) { board.hideShortcut(tool) } }
        @objc private func addTool(_ item: NSMenuItem) { if let tool = tool(for: item) { board.addShortcut(tool) } }

        @objc func showAddMenu(_ sender: NSButton) {
            let menu = NSMenu()
            for tool in Tool.allCases where !board.shortcuts.contains(tool) {
                let item = menu.addItem(withTitle: tool.rawValue, action: #selector(addTool(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = tool.rawValue
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY), in: sender)
        }

        private let activity = LocalSessionActivity()
        private let imageContext = CIContext()
        private var buttons: [Tool: ToolShortcutButton] = [:]
        private var activeIcons: [Tool: NSImage] = [:]
        private var inactiveIcons: [Tool: NSImage] = [:]
        private var displayed: [Tool: ToolActivity] = [:]
        private var monitor: Task<Void, Never>?

        func register(_ button: ToolShortcutButton, icon: NSImage?, for tool: Tool) {
            buttons[tool] = button
            activeIcons[tool] = icon
            inactiveIcons[tool] = icon.map { makeInactiveIcon($0, for: tool) }
            let launched = NSRunningApplication.runningApplications(withBundleIdentifier: tool.bundleID)
                .contains { !$0.isTerminated }
            render(launched ? .running : .closed, for: tool)
        }

        func start() {
            let reader = activity
            let visible = board.shortcuts
            monitor = Task { [weak self] in
                while !Task.isCancelled {
                    var launched: [Tool: Date] = [:]
                    for tool in visible {
                        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: tool.bundleID)
                            .first(where: { !$0.isTerminated }) {
                            launched[tool] = app.launchDate ?? .distantPast
                        }
                    }
                    let states = await reader.snapshot(launched: launched)
                    guard !Task.isCancelled, let self else { return }
                    for (tool, state) in states where displayed[tool] != state {
                        render(state, for: tool)
                    }
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            }
        }

        func stop() { monitor?.cancel(); monitor = nil }

        private func makeInactiveIcon(_ icon: NSImage, for tool: Tool) -> NSImage {
            var mask = icon
            // The Codex artwork has an opaque tile. Use luminance to keep its interior glyph visible.
            if tool == .codex, let image = icon.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                let input = CIImage(cgImage: image)
                let output = input.applyingFilter("CIMaskToAlpha")
                if let renderedMask = imageContext.createCGImage(output, from: input.extent) {
                    mask = NSImage(cgImage: renderedMask, size: icon.size)
                }
            }

            return NSImage(size: icon.size, flipped: false) { rect in
                mask.draw(in: rect)
                NSColor(srgbRed: 0.60, green: 0.60, blue: 0.60, alpha: 1).setFill()
                rect.fill(using: .sourceIn)
                return true
            }
        }

        private func render(_ state: ToolActivity, for tool: Tool) {
            guard let button = buttons[tool] else { return }
            displayed[tool] = state
            let launched = state != .closed
            button.showsLaunchIndicator = launched
            button.layer?.borderWidth = launched ? 0 : 1
            button.layer?.backgroundColor = launched
                ? NSColor(srgbRed: 0.14, green: 0.34, blue: 0.28, alpha: 1).cgColor
                : NSColor.clear.cgColor
            let icon = launched ? activeIcons[tool] : inactiveIcons[tool]
            button.image = icon?.copy() as? NSImage
            if state == .processing || state == .waiting {
                let color: NSColor = state == .waiting ? .systemYellow : .systemOrange
                let side: CGFloat = compact ? 16 : 20
                button.image?.size = NSSize(width: side, height: side)
                button.attributedTitle = NSAttributedString(string: state.title, attributes: [
                    .font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: color
                ])
                button.imagePosition = .imageAbove
            } else {
                let side: CGFloat = compact ? 22 : 30
                button.image?.size = NSSize(width: side, height: side)
                button.title = ""
                button.imagePosition = .imageOnly
            }
            button.toolTip = "打开或切换到 " + tool.rawValue + "（" + state.title + "）"
            button.setAccessibilityLabel(button.toolTip)
            if !compact { button.toolTip = (button.toolTip ?? "") + " · 拖动排序，右键管理" }
        }

        @objc func openTool(_ sender: ToolShortcutButton) {
            guard let tool = sender.tool else { return }
            Task {
                do { try await tool.bringForward() }
                catch {
                    let alert = NSAlert()
                    alert.messageText = "无法打开 " + tool.rawValue
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                }
            }
        }
    }
}
