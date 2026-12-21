import Foundation
import CryptoKit

typealias Object = [String: Any]

enum Service: String, CaseIterable, Codable {
    case codex = "Codex"
    case claude = "Claude"
    case deepSeek = "DeepSeek"
    case mimo = "MiMo"
    case grok = "Grok"
    case antigravity = "Antigravity"
    case zhipu = "Zhipu"

    var supportsProviderKey: Bool { self == .deepSeek || self == .mimo || self == .zhipu }

    var endpoint: URL? {
        switch self {
        case .codex: return URL(string: "https://chatgpt.com/backend-api/wham/usage")!
        case .claude: return URL(string: "https://api.anthropic.com/api/oauth/usage")!
        case .grok, .antigravity: return nil
        case .mimo: return URL(string: "https://token-plan-cn.xiaomimimo.com/v1/platform/token_plan")!
        case .zhipu: return URL(string: "https://open.bigmodel.cn/api/monitor/usage/quota/limit")!
        case .deepSeek: return URL(string: "https://api.deepseek.com/user/balance")!
        }
    }
}

struct QuotaWindow {
    let label: String
    let remaining: Double
    let reset: Date?
    init?(_ label: String, used: Any?, reset: Date?, showUnusedReset: Bool = false) {
        guard let n = used as? Double, n.isFinite, (0...100).contains(n) else { return nil }
        self.label = label
        remaining = 100 - n
        self.reset = n == 0 && !showUnusedReset ? nil : reset
    }
}

struct ResetCredit {
    let expiresAt: Date?

    var expiryText: String {
        guard let expiresAt else { return "未提供到期时间" }
        return expiresAt.formatted(.dateTime.year().month(.defaultDigits).day().hour().minute()) + " 到期"
    }
}

struct Quota {
    let windows: [QuotaWindow]
    let credit: String?
    var plan: MiMoPlan?
    var balances: [DeepSeekBalance] = []
    var resetCredits: [ResetCredit]?
    var resetCount: Int? { resetCredits?.count }
    let date = Date()
}

enum QueryError: Error {
    case message(String)
    case limited(Date)
    var text: String {
        switch self {
        case .message(let text): return text
        case .limited(let until): return "请求受限，\(until.formatted(date: .omitted, time: .shortened)) 后可重试"
        }
    }
}

private func object(_ data: Data?) -> Object? {
    guard let data else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? Object
}

private func configDir(_ env: String, _ name: String) -> URL {
    if let path = ProcessInfo.processInfo.environment[env], !path.isEmpty { return URL(fileURLWithPath: path) }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(name)
}

