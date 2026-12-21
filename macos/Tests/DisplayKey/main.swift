import Foundation
import Security
import LocalAuthentication

// Stub just the item lookup. Never read, update, or remove a real pairing.
func interactionAllowed() -> Bool {
    var allowed = DarwinBoolean(false)
    precondition(PerchGetLoginInteraction(&allowed) == errSecSuccess)
    return allowed.boolValue
}

@MainActor func checkPairingReads() {
    let original = interactionAllowed()
    defer { precondition(PerchSetLoginInteraction(original) == errSecSuccess) }
    let key = Data(repeating: 0xab, count: 32)
    let stored = Data(String(repeating: "ab", count: 32).utf8)
    for allowed in [true, false] {
        precondition(PerchSetLoginInteraction(allowed) == errSecSuccess)
        for interactive in [false, true] {
            let cases: [(OSStatus, Data?, DisplayKey.ReadResult)] = [
                (errSecSuccess, stored, .found(key)),
                (errSecInteractionNotAllowed, nil, .unavailable),
                (errSecAuthFailed, nil, .unavailable),
                (errSecUserCanceled, nil, .unavailable),
                (errSecItemNotFound, nil, .missing),
                (errSecSuccess, Data("ab".utf8), .missing),
            ]
            for (status, data, expected) in cases {
                var called = false
                let actual = DisplayKey.load(interactive: interactive) { query, result in
                    called = true
                    precondition(interactionAllowed() == (interactive && allowed))
                    let q = query as NSDictionary
                    precondition(q[kSecClass] as? String == kSecClassGenericPassword as String)
                    precondition(q[kSecAttrService] as? String == "local.dailytools.quotaboard.display")
                    precondition(q[kSecAttrAccount] as? String == "pairing-key")
                    precondition(q[kSecUseDataProtectionKeychain] == nil && q[kSecAttrSynchronizable] == nil)
                    precondition(q[kSecReturnData] as? Bool == true)
                    let context = q[kSecUseAuthenticationContext] as? LAContext
                    precondition(interactive ? context == nil : context?.interactionNotAllowed == true)
                    result?.pointee = data as NSData?
                    return status
                }
                precondition(called && actual == expected && interactionAllowed() == allowed)
            }
        }
    }
}

MainActor.assumeIsolated { checkPairingReads() }
print("Display pairing lookup and prompt restoration passed.")
