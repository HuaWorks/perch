import SwiftUI
import AppKit

struct CardState {
    var quota: Quota?
    var error: String?
    var busy = false
    var retryAfter: Date?
}

private extension Array where Element: Equatable {
    func moving(_ source: Element, to target: Element, after: Bool?) -> Self? {
        guard source != target, let from = firstIndex(of: source), let to = firstIndex(of: target) else { return nil }
        var destination = to
        if let after {
            destination = to - (from < to ? 1 : 0) + (after ? 1 : 0)
        }
        guard from != destination else { return nil }
        var result = self
        result.insert(result.remove(at: from), at: destination)
        return result
    }
}

@MainActor final class Board: ObservableObject {
    private let defaults: UserDefaults
    @Published private(set) var layout: [Service] {
        didSet { defaults.set(layout.map(\.rawValue), forKey: "boardVisibleServices") }
    }

    @Published private(set) var shortcuts: [Tool] {
        didSet { defaults.set(shortcuts.map(\.rawValue), forKey: "visibleToolShortcuts") }
    }

    func addShortcut(_ tool: Tool) {
        if !shortcuts.contains(tool) { shortcuts.append(tool) }
    }

    func hideShortcut(_ tool: Tool) { shortcuts.removeAll { $0 == tool } }

    func moveShortcut(_ tool: Tool, to target: Tool, after: Bool? = nil) {
        if let ordered = shortcuts.moving(tool, to: target, after: after) { shortcuts = ordered }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var seenTools = Set<Tool>()
        shortcuts = defaults.stringArray(forKey: "visibleToolShortcuts")?.compactMap(Tool.init(rawValue:))
            .filter { seenTools.insert($0).inserted } ?? Tool.allCases
        floating = defaults.object(forKey: "floating") as? Bool ?? true
        let services: [Service]
        let saved = defaults.stringArray(forKey: "boardVisibleServices")
        if let saved {
            services = saved.compactMap(Service.init(rawValue:))
        } else if let order = defaults.stringArray(forKey: "boardServiceOrder") {
            services = order.compactMap(Service.init(rawValue:))
        } else if let data = defaults.data(forKey: "boardCardLayout"),
                  let cards = try? JSONDecoder().decode([LegacyCard].self, from: data) {
            services = cards.compactMap { card in
                if case .service(let service) = card { return service }
                return nil
            }
        } else {
            services = Service.allCases
        }
        var seen = Set<Service>()
        // Preserve explicitly saved cards. MiMo and Zhipu are opt-in for the initial layout.
        layout = services.filter {
            (saved != nil || ($0 != .mimo && $0 != .zhipu)) && seen.insert($0).inserted
        }
        if !defaults.bool(forKey: "boardIntroducedGrok") {
            if !layout.contains(.grok) { layout.append(.grok) }
            defaults.set(layout.map(\.rawValue), forKey: "boardVisibleServices")
            defaults.set(true, forKey: "boardIntroducedGrok")
        }
        if !defaults.bool(forKey: "boardIntroducedAntigravity") {
            if !layout.contains(.antigravity) { layout.append(.antigravity) }
            defaults.set(layout.map(\.rawValue), forKey: "boardVisibleServices")
            defaults.set(true, forKey: "boardIntroducedAntigravity")
        }
        if saved == nil {
            defaults.set(layout.map(\.rawValue), forKey: "boardVisibleServices")
            defaults.removeObject(forKey: "boardServiceOrder")
            defaults.removeObject(forKey: "boardCardLayout")
        }
    }

    // Previous releases allowed individual model cards in this preference.
    private enum LegacyCard: Decodable {
        case service(Service)
        case model(String)
        case otherModels
    }

    func add(_ service: Service) {
        guard !layout.contains(service) else { return }
        layout.append(service)
        refreshQuota(service)
    }

    func remove(_ service: Service) { layout.removeAll { $0 == service } }

    func move(_ service: Service, to target: Service, after: Bool? = nil) {
        if let ordered = layout.moving(service, to: target, after: after) { layout = ordered }
    }

    @Published var usageReport: UsageReport?
    @Published var usageError: String?
    @Published var readingUsage = false

    func refreshDailyUsage() {
        guard !readingUsage else { return }
        readingUsage = true
        Task {
            let now = Date()
            defer {
                readingUsage = false
                if !Calendar.current.isDateInToday(now) { refreshDailyUsage() }
            }
            if usageReport == nil {
                usageReport = try? await Task.detached(priority: .utility) { try UsageReport.read("history") }.value
            }
            do {
                let current = try await Task.detached(priority: .utility) { try UsageReport.read("sync") }.value
                usageReport = current
                usageError = current.issues.isEmpty ? nil : "部分日志未同步：" + current.issues.joined(separator: "、")
            } catch {
                usageError = "用量同步失败，请刷新重试"
            }
        }
    }

    @Published var cards: [Service: CardState] = [:]

    @Published var floating: Bool {
        didSet { defaults.set(floating, forKey: "floating") }
    }

    @Published var collapsed = UserDefaults.standard.bool(forKey: "panelCollapsed") {
        didSet { UserDefaults.standard.set(collapsed, forKey: "panelCollapsed") }
    }

    func refresh() {
        refreshDailyUsage()
        for service in layout { refreshQuota(service) }
    }

    func refreshQuota(_ service: Service) {
        var card = cards[service] ?? CardState()
        guard !card.busy, card.retryAfter ?? .distantPast <= Date() else { return }
        card.busy = true
        card.error = nil
        cards[service] = card
        Task {
            var result = CardState()
            do { result.quota = try await query(service) }
            catch let error as QueryError {
                result.error = error.text
                if case .limited(let date) = error { result.retryAfter = date }
            } catch { result.error = "网络连接失败，请检查网络后刷新" }
            cards[service] = result
        }
    }
}
