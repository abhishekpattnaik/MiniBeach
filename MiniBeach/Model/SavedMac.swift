import Foundation
import Observation

/// The one Mac this app remembers. The password is never stored here; see
/// `CredentialStore`.
struct SavedMac: Codable, Equatable, Identifiable, Sendable {
    static let defaultPort = 5900

    var id = UUID()
    /// Shown on the Home screen. Defaults to the Bonjour name or the host.
    var name: String
    /// Hostname or IP address, exactly as it should be dialled. Works for a
    /// home address and for an address reachable through a VPN.
    var host: String
    var port: Int = SavedMac.defaultPort
    /// macOS account short name or full name. Not a secret.
    var username: String = ""
    /// True only if the user opted in to saving the password in the Keychain.
    var remembersPassword = false

    var addressDescription: String {
        port == SavedMac.defaultPort ? host : "\(host):\(port)"
    }
}

/// Persists the saved Mac in UserDefaults and keeps the Keychain in step:
/// forgetting the Mac always deletes its saved password.
@MainActor
@Observable
final class MacStore {
    private(set) var mac: SavedMac?

    private let defaults: UserDefaults
    private let credentials: CredentialStore
    private static let key = "savedMac"

    init(defaults: UserDefaults = .standard, credentials: CredentialStore = CredentialStore()) {
        self.defaults = defaults
        self.credentials = credentials
        #if DEBUG
        isOfflineTest = false
        #endif
        if let data = defaults.data(forKey: Self.key) {
            mac = try? JSONDecoder().decode(SavedMac.self, from: data)
        }
    }

    #if DEBUG
    /// Set only by `init(offlineTestMac:password:)`. While it is set the
    /// store lives in memory: UserDefaults and the Keychain are not touched.
    private var offlineTestPassword: String?
    private let isOfflineTest: Bool

    /// The store of offline UI test mode (see `OfflineUITestMode`): a
    /// made-up Mac and a made-up password, held in memory. Nothing is read
    /// from or written to UserDefaults or the Keychain, so the Mac the
    /// owner saved is left exactly as it is.
    init(offlineTestMac: SavedMac, password: String) {
        defaults = .standard            // never used: every method returns first
        credentials = CredentialStore() // never used: every method returns first
        isOfflineTest = true
        offlineTestPassword = password
        mac = offlineTestMac
    }
    #endif

    /// Saves the Mac. `password` is written to the Keychain only when the
    /// Mac is marked as remembering it; otherwise any stored password for it
    /// is removed.
    func save(_ newMac: SavedMac, password: String?) {
        #if DEBUG
        if isOfflineTest {
            if !newMac.remembersPassword {
                offlineTestPassword = nil
            } else if let password {
                offlineTestPassword = password
            }
            mac = newMac
            return
        }
        #endif
        if let old = mac, old.id != newMac.id {
            credentials.deletePassword(for: old.id)
        }
        if newMac.remembersPassword {
            if let password { credentials.savePassword(password, for: newMac.id) }
        } else {
            credentials.deletePassword(for: newMac.id)
        }
        mac = newMac
        if let data = try? JSONEncoder().encode(newMac) {
            defaults.set(data, forKey: Self.key)
        }
    }

    func savedPassword() -> String? {
        guard let mac, mac.remembersPassword else { return nil }
        #if DEBUG
        if isOfflineTest { return offlineTestPassword }
        #endif
        return credentials.password(for: mac.id)
    }

    func forget() {
        #if DEBUG
        if isOfflineTest {
            offlineTestPassword = nil
            mac = nil
            return
        }
        #endif
        if let mac { credentials.deletePassword(for: mac.id) }
        mac = nil
        defaults.removeObject(forKey: Self.key)
    }
}
