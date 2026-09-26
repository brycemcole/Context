import CryptoKit
import UniformTypeIdentifiers
import XCTest
@testable import VaultApp

final class VaultBackupTests: XCTestCase {
    func testEncryptedBackupRoundTripPreservesThumbnailAndUserMetadata() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultBackupRoundTripTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let sourceRoot = base.appendingPathComponent("source", isDirectory: true)
        let targetRoot = base.appendingPathComponent("target", isDirectory: true)
        let archiveURL = base.appendingPathComponent("library.contextbackup")
        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        var sourceManifest = try VaultStore.createVault(in: sourceRoot, passphrase: "123456")
        let source = try VaultStore.unlockVault(in: sourceRoot, passphrase: "123456")
        let sourceFolder = VaultFolder(
            id: UUID(),
            name: "Archived References",
            createdAt: Date(timeIntervalSince1970: 1_699_999_000),
            iconName: "archivebox.fill",
            isPrivate: true,
            pinHash: "preserved-folder-pin-hash",
            automaticNamingEnabled: false,
            isFavorite: true,
            sortIndex: 3
        )
        sourceManifest.folders = [sourceFolder]
        let originalData = Data("complete social post archive".utf8)
        let thumbnailData = Data("encrypted thumbnail derivative".utf8)
        sourceManifest = try VaultStore.importPayloads(
            [ImportPayload(
                data: originalData,
                originalName: "archive.contextpost",
                contentType: .contextSocialPost,
                kind: .document,
                capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
                sourceURL: "https://www.reddit.com/r/example/comments/abc/archive/",
                sourceApplication: "Reddit",
                displayTitle: "archive_user",
                displaySubtitle: "A complete archived post",
                thumbnailData: thumbnailData
            )],
            folderURL: sourceRoot,
            key: source.1,
            currentManifest: sourceManifest,
            destinationFolderID: sourceFolder.id
        )

        var original = try XCTUnwrap(sourceManifest.entries.first)
        original.importedAt = Date(timeIntervalSince1970: 1_700_000_100)
        original.isFavorite = true
        original.tags = ["Reference", "Reddit"]
        original.userNotes = "Keep the original context."
        original.ocrText = "recognized words"
        original.ocrIndexedAt = Date(timeIntervalSince1970: 1_700_000_200)
        original.ocrVersion = 3
        original.transcriptText = "spoken words"
        original.transcriptIndexedAt = Date(timeIntervalSince1970: 1_700_000_300)
        original.transcriptVersion = 2
        original.lastPageIndex = 4
        original.readingSeconds = 75
        sourceManifest.entries[0] = original
        sourceManifest.folders?[0].coverEntryID = original.id

        try VaultBackupService.exportArchive(
            manifest: sourceManifest,
            folderURL: sourceRoot,
            key: source.1,
            passphrase: "a strong backup passphrase",
            to: archiveURL
        )

        let header = try VaultBackupService.inspect(archiveURL)
        XCTAssertEqual(header.entryCount, 1)
        XCTAssertEqual(header.version, 2)
        let contents = try VaultBackupService.decodeArchive(
            at: archiveURL,
            passphrase: "a strong backup passphrase"
        )
        let payloads = try VaultBackupService.importPayloads(from: contents)
        XCTAssertEqual(payloads.count, 1)
        XCTAssertEqual(payloads[0].data, originalData)
        XCTAssertEqual(payloads[0].thumbnailData, thumbnailData)
        XCTAssertEqual(payloads[0].restorationMetadata?.tags, ["Reference", "Reddit"])
        XCTAssertEqual(payloads[0].restorationMetadata?.transcriptText, "spoken words")

        let targetManifest = try VaultStore.createVault(in: targetRoot, passphrase: "654321")
        let target = try VaultStore.unlockVault(in: targetRoot, passphrase: "654321")
        let restoredManifest = try VaultStore.importPayloads(
            payloads,
            folderURL: targetRoot,
            key: target.1,
            currentManifest: targetManifest,
            restorationFolders: contents.manifest.folders ?? []
        )
        let restored = try XCTUnwrap(restoredManifest.entries.first)
        let restoredFolder = try XCTUnwrap(
            restoredManifest.folders?.first(where: { $0.id == sourceFolder.id })
        )

