import Foundation

struct ModelUsage: Decodable, Identifiable {
    let model: String
    let total: Int64
    let cacheRead: Int64
    var id: String { model }
}

struct DailyUsage: Decodable {
    let total: Int64
    let cacheRead: Int64
    let models: [ModelUsage]
    static let empty = DailyUsage(total: 0, cacheRead: 0, models: [])

    static func compactCount(_ count: Int64) -> String {
        guard count >= 1_000 else { return String(count) }
        // At two decimal places, 999.995K already rounds to 1M.
        let useMillions = count >= 999_995
        let value = Double(count) / (useMillions ? 1_000_000 : 1_000)
        let number = value.formatted(.number.locale(Locale(identifier: "en_US_POSIX"))
            .grouping(.never).precision(.fractionLength(0...2)))
        return number + (useMillions ? "M" : "K")
    }
}
