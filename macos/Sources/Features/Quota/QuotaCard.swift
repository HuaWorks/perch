import SwiftUI

private struct ModelUsageRows: View {
    let models: [ModelUsage]
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(models, id: \.model) { row in
                HStack(alignment: .firstTextBaseline) {
                    Text(row.model).foregroundStyle(.secondary).textSelection(.enabled)
                    Spacer(minLength: 6)
                    Text(row.total.formatted()).monospacedDigit().fixedSize()
                }
            }
        }.font(.caption)
    }
}

struct QuotaCard: View {
    @ObservedObject var board: Board
    let service: Service
    let state: CardState
    let models: [ModelUsage]
    var tint: Color {
        switch service {
        case .codex: return Color(red: 0.36, green: 0.72, blue: 0.66)
        case .claude: return Color(red: 0.94, green: 0.61, blue: 0.44)
        case .antigravity: return .indigo
        case .zhipu: return .purple
        case .grok: return .cyan
        case .mimo: return Color(red: 0.99, green: 0.70, blue: 0.33)
        case .deepSeek: return Color(red: 0.50, green: 0.68, blue: 1.0)
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: service.symbol)
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(tint)
                Text(service.title).font(.system(size: 15, weight: .semibold))
                Spacer()
                if state.busy {
                    Text("更新中…").font(.caption2).foregroundStyle(.secondary)
                } else if let q = state.quota {
                    Text(q.date.formatted(date: .omitted, time: .shortened) + " 更新")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let q = state.quota {
                ForEach(Array(q.windows.enumerated()), id: \.offset) { _, w in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(w.label).font(.caption.weight(.medium))
                            if let reset = w.reset {
                                Text(reset.formatted(.dateTime.month(.defaultDigits).day().hour().minute()) + " 重置")
                                    .font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(w.remaining.formatted(.number.precision(.fractionLength(0...1))) + "%")
                                .font(.system(size: 17, weight: .semibold, design: .rounded)).monospacedDigit()
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(.white.opacity(0.10))
                                Capsule().fill(tint).frame(width: geo.size.width * w.remaining / 100)
                            }
                        }.frame(height: 4)
                    }
                }
                if let plan = q.plan {
                    HStack {
                        Text("剩余积分")
                        Spacer()
                        Text(plan.remaining.formatted()).monospacedDigit()
                    }.font(.caption)
                    HStack {
                        Text("本期总积分")
                        Spacer()
                        Text(plan.total.formatted()).monospacedDigit()
                    }.font(.caption).foregroundStyle(.secondary)
                    if let end = plan.end {
                        HStack {
                            Text("周期结束")
                            Spacer()
                            Text(end.formatted(date: .numeric, time: .shortened))
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                }
                ForEach(Array(q.balances.enumerated()), id: \.offset) { _, balance in
                    HStack {
                        Text("可用余额").font(.caption)
                        Spacer()
                        Text(balance.total).font(.system(size: 17, weight: .semibold, design: .rounded)).monospacedDigit()
                    }
                    HStack {
                        if let funded = balance.toppedUp { Text("充值 " + funded) }
                        Spacer()
                        if let granted = balance.granted { Text("赠金 " + granted) }
                    }.font(.caption).foregroundStyle(.secondary)
                }
                if service == .codex {
                    HStack {
                        Label("可用重置", systemImage: "arrow.counterclockwise")
                        Spacer()
                        Text(q.resetCount.map { "\($0) 次" } ?? "暂未获取").monospacedDigit()
                    }.font(.caption)
                    ForEach(Array((q.resetCredits ?? []).enumerated()), id: \.offset) { index, credit in
                        HStack {
                            Text("第 \(index + 1) 次")
                            Spacer()
                            Text(credit.expiryText).monospacedDigit()
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let credit = q.credit { HStack { Text("积分余额"); Spacer(); Text(credit) }.font(.caption) }
            } else {
                Text(state.error ?? "正在查询…").font(.caption)
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !models.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("今日已用 Token").font(.caption.weight(.medium))
                    ModelUsageRows(models: models)
                }
            }
        }
        .padding(13)
        .background(RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.055)))
        .modifier(CardActions(board: board, service: service))
    }
}
