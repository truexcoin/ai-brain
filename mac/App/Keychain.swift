// Keys live in the login Keychain, never in a file or a log: the app's key to a Brain website, or, when
// the app runs the Brain itself, the connector addresses and the optional Anthropic key.
import Foundation
import Security

enum Keychain {
    private static let service = Bundle.main.bundleIdentifier ?? "brain"

    static var token: String? {
        get {
            #if DEBUG
            if let t = ProcessInfo.processInfo.environment["BRAIN_TEST_TOKEN"] { return t }
            #endif
            return get("app-token")
        }
        set { set("app-token", newValue, label: "Brain (this Mac's key)") }
    }

    static func get(_ account: String) -> String? {
        #if DEBUG
        if let t = ProcessInfo.processInfo.environment["BRAIN_TEST_CONNECTOR"] {
            return account.hasPrefix("connector-") ? t : nil
        }
        if TestStore.on { return TestStore.shared.get(account) }
        #endif
        var out: CFTypeRef?
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func set(_ account: String, _ value: String?, label: String? = nil) {
        #if DEBUG
        if ProcessInfo.processInfo.environment["BRAIN_TEST_CONNECTOR"] != nil { return }
        if TestStore.on { return TestStore.shared.set(account, value) }
        #endif
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
        guard let value else { return }
        var add = q
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrLabel as String] = label ?? "Brain (\(account))"
        SecItemAdd(add as CFDictionary, nil)
    }
}

#if DEBUG
/// Test runs with BRAIN_TEST_KEYCHAIN=1 keep every item in memory, so they never read or overwrite the
/// real login Keychain items.
final class TestStore: @unchecked Sendable {
    static let shared = TestStore()
    static var on: Bool { ProcessInfo.processInfo.environment["BRAIN_TEST_KEYCHAIN"] != nil }
    private let lock = NSLock()
    private var items: [String: String] = [:]
    func get(_ k: String) -> String? { lock.withLock { items[k] } }
    func set(_ k: String, _ v: String?) { lock.withLock { items[k] = v } }
}
#endif
