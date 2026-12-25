import Foundation
import MonitorKit
import Security

/// The address is a setting, and the token is a password in the Keychain.
final class MacConnectionStore: ConnectionStore {
    private let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.azrapps.sendcopy.monitor",
        kSecAttrAccount as String: "admin-token",
    ]

    var address: String? {
        get { UserDefaults.standard.string(forKey: "relay") }
        set { UserDefaults.standard.set(newValue, forKey: "relay") }
    }

    func token() throws -> String? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        return (result as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    func save(token: String?) throws {
        guard let token else {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
            return
        }
        let value: [String: Any] = [kSecValueData as String: Data(token.utf8)]
        let status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if status != errSecItemNotFound { return try check(status) }
        try check(SecItemAdd(query.merging(value) { $1 } as CFDictionary, nil))
    }

    private func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        throw KeychainError(reason: SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")
    }
}

struct KeychainError: LocalizedError {
    let reason: String
    var errorDescription: String? { "The Keychain does not give the admin token. \(reason)" }
}
