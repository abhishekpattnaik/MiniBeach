import Foundation
import Security

/// Stores the Mac account password in the iOS Keychain, and only when the
/// user has opted in.
///
/// Items are generic passwords in the app's own access group, readable only
/// while the phone is unlocked and never included in backups or synced to
/// other devices (`WhenUnlockedThisDeviceOnly`).
struct CredentialStore: Sendable {
    private let service: String

    init(service: String = "MiniBeach.mac-account-password") {
        self.service = service
    }

    private func baseQuery(for id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
        ]
    }

    @discardableResult
    func savePassword(_ password: String, for id: UUID) -> Bool {
        let data = Data(password.utf8)
        var query = baseQuery(for: id)
        // Replace any existing item so the stored value and its protection
        // class are always the ones written here.
        SecItemDelete(query as CFDictionary)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    func password(for id: UUID) -> String? {
        var query = baseQuery(for: id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    func deletePassword(for id: UUID) -> Bool {
        let status = SecItemDelete(baseQuery(for: id) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
