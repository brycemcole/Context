import CryptoKit
import Foundation
import UniformTypeIdentifiers
import UIKit
import AVFoundation
import PDFKit

enum VaultStore {
    struct FileImportBatchResult {
        let manifest: VaultManifest
        let importedCount: Int
        let failedNames: [String]
    }

    private static let objectsDirectoryName = "objects"
    private static let manifestJournalName = ".manifest.pending"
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

#if DEBUG
    /// Deterministic persistence fault used by functional tests to prove rollback.
    /// Tests set and clear this only while running serially. Keeping the unsafe
    /// escape hatch debug-only prevents test fault injection from weakening the
    /// production concurrency model.
    nonisolated(unsafe) static var testBeforeManifestWrite: (() throws -> Void)?
#endif

    static func vaultExists(in folderURL: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: folderURL.appendingPathComponent(VaultConfig.fileName).path
        )
    }

    static func createVault(in folderURL: URL, passphrase: String) throws -> VaultManifest {
        try validatePassphrase(passphrase)
        var config = try VaultCrypto.makeConfig()
        let wrappingKey = try VaultCrypto.deriveKey(passphrase: passphrase, config: config)
        let key = try VaultCrypto.makeMasterKey()
        config.wrappedMasterKeyBase64 = try VaultCrypto.wrapMasterKey(
            key,
            using: wrappingKey,
            purpose: "master-key:\(config.vaultId.uuidString)"
        )
        let manifest = VaultManifest.empty

        try VaultFileAccess.withAccess(to: folderURL) { root in
            try ensureVaultDirectories(in: root)
            try writeConfig(config, in: root)
            try writeManifest(manifest, in: root, key: key)
        }

        return manifest
    }

    static func unlockVault(in folderURL: URL, passphrase: String) throws -> (VaultConfig, SymmetricKey, VaultManifest) {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            let configURL = root.appendingPathComponent(VaultConfig.fileName)
            guard FileManager.default.fileExists(atPath: configURL.path) else {
                throw VaultError.missingVault
            }

            let config = try decoder.decode(VaultConfig.self, from: Data(contentsOf: configURL))
            let wrappingKey = try VaultCrypto.deriveKey(passphrase: passphrase, config: config)
            let key: SymmetricKey
            if let wrapped = config.wrappedMasterKeyBase64 {
                key = try VaultCrypto.unwrapMasterKey(
                    wrapped,
                    using: wrappingKey,
                    purpose: "master-key:\(config.vaultId.uuidString)"
                )
            } else {
                key = wrappingKey // Version-1 compatibility.
            }
            VaultCrypto.removeAbandonedPartialFiles(in: objectsURL(in: root))
            let manifest = try readManifest(in: root, key: key)
            // Only migrate after both the key and manifest have authenticated.
            // The config write is atomic; if it cannot be completed the old
            // config remains valid and unlock still succeeds.
            let returnedConfig = (try? upgradedKeyWrappingConfig(
                from: config,
                passphrase: passphrase,
                masterKey: key,
                in: root
            )) ?? config
            return (returnedConfig, key, manifest)
        }
    }

    static func unlockVault(in folderURL: URL, key: SymmetricKey) throws -> (VaultConfig, SymmetricKey, VaultManifest) {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            let configURL = root.appendingPathComponent(VaultConfig.fileName)
            guard FileManager.default.fileExists(atPath: configURL.path) else {
                throw VaultError.missingVault
            }
            let config = try decoder.decode(VaultConfig.self, from: Data(contentsOf: configURL))
            VaultCrypto.removeAbandonedPartialFiles(in: objectsURL(in: root))
            return (config, key, try readManifest(in: root, key: key))
        }
    }

    static func changePassphrase(in folderURL: URL, currentPassphrase: String, newPassphrase: String) throws -> (VaultConfig, SymmetricKey, VaultManifest) {
        try validatePassphrase(currentPassphrase)
        try validatePassphrase(newPassphrase)
        return try VaultFileAccess.withAccess(to: folderURL) { root in
            let unlocked = try unlockVault(in: root, passphrase: currentPassphrase)
            var config = unlocked.0
            config.version = max(config.version, 3)
            config.kdf = try VaultCrypto.makeKDFConfig()
            config.keyWrappingVersion = 2
            let newWrappingKey = try VaultCrypto.deriveKey(passphrase: newPassphrase, config: config)
            config.wrappedMasterKeyBase64 = try VaultCrypto.wrapMasterKey(
                unlocked.1,
                using: newWrappingKey,
                purpose: "master-key:\(config.vaultId.uuidString)"
            )
            try writeConfig(config, in: root)
            return (config, unlocked.1, unlocked.2)
        }
    }

    static func createRecoveryCode(in folderURL: URL, key: SymmetricKey) throws -> (VaultConfig, String) {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            var config = try readConfig(in: root)
            let recoveryCode = try VaultCrypto.makeRecoveryCode()
            let recoveryKDF = try VaultCrypto.makeKDFConfig()
            let recoveryKey = try VaultCrypto.deriveKey(passphrase: recoveryCode, kdf: recoveryKDF)
            config.recoveryKDF = recoveryKDF
            config.recoveryWrappedMasterKeyBase64 = try VaultCrypto.wrapMasterKey(
                key,
                using: recoveryKey,
                purpose: "recovery-master-key:\(config.vaultId.uuidString)"
            )
            try writeConfig(config, in: root)
            return (config, recoveryCode)
        }
    }

    static func unlockVault(in folderURL: URL, recoveryCode: String) throws -> (VaultConfig, SymmetricKey, VaultManifest) {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            let config = try readConfig(in: root)
            guard let kdf = config.recoveryKDF,
                  let wrapped = config.recoveryWrappedMasterKeyBase64 else {
                throw VaultError.invalidPassphrase
            }
            let recoveryKey = try VaultCrypto.deriveKey(passphrase: recoveryCode.uppercased(), kdf: kdf)
            let key = try VaultCrypto.unwrapMasterKey(
                wrapped,
                using: recoveryKey,
                purpose: "recovery-master-key:\(config.vaultId.uuidString)"
            )
            return (config, key, try readManifest(in: root, key: key))
        }
    }

    static func healthReport(in folderURL: URL, manifest: VaultManifest) throws -> VaultHealthReport {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            let objects = objectsURL(in: root)
            let storedURLs = (try? FileManager.default.contentsOfDirectory(
                at: objects,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            let storedNames = Set(storedURLs.map(\.lastPathComponent))
            let cloudEntries = manifest.entries.filter { $0.deletedAt == nil && !$0.ephemeralDuplicate }
            let expectedNames = Set(cloudEntries.flatMap(associatedBlobNames(for:)))
            let missing = expectedNames.subtracting(storedNames).sorted()
            let orphaned = storedNames.subtracting(expectedNames).filter { $0.hasSuffix(".vaultblob") }.sorted()
            let encryptedBytes = storedURLs.reduce(Int64(0)) { result, url in
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return result + Int64(size)
            }
            return VaultHealthReport(
                checkedAt: Date(),
                entryCount: manifest.entries.filter { $0.deletedAt == nil }.count,
                folderCount: manifest.folders?.count ?? 0,
                encryptedFileCount: storedURLs.count,
                encryptedByteCount: encryptedBytes,
                missingFileNames: missing,
                orphanedFileNames: orphaned
            )
        }
    }

    /// Decrypts stored blobs and authenticates their AES-GCM tags.
    ///
    /// `sampleLimit` bounds the work so a routine check stays fast on a large
    /// library; passing `nil` verifies everything. Plaintext is written to a
    /// scratch file that is removed immediately, and never returned.
    static func verifyIntegrity(
        in folderURL: URL,
        manifest: VaultManifest,
        key: SymmetricKey,
        sampleLimit: Int?,
        progress: (@Sendable (Double) -> Void)? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) throws -> VaultIntegrityReport {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            let candidates = manifest.entries.filter { $0.deletedAt == nil && !$0.ephemeralDuplicate }
            // Prefer the least recently verified content when sampling: newest
            // imports and largest files are where corruption hurts most.
            let ordered = candidates.sorted { $0.importedAt > $1.importedAt }
            let selected = sampleLimit.map { Array(ordered.prefix($0)) } ?? ordered
            let scratch = FileManager.default.temporaryDirectory
                .appendingPathComponent("VaultIntegrity", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: scratch) }

            var verified = 0
            var failedIDs: [UUID] = []
            var failedNames: [String] = []
            var checkedBytes: Int64 = 0
            var cancelled = false

            for (offset, entry) in selected.enumerated() {
                if isCancelled?() == true { cancelled = true; break }
                progress?(selected.isEmpty ? 1 : Double(offset) / Double(selected.count))
                let source = storedBlobURL(for: entry, name: entry.blobName, root: root)
                guard FileManager.default.fileExists(atPath: source.path) else {
                    failedIDs.append(entry.id)
                    failedNames.append(entry.originalName)
                    continue
                }
                do {
                    if VaultCrypto.isStreamingBlob(at: source) {
                        let destination = scratch.appendingPathComponent("verify.bin")
                        try VaultCrypto.decryptFile(
                            at: source,
                            to: destination,
                            key: key,
                            purpose: "blob:\(entry.id.uuidString)"
                        )
                        checkedBytes += Int64(
                            (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                        )
                        try? FileManager.default.removeItem(at: destination)
                    } else {
                        let encrypted = try Data(contentsOf: source)
                        let plaintext = try VaultCrypto.decryptBlob(
                            encrypted,
                            key: key,
                            purpose: "blob:\(entry.id.uuidString)"
                        )
                        checkedBytes += Int64(plaintext.count)
                    }
                    verified += 1
                } catch {
                    failedIDs.append(entry.id)
                    failedNames.append(entry.originalName)
                }
            }
            progress?(1)

            return VaultIntegrityReport(
                checkedAt: Date(),
                verifiedCount: verified,
                failedEntryIDs: failedIDs,
                failedNames: failedNames,
                checkedByteCount: checkedBytes,
                wasSampled: sampleLimit != nil && selected.count < candidates.count,
                wasCancelled: cancelled
            )
        }
    }

    /// Attributes stored bytes to active content, trash, duplicates,
    /// thumbnails, and unreferenced files.
    static func storageBreakdown(
        in folderURL: URL,
        manifest: VaultManifest
    ) throws -> VaultStorageBreakdown {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            let objects = objectsURL(in: root)
            let storedURLs = (try? FileManager.default.contentsOfDirectory(
                at: objects,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            var sizesByName: [String: Int64] = [:]
            for url in storedURLs {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                sizesByName[url.lastPathComponent] = Int64(size)
            }

            var active: Int64 = 0
            var trashed: Int64 = 0
            var duplicates: Int64 = 0
            var thumbnails: Int64 = 0
            var byKind: [VaultItemKind: Int64] = [:]
            var referenced = Set<String>()

            for entry in manifest.entries {
                let bodySize = sizesByName[entry.blobName] ?? 0
                referenced.insert(entry.blobName)
                if let thumbnailName = entry.thumbnailBlobName {
                    referenced.insert(thumbnailName)
                    thumbnails += sizesByName[thumbnailName] ?? 0
                }
                if entry.deletedAt != nil {
                    trashed += bodySize
                } else if entry.ephemeralDuplicate {
                    duplicates += bodySize
                } else {
                    active += bodySize
                    byKind[entry.kind, default: 0] += bodySize
                }
            }

            let orphaned = sizesByName
                .filter { !referenced.contains($0.key) && $0.key.hasSuffix(".vaultblob") }
                .values
                .reduce(Int64(0), +)

            return VaultStorageBreakdown(
                activeByteCount: active,
                trashedByteCount: trashed,
                duplicateByteCount: duplicates,
                thumbnailByteCount: thumbnails,
                orphanedByteCount: orphaned,
                byKind: byKind
            )
        }
    }

    /// Deletes encrypted files that no manifest entry references.
    @discardableResult
    static func removeOrphanedObjects(in folderURL: URL, manifest: VaultManifest) throws -> Int64 {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            let objects = objectsURL(in: root)
            let storedURLs = (try? FileManager.default.contentsOfDirectory(
                at: objects,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            var referenced = Set<String>()
            for entry in manifest.entries {
                referenced.insert(entry.blobName)
                if let name = entry.thumbnailBlobName { referenced.insert(name) }
            }
            var reclaimed: Int64 = 0
            for url in storedURLs {
                let name = url.lastPathComponent
                guard name.hasSuffix(".vaultblob"), !referenced.contains(name) else { continue }
                let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                guard (try? FileManager.default.removeItem(at: url)) != nil else { continue }
                reclaimed += size
            }
            return reclaimed
        }
    }

    static func importPayloads(
        _ payloads: [ImportPayload],
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest,
        destinationFolderID: UUID? = nil,
        restorationFolders: [VaultFolder] = []
    ) throws -> VaultManifest {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            try ensureVaultDirectories(in: root)
            var manifest = currentManifest
            if !restorationFolders.isEmpty {
                var folders = manifest.folders ?? []
                var existingFolderIDs = Set(folders.map(\.id))
                for source in restorationFolders where existingFolderIDs.insert(source.id).inserted {
                    var restored = source
                    // Entry IDs are regenerated below. Reconnect a cover only
                    // after its corresponding item has imported successfully.
                    restored.coverEntryID = nil
                    folders.append(restored)
                }
                manifest.folders = folders
            }
            var createdBlobURLs: [URL] = []
            backfillImageFingerprints(in: &manifest, root: root, key: key)
            var duplicateIndex = DuplicateIndex(entries: manifest.entries)

            do {
                for payload in payloads {
                    let id = UUID()
                    let blobName = "\(id.uuidString).vaultblob"
                    let contentHash = Data(SHA256.hash(data: payload.data)).map { String(format: "%02x", $0) }.joined()
                    let visual = thumbnailAndFingerprint(
                        for: payload.data,
                        kind: payload.kind,
                        contentType: payload.contentType
                    )
                    let thumbnail = payload.thumbnailData ?? visual.thumbnail
                    let fingerprint = visual.fingerprint
                    let duplicateMatch = duplicateIndex.match(
                        contentHash: contentHash,
                        imageFingerprint: fingerprint
                    )
                    let isDuplicate = duplicateMatch != nil
                    let restorationFolderID = payload.restorationMetadata?.folderID.flatMap { folderID in
                        manifest.folders?.contains(where: { $0.id == folderID }) == true ? folderID : nil
                    }
                    let destination = isDuplicate
                        ? ensureDuplicatesFolder(in: &manifest)
                        : (destinationFolderID ?? restorationFolderID)
                    let encrypted = try VaultCrypto.encryptBlob(
                        payload.data,
                        key: key,
                        purpose: "blob:\(id.uuidString)",
                        attemptCompression: shouldAttemptCompression(for: payload.contentType)
                    )
                    if isDuplicate { try ensureEphemeralDuplicatesDirectory() }
                    let blobURL = (isDuplicate ? ephemeralDuplicatesDirectory() : objectsURL(in: root)).appendingPathComponent(blobName)
                    try encrypted.write(to: blobURL, options: [.atomic, .completeFileProtection])
                    createdBlobURLs.append(blobURL)

                    var thumbnailBlobName: String?
                    if let thumbnail {
                        let name = "\(id.uuidString).thumb.vaultblob"
                        let encryptedThumbnail = try VaultCrypto.encryptBlob(thumbnail, key: key, purpose: "thumb:\(id.uuidString)", attemptCompression: false)
                        let url = (isDuplicate ? ephemeralDuplicatesDirectory() : objectsURL(in: root)).appendingPathComponent(name)
                        try encryptedThumbnail.write(to: url, options: [.atomic, .completeFileProtection])
                        VaultThumbnailCache.store(encryptedThumbnail, entryID: id, thumbnailBlobName: name)
                        createdBlobURLs.append(url)
                        thumbnailBlobName = name
                    }

                    var entry = VaultEntry(
                        id: id,
                        originalName: sanitizedFileName(payload.originalName),
                        contentTypeIdentifier: payload.contentType.identifier,
                        importedAt: Date(),
                        plainByteCount: Int64(payload.data.count),
                        encryptedByteCount: Int64(encrypted.count),
                        blobName: blobName,
                        kind: payload.kind,
                        folderID: destination,
                        deletedAt: nil,
                        contentHash: contentHash,
                        thumbnailBlobName: thumbnailBlobName,
                        linkTitle: payload.displayTitle,
                        linkSubtitle: payload.displaySubtitle,
                        isEphemeralDuplicate: isDuplicate,
                        imageFingerprint: fingerprint,
                        duplicateOfEntryID: duplicateMatch?.entryID,
                        duplicateSimilarity: duplicateMatch?.similarity,
                        capturedAt: payload.capturedAt,
                        sourceURL: payload.sourceURL,
                        sourceApplication: payload.sourceApplication
                    )
                    if let restored = payload.restorationMetadata {
                        entry = applyingRestorationMetadata(restored, to: entry)
                    }
                    manifest.entries.insert(entry, at: 0)
                    if !isDuplicate, let originalEntryID = payload.restorationMetadata?.id {
                        let coverFolderIDs = restorationFolders.compactMap { folder in
                            folder.coverEntryID == originalEntryID ? folder.id : nil
                        }
                        if !coverFolderIDs.isEmpty, var folders = manifest.folders {
                            for folderID in coverFolderIDs {
                                guard let index = folders.firstIndex(where: { $0.id == folderID }),
                                      folders[index].coverEntryID == nil else { continue }
                                folders[index].coverEntryID = entry.id
                            }
                            manifest.folders = folders
                        }
                    }
                    if !isDuplicate { duplicateIndex.insert(entry) }
                }

                manifest.updatedAt = Date()
                try writeManifest(manifest, in: root, key: key)
                return manifest
            } catch {
                for url in createdBlobURLs { try? FileManager.default.removeItem(at: url) }
                throw error
            }
        }
    }

    /// Applies only metadata that belongs to the item itself. Storage identity,
    /// folder placement, deletion state, thumbnail/blob references, hashes, and
    /// duplicate bookkeeping are intentionally owned by the destination vault.
    private static func applyingRestorationMetadata(
        _ restored: VaultEntry,
        to imported: VaultEntry
    ) -> VaultEntry {
        var entry = imported
        entry.importedAt = restored.importedAt
        entry.lastPageIndex = restored.lastPageIndex
        entry.lastChapterIndex = restored.lastChapterIndex
        entry.readerHighlights = restored.readerHighlights
        entry.bookSeries = restored.bookSeries
        entry.bookTitle = restored.bookTitle
        entry.bookAuthor = restored.bookAuthor
        entry.bookSummary = restored.bookSummary
        entry.bookVolume = restored.bookVolume
        entry.bookChapter = restored.bookChapter
        entry.pageCount = restored.pageCount
        entry.isFavorite = restored.isFavorite
        entry.bookmarkedPages = restored.bookmarkedPages
        entry.reportedPages = restored.reportedPages
        entry.lastReadAt = restored.lastReadAt
        entry.completedAt = restored.completedAt
        entry.readingSeconds = restored.readingSeconds
        entry.linkTitle = restored.linkTitle
        entry.linkSubtitle = restored.linkSubtitle
        entry.linkMetadataFetchedAt = restored.linkMetadataFetchedAt
        entry.linkMetadataVersion = restored.linkMetadataVersion
        entry.linkResolvedVideoURL = restored.linkResolvedVideoURL
        entry.capturedAt = restored.capturedAt
        entry.sourceURL = restored.sourceURL
        entry.sourceApplication = restored.sourceApplication
        entry.hiddenFromFolderID = restored.hiddenFromFolderID
        entry.tags = restored.tags
        entry.userNotes = restored.userNotes
        entry.ocrText = restored.ocrText
        entry.ocrIndexedAt = restored.ocrIndexedAt
        entry.ocrVersion = restored.ocrVersion
        entry.transcriptText = restored.transcriptText
        entry.transcriptIndexedAt = restored.transcriptIndexedAt
        entry.transcriptVersion = restored.transcriptVersion
        entry.linkLastCheckedAt = restored.linkLastCheckedAt
        entry.linkLastStatusCode = restored.linkLastStatusCode
        entry.linkIsUnreachable = restored.linkIsUnreachable
        return entry
    }

    static func importFile(
        at sourceURL: URL,
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest,
        destinationFolderID: UUID? = nil,
        bookMetadata: BookImportMetadata? = nil,
        persistManifest: Bool = true,
        originalName: String? = nil,
        sourceApplication: String? = nil,
        capturedSourceURL: String? = nil
    ) throws -> VaultManifest {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer { if didAccess { sourceURL.stopAccessingSecurityScopedResource() } }
        guard !sourceURL.hasDirectoryPath else { throw VaultError.unreadableFile(sourceURL) }
        let values = try sourceURL.resourceValues(forKeys: [.contentTypeKey, .fileSizeKey])
        let importedName = sanitizedFileName(originalName ?? sourceURL.lastPathComponent)
        let type = UTType(filenameExtension: URL(fileURLWithPath: importedName).pathExtension)
            ?? values.contentType
            ?? UTType(filenameExtension: sourceURL.pathExtension)
            ?? .data
        let plainSize = Int64(values.fileSize ?? 0)
        let contentHash = try VaultCrypto.sha256File(at: sourceURL)
        return try VaultFileAccess.withAccess(to: folderURL) { root in
            try ensureVaultDirectories(in: root)
            let id = UUID()
            let blobName = "\(id.uuidString).vaultblob"
            var manifest = currentManifest
            backfillImageFingerprints(in: &manifest, root: root, key: key)
            let thumbnail = thumbnailData(forFile: sourceURL, type: type)
            let fingerprint = type.conforms(to: .image)
                ? thumbnail.flatMap(VaultImageSimilarity.fingerprint(for:))
                : nil
            let duplicateMatch = duplicateMatch(
                contentHash: contentHash,
                imageFingerprint: fingerprint,
                entries: manifest.entries
            )
            let isDuplicate = duplicateMatch != nil || isDuplicateImport(
                contentHash: contentHash,
                fileName: importedName,
                metadata: bookMetadata,
                manifest: manifest
            )
            let destination = isDuplicate ? ensureDuplicatesFolder(in: &manifest) : destinationFolderID
            if isDuplicate { try ensureEphemeralDuplicatesDirectory() }
            let blobURL = (isDuplicate ? ephemeralDuplicatesDirectory() : objectsURL(in: root)).appendingPathComponent(blobName)
            var thumbnailURL: URL?
            do {
                let encryptedSize = try VaultCrypto.encryptFile(at: sourceURL, to: blobURL, key: key, purpose: "blob:\(id.uuidString)")
                var thumbnailBlobName: String?
                if let thumbnail {
                    let name = "\(id.uuidString).thumb.vaultblob"
                    let encryptedThumbnail = try VaultCrypto.encryptBlob(thumbnail, key: key, purpose: "thumb:\(id.uuidString)")
                    let url = (isDuplicate ? ephemeralDuplicatesDirectory() : objectsURL(in: root)).appendingPathComponent(name)
                    try encryptedThumbnail.write(to: url, options: [.atomic, .completeFileProtection])
                    VaultThumbnailCache.store(encryptedThumbnail, entryID: id, thumbnailBlobName: name)
                    thumbnailURL = url
                    thumbnailBlobName = name
                }
                manifest.entries.insert(VaultEntry(
                    id: id,
                    originalName: importedName,
                    contentTypeIdentifier: type.identifier,
                    importedAt: Date(),
                    plainByteCount: plainSize,
                    encryptedByteCount: encryptedSize,
                    blobName: blobName,
                    kind: kind(for: type, fileName: importedName),
                    folderID: destination,
                    deletedAt: nil,
                    bookSeries: bookMetadata?.series,
                    bookTitle: bookMetadata?.title,
                    bookAuthor: bookMetadata?.author,
                    bookSummary: bookMetadata?.summary,
                    bookVolume: bookMetadata?.volume,
                    bookChapter: bookMetadata?.chapter,
                    pageCount: bookMetadata?.pageCount,
                    contentHash: contentHash,
                    thumbnailBlobName: thumbnailBlobName,
                    isEphemeralDuplicate: isDuplicate,
                    imageFingerprint: fingerprint,
                    duplicateOfEntryID: duplicateMatch?.entryID,
                    duplicateSimilarity: duplicateMatch?.similarity,
                    sourceURL: capturedSourceURL,
                    sourceApplication: sourceApplication
                ), at: 0)
                manifest.updatedAt = Date()
                if persistManifest { try writeManifest(manifest, in: root, key: key) }
                return manifest
            } catch {
                try? FileManager.default.removeItem(at: blobURL)
                if let thumbnailURL { try? FileManager.default.removeItem(at: thumbnailURL) }
                throw error
            }
        }
    }

    static func discardUncommittedEntries(_ entries: [VaultEntry], folderURL: URL) {
        try? VaultFileAccess.withAccess(to: folderURL) { root in
            for entry in entries {
                for name in associatedBlobNames(for: entry) {
                    try? FileManager.default.removeItem(at: objectsURL(in: root).appendingPathComponent(name))
                    try? FileManager.default.removeItem(at: ephemeralDuplicatesDirectory().appendingPathComponent(name))
                }
            }
        }
    }

    /// Low-level bulk helper for integrity operations and legacy callers. The
    /// user-facing Files picker imports through VaultStore.importFile one URL
    /// at a time so each committed item can be published immediately.
    static func importFiles(
        at sourceURLs: [URL],
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest,
        destinationFolderID: UUID? = nil
    ) throws -> FileImportBatchResult {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            try ensureVaultDirectories(in: root)
            var manifest = currentManifest
            var createdBlobURLs: [URL] = []
            var newEntries: [VaultEntry] = []
            var failedNames: [String] = []
            backfillImageFingerprints(in: &manifest, root: root, key: key)
            var duplicateIndex = DuplicateIndex(entries: manifest.entries)

            do {
                for sourceURL in sourceURLs {
                    let didAccess = sourceURL.startAccessingSecurityScopedResource()

                    var itemURLs: [URL] = []
                    do {
                        guard !sourceURL.hasDirectoryPath else { throw VaultError.unreadableFile(sourceURL) }
                        let values = try sourceURL.resourceValues(forKeys: [.contentTypeKey, .fileSizeKey, .isRegularFileKey])
                        guard values.isRegularFile != false else { throw VaultError.unreadableFile(sourceURL) }
                        let type = values.contentType ?? UTType(filenameExtension: sourceURL.pathExtension) ?? .data
                        let plainSize = Int64(values.fileSize ?? 0)
                        let contentHash = try VaultCrypto.sha256File(at: sourceURL)
                        let id = UUID()
                        let blobName = "\(id.uuidString).vaultblob"
                        let thumbnail = thumbnailData(forFile: sourceURL, type: type)
                        let fingerprint = type.conforms(to: .image)
                            ? thumbnail.flatMap(VaultImageSimilarity.fingerprint(for:))
                            : nil
                        let duplicateMatch = duplicateIndex.match(
                            contentHash: contentHash,
                            imageFingerprint: fingerprint
                        )
                        let isDuplicate = duplicateMatch != nil
                        let destination = isDuplicate ? ensureDuplicatesFolder(in: &manifest) : destinationFolderID
                        if isDuplicate { try ensureEphemeralDuplicatesDirectory() }
                        let storageDirectory = isDuplicate ? ephemeralDuplicatesDirectory() : objectsURL(in: root)
                        let blobURL = storageDirectory.appendingPathComponent(blobName)
                        let encryptedSize = try VaultCrypto.encryptFile(
                            at: sourceURL,
                            to: blobURL,
                            key: key,
                            purpose: "blob:\(id.uuidString)"
                        )
                        itemURLs.append(blobURL)

                        var thumbnailBlobName: String?
                        if let thumbnail {
                            let name = "\(id.uuidString).thumb.vaultblob"
                            let thumbnailURL = storageDirectory.appendingPathComponent(name)
                            let encryptedThumbnail = try VaultCrypto.encryptBlob(
                                thumbnail,
                                key: key,
                                purpose: "thumb:\(id.uuidString)",
                                attemptCompression: false
                            )
                            try encryptedThumbnail.write(to: thumbnailURL, options: [.atomic, .completeFileProtection])
                            VaultThumbnailCache.store(encryptedThumbnail, entryID: id, thumbnailBlobName: name)
                            itemURLs.append(thumbnailURL)
                            thumbnailBlobName = name
                        }

                        let entry = VaultEntry(
                            id: id,
                            originalName: sanitizedFileName(sourceURL.lastPathComponent),
                            contentTypeIdentifier: type.identifier,
                            importedAt: Date(),
                            plainByteCount: plainSize,
                            encryptedByteCount: encryptedSize,
                            blobName: blobName,
                            kind: kind(for: type, fileName: sourceURL.lastPathComponent),
                            folderID: destination,
                            deletedAt: nil,
                            contentHash: contentHash,
                            thumbnailBlobName: thumbnailBlobName,
                            isEphemeralDuplicate: isDuplicate,
                            imageFingerprint: fingerprint,
                            duplicateOfEntryID: duplicateMatch?.entryID,
                            duplicateSimilarity: duplicateMatch?.similarity
                        )
                        newEntries.append(entry)
                        createdBlobURLs.append(contentsOf: itemURLs)
                        if !isDuplicate { duplicateIndex.insert(entry) }
                    } catch {
                        for url in itemURLs { try? FileManager.default.removeItem(at: url) }
                        failedNames.append(sourceURL.lastPathComponent)
                    }
                    if didAccess { sourceURL.stopAccessingSecurityScopedResource() }
                }

                guard !newEntries.isEmpty else {
                    return FileImportBatchResult(
                        manifest: currentManifest,
                        importedCount: 0,
                        failedNames: failedNames
                    )
                }
                // Preserve the historical newest-first result of repeatedly inserting at zero.
                manifest.entries.insert(contentsOf: newEntries.reversed(), at: 0)
                manifest.updatedAt = Date()
                try writeManifest(manifest, in: root, key: key)
                return FileImportBatchResult(
                    manifest: manifest,
                    importedCount: newEntries.count,
                    failedNames: failedNames
                )
            } catch {
                for url in createdBlobURLs { try? FileManager.default.removeItem(at: url) }
                throw error
            }
        }
    }

    static func decryptEntry(_ entry: VaultEntry, folderURL: URL, key: SymmetricKey) throws -> Data {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            let sourceURL = storedBlobURL(for: entry, name: entry.blobName, root: root)
            if VaultCrypto.isStreamingBlob(at: sourceURL) {
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("VaultDataReads", isDirectory: true)
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                let destination = directory.appendingPathComponent("decrypted.bin")
                try VaultCrypto.decryptFile(
                    at: sourceURL,
                    to: destination,
                    key: key,
                    purpose: "blob:\(entry.id.uuidString)"
                )
                return try Data(contentsOf: destination)
            }
            let encrypted = try Data(contentsOf: sourceURL)
            return try VaultCrypto.decryptBlob(encrypted, key: key, purpose: "blob:\(entry.id.uuidString)")
        }
    }

    static func decryptedPreviewURL(for entry: VaultEntry, folderURL: URL, key: SymmetricKey) throws -> URL {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            let blobURL = storedBlobURL(for: entry, name: entry.blobName, root: root)
            if VaultCrypto.isStreamingBlob(at: blobURL) {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("VaultPreviews", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let ext = URL(fileURLWithPath: entry.originalName).pathExtension
                let destination = directory.appendingPathComponent("\(entry.id.uuidString).\(ext.isEmpty ? "bin" : ext)")
                try? FileManager.default.removeItem(at: destination)
                try VaultCrypto.decryptFile(at: blobURL, to: destination, key: key, purpose: "blob:\(entry.id.uuidString)")
                return destination
            }
            let encrypted = try Data(contentsOf: blobURL)
            let data = try VaultCrypto.decryptBlob(encrypted, key: key, purpose: "blob:\(entry.id.uuidString)")
            return try previewURL(for: entry, data: data)
        }
    }

    static func decryptedThumbnailURL(for entry: VaultEntry, folderURL: URL, key: SymmetricKey) throws -> URL? {
        guard let name = entry.thumbnailBlobName else { return nil }
        return try VaultFileAccess.withAccess(to: folderURL) { root in
            func materialize(_ data: Data) throws -> URL {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("VaultThumbnails", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let output = directory.appendingPathComponent("\(entry.id.uuidString).jpg")
                try data.write(to: output, options: [.atomic, .completeFileProtection])
                return output
            }

            if let cachedEncrypted = VaultThumbnailCache.read(entryID: entry.id, thumbnailBlobName: name) {
                do {
                    let data = try VaultCrypto.decryptBlob(
                        cachedEncrypted,
                        key: key,
                        purpose: "thumb:\(entry.id.uuidString)"
                    )
                    return try materialize(data)
                } catch {
                    VaultThumbnailCache.remove(entryID: entry.id, thumbnailBlobName: name)
                }
            }

            let source = storedBlobURL(for: entry, name: name, root: root)
            guard FileManager.default.fileExists(atPath: source.path) else { return nil }
            if (try? source.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus) == .notDownloaded {
                try FileManager.default.startDownloadingUbiquitousItem(at: source)
                return nil
            }
            let encrypted = try Data(contentsOf: source)
            let data = try VaultCrypto.decryptBlob(encrypted, key: key, purpose: "thumb:\(entry.id.uuidString)")
            VaultThumbnailCache.store(encrypted, entryID: entry.id, thumbnailBlobName: name)
            return try materialize(data)
        }
    }

    /// Creates a display-size derivative for an older entry that predates
    /// encrypted thumbnails. This is intentionally a background migration
    /// path; scrolling never performs this full-original fallback inline.
    static func generateThumbnailData(
        for entry: VaultEntry,
        folderURL: URL,
        key: SymmetricKey
    ) throws -> Data? {
        guard entry.kind == .photo
                || entry.kind == .video
                || entry.kind == .comic
                || entry.contentType.conforms(to: .pdf) else { return nil }
        let preview = try decryptedPreviewURL(for: entry, folderURL: folderURL, key: key)
        defer { try? FileManager.default.removeItem(at: preview) }
        return thumbnailData(forFile: preview, type: entry.contentType)
    }

    static func addThumbnailData(
        _ thumbnailData: Data,
        for entryID: UUID,
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest
    ) throws -> VaultManifest {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            try ensureVaultDirectories(in: root)
            guard let index = currentManifest.entries.firstIndex(where: { $0.id == entryID }),
                  currentManifest.entries[index].thumbnailBlobName == nil else {
                return currentManifest
            }

            let blobName = "\(entryID.uuidString).thumb-\(UUID().uuidString).vaultblob"
            let encrypted = try VaultCrypto.encryptBlob(
                thumbnailData,
                key: key,
                purpose: "thumb:\(entryID.uuidString)"
            )
            let thumbnailURL = objectsURL(in: root).appendingPathComponent(blobName)
            try encrypted.write(to: thumbnailURL, options: [.atomic, .completeFileProtection])

            var updated = currentManifest
            updated.entries[index].thumbnailBlobName = blobName
            updated.updatedAt = Date()
            do {
                try writeManifest(updated, in: root, key: key)
            } catch {
                try? FileManager.default.removeItem(at: thumbnailURL)
                throw error
            }
            VaultThumbnailCache.store(encrypted, entryID: entryID, thumbnailBlobName: blobName)
            return updated
        }
    }

    static func isEntryAvailableLocally(_ entry: VaultEntry, folderURL: URL) -> Bool {
        (try? VaultFileAccess.withAccess(to: folderURL) { root in
            if entry.ephemeralDuplicate {
                return FileManager.default.fileExists(atPath: ephemeralDuplicatesDirectory().appendingPathComponent(entry.blobName).path)
            }
            let cloudURL = objectsURL(in: root).appendingPathComponent(entry.blobName)
            if !FileManager.default.fileExists(atPath: cloudURL.path) {
                return FileManager.default.fileExists(atPath: localTrashBlobURL(for: entry).path)
            }
            let keys: Set<URLResourceKey> = [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
            let values = try cloudURL.resourceValues(forKeys: keys)
            guard values.isUbiquitousItem == true else { return true }
            // A nil status is common for a fully materialized file in the app's
            // ubiquity container. Only an explicit not-downloaded state should
            // suppress thumbnail work and avoid triggering a bulk cloud fetch.
            return values.ubiquitousItemDownloadingStatus != .notDownloaded
        }) ?? false
    }

    static func isEntryUploaded(_ entry: VaultEntry, folderURL: URL) -> Bool {
        if entry.ephemeralDuplicate { return true }
        return (try? VaultFileAccess.withAccess(to: folderURL) { root in
            let url = objectsURL(in: root).appendingPathComponent(entry.blobName)
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey])
            guard values.isUbiquitousItem == true else { return true }
            return values.ubiquitousItemIsUploaded == true
        }) ?? false
    }

    static func pendingUploadEntryIDs(_ entries: [VaultEntry], folderURL: URL) -> Set<UUID> {
        (try? VaultFileAccess.withAccess(to: folderURL) { root in
            let objects = objectsURL(in: root)
            return Set(entries.compactMap { entry -> UUID? in
                guard !entry.ephemeralDuplicate else { return nil }
                let url = objects.appendingPathComponent(entry.blobName)
                guard FileManager.default.fileExists(atPath: url.path),
                      let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey]) else {
                    return entry.id
                }
                if values.isUbiquitousItem != true { return nil }
                return values.ubiquitousItemIsUploaded == true ? nil : entry.id
            })
        }) ?? Set(entries.map(\.id))
    }

    static func requestICloudDownload(for entries: [VaultEntry], folderURL: URL) throws {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            for entry in entries {
                if entry.ephemeralDuplicate { continue }
                for name in associatedBlobNames(for: entry) {
                    let url = objectsURL(in: root).appendingPathComponent(name)
                    guard FileManager.default.fileExists(atPath: url.path) else { continue }
                    if (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true {
                        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                    }
                }
            }
        }
    }

    static func moveToLocalTrash(
        ids: Set<UUID>,
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest
    ) throws -> VaultManifest {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            try ensureLocalTrashDirectory()
            var manifest = currentManifest
            let ephemeralEntries = manifest.entries.filter { ids.contains($0.id) && $0.ephemeralDuplicate }
            for entry in ephemeralEntries {
                for name in associatedBlobNames(for: entry) {
                    try? FileManager.default.removeItem(at: ephemeralDuplicatesDirectory().appendingPathComponent(name))
                }
            }
            manifest.entries.removeAll { ids.contains($0.id) && $0.ephemeralDuplicate }
            manifest.purgedEntryIDs = Array(Set(manifest.purgedEntryIDs ?? []).union(ephemeralEntries.map(\.id)))
            for index in manifest.entries.indices where ids.contains(manifest.entries[index].id) {
                let entry = manifest.entries[index]
                for name in associatedBlobNames(for: entry) {
                    let cloudURL = objectsURL(in: root).appendingPathComponent(name)
                    let localURL = localTrashDirectory().appendingPathComponent(name)
                    if FileManager.default.fileExists(atPath: cloudURL.path) { try replaceCopy(from: cloudURL, to: localURL) }
                }
                manifest.entries[index].deletedAt = Date()
            }
            removeDuplicatesFolderIfEmpty(from: &manifest)
            manifest.updatedAt = Date()
            try writeManifest(manifest, in: root, key: key)
            for entry in manifest.entries where ids.contains(entry.id) {
                for name in associatedBlobNames(for: entry) {
                    let cloudURL = objectsURL(in: root).appendingPathComponent(name)
                    if FileManager.default.fileExists(atPath: cloudURL.path) { try FileManager.default.removeItem(at: cloudURL) }
                }
            }
            return manifest
        }
    }

    static func restoreFromLocalTrash(
        ids: Set<UUID>,
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest
    ) throws -> VaultManifest {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            try ensureVaultDirectories(in: root)
            var manifest = currentManifest
            for index in manifest.entries.indices where ids.contains(manifest.entries[index].id) {
                let entry = manifest.entries[index]
                for name in associatedBlobNames(for: entry) {
                    let localURL = localTrashDirectory().appendingPathComponent(name)
                    let cloudURL = objectsURL(in: root).appendingPathComponent(name)
                    if !FileManager.default.fileExists(atPath: cloudURL.path), FileManager.default.fileExists(atPath: localURL.path) {
                        try replaceCopy(from: localURL, to: cloudURL)
                    }
                }
                manifest.entries[index].deletedAt = nil
            }
            manifest.updatedAt = Date()
            try writeManifest(manifest, in: root, key: key)
            for entry in manifest.entries where ids.contains(entry.id) {
                for name in associatedBlobNames(for: entry) { try? FileManager.default.removeItem(at: localTrashDirectory().appendingPathComponent(name)) }
            }
            return manifest
        }
    }

    static func reconcileTrashStorage(folderURL: URL, key: SymmetricKey, currentManifest: VaultManifest) throws -> VaultManifest {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            try ensureLocalTrashDirectory()
            for entry in currentManifest.entries where entry.deletedAt != nil {
                for name in associatedBlobNames(for: entry) {
                    let cloudURL = objectsURL(in: root).appendingPathComponent(name)
                    let localURL = localTrashDirectory().appendingPathComponent(name)
                    if FileManager.default.fileExists(atPath: cloudURL.path) {
                        if !FileManager.default.fileExists(atPath: localURL.path) { try replaceCopy(from: cloudURL, to: localURL) }
                        try FileManager.default.removeItem(at: cloudURL)
                    }
                }
            }
            return currentManifest
        }
    }

    static func deleteEntry(
        _ entry: VaultEntry,
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest
    ) throws -> VaultManifest {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            var manifest = currentManifest
            manifest.entries.removeAll { $0.id == entry.id }
            removeDuplicatesFolderIfEmpty(from: &manifest)
            manifest.updatedAt = Date()
            try writeManifest(manifest, in: root, key: key)
            removeStoredFiles(for: entry, root: root)
            return manifest
        }
    }

    static func deleteEntries(
        ids: Set<UUID>,
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest
    ) throws -> VaultManifest {
        guard !ids.isEmpty else { return currentManifest }
        return try VaultFileAccess.withAccess(to: folderURL) { root in
            let entries = currentManifest.entries.filter { ids.contains($0.id) }
            var manifest = currentManifest
            manifest.entries.removeAll { ids.contains($0.id) }
            manifest.purgedEntryIDs = Array(Set(manifest.purgedEntryIDs ?? []).union(ids))
            removeDuplicatesFolderIfEmpty(from: &manifest)
            manifest.updatedAt = Date()
            try writeManifest(manifest, in: root, key: key)
            for entry in entries { removeStoredFiles(for: entry, root: root) }
            return manifest
        }
    }

    static func saveManifest(_ manifest: VaultManifest, folderURL: URL, key: SymmetricKey) throws -> VaultManifest {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            try writeManifest(manifest, in: root, key: key)
        }
        return manifest
    }

    static func cleanupEphemeralDuplicates(
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest
    ) throws -> VaultManifest {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            var manifest = currentManifest
            let duplicateFolderIDs = Set((manifest.folders ?? []).filter {
                $0.parentID == nil && $0.name.caseInsensitiveCompare("Duplicates") == .orderedSame
            }.map(\.id))
            let discarded = manifest.entries.filter {
                $0.ephemeralDuplicate || ($0.folderID.map(duplicateFolderIDs.contains) == true)
            }

            guard !discarded.isEmpty || !duplicateFolderIDs.isEmpty else { return currentManifest }
            let discardedIDs = Set(discarded.map(\.id))
            manifest.entries.removeAll { discardedIDs.contains($0.id) }
            manifest.folders?.removeAll { duplicateFolderIDs.contains($0.id) }
            manifest.updatedAt = Date()
            try writeManifest(manifest, in: root, key: key)
            for entry in discarded { removeStoredFiles(for: entry, root: root) }
            try? FileManager.default.removeItem(at: ephemeralDuplicatesDirectory())
            return manifest
        }
    }

    static func purgeEphemeralDuplicateFiles() {
        try? FileManager.default.removeItem(at: ephemeralDuplicatesDirectory())
    }

    static func promoteEphemeralDuplicates(
        ids: Set<UUID>,
        destinationFolderID: UUID?,
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest
    ) throws -> VaultManifest {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            try ensureVaultDirectories(in: root)
            var manifest = currentManifest
            var promotedSources: [URL] = []
            for index in manifest.entries.indices where ids.contains(manifest.entries[index].id) {
                guard manifest.entries[index].ephemeralDuplicate else {
                    manifest.entries[index].folderID = destinationFolderID
                    continue
                }
                let entry = manifest.entries[index]
                for name in associatedBlobNames(for: entry) {
                    let source = ephemeralDuplicatesDirectory().appendingPathComponent(name)
                    let destination = objectsURL(in: root).appendingPathComponent(name)
                    guard FileManager.default.fileExists(atPath: source.path) else { continue }
                    try replaceCopy(from: source, to: destination)
                    promotedSources.append(source)
                }
                manifest.entries[index].folderID = destinationFolderID
                manifest.entries[index].isEphemeralDuplicate = nil
            }
            removeDuplicatesFolderIfEmpty(from: &manifest)
            manifest.updatedAt = Date()
            do {
                try writeManifest(manifest, in: root, key: key)
            } catch {
                for source in promotedSources {
                    try? FileManager.default.removeItem(at: objectsURL(in: root).appendingPathComponent(source.lastPathComponent))
                }
                throw error
            }
            for source in promotedSources { try? FileManager.default.removeItem(at: source) }
            return manifest
        }
    }

    static func updateLinkMetadata(
        entryID: UUID,
        title: String?,
        subtitle: String?,
        thumbnailData: Data?,
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest,
        metadataVersion: Int = 1,
        resolvedVideoURL: String? = nil,
        clearResolvedVideoURL: Bool = false
    ) throws -> VaultManifest {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            try ensureVaultDirectories(in: root)
            guard let index = currentManifest.entries.firstIndex(where: { $0.id == entryID }) else {
                return currentManifest
            }
            var updated = currentManifest
            updated.entries[index].linkTitle = title
            updated.entries[index].linkSubtitle = subtitle
            updated.entries[index].linkMetadataFetchedAt = Date()
            updated.entries[index].linkMetadataVersion = metadataVersion
            if clearResolvedVideoURL {
                updated.entries[index].linkResolvedVideoURL = nil
            } else if let resolvedVideoURL {
                updated.entries[index].linkResolvedVideoURL = resolvedVideoURL
            }
            if let thumbnailData {
                let previousBlobName = updated.entries[index].thumbnailBlobName
                let blobName = "\(entryID.uuidString).thumb-\(UUID().uuidString).vaultblob"
                let encrypted = try VaultCrypto.encryptBlob(thumbnailData, key: key, purpose: "thumb:\(entryID.uuidString)")
                let thumbnailURL = objectsURL(in: root).appendingPathComponent(blobName)
                try encrypted.write(
                    to: thumbnailURL,
                    options: [.atomic, .completeFileProtection]
                )
                VaultThumbnailCache.store(encrypted, entryID: entryID, thumbnailBlobName: blobName)
                updated.entries[index].thumbnailBlobName = blobName
                do {
                    updated.updatedAt = Date()
                    try writeManifest(updated, in: root, key: key)
                } catch {
                    try? FileManager.default.removeItem(at: thumbnailURL)
                    throw error
                }
                if let previousBlobName {
                    try? FileManager.default.removeItem(
                        at: objectsURL(in: root).appendingPathComponent(previousBlobName)
                    )
                    VaultThumbnailCache.remove(entryID: entryID, thumbnailBlobName: previousBlobName)
                }
                return updated
            }
            updated.updatedAt = Date()
            try writeManifest(updated, in: root, key: key)
            return updated
        }
    }

    static func replaceEntryData(
        _ entry: VaultEntry,
        with data: Data,
        contentType: UTType,
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest
    ) throws -> VaultManifest {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            guard let index = currentManifest.entries.firstIndex(where: { $0.id == entry.id }) else {
                return currentManifest
            }
            let encrypted = try VaultCrypto.encryptBlob(data, key: key, purpose: "blob:\(entry.id.uuidString)")
            let replacementBlobName = "\(UUID().uuidString).vaultblob"
            let replacementURL = objectsURL(in: root).appendingPathComponent(replacementBlobName)
            try encrypted.write(
                to: replacementURL,
                options: [.atomic, .completeFileProtection]
            )
            var manifest = currentManifest
            var repaired = manifest.entries[index]
            let ext = contentType.preferredFilenameExtension ?? "bin"
            var baseName = URL(fileURLWithPath: repaired.originalName).deletingPathExtension().lastPathComponent
            if baseName.isEmpty { baseName = "Recovered-Media" }
            repaired.originalName = "\(baseName).\(ext)"
            repaired.contentTypeIdentifier = contentType.identifier
            repaired.kind = kind(for: contentType)
            repaired.plainByteCount = Int64(data.count)
            repaired.encryptedByteCount = Int64(encrypted.count)
            repaired.blobName = replacementBlobName
            repaired.contentHash = Data(SHA256.hash(data: data)).map { String(format: "%02x", $0) }.joined()
            manifest.entries[index] = repaired
            manifest.updatedAt = Date()
            do {
                try writeManifest(manifest, in: root, key: key)
            } catch {
                try? FileManager.default.removeItem(at: replacementURL)
                throw error
            }
            try? FileManager.default.removeItem(at: objectsURL(in: root).appendingPathComponent(entry.blobName))
            return manifest
        }
    }

    /// Replaces a legacy link with a richer import payload while preserving
    /// the entry identity and user-owned metadata (folder, notes, tags,
    /// favorites, and reading state). This is used for migrations where the
    /// new representation is an archive rather than a generic link preview.
    static func replaceEntryWithPayload(
        _ entry: VaultEntry,
        with payload: ImportPayload,
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest
    ) throws -> VaultManifest {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            try ensureVaultDirectories(in: root)
            guard let index = currentManifest.entries.firstIndex(where: { $0.id == entry.id }) else {
                return currentManifest
            }

            let encrypted = try VaultCrypto.encryptBlob(
                payload.data,
                key: key,
                purpose: "blob:\(entry.id.uuidString)",
                attemptCompression: shouldAttemptCompression(for: payload.contentType)
            )
            let replacementBlobName = "\(UUID().uuidString).vaultblob"
            let replacementBlobURL = objectsURL(in: root).appendingPathComponent(replacementBlobName)
            var replacementThumbnailName: String?
            var replacementThumbnailURL: URL?

            do {
                try encrypted.write(to: replacementBlobURL, options: [.atomic, .completeFileProtection])

                if let thumbnail = payload.thumbnailData {
                    let name = "\(UUID().uuidString).thumb.vaultblob"
                    let url = objectsURL(in: root).appendingPathComponent(name)
                    let encryptedThumbnail = try VaultCrypto.encryptBlob(
                        thumbnail,
                        key: key,
                        purpose: "thumb:\(entry.id.uuidString)",
                        attemptCompression: false
                    )
                    try encryptedThumbnail.write(to: url, options: [.atomic, .completeFileProtection])
                    VaultThumbnailCache.store(encryptedThumbnail, entryID: entry.id, thumbnailBlobName: name)
                    replacementThumbnailName = name
                    replacementThumbnailURL = url
                }

                var manifest = currentManifest
                var migrated = manifest.entries[index]
                migrated.originalName = sanitizedFileName(payload.originalName)
                migrated.contentTypeIdentifier = payload.contentType.identifier
                migrated.plainByteCount = Int64(payload.data.count)
                migrated.encryptedByteCount = Int64(encrypted.count)
                migrated.blobName = replacementBlobName
                migrated.kind = payload.kind
                migrated.contentHash = Data(SHA256.hash(data: payload.data))
                    .map { String(format: "%02x", $0) }
                    .joined()
                migrated.thumbnailBlobName = replacementThumbnailName
                migrated.linkTitle = payload.displayTitle
                migrated.linkSubtitle = payload.displaySubtitle
                migrated.linkMetadataFetchedAt = nil
                migrated.linkMetadataVersion = nil
                migrated.linkResolvedVideoURL = nil
                migrated.sourceURL = payload.sourceURL ?? migrated.sourceURL
                migrated.capturedAt = payload.capturedAt ?? migrated.capturedAt
                migrated.sourceApplication = payload.sourceApplication ?? migrated.sourceApplication
                migrated.imageFingerprint = nil
                migrated.duplicateOfEntryID = nil
                migrated.duplicateSimilarity = nil
                manifest.entries[index] = migrated
                manifest.updatedAt = Date()
                try writeManifest(manifest, in: root, key: key)

                try? FileManager.default.removeItem(at: objectsURL(in: root).appendingPathComponent(entry.blobName))
                if let oldThumbnail = entry.thumbnailBlobName {
                    try? FileManager.default.removeItem(at: objectsURL(in: root).appendingPathComponent(oldThumbnail))
                    VaultThumbnailCache.remove(entryID: entry.id, thumbnailBlobName: oldThumbnail)
                }
                return manifest
            } catch {
                try? FileManager.default.removeItem(at: replacementBlobURL)
                if let replacementThumbnailURL {
                    try? FileManager.default.removeItem(at: replacementThumbnailURL)
                    if let replacementThumbnailName {
                        VaultThumbnailCache.remove(entryID: entry.id, thumbnailBlobName: replacementThumbnailName)
                    }
                }
                throw error
            }
        }
    }

    static func replaceEntryFile(
        _ entry: VaultEntry,
        with sourceURL: URL,
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest
    ) throws -> VaultManifest {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer { if didAccess { sourceURL.stopAccessingSecurityScopedResource() } }
        let values = try sourceURL.resourceValues(forKeys: [.contentTypeKey, .fileSizeKey])
        let contentType = values.contentType ?? UTType(filenameExtension: sourceURL.pathExtension) ?? .data
        let plainByteCount = Int64(values.fileSize ?? 0)
        let contentHash = try VaultCrypto.sha256File(at: sourceURL)

        return try VaultFileAccess.withAccess(to: folderURL) { root in
            try ensureVaultDirectories(in: root)
            guard let index = currentManifest.entries.firstIndex(where: { $0.id == entry.id }) else {
                return currentManifest
            }

            let replacementBlobName = "\(UUID().uuidString).vaultblob"
            let replacementBlobURL = objectsURL(in: root).appendingPathComponent(replacementBlobName)
            var replacementThumbnailName: String?
            var replacementThumbnailURL: URL?

            do {
                let encryptedByteCount = try VaultCrypto.encryptFile(
                    at: sourceURL,
                    to: replacementBlobURL,
                    key: key,
                    purpose: "blob:\(entry.id.uuidString)"
                )
                if let thumbnail = thumbnailData(forFile: sourceURL, type: contentType) {
                    let name = "\(UUID().uuidString).thumb.vaultblob"
                    let url = objectsURL(in: root).appendingPathComponent(name)
                    let encryptedThumbnail = try VaultCrypto.encryptBlob(
                        thumbnail,
                        key: key,
                        purpose: "thumb:\(entry.id.uuidString)"
                    )
                    try encryptedThumbnail.write(to: url, options: [.atomic, .completeFileProtection])
                    VaultThumbnailCache.store(encryptedThumbnail, entryID: entry.id, thumbnailBlobName: name)
                    replacementThumbnailName = name
                    replacementThumbnailURL = url
                }

                var manifest = currentManifest
                var replacement = manifest.entries[index]
                let originalStem = URL(fileURLWithPath: replacement.originalName).deletingPathExtension().lastPathComponent
                let fileExtension = contentType.preferredFilenameExtension ?? sourceURL.pathExtension
                replacement.originalName = fileExtension.isEmpty ? originalStem : "\(originalStem).\(fileExtension)"
                replacement.contentTypeIdentifier = contentType.identifier
                replacement.plainByteCount = plainByteCount
                replacement.encryptedByteCount = encryptedByteCount
                replacement.blobName = replacementBlobName
                replacement.kind = kind(for: contentType, fileName: replacement.originalName)
                replacement.contentHash = contentHash
                replacement.thumbnailBlobName = replacementThumbnailName
                manifest.entries[index] = replacement
                manifest.updatedAt = Date()
                try writeManifest(manifest, in: root, key: key)

                try? FileManager.default.removeItem(at: objectsURL(in: root).appendingPathComponent(entry.blobName))
                if let oldThumbnail = entry.thumbnailBlobName {
                    try? FileManager.default.removeItem(at: objectsURL(in: root).appendingPathComponent(oldThumbnail))
                    VaultThumbnailCache.remove(entryID: entry.id, thumbnailBlobName: oldThumbnail)
                }
                return manifest
            } catch {
                try? FileManager.default.removeItem(at: replacementBlobURL)
                if let replacementThumbnailURL { try? FileManager.default.removeItem(at: replacementThumbnailURL) }
                throw error
            }
        }
    }

    static func payload(from url: URL) throws -> ImportPayload {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        guard url.hasDirectoryPath == false else {
            throw VaultError.unreadableFile(url)
        }

        let values = try url.resourceValues(forKeys: [.contentTypeKey])
        let contentType = values.contentType ?? UTType(filenameExtension: url.pathExtension) ?? .data
        let data = try Data(contentsOf: url)

        return ImportPayload(
            data: data,
            originalName: url.lastPathComponent,
            contentType: contentType,
            kind: kind(for: contentType)
        )
    }

    static func previewURL(for entry: VaultEntry, data: Data) throws -> URL {
        let previewDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultPreviews", isDirectory: true)
        try FileManager.default.createDirectory(at: previewDirectory, withIntermediateDirectories: true)

        let fileName = "\(entry.id.uuidString)-\(sanitizedFileName(entry.originalName))"
        let url = previewDirectory.appendingPathComponent(fileName)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }

    static func kind(for contentType: UTType) -> VaultItemKind {
        if contentType.conforms(to: .url) {
            return .link
        }
        if contentType.conforms(to: .image) {
            return .photo
        }
        if contentType.conforms(to: .movie) || contentType.conforms(to: .video) {
            return .video
        }
        if contentType.conforms(to: .audio) {
            return .audio
        }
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
        guard passphrase.count == 6, passphrase.allSatisfy(\.isNumber) else { throw VaultError.invalidPIN }
    }

    private static func ensureVaultDirectories(in folderURL: URL) throws {
        let objects = objectsURL(in: folderURL)
        try FileManager.default.createDirectory(
            at: objects,
            withIntermediateDirectories: true
        )
    }

    private static func objectsURL(in folderURL: URL) -> URL {
        folderURL.appendingPathComponent(objectsDirectoryName, isDirectory: true)
    }

    private static func localTrashDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EncryptedLocalTrash", isDirectory: true)
    }

    private static func localTrashBlobURL(for entry: VaultEntry) -> URL {
        localTrashDirectory().appendingPathComponent(entry.blobName)
    }

    private static func associatedBlobNames(for entry: VaultEntry) -> [String] {
        [entry.blobName] + (entry.thumbnailBlobName.map { [$0] } ?? [])
    }

    private static func removeStoredFiles(for entry: VaultEntry, root: URL) {
        for directory in [objectsURL(in: root), localTrashDirectory(), ephemeralDuplicatesDirectory()] {
            for name in associatedBlobNames(for: entry) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        }
        if let thumbnailBlobName = entry.thumbnailBlobName {
            VaultThumbnailCache.remove(entryID: entry.id, thumbnailBlobName: thumbnailBlobName)
        }
    }

    private static func ensureLocalTrashDirectory() throws {
        let url = localTrashDirectory()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(values)
    }

    private static func replaceCopy(from source: URL, to destination: URL) throws {
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).partial-\(UUID().uuidString)")
        do {
            try FileManager.default.copyItem(at: source, to: temporary)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: temporary.path)
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: destination)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private static func ensureDuplicatesFolder(in manifest: inout VaultManifest) -> UUID {
        var folders = manifest.folders ?? []
        if let existing = folders.first(where: { $0.parentID == nil && $0.name.caseInsensitiveCompare("Duplicates") == .orderedSame }) {
            return existing.id
        }
        let folder = VaultFolder(id: UUID(), name: "Duplicates", createdAt: Date(), iconName: "square.on.square.fill")
        folders.insert(folder, at: 0)
        manifest.folders = folders
        return folder.id
    }

    private struct DuplicateMatch {
        let entryID: UUID
        let similarity: Double
    }

    private struct DuplicateIndex {
        private var entryIDByHash: [String: UUID] = [:]
        private var photos: [(UUID, VaultImageFingerprint)] = []

        init(entries: [VaultEntry]) {
            for entry in entries where entry.deletedAt == nil && !entry.ephemeralDuplicate {
                insert(entry)
            }
        }

        mutating func insert(_ entry: VaultEntry) {
            if let hash = entry.contentHash { entryIDByHash[hash] = entry.id }
            if entry.kind == .photo, let fingerprint = entry.imageFingerprint {
                photos.append((entry.id, fingerprint))
            }
        }

        func match(contentHash: String, imageFingerprint: VaultImageFingerprint?) -> DuplicateMatch? {
            if let id = entryIDByHash[contentHash] { return DuplicateMatch(entryID: id, similarity: 1) }
            guard let imageFingerprint else { return nil }
            let closest = photos.lazy.map { entryID, existing in
                DuplicateMatch(
                    entryID: entryID,
                    similarity: VaultImageSimilarity.similarity(imageFingerprint, existing)
                )
            }.max { $0.similarity < $1.similarity }
            guard let closest, closest.similarity >= VaultImageSimilarity.duplicateThreshold else { return nil }
            return closest
        }
    }

    private static func duplicateMatch(
        contentHash: String,
        imageFingerprint: VaultImageFingerprint?,
        entries: [VaultEntry]
    ) -> DuplicateMatch? {
        let originals = entries.filter { $0.deletedAt == nil && !$0.ephemeralDuplicate }
        if let exact = originals.first(where: { $0.contentHash == contentHash }) {
            return DuplicateMatch(entryID: exact.id, similarity: 1)
        }
        guard let imageFingerprint else { return nil }

        let closest = originals.lazy
            .filter { $0.kind == .photo }
            .compactMap { entry -> DuplicateMatch? in
                guard let existing = entry.imageFingerprint else { return nil }
                return DuplicateMatch(
                    entryID: entry.id,
                    similarity: VaultImageSimilarity.similarity(imageFingerprint, existing)
                )
            }
            .max { $0.similarity < $1.similarity }
        guard let closest,
              closest.similarity >= VaultImageSimilarity.duplicateThreshold else { return nil }
        return closest
    }

    /// Older manifests predate perceptual fingerprints. Decrypt only their
    /// small encrypted thumbnails during import so existing photos can
    /// participate without loading full-resolution originals into memory.
    private static func backfillImageFingerprints(
        in manifest: inout VaultManifest,
        root: URL,
        key: SymmetricKey
    ) {
        for index in manifest.entries.indices {
            let entry = manifest.entries[index]
            guard entry.deletedAt == nil,
                  !entry.ephemeralDuplicate,
                  entry.kind == .photo,
                  entry.imageFingerprint == nil,
                  let thumbnailBlobName = entry.thumbnailBlobName else { continue }
            let thumbnailURL = storedBlobURL(for: entry, name: thumbnailBlobName, root: root)
            guard let encrypted = try? Data(contentsOf: thumbnailURL),
                  let thumbnail = try? VaultCrypto.decryptBlob(
                    encrypted,
                    key: key,
                    purpose: "thumb:\(entry.id.uuidString)"
                  ),
                  let fingerprint = VaultImageSimilarity.fingerprint(for: thumbnail) else { continue }
            manifest.entries[index].imageFingerprint = fingerprint
        }
    }

    private static func isDuplicateImport(
        contentHash: String,
        fileName: String,
        metadata: BookImportMetadata?,
        manifest: VaultManifest
    ) -> Bool {
        if manifest.entries.contains(where: { $0.deletedAt == nil && $0.contentHash == contentHash }) {
            return true
        }
        guard URL(fileURLWithPath: fileName).pathExtension.caseInsensitiveCompare("cbz") == .orderedSame,
              let metadata,
              let series = metadata.series.map(BookArchiveService.normalizedSeriesTitle),
              !series.isEmpty,
              metadata.chapter != nil || metadata.volume != nil else { return false }
        return manifest.entries.contains { entry in
            guard entry.deletedAt == nil, entry.kind == .comic,
                  let existingSeries = entry.bookSeries.map(BookArchiveService.normalizedSeriesTitle),
                  existingSeries.caseInsensitiveCompare(series) == .orderedSame else { return false }
            if let chapter = metadata.chapter { return entry.bookChapter == chapter }
            return entry.bookVolume == metadata.volume
        }
    }

    private static func removeDuplicatesFolderIfEmpty(from manifest: inout VaultManifest) {
        let duplicateIDs = Set((manifest.folders ?? []).filter {
            $0.parentID == nil && $0.name.caseInsensitiveCompare("Duplicates") == .orderedSame
        }.map(\.id))
        guard !duplicateIDs.isEmpty else { return }
        let usedIDs = Set(manifest.entries.compactMap(\.folderID))
        manifest.folders?.removeAll { duplicateIDs.contains($0.id) && !usedIDs.contains($0.id) }
    }

    private static func ephemeralDuplicatesDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EncryptedEphemeralDuplicates", isDirectory: true)
    }

    private static func ensureEphemeralDuplicatesDirectory() throws {
        let url = ephemeralDuplicatesDirectory()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(values)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
    }

    private static func storedBlobURL(for entry: VaultEntry, name: String, root: URL) -> URL {
        if entry.ephemeralDuplicate {
            return ephemeralDuplicatesDirectory().appendingPathComponent(name)
        }
        let cloudURL = objectsURL(in: root).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: cloudURL.path)
            ? cloudURL
            : localTrashDirectory().appendingPathComponent(name)
    }

    private static func thumbnailAndFingerprint(
        for data: Data,
        kind: VaultItemKind,
        contentType: UTType? = nil
    ) -> (thumbnail: Data?, fingerprint: VaultImageFingerprint?) {
        if kind == .photo,
           let image = VaultImageLoader.downsampledImage(from: data, maxPixelSize: 512) {
            return (
                image.preparingThumbnail(of: CGSize(
                    width: VaultThumbnailFormat.maxPixelSize,
                    height: VaultThumbnailFormat.maxPixelSize
                ))?.jpegData(compressionQuality: VaultThumbnailFormat.jpegQuality),
                VaultImageSimilarity.fingerprint(for: image)
            )
        }
        if contentType?.conforms(to: .pdf) == true {
            return (pdfThumbnailData(document: PDFDocument(data: data)), nil)
        }
        return (nil, nil)
    }

    private static func thumbnailData(for data: Data, kind: VaultItemKind) -> Data? {
        thumbnailAndFingerprint(for: data, kind: kind).thumbnail
    }

    private static func shouldAttemptCompression(for contentType: UTType) -> Bool {
        !contentType.conforms(to: .image)
            && !contentType.conforms(to: .audiovisualContent)
            && !contentType.conforms(to: .pdf)
            && !contentType.conforms(to: .archive)
    }

    private static func thumbnailData(forFile url: URL, type: UTType) -> Data? {
        if type.conforms(to: .pdf) {
            return pdfThumbnailData(document: PDFDocument(url: url))
        }
        if type.conforms(to: .image) {
            return VaultImageLoader.thumbnailJPEGData(at: url)
        }
        if type.conforms(to: .movie) || type.conforms(to: .video) {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(
                width: VaultThumbnailFormat.maxPixelSize,
                height: VaultThumbnailFormat.maxPixelSize
            )
            let requestedTimes = [0.0, 0.1, 0.5].map {
                NSValue(time: CMTime(seconds: $0, preferredTimescale: 600))
            }
            let semaphore = DispatchSemaphore(value: 0)
            let stateLock = NSLock()
            nonisolated(unsafe) var generatedImage: CGImage?
            nonisolated(unsafe) var remaining = requestedTimes.count
            nonisolated(unsafe) var didSignal = false
            generator.generateCGImagesAsynchronously(forTimes: requestedTimes) { _, image, _, result, _ in
                stateLock.lock()
                if generatedImage == nil, result == .succeeded, let image {
                    generatedImage = image
                }
                remaining -= 1
                let shouldSignal = !didSignal && (generatedImage != nil || remaining == 0)
                if shouldSignal { didSignal = true }
                stateLock.unlock()
                if shouldSignal { semaphore.signal() }
            }
            guard semaphore.wait(timeout: .now() + 10) == .success,
                  let cgImage = generatedImage else { return nil }
            generator.cancelAllCGImageGeneration()
            return UIImage(cgImage: cgImage).jpegData(compressionQuality: VaultThumbnailFormat.jpegQuality)
        }
        if url.pathExtension.lowercased() == "cbz",
           let paths = try? BookArchiveService.comicPagePaths(at: url),
           let path = paths.first,
           let data = try? BookArchiveService.extractComicPage(at: path, from: url),
           let image = VaultImageLoader.downsampledImage(from: data, maxPixelSize: 512) {
            return image.preparingThumbnail(of: CGSize(
                width: VaultThumbnailFormat.maxPixelSize,
                height: VaultThumbnailFormat.maxPixelSize
            ))?.jpegData(compressionQuality: VaultThumbnailFormat.jpegQuality)
        }
        return nil
    }

    private static func pdfThumbnailData(document: PDFDocument?) -> Data? {
        guard let page = document?.page(at: 0) else { return nil }
        let image = page.thumbnail(
            of: CGSize(
                width: VaultThumbnailFormat.maxPixelSize,
                height: VaultThumbnailFormat.maxPixelSize
            ),
            for: .mediaBox
        )
        return image.jpegData(compressionQuality: VaultThumbnailFormat.jpegQuality)
    }

    private static func readManifest(in folderURL: URL, key: SymmetricKey) throws -> VaultManifest {
        let manifestURL = folderURL.appendingPathComponent(VaultManifest.fileName)
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw VaultError.missingVault
        }
        let encrypted = try coordinatedRead(from: manifestURL)
        let data = try VaultCrypto.decrypt(encrypted, key: key, purpose: "manifest")
        var candidates = [try decoder.decode(VaultManifest.self, from: data)]

        let journalURL = folderURL.appendingPathComponent(manifestJournalName)
        if let journalData = try? coordinatedRead(from: journalURL),
           let decrypted = try? VaultCrypto.decrypt(journalData, key: key, purpose: "manifest"),
           let journal = try? decoder.decode(VaultManifest.self, from: decrypted) {
            candidates.append(journal)
        }

        let conflictVersions = NSFileVersion.unresolvedConflictVersionsOfItem(at: manifestURL) ?? []
        for version in conflictVersions {
            let versionURL = version.url
            guard let encryptedVersion = try? Data(contentsOf: versionURL),
                  let decryptedVersion = try? VaultCrypto.decrypt(encryptedVersion, key: key, purpose: "manifest"),
                  let manifest = try? decoder.decode(VaultManifest.self, from: decryptedVersion) else { continue }
            candidates.append(manifest)
        }

        let merged = mergeManifests(candidates)
        if candidates.count > 1 {
            try writeManifest(merged, in: folderURL, key: key)
            for version in conflictVersions { version.isResolved = true }
            try NSFileVersion.removeOtherVersionsOfItem(at: manifestURL)
        }
        return merged
    }

    private static func readConfig(in folderURL: URL) throws -> VaultConfig {
        let configURL = folderURL.appendingPathComponent(VaultConfig.fileName)
        guard FileManager.default.fileExists(atPath: configURL.path) else { throw VaultError.missingVault }
        return try decoder.decode(VaultConfig.self, from: Data(contentsOf: configURL))
    }

    private static func upgradedKeyWrappingConfig(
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

    private static func writeConfig(_ config: VaultConfig, in folderURL: URL) throws {
        try encoder.encode(config).write(
            to: folderURL.appendingPathComponent(VaultConfig.fileName),
            options: [.atomic, .completeFileProtection]
        )
    }

    private static func writeManifest(_ manifest: VaultManifest, in folderURL: URL, key: SymmetricKey) throws {
#if DEBUG
        try testBeforeManifestWrite?()
#endif
        let data = try encoder.encode(manifest)
        let encrypted = try VaultCrypto.encrypt(data, key: key, purpose: "manifest")
        let journalURL = folderURL.appendingPathComponent(manifestJournalName)
        try coordinatedWrite(encrypted, to: journalURL)
        try coordinatedWrite(encrypted, to: folderURL.appendingPathComponent(VaultManifest.fileName))
        try? FileManager.default.removeItem(at: journalURL)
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
            version: ordered.map(\.version).max() ?? newest.version,
            updatedAt: newest.updatedAt,
            entries: entries.values.sorted { $0.importedAt > $1.importedAt },
            folders: folders.values.sorted { $0.createdAt < $1.createdAt },
            purgedEntryIDs: Array(purgedEntryIDs),
            deletedFolderIDs: Array(deletedFolderIDs)
        )
    }

    private static func coordinatedRead(from url: URL) throws -> Data {
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(
            readingItemAt: url,
            options: [],
            error: &coordinationError
        ) { coordinatedURL in
            result = Result { try Data(contentsOf: coordinatedURL) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw VaultError.unreadableFile(url) }
        return try result.get()
    }

    private static func coordinatedWrite(_ data: Data, to url: URL) throws {
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: url,
            options: .forReplacing,
            error: &coordinationError
        ) { coordinatedURL in
            do {
                try data.write(to: coordinatedURL, options: [.atomic, .completeFileProtection])
            } catch {
                writeError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
    }
}
