import Foundation

/// Mirrors the local encrypted vault into iCloud without putting iCloud on
/// the import critical path. The local directory remains the source of truth
/// while an operation is in progress; the cloud copy is only a later backup
/// and cross-device handoff.
enum VaultSyncService {
    struct SyncResult: Equatable, Sendable {
        let copiedFileCount: Int
        let removedFileCount: Int
        let copiedByteCount: Int64
    }

    private static let objectsDirectoryName = "objects"
    private static let manifestFileName = VaultManifest.fileName
    private static let configFileName = VaultConfig.fileName
    private static let manifestJournalName = ".manifest.pending"
    private static let restoreMarkerName = ".cloud-restore.pending"

    /// Restores only the small encrypted control files needed to open an
    /// existing iCloud vault. Object bodies stay in iCloud until a visible or
    /// explicitly opened item asks for them, so launch never waits for a whole
    /// library download.
    static func restoreLocalMirrorIfNeeded(localRoot: URL, cloudRoot: URL) throws -> Bool {
        guard !VaultStore.vaultExists(in: localRoot), VaultStore.vaultExists(in: cloudRoot) else {
            return false
        }

        try FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: localRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true),
            withIntermediateDirectories: true
        )

        let marker = localRoot.appendingPathComponent(restoreMarkerName)
        if !FileManager.default.fileExists(atPath: marker.path) {
            try Data().write(to: marker, options: [.atomic, .completeFileProtection])
        }

        let sourceJournal = cloudRoot.appendingPathComponent(manifestJournalName)
        if FileManager.default.fileExists(atPath: sourceJournal.path) {
            _ = try copyIfChanged(
                from: sourceJournal,
                to: localRoot.appendingPathComponent(manifestJournalName)
            )
        }

        // Config is the vault-existence sentinel, so copy it last. If the app
        // is interrupted before then, the next launch safely retries instead
        // of treating an incomplete metadata restore as an openable vault.
        _ = try copyIfChanged(
            from: cloudRoot.appendingPathComponent(manifestFileName),
            to: localRoot.appendingPathComponent(manifestFileName)
        )
        _ = try copyIfChanged(
            from: cloudRoot.appendingPathComponent(configFileName),
            to: localRoot.appendingPathComponent(configFileName)
        )
        return true
    }

    /// Materializes only the requested encrypted entries from the cloud mirror.
    /// Callers use this for an opened item or an explicit folder download.
    static func hydrate(
        entries: [VaultEntry],
        allEntries: [VaultEntry],
        localRoot: URL,
        cloudRoot: URL
    ) throws -> SyncResult {
        let result = try hydrateBlobNames(
            Set(entries.filter { !$0.ephemeralDuplicate }.flatMap(associatedBlobNames(for:))),
            localRoot: localRoot,
            cloudRoot: cloudRoot
        )
        try finishRestoreIfComplete(allEntries: allEntries, localRoot: localRoot)
        return result
    }

    /// Materializes a lightweight derivative without pulling the full original
    /// into local storage merely because its cell became visible.
    static func hydrateThumbnail(
        for entry: VaultEntry,
        allEntries: [VaultEntry],
        localRoot: URL,
        cloudRoot: URL
    ) throws -> Bool {
        guard !entry.ephemeralDuplicate, let thumbnailBlobName = entry.thumbnailBlobName else {
            return false
        }
        let result = try hydrateBlobNames(
            [thumbnailBlobName],
            localRoot: localRoot,
            cloudRoot: cloudRoot
        )
        try finishRestoreIfComplete(allEntries: allEntries, localRoot: localRoot)
        return result.copiedFileCount > 0
            || FileManager.default.fileExists(
                atPath: localRoot
                    .appendingPathComponent(objectsDirectoryName, isDirectory: true)
                    .appendingPathComponent(thumbnailBlobName)
                    .path
            )
    }

    /// Copies local encrypted files to the iCloud mirror. Objects are copied
    /// before the encrypted manifest so a remote reader never sees a new
    /// manifest before its referenced blobs have at least been handed to
    /// iCloud's file provider.
    static func synchronize(localRoot: URL, cloudRoot: URL) throws -> SyncResult {
        guard VaultStore.vaultExists(in: localRoot) else {
            throw VaultError.missingVault
        }
        try FileManager.default.createDirectory(at: cloudRoot, withIntermediateDirectories: true)
        let restorePending = FileManager.default.fileExists(
            atPath: localRoot.appendingPathComponent(restoreMarkerName).path
        )
        return try copyVault(from: localRoot, to: cloudRoot, removeOrphans: !restorePending)
    }

    static func isCloudRestorePending(localRoot: URL) -> Bool {
        FileManager.default.fileExists(atPath: localRoot.appendingPathComponent(restoreMarkerName).path)
    }

    private static func hydrateBlobNames(
        _ names: Set<String>,
        localRoot: URL,
        cloudRoot: URL
    ) throws -> SyncResult {
        let sourceObjects = cloudRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true)
        let destinationObjects = localRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: destinationObjects, withIntermediateDirectories: true)

        var copiedFiles = 0
        var copiedBytes: Int64 = 0
        for name in names.sorted() {
            let source = sourceObjects.appendingPathComponent(name)
            let destination = destinationObjects.appendingPathComponent(name)
            guard !FileManager.default.fileExists(atPath: destination.path),
                  FileManager.default.fileExists(atPath: source.path) else {
                continue
            }
            if (try? source.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true {
                try? FileManager.default.startDownloadingUbiquitousItem(at: source)
            }
            if try copyIfChanged(from: source, to: destination) {
                copiedFiles += 1
                copiedBytes += Int64((try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        return SyncResult(copiedFileCount: copiedFiles, removedFileCount: 0, copiedByteCount: copiedBytes)
    }

    private static func finishRestoreIfComplete(allEntries: [VaultEntry], localRoot: URL) throws {
        let marker = localRoot.appendingPathComponent(restoreMarkerName)
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        let objects = localRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true)
        let expectedNames = Set(
            allEntries
                .filter { !$0.ephemeralDuplicate && $0.deletedAt == nil }
                .flatMap(associatedBlobNames(for:))
        )
        guard expectedNames.allSatisfy({
            FileManager.default.fileExists(atPath: objects.appendingPathComponent($0).path)
        }) else { return }
        try FileManager.default.removeItem(at: marker)
    }

    private static func associatedBlobNames(for entry: VaultEntry) -> [String] {
        [entry.blobName] + (entry.thumbnailBlobName.map { [$0] } ?? [])
    }

    private static func copyVault(from sourceRoot: URL, to destinationRoot: URL, removeOrphans: Bool) throws -> SyncResult {
        let sourceConfig = sourceRoot.appendingPathComponent(configFileName)
        let destinationConfig = destinationRoot.appendingPathComponent(configFileName)
        if FileManager.default.fileExists(atPath: destinationConfig.path),
           try vaultID(at: sourceConfig) != vaultID(at: destinationConfig) {
            throw VaultError.invalidVaultConfig
        }

        var copiedFiles = 0
        var removedFiles = 0
        var copiedBytes: Int64 = 0
        var orphanedDestinationFiles: [URL] = []

        let sourceObjects = sourceRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true)
        let destinationObjects = destinationRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: destinationObjects, withIntermediateDirectories: true)

        if FileManager.default.fileExists(atPath: sourceObjects.path) {
            let sourceFiles = try FileManager.default.contentsOfDirectory(
                at: sourceObjects,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ).filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }

            for sourceFile in sourceFiles {
                let destinationFile = destinationObjects.appendingPathComponent(sourceFile.lastPathComponent)
                let copied = try copyIfChanged(from: sourceFile, to: destinationFile)
                if copied {
                    copiedFiles += 1
                    copiedBytes += Int64((try? sourceFile.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
            }

            if removeOrphans {
                let sourceNames = Set(sourceFiles.map(\.lastPathComponent))
                let destinationFiles = try FileManager.default.contentsOfDirectory(
                    at: destinationObjects,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )
                for destinationFile in destinationFiles
                    where (try? destinationFile.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                    && !sourceNames.contains(destinationFile.lastPathComponent) {
                    orphanedDestinationFiles.append(destinationFile)
                }
            }
        }

        // A pending journal is intentionally copied before the final manifest.
        // VaultStore can use it to recover an interrupted local commit.
        let sourceJournal = sourceRoot.appendingPathComponent(manifestJournalName)
        if FileManager.default.fileExists(atPath: sourceJournal.path) {
            let destinationJournal = destinationRoot.appendingPathComponent(manifestJournalName)
            if try copyIfChanged(from: sourceJournal, to: destinationJournal) {
                copiedFiles += 1
                copiedBytes += Int64((try? sourceJournal.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }

        if try copyIfChanged(from: sourceConfig, to: destinationConfig) {
            copiedFiles += 1
            copiedBytes += Int64((try? sourceConfig.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }

        let sourceManifest = sourceRoot.appendingPathComponent(manifestFileName)
        let destinationManifest = destinationRoot.appendingPathComponent(manifestFileName)
        if try copyIfChanged(from: sourceManifest, to: destinationManifest) {
            copiedFiles += 1
            copiedBytes += Int64((try? sourceManifest.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }

        // Delete cloud-only blobs only after the new manifest is in place. If
        // the process is interrupted, the old mirror remains readable until
        // the next sync pass instead of pointing at missing objects.
        for destinationFile in orphanedDestinationFiles {
            try FileManager.default.removeItem(at: destinationFile)
            removedFiles += 1
        }

        return SyncResult(
            copiedFileCount: copiedFiles,
            removedFileCount: removedFiles,
            copiedByteCount: copiedBytes
        )
    }

    private static func copyIfChanged(from source: URL, to destination: URL) throws -> Bool {
        let sourceValues = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        if FileManager.default.fileExists(atPath: destination.path) {
            let destinationValues = try destination.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sameSize = sourceValues.fileSize == destinationValues.fileSize
            let sourceDate = sourceValues.contentModificationDate ?? .distantPast
            let destinationDate = destinationValues.contentModificationDate ?? .distantPast
            if sameSize && destinationDate >= sourceDate {
                return false
            }
        }

        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).partial-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.copyItem(at: source, to: temporary)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
        return true
    }

    private static func vaultID(at configURL: URL) throws -> UUID? {
        let data = try Data(contentsOf: configURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(VaultConfig.self, from: data).vaultId
    }
}
