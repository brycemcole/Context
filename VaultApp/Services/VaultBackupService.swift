import CryptoKit
import Foundation

/// Portable, passphrase-protected backups of the whole vault.
///
/// Until now iCloud was the only way content left the device, which means a
/// lost phone plus a lost iCloud account is a total loss. A backup archive is
/// a single `.contextbackup` file that can live anywhere — another Mac, an
/// external drive, another cloud — while staying encrypted with a passphrase
/// the user chooses independently of their storage PIN.
///
/// Format (all values big-endian):
///   magic "CTXBK1" | 2-byte header length | header JSON | payload
/// The header carries the KDF parameters needed to derive the archive key. The
/// payload is a sealed archive of the manifest plus every referenced blob,
/// re-encrypted under the archive key so the vault's own master key never
/// leaves the device.
enum VaultBackupService {
    static let fileExtension = "contextbackup"
    private static let magic = Data("CTXBK1".utf8)
    private static let purpose = "context-backup"

    struct Header: Codable, Sendable {
        var version: Int
        var createdAt: Date
        var entryCount: Int
        var kdf: KDFConfig
    }

    struct ArchiveContents: Codable, Sendable {
        var manifest: VaultManifest
        /// Blob name to plaintext bytes, base64 encoded by `JSONEncoder`.
        var objects: [String: Data]
        /// Entry ID to decrypted display derivative. Optional keeps version-one
        /// archives made before thumbnail preservation fully readable.
        var thumbnails: [String: Data]? = nil
    }

    struct Progress: Sendable {
        var completed: Int
        var total: Int
    }

    enum BackupError: LocalizedError {
        case invalidArchive
        case unsupportedVersion
        case wrongPassphrase
        case weakPassphrase
        case unreadableEntry(String)
        case incompleteArchive

