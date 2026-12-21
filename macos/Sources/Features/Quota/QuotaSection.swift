import SwiftUI

struct QuotaSection: View {
    @ObservedObject var board: Board

    private var cards: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(board.layout, id: \.self) { service in
                QuotaCard(board: board, service: service, state: board.cards[service] ?? CardState(),
                          models: board.usageReport?.todayUsage(for: service).models ?? [])
            }
        }
    }

    var body: some View {
        if board.layout.isEmpty {
            AddServiceMenu(board: board)
        } else {
            let maxHeight = max(180, (NSScreen.screens.map { $0.visibleFrame.height }.min() ?? 800) - 141 - ToolShortcuts.height(compact: false, shown: board.shortcuts.count))
            ViewThatFits(in: .vertical) {
                cards.fixedSize(horizontal: false, vertical: true)
                ScrollView { cards }.frame(height: maxHeight)
            }.frame(maxHeight: maxHeight)
            HStack(spacing: 5) {
                Image(systemName: "clock.arrow.circlepath")
                Text("每 5 分钟查询")
                Spacer()
                if board.cards.values.contains(where: { $0.busy }) { Text("更新中…") }
            }.font(.system(size: 10)).foregroundStyle(.secondary).padding(.horizontal, 2)
        }
    }
}

struct AddServiceMenu: View {
    @ObservedObject var board: Board

    var body: some View {
        Menu {
            ForEach(Service.allCases.filter { !board.layout.contains($0) }, id: \.self) { service in
                Button(service.title) { board.add(service) }
            }
        } label: {
            if board.layout.isEmpty {
                Label("添加服务", systemImage: "plus")
            } else {
                Image(systemName: "plus").frame(width: 24, height: 24)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("添加服务")
        .accessibilityLabel("添加服务")
    }
}
