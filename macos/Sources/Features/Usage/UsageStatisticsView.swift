import SwiftUI
import Charts

private enum UsagePeriod: String, CaseIterable {
    case week, month, all
    var title: String {
        switch self { case .week: return "近 7 天"; case .month: return "近 30 天"; case .all: return "全部" }
    }
}

struct UsageStatisticsView: View {
    @ObservedObject var board: Board
    @State private var period = UsagePeriod.week
    @State private var service: Service?
    @State private var selectedDay: Date?
    private let tint = Color(red: 0.29, green: 0.73, blue: 0.68)

    var body: some View {
        let calendar = Calendar.current
        let report = board.usageReport
        let range = report?.periods[period.rawValue]
        let group = service?.rawValue ?? "all"
        let totals = range?.summary[group] ?? .empty
        let today = report.flatMap { UsageReport.dayFormat.date(from: $0.today) } ?? calendar.startOfDay(for: Date())
        let start = range.flatMap { UsageReport.dayFormat.date(from: $0.start) } ?? today
        let end = calendar.date(byAdding: .day, value: 1, to: today)!
        let days: [Date: DailyUsage] = Dictionary(uniqueKeysWithValues: (report?.days ?? [:]).compactMap { key, groups in
            guard key >= (range?.start ?? ""), let day = UsageReport.dayFormat.date(from: key),
                  let usage = groups[group] else { return nil }
            return (day, usage)
        })
        let models = selectedDay.map { days[$0]?.models ?? [] } ?? totals.models

        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Picker("统计时段", selection: $period) {
                    ForEach(UsagePeriod.allCases, id: \.self) { Text($0.title) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 220)
                Spacer()
                Picker("服务", selection: $service) {
                    Text("全部服务").tag(nil as Service?)
                    ForEach(Service.allCases.filter { $0 != .antigravity && $0 != .zhipu }, id: \.self) { Text($0.title).tag(Optional($0)) }
                }.labelsHidden().fixedSize()
            }
            HStack(spacing: 40) {
                metric("Token 总量", totals.total)
                metric("其中缓存读取", totals.cacheRead)
                metric("有用量的天数", Int64(days.count))
            }
            if let error = board.usageError {
                Text(error).foregroundStyle(.orange).font(.callout)
            }
            if board.readingUsage {
                HStack { ProgressView().controlSize(.small); Text("正在同步本机记录…").font(.caption) }
            }
            Chart {
                ForEach(days.keys.sorted(), id: \.self) { day in
                    BarMark(x: .value("日期", day, unit: .day), y: .value("Token", days[day]?.total ?? 0))
                        .foregroundStyle(tint.opacity(selectedDay == nil || selectedDay == day ? 1 : 0.4))
                }
            }
            .chartXScale(domain: start...end)
            .chartXAxis { AxisMarks(values: .automatic(desiredCount: 6)) { value in
                AxisTick()
                AxisValueLabel(format: .dateTime.month(.defaultDigits).day())
            } }
            .chartYAxis { AxisMarks(position: .leading) { value in
                AxisGridLine()
                if let n = value.as(Double.self), n >= 0, n < Double(Int64.max) {
                    AxisValueLabel { Text(DailyUsage.compactCount(Int64(n))) }
                }
            } }
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onTapGesture { point in
                            let frame = geo[proxy.plotAreaFrame]
                            guard frame.contains(point), let date: Date = proxy.value(atX: point.x - frame.minX) else { return }
                            let day = calendar.startOfDay(for: date)
                            selectedDay = day == selectedDay ? nil : day
                        }
                }
            }
            .frame(height: 145)
            .help("点击日期可查看当天的模型用量")

            HStack {
                Text(selectedDay.map { $0.formatted(.dateTime.month().day()) + " · 模型用量" } ?? "模型用量").font(.headline)
                Spacer()
                if selectedDay != nil { Button("查看整个时段") { selectedDay = nil } }
            }
            if models.isEmpty {
                Text(board.readingUsage ? "正在读取统计…" : "此范围内暂无用量记录")
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                Table(models) {
                    TableColumn("模型") { Text($0.model).textSelection(.enabled) }
                    TableColumn("Token 总量") { Text($0.total.formatted()).monospacedDigit() }.width(min: 100, ideal: 125)
                    TableColumn("缓存读取") { Text($0.cacheRead.formatted()).monospacedDigit() }.width(min: 100, ideal: 125)
                }
            }
        }
        .padding(22)
        .frame(minWidth: 580, minHeight: 465)
        .onChange(of: period) { _ in selectedDay = nil }
        .onChange(of: service) { _ in selectedDay = nil }
    }

    private func metric(_ title: String, _ count: Int64) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(DailyUsage.compactCount(count)).font(.system(size: 24, weight: .semibold, design: .rounded))
                .monospacedDigit().help(count.formatted())
        }
    }
}
