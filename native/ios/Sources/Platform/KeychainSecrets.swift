#if os(iOS)
import Foundation
import Security
import Session

/// Secrets in the Keychain. They never leave this phone, also not in a backup, and they can be read
/// in the background after the user has unlocked the phone once.
public struct KeychainSecrets: SecretStore {
    private let service: String

    public init(service: String = "com.azrapps.sendcopy") { self.service = service }

    public func read(_ name: String) throws -> Data? {
        var query = query(name)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        // Only this answer means that there is no secret. After any other one a new secret could replace the old one.
        if status == errSecItemNotFound { return nil }
        try check(status)
        return result as? Data
    }

    public func write(_ name: String, _ value: Data) throws {
        let values: [String: Any] = [kSecValueData as String: value, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(query(name) as CFDictionary, values as CFDictionary)
        if status != errSecItemNotFound { return try check(status) }
        try check(SecItemAdd(query(name).merging(values) { $1 } as CFDictionary, nil))
    }

    public func remove(_ name: String) throws { try delete(query(name)) }
    public func removeAll() throws { try delete(query(nil)) }

    private func delete(_ query: [String: Any]) throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func query(_ name: String?) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        if let name { query[kSecAttrAccount as String] = name }
        return query
    }

    private func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        throw SessionError("The Keychain does not answer (\(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")).")
    }
}
#endif
