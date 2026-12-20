import Foundation
import Security

public protocol SecretStore: Sendable {
    func apiKey() -> String?
    func setAPIKey(_ key: String?)
}

/// Generic-password Keychain item, `kSecAttrService` = service, `kSecAttrAccount` = "apiKey".
public struct KeychainSecretStore: SecretStore {
    public static let defaultService = "io.github.mdoering.ImmichScreenSaver"
    private let service: String
    private let account: String

    public init(service: String = KeychainSecretStore.defaultService) {
        self.init(service: service, account: "apiKey")
    }

    init(service: String, account: String) {
        self.service = service
        self.account = account
    }

    private var identity: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public func apiKey() -> String? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
            let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func setAPIKey(_ key: String?) {
        guard let key else {
            SecItemDelete(identity as CFDictionary)
            return
        }
        let data = Data(key.utf8)
        let status = SecItemUpdate(identity as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = identity
            add[kSecValueData as String] = data
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}

// UserDefaults is documented thread-safe but not annotated Sendable.
public struct DefaultsSecretStore: SecretStore, @unchecked Sendable {
    static let key = "apiKey"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public func apiKey() -> String? {
        defaults.synchronize()
        return defaults.string(forKey: Self.key)
    }

    public func setAPIKey(_ key: String?) {
        if let key {
            defaults.set(key, forKey: Self.key)
        } else {
            defaults.removeObject(forKey: Self.key)
        }
        defaults.synchronize()
    }
}

/// Whether the Keychain accepts writes under `service`: an add, read back and delete of a probe item.
func keychainWorks(service: String) -> Bool {
    let probe = KeychainSecretStore(service: service, account: "probe")
    probe.setAPIKey("probe")
    let ok = probe.apiKey() == "probe"
    probe.setAPIKey(nil)
    return ok
}

/// Decided once per process for the production service.
private let keychainUsable = keychainWorks(service: KeychainSecretStore.defaultService)

/// Keychain when it works in this process, otherwise a UserDefaults fallback.
public func makeSecretStore(defaults: UserDefaults) -> any SecretStore {
    keychainUsable ? KeychainSecretStore() : DefaultsSecretStore(defaults: defaults)
}

/// Same decision for an arbitrary service name (tests use a throwaway one).
func makeSecretStore(defaults: UserDefaults, service: String) -> any SecretStore {
    keychainWorks(service: service) ? KeychainSecretStore(service: service) : DefaultsSecretStore(defaults: defaults)
}
