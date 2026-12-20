import Foundation

enum AntigravityUsage {
    private static let unavailable = QueryError.message("Antigravity 未返回额度，请打开 agy 确认已登录并检查网络")

    static func query() async throws -> Quota {
        try await Task.detached(priority: .utility) {
            let files = FileManager.default
            let home = files.homeDirectoryForCurrentUser
            let directories = [home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin"]
                + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
                    .map(String.init).filter { $0.hasPrefix("/") }
            guard let executable = directories.map({ URL(fileURLWithPath: $0).appendingPathComponent("agy") })
                .first(where: { files.isExecutableFile(atPath: $0.path) }) else {
                throw QueryError.message("请安装 Antigravity CLI，运行 agy 登录后刷新")
            }

            let task = Process(), output = Pipe()
            task.executableURL = executable
            task.arguments = ["--print", "/usage", "--print-timeout", "15s"]
            task.currentDirectoryURL = files.temporaryDirectory
            task.standardInput = FileHandle.nullDevice
            task.standardOutput = output
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { throw unavailable }
            let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: timeout)
            defer { timeout.cancel() }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { throw unavailable }
            return try decode(String(decoding: data, as: UTF8.self))
        }.value
    }

    static func decode(_ output: String) throws -> Quota {
        // Print mode emits one tab-separated row per model group and quota period.
        let windows = output.split(whereSeparator: \.isNewline).compactMap { line -> QuotaWindow? in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard (3...4).contains(fields.count), !fields[0].isEmpty, !fields[1].isEmpty,
                  fields[2].hasSuffix("%"), let remaining = Double(fields[2].dropLast()),
                  (0...100).contains(remaining) else { return nil }
            let period: String
            switch fields[1] {
            case "Weekly Limit Remaining": period = "每周"
            case "5-Hour Limit Remaining", "5 Hour Limit Remaining": period = "5 小时"
            default: period = fields[1]
            }
            let reset = fields.count == 4 ? isoDate(fields[3]) : nil
            return QuotaWindow(fields[0] + " · " + period, used: 100 - remaining,
                               reset: reset, showUnusedReset: true)
        }
        guard !windows.isEmpty else { throw unavailable }
        return Quota(windows: windows, credit: nil)
    }
}
