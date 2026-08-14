import CryptoKit
import Foundation
import Security

/// Stores only a deliberately slowed verifier for the local duress PIN.
/// The duress action never modifies the vault: it removes this installation's
/// pointer to the vault and leaves the encrypted files recoverable.
enum VaultDuressPIN {
    private static let service = "com.bryce.vault.duress-pin"
    private static let account = "local-installation"
    private static let rounds = 100_000

    static var isConfigured: Bool { loadRecord() != nil }

    static func save(_ pin: String) throws {
        let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        let record = salt + digest(pin, salt: salt)
        remove()
        let status = SecItemAdd([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData: record
        ] as CFDictionary, nil)
        guard status == errSecSuccess else { throw VaultError.cryptoFailed }
    }

    static func matches(_ pin: String) -> Bool {
        guard let record = loadRecord(), record.count == 48 else { return false }
        let salt = record.prefix(16)
        return Data(record.suffix(32)) == digest(pin, salt: Data(salt))
    }

    static func remove() {
        SecItemDelete([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ] as CFDictionary)
    }

    private static func loadRecord() -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ] as CFDictionary, &result)
        return status == errSecSuccess ? result as? Data : nil
    }

    private static func digest(_ pin: String, salt: Data) -> Data {
        var value = Data(SHA256.hash(data: salt + Data(pin.utf8)))
        for _ in 1..<rounds {
            value = Data(SHA256.hash(data: value + salt))
        }
        return value
    }
}
