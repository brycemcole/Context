import CryptoKit
import Foundation
import LocalAuthentication
import Security

enum VaultBiometrics {
    private static let service = "com.bryce.vault.biometric-key"
    private static let account = "default-vault"

    /// True while an in-app Face ID/passcode prompt is on screen. The system
    /// prompt drops the scene to .inactive; the app-switcher privacy curtain
    /// uses this to avoid flashing a full-screen lock page behind the prompt.
    @MainActor static var promptInFlight = false

    @MainActor
    private static func setPromptInFlight(_ value: Bool) {
        promptInFlight = value
    }

    static var isAvailable: Bool {
        let context = LAContext()
        var error: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
    }

    /// The Secure Enclave releases this key only to the currently enrolled
    /// face or finger. Enrolling a new one invalidates it on purpose, so a
    /// thief who learns the device passcode cannot add their own face; the
    /// recovery code restores access after a legitimate re-enrollment.
    static func save(_ key: SymmetricKey) throws {
        guard let access = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            isAvailable ? .biometryCurrentSet : .devicePasscode,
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
        await setPromptInFlight(true)
        defer { Task { await setPromptInFlight(false) } }
        return try await Task.detached {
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
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-ui-testing-hidden-auth") { return true }
        #endif
        let context = LAContext()
        context.localizedReason = "Show hidden encrypted folders"
        await setPromptInFlight(true)
        defer { Task { await setPromptInFlight(false) } }
        do {
            return try await context.evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: context.localizedReason
            )
        } catch {
            VaultPrivacyLog.warning("biometric unlock failed: \(String(describing: type(of: error)))", category: "biometrics")
            return false
        }
    }

    /// Face ID with a device-passcode fallback. Used to authorise actions that
    /// replace the storage PIN itself, where requiring the old PIN would be
    /// circular.
    /// Throws so the caller can explain exactly why authorisation did not
    /// happen; a silent `false` is indistinguishable from a dead button.
    static func authenticateDeviceOwner(reason: String) async throws {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-ui-testing-hidden-auth") { return }
        #endif
        await setPromptInFlight(true)
        defer { Task { await setPromptInFlight(false) } }
        let context = LAContext()
        context.localizedReason = reason
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            throw policyError ?? VaultError.biometricUnlockFailed
        }
        let approved = try await context.evaluatePolicy(
            .deviceOwnerAuthentication,
            localizedReason: reason
        )
        guard approved else { throw VaultError.biometricUnlockFailed }
    }

    static func remove() {
        SecItemDelete([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ] as CFDictionary)
    }
}

/// Holds the master key without a user-presence check so a relaunch opens
/// straight into the library. Removed when "Require Face ID to Open" is on.
enum VaultAutomaticUnlock {
    private static let service = "com.bryce.vault.automatic-key"
    private static let account = "default-vault"

    static func save(_ key: SymmetricKey) throws {
        remove()
        let status = SecItemAdd([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecValueData: key.withUnsafeBytes { Data($0) },
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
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
