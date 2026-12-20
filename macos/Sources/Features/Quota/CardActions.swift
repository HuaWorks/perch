import SwiftUI
import UniformTypeIdentifiers

extension Service {
    var title: String {
        switch self {
        case .mimo: return "MiMo Token Plan"
        case .zhipu: return "智谱 GLM Coding Plan"
        default: return rawValue
        }
    }

    var symbol: String {
        switch self {
        case .codex: return "terminal"
        case .claude: return "sun.max.fill"
        case .deepSeek: return "water.waves"
        case .antigravity: return "sparkle"
        case .zhipu: return "gauge.with.dots.needle.67percent"
        case .grok: return "sparkles"
        case .mimo: return "square.grid.2x2"
        }
    }
}

private struct ServiceCardDrag: Codable, Transferable {
    let service: Service

    static let contentType = UTType(exportedAs: "local.dailytools.service-card")

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: contentType)
            .visibility(.ownProcess)
    }
}

private struct CardDrop: DropDelegate {
    let height: CGFloat
    @Binding var insertAfter: Bool?
    let move: @MainActor (Service, Bool) -> Void

    func dropEntered(info: DropInfo) { insertAfter = info.location.y >= height / 2 }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let after = info.location.y >= height / 2
        if insertAfter != after { insertAfter = after }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) { insertAfter = nil }

    func performDrop(info: DropInfo) -> Bool {
        insertAfter = nil
        guard let provider = info.itemProviders(for: [ServiceCardDrag.contentType]).first else { return false }
        let after = info.location.y >= height / 2
        _ = provider.loadTransferable(type: ServiceCardDrag.self) { result in
            guard case .success(let payload) = result else { return }
            Task { @MainActor in move(payload.service, after) }
        }
        return true
    }
}

struct CardActions: ViewModifier {
    @ObservedObject var board: Board
    let service: Service
    @State private var insertAfter: Bool?
    @State private var height: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func refresh() {
        board.refreshQuota(service)
        board.refreshDailyUsage()
    }

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onTapGesture(perform: refresh)
            .draggable(ServiceCardDrag(service: service)) {
                ReorderPreview(title: service.title, icon: Image(systemName: service.symbol))
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .onDrop(of: [ServiceCardDrag.contentType], delegate: CardDrop(height: height, insertAfter: $insertAfter) { source, after in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    board.move(source, to: service, after: after)
                }
            })
            .overlay(alignment: insertAfter == true ? .bottom : .top) {
                if insertAfter != nil {
                    Capsule().fill(Color.accentColor).frame(height: 3)
                        .padding(.horizontal, 6)
                        .allowsHitTesting(false)
                }
            }
            .contextMenu {
                Button("立即刷新", action: refresh)
                if service.supportsProviderKey {
                    Button("设置 API Key…") { configureKey() }
                        .disabled(board.cards[service]?.busy == true)
                }
                Divider()
                if let i = board.layout.firstIndex(of: service) {
                    if i > 0 { Button("前移一位") { board.move(service, to: board.layout[i - 1]) } }
                    if i + 1 < board.layout.count { Button("后移一位") { board.move(service, to: board.layout[i + 1]) } }
                }
                Button("隐藏卡片") { board.remove(service) }
            }
            .help("单击刷新额度与今日 Token，拖动排序，右键管理")
            .accessibilityAction(named: "立即刷新", refresh)
    }

    @MainActor private func configureKey() {
        let alert = NSAlert()
        alert.messageText = service.title + " API Key"
        alert.informativeText = "输入官方密钥，保存到本机钥匙串。"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try saveProviderKey(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), for: service)
            board.refreshQuota(service)
        } catch {
            let notice = NSAlert()
            notice.messageText = (error as? QueryError)?.text ?? "无法保存密钥"
            notice.runModal()
        }
    }
}
