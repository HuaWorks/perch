import Foundation
import Security
import LocalAuthentication

private func keyItem(_ service: Service) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: "local.dailytools.quotaboard.provider",
     kSecAttrAccount as String: service.rawValue]
}

func saveProviderKey(_ key: String, for service: Service) throws {
    guard service.supportsProviderKey,
          !key.isEmpty, !key.contains(where: { $0.isWhitespace }),
          service != .mimo || key.hasPrefix("tp-") else { throw QueryError.message("请输入有效的官方 API Key") }
    let item = keyItem(service)
    let attributes = [kSecValueData as String: Data(key.utf8)]
    var status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
    if status == errSecItemNotFound {
        var newItem = item
        newItem[kSecValueData as String] = Data(key.utf8)
        newItem[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        status = SecItemAdd(newItem as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw QueryError.message("钥匙串保存失败，请解锁后重试") }
}

func providerKey(_ service: Service, environment: String, prefix: String = "") throws -> String {
    var item = keyItem(service)
    item[kSecReturnData as String] = true
    let context = LAContext()
    context.interactionNotAllowed = true
    item[kSecUseAuthenticationContext as String] = context
    var result: CFTypeRef?
    let status = SecItemCopyMatching(item as CFDictionary, &result)
    if status == errSecSuccess, let data = result as? Data, let key = String(data: data, encoding: .utf8) {
        return key
    }
    guard status == errSecItemNotFound else { throw QueryError.message("请解锁钥匙串或重新设置 API Key") }
    if let key = ProcessInfo.processInfo.environment[environment], !key.isEmpty, key.hasPrefix(prefix) { return key }

    // Harness stores named provider keys as single-line scalars in its top-level refs mapping.
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dsh/.credentials.yaml")
    let name = service == .deepSeek ? "DEEPSEEK_API_KEY" : "XIAOMI_TOKEN_PLAN_CN_API_KEY"
    if service == .zhipu {
        if let contents = try? String(contentsOf: url, encoding: .utf8),
           let key = harnessKey(contents, named: environment) { return key }
        let config = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].flatMap {
            $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
        } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        if let data = try? Data(contentsOf: config.appendingPathComponent("settings.json")) {
            let settings = (try? JSONSerialization.jsonObject(with: data)) as? Object
            if let env = settings?["env"] as? Object, let key = zhipuClaudeKey(env) { return key }
        }
        throw QueryError.message("未识别到智谱 Coding Plan 密钥，可右键卡片设置")
    }
    if let contents = try? String(contentsOf: url, encoding: .utf8), let key = harnessKey(contents, named: name),
       key.hasPrefix(service == .deepSeek ? "sk-" : "tp-") { return key }
    throw QueryError.message("请右键卡片设置 API Key")
}

func harnessKey(_ contents: String, named name: String) -> String? {
    var inRefs = false
    for line in contents.split(whereSeparator: \.isNewline) {
        let text = line.trimmingCharacters(in: .whitespaces)
        if text.isEmpty || text.hasPrefix("#") { continue }
        if line.first?.isWhitespace == false { inRefs = text == "refs:"; continue }
        guard inRefs, text.hasPrefix(name + ":") else { continue }
        let raw = text.dropFirst(name.count + 1).components(separatedBy: " #")[0]
        let key = raw.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        if !key.isEmpty && !key.contains(where: { $0.isWhitespace }) { return key }
    }
    return nil
}

func zhipuClaudeKey(_ env: Object) -> String? {
    guard let address = env["ANTHROPIC_BASE_URL"] as? String,
          let url = URLComponents(string: address),
          url.scheme?.lowercased() == "https", url.host?.lowercased() == "open.bigmodel.cn",
          url.user == nil, url.password == nil, url.port == nil || url.port == 443,
          url.path == "/api/anthropic" || url.path == "/api/anthropic/" else { return nil }
    return ["ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY"].compactMap { env[$0] as? String }
        .first { !$0.isEmpty && !$0.contains(where: { $0.isWhitespace }) }
}
