import Foundation

struct UsageReport: Decodable {
    struct Period: Decodable {
        let start: String
        let summary: [String: DailyUsage]
    }

    let today: String
    let days: [String: [String: DailyUsage]]
    let periods: [String: Period]
    let issues: [String]

    func todayUsage(for service: Service?) -> DailyUsage {
        days[today]?[service?.rawValue ?? "all"] ?? .empty
    }

    static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func read(_ operation: String) throws -> UsageReport {
        let files = FileManager.default
        let db = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Agent Daily Tools/usage.sqlite3")
        guard let helper = Bundle.main.url(forAuxiliaryExecutable: "usage-core") else {
            throw QueryError.message("应用缺少用量统计组件")
        }
        let task = Process(), pipe = Pipe()
        task.executableURL = helper
        task.arguments = ["-mode", operation, "-db", db.path, "-home", files.homeDirectoryForCurrentUser.path]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        try task.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw QueryError.message("无法读取本机用量历史") }
        return try JSONDecoder().decode(UsageReport.self, from: output)
    }
}
