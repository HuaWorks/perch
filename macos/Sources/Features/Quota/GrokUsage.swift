import Foundation

enum GrokUsage {
    private static let invalid = QueryError.message("Grok 未返回可识别的订阅额度")
    private static let login = QueryError.message("请先运行 grok login 登录 Grok，再刷新看板")

    static func query() async throws -> Quota {
        try await Task.detached(priority: .utility) {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let grokHome = home.appendingPathComponent(".grok")
            let paths = [grokHome.appendingPathComponent("bin/grok").path,
                         home.appendingPathComponent(".local/bin/grok").path,
                         "/opt/homebrew/bin/grok", "/usr/local/bin/grok"]
            guard let path = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
                throw QueryError.message("请先安装 xAI 官方 Grok CLI，并运行 grok login")
            }
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["agent", "stdio"]
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            // Only initialize ACP and read billing. No conversation or model request is created.
            let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: timeout)
            defer {
                timeout.cancel()
                try? input.fileHandleForWriting.close()
                if process.isRunning { process.terminate() }
            }
            let descriptor = dup(output.fileHandleForReading.fileDescriptor)
            guard descriptor >= 0 else { throw invalid }
            guard let stream = fdopen(descriptor, "r") else { close(descriptor); throw invalid }
            defer { fclose(stream) }
            func rpc(_ id: Int, _ method: String, _ params: Object) throws -> Object {
                let request: Object = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
                var bytes = try JSONSerialization.data(withJSONObject: request, options: [.withoutEscapingSlashes])
                bytes.append(10)
                try input.fileHandleForWriting.write(contentsOf: bytes)
                var line: UnsafeMutablePointer<CChar>?
                var size = 0
                defer { free(line) }
                while true {
                    let n = getline(&line, &size, stream)
                    guard n > 0, let line else { throw QueryError.message("Grok CLI 查询中断或超时，请稍后刷新") }
                    guard let obj = try? JSONSerialization.jsonObject(with: Data(bytes: line, count: n)) as? Object,
                          obj["id"] as? Int == id else { continue }
                    if let error = obj["error"] as? Object {
                        if error["code"] as? Int == -32601 { throw QueryError.message("请更新 Grok CLI 以读取订阅额度") }
                        let reason = [error["message"], error["data"]].compactMap { $0 as? String }
                            .joined(separator: " ").lowercased()
                        if ["error sending request", "connection refused", "connect tunnel failed", "timed out"].contains(where: reason.contains) {
                            throw QueryError.message("无法连接 Grok 额度服务，请检查网络或代理后刷新")
                        }
                        if ["auth", "sign in", "login", "credentials", "401"].contains(where: reason.contains) { throw login }
                        throw QueryError.message("Grok CLI 查询订阅额度失败，请稍后刷新")
                    }
                    guard let result = obj["result"] as? Object else { throw invalid }
                    return result
                }
            }
            _ = try rpc(1, "initialize", ["protocolVersion": 1, "clientCapabilities": [:],
                                          "clientInfo": ["name": "DailyTools", "version": "1"]])
            return try decode(rpc(2, "_x.ai/billing", [:]))
        }.value
    }

    private static func number(_ value: Any) throws -> Double {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite else { throw invalid }
        return n.doubleValue
    }

    // The billing API encodes cents as { "val": n }; protobuf omits val for zero.
    private static func cents(_ value: Any?) throws -> Double? {
        guard let value, !(value is NSNull) else { return nil }
        guard let amount = value as? Object else { throw invalid }
        return try number(amount["val"] ?? 0)
    }

    static func decode(_ response: Object) throws -> Quota {
        guard let config = response["config"] as? Object else { throw invalid }
        let period = config["currentPeriod"] as? Object
        let label: String
        switch period?["type"] as? String {
        case "USAGE_PERIOD_TYPE_WEEKLY": label = "每周"
        case "USAGE_PERIOD_TYPE_MONTHLY": label = "每月"
        default: label = "订阅额度"
        }
        let reset = isoDate(period?["end"]) ?? isoDate(config["billingPeriodEnd"])
        let used: Double
        if let percent = config["creditUsagePercent"], !(percent is NSNull) {
            used = try number(percent)
        } else {
            let limit = try cents(config["monthlyLimit"])
            let spent = try cents(config["used"]) ?? 0
            if let limit, limit > 0 {
                used = spent / limit * 100
            } else if label != "订阅额度", reset != nil, spent == 0, limit == nil {
                // A current credits window at zero usage can omit all usage scalars.
                used = 0
            } else {
                throw invalid
            }
        }
        guard let window = QuotaWindow(label, used: min(100, max(0, used)), reset: reset,
                                       showUnusedReset: true) else { throw invalid }
        return Quota(windows: [window], credit: nil)
    }
}
