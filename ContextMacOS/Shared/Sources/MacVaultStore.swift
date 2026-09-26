import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// macOS companion for the Context vault on-disk format.
///
/// The iOS app stores:
///   vault.config.json   - plaintext config (KDF + wrapped master key)
///   manifest.vault      - encrypted JSON manifest of folders + entries
///   .manifest.pending   - encrypted journal written before the manifest
///   objects/<id>.vaultblob  - AES-GCM encrypted file bodies
///   objects/<id>.thumb.vaultblob - small encrypted thumbnails
///
/// This mirror implements the same read/write conventions using the same
/// VaultCrypto and VaultModels, so a folder created or edited on the Mac can
/// be opened back in the iPhone app and vice versa.
enum MacVaultStore {
    enum UnlockError: LocalizedError {
        case manifest(String)

        var errorDescription: String? {
            switch self {
            case .manifest(let detail):
                "Your PIN unlocked the vault key, but its file index could not be opened. Let iCloud finish syncing, then try again. \(detail)"
            }
        }
    }

    static let objectsDirectoryName = "objects"
    static let manifestJournalName = ".manifest.pending"

    private static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return enc
    }()

    private static let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()

    // MARK: - Vault lifecycle

    static func vaultExists(in folderURL: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: folderURL.appendingPathComponent(VaultConfig.fileName).path
        )
    }

    static func createVault(in folderURL: URL, passphrase: String) throws -> VaultManifest {
        try validatePassphrase(passphrase)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        var config = try VaultCrypto.makeConfig()
        let wrappingKey = try VaultCrypto.deriveKey(passphrase: passphrase, config: config)
        let key = try VaultCrypto.makeMasterKey()
        config.wrappedMasterKeyBase64 = try VaultCrypto.wrapMasterKey(
            key,
            using: wrappingKey,
            purpose: "master-key:\(config.vaultId.uuidString)"
        )
        let manifest = VaultManifest.empty
        try ensureVaultDirectories(in: folderURL)
        try writeConfig(config, in: folderURL)
        try writeManifest(manifest, in: folderURL, key: key)
        return manifest
    }

    static func unlockVault(in folderURL: URL, passphrase: String) throws -> (VaultConfig, SymmetricKey, VaultManifest) {
        let configURL = folderURL.appendingPathComponent(VaultConfig.fileName)
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            throw VaultError.missingVault
        }
        let config = try decoder.decode(VaultConfig.self, from: Data(contentsOf: configURL))
        let masterKey: SymmetricKey
        let unlockedWithPassphrase: Bool
        if let wrapped = config.wrappedMasterKeyBase64,
           let key = try? VaultCrypto.unwrapMasterKey(
               wrapped,
               using: VaultCrypto.deriveKey(passphrase: passphrase, config: config),
               purpose: "master-key:\(config.vaultId.uuidString)"
           ) {
            masterKey = key
            unlockedWithPassphrase = true
        } else if config.recoveryWrappedMasterKeyBase64 != nil {
            // Vaults whose PIN was retired on the iPhone open here with the recovery code.
            masterKey = try VaultCrypto.recoverMasterKey(recoveryCode: passphrase, config: config)
            unlockedWithPassphrase = false
        } else if config.wrappedMasterKeyBase64 == nil, config.version <= 1 {
            masterKey = try VaultCrypto.deriveKey(passphrase: passphrase, config: config) // version-1 compatibility
            unlockedWithPassphrase = true
        } else {
            throw VaultError.invalidPassphrase
        }
        let manifest: VaultManifest
        do {
            manifest = try readManifest(in: folderURL, key: masterKey)
        } catch {
            throw UnlockError.manifest(error.localizedDescription)
        }
        guard unlockedWithPassphrase else { return (config, masterKey, manifest) }
        let upgraded = (try? upgradedKeyWrappingConfig(
            from: config,
            passphrase: passphrase,
            masterKey: masterKey,
            in: folderURL
        )) ?? config
        return (upgraded, masterKey, manifest)
    }

    /// Unlocks a vault that is immediately present in the chosen folder. Used
    /// by the app so folder selection and unlock are one step.
    static func unlockVault(
        in folderURL: URL,
        key: SymmetricKey
    ) throws -> (VaultConfig, SymmetricKey, VaultManifest) {
        let configURL = folderURL.appendingPathComponent(VaultConfig.fileName)
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            throw VaultError.missingVault
        }
        let config = try decoder.decode(VaultConfig.self, from: Data(contentsOf: configURL))
        return (config, key, try readManifest(in: folderURL, key: key))
    }

    /// Re-reads only the manifest, for an already unlocked vault. This lets the
    /// Mac app pick up items added by iCloud sync without re-entering the
    /// passphrase.
    static func reloadManifest(
        in folderURL: URL,
        key: SymmetricKey
    ) throws -> VaultManifest {
        try readManifest(in: folderURL, key: key)
    }

    // MARK: - Import

    /// Imports one local file into the vault using the same streaming encrypted
    /// blob format the iPhone app writes, and commits a compatible manifest
    /// entry. Returns the updated manifest.
    static func importFile(
        at sourceURL: URL,
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest,
        destinationFolderID: UUID? = nil,
        originalName: String? = nil
    ) throws -> VaultManifest {
        guard !sourceURL.hasDirectoryPath else { throw VaultError.unreadableFile(sourceURL) }
        let values = try sourceURL.resourceValues(forKeys: [.contentTypeKey, .fileSizeKey])
        let importedName = sanitizedFileName(originalName ?? sourceURL.lastPathComponent)
        let type = values.contentType
            ?? UTType(filenameExtension: sourceURL.pathExtension)
            ?? .data
        let plainSize = Int64(values.fileSize ?? 0)
        let contentHash = try VaultCrypto.sha256File(at: sourceURL)

        try ensureVaultDirectories(in: folderURL)
        let id = UUID()
        let blobName = "\(id.uuidString).vaultblob"
        var manifest = currentManifest
        let blobURL = objectsURL(in: folderURL).appendingPathComponent(blobName)
        var thumbnailBlobName: String?
        var thumbnailURL: URL?

        do {
            let encryptedSize = try VaultCrypto.encryptFile(
                at: sourceURL,
                to: blobURL,
                key: key,
                purpose: "blob:\(id.uuidString)"
            )

            if let thumbnail = thumbnailData(forFile: sourceURL, type: type) {
                let name = "\(id.uuidString).thumb.vaultblob"
                let encryptedThumbnail = try VaultCrypto.encryptBlob(
                    thumbnail,
                    key: key,
                    purpose: "thumb:\(id.uuidString)",
                    attemptCompression: false
                )
                let url = objectsURL(in: folderURL).appendingPathComponent(name)
                try encryptedThumbnail.write(to: url, options: [.atomic])
                thumbnailBlobName = name
                thumbnailURL = url
            }

            manifest.entries.insert(
                VaultEntry(
                    id: id,
                    originalName: importedName,
                    contentTypeIdentifier: type.identifier,
                    importedAt: Date(),
                    plainByteCount: plainSize,
                    encryptedByteCount: encryptedSize,
                    blobName: blobName,
                    kind: kind(for: type, fileName: importedName),
                    folderID: destinationFolderID,
                    deletedAt: nil,
                    contentHash: contentHash,
                    thumbnailBlobName: thumbnailBlobName
                ),
                at: 0
            )
            manifest.updatedAt = Date()
            try writeManifest(manifest, in: folderURL, key: key)
            return manifest
        } catch {
            try? FileManager.default.removeItem(at: blobURL)
            if let thumbnailURL { try? FileManager.default.removeItem(at: thumbnailURL) }
            throw error
        }
    }

    // MARK: - Export / preview

    /// Decrypts a stored blob to a plaintext file on disk, reading either the
    /// streaming or inline format based on the stored magic bytes.
    static func decryptToFile(
        entry: VaultEntry,
        in folderURL: URL,
        key: SymmetricKey,
        to destinationURL: URL
    ) throws {
        let source = knownBlobURL(entry: entry, in: folderURL)
        if VaultCrypto.isStreamingBlob(at: source) {
            try VaultCrypto.decryptFile(
                at: source,
                to: destinationURL,
                key: key,
                purpose: "blob:\(entry.id.uuidString)"
            )
        } else {
            let encrypted = try Data(contentsOf: source)
            let plaintext = try VaultCrypto.decryptBlob(
                encrypted,
                key: key,
                purpose: "blob:\(entry.id.uuidString)"
            )
            try plaintext.write(to: destinationURL, options: [.atomic])
        }
    }

    /// Returns the decrypted thumbnail bytes for an entry, if one exists.
    static func thumbnailData(
        for entry: VaultEntry,
        in folderURL: URL,
        key: SymmetricKey
    ) -> Data? {
        guard let name = entry.thumbnailBlobName else { return nil }
        let url = objectsURL(in: folderURL).appendingPathComponent(name)
        guard let encrypted = try? Data(contentsOf: url) else { return nil }
        return try? VaultCrypto.decryptBlob(encrypted, key: key, purpose: "thumb:\(entry.id.uuidString)")
    }

    // MARK: - Manifest serialization (mirrors iOS write/read behavior)

    private static func readManifest(in folderURL: URL, key: SymmetricKey) throws -> VaultManifest {
        let manifestURL = folderURL.appendingPathComponent(VaultManifest.fileName)
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw VaultError.missingVault
        }
        let encrypted = try Data(contentsOf: manifestURL)
        let data = try VaultCrypto.decrypt(encrypted, key: key, purpose: "manifest")
        var candidates = [try decoder.decode(VaultManifest.self, from: data)]

        let journalURL = folderURL.appendingPathComponent(manifestJournalName)
        if let journalData = try? Data(contentsOf: journalURL),
           let decrypted = try? VaultCrypto.decrypt(journalData, key: key, purpose: "manifest"),
           let journal = try? decoder.decode(VaultManifest.self, from: decrypted) {
            candidates.append(journal)
        }

        let merged = mergeManifests(candidates)
        if candidates.count > 1 {
            try writeManifest(merged, in: folderURL, key: key)
        }
        return merged
    }

    private static func writeManifest(_ manifest: VaultManifest, in folderURL: URL, key: SymmetricKey) throws {
        let data = try encoder.encode(manifest)
        let encrypted = try VaultCrypto.encrypt(data, key: key, purpose: "manifest")
        let journalURL = folderURL.appendingPathComponent(manifestJournalName)
        try encrypted.write(to: journalURL, options: [.atomic])
        try encrypted.write(
            to: folderURL.appendingPathComponent(VaultManifest.fileName),
            options: [.atomic]
        )
        try? FileManager.default.removeItem(at: journalURL)
    }

    private static func writeConfig(_ config: VaultConfig, in folderURL: URL) throws {
        try encoder.encode(config).write(
            to: folderURL.appendingPathComponent(VaultConfig.fileName),
            options: [.atomic]
        )
    }

    private static func upgradeConfigIfNeeded(
        from existing: VaultConfig,
        passphrase: String,
        masterKey: SymmetricKey,
        in folderURL: URL
    ) throws -> VaultConfig {
        let saltBytes = Data(base64Encoded: existing.kdf.saltBase64)?.count ?? 0
        let needsUpgrade = existing.version < 3
            || existing.keyWrappingVersion != 2
            || existing.kdf.algorithm != VaultCrypto.currentKDFAlgorithm
            || existing.kdf.iterations < VaultCrypto.currentIterations
            || saltBytes < 32
            || existing.wrappedMasterKeyBase64 == nil
        guard needsUpgrade else { return existing }

        var upgraded = existing
        upgraded.version = 3
        upgraded.keyWrappingVersion = 2
        upgraded.kdf = try VaultCrypto.makeKDFConfig()
        let wrappingKey = try VaultCrypto.deriveKey(passphrase: passphrase, kdf: upgraded.kdf)
        upgraded.wrappedMasterKeyBase64 = try VaultCrypto.wrapMasterKey(
            masterKey,
            using: wrappingKey,
            purpose: "master-key:\(upgraded.vaultId.uuidString)"
        )
        try writeConfig(upgraded, in: folderURL)
        return upgraded
    }

    private static func upgradedKeyWrappingConfig(
        from existing: VaultConfig,
        passphrase: String,
        masterKey: SymmetricKey,
        in folderURL: URL
    ) throws -> VaultConfig {
        try upgradeConfigIfNeeded(
            from: existing,
            passphrase: passphrase,
            masterKey: masterKey,
            in: folderURL
        )
    }

    private static func mergeManifests(_ manifests: [VaultManifest]) -> VaultManifest {
        guard !manifests.isEmpty else { return .empty }
        let ordered = manifests.sorted { $0.updatedAt < $1.updatedAt }
        var entries: [UUID: VaultEntry] = [:]
        var folders: [UUID: VaultFolder] = [:]
        var purgedEntryIDs = Set<UUID>()
        var deletedFolderIDs = Set<UUID>()
        for manifest in ordered {
            purgedEntryIDs.formUnion(manifest.purgedEntryIDs ?? [])
            deletedFolderIDs.formUnion(manifest.deletedFolderIDs ?? [])
            for entry in manifest.entries { entries[entry.id] = entry }
            for folder in manifest.folders ?? [] { folders[folder.id] = folder }
        }
        for id in purgedEntryIDs { entries[id] = nil }
        for id in deletedFolderIDs { folders[id] = nil }
        let newest = ordered[ordered.count - 1]
        return VaultManifest(
            version: ordered.map { $0.version }.max() ?? newest.version,
            updatedAt: newest.updatedAt,
            entries: entries.values.sorted { $0.importedAt > $1.importedAt },
            folders: folders.values.sorted { $0.createdAt < $1.createdAt },
            purgedEntryIDs: Array(purgedEntryIDs),
            deletedFolderIDs: Array(deletedFolderIDs)
        )
    }

    // MARK: - Helpers

    static func kind(for contentType: UTType) -> VaultItemKind {
        if contentType.conforms(to: .url) { return .link }
        if contentType.conforms(to: .image) { return .photo }
        if contentType.conforms(to: .movie) || contentType.conforms(to: .video) { return .video }
        if contentType.conforms(to: .audio) { return .audio }
        if contentType.conforms(to: .text) || contentType.conforms(to: .pdf) || contentType.conforms(to: .content) {
            return .document
        }
        return .other
    }

    static func kind(for contentType: UTType, fileName: String) -> VaultItemKind {
        switch URL(fileURLWithPath: fileName).pathExtension.lowercased() {
        case "cbz": return .comic
        case "epub": return .ebook
        default: return kind(for: contentType)
        }
    }

    static func sanitizedFileName(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\")
            .union(.newlines)
            .union(.controlCharacters)
        let components = name.components(separatedBy: invalid).filter { !$0.isEmpty }
        let cleanName = components.joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleanName.isEmpty ? "Imported File" : cleanName
    }

    private static func validatePassphrase(_ passphrase: String) throws {
        guard passphrase.count >= 12 else { throw VaultError.weakPassphrase }
    }

    private static func ensureVaultDirectories(in folderURL: URL) throws {
        try FileManager.default.createDirectory(
            at: objectsURL(in: folderURL),
            withIntermediateDirectories: true
        )
    }

    private static func objectsURL(in folderURL: URL) -> URL {
        folderURL.appendingPathComponent(objectsDirectoryName, isDirectory: true)
    }

    private static func knownBlobURL(entry: VaultEntry, in folderURL: URL) -> URL {
        objectsURL(in: folderURL).appendingPathComponent(entry.blobName)
    }

    private static func thumbnailData(forFile url: URL, type: UTType) -> Data? {
        if type.conforms(to: .image) {
            return macThumbnailJPEGData(at: url)
        }
        if type.conforms(to: .pdf) {
            return macPdfThumbnailData(url: url)
        }
        return nil
    }
}
