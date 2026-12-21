import Foundation

struct MiMoPlan {
    let remaining: Int64
    let total: Int64
    let end: Date?
    let window: QuotaWindow?

    init(_ obj: Object) throws {
        guard let quota = obj["quota"] as? Object,
              let total = quota["total_credits"] as? Int64, total >= 0,
              let remaining = quota["remaining_credits"] as? Int64, (0...total).contains(remaining)
        else { throw QueryError.message("MiMo 未返回有效的套餐余量") }
        self.remaining = remaining
        self.total = total
        let code = obj["plan_code"] as? String ?? ""
        let label: String
        switch code.lowercased() {
        case "standard:year": label = "标准版年包"
        case "standard:month": label = "标准版月包"
        default: label = code.isEmpty ? "本期" : code.capitalized
        }
        window = total > 0 ? QuotaWindow(label, used: Double(total - remaining) / Double(total) * 100, reset: nil) : nil
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let period = obj["period"] as? Object
        end = (period?["end_at"] as? String).flatMap { formatter.date(from: $0) }
    }
}
