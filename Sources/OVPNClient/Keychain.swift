import Foundation
import Security

/// Stores VPN passwords in the login keychain, keyed by profile id.
///
/// Passwords never go to the profile file on disk; the app reads them back only when it is
/// about to answer OpenVPN's credentials prompt.
enum Keychain {
    private static let service = "com.ovpnclient.app"

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func setPassword(_ password: String?, account: String) {
        guard let password, !password.isEmpty else {
            removePassword(account: account)
            return
        }

        let data = Data(password.utf8)
        let query = baseQuery(account: account)
        let status = SecItemCopyMatching(query as CFDictionary, nil)

        if status == errSecSuccess {
            SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        } else {
            var attributes = query
            attributes[kSecValueData as String] = data
            attributes[kSecAttrLabel as String] = "OVPN Client"
            SecItemAdd(attributes as CFDictionary, nil)
        }
    }

    static func password(account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func removePassword(account: String) {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
    }
}
