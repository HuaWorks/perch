import Foundation

enum ZhipuUsage {
    static func decode(_ response: Object) throws -> Quota {
        let data = response["data"] as? Object
        let limits = data?["limits"] as? [Object] ?? []
        let windows = limits.compactMap { entry -> QuotaWindow? in
            let label: String
            switch (entry["type"] as? String, entry["unit"] as? Int, entry["number"] as? Int) {
            case ("TOKENS_LIMIT"?, 3, 5), ("CREDIT_LIMIT"?, 3, 5): label = "5 小时"
            case ("TOKENS_LIMIT"?, 6, 1), ("CREDIT_LIMIT"?, 6, 1): label = "每周"
            case ("TOKENS_LIMIT"?, _, _), ("CREDIT_LIMIT"?, _, _): label = "模型额度"
            case ("TIME_LIMIT", _, _): label = "工具调用"
            default: return nil
            }
            let milliseconds = entry["nextResetTime"] as? Double
            let reset = milliseconds.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0 / 1_000) : nil }
            return QuotaWindow(label, used: entry["percentage"], reset: reset, showUnusedReset: true)
        }
        guard !windows.isEmpty else { throw QueryError.message("智谱未返回额度，请确认 API Key 对应国内个人 Coding Plan") }
        return Quota(windows: windows, credit: nil)
    }
}
