import CryptoKit
import Foundation
import LocalAuthentication

struct VaultShareDestination: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let iconName: String
    let parentID: UUID?
    let isHidden: Bool
    let sortIndex: Int?
}

struct VaultShareDestinationCatalog: Codable, Equatable, Sendable {
    let updatedAt: Date
    let destinations: [VaultShareDestination]
}

enum VaultShareDestinationStore {
    private static let fileName = "ShareDestinations.vault"
    private static let keyFileName = ".ShareDestinations.key"
    private static let authenticatedData = Data("Context share destinations v1".utf8)

    static func save(_ destinations: [VaultShareDestination]) throws {
        let catalog = VaultShareDestinationCatalog(updatedAt: Date(), destinations: destinations)
        let encoded = try JSONEncoder().encode(catalog)
        let sealed = try AES.GCM.seal(encoded, using: catalogKey(), authenticating: authenticatedData)
        guard let combined = sealed.combined else { throw CocoaError(.fileWriteUnknown) }
        try combined.write(to: catalogURL(), options: [.atomic, .completeFileProtectionUnlessOpen])
    }

    static func load() throws -> VaultShareDestinationCatalog {
        let encrypted = try Data(contentsOf: catalogURL())
        let sealed = try AES.GCM.SealedBox(combined: encrypted)
        let decoded = try AES.GCM.open(sealed, using: catalogKey(), authenticating: authenticatedData)
        return try JSONDecoder().decode(VaultShareDestinationCatalog.self, from: decoded)
    }

    static func authenticateHiddenDestinations() async -> Bool {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-ui-testing-hidden-auth") { return true }
        #endif
        let context = LAContext()
        context.localizedReason = "Show hidden Context folders"
        do {
            return try await context.evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: context.localizedReason
            )
        } catch {
            VaultPrivacyLog.warning(
                "share destination authentication failed: \(String(describing: type(of: error)))",
                category: "share-extension"
            )
            return false
        }
    }

    private static func catalogURL() throws -> URL {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: VaultShareInbox.appGroupIdentifier
        ) else { throw CocoaError(.fileNoSuchFile) }
        return container.appendingPathComponent(fileName)
    }

    private static func catalogKey() throws -> SymmetricKey {
        let url = try catalogURL().deletingLastPathComponent().appendingPathComponent(keyFileName)
        if let data = try? Data(contentsOf: url), data.count == 32 {
            return SymmetricKey(data: data)
        }
        let key = SymmetricKey(size: .bits256)
        try key.withUnsafeBytes { Data($0) }.write(
            to: url,
            options: [.atomic, .completeFileProtectionUnlessOpen]
        )
        return key
    }
}