        XCTAssertNotEqual(restored.id, original.id)
        XCTAssertNotEqual(restored.blobName, original.blobName)
        XCTAssertEqual(restored.importedAt, original.importedAt)
        XCTAssertTrue(restored.favorite)
        XCTAssertEqual(restored.tags, original.tags)
        XCTAssertEqual(restored.userNotes, original.userNotes)
        XCTAssertEqual(restored.ocrText, original.ocrText)
        XCTAssertEqual(restored.transcriptText, original.transcriptText)
        XCTAssertEqual(restored.lastPageIndex, original.lastPageIndex)
        XCTAssertEqual(restored.readingSeconds, original.readingSeconds)
        XCTAssertEqual(restored.folderID, sourceFolder.id)
        XCTAssertNotNil(restored.thumbnailBlobName)
        XCTAssertEqual(restoredFolder.name, sourceFolder.name)
        XCTAssertEqual(restoredFolder.iconName, sourceFolder.iconName)
        XCTAssertEqual(restoredFolder.pinHash, sourceFolder.pinHash)
        XCTAssertTrue(restoredFolder.privateFolder)
        XCTAssertTrue(restoredFolder.favorite)
        XCTAssertEqual(restoredFolder.coverEntryID, restored.id)
        XCTAssertEqual(
            try VaultStore.decryptEntry(restored, folderURL: targetRoot, key: target.1),
            originalData
        )
        let restoredThumbnailURL = try XCTUnwrap(
            VaultStore.decryptedThumbnailURL(for: restored, folderURL: targetRoot, key: target.1)
        )
        XCTAssertEqual(try Data(contentsOf: restoredThumbnailURL), thumbnailData)
    }

    func testBackupExportFailsInsteadOfSilentlyDroppingUnreadableEntry() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultBackupCompletenessTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let sourceRoot = base.appendingPathComponent("source", isDirectory: true)
        let archiveURL = base.appendingPathComponent("incomplete.contextbackup")
        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        var manifest = try VaultStore.createVault(in: sourceRoot, passphrase: "123456")
        let source = try VaultStore.unlockVault(in: sourceRoot, passphrase: "123456")
        manifest = try VaultStore.importPayloads(
            [ImportPayload(
                data: Data("must not be omitted".utf8),
                originalName: "important.txt",
                contentType: .plainText,
                kind: .document
            )],
            folderURL: sourceRoot,
            key: source.1,
            currentManifest: manifest
        )
        let entry = try XCTUnwrap(manifest.entries.first)
        try FileManager.default.removeItem(
            at: sourceRoot.appendingPathComponent("objects", isDirectory: true)
                .appendingPathComponent(entry.blobName)
        )

        XCTAssertThrowsError(try VaultBackupService.exportArchive(
            manifest: manifest,
            folderURL: sourceRoot,
            key: source.1,
            passphrase: "a strong backup passphrase",
            to: archiveURL
        )) { error in
            guard let backupError = error as? VaultBackupService.BackupError,
                  case .unreadableEntry(let name) = backupError else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(name, "important.txt")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: archiveURL.path))
    }

    func testBackupImportRejectsAContentsManifestWithMissingObjects() throws {
        let entry = VaultEntry(
            id: UUID(),
            originalName: "missing.txt",
            contentTypeIdentifier: UTType.plainText.identifier,
            importedAt: Date(),
            plainByteCount: 7,
            encryptedByteCount: 10,
            blobName: "missing.vaultblob",
            kind: .document,
            folderID: nil,
            deletedAt: nil
        )
        let manifest = VaultManifest(
            version: 4,
            updatedAt: Date(),
            entries: [entry],
            folders: []
        )
        let contents = VaultBackupService.ArchiveContents(manifest: manifest, objects: [:])

        XCTAssertThrowsError(try VaultBackupService.importPayloads(from: contents)) { error in
            guard let backupError = error as? VaultBackupService.BackupError,
                  case .incompleteArchive = backupError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    /// Old backups must keep importing. The fixture is written by the legacy
    /// encoding path the service still carries, so the test exercises the
    /// real v1 byte layout rather than a hand-rolled approximation.
    func testVersionOneArchiveStillImports() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultBackupLegacyTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let sourceRoot = base.appendingPathComponent("source", isDirectory: true)
        let archiveURL = base.appendingPathComponent("legacy.contextbackup")
        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        var sourceManifest = try VaultStore.createVault(in: sourceRoot, passphrase: "123456")
        let source = try VaultStore.unlockVault(in: sourceRoot, passphrase: "123456")
        let originalData = Data("written by an older version of Context".utf8)
        sourceManifest = try VaultStore.importPayloads(
            [ImportPayload(
                data: originalData,
                originalName: "legacy.txt",
                contentType: .plainText,
                kind: .document,
                capturedAt: Date(timeIntervalSince1970: 1_650_000_000),
                sourceURL: "https://example.com/legacy",
                sourceApplication: "Safari"
            )],
            folderURL: sourceRoot,
            key: source.1,
            currentManifest: sourceManifest
        )
        let original = try XCTUnwrap(sourceManifest.entries.first)
        let plaintext = try VaultStore.decryptEntry(original, folderURL: sourceRoot, key: source.1)

        let legacyContents = VaultBackupService.ArchiveContents(
            manifest: sourceManifest,
            objects: [original.blobName: plaintext]
        )
        try VaultBackupService.makeVersionOneArchive(
            contents: legacyContents,
            passphrase: "a strong backup passphrase"
        ).write(to: archiveURL, options: [.atomic])

        let header = try VaultBackupService.inspect(archiveURL)
        XCTAssertEqual(header.version, 1)
        XCTAssertEqual(header.entryCount, 1)
        let decoded = try VaultBackupService.decodeArchive(
            at: archiveURL,
            passphrase: "a strong backup passphrase"
        )
        let payloads = try VaultBackupService.importPayloads(from: decoded)
        XCTAssertEqual(payloads.count, 1)
        XCTAssertEqual(payloads[0].data, originalData)
        XCTAssertEqual(payloads[0].restorationMetadata?.id, original.id)
        XCTAssertEqual(payloads[0].restorationMetadata?.sourceURL, "https://example.com/legacy")
    }

    func testBackupImportFailsOnPassphraseMismatch() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultBackupPassphraseTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let sourceRoot = base.appendingPathComponent("source", isDirectory: true)
        let archiveURL = base.appendingPathComponent("locked.contextbackup")
        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        var manifest = try VaultStore.createVault(in: sourceRoot, passphrase: "123456")
        let source = try VaultStore.unlockVault(in: sourceRoot, passphrase: "123456")
        manifest = try VaultStore.importPayloads(
            [ImportPayload(
                data: Data("secret contents".utf8),
                originalName: "secret.txt",
                contentType: .plainText,
                kind: .document
            )],
            folderURL: sourceRoot,
            key: source.1,
            currentManifest: manifest
        )
        try VaultBackupService.exportArchive(
            manifest: manifest,
            folderURL: sourceRoot,
            key: source.1,
            passphrase: "a strong backup passphrase",
            to: archiveURL
        )

        XCTAssertThrowsError(try VaultBackupService.decodeArchive(
            at: archiveURL,
            passphrase: "not the right passphrase"
        )) { error in
            guard let backupError = error as? VaultBackupService.BackupError,
                  case .wrongPassphrase = backupError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    /// The export's progress callback is `@Sendable`, so ticks are collected
    /// behind a lock instead of mutating a captured local.
    private final class ProgressCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var updates: [(completed: Int, total: Int)] = []

        func append(_ value: VaultBackupService.Progress) {
            lock.lock()
            defer { lock.unlock() }
            updates.append((value.completed, value.total))
        }

        var recorded: [(completed: Int, total: Int)] {
            lock.lock()
            defer { lock.unlock() }
            return updates
        }
    }

    func testExportReportsProgressPerEntry() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultBackupProgressTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let sourceRoot = base.appendingPathComponent("source", isDirectory: true)
        let archiveURL = base.appendingPathComponent("progress.contextbackup")
        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        var manifest = try VaultStore.createVault(in: sourceRoot, passphrase: "123456")
        let source = try VaultStore.unlockVault(in: sourceRoot, passphrase: "123456")
        manifest = try VaultStore.importPayloads(
            [
                ImportPayload(
                    data: Data("first entry".utf8),
                    originalName: "first.txt",
                    contentType: .plainText,
                    kind: .document
                ),
                ImportPayload(
                    data: Data("second entry".utf8),
                    originalName: "second.txt",
                    contentType: .plainText,
                    kind: .document
                )
            ],
            folderURL: sourceRoot,
            key: source.1,
            currentManifest: manifest
        )

        let collector = ProgressCollector()
        try VaultBackupService.exportArchive(
            manifest: manifest,
            folderURL: sourceRoot,
            key: source.1,
            passphrase: "a strong backup passphrase",
            to: archiveURL,
            progress: { collector.append($0) }
        )
        let updates = collector.recorded
        // One tick per entry at its start plus the final completion tick.
        XCTAssertEqual(updates.count, 3)
        XCTAssertEqual(updates.map { $0.completed }, [0, 1, 2])
        XCTAssertEqual(updates.map { $0.total }, [2, 2, 2])
    }

    /// The streaming format's reason to exist: a large entry must round-trip
    /// at a bounded footprint. Export decrypts the streaming blob to a temp
    /// file and seals 4 MiB frames; import stages the plaintext into one file
    /// the ArchiveContents slices. Either stage loading the entry whole is
    /// the multi-GB jetsam this guards against.
    func testStreamingRoundTripKeepsFootprintBoundedForLargeEntry() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultBackupStreamingTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let sourceRoot = base.appendingPathComponent("source", isDirectory: true)
        let targetRoot = base.appendingPathComponent("target", isDirectory: true)
        let archiveURL = base.appendingPathComponent("large.contextbackup")
        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let payloadSize: UInt64 = 64 * 1024 * 1024
        // Leaves room for CryptoKit buffers while still failing loudly if a
        // stage loads the whole 64 MB entry several times over.
        let footprintBudget: UInt64 = 128 * 1024 * 1024

        let sourceManifest = try VaultStore.createVault(in: sourceRoot, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: sourceRoot, passphrase: "123456").1
        let sourceFile = sourceRoot.appendingPathComponent("large.bin")
        try makeSparseFile(at: sourceFile, size: payloadSize)
        let manifest = try VaultStore.importFile(
            at: sourceFile,
            folderURL: sourceRoot,
            key: key,
            currentManifest: sourceManifest,
            originalName: "large.bin",
            sourceApplication: "Files",
            contentType: .data
        )

        let footprintBefore = currentFootprintBytes()
        try VaultBackupService.exportArchive(
            manifest: manifest,
            folderURL: sourceRoot,
            key: key,
            passphrase: "a strong backup passphrase",
            to: archiveURL
        )
        let footprintAfterExport = currentFootprintBytes()
        let exportGrowth = footprintAfterExport - footprintBefore

        let contents = try VaultBackupService.decodeArchive(
            at: archiveURL,
            passphrase: "a strong backup passphrase"
        )
        let payloads = try VaultBackupService.importPayloads(from: contents)
        let targetManifest = try VaultStore.createVault(in: targetRoot, passphrase: "654321")
        let target = try VaultStore.unlockVault(in: targetRoot, passphrase: "654321")
        let restoredManifest = try VaultStore.importPayloads(
            payloads,
            folderURL: targetRoot,
            key: target.1,
            currentManifest: targetManifest
        )
        let footprintAfterImport = currentFootprintBytes()
        let importGrowth = footprintAfterImport - footprintAfterExport

        let restored = try XCTUnwrap(restoredManifest.entries.first)
        XCTAssertEqual(restored.plainByteCount, Int64(payloadSize))
        let restoredData = try VaultStore.decryptEntry(restored, folderURL: targetRoot, key: target.1)
        XCTAssertEqual(restoredData.count, Int(payloadSize))
        XCTAssertEqual(
            Data(SHA256.hash(data: restoredData)).map { String(format: "%02x", $0) }.joined(),
            try VaultCrypto.sha256File(at: sourceFile),
            "The restored bytes must equal the source file after a full streaming round trip."
        )

        print(
            "Backup-streaming footprint: export +\(ByteCountFormatter.string(fromByteCount: Int64(exportGrowth), countStyle: .memory)), "
                + "import +\(ByteCountFormatter.string(fromByteCount: Int64(importGrowth), countStyle: .memory))"
        )
        XCTAssertLessThan(exportGrowth, footprintBudget, "Export grew by the entry size; a stage is loading it whole.")
        XCTAssertLessThan(importGrowth, footprintBudget, "Import grew by the entry size; a stage is loading it whole.")
    }

    // MARK: - Helpers

    private func makeSparseFile(at url: URL, size: UInt64) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: size)
    }

    private func currentFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return info.phys_footprint
    }
}