        var errorDescription: String? {
            switch self {
            case .invalidArchive: "This file is not a Context backup."
            case .unsupportedVersion: "This backup was made by a newer version of Context."
            case .wrongPassphrase: "That passphrase does not unlock this backup, or the file is damaged."
            case .weakPassphrase: "Use a backup passphrase of at least 8 characters."
            case .unreadableEntry(let name): "Could not read \(name). The backup was not created."
            case .incompleteArchive: "This Context backup is incomplete or damaged."
            }
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// Writes an encrypted archive of every active entry to `destination`.
    static func exportArchive(
        manifest: VaultManifest,
        folderURL: URL,
        key: SymmetricKey,
        passphrase: String,
        to destination: URL,
        progress: (@Sendable (Progress) -> Void)? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) throws {
        guard passphrase.count >= 8 else { throw BackupError.weakPassphrase }

        let entries = manifest.entries.filter { $0.deletedAt == nil && !$0.ephemeralDuplicate }
        var objects: [String: Data] = [:]
        var thumbnails: [String: Data] = [:]
        var exported: [VaultEntry] = []

        for (offset, entry) in entries.enumerated() {
            if isCancelled?() == true || Task.isCancelled { throw CancellationError() }
            progress?(Progress(completed: offset, total: entries.count))
            let data: Data
            do {
                data = try VaultStore.decryptEntry(entry, folderURL: folderURL, key: key)
            } catch {
                // A successful backup must be a complete recovery point. Never
                // hide an unreadable object by silently producing a partial file.
                throw BackupError.unreadableEntry(entry.originalName)
            }
            if entry.thumbnailBlobName != nil {
                do {
                    guard let thumbnailURL = try VaultStore.decryptedThumbnailURL(
                        for: entry,
                        folderURL: folderURL,
                        key: key
                    ) else {
                        throw BackupError.unreadableEntry(entry.originalName)
                    }
                    thumbnails[entry.id.uuidString] = try Data(contentsOf: thumbnailURL)
                } catch let error as BackupError {
                    throw error
                } catch {
                    throw BackupError.unreadableEntry(entry.originalName)
                }
            }
            objects[entry.blobName] = data
            exported.append(entry)
        }
        progress?(Progress(completed: entries.count, total: entries.count))
        if isCancelled?() == true || Task.isCancelled { throw CancellationError() }

        var archivedManifest = manifest
        archivedManifest.entries = exported
        let exportedEntryIDs = Set(exported.map(\.id))
        archivedManifest.folders = archivedManifest.folders?.map { folder in
            var archived = folder
            if archived.coverEntryID.map(exportedEntryIDs.contains) == false {
                archived.coverEntryID = nil
            }
            return archived
        }
        let contents = ArchiveContents(
            manifest: archivedManifest,
            objects: objects,
            thumbnails: thumbnails.isEmpty ? nil : thumbnails
        )
        try validate(contents, expectedEntryCount: exported.count)
        let plaintext = try encoder.encode(contents)

        if isCancelled?() == true || Task.isCancelled { throw CancellationError() }
        let kdf = try VaultCrypto.makeKDFConfig()
        let archiveKey = try VaultCrypto.deriveKey(passphrase: passphrase, kdf: kdf)
        let payload = try VaultCrypto.encrypt(plaintext, key: archiveKey, purpose: purpose)

        let header = Header(
            version: 1,
            createdAt: Date(),
            entryCount: exported.count,
            kdf: kdf
        )
        let headerData = try encoder.encode(header)
        guard headerData.count <= Int(UInt16.max) else { throw BackupError.invalidArchive }

        var file = magic
        var headerLength = UInt16(headerData.count).bigEndian
        withUnsafeBytes(of: &headerLength) { file.append(contentsOf: $0) }
        file.append(headerData)
        file.append(payload)

        try file.write(to: destination, options: [.atomic, .completeFileProtection])
    }

    /// Reads an archive header without needing the passphrase, so the import
    /// screen can show what the file contains before asking for it.
    static func inspect(_ url: URL) throws -> Header {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let prefix = try handle.read(upToCount: magic.count + 2),
              prefix.count == magic.count + 2,
              prefix.prefix(magic.count) == magic else {
            throw BackupError.invalidArchive
        }
        let lengthBytes = prefix.suffix(2)
        let headerLength = Int(lengthBytes.reduce(UInt16(0)) { ($0 << 8) | UInt16($1) })
        guard let headerData = try handle.read(upToCount: headerLength),
              headerData.count == headerLength else {
            throw BackupError.invalidArchive
        }
        let header: Header
        do {
            header = try decoder.decode(Header.self, from: headerData)
        } catch {
            throw BackupError.invalidArchive
        }
        guard header.version == 1 else { throw BackupError.unsupportedVersion }
        guard header.entryCount >= 0 else { throw BackupError.invalidArchive }
        return header
    }

    /// Decrypts an archive into payloads the normal import path can ingest.
    /// Import deliberately reuses `VaultStore.importPayloads` so restored items
    /// receive new IDs and pass duplicate detection instead of overwriting
    /// anything already present.
    static func decodeArchive(
        at url: URL,
        passphrase: String
    ) throws -> ArchiveContents {
        let header = try inspect(url)
        let file = try Data(contentsOf: url)
        _ = header.entryCount
        let prefixLength = magic.count + 2
        let lengthBytes = file[file.index(file.startIndex, offsetBy: magic.count)..<file.index(file.startIndex, offsetBy: prefixLength)]
        let headerLength = Int(lengthBytes.reduce(UInt16(0)) { ($0 << 8) | UInt16($1) })
        let payloadStart = file.index(file.startIndex, offsetBy: prefixLength + headerLength)
        guard payloadStart < file.endIndex else { throw BackupError.invalidArchive }
        let payload = Data(file[payloadStart...])

        let archiveKey: SymmetricKey
        do {
            archiveKey = try VaultCrypto.deriveKey(passphrase: passphrase, kdf: header.kdf)
        } catch {
            throw BackupError.invalidArchive
        }
        let plaintext: Data
        do {
            plaintext = try VaultCrypto.decrypt(payload, key: archiveKey, purpose: purpose)
        } catch {
            throw BackupError.wrongPassphrase
        }
        let contents: ArchiveContents
        do {
            contents = try decoder.decode(ArchiveContents.self, from: plaintext)
        } catch {
            throw BackupError.invalidArchive
        }
        try validate(contents, expectedEntryCount: header.entryCount)
        return contents
    }

    /// Converts a decoded archive into import payloads, preserving the
    /// user-visible metadata that survives a round trip.
    static func importPayloads(from contents: ArchiveContents) throws -> [ImportPayload] {
        try validate(contents, expectedEntryCount: nil)
        return try contents.manifest.entries.map { entry in
            guard let data = contents.objects[entry.blobName] else {
                throw BackupError.incompleteArchive
            }
            return ImportPayload(
                data: data,
                originalName: entry.originalName,
                contentType: entry.contentType,
                kind: entry.kind,
                capturedAt: entry.capturedAt,
                sourceURL: entry.sourceURL,
                sourceApplication: entry.sourceApplication,
                displayTitle: entry.linkTitle,
                displaySubtitle: entry.linkSubtitle,
                thumbnailData: contents.thumbnails?[entry.id.uuidString],
                restorationMetadata: entry
            )
        }
    }

    private static func validate(
        _ contents: ArchiveContents,
        expectedEntryCount: Int?
    ) throws {
        let entries = contents.manifest.entries
        let folders = contents.manifest.folders ?? []
        if let expectedEntryCount, entries.count != expectedEntryCount {
            throw BackupError.incompleteArchive
        }

        let entryIDs = Set(entries.map(\.id))
        let blobNames = Set(entries.map(\.blobName))
        let folderIDs = Set(folders.map(\.id))
        guard entryIDs.count == entries.count,
              blobNames.count == entries.count,
              folderIDs.count == folders.count,
              entries.allSatisfy({ $0.folderID.map(folderIDs.contains) ?? true }),
              Set(contents.objects.keys) == blobNames else {
            throw BackupError.incompleteArchive
        }

        let parentByFolderID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.parentID) })
        for folder in folders {
            var visited = Set<UUID>()
            var currentID: UUID? = folder.id
            while let id = currentID {
                guard visited.insert(id).inserted,
                      let parent = parentByFolderID[id] else {
                    throw BackupError.incompleteArchive
                }
                if let parent, !folderIDs.contains(parent) {
                    throw BackupError.incompleteArchive
                }
                currentID = parent
            }
        }

        if let thumbnails = contents.thumbnails {
            let expectedThumbnailIDs = Set(
                entries.compactMap { $0.thumbnailBlobName == nil ? nil : $0.id.uuidString }
            )
            guard Set(thumbnails.keys) == expectedThumbnailIDs else {
                throw BackupError.incompleteArchive
            }
        }
    }
}
