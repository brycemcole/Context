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
        let contents = try VaultBackupService.decodeArchive(
            at: archiveURL,
            passphrase: "a strong backup passphrase"
        )
        let payloads = try VaultBackupService.importPayloads(from: contents)
        XCTAssertEqual(payloads.count, 1)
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
}
