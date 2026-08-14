import XCTest
import Combine
import AVFoundation
import CryptoKit
import ZIPFoundation
import UIKit
import UniformTypeIdentifiers
@testable import VaultApp

final class VaultCryptoTests: XCTestCase {
    func testExistingVaultKeepsSetupHiddenDuringAutomaticLaunchUnlock() {
        XCTAssertTrue(VaultLaunchVisibility.keepsSetupHidden(
            hasVault: true,
            isUnlocked: false,
            isWaitingForAutomaticUnlock: true
        ))
        XCTAssertFalse(VaultLaunchVisibility.keepsSetupHidden(
            hasVault: true,
            isUnlocked: false,
            isWaitingForAutomaticUnlock: false
        ))
        XCTAssertFalse(VaultLaunchVisibility.keepsSetupHidden(
            hasVault: false,
            isUnlocked: false,
            isWaitingForAutomaticUnlock: true
        ))
    }

    @MainActor
    func testPerEntryTransferUpdatesDoNotInvalidateTheWholeViewModel() async {
        let model = VaultViewModel()
        var modelPublishCount = 0
        let cancellable = model.objectWillChange.sink { modelPublishCount += 1 }
        model.entryTransferState.syncingEntryIDs.insert(UUID())
        await Task.yield()
        XCTAssertEqual(modelPublishCount, 0, "Per-file upload badge changes must not rebuild an open context menu.")
        withExtendedLifetime(cancellable) {}
    }

    func testEntryContextMenuSnapshotIgnoresBackgroundMetadataRefreshes() {
        var entry = VaultEntry(
            id: UUID(), originalName: "clip.mp4", contentTypeIdentifier: UTType.mpeg4Movie.identifier,
            importedAt: Date(), plainByteCount: 100, encryptedByteCount: 140,
            blobName: "clip.vaultblob", kind: .video, folderID: UUID(), deletedAt: nil
        )
        let initial = VaultEntryContextMenuSnapshot(entry: entry, isHidden: false, canMove: true)

        entry.thumbnailBlobName = "clip.thumb.vaultblob"
        entry.ocrText = "background metadata"
        entry.ocrIndexedAt = Date()
        XCTAssertEqual(
            initial,
            VaultEntryContextMenuSnapshot(entry: entry, isHidden: false, canMove: true),
            "Thumbnail and OCR completion must not rebuild an already-open native context menu."
        )

        entry.isFavorite = true
        XCTAssertNotEqual(initial, VaultEntryContextMenuSnapshot(entry: entry, isHidden: false, canMove: true))
    }

    func testHideCreatesReusableHiddenFolderAndUnhideRestoresOriginalFolder() throws {
        let input = VaultFolder(id: UUID(), name: "Input", createdAt: Date())
        let source = VaultFolder(id: UUID(), name: "X", createdAt: Date(), parentID: input.id)
        let first = VaultEntry(
            id: UUID(), originalName: "first.mp4", contentTypeIdentifier: UTType.mpeg4Movie.identifier,
            importedAt: Date(), plainByteCount: 10, encryptedByteCount: 20,
            blobName: "first.vaultblob", kind: .video, folderID: source.id, deletedAt: nil
        )
        let second = VaultEntry(
            id: UUID(), originalName: "second.mp4", contentTypeIdentifier: UTType.mpeg4Movie.identifier,
            importedAt: Date(), plainByteCount: 10, encryptedByteCount: 20,
            blobName: "second.vaultblob", kind: .video, folderID: input.id, deletedAt: nil
        )
        let manifest = VaultManifest(
            version: 4, updatedAt: Date(), entries: [first, second], folders: [input, source]
        )

        let hiddenFirst = try XCTUnwrap(VaultHiddenEntryOrganizer.prepareHide(entryIDs: [first.id], in: manifest))
        let hiddenFolder = try XCTUnwrap(hiddenFirst.manifest.folders?.first(where: { $0.id == hiddenFirst.hiddenFolderID }))
        XCTAssertTrue(hiddenFolder.hiddenFolder)
        XCTAssertNil(hiddenFolder.parentID)
        XCTAssertEqual(hiddenFirst.manifest.entries.first(where: { $0.id == first.id })?.folderID, hiddenFolder.id)
        XCTAssertEqual(hiddenFirst.manifest.entries.first(where: { $0.id == first.id })?.hiddenFromFolderID, source.id)

        let hiddenSecond = try XCTUnwrap(
            VaultHiddenEntryOrganizer.prepareHide(entryIDs: [second.id], in: hiddenFirst.manifest)
        )
        XCTAssertEqual(hiddenSecond.hiddenFolderID, hiddenFolder.id)
        XCTAssertEqual(hiddenSecond.manifest.folders?.filter(\.hiddenFolder).count, 1)

        let unhidden = try XCTUnwrap(
            VaultHiddenEntryOrganizer.prepareUnhide(entryID: first.id, in: hiddenSecond.manifest)
        )
        XCTAssertEqual(unhidden.destination, source.id)
        XCTAssertEqual(unhidden.manifest.entries.first(where: { $0.id == first.id })?.folderID, source.id)
        XCTAssertNil(unhidden.manifest.entries.first(where: { $0.id == first.id })?.hiddenFromFolderID)
    }

    @MainActor
    func testHomeNavigationIsDirectRatherThanWalkingFolderParents() {
        let model = VaultViewModel()
        let nested = VaultFolder(id: UUID(), name: "Nested Manga", createdAt: Date(), parentID: UUID())
        model.openFolder(nested)
        XCTAssertEqual(model.selectedFolderID, nested.id)
        model.goHome()
        XCTAssertNil(model.selectedFolderID)
    }

    func testEncryptDecryptRoundTrip() throws {
        let config = try VaultCrypto.makeConfig()
        let key = try VaultCrypto.deriveKey(passphrase: "123456", config: config)
        let plaintext = Data("private document bytes".utf8)

        let encrypted = try VaultCrypto.encrypt(plaintext, key: key, purpose: "test")
        let decrypted = try VaultCrypto.decrypt(encrypted, key: key, purpose: "test")

        XCTAssertNotEqual(encrypted, plaintext)
        XCTAssertEqual(decrypted, plaintext)
    }

    func testWrongPassphraseDoesNotDecrypt() throws {
        let config = try VaultCrypto.makeConfig()
        let correctKey = try VaultCrypto.deriveKey(passphrase: "123456", config: config)
        let wrongKey = try VaultCrypto.deriveKey(passphrase: "654321", config: config)
        let encrypted = try VaultCrypto.encrypt(Data("secret".utf8), key: correctKey, purpose: "test")

        XCTAssertThrowsError(try VaultCrypto.decrypt(encrypted, key: wrongKey, purpose: "test"))
    }

    func testNewVaultUsesRandomWrappedMasterKey() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("WrappedKeyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        _ = try VaultStore.createVault(in: root, passphrase: "123456")
        let unlocked = try VaultStore.unlockVault(in: root, passphrase: "123456")
        let pinKey = try VaultCrypto.deriveKey(passphrase: "123456", config: unlocked.0)
        let masterBytes = unlocked.1.withUnsafeBytes { Data($0) }
        let pinBytes = pinKey.withUnsafeBytes { Data($0) }

        XCTAssertEqual(unlocked.0.version, 3)
        XCTAssertEqual(unlocked.0.kdf.algorithm, VaultCrypto.currentKDFAlgorithm)
        XCTAssertEqual(unlocked.0.keyWrappingVersion, 2)
        XCTAssertNotNil(unlocked.0.wrappedMasterKeyBase64)
        XCTAssertNotEqual(masterBytes, pinBytes)
        XCTAssertThrowsError(try VaultStore.unlockVault(in: root, passphrase: "654321"))
    }

    func testPINCanChangeWithoutReencryptingStoredContent() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChangePINTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var manifest = try VaultStore.createVault(in: root, passphrase: "123456")
        let original = try VaultStore.unlockVault(in: root, passphrase: "123456")
        let payload = ImportPayload(data: Data("still encrypted".utf8), originalName: "secret.txt", contentType: .plainText, kind: .document)
        manifest = try VaultStore.importPayloads([payload], folderURL: root, key: original.1, currentManifest: manifest)

        let changed = try VaultStore.changePassphrase(in: root, currentPassphrase: "123456", newPassphrase: "654321")
        let reopened = try VaultStore.unlockVault(in: root, passphrase: "654321")

