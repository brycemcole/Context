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

    /// New vaults never store a PIN-derived copy of the key. The only wrapped
    /// copy on disk is the recovery code's, whose 100 random bits cannot be
    /// brute-forced offline; daily access comes from the Face ID Keychain item.
    static func createVault(in folderURL: URL) throws -> (VaultConfig, SymmetricKey, VaultManifest, String) {
        var config = try VaultCrypto.makeConfig()
        config.version = 4
        let key = try VaultCrypto.makeMasterKey()
        let recoveryCode = try VaultCrypto.makeRecoveryCode()
        try wrapRecoveryKey(key, recoveryCode: recoveryCode, into: &config)
        let manifest = VaultManifest.empty

        try VaultFileAccess.withAccess(to: folderURL) { root in
            try ensureVaultDirectories(in: root)
            try writeConfig(config, in: root)
            try writeManifest(manifest, in: root, key: key)
        }

        return (config, key, manifest, recoveryCode)
    }

    /// Opens a vault whose config still holds a PIN-wrapped key. Kept only so
    /// such vaults can be opened once and then have the PIN retired.
    static func unlockVault(in folderURL: URL, passphrase: String) throws -> (VaultConfig, SymmetricKey, VaultManifest) {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            let configURL = root.appendingPathComponent(VaultConfig.fileName)
            guard FileManager.default.fileExists(atPath: configURL.path) else {
                throw VaultError.missingVault
            }

            let config = try decoder.decode(VaultConfig.self, from: Data(contentsOf: configURL))
            let key: SymmetricKey
            if let wrapped = config.wrappedMasterKeyBase64 {
                key = try VaultCrypto.unwrapMasterKey(
                    wrapped,
                    using: try VaultCrypto.deriveKey(passphrase: passphrase, config: config),
                    purpose: "master-key:\(config.vaultId.uuidString)"
                )
            } else if config.version <= 1 {
                key = try VaultCrypto.deriveKey(passphrase: passphrase, config: config) // Version-1 compatibility.
            } else {
                throw VaultError.pinRetired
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

    /// Replaces the recovery-code copy of the key. The key must open this
    /// vault's manifest first, so a wrong key can never be sealed in.
    static func createRecoveryCode(in folderURL: URL, key: SymmetricKey) throws -> (VaultConfig, String) {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            var config = try readConfig(in: root)
            _ = try readManifest(in: root, key: key)
            let recoveryCode = try VaultCrypto.makeRecoveryCode()
            try wrapRecoveryKey(key, recoveryCode: recoveryCode, into: &config)
            try writeConfig(config, in: root)
            return (config, recoveryCode)
        }
    }

    /// Proves the recovery code opens this exact key, then deletes any
    /// PIN-wrapped copy — the one an attacker holding the vault files could
    /// brute-force offline. The check comes first because afterwards the code
    /// and each device's Face ID Keychain item are the only ways in.
    static func retirePIN(in folderURL: URL, key: SymmetricKey, recoveryCode: String) throws -> VaultConfig {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            var config = try readConfig(in: root)
            let recovered: SymmetricKey
            do {
                recovered = try VaultCrypto.recoverMasterKey(recoveryCode: recoveryCode, config: config)
            } catch {
                throw VaultError.recoveryCodeMismatch
            }
            guard recovered.withUnsafeBytes({ Data($0) }) == key.withUnsafeBytes({ Data($0) }) else {
                throw VaultError.recoveryCodeMismatch
            }
            guard config.wrappedMasterKeyBase64 != nil else { return config }
            config.wrappedMasterKeyBase64 = nil
            config.version = max(config.version, 4)
            try writeConfig(config, in: root)
            return config
        }
    }

    static func unlockVault(in folderURL: URL, recoveryCode: String) throws -> (VaultConfig, SymmetricKey, VaultManifest) {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            let config = try readConfig(in: root)
            let key = try VaultCrypto.recoverMasterKey(recoveryCode: recoveryCode, config: config)
            return (config, key, try readManifest(in: root, key: key))
        }
    }

    private static func wrapRecoveryKey(_ key: SymmetricKey, recoveryCode: String, into config: inout VaultConfig) throws {
        let recoveryKDF = try VaultCrypto.makeKDFConfig()
        let recoveryKey = try VaultCrypto.deriveKey(passphrase: recoveryCode, kdf: recoveryKDF)
        config.recoveryKDF = recoveryKDF
        config.recoveryWrappedMasterKeyBase64 = try VaultCrypto.wrapMasterKey(
            key,
            using: recoveryKey,
            purpose: "recovery-master-key:\(config.vaultId.uuidString)"
        )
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
            // An offloaded entry is expected to be missing its body: a verified
            // cloud copy is the copy of record, and the thumbnail stays local
            // so the library still browses without a download.
            let expectedNames = Set(cloudEntries.flatMap { entry -> [String] in
                guard entry.offloadedToCloud else { return associatedBlobNames(for: entry) }
                return entry.thumbnailBlobName.map { [$0] } ?? []
            })
            let offloaded = cloudEntries.filter(\.offloadedToCloud)
            let missing = expectedNames.subtracting(storedNames).sorted()
            // Unreferenced is judged against every name the manifest mentions,
            // so a body that is present despite carrying an offload flag is
            // never reported as garbage. This matches what removal deletes.
            let referencedNames = Set(manifest.entries.flatMap(associatedBlobNames(for:)))
            let orphaned = storedNames.subtracting(referencedNames).filter { $0.hasSuffix(".vaultblob") }.sorted()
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
                orphanedFileNames: orphaned,
                cloudOnlyFileCount: offloaded.count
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
            let allCandidates = manifest.entries.filter { $0.deletedAt == nil && !$0.ephemeralDuplicate }
            // Bodies that live only in the cloud cannot be decrypted here
            // without downloading the library back, so they are reported as
            // skipped instead of failed.
            let cloudOnlyCount = allCandidates.filter(\.offloadedToCloud).count
            let candidates = allCandidates.filter { !$0.offloadedToCloud }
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
                wasCancelled: cancelled,
                skippedCloudOnlyCount: cloudOnlyCount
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
            var cloudOnly: Int64 = 0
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
                    if entry.offloadedToCloud { cloudOnly += entry.encryptedByteCount }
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
                byKind: byKind,
                cloudOnlyByteCount: cloudOnly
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
        restorationFolders: [VaultFolder] = [],
        compressionChoice: MediaCompressionChoice? = nil,
        persistManifest: Bool = true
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
            let checkLinks = payloads.contains { $0.restorationMetadata == nil &&
                ($0.kind == .link || $0.contentType.identifier == UTType.contextPage.identifier) }
            var duplicateIndex = DuplicateIndex(entries: manifest.entries, indexLinks: checkLinks)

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
                        imageFingerprint: fingerprint,
                        link: payload.restorationMetadata == nil && (payload.kind == .link ||
                            payload.contentType.identifier == UTType.contextPage.identifier)
                            ? SavedLinkIdentity.webKey(payload.sourceURL) : nil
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
                        attemptCompression: shouldAttemptCompression(for: payload.contentType),
                        compactEncoding: VaultCrypto.prefersCompactEncoding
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
                        linkTitle: payload.displayTitle ?? VaultNoteService.markdownSummary(forFileNamed: payload.originalName, data: payload.data)?.title,
                        linkSubtitle: payload.displaySubtitle ?? VaultNoteService.markdownSummary(forFileNamed: payload.originalName, data: payload.data)?.preview,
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
                    if !isDuplicate {
                        entry.pendingCompressionChoice = VaultStorageOptimization.importCompressionChoice(kind: payload.kind, contentType: payload.contentType, requested: compressionChoice)
                        entry.storageOptimizationVersion = VaultStorageOptimization.importedVersion(kind: payload.kind, contentType: payload.contentType)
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
                if persistManifest { try writeManifest(manifest, in: root, key: key) }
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
        capturedSourceURL: String? = nil,
        contentType: UTType? = nil,
        capturedAt: Date? = nil,
        compressionChoice: MediaCompressionChoice? = nil
    ) throws -> VaultManifest {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer { if didAccess { sourceURL.stopAccessingSecurityScopedResource() } }
        guard !sourceURL.hasDirectoryPath else { throw VaultError.unreadableFile(sourceURL) }
        let values = try sourceURL.resourceValues(forKeys: [.contentTypeKey, .fileSizeKey])
        let importedName = sanitizedFileName(originalName ?? sourceURL.lastPathComponent)
        let type = contentType ?? UTType(filenameExtension: URL(fileURLWithPath: importedName).pathExtension)
            ?? values.contentType
            ?? UTType(filenameExtension: sourceURL.pathExtension)
            ?? .data
        let plainSize = Int64(values.fileSize ?? 0)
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
            // Encrypt in one read pass — the plaintext hash needed for the
            // contentHash falls out of the encryption stream — and only then
            // classify duplicates. Hash-pass + encrypt-pass made every import
            // read the source twice.
            let provisionalURL = objectsURL(in: root).appendingPathComponent(blobName)
            let encryptedSize: Int64
            let contentHash: String
            do {
                (encryptedSize, contentHash) = try VaultCrypto.encryptFileReturningPlaintextHash(
                    at: sourceURL,
                    to: provisionalURL,
                    key: key,
                    purpose: "blob:\(id.uuidString)"
                )
            } catch {
                try? FileManager.default.removeItem(at: provisionalURL)
                throw error
            }
            let duplicateIndex = DuplicateIndex(entries: manifest.entries)
            let duplicateMatch = duplicateIndex.match(
                contentHash: contentHash,
                imageFingerprint: fingerprint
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
            if isDuplicate, blobURL != provisionalURL {
                try FileManager.default.moveItem(at: provisionalURL, to: blobURL)
            }
            var thumbnailURL: URL?
            do {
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
                let importedKind = kind(for: type, fileName: importedName)
                manifest.entries.insert(VaultEntry(
                    id: id,
                    originalName: importedName,
                    contentTypeIdentifier: type.identifier,
                    importedAt: Date(),
                    plainByteCount: plainSize,
                    encryptedByteCount: encryptedSize,
                    blobName: blobName,
                    kind: importedKind,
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
                    capturedAt: capturedAt,
                    sourceURL: capturedSourceURL,
                    sourceApplication: sourceApplication,
                    pendingCompressionChoice: isDuplicate ? nil : VaultStorageOptimization.importCompressionChoice(kind: importedKind, contentType: type, requested: compressionChoice),
                    storageOptimizationVersion: isDuplicate ? nil : VaultStorageOptimization.importedVersion(kind: importedKind, contentType: type)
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

    @concurrent
    static func prepareImport(
        _ operation: @Sendable () throws -> VaultManifest
    ) async throws -> VaultManifest {
        try Task.checkCancellation()
        return try operation()
    }

    static func reconcilePreparedImport(
        _ prepared: VaultManifest,
        baseline: VaultManifest,
        current: VaultManifest,
        folderURL: URL
    ) throws -> VaultManifest {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            var prepared = prepared
            let baselineIDs = Set(baseline.entries.map(\.id))
            let baselineFolderIDs = Set((baseline.folders ?? []).map(\.id))
            let checkLinks = prepared.entries.contains { !baselineIDs.contains($0.id) && ($0.kind == .link || $0.isWebPageArchive) }
            var duplicateIndex = DuplicateIndex(entries: current.entries, indexLinks: checkLinks)
            var destinations = current
            for index in prepared.entries.indices where !baselineIDs.contains(prepared.entries[index].id) {
                let entry = prepared.entries[index]
                let match = entry.contentHash.flatMap {
                    duplicateIndex.match(contentHash: $0, imageFingerprint: entry.imageFingerprint,
                                         link: checkLinks ? SavedLinkIdentity.key(for: entry) : nil)
                }
                guard entry.ephemeralDuplicate || match != nil else {
                    duplicateIndex.insert(entry)
                    continue
                }
                let destination = ensureDuplicatesFolder(in: &destinations)
                if !entry.ephemeralDuplicate {
                    try ensureEphemeralDuplicatesDirectory()
                    for name in associatedBlobNames(for: entry) {
                        let source = objectsURL(in: root).appendingPathComponent(name)
                        let staging = ephemeralDuplicatesDirectory().appendingPathComponent(name)
                        // A blob already in the staging directory under this
                        // name is a leftover of the same import attempt. Keep
                        // it and drop the source copy instead of failing the
                        // whole import with a "same name already exists" alert.
                        if FileManager.default.fileExists(atPath: staging.path) {
                            try? FileManager.default.removeItem(at: source)
                            continue
                        }
                        do {
                            try FileManager.default.moveItem(at: source, to: staging)
                        } catch let error as CocoaError where error.code == .fileWriteFileExists {
                            try? FileManager.default.removeItem(at: source)
                        }
                    }
                }
                prepared.entries[index].folderID = destination
                prepared.entries[index].isEphemeralDuplicate = true
                prepared.entries[index].pendingCompressionChoice = nil
                if let match {
                    prepared.entries[index].duplicateOfEntryID = match.entryID
                    prepared.entries[index].duplicateSimilarity = match.similarity
                }
            }
            let duplicateIDs = Set(prepared.entries.filter(\.ephemeralDuplicate).map(\.id))
            if var folders = prepared.folders {
                for index in folders.indices {
                    if let coverID = folders[index].coverEntryID, duplicateIDs.contains(coverID) {
                        folders[index].coverEntryID = nil
                    }
                }
                prepared.folders = folders
            }
            let usedFolderIDs = Set(prepared.entries.compactMap(\.folderID))
            prepared.folders?.removeAll {
                !baselineFolderIDs.contains($0.id) && $0.parentID == nil
                    && $0.name.caseInsensitiveCompare("Duplicates") == .orderedSame && !usedFolderIDs.contains($0.id)
            }
            let preparedFolderIDs = Set((prepared.folders ?? []).map(\.id))
            for folder in destinations.folders ?? [] where usedFolderIDs.contains(folder.id) && !preparedFolderIDs.contains(folder.id) {
                prepared.folders = (prepared.folders ?? []) + [folder]
            }
            return prepared
        }
    }

    static func mergingPreparedImport(
        _ prepared: VaultManifest,
        baseline: VaultManifest,
        into current: VaultManifest
    ) -> VaultManifest {
        var merged = current
        let baselineEntryIDs = Set(baseline.entries.map(\.id))
        let existingEntryIDs = Set(current.entries.map(\.id)).union(current.purgedEntryIDs ?? [])
        let baselineFolders = Dictionary(uniqueKeysWithValues: (baseline.folders ?? []).map { ($0.id, $0) })
        let deletedFolderIDs = Set(current.deletedFolderIDs ?? [])
        var folders = current.folders ?? []
        var folderIDs = Set(folders.map(\.id))
        for folder in prepared.folders ?? [] where !deletedFolderIDs.contains(folder.id) {
            if let baselineFolder = baselineFolders[folder.id] {
                guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { continue }
                if folders[index].name == baselineFolder.name { folders[index].name = folder.name }
                if folders[index].parentID == baselineFolder.parentID { folders[index].parentID = folder.parentID }
                if folders[index].coverEntryID == baselineFolder.coverEntryID { folders[index].coverEntryID = folder.coverEntryID }
            } else if folderIDs.insert(folder.id).inserted {
                folders.append(folder)
            } else if let index = folders.firstIndex(where: { $0.id == folder.id }), folders[index].coverEntryID == nil {
                folders[index].coverEntryID = folder.coverEntryID
            }
        }
        for index in folders.indices {
            if let parentID = folders[index].parentID, !folderIDs.contains(parentID) {
                folders[index].parentID = nil
            }
        }
        merged.folders = folders
        let imported = prepared.entries.filter {
            !baselineEntryIDs.contains($0.id) && !existingEntryIDs.contains($0.id)
        }.map { entry in
            var entry = entry
            if let folderID = entry.folderID, !folderIDs.contains(folderID) { entry.folderID = nil }
            return entry
        }
        let preparedFingerprints = Dictionary(uniqueKeysWithValues: prepared.entries.filter {
            baselineEntryIDs.contains($0.id) && $0.imageFingerprint != nil
        }.map { ($0.id, $0) })
        for index in merged.entries.indices where merged.entries[index].imageFingerprint == nil {
            if let preparedEntry = preparedFingerprints[merged.entries[index].id],
               preparedEntry.contentHash == merged.entries[index].contentHash {
                merged.entries[index].imageFingerprint = preparedEntry.imageFingerprint
            }
        }
        merged.entries.insert(contentsOf: imported, at: 0)
        merged.updatedAt = Date()
        return merged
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
                        let id = UUID()
                        let blobName = "\(id.uuidString).vaultblob"
                        let thumbnail = thumbnailData(forFile: sourceURL, type: type)
                        let fingerprint = type.conforms(to: .image)
                            ? thumbnail.flatMap(VaultImageSimilarity.fingerprint(for:))
                            : nil
                        // Single read pass: the encrypt stream yields the
                        // plaintext hash used for duplicate classification.
                        let provisionalURL = objectsURL(in: root).appendingPathComponent(blobName)
                        let encryptedSize: Int64
                        let contentHash: String
                        do {
                            (encryptedSize, contentHash) = try VaultCrypto.encryptFileReturningPlaintextHash(
                                at: sourceURL,
                                to: provisionalURL,
                                key: key,
                                purpose: "blob:\(id.uuidString)"
                            )
                        } catch {
                            try? FileManager.default.removeItem(at: provisionalURL)
                            throw error
                        }
                        let duplicateMatch = duplicateIndex.match(
                            contentHash: contentHash,
                            imageFingerprint: fingerprint
                        )
                        let isDuplicate = duplicateMatch != nil
                        let destination = isDuplicate ? ensureDuplicatesFolder(in: &manifest) : destinationFolderID
                        if isDuplicate { try ensureEphemeralDuplicatesDirectory() }
                        let storageDirectory = isDuplicate ? ephemeralDuplicatesDirectory() : objectsURL(in: root)
                        let blobURL = storageDirectory.appendingPathComponent(blobName)
                        if isDuplicate, blobURL != provisionalURL {
                            try FileManager.default.moveItem(at: provisionalURL, to: blobURL)
                        }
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

    static func decryptedPreviewURL(for entry: VaultEntry, folderURL: URL, key: SymmetricKey, workingDirectory: URL? = nil) throws -> URL {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            let blobURL = storedBlobURL(for: entry, name: entry.blobName, root: root)
            if VaultCrypto.isStreamingBlob(at: blobURL) {
                let directory = workingDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("VaultPreviews", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let ext = URL(fileURLWithPath: entry.originalName).pathExtension
                let destination = directory.appendingPathComponent("\(entry.id.uuidString).\(ext.isEmpty ? "bin" : ext)")
                try? FileManager.default.removeItem(at: destination)
                try VaultCrypto.decryptFile(at: blobURL, to: destination, key: key, purpose: "blob:\(entry.id.uuidString)")
                return destination
            }
            let encrypted = try Data(contentsOf: blobURL)
            let data = try VaultCrypto.decryptBlob(encrypted, key: key, purpose: "blob:\(entry.id.uuidString)")
            if let workingDirectory {
                try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
                let destination = workingDirectory.appendingPathComponent(sanitizedFileName(entry.originalName))
                try data.write(to: destination, options: [.atomic, .completeFileProtection])
                return destination
            }
            return try previewURL(for: entry, data: data)
        }
    }

    /// Resolves an entry's blob file URL under `folderURL` without starting
    /// or stopping security-scoped access. Most callers should go through
    /// `withAccess`; this exists for callers that need scoped access to
    /// outlive a single call (e.g. `VaultVideoResourceLoaderDelegate`, which
    /// holds the blob open for an entire streaming playback session).
    static func blobFileURL(for entry: VaultEntry, folderURL: URL) -> URL {
        storedBlobURL(for: entry, name: entry.blobName, root: folderURL)
    }

    static func isThumbnailAvailableLocally(for entry: VaultEntry, folderURL: URL) -> Bool {
        guard let name = entry.thumbnailBlobName else { return false }
        return (try? VaultFileAccess.withAccess(to: folderURL) { root in
            let url = storedBlobURL(for: entry, name: name, root: root)
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            let values = try? url.resourceValues(forKeys: [
                .isUbiquitousItemKey,
                .ubiquitousItemDownloadingStatusKey,
                .fileSizeKey
            ])
            if values?.isUbiquitousItem == true,
               values?.ubiquitousItemDownloadingStatus == .notDownloaded {
                return false
            }
            return (values?.fileSize ?? 0) > 0
        }) ?? false
    }

    /// A blob's location in the iCloud mirror. The mirror holds
    /// byte-identical encrypted copies under the same `objects/` names as
    /// local storage, so a streaming reader can play the mirror copy in
    /// place — including as an undownloaded placeholder — without hydrating
    /// local storage first.
    static func mirrorBlobURL(for entry: VaultEntry, cloudRoot: URL) -> URL {
        objectsURL(in: cloudRoot).appendingPathComponent(entry.blobName)
    }

    /// Fire-and-forget warm-up for a blob that may still be an iCloud Drive
    /// placeholder: asks the system to start fetching it so streaming reads
    /// don't cold-start the download themselves. No-op for plain local files.
    static func requestDownloadIfNeeded(at url: URL) {
        if (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        }
    }

    static func decryptedThumbnailURL(for entry: VaultEntry, folderURL: URL, key: SymmetricKey, allowsCloudDownload: Bool = true) throws -> URL? {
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
                if allowsCloudDownload { try FileManager.default.startDownloadingUbiquitousItem(at: source) }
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
                || entry.isSocialPostArchive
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
                let reviewURL = ephemeralDuplicatesDirectory().appendingPathComponent(entry.blobName)
                let trashURL = localTrashDirectory().appendingPathComponent(entry.blobName)
                return FileManager.default.fileExists(atPath: reviewURL.path)
                    || FileManager.default.fileExists(atPath: trashURL.path)
            }
            let cloudURL = objectsURL(in: root).appendingPathComponent(entry.blobName)
            if !FileManager.default.fileExists(atPath: cloudURL.path) {
                return FileManager.default.fileExists(atPath: localTrashBlobURL(for: entry).path)
            }
            let keys: Set<URLResourceKey> = [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .fileSizeKey]
            let values = try cloudURL.resourceValues(forKeys: keys)
            if values.isUbiquitousItem == true {
                // A nil status is common for a fully materialized file in the app's
                // ubiquity container. Only an explicit not-downloaded state should
                // suppress thumbnail work and avoid triggering a bulk cloud fetch.
                return values.ubiquitousItemDownloadingStatus != .notDownloaded
            }
            // An interrupted cloud copy leaves an empty or truncated mirror file.
            // Treating it as available is what let compression run against an
            // empty body and made thumbnails undecryptable, so report it missing
            // and let the next hydrate pass repair it.
            if entry.encryptedByteCount > 0 {
                return Int64(values.fileSize ?? 0) == entry.encryptedByteCount
            }
            return true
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
                    if name != entry.blobName,
                       !FileManager.default.fileExists(atPath: url.path),
                       !VaultSyncService.hasCloudPlaceholder(at: url) { continue }
                    if try VaultSyncService.cloudDownloadIsPending(at: url) {
                        try FileManager.default.startDownloadingUbiquitousItem(at: url)
                    }
                }
            }
        }
    }

    /// The only move-to-trash operation in the app. Every entry — including
    /// ephemeral duplicates staged in the review folder — keeps its manifest
    /// entry with `deletedAt` set; only the encrypted blobs move, from their
    /// storage location into the local encrypted trash.
    static func moveToTrash(
        ids: Set<UUID>,
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest
    ) throws -> VaultManifest {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            try ensureLocalTrashDirectory()
            var manifest = currentManifest
            for entry in manifest.entries where ids.contains(entry.id) && entry.ephemeralDuplicate {
                for name in associatedBlobNames(for: entry) {
                    let reviewURL = ephemeralDuplicatesDirectory().appendingPathComponent(name)
                    let trashURL = localTrashDirectory().appendingPathComponent(name)
                    if FileManager.default.fileExists(atPath: reviewURL.path) {
                        try replaceCopy(from: reviewURL, to: trashURL)
                    }
                }
            }
            for index in manifest.entries.indices where ids.contains(manifest.entries[index].id) {
                let entry = manifest.entries[index]
                if !entry.ephemeralDuplicate {
                    for name in associatedBlobNames(for: entry) {
                        let cloudURL = objectsURL(in: root).appendingPathComponent(name)
                        let localURL = localTrashDirectory().appendingPathComponent(name)
                        if FileManager.default.fileExists(atPath: cloudURL.path) { try replaceCopy(from: cloudURL, to: localURL) }
                    }
                }
                manifest.entries[index].deletedAt = Date()
            }
            removeDuplicatesFolderIfEmpty(from: &manifest)
            manifest.updatedAt = Date()
            try writeManifest(manifest, in: root, key: key)
            for entry in manifest.entries where ids.contains(entry.id) {
                for name in associatedBlobNames(for: entry) {
                    if entry.ephemeralDuplicate {
                        try? FileManager.default.removeItem(at: ephemeralDuplicatesDirectory().appendingPathComponent(name))
                        continue
                    }
                    let cloudURL = objectsURL(in: root).appendingPathComponent(name)
                    if FileManager.default.fileExists(atPath: cloudURL.path) { try FileManager.default.removeItem(at: cloudURL) }
                }
            }
            return manifest
        }
    }

    static func restoreFromTrash(
        ids: Set<UUID>,
        folderIDs: Set<UUID> = [],
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest
    ) throws -> VaultManifest {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            try ensureVaultDirectories(in: root)
            var manifest = currentManifest
            if manifest.entries.contains(where: { ids.contains($0.id) && $0.ephemeralDuplicate }) {
                try ensureEphemeralDuplicatesDirectory()
            }
            for index in manifest.entries.indices where ids.contains(manifest.entries[index].id) {
                let entry = manifest.entries[index]
                for name in associatedBlobNames(for: entry) {
                    let localURL = localTrashDirectory().appendingPathComponent(name)
                    // Ephemeral duplicates return to review storage so a
                    // restore puts them back exactly where discarding found
                    // them; everything else returns to cloud objects.
                    let destinationURL = entry.ephemeralDuplicate
                        ? ephemeralDuplicatesDirectory().appendingPathComponent(name)
                        : objectsURL(in: root).appendingPathComponent(name)
                    if !FileManager.default.fileExists(atPath: destinationURL.path), FileManager.default.fileExists(atPath: localURL.path) {
                        try replaceCopy(from: localURL, to: destinationURL)
                    }
                }
                manifest.entries[index].deletedAt = nil
            }
            for index in (manifest.folders ?? []).indices where folderIDs.contains(manifest.folders![index].id) {
                manifest.folders![index].deletedAt = nil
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

    /// The only permanent-delete operation in the app. Removes entries from
    /// the manifest, tombstones their IDs so sync merges cannot resurrect
    /// them, and deletes their encrypted blobs everywhere they are stored.
    /// View-model callers must route through the trash (deletedAt) before
    /// invoking this; direct store callers are limited to internal
    /// bookkeeping such as replaced covers.
    static func permanentlyDelete(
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
            // Entries already in Trash (deletedAt set) are not cleanup's to
            // discard — they rest there until restored or permanently deleted.
            let discarded = manifest.entries.filter {
                $0.deletedAt == nil
                    && ($0.ephemeralDuplicate || ($0.folderID.map(duplicateFolderIDs.contains) == true))
            }

            guard !discarded.isEmpty || !duplicateFolderIDs.isEmpty else { return currentManifest }
            let discardedIDs = Set(discarded.map(\.id))
            manifest.entries.removeAll { discardedIDs.contains($0.id) }
            let remainingFolderIDs = Set(manifest.entries.compactMap(\.folderID))
            let removedFolderIDs = duplicateFolderIDs.subtracting(remainingFolderIDs)
            manifest.folders?.removeAll { removedFolderIDs.contains($0.id) }
            manifest.purgedEntryIDs = Array(Set(manifest.purgedEntryIDs ?? []).union(discardedIDs))
            manifest.deletedFolderIDs = Array(Set(manifest.deletedFolderIDs ?? []).union(removedFolderIDs))
            manifest.updatedAt = Date()
            try writeManifest(manifest, in: root, key: key)
            for entry in discarded { removeStoredFiles(for: entry, root: root) }
            try? FileManager.default.removeItem(at: ephemeralDuplicatesDirectory())
            return manifest
        }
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
        currentManifest: VaultManifest,
        preserveOriginalName: Bool = false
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
            if preserveOriginalName {
                // Self-authored documents (notes) keep the name they were
                // imported with; a runtime-declared UTType carries no filename
                // extension, so the usual rename below would produce ".bin".
                repaired.originalName = entry.originalName
            } else {
                let ext = contentType.preferredFilenameExtension ?? "bin"
                var baseName = URL(fileURLWithPath: repaired.originalName).deletingPathExtension().lastPathComponent
                if baseName.isEmpty { baseName = "Recovered-Media" }
                repaired.originalName = "\(baseName).\(ext)"
            }
            repaired.contentTypeIdentifier = contentType.identifier
            repaired.kind = preserveOriginalName ? kind(for: contentType, fileName: entry.originalName) : kind(for: contentType)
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

                var replacementThumbnailData = payload.thumbnailData
                if replacementThumbnailData == nil, payload.contentType == .contextSocialPost {
                    let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(SocialPostArchiveService.fileExtension)")
                    if (try? payload.data.write(to: tempFile)) != nil {
                        replacementThumbnailData = SocialPostArchiveService.thumbnailData(forArchiveAt: tempFile)
                        try? FileManager.default.removeItem(at: tempFile)
                    }
                }
                if let thumbnail = replacementThumbnailData {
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
        currentManifest: VaultManifest,
        persistManifest: Bool = true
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
                if persistManifest {
                    try writeManifest(manifest, in: root, key: key)

                    try? FileManager.default.removeItem(at: objectsURL(in: root).appendingPathComponent(entry.blobName))
                    if let oldThumbnail = entry.thumbnailBlobName {
                        try? FileManager.default.removeItem(at: objectsURL(in: root).appendingPathComponent(oldThumbnail))
                        VaultThumbnailCache.remove(entryID: entry.id, thumbnailBlobName: oldThumbnail)
                    }
                }
                return manifest
            } catch {
                try? FileManager.default.removeItem(at: replacementBlobURL)
                if let replacementThumbnailURL { try? FileManager.default.removeItem(at: replacementThumbnailURL) }
                throw error
            }
        }
    }

    static func applyingCompressedFile(_ prepared: VaultEntry, to current: VaultEntry) -> VaultEntry {
        var updated = current
        let stem = URL(fileURLWithPath: current.originalName).deletingPathExtension().lastPathComponent
        let ext = URL(fileURLWithPath: prepared.originalName).pathExtension
        updated.originalName = ext.isEmpty ? stem : "\(stem).\(ext)"
        updated.contentTypeIdentifier = prepared.contentTypeIdentifier
        updated.plainByteCount = prepared.plainByteCount
        updated.encryptedByteCount = prepared.encryptedByteCount
        updated.blobName = prepared.blobName
        updated.kind = prepared.kind
        updated.contentHash = prepared.contentHash
        updated.thumbnailBlobName = prepared.thumbnailBlobName
        updated.pendingCompressionChoice = nil
        return updated
    }

    /// Re-encrypts an existing body with compact encoding under new blob
    /// names. The thumbnail is sealed per entry, not per file name, so it is
    /// copied byte-for-byte; the originals stay intact until the swap commits.
    static func reencodedEntryBlob(_ entry: VaultEntry, folderURL: URL, key: SymmetricKey, workingDirectory: URL) throws -> VaultEntry {
        let plaintext = try decryptedPreviewURL(for: entry, folderURL: folderURL, key: key, workingDirectory: workingDirectory)
        return try VaultFileAccess.withAccess(to: folderURL) { root in
            let objects = objectsURL(in: root)
            let blobName = "\(UUID().uuidString).vaultblob"
            let blobURL = objects.appendingPathComponent(blobName)
            var thumbnailURL: URL?
            do {
                let encoded = try VaultCrypto.encryptFileReturningPlaintextHash(
                    at: plaintext,
                    to: blobURL,
                    key: key,
                    purpose: "blob:\(entry.id.uuidString)",
                    compactEncoding: true
                )
                var prepared = entry
                prepared.blobName = blobName
                prepared.encryptedByteCount = encoded.encryptedByteCount
                prepared.contentHash = encoded.contentHash
                if let oldThumbnail = entry.thumbnailBlobName {
                    let source = storedBlobURL(for: entry, name: oldThumbnail, root: root)
                    if FileManager.default.fileExists(atPath: source.path) {
                        let name = "\(UUID().uuidString).thumb.vaultblob"
                        let url = objects.appendingPathComponent(name)
                        try FileManager.default.copyItem(at: source, to: url)
                        thumbnailURL = url
                        prepared.thumbnailBlobName = name
                    }
                }
                return prepared
            } catch {
                try? FileManager.default.removeItem(at: blobURL)
                if let thumbnailURL { try? FileManager.default.removeItem(at: thumbnailURL) }
                throw error
            }
        }
    }

    static func discardUnreferencedReplacement(_ entry: VaultEntry, folderURL: URL, manifest: VaultManifest) {
        let referenced = Set(manifest.entries.flatMap { associatedBlobNames(for: $0) })
        guard associatedBlobNames(for: entry).allSatisfy({ !referenced.contains($0) }) else { return }
        try? VaultFileAccess.withAccess(to: folderURL) { root in
            removeStoredFiles(for: entry, root: root)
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

    /// Decrypted previews and thumbnails outlive their in-memory caches, so a
    /// long session left plaintext copies behind. Nothing reads them once the
    /// vault is locked.
    static func removeDecryptedScratchFiles() {
        let temporary = FileManager.default.temporaryDirectory
        for name in ["VaultPreviews", "VaultThumbnails"] {
            try? FileManager.default.removeItem(at: temporary.appendingPathComponent(name, isDirectory: true))
        }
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
        if contentType.identifier == UTType.contextBitcoinWallet.identifier {
            return .wallet
        }
        if contentType.identifier == UTType.contextNote.identifier {
            return .note
        }
        if contentType.identifier == UTType.contextPage.identifier {
            return .document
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
        case BitcoinWalletService.fileExtension: return .wallet
        case VaultNoteService.fileExtension, "md", "markdown", "mdown", "mkd": return .note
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
        private let indexLinks: Bool
        private var entryIDByLink: [String: UUID] = [:]
        private var entryIDByHash: [String: UUID] = [:]
        private var photos: [UUID: VaultImageFingerprint] = [:]
        /// Perceptual candidates are bucketed by each byte of the 64-bit
        /// difference hash. A match at the duplicate threshold allows at most
        /// seven differing bits, so one of the eight bytes must be identical.
        private var bucketsByByte: [UInt16: Set<UUID>] = [:]

        init(entries: [VaultEntry], indexLinks: Bool = false) {
            self.indexLinks = indexLinks
            for entry in entries where entry.deletedAt == nil && !entry.ephemeralDuplicate {
                insert(entry)
            }
        }

        private static func bucketKeys(for fingerprint: VaultImageFingerprint) -> [UInt16]? {
            guard let hash = UInt64(fingerprint.differenceHash, radix: 16) else { return nil }
            return (0..<8).map { byte in
                UInt16(byte) << 8 | UInt16((hash >> (UInt64(byte) * 8)) & 0xFF)
            }
        }

        mutating func insert(_ entry: VaultEntry) {
            if indexLinks, let key = SavedLinkIdentity.key(for: entry) { entryIDByLink[key] = entry.id }
            if let hash = entry.contentHash { entryIDByHash[hash] = entry.id }
            if entry.kind == .photo, let fingerprint = entry.imageFingerprint,
               let keys = Self.bucketKeys(for: fingerprint) {
                photos[entry.id] = fingerprint
                for key in keys { bucketsByByte[key, default: []].insert(entry.id) }
            }
        }

        func match(contentHash: String, imageFingerprint: VaultImageFingerprint?, link: String? = nil) -> DuplicateMatch? {
            if let link, let id = entryIDByLink[link] { return DuplicateMatch(entryID: id, similarity: 1) }
            if let id = entryIDByHash[contentHash] { return DuplicateMatch(entryID: id, similarity: 1) }
            guard let imageFingerprint, let keys = Self.bucketKeys(for: imageFingerprint) else { return nil }
            var candidates = Set<UUID>()
            for key in keys { candidates.formUnion(bucketsByByte[key] ?? []) }
            let closest = candidates.lazy.compactMap { entryID -> DuplicateMatch? in
                guard let existing = photos[entryID] else { return nil }
                return DuplicateMatch(
                    entryID: entryID,
                    similarity: VaultImageSimilarity.similarity(imageFingerprint, existing)
                )
            }.max { $0.similarity < $1.similarity }
            guard let closest, closest.similarity >= VaultImageSimilarity.duplicateThreshold else { return nil }
            return closest
        }
    }

    /// Older manifests predate perceptual fingerprints. Decrypt only their
    /// small encrypted thumbnails during import so existing photos can
    /// participate without loading full-resolution originals into memory.
    private static func backfillImageFingerprints(
        in manifest: inout VaultManifest,
        root: URL,
        key: SymmetricKey
    ) {
        // Runs once per imported file. Without a budget a large library made
        // every file in a bulk import decrypt thousands of thumbnails, which
        // is what pushed big multi-file imports over the memory limit.
        var budget = 64
        for index in manifest.entries.indices {
            guard budget > 0 else { break }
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
            budget -= 1
            manifest.entries[index].imageFingerprint = fingerprint
        }
    }

    private static func isDuplicateImport(
        contentHash: String,
        fileName: String,
        metadata: BookImportMetadata?,
        manifest: VaultManifest
    ) -> Bool {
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
            let reviewURL = ephemeralDuplicatesDirectory().appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: reviewURL.path) { return reviewURL }
            // A trashed ephemeral duplicate's blobs live in the encrypted trash.
            return localTrashDirectory().appendingPathComponent(name)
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
           let image = VaultImageLoader.downsampledImage(from: data, maxPixelSize: VaultThumbnailFormat.maxPixelSize) {
            return (
                image.jpegData(compressionQuality: VaultThumbnailFormat.jpegQuality),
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
            return videoThumbnailData(at: url)
        }
        if type == .contextSocialPost
            || url.pathExtension.caseInsensitiveCompare(SocialPostArchiveService.fileExtension) == .orderedSame {
            return SocialPostArchiveService.thumbnailData(forArchiveAt: url)
        }
        if url.pathExtension.lowercased() == "cbz",
           let paths = try? BookArchiveService.comicPagePaths(at: url),
           let path = paths.first,
           let data = try? BookArchiveService.extractComicPage(at: path, from: url),
           let image = VaultImageLoader.downsampledImage(from: data, maxPixelSize: VaultThumbnailFormat.maxPixelSize) {
            return image.jpegData(compressionQuality: VaultThumbnailFormat.jpegQuality)
        }
        return nil
    }

    static func videoThumbnailData(at url: URL) -> Data? {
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
