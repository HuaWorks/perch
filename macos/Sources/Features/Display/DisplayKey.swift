import Foundation
import Security
import LocalAuthentication

/// Pairing key storage in the login keychain, next to the provider API keys.
enum DisplayKey {
    private static let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "local.dailytools.quotaboard.display",
        kSecAttrAccount as String: "pairing-key",
    ]

    enum ReadResult: Equatable { case found(Data), missing, unavailable }

    // Existing pairing items live in the file-based login keychain. Its ACL
    // dialogs use the legacy interaction setting; restore it after this read.
    @MainActor static func load(
        interactive: Bool,
        copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching
    ) -> ReadResult {
        var restoreInteraction = false
        if !interactive {
            var allowed = DarwinBoolean(false)
            guard PerchGetLoginInteraction(&allowed) == errSecSuccess else { return .unavailable }
            if allowed.boolValue {
                guard PerchSetLoginInteraction(false) == errSecSuccess else { return .unavailable }
                restoreInteraction = true
            }
        }
        defer { if restoreInteraction { PerchSetLoginInteraction(true) } }
        var query = item
        query[kSecReturnData as String] = true
        if !interactive {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        var result: CFTypeRef?
        let status = copyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess else { return .unavailable }
        guard let data = result as? Data, let hex = String(data: data, encoding: .utf8),
              let key = Data(hex: hex), key.count == 32 else { return .missing }
        return .found(key)
    }

    // Keep writes in the same file-based keychain as existing pairing items.
    // kSecAttrAccessible is an attribute of the data protection keychain.
    static func save(_ hex: String) -> OSStatus {
        let value = [kSecValueData as String: Data(hex.utf8)]
        let updated = SecItemUpdate(item as CFDictionary, value as CFDictionary)
        guard updated == errSecItemNotFound else { return updated }
        let entry = item.merging(value) { _, new in new }
        let added = SecItemAdd(entry as CFDictionary, nil)
        if added == errSecDuplicateItem {
            return SecItemUpdate(item as CFDictionary, value as CFDictionary)
        }
        return added
    }

    static func saveError(_ code: OSStatus) -> String {
        let reason: String
        switch code {
        case errSecUserCanceled: reason = "已取消钥匙串授权"
        case errSecAuthFailed, errSecInteractionNotAllowed:
            reason = "请先解锁登录钥匙串，并允许栖台 Perch 更新配对密钥"
        default: reason = SecCopyErrorMessageString(code, nil) as String? ?? "钥匙串写入失败"
        }
        return "屏幕已配对，密钥尚未保存。\(reason)（\(code)）。请在退出应用前点「恢复同步」重试。"
    }
}

extension Data {
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
