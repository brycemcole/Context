import Foundation
import Security

enum SMBMountStore {
    struct MediaMetadataRecord: Codable {
        var metadata: SMBMediaMetadata
        var byteCount: Int64
        var modifiedAt: Date?
    }

    private static let defaultsKey = "context.smb.mounts.v1"
    private static let mediaMetadataDefaultsKey = "context.smb.media-metadata.v1"
    private static let keychainService = "com.bryce.vault.smb-credentials"

    static func load(defaults: UserDefaults = .standard) -> [SMBMount] {
        guard let data = defaults.data(forKey: defaultsKey),
              let mounts = try? JSONDecoder().decode([SMBMount].self, from: data) else { return [] }
        return mounts.sorted { $0.createdAt < $1.createdAt }
    }

    static func save(_ mounts: [SMBMount], defaults: UserDefaults = .standard) throws {
        defaults.set(try JSONEncoder().encode(mounts), forKey: defaultsKey)
    }

    static func savePassword(_ password: String, for mountID: UUID) throws {
        let account = mountID.uuidString
        let data = Data(password.utf8)
        SecItemDelete(query(account: account) as CFDictionary)
        let status = SecItemAdd([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
            kSecAttrAccount: account,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData: data
        ] as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static func password(for mountID: UUID) throws -> String {
        var result: CFTypeRef?
        var request = query(account: mountID.uuidString)
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let password = String(data: data, encoding: .utf8) else { throw SMBMountError.missingCredentials }
        return password
    }

    static func removePassword(for mountID: UUID) {
        SecItemDelete(query(account: mountID.uuidString) as CFDictionary)
    }

    static func loadMediaMetadata(defaults: UserDefaults = .standard) -> [String: MediaMetadataRecord] {
        guard let data = defaults.data(forKey: mediaMetadataDefaultsKey),
              let records = try? JSONDecoder().decode([String: MediaMetadataRecord].self, from: data) else { return [:] }
        return records
    }

    static func saveMediaMetadata(_ records: [String: MediaMetadataRecord], defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: mediaMetadataDefaultsKey)
    }

    private static func query(account: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
            kSecAttrAccount: account
        ]
    }
}