        XCTAssertEqual(changed.1.withUnsafeBytes { Data($0) }, original.1.withUnsafeBytes { Data($0) })
        XCTAssertEqual(try VaultStore.decryptEntry(manifest.entries[0], folderURL: root, key: reopened.1), payload.data)
        XCTAssertThrowsError(try VaultStore.unlockVault(in: root, passphrase: "123456"))
    }

    func testLegacySHA256ConfigUnlocksAndUpgradesWithoutChangingMasterKey() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LegacyKDFTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try VaultStore.createVault(in: root, passphrase: "123456")
        let current = try VaultStore.unlockVault(in: root, passphrase: "123456")

        let legacyKDF = KDFConfig(
            algorithm: "PBKDF2-HMAC-SHA256",
            iterations: 310_000,
            saltBase64: try VaultCrypto.randomData(byteCount: 16).base64EncodedString(),
            keyByteCount: 32
        )
        let legacyWrappingKey = try VaultCrypto.deriveKey(passphrase: "123456", kdf: legacyKDF)
        let rawMasterKey = current.1.withUnsafeBytes { Data($0) }
        let legacyBox = try AES.GCM.seal(
            rawMasterKey,
            using: legacyWrappingKey,
            authenticating: Data("master-key:\(current.0.vaultId.uuidString)".utf8)
        )
        var legacyConfig = current.0
        legacyConfig.version = 2
        legacyConfig.kdf = legacyKDF
        legacyConfig.keyWrappingVersion = nil
        legacyConfig.wrappedMasterKeyBase64 = try XCTUnwrap(legacyBox.combined).base64EncodedString()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(legacyConfig).write(to: root.appendingPathComponent(VaultConfig.fileName), options: .atomic)

        let upgraded = try VaultStore.unlockVault(in: root, passphrase: "123456")
        XCTAssertEqual(upgraded.0.version, 3)
        XCTAssertEqual(upgraded.0.kdf.algorithm, VaultCrypto.currentKDFAlgorithm)
        XCTAssertEqual(upgraded.0.keyWrappingVersion, 2)
        XCTAssertEqual(upgraded.1.withUnsafeBytes { Data($0) }, rawMasterKey)
    }

    func testRecoveryCodeUnlocksWrappedMasterKey() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecoveryCodeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try VaultStore.createVault(in: root, passphrase: "123456")
        let unlocked = try VaultStore.unlockVault(in: root, passphrase: "123456")
        let recovery = try VaultStore.createRecoveryCode(in: root, key: unlocked.1)

        let recovered = try VaultStore.unlockVault(in: root, recoveryCode: recovery.1.lowercased())

        XCTAssertEqual(recovery.1.split(separator: "-").count, 4)
        XCTAssertEqual(recovered.1.withUnsafeBytes { Data($0) }, unlocked.1.withUnsafeBytes { Data($0) })
        XCTAssertThrowsError(try VaultStore.unlockVault(in: root, recoveryCode: "WRONG-WRONG-WRONG-WRONG"))
    }

    func testBlobCompressionEncryptionAndLegacyCompatibility() throws {
        let config = try VaultCrypto.makeConfig()
        let key = try VaultCrypto.deriveKey(passphrase: "123456", config: config)
        let repetitive = Data(repeating: 0x41, count: 64 * 1024)

        let encryptedBlob = try VaultCrypto.encryptBlob(repetitive, key: key, purpose: "blob:test")
        XCTAssertLessThan(encryptedBlob.count, repetitive.count)
        XCTAssertEqual(try VaultCrypto.decryptBlob(encryptedBlob, key: key, purpose: "blob:test"), repetitive)

        let legacyBox = try AES.GCM.seal(
            repetitive,
            using: key,
            authenticating: Data("blob:legacy".utf8)
        )
        let legacy = try XCTUnwrap(legacyBox.combined)
        XCTAssertEqual(try VaultCrypto.decryptBlob(legacy, key: key, purpose: "blob:legacy"), repetitive)
    }

    func testLegacyManifestAndEntryJSONDecodeWithNewOptionalMetadata() throws {
        let id = UUID()
        let json = """
        {
          "id":"\(id.uuidString)",
          "originalName":"legacy.pdf",
          "contentTypeIdentifier":"com.adobe.pdf",
          "importedAt":"2026-01-01T00:00:00Z",
          "plainByteCount":10,
          "encryptedByteCount":40,
          "blobName":"legacy.vaultblob",
          "kind":"document"
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let entry = try decoder.decode(VaultEntry.self, from: Data(json.utf8))
        XCTAssertNil(entry.ocrText)
        XCTAssertNil(entry.sourceURL)
        XCTAssertNil(entry.tags)
    }

    func testOnDeviceOCRNormalizationIsBoundedAndStable() {
        XCTAssertEqual(VaultOCRService.normalized("  First line  \n\n Second line "), "First line\nSecond line")
        XCTAssertNil(VaultOCRService.normalized(" \n\t "))
    }

    func testOpenSafePendingFlagIsOneShot() throws {
        let suite = "ContextQuickActionsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        ContextQuickActions.markEgressBootPending(defaults: defaults)
        XCTAssertTrue(ContextQuickActions.consumePendingEgressBoot(defaults: defaults))
        XCTAssertFalse(ContextQuickActions.consumePendingEgressBoot(defaults: defaults))
    }

    func testSharedContentSnifferRecognizesOpaqueMedia() {
        XCTAssertEqual(
            SharedContentSniffer.infer(data: Data([0xFF, 0xD8, 0xFF, 0xE0]), declaredType: .data),
            .jpeg
        )
        let mp4Header = Data([0, 0, 0, 24]) + Data("ftypisom".utf8)
        XCTAssertEqual(SharedContentSniffer.infer(data: mp4Header, declaredType: .data), .mpeg4Movie)
        XCTAssertEqual(
            SharedContentSniffer.infer(data: Data("https://pbs.twimg.com/media/example".utf8), declaredType: .data),
            .url
        )
    }

    func testSharedContentSnifferExtractsImageFromKeyedArchiveObjectTable() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])
        let archive: [String: Any] = [
            "$archiver": "NSKeyedArchiver",
            "$objects": ["$null", ["UIImageData": 2], png],
            "$top": ["root": 1],
            "$version": 100000
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: archive, format: .binary, options: 0)
        let result = SharedContentSniffer.unwrapArchivedMedia(data)
        XCTAssertEqual(result?.type, .png)
        XCTAssertEqual(result?.data, png)
    }

    func testSharedContentSnifferParsesWindowsInternetShortcutBeforeFilenameType() {
        let shortcut = Data("[InternetShortcut]\r\nURL=https://example.com/image?id=42\r\n".utf8)
        XCTAssertEqual(SharedContentSniffer.textURL(in: shortcut)?.absoluteString, "https://example.com/image?id=42")
        XCTAssertEqual(
            SharedContentSniffer.infer(data: shortcut, declaredType: .data, suggestedName: "Shared.url"),
            .url
        )
    }

    func testStoreWritesOnlyEncryptedPayloadAndConfig() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
        }

        let manifest = try VaultStore.createVault(in: root, passphrase: "123456")
        let unlocked = try VaultStore.unlockVault(in: root, passphrase: "123456")
        let payload = ImportPayload(
            data: Data("private text".utf8),
            originalName: "notes.txt",
            contentType: .plainText,
            kind: .document
        )
        let updated = try VaultStore.importPayloads(
            [payload],
            folderURL: root,
            key: unlocked.1,
            currentManifest: manifest
        )

        XCTAssertEqual(updated.entries.count, 1)
        let encryptedManifest = try Data(contentsOf: root.appendingPathComponent(VaultManifest.fileName))
        XCTAssertFalse(String(data: encryptedManifest, encoding: .utf8)?.contains("notes.txt") ?? false)

        let decrypted = try VaultStore.decryptEntry(updated.entries[0], folderURL: root, key: unlocked.1)
        XCTAssertEqual(decrypted, payload.data)
    }

    func testRichLinkMetadataAndThumbnailArePersistedEncrypted() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultLinkMetadataTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let empty = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1
        var manifest = try VaultStore.importPayloads(
            [ImportPayload(data: Data("https://x.com/example/status/1".utf8), originalName: "x.com", contentType: .url, kind: .link)],
            folderURL: root,
            key: key,
            currentManifest: empty
        )
        let entry = try XCTUnwrap(manifest.entries.first)
        let thumbnail = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }.jpegData(compressionQuality: 0.8)!

        manifest = try VaultStore.updateLinkMetadata(
            entryID: entry.id,
            title: "A post from Example",
            subtitle: "x.com",
            thumbnailData: thumbnail,
            folderURL: root,
            key: key,
            currentManifest: manifest
        )

        let enriched = try XCTUnwrap(manifest.entries.first)
        XCTAssertEqual(enriched.linkTitle, "A post from Example")
        XCTAssertEqual(enriched.linkSubtitle, "x.com")
        XCTAssertEqual(enriched.linkMetadataVersion, 1)
        XCTAssertNotNil(enriched.thumbnailBlobName)
        let decryptedURL = try XCTUnwrap(VaultStore.decryptedThumbnailURL(for: enriched, folderURL: root, key: key))
        XCTAssertNotNil(UIImage(contentsOfFile: decryptedURL.path))
        let encryptedBytes = try Data(contentsOf: root.appendingPathComponent("objects").appendingPathComponent(enriched.thumbnailBlobName!))
        XCTAssertNotEqual(encryptedBytes, thumbnail)
        XCTAssertEqual(
            VaultThumbnailCache.read(entryID: enriched.id, thumbnailBlobName: enriched.thumbnailBlobName!),
            encryptedBytes
        )

        _ = try VaultStore.deleteEntry(enriched, folderURL: root, key: key, currentManifest: manifest)
        XCTAssertNil(VaultThumbnailCache.read(entryID: enriched.id, thumbnailBlobName: enriched.thumbnailBlobName!))
    }

    func testThumbnailDerivativesAreBoundedAndEncryptedCacheRoundTrips() throws {
        let source = UIGraphicsImageRenderer(size: CGSize(width: 2_400, height: 1_600)).image { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2_400, height: 1_600))
            UIColor.systemYellow.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 400, y: 240, width: 1_000, height: 1_000))
        }
        let sourceData = try XCTUnwrap(source.jpegData(compressionQuality: 0.92))
        let thumbnailData = try XCTUnwrap(VaultImageLoader.thumbnailJPEGData(from: sourceData))
        let thumbnail = try XCTUnwrap(UIImage(data: thumbnailData)?.cgImage)

        XCTAssertLessThanOrEqual(max(thumbnail.width, thumbnail.height), VaultThumbnailFormat.maxPixelSize)
        XCTAssertLessThan(thumbnailData.count, sourceData.count)

        let entryID = UUID()
        let blobName = "thumb-\(UUID().uuidString).bin"
        let encryptedBytes = Data("encrypted-thumbnail".utf8)
        VaultThumbnailCache.store(encryptedBytes, entryID: entryID, thumbnailBlobName: blobName)
        defer { VaultThumbnailCache.remove(entryID: entryID, thumbnailBlobName: blobName) }

        XCTAssertEqual(
            VaultThumbnailCache.read(entryID: entryID, thumbnailBlobName: blobName),
            encryptedBytes
        )
    }

    func testTrashMovesEncryptedBlobOutOfCloudStorageAndPermanentDeletePurgesIt() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultTrashTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let empty = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1
        let payload = ImportPayload(data: Data("encrypted trash bytes".utf8), originalName: "trash.txt", contentType: .plainText, kind: .document)
        var manifest = try VaultStore.importPayloads([payload], folderURL: root, key: key, currentManifest: empty)
        let entry = try XCTUnwrap(manifest.entries.first)
        let cloudBlob = root.appendingPathComponent("objects").appendingPathComponent(entry.blobName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cloudBlob.path))

        manifest = try VaultStore.moveToLocalTrash(ids: [entry.id], folderURL: root, key: key, currentManifest: manifest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloudBlob.path))
        XCTAssertEqual(try VaultStore.decryptEntry(entry, folderURL: root, key: key), payload.data)

        manifest = try VaultStore.restoreFromLocalTrash(ids: [entry.id], folderURL: root, key: key, currentManifest: manifest)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cloudBlob.path))

        manifest = try VaultStore.moveToLocalTrash(ids: [entry.id], folderURL: root, key: key, currentManifest: manifest)
        manifest = try VaultStore.deleteEntry(entry, folderURL: root, key: key, currentManifest: manifest)
        XCTAssertTrue(manifest.entries.isEmpty)
        XCTAssertThrowsError(try VaultStore.decryptEntry(entry, folderURL: root, key: key))
    }

    func testStreamingFileImportAndPreviewRoundTrip() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VaultStreamTests-\(UUID().uuidString)", isDirectory: true)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("Episode-\(UUID().uuidString).mp4")
        let bytes = Data(repeating: 0xA5, count: 9 * 1024 * 1024)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try bytes.write(to: source)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: source) }

        let empty = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1
        let manifest = try VaultStore.importFile(at: source, folderURL: root, key: key, currentManifest: empty)
        let entry = try XCTUnwrap(manifest.entries.first)
        let preview = try VaultStore.decryptedPreviewURL(for: entry, folderURL: root, key: key)

        XCTAssertEqual(entry.plainByteCount, Int64(bytes.count))
        XCTAssertEqual(try Data(contentsOf: preview), bytes)
    }

    func testPDFImportsAndLegacyBackfillCreateFirstPageThumbnails() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultPDFThumbnailTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792))
        let pdf = renderer.pdfData { context in
            context.beginPage()
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 48, y: 48, width: 516, height: 696))
        }
        let manifest = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1
        let payload = ImportPayload(data: pdf, originalName: "preview.pdf", contentType: .pdf, kind: .document)
        let imported = try VaultStore.importPayloads([payload], folderURL: root, key: key, currentManifest: manifest)
        let entry = try XCTUnwrap(imported.entries.first)
        let thumbnailURL = try XCTUnwrap(VaultStore.decryptedThumbnailURL(for: entry, folderURL: root, key: key))

        XCTAssertNotNil(UIImage(contentsOfFile: thumbnailURL.path))
        var legacyEntry = entry
        legacyEntry.thumbnailBlobName = nil
        let regenerated = try VaultStore.generateThumbnailData(for: legacyEntry, folderURL: root, key: key)
        XCTAssertNotNil(regenerated.flatMap(UIImage.init(data:)))
    }

    func testBatchFileImportCommitsOnceAndBulkDeleteRemovesEveryBlob() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultBatchImportTests-\(UUID().uuidString)", isDirectory: true)
        let source = base.appendingPathComponent("source", isDirectory: true)
        let vault = base.appendingPathComponent("vault", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let urls = try (0..<60).map { index -> URL in
            let url = source.appendingPathComponent("Document-\(index).txt")
            var bytes = Data("batch-file-\(index)-".utf8)
            bytes.append(Data(repeating: UInt8(index), count: 32 * 1024))
            try bytes.write(to: url)
            return url
        }
        let empty = try VaultStore.createVault(in: vault, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: vault, passphrase: "123456").1

        let result = try VaultStore.importFiles(
            at: urls,
            folderURL: vault,
            key: key,
            currentManifest: empty
        )

        XCTAssertEqual(result.importedCount, urls.count)
        XCTAssertTrue(result.failedNames.isEmpty)
        XCTAssertEqual(result.manifest.entries.count, urls.count)
        XCTAssertEqual(Set(result.manifest.entries.compactMap(\.contentHash)).count, urls.count)
        XCTAssertEqual(
            try VaultStore.unlockVault(in: vault, key: key).2.entries.count,
            urls.count,
            "The single final manifest commit must contain the entire batch."
        )

        let ids = Set(result.manifest.entries.map(\.id))
        let deleted = try VaultStore.deleteEntries(
            ids: ids,
            folderURL: vault,
            key: key,
            currentManifest: result.manifest
        )
        XCTAssertTrue(deleted.entries.isEmpty)
        let objectURLs = try FileManager.default.contentsOfDirectory(
            at: vault.appendingPathComponent("objects", isDirectory: true),
            includingPropertiesForKeys: nil
        )
        XCTAssertTrue(objectURLs.isEmpty)
    }

    func testLocalFirstVaultSyncMirrorsCommittedFilesSeparately() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultLocalFirstSyncTests-\(UUID().uuidString)", isDirectory: true)
        let local = base.appendingPathComponent("local", isDirectory: true)
        let cloud = base.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        var localManifest = try VaultStore.createVault(in: local, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: local, passphrase: "123456").1
        let payload = ImportPayload(
            data: Data("local-first".utf8),
            originalName: "local.txt",
            contentType: .plainText,
            kind: .document
        )
        localManifest = try VaultStore.importPayloads(
            [payload],
            folderURL: local,
            key: key,
            currentManifest: localManifest
        )

        XCTAssertTrue(VaultStore.vaultExists(in: local))
        XCTAssertFalse(VaultStore.vaultExists(in: cloud), "Import must not require a cloud write.")

        let result = try VaultSyncService.synchronize(localRoot: local, cloudRoot: cloud)
        XCTAssertGreaterThan(result.copiedFileCount, 0)
        let cloudManifest = try VaultStore.unlockVault(in: cloud, key: key).2
        let cloudEntry = try XCTUnwrap(cloudManifest.entries.first)
        XCTAssertEqual(try VaultStore.decryptEntry(cloudEntry, folderURL: cloud, key: key), payload.data)
        XCTAssertEqual(cloudManifest.entries.count, localManifest.entries.count)
    }

    func testCloudRestoreOpensMetadataBeforeHydratingObjectBodies() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultDeferredRestoreTests-\(UUID().uuidString)", isDirectory: true)
        let local = base.appendingPathComponent("local", isDirectory: true)
        let cloud = base.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        var cloudManifest = try VaultStore.createVault(in: cloud, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: cloud, passphrase: "123456").1
        let payload = ImportPayload(
            data: Data("deferred-cloud-body".utf8),
            originalName: "deferred.txt",
            contentType: .plainText,
            kind: .document
        )
        cloudManifest = try VaultStore.importPayloads(
            [payload],
            folderURL: cloud,
            key: key,
            currentManifest: cloudManifest
        )
        let entry = try XCTUnwrap(cloudManifest.entries.first)
        let localObject = local
            .appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(entry.blobName)
        let cloudObject = cloud
            .appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(entry.blobName)

        XCTAssertTrue(try VaultSyncService.restoreLocalMirrorIfNeeded(localRoot: local, cloudRoot: cloud))
        XCTAssertTrue(VaultStore.vaultExists(in: local))
        XCTAssertTrue(VaultSyncService.isCloudRestorePending(localRoot: local))
        XCTAssertFalse(FileManager.default.fileExists(atPath: localObject.path))
        XCTAssertEqual(try VaultStore.unlockVault(in: local, key: key).2.entries.count, 1)

        _ = try VaultSyncService.synchronize(localRoot: local, cloudRoot: cloud)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: cloudObject.path),
            "A partial local restore must never delete cloud-only object bodies."
        )

        _ = try VaultSyncService.hydrate(
            entries: [entry],
            allEntries: cloudManifest.entries,
            localRoot: local,
            cloudRoot: cloud
        )
        XCTAssertEqual(try VaultStore.decryptEntry(entry, folderURL: local, key: key), payload.data)
        XCTAssertFalse(VaultSyncService.isCloudRestorePending(localRoot: local))
    }

    func testThumbnailAvailabilityRecognizesLocalAndLocalTrashBlobs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VaultAvailabilityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1
        let payload = ImportPayload(data: Data("thumbnail".utf8), originalName: "image.jpg", contentType: .jpeg, kind: .photo)
        var manifest = try VaultStore.importPayloads([payload], folderURL: root, key: key, currentManifest: empty)
        let entry = try XCTUnwrap(manifest.entries.first)
        XCTAssertTrue(VaultStore.isEntryAvailableLocally(entry, folderURL: root))

        manifest = try VaultStore.moveToLocalTrash(ids: [entry.id], folderURL: root, key: key, currentManifest: manifest)
        XCTAssertNotNil(manifest.entries.first?.deletedAt)
        XCTAssertTrue(VaultStore.isEntryAvailableLocally(entry, folderURL: root))
    }

    func testDuplicateImportUsesEphemeralEncryptedStorageAndCleansUpOnNextUnlock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VaultDuplicateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 80)).image { context in UIColor.systemRed.setFill(); context.fill(CGRect(x: 0, y: 0, width: 80, height: 80)) }
        let payload = ImportPayload(data: try XCTUnwrap(image.jpegData(compressionQuality: 0.9)), originalName: "cover.jpg", contentType: .jpeg, kind: .photo)
        var manifest = try VaultStore.importPayloads([payload], folderURL: root, key: key, currentManifest: empty)
        manifest = try VaultStore.importPayloads([payload], folderURL: root, key: key, currentManifest: manifest)

        XCTAssertEqual(manifest.entries.count, 2)
        XCTAssertEqual(manifest.entries[0].contentHash, manifest.entries[1].contentHash)
        let duplicates = try XCTUnwrap(manifest.folders?.first(where: { $0.name == "Duplicates" }))
        XCTAssertEqual(manifest.entries[0].folderID, duplicates.id)
        XCTAssertTrue(manifest.entries[0].ephemeralDuplicate)
        XCTAssertFalse(manifest.entries[1].ephemeralDuplicate)
        let thumbnailURL = try XCTUnwrap(VaultStore.decryptedThumbnailURL(for: manifest.entries[0], folderURL: root, key: key))
        XCTAssertNotNil(UIImage(contentsOfFile: thumbnailURL.path))

        manifest = try VaultStore.cleanupEphemeralDuplicates(folderURL: root, key: key, currentManifest: manifest)
        XCTAssertEqual(manifest.entries.count, 1)
        XCTAssertFalse(manifest.entries.contains(where: \.ephemeralDuplicate))
        XCTAssertFalse(manifest.folders?.contains(where: { $0.name == "Duplicates" }) == true)
    }

    func testVisuallyEquivalentLowerQualityPhotoRoutesToDuplicatesDespiteDifferentBytesAndName() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VaultVisualDuplicateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1

        let originalImage = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 600)).image { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
            UIColor.systemYellow.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 120, y: 80, width: 380, height: 380))
            UIColor.white.setFill()
            context.fill(CGRect(x: 540, y: 180, width: 240, height: 260))
        }
        let originalData = try XCTUnwrap(originalImage.pngData())
        let smallerImage = try XCTUnwrap(originalImage.preparingThumbnail(of: CGSize(width: 225, height: 150)))
        let smallerData = try XCTUnwrap(smallerImage.jpegData(compressionQuality: 0.42))
        XCTAssertNotEqual(originalData, smallerData)

        let original = ImportPayload(data: originalData, originalName: "Original Artwork.png", contentType: .png, kind: .photo)
        let lowerQuality = ImportPayload(data: smallerData, originalName: "Completely Different Name.jpg", contentType: .jpeg, kind: .photo)
        var manifest = try VaultStore.importPayloads([original], folderURL: root, key: key, currentManifest: empty)
        let originalID = try XCTUnwrap(manifest.entries.first?.id)
        manifest = try VaultStore.importPayloads([lowerQuality], folderURL: root, key: key, currentManifest: manifest)

        let staged = try XCTUnwrap(manifest.entries.first)
        XCTAssertTrue(staged.ephemeralDuplicate)
        XCTAssertEqual(staged.duplicateOfEntryID, originalID)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(staged.duplicateSimilarity), VaultImageSimilarity.duplicateThreshold)
        XCTAssertEqual(manifest.folders?.first(where: { $0.name == "Duplicates" })?.id, staged.folderID)
    }

    func testPerceptualDuplicateCheckRejectsFlatImagesWithDifferentColors() throws {
        func imageData(_ color: UIColor) throws -> Data {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 120)).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
            }
            return try XCTUnwrap(image.pngData())
        }

        let red = try XCTUnwrap(VaultImageSimilarity.fingerprint(for: imageData(.systemRed)))
        let blue = try XCTUnwrap(VaultImageSimilarity.fingerprint(for: imageData(.systemBlue)))
        XCTAssertFalse(VaultImageSimilarity.isLikelyDuplicate(red, blue))
        XCTAssertLessThan(VaultImageSimilarity.similarity(red, blue), VaultImageSimilarity.duplicateThreshold)
    }

    func testReimportingCollectionStagesExistingFilesButKeepsMissingFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VaultCollectionDedupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1
        let original = root.appendingPathComponent("Chapter 1.cbz")
        let repeated = root.appendingPathComponent("Chapter 1 repeated.cbz")
        let missing = root.appendingPathComponent("Chapter 2.cbz")
        try Data("existing chapter".utf8).write(to: original)
        try Data("rebuilt existing chapter with different ZIP bytes".utf8).write(to: repeated)
        try Data("missing chapter".utf8).write(to: missing)
        let chapterOne = BookImportMetadata(series: "Jujutsu Kaisen", volume: nil, chapter: 1, pageCount: 20)
        let chapterTwo = BookImportMetadata(series: "Jujutsu Kaisen", volume: nil, chapter: 2, pageCount: 21)

        var manifest = try VaultStore.importFile(at: original, folderURL: root, key: key, currentManifest: empty, bookMetadata: chapterOne)
        manifest = try VaultStore.importFile(at: repeated, folderURL: root, key: key, currentManifest: manifest, bookMetadata: chapterOne)
        manifest = try VaultStore.importFile(at: missing, folderURL: root, key: key, currentManifest: manifest, bookMetadata: chapterTwo)

        XCTAssertEqual(manifest.entries.count, 3)
        XCTAssertEqual(manifest.entries.filter(\.ephemeralDuplicate).count, 1)
        manifest = try VaultStore.cleanupEphemeralDuplicates(folderURL: root, key: key, currentManifest: manifest)
        XCTAssertEqual(manifest.entries.count, 2)
        XCTAssertEqual(Set(manifest.entries.compactMap(\.contentHash)).count, 2)
    }

    func testNestedFolderMetadataRoundTrips() throws {
        let parent = VaultFolder(id: UUID(), name: "Series", createdAt: Date(), iconName: "books.vertical.fill")
        let child = VaultFolder(id: UUID(), name: "Volume 1", createdAt: Date(), iconName: "book.fill", parentID: parent.id)
        let manifest = VaultManifest(version: 2, updatedAt: Date(), entries: [], folders: [parent, child])
        let decoded = try JSONDecoder().decode(VaultManifest.self, from: JSONEncoder().encode(manifest))
        XCTAssertEqual(decoded.folders?.first(where: { $0.id == child.id })?.parentID, parent.id)
    }

    func testComicInfoAndNaturalPageOrderParsing() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ComicTests-\(UUID().uuidString)", isDirectory: true)
        let source = base.appendingPathComponent("source", isDirectory: true)
        let archive = base.appendingPathComponent("Example Ch 12.cbz")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("page10".utf8).write(to: source.appendingPathComponent("10.jpg"))
        try Data("page2".utf8).write(to: source.appendingPathComponent("2.jpg"))
        try Data("<ComicInfo><Series>Example</Series><Title>Shibuya</Title><Writer>Author</Writer><Summary>Story</Summary><Volume>3</Volume><Number>12</Number><Pages><Page Image=\"1\" Type=\"FrontCover\" /></Pages></ComicInfo>".utf8).write(to: source.appendingPathComponent("ComicInfo.xml"))
        try FileManager.default.zipItem(at: source, to: archive, shouldKeepParent: false)
        defer { try? FileManager.default.removeItem(at: base) }

        let inspection = try BookArchiveService.inspectComic(at: archive)
        XCTAssertEqual(inspection.metadata.series, "Example")
        XCTAssertEqual(inspection.metadata.volume, 3)
        XCTAssertEqual(inspection.metadata.chapter, 12)
        XCTAssertEqual(inspection.metadata.title, "Shibuya")
        XCTAssertEqual(inspection.metadata.author, "Author")
        XCTAssertEqual(inspection.metadata.summary, "Story")
        XCTAssertEqual(inspection.pagePaths.map { URL(fileURLWithPath: $0).lastPathComponent }, ["2.jpg", "10.jpg"])
        XCTAssertEqual(try BookArchiveService.comicCoverPagePath(at: archive).map { URL(fileURLWithPath: $0).lastPathComponent }, "10.jpg")
    }

    func testBackgroundMangaPipelineBuildsLibraryAndPublishesOneFinalManifest() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("MangaPipelineTests-\(UUID().uuidString)", isDirectory: true)
        let source = base.appendingPathComponent("source", isDirectory: true)
        let vault = base.appendingPathComponent("vault", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { context in
            UIColor.systemPurple.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        }
        try XCTUnwrap(image.jpegData(compressionQuality: 0.8)).write(to: source.appendingPathComponent("1.jpg"))
        try Data("<ComicInfo><Series>Pipeline Manga</Series><Number>7</Number></ComicInfo>".utf8)
            .write(to: source.appendingPathComponent("ComicInfo.xml"))
        let archive = base.appendingPathComponent("chapter-7.cbz")
        try FileManager.default.zipItem(at: source, to: archive, shouldKeepParent: false)
        let empty = try VaultStore.createVault(in: vault, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: vault, passphrase: "123456").1

        let result = MangaImportPipeline.importArchives(
            [archive],
            sourceFolderName: "Fallback",
            folderURL: vault,
            key: key,
            startingManifest: empty
        )

        XCTAssertEqual(result.imported, 1)
        XCTAssertTrue(result.failures.isEmpty)
        let manga = try XCTUnwrap(result.manifest.folders?.first(where: { $0.name == "Manga" }))
        let series = try XCTUnwrap(result.manifest.folders?.first(where: { $0.name == "Pipeline Manga" }))
        XCTAssertEqual(series.parentID, manga.id)
        XCTAssertEqual(result.manifest.entries.first?.folderID, series.id)
        XCTAssertEqual(result.manifest.entries.first?.originalName, "Chapter 7")
    }

    func testMinimalEPUBSpineParsing() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("EPUBTests-\(UUID().uuidString)", isDirectory: true)
        let source = base.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("OEBPS"), withIntermediateDirectories: true)
        try Data(#"<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>"#.utf8).write(to: source.appendingPathComponent("META-INF/container.xml"))
        try Data(#"<package><metadata><title>Test Book</title><creator>Author</creator></metadata><manifest><item id="c1" href="one.xhtml"/></manifest><spine><itemref idref="c1"/></spine></package>"#.utf8).write(to: source.appendingPathComponent("OEBPS/content.opf"))
        try Data("<html><body>Hello</body></html>".utf8).write(to: source.appendingPathComponent("OEBPS/one.xhtml"))
        let epub = base.appendingPathComponent("book.epub")
        try FileManager.default.zipItem(at: source, to: epub, shouldKeepParent: false)
        defer { try? FileManager.default.removeItem(at: base) }

        let book = try BookArchiveService.prepareEPUB(at: epub, identifier: UUID())
        XCTAssertEqual(book.title, "Test Book")
        XCTAssertEqual(book.author, "Author")
        XCTAssertEqual(book.chapters.map(\.lastPathComponent), ["one.xhtml"])
    }

    func testMangaReaderPageGroupingAndClampedStepping() {
        XCTAssertEqual(MangaReaderLogic.pageGroups(pageCount: 5, spread: false), [[0], [1], [2], [3], [4]])
        XCTAssertEqual(MangaReaderLogic.pageGroups(pageCount: 5, spread: true), [[0, 1], [2, 3], [4]])
        XCTAssertEqual(MangaReaderLogic.pageGroups(pageCount: 0, spread: true), [])
        XCTAssertEqual(MangaReaderLogic.steppedIndex(current: 0, delta: -1, count: 5), 0)
        XCTAssertEqual(MangaReaderLogic.steppedIndex(current: 2, delta: 1, count: 5), 3)
        XCTAssertEqual(MangaReaderLogic.steppedIndex(current: 4, delta: 1, count: 5), 4)
        XCTAssertEqual(MangaReaderLogic.resumePageGroup(savedPage: nil, pageCount: 5, spread: false), [0])
        XCTAssertEqual(MangaReaderLogic.resumePageGroup(savedPage: 3, pageCount: 5, spread: false), [3])
        XCTAssertEqual(MangaReaderLogic.resumePageGroup(savedPage: 3, pageCount: 5, spread: true), [2, 3])
        XCTAssertEqual(MangaReaderLogic.resumePageGroup(savedPage: 99, pageCount: 5, spread: false), [4])
        XCTAssertEqual(MangaReaderLogic.prefetchPageIndexes(around: 0, pageCount: 8), [1, 2, 3, 4, 5, 6, 7])
        XCTAssertEqual(MangaReaderLogic.prefetchPageIndexes(around: 4, pageCount: 8), [5, 6, 7, 3, 2, 1, 0])
        XCTAssertEqual(MangaReaderLogic.prefetchPageIndexes(around: 7, pageCount: 8), [6, 5, 4, 3])
        XCTAssertEqual(MangaReaderLogic.prefetchPageIndexes(around: 20, pageCount: 100).count, 20)
    }

    func testMangaResumePrefersPartialProgressOverNewerBulkReadTimestamps() {
        let now = Date()
        let progress = [
            MangaReaderLogic.ChapterProgress(lastPage: 57, pageCount: 58, completed: true, lastRead: now),
            MangaReaderLogic.ChapterProgress(lastPage: 38, pageCount: 50, completed: false, lastRead: now.addingTimeInterval(-300)),
            MangaReaderLogic.ChapterProgress(lastPage: nil, pageCount: 44, completed: false, lastRead: nil)
        ]
        XCTAssertEqual(MangaReaderLogic.resumeChapterIndex(progress), 1)
    }

    func testMangaResumeUsesHighestCompletedChapterAsReadThroughBoundary() {
        let progress = [
            MangaReaderLogic.ChapterProgress(lastPage: 57, pageCount: 58, completed: true, lastRead: Date()),
            MangaReaderLogic.ChapterProgress(lastPage: 49, pageCount: 50, completed: true, lastRead: Date()),
            MangaReaderLogic.ChapterProgress(lastPage: nil, pageCount: 44, completed: false, lastRead: nil)
        ]
        XCTAssertEqual(MangaReaderLogic.resumeChapterIndex(progress), 1)
    }

    func testSmartFileNameSanitizationIsStableAndFilesystemSafe() {
        XCTAssertEqual(SmartFileNamingService.sanitizedStem("  Jujutsu / Kaisen: Chapter 24?  "), "Jujutsu Kaisen Chapter 24")
        XCTAssertEqual(SmartFileNamingService.sanitizedStem("A   clear   document title with too many trailing words here"), "A clear document title with too many")
        XCTAssertTrue(SmartFileNamingService.sanitizedStem(String(repeating: "a", count: 200)).count <= 80)
    }

    func testLargeMediaReviewEstimatesAreMonotonic() {
        let candidate = LargeMediaCandidate(url: URL(fileURLWithPath: "/tmp/episode.mov"), byteCount: 500_000_000)
        XCTAssertEqual(candidate.estimatedBytes(for: .original), 500_000_000)
        XCTAssertLessThan(candidate.estimatedBytes(for: .fullHD), candidate.estimatedBytes(for: .original))
        XCTAssertLessThan(candidate.estimatedBytes(for: .HD), candidate.estimatedBytes(for: .fullHD))
        XCTAssertEqual(MediaCompressionChoice.fullHD.estimatedSavingsBytes(from: 500_000_000), 190_000_000)
        XCTAssertEqual(MediaCompressionChoice.HD.estimatedSavingsBytes(from: 500_000_000), 330_000_000)
        XCTAssertEqual(LargeMediaCompressionService.reviewThreshold, 100 * 1_024 * 1_024)
    }

    func testVideoCompressionDefaultsToSpaceSavingHEVCAndFindsSmallVideos() throws {
        XCTAssertEqual(MediaCompressionChoice.storageDefault, .fullHD)
        XCTAssertEqual(MediaCompressionChoice.storageDefault.preset, AVAssetExportPresetHEVC1920x1080)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let video = directory.appendingPathComponent("small.mp4")
        try Data(repeating: 0x42, count: 4_096).write(to: video)

        XCTAssertNil(LargeMediaCompressionService.candidate(for: video))
        XCTAssertEqual(LargeMediaCompressionService.compressionCandidate(for: video)?.byteCount, 4_096)
    }

    func testCompressedReplacementKeepsEntryIdentityAndReplacesEncryptedPayload() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try VaultStore.createVault(in: root, passphrase: "123456")
        let unlocked = try VaultStore.unlockVault(in: root, passphrase: "123456")

        let originalURL = root.appendingPathComponent("Episode.mp4")
        let originalData = Data(repeating: 0x41, count: 8_192)
        try originalData.write(to: originalURL)
        let imported = try VaultStore.importFile(
            at: originalURL,
            folderURL: root,
            key: unlocked.1,
            currentManifest: unlocked.2
        )
        let originalEntry = try XCTUnwrap(imported.entries.first)

        let replacementDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: replacementDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: replacementDirectory) }
        let replacementURL = replacementDirectory.appendingPathComponent("Episode.mp4")
        let replacementData = Data(repeating: 0x24, count: 2_048)
        try replacementData.write(to: replacementURL)

        let replaced = try VaultStore.replaceEntryFile(
            originalEntry,
            with: replacementURL,
            folderURL: root,
            key: unlocked.1,
            currentManifest: imported
        )
        let replacementEntry = try XCTUnwrap(replaced.entries.first)
        XCTAssertEqual(replacementEntry.id, originalEntry.id)
        XCTAssertEqual(replacementEntry.originalName, "Episode.mp4")
        XCTAssertEqual(replacementEntry.plainByteCount, Int64(replacementData.count))
        XCTAssertNotEqual(replacementEntry.blobName, originalEntry.blobName)
        let preview = try VaultStore.decryptedPreviewURL(for: replacementEntry, folderURL: root, key: unlocked.1)
        XCTAssertEqual(try Data(contentsOf: preview), replacementData)
        XCTAssertThrowsError(try VaultStore.decryptedPreviewURL(for: originalEntry, folderURL: root, key: unlocked.1))
    }

    func testTweetURLDetectionOnlyAcceptsStatusLinks() {
        XCTAssertTrue(TweetMetadataService.isTweetURL(URL(string: "https://x.com/example/status/123456789")!))
        XCTAssertTrue(TweetMetadataService.isTweetURL(URL(string: "https://mobile.twitter.com/example/status/123456789?s=20")!))
        XCTAssertFalse(TweetMetadataService.isTweetURL(URL(string: "https://x.com/example")!))
        XCTAssertFalse(TweetMetadataService.isTweetURL(URL(string: "https://example.com/status/123456789")!))
    }

    func testRequestPacerAppliesCooldownAfterCompletion() async throws {
        let pacer = VaultRequestPacer(minimumInterval: .milliseconds(100))
        try await pacer.waitForTurn()
        await pacer.recordCompletion()

        let clock = ContinuousClock()
        let start = clock.now
        try await pacer.waitForTurn()
        let elapsed = start.duration(to: clock.now)

        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(90))
    }

    func testTweetMarkdownParserSelectsRequestedPostFromThreadAndExtractsMedia() throws {
        let markdown = """
        # 1/2 — Post by First Author (@first)

        Post ID: 111
        Source: https://x.com/first/status/111

        Text:

        > This is the wrong post.

        # 2/2 — Post by Mark Zuckerberg (@finkd)

        Post ID: 222
        Source: https://x.com/finkd/status/222

        Author:
        - Profile: https://x.com/finkd
        - Avatar: https://pbs.twimg.com/profile_images/avatar_normal.jpg

        Text:

        > Shipping a new thing today.
        >
        > Here is why it matters. [photo](https://pbs.twimg.com/media/photo.jpg)

        Media:
        - photo: https://pbs.twimg.com/media/photo.jpg
        """

        let parsed = try XCTUnwrap(TweetMetadataService.parseMarkdown(markdown, matchingStatusID: "222"))
        XCTAssertEqual(parsed.displayTitle, "Mark Zuckerberg (@finkd)")
        XCTAssertEqual(parsed.text, "Shipping a new thing today.\n\nHere is why it matters.")
        XCTAssertEqual(parsed.imageURL?.absoluteString, "https://pbs.twimg.com/media/photo.jpg")
    }

    func testTweetMarkdownParserFallsBackToAvatarForVideoPosts() throws {
        let markdown = """
        # X Post by Example (@example)

        Post ID: 333

        Author:
        - Avatar: https://pbs.twimg.com/profile_images/example_normal.jpg

        Text:

        > Watch this. [video](https://video.twimg.com/example.mp4)

        Media:
        - video: https://video.twimg.com/example.mp4
        """

        let parsed = try XCTUnwrap(TweetMetadataService.parseMarkdown(markdown, matchingStatusID: "333"))
        XCTAssertEqual(parsed.text, "Watch this.")
        XCTAssertEqual(parsed.imageURL?.absoluteString, "https://pbs.twimg.com/profile_images/example_normal.jpg")
    }

    func testHiddenDescendantsNeverBecomeAggregateVisibleAfterUnlock() {
        let hidden = VaultFolder(
            id: UUID(), name: "Hidden", createdAt: Date(), isPrivate: true,
            pinHash: "pin", isHidden: true
        )
        let nested = VaultFolder(id: UUID(), name: "Nested", createdAt: Date(), parentID: hidden.id)
        let entry = VaultEntry(
            id: UUID(), originalName: "private.jpg", contentTypeIdentifier: "public.jpeg",
            importedAt: Date(), plainByteCount: 100, encryptedByteCount: 140,
            blobName: "private.vaultblob", kind: .photo, folderID: nested.id, deletedAt: nil
        )
        let folders = [hidden, nested]
        let unlocked: Set<UUID> = [hidden.id, nested.id]

        XCTAssertTrue(VaultVisibilityPolicy.isInHiddenHierarchy(folderID: nested.id, folders: folders))
        XCTAssertFalse(VaultVisibilityPolicy.entryCanAppearInAggregate(entry, folders: folders, unlockedFolderIDs: unlocked))
        XCTAssertFalse(VaultVisibilityPolicy.folderCanAppearInAggregate(nested, folders: folders, unlockedFolderIDs: unlocked))
    }

    func testUnlockedPrivateNonHiddenContentCanStillFollowPrivateVisibilityRules() {
        let privateFolder = VaultFolder(
            id: UUID(), name: "Private", createdAt: Date(), isPrivate: true, pinHash: "pin"
        )
        let entry = VaultEntry(
            id: UUID(), originalName: "document.pdf", contentTypeIdentifier: "com.adobe.pdf",
            importedAt: Date(), plainByteCount: 100, encryptedByteCount: 140,
            blobName: "document.vaultblob", kind: .document, folderID: privateFolder.id, deletedAt: nil
        )

        XCTAssertFalse(VaultVisibilityPolicy.entryCanAppearInAggregate(entry, folders: [privateFolder], unlockedFolderIDs: []))
        XCTAssertTrue(VaultVisibilityPolicy.entryCanAppearInAggregate(entry, folders: [privateFolder], unlockedFolderIDs: [privateFolder.id]))
    }

    func testLibraryIndexConcealsHiddenContentBeforePublishingLookupTables() throws {
        let hidden = VaultFolder(id: UUID(), name: "Hidden", createdAt: Date(), isHidden: true)
        let nested = VaultFolder(id: UUID(), name: "Nested", createdAt: Date(), parentID: hidden.id)
        let regular = VaultFolder(id: UUID(), name: "Regular", createdAt: Date())
        let hiddenEntry = VaultEntry(
            id: UUID(), originalName: "hidden.jpg", contentTypeIdentifier: UTType.jpeg.identifier,
            importedAt: Date(), plainByteCount: 10, encryptedByteCount: 20,
            blobName: "hidden.vaultblob", kind: .photo, folderID: nested.id, deletedAt: nil,
            tags: ["Secret"]
        )
        let regularEntry = VaultEntry(
            id: UUID(), originalName: "regular.jpg", contentTypeIdentifier: UTType.jpeg.identifier,
            importedAt: Date(), plainByteCount: 30, encryptedByteCount: 40,
            blobName: "regular.vaultblob", kind: .photo, folderID: regular.id, deletedAt: nil,
            tags: ["Travel"]
        )
        let manifest = VaultManifest(
            version: 4,
            updatedAt: Date(),
            entries: [hiddenEntry, regularEntry],
            folders: [hidden, nested, regular]
        )

        let visibility = VaultVisibilityIndex.build(
            folders: manifest.folders ?? [],
            unlockedFolderIDs: [hidden.id, nested.id]
        )
        XCTAssertTrue(visibility.hiddenFolderIDs.contains(nested.id))
        XCTAssertFalse(visibility.aggregateVisibleFolderIDs.contains(nested.id))
        XCTAssertTrue(visibility.aggregateVisibleFolderIDs.contains(regular.id))

        // The first-frame display projection is independently usable before
        // any OCR, transcript, or other search text is normalized.
        let displayIndex = try XCTUnwrap(
            VaultLibraryDisplayIndexSnapshot.build(
                manifest: manifest,
                unlockedFolderIDs: [hidden.id, nested.id]
            )
        )
        XCTAssertEqual(displayIndex.activeEntriesByFolderID[nested.id]?.map(\.id), [hiddenEntry.id])
        XCTAssertEqual(displayIndex.activeEntriesByFolderID[regular.id]?.map(\.id), [regularEntry.id])

        let searchIndex = try XCTUnwrap(
            VaultLibrarySearchIndexSnapshot.build(
                manifest: manifest,
                displayIndex: displayIndex
            )
        )
        XCTAssertNil(searchIndex.searchDocumentsByID[hiddenEntry.id])
        XCTAssertNotNil(searchIndex.searchDocumentsByID[regularEntry.id])
        XCTAssertNil(searchIndex.visibleTagCounts["Secret"])
        XCTAssertEqual(searchIndex.visibleTagCounts["Travel"], 1)

        let index = try XCTUnwrap(
            VaultLibraryIndexSnapshot.build(
                manifest: manifest,
                unlockedFolderIDs: [hidden.id, nested.id]
            )
        )
        XCTAssertEqual(index.activeEntriesByFolderID[nested.id]?.map(\.id), [hiddenEntry.id])
        XCTAssertEqual(index.activeEntriesByFolderID[regular.id]?.map(\.id), [regularEntry.id])
        XCTAssertFalse(index.visibility.aggregateVisibleFolderIDs.contains(nested.id))
        // The flattened corpus is now split per field so matches can be
        // scoped and ranked. The same values remain searchable.
        let document = try XCTUnwrap(index.searchDocumentsByID[regularEntry.id])
        XCTAssertEqual(document.value(for: .name), "regular.jpg")
        XCTAssertEqual(document.value(for: .kind), "photo")
        XCTAssertEqual(document.value(for: .folder), "regular")
    }

    func testInputOrganizerCreatesNestedSourceFoldersAndLeavesAmbiguousItemsInInput() throws {
        let input = VaultFolder(id: UUID(), name: "Input", createdAt: Date(), iconName: "tray.full.fill")
        let instagram = VaultFolder(
            id: UUID(), name: "Instagram", createdAt: Date(), iconName: "camera.fill", parentID: input.id
        )
        let instagramEntry = VaultEntry(
            id: UUID(), originalName: "post.mp4", contentTypeIdentifier: UTType.mpeg4Movie.identifier,
            importedAt: Date(), plainByteCount: 10, encryptedByteCount: 20,
            blobName: "instagram.vaultblob", kind: .video, folderID: input.id, deletedAt: nil,
            sourceURL: "https://www.instagram.com/reel/example/"
        )
        let redditEntry = VaultEntry(
            id: UUID(), originalName: "clip.mp4", contentTypeIdentifier: UTType.mpeg4Movie.identifier,
            importedAt: Date(), plainByteCount: 10, encryptedByteCount: 20,
            blobName: "reddit.vaultblob", kind: .video, folderID: input.id, deletedAt: nil,
            sourceURL: "https://v.redd.it/example"
        )
        let unknownEntry = VaultEntry(
            id: UUID(), originalName: "AQ-unknown.mp4", contentTypeIdentifier: UTType.mpeg4Movie.identifier,
            importedAt: Date(), plainByteCount: 10, encryptedByteCount: 20,
            blobName: "unknown.vaultblob", kind: .video, folderID: input.id, deletedAt: nil
        )
        let alreadyOrganized = VaultEntry(
            id: UUID(), originalName: "old-post.mp4", contentTypeIdentifier: UTType.mpeg4Movie.identifier,
            importedAt: Date(), plainByteCount: 10, encryptedByteCount: 20,
            blobName: "old.vaultblob", kind: .video, folderID: instagram.id, deletedAt: nil,
            sourceURL: "https://instagram.com/p/old/"
        )
        let manifest = VaultManifest(
            version: 4,
            updatedAt: Date(),
            entries: [instagramEntry, redditEntry, unknownEntry, alreadyOrganized],
            folders: [input, instagram]
        )

        let result = try XCTUnwrap(VaultInputOrganizer.organize(manifest))
        XCTAssertEqual(result.movedCount, 2)
        XCTAssertEqual(result.createdFolderCount, 1)
        XCTAssertEqual(result.unclassifiedCount, 1)
        XCTAssertEqual(
            result.manifest.entries.first(where: { $0.id == instagramEntry.id })?.folderID,
            instagram.id,
            "The organizer should reuse an existing Input/Instagram folder."
        )
        let redditFolder = try XCTUnwrap(result.manifest.folders?.first(where: {
            $0.parentID == input.id && $0.name == "Reddit"
        }))
        XCTAssertEqual(result.manifest.entries.first(where: { $0.id == redditEntry.id })?.folderID, redditFolder.id)
        XCTAssertEqual(result.manifest.entries.first(where: { $0.id == unknownEntry.id })?.folderID, input.id)
        XCTAssertEqual(result.manifest.entries.first(where: { $0.id == alreadyOrganized.id })?.folderID, instagram.id)

        let repeated = try XCTUnwrap(VaultInputOrganizer.organize(result.manifest))
        XCTAssertEqual(repeated.movedCount, 0)
        XCTAssertEqual(repeated.createdFolderCount, 0)
    }

    func testInputSourceClassifierUsesFutureImportProvenance() {
        XCTAssertEqual(
            VaultInputSourceClassifier.destination(
                sourceApplication: "Photos",
                sourceURL: nil,
                originalName: "IMG_0001.HEIC",
                kind: .photo
            )?.name,
            "Photos"
        )
        XCTAssertEqual(
            VaultInputSourceClassifier.destination(
                sourceApplication: nil,
                sourceURL: "https://www.tiktok.com/@example/video/1",
                originalName: "video.mp4",
                kind: .video
            )?.name,
            "TikTok"
        )
        XCTAssertEqual(
            VaultInputSourceClassifier.destination(
                sourceApplication: nil,
                sourceURL: "https://www.tumblr.com/photoblog/123456789/post-title",
                originalName: "photoblog-123456789.contextpost",
                kind: .document
            )?.name,
            "Tumblr"
        )
        XCTAssertEqual(
            VaultInputSourceClassifier.destination(
                sourceApplication: nil,
                sourceURL: nil,
                originalName: "www.reddit.jpeg",
                kind: .photo
            )?.name,
            "Reddit"
        )
        XCTAssertNil(VaultInputSourceClassifier.destination(
            sourceApplication: nil,
            sourceURL: nil,
            originalName: "unknown.bin",
            kind: .other
        ))
    }

    func testInputDisplayIncludesVisibleSourceDescendantsButKeepsSourceViewsNarrow() {
        let input = VaultFolder(id: UUID(), name: "Input", createdAt: Date())
        let instagram = VaultFolder(id: UUID(), name: "Instagram", createdAt: Date(), parentID: input.id)
        let nested = VaultFolder(id: UUID(), name: "Saved", createdAt: Date(), parentID: instagram.id)
        let hidden = VaultFolder(id: UUID(), name: "Hidden", createdAt: Date(), isHidden: true, parentID: input.id)
        func entry(_ name: String, folderID: UUID) -> VaultEntry {
            VaultEntry(
                id: UUID(), originalName: name, contentTypeIdentifier: UTType.jpeg.identifier,
                importedAt: Date(), plainByteCount: 10, encryptedByteCount: 20,
                blobName: "\(name).vaultblob", kind: .photo, folderID: folderID, deletedAt: nil
            )
        }
        let directEntry = entry("direct.jpg", folderID: input.id)
        let instagramEntry = entry("instagram.jpg", folderID: instagram.id)
        let nestedEntry = entry("nested.jpg", folderID: nested.id)
        let hiddenEntry = entry("hidden.jpg", folderID: hidden.id)
        let entriesByFolder = [
            input.id: [directEntry],
            instagram.id: [instagramEntry],
            nested.id: [nestedEntry],
            hidden.id: [hiddenEntry]
        ]
        let children = [
            input.id: [instagram.id, hidden.id],
            instagram.id: [nested.id]
        ]
        let visible: Set<UUID> = [input.id, instagram.id, nested.id]

        let inputEntries = VaultFolderDisplayEntries.entries(
            for: input,
            activeEntriesByFolderID: entriesByFolder,
            childFolderIDsByParent: children,
            aggregateVisibleFolderIDs: visible
        )
        XCTAssertEqual(Set(inputEntries.map(\.id)), Set([directEntry.id, instagramEntry.id, nestedEntry.id]))
        XCTAssertFalse(inputEntries.contains(where: { $0.id == hiddenEntry.id }))

        let sourceEntries = VaultFolderDisplayEntries.entries(
            for: instagram,
            activeEntriesByFolderID: entriesByFolder,
            childFolderIDsByParent: children,
            aggregateVisibleFolderIDs: visible
        )
        XCTAssertEqual(sourceEntries.map(\.id), [instagramEntry.id])
    }

    func testShareAttachmentPolicyPrefersAllMediaForMultiAttachmentShares() {
        let providers = [
            [UTType.jpeg.identifier, UTType.url.identifier],
            [UTType.mpeg4Movie.identifier],
            [UTType.png.identifier],
            [UTType.plainText.identifier]
        ]
        XCTAssertTrue(ShareAttachmentPolicy.shouldPreferMedia(for: providers))
        XCTAssertEqual(
            ShareAttachmentPolicy.preferredMediaTypeIdentifier(in: providers[1]),
            UTType.mpeg4Movie.identifier
        )
    }

    func testShareAttachmentPolicyKeepsSingleTweetAsLinkFallback() {
        let providers = [[UTType.url.identifier, UTType.jpeg.identifier, UTType.plainText.identifier]]
        XCTAssertFalse(ShareAttachmentPolicy.shouldPreferMedia(for: providers))
    }

    func testShareExtensionAdvertisesLargeDiskBackedAttachmentCapacity() throws {
        let plugInsURL = try XCTUnwrap(Bundle.main.builtInPlugInsURL)
        let extensionURL = plugInsURL.appendingPathComponent("StorageShare.appex")
        let extensionBundle = try XCTUnwrap(Bundle(url: extensionURL))
        let extensionInfo = try XCTUnwrap(extensionBundle.infoDictionary?["NSExtension"] as? [String: Any])
        let attributes = try XCTUnwrap(extensionInfo["NSExtensionAttributes"] as? [String: Any])
        let rule = try XCTUnwrap(attributes["NSExtensionActivationRule"] as? [String: Any])

        XCTAssertGreaterThanOrEqual(rule["NSExtensionActivationSupportsAttachmentsWithMaxCount"] as? Int ?? 0, 10_000)
        XCTAssertGreaterThanOrEqual(rule["NSExtensionActivationSupportsFileWithMaxCount"] as? Int ?? 0, 10_000)
        XCTAssertGreaterThanOrEqual(rule["NSExtensionActivationSupportsImageWithMaxCount"] as? Int ?? 0, 10_000)
        XCTAssertGreaterThanOrEqual(rule["NSExtensionActivationSupportsMovieWithMaxCount"] as? Int ?? 0, 10_000)
    }

    func testSMBMountNormalizesServerAndRemoteFolder() {
        let mount = SMBMount(
            displayName: "Anime",
            server: "smb://nas.local/",
            share: "/Media/",
            rootPath: "\\Anime\\Season 1\\",
            username: "bryce"
        )
        XCTAssertEqual(mount.server, "nas.local")
        XCTAssertEqual(mount.share, "Media")
        XCTAssertEqual(mount.rootPath, "/Anime/Season 1")
        XCTAssertEqual(mount.serverURL?.absoluteString, "smb://nas.local")
        XCTAssertEqual(mount.address, "smb://nas.local/Media/Anime/Season%201")
    }

    func testSMBAddressParsesLikeFilesApp() throws {
        let full = try SMBMount.parseAddress("smb://bryce@192.168.86.38/Files/Anime/Season%201")
        XCTAssertEqual(full.server, "192.168.86.38")
        XCTAssertEqual(full.share, "Files")
        XCTAssertEqual(full.rootPath, "/Anime/Season 1")
        XCTAssertEqual(full.username, "bryce")
        XCTAssertEqual(full.suggestedDisplayName, "Season 1")

        let shorthand = try SMBMount.parseAddress("bryces-Mac-mini-2.local/Files/Anime")
        XCTAssertEqual(shorthand.server, "bryces-Mac-mini-2.local")
        XCTAssertEqual(shorthand.share, "Files")
        XCTAssertEqual(shorthand.rootPath, "/Anime")
        XCTAssertThrowsError(try SMBMount.parseAddress("smb://192.168.86.38"))
    }

    func testSMBEpisodePresentationAndEmbeddedMP4Metadata() throws {
        func uint32(_ value: UInt32) -> Data {
            Data([
                UInt8(truncatingIfNeeded: value >> 24),
                UInt8(truncatingIfNeeded: value >> 16),
                UInt8(truncatingIfNeeded: value >> 8),
                UInt8(truncatingIfNeeded: value)
            ])
        }
        func atom(_ type: [UInt8], _ payload: Data) -> Data {
            uint32(UInt32(payload.count + 8)) + Data(type) + payload
        }
        func metadataItem(_ type: [UInt8], text: String) -> Data {
            atom(type, atom(Array("data".utf8), Data(repeating: 0, count: 8) + Data(text.utf8)))
        }
        func integerItem(_ type: [UInt8], value: UInt32) -> Data {
            atom(type, atom(Array("data".utf8), Data(repeating: 0, count: 8) + uint32(value)))
        }

        let item = SMBRemoteItem(
            path: "/Season 1/Accomplices (1080p HD).mp4",
            name: "Accomplices (1080p HD).mp4",
            isDirectory: false,
            byteCount: 284_800_000
        )
        XCTAssertEqual(item.cleanDisplayName, "Accomplices")
        XCTAssertEqual(item.resolutionLabel, "1080p")

        var movieHeader = Data(repeating: 0, count: 100)
        movieHeader.replaceSubrange(12..<16, with: uint32(1_000))
        movieHeader.replaceSubrange(16..<20, with: uint32(1_440_000))
        let list = atom(Array("ilst".utf8),
            metadataItem([0xA9, 0x6E, 0x61, 0x6D], text: "Accomplices") +
            metadataItem(Array("tvsh".utf8), text: "Jujutsu Kaisen") +
            integerItem(Array("tvsn".utf8), value: 1) +
            integerItem(Array("tves".utf8), value: 24) +
            metadataItem(Array("tven".utf8), text: "S01E24")
        )
        let meta = atom(Array("meta".utf8), Data(repeating: 0, count: 4) + list)
        let moov = atom(Array("moov".utf8), atom(Array("mvhd".utf8), movieHeader) + atom(Array("udta".utf8), meta))
        let file = atom(Array("ftyp".utf8), Data(repeating: 0, count: 12)) + moov
        let parsed = try XCTUnwrap(SMBMP4MetadataParser.parse(file))
        XCTAssertEqual(parsed.title, "Accomplices")
        XCTAssertEqual(parsed.show, "Jujutsu Kaisen")
        XCTAssertEqual(parsed.seasonNumber, 1)
        XCTAssertEqual(parsed.episodeNumber, 24)
        XCTAssertEqual(parsed.episodeLabel, "S1 E24")
        XCTAssertEqual(parsed.durationLabel, "24 min")
        XCTAssertEqual(SMBMP4MetadataParser.requiredPrefixLength(from: file), file.count)
    }

    func testSMBPasswordRoundTripsThroughDeviceKeychain() throws {
        let id = UUID()
        defer { SMBMountStore.removePassword(for: id) }
        try SMBMountStore.savePassword("saved-on-device", for: id)
        XCTAssertEqual(try SMBMountStore.password(for: id), "saved-on-device")
    }

    @MainActor
    func testSMBControllerDoesNoNetworkWorkAtInitializationAndPublishesAtomicSnapshot() async throws {
        let mount = SMBMount(
            displayName: "Anime",
            server: "nas.local",
            share: "Media",
            rootPath: "Anime",
            username: "bryce"
        )
        let service = DelayedSMBTestService()
        let controller = SMBMountController(
            service: service,
            mounts: [mount],
            passwordProvider: { _ in "password" }
        )
        let callsBeforeSelection = await service.listCallCount()
        XCTAssertEqual(callsBeforeSelection, 0, "Constructing the browser must never perform SMB work on startup.")

        controller.select(mount)
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertNil(controller.currentItems, "A partial directory listing must never appear while enumeration is running.")
        XCTAssertTrue(controller.isRefreshingCurrent)

        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(controller.currentItems?.map(\.name), ["Season 1", "Episode 1.mkv"])
        XCTAssertFalse(controller.isRefreshingCurrent)
    }

    @MainActor
    func testSMBControllerPreloadsTopLevelDirectoriesBeforeNavigation() async throws {
        let mount = SMBMount(
            displayName: "Anime",
            server: "nas.local",
            share: "Media",
            rootPath: "Anime",
            username: "bryce"
        )
        let service = PrefetchSMBTestService()
        let controller = SMBMountController(
            service: service,
            mounts: [mount],
            passwordProvider: { _ in "password" }
        )

        controller.select(mount)
        for _ in 0..<20 where controller.snapshots.count < 3 {
            try await Task.sleep(for: .milliseconds(25))
        }

        let calls = await service.listedPaths()
        XCTAssertTrue(calls.contains("/Anime"))
        XCTAssertTrue(calls.contains("/Anime/Season 1"))
        XCTAssertTrue(calls.contains("/Anime/Season 2"))

        let seasonOne = try XCTUnwrap(controller.currentItems?.first(where: { $0.name == "Season 1" }))
        controller.openDirectory(seasonOne)
        XCTAssertEqual(controller.currentItems?.map(\.name), ["Episode 1.mkv"])
        XCTAssertFalse(controller.isRefreshingCurrent)
    }

    func testSMBRemoteItemRecognizesImageAndVideoPreviewTypes() {
        let image = SMBRemoteItem(path: "/cover.jpg", name: "cover.jpg", isDirectory: false, byteCount: 1_000)
        let mp4 = SMBRemoteItem(path: "/episode.mp4", name: "episode.mp4", isDirectory: false, byteCount: 1_000)
        let mkv = SMBRemoteItem(path: "/episode.mkv", name: "episode.mkv", isDirectory: false, byteCount: 1_000)

        XCTAssertTrue(image.supportsRemotePreview)
        XCTAssertTrue(mp4.supportsRemoteVideoPreview)
        XCTAssertFalse(mkv.supportsRemotePreview, "Unsupported containers should retain the media icon instead of triggering a doomed preview request.")
        XCTAssertTrue(mkv.isVideoFile)
    }
}

private actor DelayedSMBTestService: SMBServing {
    private var listCalls = 0

    func listCallCount() -> Int { listCalls }

    func list(mount: SMBMount, path: String, password: String) async throws -> [SMBRemoteItem] {
        listCalls += 1
        try await Task.sleep(for: .milliseconds(100))
        return [
            SMBRemoteItem(path: "/Anime/Season 1", name: "Season 1", isDirectory: true, byteCount: 0),
            SMBRemoteItem(path: "/Anime/Episode 1.mkv", name: "Episode 1.mkv", isDirectory: false, byteCount: 500_000_000)
        ]
    }

    func download(mount: SMBMount, item: SMBRemoteItem, password: String, to destination: URL) async throws {}
}

private actor PrefetchSMBTestService: SMBServing {
    private var paths: [String] = []

    func listedPaths() -> [String] { paths }

    func list(mount: SMBMount, path: String, password: String) async throws -> [SMBRemoteItem] {
        paths.append(path)
        try await Task.sleep(for: .milliseconds(60))
        switch SMBMount.normalizedPath(path) {
        case "/Anime":
            return [
                SMBRemoteItem(path: "/Anime/Season 1", name: "Season 1", isDirectory: true, byteCount: 0),
                SMBRemoteItem(path: "/Anime/Season 2", name: "Season 2", isDirectory: true, byteCount: 0),
                SMBRemoteItem(path: "/Anime/cover.jpg", name: "cover.jpg", isDirectory: false, byteCount: 1_000)
            ]
        case "/Anime/Season 1":
            return [SMBRemoteItem(path: "/Anime/Season 1/Episode 1.mkv", name: "Episode 1.mkv", isDirectory: false, byteCount: 500_000_000)]
        case "/Anime/Season 2":
            return [SMBRemoteItem(path: "/Anime/Season 2/Episode 2.mkv", name: "Episode 2.mkv", isDirectory: false, byteCount: 500_000_000)]
        default:
            return []
        }
    }

    func download(mount: SMBMount, item: SMBRemoteItem, password: String, to destination: URL) async throws {}
}
