import CryptoKit
import Foundation
import LocalAuthentication
import Security

enum VaultBiometrics {
    private static let service = "com.bryce.vault.biometric-key"
    private static let account = "default-vault"

    static var isAvailable: Bool {
        let context = LAContext()
        var error: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
    }

    static func save(_ key: SymmetricKey) throws {
        guard let access = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            .biometryCurrentSet,
            nil
        ) else {
            throw VaultError.cryptoFailed
        }

        let data = key.withUnsafeBytes { Data($0) }
        SecItemDelete([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ] as CFDictionary)

        let status = SecItemAdd([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecValueData: data,
            kSecAttrAccessControl: access
        ] as CFDictionary, nil)
        guard status == errSecSuccess else { throw VaultError.cryptoFailed }
    }

    static func load() async throws -> SymmetricKey {
        try await Task.detached {
            let context = LAContext()
            context.localizedReason = "Unlock your encrypted storage"
            var result: CFTypeRef?
            let status = SecItemCopyMatching([
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: service,
                kSecAttrAccount: account,
                kSecReturnData: true,
                kSecMatchLimit: kSecMatchLimitOne,
                kSecUseAuthenticationContext: context
            ] as CFDictionary, &result)
            guard status == errSecSuccess, let data = result as? Data else {
                throw VaultError.biometricUnlockFailed
            }
            return SymmetricKey(data: data)
        }.value
    }

    static func authenticateSession() async -> Bool {
        (try? await load()) != nil
    }

    static func authenticateHiddenFolders() async -> Bool {
        let context = LAContext()
        context.localizedReason = "Show hidden encrypted folders"
        do {
            return try await context.evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: context.localizedReason
            )
        } catch {
            return false
        }
    }

    static func remove() {
        SecItemDelete([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ] as CFDictionary)
    }
}

/// The normal app is not a security boundary. Its master key is kept in the
/// device-only Keychain so Context can decrypt automatically after iOS itself
/// has been unlocked. Face ID remains a separate gate for concealed folders.
enum VaultAutomaticUnlock {
    private static let service = "com.bryce.vault.automatic-key"
    private static let account = "default-vault"

    static func save(_ key: SymmetricKey) throws {
        remove()
        let status = SecItemAdd([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            // The automatic key is available only while iOS itself is unlocked.
            // Existing entries are replaced with this stronger accessibility
            // class after the next successful unlock.
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData: key.withUnsafeBytes { Data($0) }
        ] as CFDictionary, nil)
        guard status == errSecSuccess else { throw VaultError.cryptoFailed }
    }

    static func load() throws -> SymmetricKey {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ] as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            throw VaultError.invalidPassphrase
        }
        return SymmetricKey(data: data)
    }

    static func remove() {
        SecItemDelete([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ] as CFDictionary)
    }
}
