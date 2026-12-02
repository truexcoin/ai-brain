// The app's own key to the Brain lives in the login Keychain, never in a file or a log.
import Foundation
import Security

enum Keychain {
    private static let service = Bundle.main.bundleIdentifier ?? "brain"
    private static let account = "app-token"

    static var token: String? {
        get {
            #if DEBUG
            if let t = ProcessInfo.processInfo.environment["BRAIN_TEST_TOKEN"] { return t }
            #endif
            var out: CFTypeRef?
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
            return String(data: d, encoding: .utf8)
        }
        set {
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
            SecItemDelete(q as CFDictionary)
            guard let newValue else { return }
            var add = q
            add[kSecValueData as String] = Data(newValue.utf8)
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecAttrLabel as String] = "Brain (this Mac's key)"
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}