private func keychain(_ service: String, account: String? = nil) -> Object? {
    let task = Process(), pipe = Pipe()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    task.arguments = ["find-generic-password", "-s", service, "-w"] + (account.map { ["-a", $0] } ?? [])
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    guard (try? task.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    return task.terminationStatus == 0 ? object(data) : nil
}

private func credentials(_ service: Service) throws -> (String, String?) {
    if service == .zhipu { return (try providerKey(service, environment: "ZHIPU_API_KEY"), nil) }
    if service == .mimo { return (try providerKey(service, environment: "MIMO_API_KEY", prefix: "tp-"), nil) }
    if service == .deepSeek { return (try providerKey(service, environment: "DEEPSEEK_API_KEY"), nil) }
    if service == .codex {
        let dir = configDir("CODEX_HOME", ".codex")
        let digest = SHA256.hash(data: Data(dir.resolvingSymlinksInPath().path.utf8))
        let account = "cli|" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        let auth = object(try? Data(contentsOf: dir.appendingPathComponent("auth.json"))) ?? keychain("Codex Auth", account: account)
        if let tokens = auth?["tokens"] as? Object, let token = tokens["access_token"] as? String, !token.isEmpty {
            return (token, tokens["account_id"] as? String)
        }
    } else {
        let dir = configDir("CLAUDE_CONFIG_DIR", ".claude")
        let auth = keychain("Claude Code-credentials", account: NSUserName()) ?? keychain("Claude Code-credentials")
            ?? object(try? Data(contentsOf: dir.appendingPathComponent(".credentials.json")))
        if let oauth = auth?["claudeAiOauth"] as? Object, let token = oauth["accessToken"] as? String, !token.isEmpty {
            return (token, nil)
        }
    }
    throw QueryError.message(service == .codex ? "未读取到登录凭据，请在 Codex 中登录" : "未读取到登录凭据，请检查 Claude Code 登录和钥匙串权限")
}

func isoDate(_ value: Any?) -> Date? {
    guard let s = value as? String else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
}

func decodeQuota(_ service: Service, _ obj: Object) throws -> Quota {
    if service == .zhipu { return try ZhipuUsage.decode(obj) }
    if service == .mimo {
        let plan = try MiMoPlan(obj)
        let windows = plan.window.map { [$0] } ?? []
        return Quota(windows: windows, credit: nil, plan: plan)
    }
    if service == .deepSeek {
        let balances = (obj["balance_infos"] as? [Object] ?? []).compactMap(DeepSeekBalance.init)
        guard !balances.isEmpty else { throw QueryError.message("DeepSeek 未返回账户余额") }
        return Quota(windows: [], credit: nil, balances: balances)
    }
    var windows: [QuotaWindow] = []
    var credit: String?
    if service == .codex {
        let limits = obj["rate_limit"] as? Object
        for (key, fallback) in [("primary_window", "主额度"), ("secondary_window", "次额度")] {
            guard let slot = limits?[key] as? Object else { continue }
            let label: String
            switch slot["limit_window_seconds"] as? Int {
            case 18000: label = "5 小时"
            case 604800: label = "每周"
            case let s? where s > 0 && s % 86400 == 0: label = "\(s / 86400) 天"
            case let s? where s >= 60: label = "\(s / 60) 分钟"
            default: label = fallback
            }
            if let w = QuotaWindow(label, used: slot["used_percent"], reset: (slot["reset_at"] as? Double).map(Date.init(timeIntervalSince1970:))) { windows.append(w) }
        }
        if let c = obj["credits"] as? Object {
            if c["unlimited"] as? Bool == true { credit = "不限量" }
            else if c["has_credits"] as? Bool == true {
                let balance = c["balance"] as? String ?? (c["balance"] as? NSNumber)?.stringValue
                credit = balance.map { "\($0) 积分" }
            }
        }
    } else {
        for (key, label) in [("five_hour", "5 小时"), ("seven_day", "每周")] {
            guard let slot = obj[key] as? Object else { continue }
            if let w = QuotaWindow(label, used: slot["utilization"], reset: isoDate(slot["resets_at"])) { windows.append(w) }
        }
        if let extra = obj["extra_usage"] as? Object, extra["is_enabled"] as? Bool == true,
           let w = QuotaWindow("额外用量", used: extra["utilization"], reset: nil) { windows.append(w) }
    }
    guard !windows.isEmpty || credit != nil else { throw QueryError.message("当前账号未返回可显示的订阅额度") }
    return Quota(windows: windows, credit: credit)
}

private final class DirectOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

func availableResetCredits(_ obj: Object, at now: Date = Date()) -> [ResetCredit]? {
    guard let entries = obj["credits"] as? [Object] else { return nil }
    let credits: [ResetCredit] = entries.compactMap { entry in
        guard entry["status"] as? String == "available" else { return nil }
        let expiry = isoDate(entry["expires_at"])
        if let expiry, expiry <= now { return nil }
        return ResetCredit(expiresAt: expiry)
    }
    return credits.sorted { ($0.expiresAt ?? .distantFuture) < ($1.expiresAt ?? .distantFuture) }
}

private func queryResetCredits(using request: URLRequest, session: URLSession) async -> [ResetCredit]? {
    var lookup = request
    lookup.url = URL(string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits")!
    lookup.timeoutInterval = 8
    lookup.setValue("codex-1", forHTTPHeaderField: "OpenAI-Beta")
    guard let (data, response) = try? await session.data(for: lookup),
          (response as? HTTPURLResponse)?.statusCode == 200,
          let obj = object(data) else { return nil }
    return availableResetCredits(obj)
}

func directSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.urlCache = nil
    return URLSession(configuration: config, delegate: DirectOnly(), delegateQueue: nil)
}

func query(_ service: Service) async throws -> Quota {
    if service == .grok { return try await GrokUsage.query() }
    if service == .antigravity { return try await AntigravityUsage.query() }
    guard let endpoint = service.endpoint else { throw QueryError.message("服务未提供查询地址") }
    let (token, account) = try credentials(service)
    var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    if service == .codex {
        request.setValue("codex-cli", forHTTPHeaderField: "User-Agent")
        request.setValue(account, forHTTPHeaderField: "ChatGPT-Account-Id")
    } else if service == .claude { request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta") }
    let session = directSession()
    defer { session.finishTasksAndInvalidate() }
    let usageRequest = request
    async let resets = service == .codex ? queryResetCredits(using: usageRequest, session: session) : nil
    let (data, response) = try await session.data(for: usageRequest)
    guard let http = response as? HTTPURLResponse else { throw QueryError.message("服务未返回有效响应") }
    switch http.statusCode {
    case 200:
        guard let obj = object(data) else { throw QueryError.message("服务返回的数据格式无法识别") }
        var quota = try decodeQuota(service, obj)
        quota.resetCredits = await resets
        return quota
    case 401 where service.supportsProviderKey: throw QueryError.message("\(service.rawValue) API Key 无效，请更新密钥后刷新")
    case 401: throw QueryError.message("登录已过期，请打开 \(service == .claude ? "Claude Code" : "Codex") 更新登录后刷新")
    case 403: throw QueryError.message("服务拒绝查询，请检查账号权限或网络")
    case 429:
        let delay = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 300
        throw QueryError.limited(Date().addingTimeInterval(max(1, delay)))
    default: throw QueryError.message("查询失败（HTTP \(http.statusCode)）")
    }
}
