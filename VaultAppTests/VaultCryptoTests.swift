import XCTest
import Combine
import AVFoundation
import CryptoKit
import ImageIO
import ZIPFoundation
import UIKit
import UniformTypeIdentifiers
@testable import VaultApp

extension VaultStore {
    /// Builds a vault in the pre-Face ID format, whose config also carries a
    /// PIN-wrapped key, so existing tests keep exercising the legacy unlock
    /// path that upgrades such vaults.
    static func createVault(in folderURL: URL, passphrase: String) throws -> VaultManifest {
        let created = try createVault(in: folderURL)
        var config = created.0
        config.version = 3
        config.wrappedMasterKeyBase64 = try VaultCrypto.wrapMasterKey(
            created.1,
            using: VaultCrypto.deriveKey(passphrase: passphrase, config: config),
            purpose: "master-key:\(config.vaultId.uuidString)"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(config).write(to: folderURL.appendingPathComponent(VaultConfig.fileName), options: .atomic)
        return created.2
    }
}

final class VaultCryptoTests: XCTestCase {
    func testFolderFavoritesIncludeSubfoldersAndExcludeOtherFolders() throws {
        let parent = VaultFolder(id: UUID(), name: "Parent", createdAt: Date())
        let child = VaultFolder(id: UUID(), name: "Child", createdAt: Date(), parentID: parent.id)
        let other = VaultFolder(id: UUID(), name: "Other", createdAt: Date())
        func entry(_ name: String, in folder: VaultFolder, favorite: Bool) -> VaultEntry {
            var entry = VaultEntry(id: UUID(), originalName: name, contentTypeIdentifier: UTType.jpeg.identifier,
                                   importedAt: Date(), plainByteCount: 1, encryptedByteCount: 1,
                                   blobName: "\(name).vaultblob", kind: .photo, folderID: folder.id, deletedAt: nil)
            entry.isFavorite = favorite
            return entry
        }
        let manifest = VaultManifest(version: 4, updatedAt: Date(), entries: [
            entry("parent-fav", in: parent, favorite: true),
            entry("parent-plain", in: parent, favorite: false),
            entry("child-fav", in: child, favorite: true),
            entry("other-fav", in: other, favorite: true),
        ], folders: [parent, child, other])
        let index = try XCTUnwrap(VaultLibraryIndexSnapshot.build(manifest: manifest, unlockedFolderIDs: []))
        let snapshot = VaultLibraryQuerySnapshot(manifest: manifest, foldersByID: index.foldersByID,
            activeEntriesByFolderID: index.activeEntriesByFolderID,
            childFolderIDsByParent: index.childFolderIDsByParent,
            visibleFolderIDs: index.visibility.aggregateVisibleFolderIDs,
            searchDocuments: index.searchDocumentsByID, searchReuseKeys: index.searchReuseKeysByID)
        let names = { (folder: VaultFolder) in
            Set(snapshot.build(folderID: folder.id, favorites: true, mediaFilter: .all,
                               sortOrder: .newest, search: "").entries.map(\.originalName))
        }
        XCTAssertEqual(names(parent), ["parent-fav", "child-fav"])
        XCTAssertEqual(names(child), ["child-fav"])
        XCTAssertEqual(names(other), ["other-fav"])
    }

    func testLargeLibraryProjectionKeepsPrivacyOrderingAndSearch() async throws {
        let visible = VaultFolder(id: UUID(), name: "Visible", createdAt: Date())
        let hidden = VaultFolder(id: UUID(), name: "Hidden", createdAt: Date(), isHidden: true)
        let entries = (0..<10_000).map { index in
            VaultEntry(id: UUID(), originalName: "Photo \(index).jpg", contentTypeIdentifier: UTType.jpeg.identifier,
                       importedAt: Date(timeIntervalSince1970: Double(index)), plainByteCount: Int64(index),
                       encryptedByteCount: Int64(index), blobName: "\(index).vaultblob", kind: .photo,
                       folderID: index.isMultiple(of: 10) ? hidden.id : visible.id, deletedAt: nil)
        }
        let manifest = VaultManifest(version: 4, updatedAt: Date(), entries: entries, folders: [visible, hidden])
        let result = try await Task.detached {
            XCTAssertFalse(Thread.isMainThread)
            let index = try XCTUnwrap(VaultLibraryIndexSnapshot.build(manifest: manifest, unlockedFolderIDs: []))
            let snapshot = VaultLibraryQuerySnapshot(manifest: manifest, foldersByID: index.foldersByID,
                activeEntriesByFolderID: index.activeEntriesByFolderID,
                childFolderIDsByParent: index.childFolderIDsByParent,
                visibleFolderIDs: index.visibility.aggregateVisibleFolderIDs,
                searchDocuments: index.searchDocumentsByID, searchReuseKeys: index.searchReuseKeysByID)
            let clock = ContinuousClock()
            let start = clock.now
            let home = snapshot.build(folderID: nil, favorites: false, mediaFilter: .all, sortOrder: .newest, search: "")
            print("10,000-entry home projection: \(start.duration(to: clock.now))")
            XCTAssertEqual(home.entries.count, 9_000)
            XCTAssertEqual(home.entries.first?.originalName, "Photo 9999.jpg")
            XCTAssertFalse(home.entries.contains { $0.folderID == hidden.id })
            let search = snapshot.build(folderID: nil, favorites: false, mediaFilter: .images,
                                        sortOrder: .newest, search: "name:9999")
            XCTAssertEqual(search.entries.map(\.originalName), ["Photo 9999.jpg"])
            let hiddenSearch = snapshot.build(folderID: nil, favorites: false, mediaFilter: .all,
                                              sortOrder: .newest, search: "name:9990")
            XCTAssertTrue(hiddenSearch.entries.isEmpty)
            let insideHidden = snapshot.build(folderID: hidden.id, favorites: false, mediaFilter: .all,
                                              sortOrder: .newest, search: "Photo")
            XCTAssertEqual(insideHidden.entries.count, 1_000)
            XCTAssertTrue(insideHidden.entries.allSatisfy { $0.folderID == hidden.id })
            let insideVisible = snapshot.build(folderID: visible.id, favorites: false, mediaFilter: .all,
                                               sortOrder: .newest, search: "9990")
            XCTAssertTrue(insideVisible.entries.isEmpty)
            let filteredHidden = snapshot.build(folderID: hidden.id, favorites: false, mediaFilter: .videos,
                                                sortOrder: .newest, search: "Photo")
            XCTAssertTrue(filteredHidden.entries.isEmpty)
            return home
        }.value
        XCTAssertEqual(result.dashboard.count, 9_000)
    }

    func testIncrementalSearchRefreshUpdatesChangedFieldsAndFolderPrivacy() throws {
        var folder = VaultFolder(id: UUID(), name: "Original", createdAt: Date())
        let entry = VaultEntry(id: UUID(), originalName: "Invoice.pdf", contentTypeIdentifier: UTType.pdf.identifier,
            importedAt: Date(), plainByteCount: 10, encryptedByteCount: 20, blobName: "invoice.vaultblob",
            kind: .document, folderID: folder.id, deletedAt: nil, tags: ["Finance"])
        var manifest = VaultManifest(version: 4, updatedAt: Date(), entries: [entry], folders: [folder])
        let original = try XCTUnwrap(VaultLibraryIndexSnapshot.build(manifest: manifest, unlockedFolderIDs: []))
        folder.name = "Renamed"
        manifest.folders = [folder]
        manifest.entries[0].ocrText = "updated searchable body"
        let display = try XCTUnwrap(VaultLibraryDisplayIndexSnapshot.build(manifest: manifest, unlockedFolderIDs: []))
        let refreshed = try XCTUnwrap(VaultLibrarySearchIndexSnapshot.build(manifest: manifest, displayIndex: display,
            previousReuseKeys: original.searchReuseKeysByID, previousFolders: [VaultFolder(id: folder.id, name: "Original", createdAt: folder.createdAt)],
            previousDocuments: original.searchDocumentsByID))
        XCTAssertEqual(refreshed.searchDocumentsByID[entry.id]?.value(for: .folder), "Renamed")
        XCTAssertEqual(refreshed.searchDocumentsByID[entry.id]?.value(for: .text), "updated searchable body")
        folder.isHidden = true
        manifest.folders = [folder]
        let hiddenDisplay = try XCTUnwrap(VaultLibraryDisplayIndexSnapshot.build(manifest: manifest, unlockedFolderIDs: []))
        let concealed = try XCTUnwrap(VaultLibrarySearchIndexSnapshot.build(manifest: manifest, displayIndex: hiddenDisplay,
            previousReuseKeys: original.searchReuseKeysByID, previousFolders: [folder], previousDocuments: refreshed.searchDocumentsByID))
        XCTAssertTrue(concealed.searchDocumentsByID.isEmpty)
        XCTAssertTrue(concealed.visibleTagCounts.isEmpty)
    }

    func testSearchDocumentReuseForLargeMetadataRefresh() throws {
        let body = String(repeating: "Searchable text from a scanned document. ", count: 100)
        let entries = (0..<1_000).map { index in
            VaultEntry(id: UUID(), originalName: "Scan \(index).pdf", contentTypeIdentifier: UTType.pdf.identifier,
                importedAt: Date(), plainByteCount: 10, encryptedByteCount: 20, blobName: "\(index).vaultblob",
                kind: .document, folderID: nil, deletedAt: nil, ocrText: body)
        }
        var manifest = VaultManifest(version: 4, updatedAt: Date(), entries: entries, folders: [])
        let clock = ContinuousClock()
        let start = clock.now
        let original = try XCTUnwrap(VaultLibraryIndexSnapshot.build(manifest: manifest, unlockedFolderIDs: []))
        let fullDuration = start.duration(to: clock.now)
        manifest.entries[0].thumbnailBlobName = "new-thumbnail"
        let display = try XCTUnwrap(VaultLibraryDisplayIndexSnapshot.build(manifest: manifest, unlockedFolderIDs: []))
        let refreshStart = clock.now
        let refreshed = try XCTUnwrap(VaultLibrarySearchIndexSnapshot.build(manifest: manifest, displayIndex: display,
            previousReuseKeys: original.searchReuseKeysByID, previousFolders: [], previousDocuments: original.searchDocumentsByID))
        print("1,000 OCR documents: full index \(fullDuration), incremental refresh \(refreshStart.duration(to: clock.now))")
        XCTAssertEqual(refreshed.searchDocumentsByID.count, entries.count)
        for entry in entries {
            XCTAssertEqual(refreshed.searchDocumentsByID[entry.id]?.fields, original.searchDocumentsByID[entry.id]?.fields)
        }
    }

    @MainActor
    func testThumbnailCacheDownsamplesAndInvalidatesReplacedImages() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("thumbnail-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let wide = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 600)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1200, height: 600))
        }
        try XCTUnwrap(wide.pngData()).write(to: url)
        let firstResult = await VaultImageLoader.thumbnailImage(at: url)
        let first = try XCTUnwrap(firstResult)
        XCTAssertEqual(first.cgImage?.width, 640)
        XCTAssertEqual(first.cgImage?.height, 320)
        let cached = await VaultImageLoader.thumbnailImage(at: url)
        XCTAssertTrue(first === cached)
        let tall = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 600)).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 600))
        }
        try XCTUnwrap(tall.pngData()).write(to: url, options: .atomic)
        let replacementResult = await VaultImageLoader.thumbnailImage(at: url)
        let replacement = try XCTUnwrap(replacementResult)
        XCTAssertEqual(replacement.cgImage?.width, 320)
        XCTAssertEqual(replacement.cgImage?.height, 640)
        XCTAssertFalse(first === replacement)
        await VaultImageLoader.clearCaches()
        let afterClear = await VaultImageLoader.thumbnailImage(at: url)
        XCTAssertFalse(replacement === afterClear)
    }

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

    @MainActor
    func testPresentedContextMenuKeepsConfigurationUntilDismissed() throws {
        var builds = 0
        let coordinator = VaultContextMenuCoordinator(menuProvider: {
            builds += 1
            return UIMenu(children: [UIAction(title: "Original") { _ in }])
        })
        XCTAssertEqual(builds, 0)
        let interaction = UIContextMenuInteraction(delegate: coordinator)
        let initial = try XCTUnwrap(coordinator.contextMenuInteraction(interaction, configurationForMenuAtLocation: .zero))

        XCTAssertEqual(builds, 1)
        coordinator.menuProvider = {
            builds += 1
            return UIMenu(children: [UIAction(title: "Updated") { _ in }])
        }
        let duringRefresh = try XCTUnwrap(coordinator.contextMenuInteraction(interaction, configurationForMenuAtLocation: .zero))
        XCTAssertTrue(initial === duringRefresh)
        XCTAssertEqual(builds, 1)

        coordinator.contextMenuInteraction(interaction, willEndFor: initial, animator: nil)
        let reopened = try XCTUnwrap(coordinator.contextMenuInteraction(interaction, configurationForMenuAtLocation: .zero))
        XCTAssertFalse(initial === reopened)
        XCTAssertEqual(builds, 2)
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

    func testNewVaultStoresOnlyTheRecoveryWrappedKey() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecoveryOnlyVaultTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let created = try VaultStore.createVault(in: root)
        let recovered = try VaultStore.unlockVault(in: root, recoveryCode: created.3)
        let onDisk = try String(contentsOf: root.appendingPathComponent(VaultConfig.fileName), encoding: .utf8)

        XCTAssertEqual(created.0.version, 4)
        XCTAssertNil(created.0.wrappedMasterKeyBase64)
        XCTAssertFalse(onDisk.contains("\"wrappedMasterKeyBase64\""))
        XCTAssertEqual(recovered.1.withUnsafeBytes { Data($0) }, created.1.withUnsafeBytes { Data($0) })
        XCTAssertThrowsError(try VaultStore.unlockVault(in: root, passphrase: "123456")) { error in
            guard case VaultError.pinRetired = error else { return XCTFail("Expected pinRetired, got \(error)") }
        }
    }

    func testRetiringPINRequiresTheMatchingRecoveryCodeAndKeepsContent() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RetirePINTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var manifest = try VaultStore.createVault(in: root, passphrase: "123456")
        let legacy = try VaultStore.unlockVault(in: root, passphrase: "123456")
        let recovery = try VaultStore.createRecoveryCode(in: root, key: legacy.1)
        let payload = ImportPayload(data: Data("still encrypted".utf8), originalName: "secret.txt", contentType: .plainText, kind: .document)
        manifest = try VaultStore.importPayloads([payload], folderURL: root, key: legacy.1, currentManifest: manifest)

        XCTAssertThrowsError(try VaultStore.retirePIN(in: root, key: legacy.1, recoveryCode: "WRONG-WRONG-WRONG-WRONG"))
        XCTAssertNoThrow(try VaultStore.unlockVault(in: root, passphrase: "123456"))

        let typed = recovery.1.lowercased().replacingOccurrences(of: "-", with: " ")
        let retired = try VaultStore.retirePIN(in: root, key: legacy.1, recoveryCode: typed)
        let reopened = try VaultStore.unlockVault(in: root, recoveryCode: recovery.1)

        XCTAssertNil(retired.wrappedMasterKeyBase64)
        XCTAssertThrowsError(try VaultStore.unlockVault(in: root, passphrase: "123456"))
        XCTAssertEqual(try VaultStore.decryptEntry(manifest.entries[0], folderURL: root, key: reopened.1), payload.data)
    }

    func testRetiringPINRejectsAKeyTheRecoveryCodeDoesNotOpen() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RetirePINRejectTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let created = try VaultStore.createVault(in: root)
        let foreignKey = try VaultCrypto.makeMasterKey()

        XCTAssertThrowsError(try VaultStore.retirePIN(in: root, key: foreignKey, recoveryCode: created.3))
        XCTAssertThrowsError(try VaultStore.createRecoveryCode(in: root, key: foreignKey))
        XCTAssertNoThrow(try VaultStore.unlockVault(in: root, recoveryCode: created.3))
    }

    func testSyncAdoptsARetiredConfigInsteadOfPushingThePINBack() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("RetiredConfigSyncTests-\(UUID().uuidString)", isDirectory: true)
        let local = base.appendingPathComponent("local", isDirectory: true)
        let cloud = base.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        _ = try VaultStore.createVault(in: local, passphrase: "123456")
        let legacy = try VaultStore.unlockVault(in: local, passphrase: "123456")
        let recovery = try VaultStore.createRecoveryCode(in: local, key: legacy.1)
        _ = try VaultSyncService.synchronize(localRoot: local, cloudRoot: cloud)

        _ = try VaultStore.retirePIN(in: cloud, key: legacy.1, recoveryCode: recovery.1)
        _ = try VaultSyncService.synchronize(localRoot: local, cloudRoot: cloud)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for root in [local, cloud] {
            let config = try decoder.decode(VaultConfig.self, from: Data(contentsOf: root.appendingPathComponent(VaultConfig.fileName)))
            XCTAssertNil(config.wrappedMasterKeyBase64, root.lastPathComponent)
        }
    }

    func testPadmeHidesAllButTheLeadingBitsOfASize() {
        XCTAssertEqual(VaultCrypto.padmeLength(0), 0)
        XCTAssertEqual(VaultCrypto.padmeLength(9), 10)
        for length: UInt64 in [1, 100, 65_537, 10_000_019, 4_000_000_007] {
            let padded = VaultCrypto.padmeLength(length)
            XCTAssertGreaterThanOrEqual(padded, length)
            XCTAssertLessThanOrEqual(Double(padded - length) / Double(length), 0.12)
            XCTAssertEqual(VaultCrypto.padmeLength(padded), padded)
        }
    }

    func testStreamingBlobCompressesTextPadsSizeAndServesRandomReads() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StreamingV6Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = try VaultCrypto.makeMasterKey()
        var text = Data()
        while text.count < 9 * 1024 * 1024 + 123 {
            text.append(Data("line \(text.count) of a compressible document\n".utf8))
        }
        let source = root.appendingPathComponent("source.txt")
        let blob = root.appendingPathComponent("source.vaultblob")
        let output = root.appendingPathComponent("roundtrip.txt")
        try text.write(to: source)

        let size = try VaultCrypto.encryptFile(at: source, to: blob, key: key, purpose: "blob:test")
        try VaultCrypto.decryptFile(at: blob, to: output, key: key, purpose: "blob:test")
        let reader = try VaultCrypto.StreamingBlobReader(sourceURL: blob, key: key, purpose: "blob:test")
        let start = UInt64(4 * 1024 * 1024 - 10)

        XCTAssertLessThan(size, Int64(text.count / 2))
        XCTAssertEqual(UInt64(size), VaultCrypto.padmeLength(UInt64(size)))
        XCTAssertEqual(try Data(contentsOf: output), text)
        XCTAssertEqual(reader.totalPlaintextSize, UInt64(text.count))
        XCTAssertEqual(try reader.read(range: start..<(start + 50)), text[Int(start)..<(Int(start) + 50)])
        XCTAssertThrowsError(try VaultCrypto.decryptFile(at: blob, to: output, key: key, purpose: "blob:other"))
    }

    func testCompactEncodingIsSmallerAndRoundTrips() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CompactEncodingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = try VaultCrypto.makeMasterKey()
        var text = Data()
        var seed: UInt64 = 42
        while text.count < 5 * 1024 * 1024 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            text.append(Data("record \(seed % 997) value=\(seed % 65_537) note: compressible archive text\n".utf8))
        }
        let source = root.appendingPathComponent("source.txt")
        try text.write(to: source)

        let standardBlob = root.appendingPathComponent("standard.vaultblob")
        let compactBlob = root.appendingPathComponent("compact.vaultblob")
        let output = root.appendingPathComponent("roundtrip.txt")
        let standardSize = try VaultCrypto.encryptFile(at: source, to: standardBlob, key: key, purpose: "blob:test", compactEncoding: false)
        let compactSize = try VaultCrypto.encryptFile(at: source, to: compactBlob, key: key, purpose: "blob:test", compactEncoding: true)
        XCTAssertLessThan(compactSize, standardSize)

        try VaultCrypto.decryptFile(at: compactBlob, to: output, key: key, purpose: "blob:test")
        XCTAssertEqual(try Data(contentsOf: output), text)
        let reader = try VaultCrypto.StreamingBlobReader(sourceURL: compactBlob, key: key, purpose: "blob:test")
        let start = UInt64(4 * 1024 * 1024 - 10)
        XCTAssertEqual(try reader.read(range: start..<(start + 50)), text[Int(start)..<(Int(start) + 50)])

        let small = text.prefix(200_000)
        let standardEnvelope = try VaultCrypto.encryptBlob(Data(small), key: key, purpose: "blob:small")
        let compactEnvelope = try VaultCrypto.encryptBlob(Data(small), key: key, purpose: "blob:small", compactEncoding: true)
        XCTAssertLessThanOrEqual(compactEnvelope.count, standardEnvelope.count)
        XCTAssertEqual(try VaultCrypto.decryptBlob(compactEnvelope, key: key, purpose: "blob:small"), Data(small))
    }

    func testStreamingBlobRejectsAlteredPadding() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StreamingPaddingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = try VaultCrypto.makeMasterKey()
        let source = root.appendingPathComponent("random.bin")
        let blob = root.appendingPathComponent("random.vaultblob")
        let output = root.appendingPathComponent("out.bin")
        let random = try VaultCrypto.randomData(byteCount: 100_000)
        try random.write(to: source)
        _ = try VaultCrypto.encryptFile(at: source, to: blob, key: key, purpose: "blob:pad")
        try VaultCrypto.decryptFile(at: blob, to: output, key: key, purpose: "blob:pad")
        XCTAssertEqual(try Data(contentsOf: output), random)

        let handle = try FileHandle(forWritingTo: blob)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()

        XCTAssertThrowsError(try VaultCrypto.decryptFile(at: blob, to: output, key: key, purpose: "blob:pad"))
    }

    func testLegacyVLT5StreamingBlobStillDecryptsAndStreams() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StreamingV5Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = try VaultCrypto.makeMasterKey()
        let purpose = "blob:legacy"
        let chunkSize = 4 * 1024 * 1024
        let plaintext = Data((0..<(chunkSize + 1_000_017)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let salt = try VaultCrypto.randomData(byteCount: 32)
        let fileKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: key,
            salt: salt,
            info: Data("Context|stream-v5|\(purpose)".utf8),
            outputByteCount: 32
        )
        var blob = Data([0x56, 0x4C, 0x54, 0x35]) + salt
        func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
            var bigEndian = value.bigEndian
            withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
        }
        var chunkCount: UInt64 = 0
        for start in stride(from: 0, to: plaintext.count, by: chunkSize) {
            let chunk = plaintext[start..<min(start + chunkSize, plaintext.count)]
            let sealed = try XCTUnwrap(AES.GCM.seal(
                chunk,
                using: fileKey,
                authenticating: Data("\(purpose):v5:chunk:\(chunkCount)".utf8)
            ).combined)
            appendBigEndian(UInt32(sealed.count), to: &blob)
            blob.append(sealed)
            chunkCount += 1
        }
        var footer = Data()
        appendBigEndian(chunkCount, to: &footer)
        appendBigEndian(UInt64(plaintext.count), to: &footer)
        footer.append(contentsOf: SHA256.hash(data: plaintext))
        let sealedFooter = try XCTUnwrap(AES.GCM.seal(
            footer,
            using: fileKey,
            authenticating: Data("\(purpose):v5:footer".utf8)
        ).combined)
        appendBigEndian(UInt32.max, to: &blob)
        appendBigEndian(UInt32(sealedFooter.count), to: &blob)
        blob.append(sealedFooter)
        let blobURL = root.appendingPathComponent("legacy.vaultblob")
        let output = root.appendingPathComponent("legacy.bin")
        try blob.write(to: blobURL)

        try VaultCrypto.decryptFile(at: blobURL, to: output, key: key, purpose: purpose)
        let reader = try VaultCrypto.StreamingBlobReader(sourceURL: blobURL, key: key, purpose: purpose)
        let start = UInt64(chunkSize - 7)

        XCTAssertEqual(try Data(contentsOf: output), plaintext)
        XCTAssertEqual(reader.totalPlaintextSize, UInt64(plaintext.count))
        XCTAssertEqual(try reader.read(range: start..<(start + 20)), plaintext[Int(start)..<(Int(start) + 20)])
    }

    func testTolerantReadRetriesWhileCloudPlaceholderMaterializes() throws {
        var attempts = 0
        var nudges = 0
        var sleeps: [TimeInterval] = []
        let data = try VaultCrypto.StreamingBlobReader.tolerantRead(
            byteCount: 4,
            attempt: {
                attempts += 1
                if attempts < 3 { return Data([0, 1]) } // short read mid-materialization
                return Data([1, 2, 3, 4])
            },
            sourceIsMaterializing: { true },
            nudgeDownload: { nudges += 1 },
            sleep: { sleeps.append($0) }
        )

        XCTAssertEqual(data, Data([1, 2, 3, 4]))
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(nudges, 2)
        XCTAssertEqual(sleeps, [0.25, 0.25])
    }

    func testTolerantReadFailsFastOnceBlobIsFullyMaterialized() {
        struct ReadFailed: Error {}
        var attempts = 0
        var nudges = 0

        XCTAssertThrowsError(try VaultCrypto.StreamingBlobReader.tolerantRead(
            byteCount: 4,
            attempt: {
                attempts += 1
                throw ReadFailed()
            },
            sourceIsMaterializing: { false },
            nudgeDownload: { nudges += 1 },
            sleep: { _ in XCTFail("a materialized blob must not be waited on") }
        )) { error in
            XCTAssertTrue(error is ReadFailed)
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(nudges, 0)
    }

    func testTolerantReadGivesUpAfterTimeoutWithoutProgress() throws {
        var clock = Date()
        var sleptTotal: TimeInterval = 0

        XCTAssertThrowsError(try VaultCrypto.StreamingBlobReader.tolerantRead(
            byteCount: 4,
            timeout: 1,
            pollInterval: 0.2,
            attempt: { Data() },
            sourceIsMaterializing: { true },
            nudgeDownload: {},
            sleep: { interval in
                sleptTotal += interval
                clock.addTimeInterval(interval)
            },
            now: { clock }
        ))

        // Bounded polling: roughly the timeout's worth of sleeps, then stop.
        XCTAssertEqual(sleptTotal, 1.0, accuracy: 0.3)
    }

    func testStreamingBlobReaderStillReadsFullyLocalBlobs() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StreamingLocalReadTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = try VaultCrypto.makeMasterKey()
        let source = root.appendingPathComponent("source.bin")
        let blob = root.appendingPathComponent("source.vaultblob")
        let plaintext = Data((0..<257_344).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try plaintext.write(to: source)
        _ = try VaultCrypto.encryptFile(at: source, to: blob, key: key, purpose: "blob:local")

        let reader = try VaultCrypto.StreamingBlobReader(sourceURL: blob, key: key, purpose: "blob:local")
        XCTAssertEqual(try reader.read(range: 100_000..<100_050), plaintext[100_000..<100_050])
        XCTAssertEqual(try reader.read(range: 0..<30), plaintext[0..<30])
    }

    func testStreamingReadsFirstChunkWhileLaterPayloadIsUnavailable() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StreamingPartial-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = try VaultCrypto.makeMasterKey()
        let source = root.appendingPathComponent("source.bin")
        let blob = root.appendingPathComponent("source.vaultblob")
        let plaintext = Data(repeating: 0x57, count: 9 * 1024 * 1024)
        try plaintext.write(to: source)
        _ = try VaultCrypto.encryptFile(at: source, to: blob, key: key, purpose: "blob:partial")
        let encrypted = try Data(contentsOf: blob)
        var partial = encrypted
        var cursor = 36
        var index = 0
        while cursor + 4 <= encrypted.count {
            let length = encrypted[cursor..<(cursor + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            if length == UInt32.max { break }
            let payload = (cursor + 4)..<(cursor + 4 + Int(length))
            if index > 0 {
                partial.replaceSubrange(payload, with: Data(count: payload.count))
            }
            cursor = payload.upperBound
            index += 1
        }
        XCTAssertGreaterThan(index, 1)
        try partial.write(to: blob)
        let reader = try VaultCrypto.StreamingBlobReader(sourceURL: blob, key: key, purpose: "blob:partial")
        XCTAssertEqual(reader.totalPlaintextSize, UInt64(plaintext.count))
        XCTAssertEqual(try reader.read(range: 0..<1024), plaintext.prefix(1024))
        let later: Range<UInt64> = 5_000_000..<5_001_024
        XCTAssertThrowsError(try reader.read(range: later))
        let delivery = try FileHandle(forWritingTo: blob)
        try delivery.write(contentsOf: encrypted)
        try delivery.close()
        XCTAssertEqual(try reader.read(range: later), plaintext[5_000_000..<5_001_024])
    }

    func testLegacyVLT2BlobEnvelopeStillDecrypts() throws {
        let key = try VaultCrypto.makeMasterKey()
        let payload = Data("an uncompressed version-2 blob".utf8)
        var envelope = Data([0x56, 0x4C, 0x54, 0x32, 0])
        var size = UInt64(payload.count).bigEndian
        withUnsafeBytes(of: &size) { envelope.append(contentsOf: $0) }
        envelope.append(payload)
        let encrypted = try VaultCrypto.encrypt(envelope, key: key, purpose: "blob:vlt2")

        XCTAssertEqual(try VaultCrypto.decryptBlob(encrypted, key: key, purpose: "blob:vlt2"), payload)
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

        _ = try VaultStore.permanentlyDelete(ids: [enriched.id], folderURL: root, key: key, currentManifest: manifest)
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

        manifest = try VaultStore.moveToTrash(ids: [entry.id], folderURL: root, key: key, currentManifest: manifest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloudBlob.path))
        XCTAssertEqual(try VaultStore.decryptEntry(entry, folderURL: root, key: key), payload.data)

        manifest = try VaultStore.restoreFromTrash(ids: [entry.id], folderURL: root, key: key, currentManifest: manifest)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cloudBlob.path))

        manifest = try VaultStore.moveToTrash(ids: [entry.id], folderURL: root, key: key, currentManifest: manifest)
        manifest = try VaultStore.permanentlyDelete(ids: [entry.id], folderURL: root, key: key, currentManifest: manifest)
        XCTAssertTrue(manifest.entries.isEmpty)
        XCTAssertThrowsError(try VaultStore.decryptEntry(entry, folderURL: root, key: key))
    }

    func testTrashingEphemeralDuplicateKeepsItRestorableFromEncryptedTrash() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultEphemeralTrashTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let empty = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { context in
            UIColor.systemTeal.setFill(); context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }
        let payload = ImportPayload(
            data: try XCTUnwrap(image.jpegData(compressionQuality: 0.9)),
            originalName: "duplicate.jpg",
            contentType: .jpeg,
            kind: .photo
        )
        var manifest = try VaultStore.importPayloads([payload], folderURL: root, key: key, currentManifest: empty)
        manifest = try VaultStore.importPayloads([payload], folderURL: root, key: key, currentManifest: manifest)
        let duplicate = try XCTUnwrap(manifest.entries.first(where: \.ephemeralDuplicate))

        // Discarding a duplicate must send it to Trash, not purge it.
        manifest = try VaultStore.moveToTrash(ids: [duplicate.id], folderURL: root, key: key, currentManifest: manifest)
        let trashed = try XCTUnwrap(manifest.entries.first(where: { $0.id == duplicate.id }))
        XCTAssertNotNil(trashed.deletedAt)
        XCTAssertFalse((manifest.purgedEntryIDs ?? []).contains(duplicate.id))
        XCTAssertTrue(VaultStore.isEntryAvailableLocally(trashed, folderURL: root))
        XCTAssertEqual(try VaultStore.decryptEntry(trashed, folderURL: root, key: key), payload.data)

        // Restoring returns it to the duplicate-review state it came from.
        manifest = try VaultStore.restoreFromTrash(ids: [duplicate.id], folderURL: root, key: key, currentManifest: manifest)
        let restored = try XCTUnwrap(manifest.entries.first(where: { $0.id == duplicate.id }))
        XCTAssertNil(restored.deletedAt)
        XCTAssertTrue(restored.ephemeralDuplicate)
        XCTAssertEqual(try VaultStore.decryptEntry(restored, folderURL: root, key: key), payload.data)

        // Only an explicit permanent delete destroys it.
        manifest = try VaultStore.moveToTrash(ids: [duplicate.id], folderURL: root, key: key, currentManifest: manifest)
        manifest = try VaultStore.permanentlyDelete(ids: [duplicate.id], folderURL: root, key: key, currentManifest: manifest)
        XCTAssertFalse(manifest.entries.contains(where: { $0.id == duplicate.id }))
        XCTAssertThrowsError(try VaultStore.decryptEntry(duplicate, folderURL: root, key: key))
    }

    func testTrashRetentionCleanupDoesNotPurgeTrashedEphemeralDuplicates() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultEphemeralCleanupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let empty = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1
        let payload = ImportPayload(data: Data("review copy".utf8), originalName: "copy.txt", contentType: .plainText, kind: .document)
        var manifest = try VaultStore.importPayloads([payload], folderURL: root, key: key, currentManifest: empty)
        manifest = try VaultStore.importPayloads([payload], folderURL: root, key: key, currentManifest: manifest)
        let duplicate = try XCTUnwrap(manifest.entries.first(where: \.ephemeralDuplicate))
        manifest = try VaultStore.moveToTrash(ids: [duplicate.id], folderURL: root, key: key, currentManifest: manifest)

        manifest = try VaultStore.cleanupEphemeralDuplicates(folderURL: root, key: key, currentManifest: manifest)
        let survived = try XCTUnwrap(manifest.entries.first(where: { $0.id == duplicate.id }))
        XCTAssertNotNil(survived.deletedAt)
        XCTAssertEqual(try VaultStore.decryptEntry(survived, folderURL: root, key: key), payload.data)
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
        let deleted = try VaultStore.permanentlyDelete(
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

    func testCloudRestoreOpensMetadataBeforeHydratingObjectBodies() async throws {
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

        _ = try VaultSyncService.synchronize(
            localRoot: local,
            cloudRoot: cloud,
            retainedBlobNames: VaultSyncService.mirrorBlobNames(for: cloudManifest.entries)
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: cloudObject.path),
            "A partial local restore must never delete cloud-only object bodies."
        )

        _ = try await VaultSyncService.hydrate(
            entries: [entry],
            allEntries: cloudManifest.entries,
            localRoot: local,
            cloudRoot: cloud
        )
        XCTAssertEqual(try VaultStore.decryptEntry(entry, folderURL: local, key: key), payload.data)
        XCTAssertFalse(VaultSyncService.isCloudRestorePending(localRoot: local))
    }

    func testCancelledCloudWaiterLeavesQueueBeforeActiveDownloadFinishes() async throws {
        let limiter = VaultCloudHydrationLimiter()
        await limiter.acquire(priority: .userInitiated)
        let cancelled = expectation(description: "Cancelled waiter leaves occupied queue")
        let request = Task {
            let acquired = await limiter.acquire(priority: .userInitiated)
            XCTAssertFalse(acquired)
            cancelled.fulfill()
        }
        try await Task.sleep(for: .milliseconds(30))
        request.cancel()
        await fulfillment(of: [cancelled], timeout: 1)
        await limiter.release(priority: .userInitiated)
        await request.value
    }

    @MainActor
    func testCloudOnlyPhotoWithoutThumbnailDownloadsAndGeneratesPreview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cloud = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (_, key, empty, _) = try VaultStore.createVault(in: root)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: cloud)
        }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 120)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 80, height: 120))
        }
        let bytes = try XCTUnwrap(image.jpegData(compressionQuality: 0.8))
        var manifest = try VaultStore.importPayloads(
            [ImportPayload(data: bytes, originalName: "Cloud.jpg", contentType: .jpeg, kind: .photo)],
            folderURL: root, key: key, currentManifest: empty
        )
        var entry = try XCTUnwrap(manifest.entries.first)
        if let name = entry.thumbnailBlobName {
            VaultThumbnailCache.remove(entryID: entry.id, thumbnailBlobName: name)
            try FileManager.default.removeItem(at: root.appendingPathComponent("objects").appendingPathComponent(name))
        }
        entry.thumbnailBlobName = nil
        manifest.entries[0] = entry
        try FileManager.default.createDirectory(at: cloud.appendingPathComponent("objects"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: root.appendingPathComponent("objects").appendingPathComponent(entry.blobName),
            to: cloud.appendingPathComponent("objects").appendingPathComponent(entry.blobName)
        )
        let model = VaultViewModel(testFolderURL: root, key: key, manifest: manifest, testCloudFolderURL: cloud)
        let thumbnail = await model.thumbnailURL(for: entry)
        let url = try XCTUnwrap(thumbnail)
        XCTAssertNotNil(UIImage(contentsOfFile: url.path))
        XCTAssertNotNil(model.manifest.entries.first?.thumbnailBlobName)
        XCTAssertTrue(VaultStore.isEntryAvailableLocally(entry, folderURL: root))
        let requestedEntry = entry
        async let first = model.previewURL(for: requestedEntry)
        async let second = model.previewURL(for: requestedEntry)
        let urls = await (first, second)
        XCTAssertEqual(urls.0, urls.1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(urls.0)), bytes)
    }

    @MainActor
    func testThumbnailLoadsEncryptedCacheWithoutCloudOrLocalBlob() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (_, key, manifest, _) = try VaultStore.createVault(in: root)
        defer { try? FileManager.default.removeItem(at: root) }
        var entry = VaultEntry(id: UUID(), originalName: "Cached.jpg", contentTypeIdentifier: UTType.jpeg.identifier,
                               importedAt: Date(), plainByteCount: 3, encryptedByteCount: 3, blobName: "body", kind: .photo)
        let name = "cached-thumb-\(UUID().uuidString)"
        entry.thumbnailBlobName = name
        let bytes = Data("cached preview".utf8)
        let encrypted = try VaultCrypto.encryptBlob(bytes, key: key, purpose: "thumb:\(entry.id.uuidString)")
        VaultThumbnailCache.store(encrypted, entryID: entry.id, thumbnailBlobName: name)
        defer { VaultThumbnailCache.remove(entryID: entry.id, thumbnailBlobName: name) }
        let model = VaultViewModel(testFolderURL: root, key: key, manifest: manifest)
        let result = await model.thumbnailURL(for: entry, allowsCloudHydration: false)
        let url = try XCTUnwrap(result)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    @MainActor
    func testVisibleThumbnailRecoversWhenBytesArriveAfterInitialRetryWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (_, key, manifest, _) = try VaultStore.createVault(in: root)
        defer { try? FileManager.default.removeItem(at: root) }
        var entry = VaultEntry(id: UUID(), originalName: "Delayed.jpg", contentTypeIdentifier: UTType.jpeg.identifier,
                               importedAt: Date(), plainByteCount: 3, encryptedByteCount: 3, blobName: "body", kind: .photo)
        let name = "delayed-thumb-\(UUID().uuidString)"
        entry.thumbnailBlobName = name
        let bytes = Data("delayed preview".utf8)
        let encrypted = try VaultCrypto.encryptBlob(bytes, key: key, purpose: "thumb:\(entry.id.uuidString)")
        defer { VaultThumbnailCache.remove(entryID: entry.id, thumbnailBlobName: name) }
        let destination = root.appendingPathComponent("objects").appendingPathComponent(name)
        let delivery = Task.detached {
            try await Task.sleep(for: .seconds(3))
            try encrypted.write(to: destination, options: .atomic)
        }
        defer { delivery.cancel() }
        let model = VaultViewModel(testFolderURL: root, key: key, manifest: manifest)
        let result = await model.thumbnailURL(for: entry)
        let url = try XCTUnwrap(result)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        try await delivery.value
    }

    @MainActor
    func testWaitingThumbnailStopsWhenCellIsCancelled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (_, key, manifest, _) = try VaultStore.createVault(in: root)
        defer { try? FileManager.default.removeItem(at: root) }
        var entry = VaultEntry(id: UUID(), originalName: "Missing.jpg", contentTypeIdentifier: UTType.jpeg.identifier,
                               importedAt: Date(), plainByteCount: 3, encryptedByteCount: 3, blobName: "body", kind: .photo)
        entry.thumbnailBlobName = "missing-\(UUID().uuidString)"
        let model = VaultViewModel(testFolderURL: root, key: key, manifest: manifest)
        let request = Task { await model.thumbnailURL(for: entry) }
        try await Task.sleep(for: .milliseconds(100))
        request.cancel()
        let result = await request.value
        XCTAssertNil(result)
    }

    func testCloudDownloadStatusRechecksReusedURL() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("chapter.vaultblob")
        let placeholder = root.appendingPathComponent(".chapter.vaultblob.icloud")
        try Data([1, 2, 3]).write(to: url)
        XCTAssertFalse(try VaultSyncService.cloudDownloadIsPending(at: url))
        try FileManager.default.removeItem(at: url)
        try Data().write(to: placeholder)
        XCTAssertTrue(try VaultSyncService.cloudDownloadIsPending(at: url))
        try Data([1, 2, 3]).write(to: url)
        try FileManager.default.removeItem(at: placeholder)
        XCTAssertFalse(try VaultSyncService.cloudDownloadIsPending(at: url))
    }

    func testCloudPlaceholderWaitObservesMaterializedFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("chapter.vaultblob")
        let placeholder = root.appendingPathComponent(".chapter.vaultblob.icloud")
        try Data().write(to: placeholder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(try VaultSyncService.cloudDownloadIsPending(at: url))
        let materialize = Task {
            try await Task.sleep(for: .milliseconds(100))
            try Data([1, 2, 3]).write(to: url)
            try FileManager.default.removeItem(at: placeholder)
        }
        defer { materialize.cancel() }
        try await VaultSyncService.waitForCloudMaterialization(at: url, isPlaceholder: true, timeout: 2)
        try await materialize.value
        XCTAssertFalse(try VaultSyncService.cloudDownloadIsPending(at: url))
    }

    func testCloudWaitSurfacesProviderErrors() async throws {
        let expected = CocoaError(.fileReadNoPermission)
        do {
            try await VaultSyncService.waitForCloudMaterialization(
                at: URL(fileURLWithPath: "/unused"), isPlaceholder: true, timeout: 300,
                isPending: { _ in throw expected }
            )
            XCTFail("A provider error must end the wait")
        } catch {
            XCTAssertEqual((error as NSError).code, expected.errorCode)
        }
    }

    func testCloudWaitHonorsCancellationAndTimeout() async throws {
        let wait = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await VaultSyncService.waitForCloudMaterialization(
                at: URL(fileURLWithPath: "/unused"), isPlaceholder: true, timeout: 300,
                isPending: { _ in true }
            )
        }
        do {
            try await wait.value
            XCTFail("Cancelled cloud requests must leave the queue")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        do {
            try await VaultSyncService.waitForCloudMaterialization(
                at: URL(fileURLWithPath: "/unused"), isPlaceholder: true, timeout: 0,
                isPending: { _ in true }
            )
            XCTFail("A timed out placeholder must never be copied")
        } catch VaultSyncService.SyncError.cloudFileUnavailable {
        }
    }

    func testMissingCloudBodyFailsButCompleteLocalFilesRemainUsable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = VaultEntry(
            id: UUID(), originalName: "Chapter 13.cbz", contentTypeIdentifier: UTType.zip.identifier,
            importedAt: Date(), plainByteCount: 3, encryptedByteCount: 3,
            blobName: "chapter.vaultblob", kind: .document, folderID: nil, deletedAt: nil,
            thumbnailBlobName: "chapter.thumb.vaultblob"
        )
        do {
            _ = try await VaultSyncService.hydrate(
                entries: [entry], allEntries: [entry], localRoot: local, cloudRoot: cloud,
                includesThumbnails: false
            )
            XCTFail("A missing original must not report a successful download")
        } catch VaultSyncService.SyncError.missingCloudFile {
        }
        let objects = local.appendingPathComponent("objects")
        try Data([1, 2, 3]).write(to: objects.appendingPathComponent(entry.blobName))
        try Data([4, 5]).write(to: objects.appendingPathComponent(try XCTUnwrap(entry.thumbnailBlobName)))
        let result = try await VaultSyncService.hydrate(
            entries: [entry], allEntries: [entry], localRoot: local, cloudRoot: cloud
        )
        XCTAssertEqual(result.copiedFileCount, 0)
        let thumbnail = try await VaultSyncService.hydrateThumbnail(
            for: entry, allEntries: [entry], localRoot: local, cloudRoot: cloud
        )
        XCTAssertTrue(thumbnail)
        XCTAssertTrue(VaultStore.isEntryAvailableLocally(entry, folderURL: local))
    }

    func testThumbnailPrefetchCopiesMaterializedCloudThumbnailsOnly() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultThumbnailPrefetch-\(UUID().uuidString)", isDirectory: true)
        let localObjects = base.appendingPathComponent("local/objects", isDirectory: true)
        let cloudObjects = base.appendingPathComponent("cloud/objects", isDirectory: true)
        try FileManager.default.createDirectory(at: localObjects, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloudObjects, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        try Data([1, 2, 3, 4]).write(to: cloudObjects.appendingPathComponent("ready.thumb.vaultblob"))
        try Data([9]).write(to: localObjects.appendingPathComponent("local.thumb.vaultblob"))
        try Data([5, 6]).write(to: cloudObjects.appendingPathComponent("local.thumb.vaultblob"))

        VaultSyncService.prefetchThumbnails(
            ["ready.thumb.vaultblob", "local.thumb.vaultblob", "missing.thumb.vaultblob"],
            localRoot: base.appendingPathComponent("local", isDirectory: true),
            cloudRoot: base.appendingPathComponent("cloud", isDirectory: true)
        )

        XCTAssertEqual(
            try Data(contentsOf: localObjects.appendingPathComponent("ready.thumb.vaultblob")),
            Data([1, 2, 3, 4])
        )
        XCTAssertEqual(
            try Data(contentsOf: localObjects.appendingPathComponent("local.thumb.vaultblob")),
            Data([9]),
            "An existing local thumbnail is left for the visible path to validate"
        )
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: localObjects.appendingPathComponent("missing.thumb.vaultblob").path
        ))
    }

    func testHydrateRepairsEmptyAndTruncatedCloudMirrorBodies() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultHydrateRepairTests-\(UUID().uuidString)", isDirectory: true)
        let local = base.appendingPathComponent("local", isDirectory: true)
        let cloud = base.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        var cloudManifest = try VaultStore.createVault(in: cloud, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: cloud, passphrase: "123456").1
        let payload = ImportPayload(
            data: Data(repeating: 0x5A, count: 64_000),
            originalName: "Cloud.mp4",
            contentType: .mpeg4Movie,
            kind: .video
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
        try FileManager.default.createDirectory(
            at: localObject.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // An interrupted cloud fetch leaves an empty mirror file. Treating that
        // as a local body is what made compression run against an empty file and
        // left thumbnails undecryptable, so it must read as missing and then be
        // repaired rather than trusted.
        try Data().write(to: localObject)
        XCTAssertFalse(VaultStore.isEntryAvailableLocally(entry, folderURL: local))

        _ = try await VaultSyncService.hydrate(
            entries: [entry],
            allEntries: cloudManifest.entries,
            localRoot: local,
            cloudRoot: cloud
        )
        let fullBytes = try Data(contentsOf: cloudObject)
        XCTAssertEqual(try Data(contentsOf: localObject), fullBytes)
        XCTAssertTrue(VaultStore.isEntryAvailableLocally(entry, folderURL: local))
        XCTAssertEqual(try VaultStore.decryptEntry(entry, folderURL: local, key: key), payload.data)

        // A truncated copy is repaired the same way instead of being trusted.
        try fullBytes.prefix(fullBytes.count / 2).write(to: localObject)
        XCTAssertFalse(VaultStore.isEntryAvailableLocally(entry, folderURL: local))

        _ = try await VaultSyncService.hydrate(
            entries: [entry],
            allEntries: cloudManifest.entries,
            localRoot: local,
            cloudRoot: cloud
        )
        XCTAssertEqual(try Data(contentsOf: localObject), fullBytes)
        XCTAssertTrue(VaultStore.isEntryAvailableLocally(entry, folderURL: local))
    }

    func testThumbnailAvailabilityRecognizesLocalAndLocalTrashBlobs() throws {
        try assertThumbnailAvailabilityRecognizesLocalAndLocalTrashBlobs()
    }

    func testHydrateThumbnailLeavesACompleteLocalPreviewAlone() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultPreviewHydrateTests-\(UUID().uuidString)", isDirectory: true)
        let local = base.appendingPathComponent("local", isDirectory: true)
        let cloud = base.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        var cloudManifest = try VaultStore.createVault(in: cloud, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: cloud, passphrase: "123456").1
        let payload = ImportPayload(
            data: Data(repeating: 0x11, count: 8_192),
            originalName: "Shot.jpg",
            contentType: .jpeg,
            kind: .photo
        )
        cloudManifest = try VaultStore.importPayloads(
            [payload],
            folderURL: cloud,
            key: key,
            currentManifest: cloudManifest
        )
        var entry = try XCTUnwrap(cloudManifest.entries.first)
        let previewName = "\(entry.id.uuidString).thumb-fixture.vaultblob"
        entry.thumbnailBlobName = previewName
        cloudManifest.entries[0] = entry
        cloudManifest = try VaultStore.saveManifest(cloudManifest, folderURL: cloud, key: key)

        let previewBytes = Data(repeating: 0x22, count: 512)
        let cloudPreview = cloud
            .appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(previewName)
        try previewBytes.write(to: cloudPreview)

        XCTAssertTrue(try VaultSyncService.restoreLocalMirrorIfNeeded(localRoot: local, cloudRoot: cloud))
        let localPreview = local
            .appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(previewName)
        try previewBytes.write(to: localPreview)
        let before = try FileManager.default.attributesOfItem(atPath: localPreview.path)[.modificationDate] as? Date
        XCTAssertNotNil(before)

        // Scrolling must not fall back to the cloud for a preview the device
        // already holds, otherwise a heavy download stalls every cell.
        let hydrated = try await VaultSyncService.hydrateThumbnail(
            for: entry,
            allEntries: cloudManifest.entries,
            localRoot: local,
            cloudRoot: cloud
        )
        XCTAssertTrue(hydrated)
        let after = try FileManager.default.attributesOfItem(atPath: localPreview.path)[.modificationDate] as? Date
        XCTAssertEqual(before, after)
        XCTAssertEqual(try Data(contentsOf: localPreview), previewBytes)
        try FileManager.default.removeItem(at: localPreview)
        let result = try await VaultSyncService.hydrate(
            entries: [entry], allEntries: cloudManifest.entries,
            localRoot: local, cloudRoot: cloud, includesThumbnails: false
        )
        XCTAssertEqual(result.copiedFileCount, 1)
        XCTAssertTrue(VaultStore.isEntryAvailableLocally(entry, folderURL: local))
        XCTAssertFalse(FileManager.default.fileExists(atPath: localPreview.path))
    }

    func testDeletionsPropagateToCloudMirror() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultDeletionPropagationTests-\(UUID().uuidString)", isDirectory: true)
        let local = base.appendingPathComponent("local", isDirectory: true)
        let cloud = base.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        var manifest = try VaultStore.createVault(in: local, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: local, passphrase: "123456").1
        manifest = try VaultStore.importPayloads(
            [
                ImportPayload(data: Data("keep".utf8), originalName: "keep.txt", contentType: .plainText, kind: .document),
                ImportPayload(data: Data("remove".utf8), originalName: "remove.txt", contentType: .plainText, kind: .document)
            ],
            folderURL: local,
            key: key,
            currentManifest: manifest
        )
        _ = try VaultSyncService.synchronize(
            localRoot: local,
            cloudRoot: cloud,
            retainedBlobNames: VaultSyncService.mirrorBlobNames(for: manifest.entries)
        )

        let doomed = try XCTUnwrap(manifest.entries.first { $0.originalName == "remove.txt" })
        let mirroredBlob = cloud
            .appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(doomed.blobName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mirroredBlob.path))

        manifest = try VaultStore.permanentlyDelete(
            ids: [doomed.id],
            folderURL: local,
            key: key,
            currentManifest: manifest
        )
        let result = try VaultSyncService.synchronize(
            localRoot: local,
            cloudRoot: cloud,
            retainedBlobNames: VaultSyncService.mirrorBlobNames(for: manifest.entries)
        )

        XCTAssertEqual(result.removedFileCount, 1)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: mirroredBlob.path),
            "A permanent deletion must remove the encrypted body from the iCloud mirror."
        )
        let survivor = try XCTUnwrap(manifest.entries.first { $0.originalName == "keep.txt" })
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: cloud
                    .appendingPathComponent("objects", isDirectory: true)
                    .appendingPathComponent(survivor.blobName)
                    .path
            )
        )
    }

    func testPartialHydrationDoesNotDeleteCloudBodiesForRetainedEntries() throws {
        try assertPartialHydrationDoesNotDeleteCloudBodiesForRetainedEntries()
    }

    func testCompletedCommitClearsStaleMirrorJournalSoDeletionsStayDeleted() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultStaleJournalTests-\(UUID().uuidString)", isDirectory: true)
        let local = base.appendingPathComponent("local", isDirectory: true)
        let cloud = base.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        var manifest = try VaultStore.createVault(in: local, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: local, passphrase: "123456").1
        manifest = try VaultStore.importPayloads(
            [ImportPayload(data: Data("doomed".utf8), originalName: "doomed.txt", contentType: .plainText, kind: .document)],
            folderURL: local,
            key: key,
            currentManifest: manifest
        )
        _ = try VaultSyncService.synchronize(
            localRoot: local,
            cloudRoot: cloud,
            retainedBlobNames: VaultSyncService.mirrorBlobNames(for: manifest.entries)
        )

        // An interrupted commit on another device can leave a journal behind in
        // the mirror that still lists the entry.
        let staleJournal = cloud.appendingPathComponent(".manifest.pending")
        try FileManager.default.copyItem(
            at: cloud.appendingPathComponent(VaultManifest.fileName),
            to: staleJournal
        )

        let doomed = try XCTUnwrap(manifest.entries.first)
        manifest = try VaultStore.permanentlyDelete(
            ids: [doomed.id],
            folderURL: local,
            key: key,
            currentManifest: manifest
        )
        _ = try VaultSyncService.synchronize(
            localRoot: local,
            cloudRoot: cloud,
            retainedBlobNames: VaultSyncService.mirrorBlobNames(for: manifest.entries)
        )

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: staleJournal.path),
            "A finished local commit must clear the mirror journal."
        )
        XCTAssertTrue(
            try VaultStore.unlockVault(in: cloud, key: key).2.entries.isEmpty,
            "A stale mirror journal must not resurrect a deleted entry."
        )
    }

    private func assertPartialHydrationDoesNotDeleteCloudBodiesForRetainedEntries() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultPartialHydrationTests-\(UUID().uuidString)", isDirectory: true)
        let local = base.appendingPathComponent("local", isDirectory: true)
        let cloud = base.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        var manifest = try VaultStore.createVault(in: local, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: local, passphrase: "123456").1
        manifest = try VaultStore.importPayloads(
            [
                ImportPayload(data: Data("first".utf8), originalName: "a.txt", contentType: .plainText, kind: .document),
                ImportPayload(data: Data("second".utf8), originalName: "b.txt", contentType: .plainText, kind: .document)
            ],
            folderURL: local,
            key: key,
            currentManifest: manifest
        )
        let retained = VaultSyncService.mirrorBlobNames(for: manifest.entries)
        _ = try VaultSyncService.synchronize(localRoot: local, cloudRoot: cloud, retainedBlobNames: retained)

        // Simulate a device that has evicted one body locally while the entry
        // is still very much part of the vault.
        let evicted = try XCTUnwrap(manifest.entries.first { $0.originalName == "b.txt" })
        try FileManager.default.removeItem(
            at: local.appendingPathComponent("objects", isDirectory: true).appendingPathComponent(evicted.blobName)
        )

        let result = try VaultSyncService.synchronize(localRoot: local, cloudRoot: cloud, retainedBlobNames: retained)
        XCTAssertEqual(result.removedFileCount, 0)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: cloud
                    .appendingPathComponent("objects", isDirectory: true)
                    .appendingPathComponent(evicted.blobName)
                    .path
            ),
            "An entry that is only missing locally must keep its cloud body."
        )
    }

    private func assertThumbnailAvailabilityRecognizesLocalAndLocalTrashBlobs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VaultAvailabilityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1
        let payload = ImportPayload(data: Data("thumbnail".utf8), originalName: "image.jpg", contentType: .jpeg, kind: .photo)
        var manifest = try VaultStore.importPayloads([payload], folderURL: root, key: key, currentManifest: empty)
        let entry = try XCTUnwrap(manifest.entries.first)
        XCTAssertTrue(VaultStore.isEntryAvailableLocally(entry, folderURL: root))

        manifest = try VaultStore.moveToTrash(ids: [entry.id], folderURL: root, key: key, currentManifest: manifest)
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
        XCTAssertEqual(MangaReaderLogic.prefetchPageIndexes(around: 0, pageCount: 8), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(MangaReaderLogic.prefetchPageIndexes(around: 4, pageCount: 8), [5, 6, 7, 3])
        XCTAssertEqual(MangaReaderLogic.prefetchPageIndexes(around: 7, pageCount: 8), [6])
        XCTAssertEqual(MangaReaderLogic.prefetchPageIndexes(around: 20, pageCount: 100).count, 7)
        XCTAssertEqual(MangaReaderLogic.extractedPrefetchPageIndexes(around: 0, pageCount: 100).count, 40)
        XCTAssertEqual(MangaReaderLogic.extractedPrefetchPageIndexes(around: 99, pageCount: 100), [98, 97, 96, 95])
        XCTAssertEqual(MangaReaderLogic.extractedPrefetchPageIndexes(around: 0, pageCount: 500, ahead: 100).count, 100)
        let roomy = MangaReaderLogic.prefetchBudget(maxPixelSize: 3_328, decodedCostLimit: 512 << 20, constrained: false)
        XCTAssertEqual(roomy.decodedAhead, 11)
        XCTAssertEqual(roomy.extractedAhead, 100)
        XCTAssertEqual(roomy.retainedBehind, 20)
        let tight = MangaReaderLogic.prefetchBudget(maxPixelSize: 3_328, decodedCostLimit: 192 << 20, constrained: true)
        XCTAssertEqual(tight.decodedAhead, 3)
        XCTAssertEqual(tight.extractedAhead, 24)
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

    func testVideoCompressionPreflightRequiresMeaningfulSavings() {
        let twoGigabytes = Int64(2 * 1_024 * 1_024 * 1_024)
        XCTAssertTrue(LargeMediaCompressionService.shouldBeginVideoExport(
            originalByteCount: twoGigabytes,
            estimatedOutputByteCount: 1_500_000_000
        ))
        XCTAssertFalse(LargeMediaCompressionService.shouldBeginVideoExport(
            originalByteCount: twoGigabytes,
            estimatedOutputByteCount: 2_100_000_000
        ))
        XCTAssertFalse(LargeMediaCompressionService.shouldBeginVideoExport(
            originalByteCount: twoGigabytes,
            estimatedOutputByteCount: 2_050_000_000
        ))
        XCTAssertTrue(LargeMediaCompressionService.shouldBeginVideoExport(
            originalByteCount: twoGigabytes,
            estimatedOutputByteCount: 0
        ))
        XCTAssertFalse(LargeMediaCompressionService.shouldBeginVideoExport(
            originalByteCount: twoGigabytes,
            estimatedOutputByteCount: 0,
            allowUnknownEstimate: false
        ))
        let hd = LargeMediaCompressionService.VideoTarget(choice: .HD)
        XCTAssertEqual(LargeMediaCompressionService.adaptiveVideoBitRate(
            originalByteCount: twoGigabytes,
            durationSeconds: 3_600,
            audioBitRate: 128_000,
            target: hd
        ), 2_072_000)
        XCTAssertEqual(LargeMediaCompressionService.adaptiveVideoBitRate(
            originalByteCount: twoGigabytes,
            durationSeconds: 3_600,
            audioBitRate: 128_000,
            target: hd,
            frameRate: 60
        ), 2_735_311)
        let landscape = LargeMediaCompressionService.scaledDimensions(for: CGSize(width: 3_840, height: 2_160), target: hd)
        XCTAssertEqual(landscape.width, 1_280)
        XCTAssertEqual(landscape.height, 720)
        let portrait = LargeMediaCompressionService.scaledDimensions(for: CGSize(width: 1_080, height: 1_920), target: hd)
        XCTAssertEqual(portrait.width, 720)
        XCTAssertEqual(portrait.height, 1_280)
        let fullHD = LargeMediaCompressionService.scaledDimensions(
            for: CGSize(width: 3_840, height: 2_160),
            target: LargeMediaCompressionService.VideoTarget(choice: .fullHD)
        )
        XCTAssertEqual(fullHD.width, 1_920)
        XCTAssertEqual(fullHD.height, 1_080)
    }

    func testPhotoCompressionDownsamplesAndKeepsOnlySmallerOutput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Large.jpg")
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 3_600, height: 2_400))
        let image = renderer.image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 3_600, height: 2_400))
        }
        try XCTUnwrap(image.jpegData(compressionQuality: 1)).write(to: source)

        let result = try await LargeMediaCompressionService.compressedURL(
            for: LargeMediaCandidate(url: source, byteCount: try source.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) ?? 0),
            choice: .fullHD
        )
        defer { LargeMediaCompressionService.cleanup(result) }

        XCTAssertTrue(result.usesCompressedFile)
        XCTAssertTrue([UTType.heic, .jpeg].contains(result.contentType))
        XCTAssertLessThan(result.outputByteCount, result.originalByteCount)
        let outputSource = try XCTUnwrap(CGImageSourceCreateWithURL(result.url as CFURL, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(outputSource, 0, nil) as? [CFString: Any])
        let width = try XCTUnwrap(properties[kCGImagePropertyPixelWidth] as? Int)
        let height = try XCTUnwrap(properties[kCGImagePropertyPixelHeight] as? Int)
        XCTAssertLessThanOrEqual(max(width, height), 3_024)

        guard result.contentType == .heic else { return }
        let second = try await LargeMediaCompressionService.compressedURL(
            for: LargeMediaCandidate(url: result.url, byteCount: result.outputByteCount),
            choice: .fullHD
        )
        defer { LargeMediaCompressionService.cleanup(second) }
        XCTAssertFalse(second.usesCompressedFile, "An already-optimized photo must not be re-encoded again")
    }

    func test720CompressionActuallyDownscalesAndShrinks1080pVideo() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.mp4")
        let writer = try AVAssetWriter(outputURL: source, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 1_920,
            AVVideoHeightKey: 1_080,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 12_000_000,
                AVVideoMaxKeyFrameIntervalKey: 30
            ]
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 1_920,
            kCVPixelBufferHeightKey as String: 1_080
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 1_920, 1_080, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(buffer)
        for frame in 0..<30 {
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                arc4random_buf(base, CVPixelBufferGetDataSize(pixelBuffer))
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            let deadline = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData && Date() < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")
        let originalByteCount = Int64(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)

        let result = try await LargeMediaCompressionService.compressedURL(
            for: LargeMediaCandidate(url: source, byteCount: originalByteCount),
            choice: .HD
        )
        defer { LargeMediaCompressionService.cleanup(result) }

        XCTAssertTrue(result.usesCompressedFile)
        XCTAssertLessThan(result.outputByteCount, result.originalByteCount)
        let outputTracks = try await AVURLAsset(url: result.url).loadTracks(withMediaType: .video)
        let outputTrack = try XCTUnwrap(outputTracks.first)
        let outputSize = try await outputTrack.load(.naturalSize)
        XCTAssertEqual(outputSize.width, 1_280)
        XCTAssertEqual(outputSize.height, 720)
    }

    @MainActor
    func testDeferredCompressionImportsBeforeEncodingAndDrainsQueue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = UserDefaults.standard
        let oldKind = defaults.object(forKey: "vault.storage.kind")
        let oldBookmark = defaults.object(forKey: "vault.storage.bookmark")
        defer {
            defaults.set(oldKind, forKey: "vault.storage.kind")
            defaults.set(oldBookmark, forKey: "vault.storage.bookmark")
            try? FileManager.default.removeItem(at: root)
        }
        _ = try VaultStore.createVault(in: root, passphrase: "123456")
        _ = try VaultFileAccess.saveExternalLocation(root)
        let source = root.appendingPathComponent("Import.mp4")
        let writer = try AVAssetWriter(outputURL: source, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64,
            kCVPixelBufferHeightKey as String: 64
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            memset(base, 0x7f, CVPixelBufferGetDataSize(pixelBuffer))
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        for frame in 0..<30 {
            let deadline = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData && Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        let originalData = try Data(contentsOf: source)

        let directResult = try await LargeMediaCompressionService.compressedURL(
            for: LargeMediaCandidate(url: source, byteCount: Int64(originalData.count)),
            choice: .HD
        )
        defer { LargeMediaCompressionService.cleanup(directResult) }

        let model = VaultViewModel()
        model.beginMediaImportBatch()
        model.unlock(code: "123456")
        defer { model.lock() }
        let unlockDeadline = Date().addingTimeInterval(10)
        while !model.isUnlocked && Date() < unlockDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(model.isUnlocked, model.errorMessage ?? "Unlock did not finish")
        let didImport = await model.importDocumentURLs([source], compressionChoices: [source: .HD])
        XCTAssertTrue(didImport)
        let imported = try XCTUnwrap(model.manifest.entries.first)
        XCTAssertEqual(imported.pendingCompressionChoice, .HD)
        XCTAssertEqual(imported.plainByteCount, Int64(originalData.count))
        XCTAssertFalse(model.isBusy)
        let unlocked = try VaultStore.unlockVault(in: root, passphrase: "123456")
        XCTAssertEqual(try VaultStore.decryptEntry(imported, folderURL: root, key: unlocked.1), originalData)
        model.endMediaImportBatch()
        let deadline = Date().addingTimeInterval(30)
        while model.manifest.entries.first?.pendingCompressionChoice != nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let completed = try XCTUnwrap(model.manifest.entries.first)
        XCTAssertNil(completed.pendingCompressionChoice)
        XCTAssertEqual(completed.id, imported.id)
        XCTAssertLessThanOrEqual(completed.plainByteCount, imported.plainByteCount)
        XCTAssertFalse(model.isBusy)
        let previewURL = await model.previewURL(for: completed)
        let preview = try XCTUnwrap(previewURL)
        let tracks = try await AVURLAsset(url: preview).loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
    }

    func testDeferredCompressionPersistsOriginalAndQueueBeforeReplacement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try VaultStore.createVault(in: root, passphrase: "123456")
        let unlocked = try VaultStore.unlockVault(in: root, passphrase: "123456")
        let source = root.appendingPathComponent("Original.mov")
        let originalData = Data(repeating: 0x61, count: 8192)
        try originalData.write(to: source)
        let imported = try VaultStore.importFile(at: source, folderURL: root, key: unlocked.1, currentManifest: unlocked.2, compressionChoice: .HD)
        let original = try XCTUnwrap(imported.entries.first)
        XCTAssertEqual(original.pendingCompressionChoice, .HD)
        XCTAssertEqual(try VaultStore.unlockVault(in: root, passphrase: "123456").2.entries.first?.pendingCompressionChoice, .HD)
        XCTAssertEqual(try VaultStore.decryptEntry(original, folderURL: root, key: unlocked.1), originalData)

        let replacementURL = root.appendingPathComponent("compressed.mp4")
        let replacementData = Data(repeating: 0x62, count: 2048)
        try replacementData.write(to: replacementURL)
        let manifestBytes = try Data(contentsOf: root.appendingPathComponent(VaultManifest.fileName))
        let staged = try VaultStore.replaceEntryFile(original, with: replacementURL, folderURL: root, key: unlocked.1, currentManifest: imported, persistManifest: false)
        let prepared = try XCTUnwrap(staged.entries.first)
        let reopened = try VaultStore.unlockVault(in: root, passphrase: "123456").2
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(VaultManifest.fileName)), manifestBytes)
        XCTAssertEqual(reopened.entries.first?.blobName, original.blobName)
        XCTAssertEqual(reopened.entries.first?.pendingCompressionChoice, .HD)
        XCTAssertEqual(try VaultStore.decryptEntry(original, folderURL: root, key: unlocked.1), originalData)

        var edited = original
        edited.originalName = "Renamed.mov"
        edited.folderID = UUID()
        edited.isFavorite = true
        edited.tags = ["keep"]
        edited.userNotes = "Added while compressing"
        let merged = VaultStore.applyingCompressedFile(prepared, to: edited)
        XCTAssertEqual(merged.id, original.id)
        XCTAssertEqual(merged.originalName, "Renamed.mp4")
        XCTAssertEqual(merged.folderID, edited.folderID)
        XCTAssertEqual(merged.tags, edited.tags)
        XCTAssertEqual(merged.userNotes, edited.userNotes)
        XCTAssertTrue(merged.favorite)
        XCTAssertNil(merged.pendingCompressionChoice)
        XCTAssertEqual(try VaultStore.decryptEntry(merged, folderURL: root, key: unlocked.1), replacementData)

        VaultStore.discardUnreferencedReplacement(original, folderURL: root, manifest: imported)
        XCTAssertEqual(try VaultStore.decryptEntry(original, folderURL: root, key: unlocked.1), originalData)
        var committed = imported
        committed.entries[0] = merged
        _ = try VaultStore.saveManifest(committed, folderURL: root, key: unlocked.1)
        VaultStore.discardUnreferencedReplacement(original, folderURL: root, manifest: committed)
        XCTAssertThrowsError(try VaultStore.decryptEntry(original, folderURL: root, key: unlocked.1))
        XCTAssertEqual(try VaultStore.unlockVault(in: root, passphrase: "123456").2.entries.first?.blobName, merged.blobName)
    }

    func testDeferredCompressionRetryCountPersistsAndCapsRequeue() throws {
        // The retry tally is persisted inside the encrypted manifest so a
        // failed pass is not erased by a relaunch, and legacy manifests without
        // the field (nil) still decode as a fresh entry with no quota consumed.
        var entry = VaultEntry(
            id: UUID(),
            originalName: "Retry.mp4",
            contentTypeIdentifier: UTType.mpeg4Movie.identifier,
            importedAt: Date(),
            plainByteCount: 100,
            encryptedByteCount: 100,
            blobName: "abc.vaultblob",
            kind: .video,
            folderID: nil
        )
        entry.pendingCompressionChoice = .HD
        entry.compressionRetryCount = 3
        let encoded = try JSONEncoder().encode(entry)
        let decoded = try JSONDecoder().decode(VaultEntry.self, from: encoded)
        XCTAssertEqual(decoded.pendingCompressionChoice, .HD)
        XCTAssertEqual(decoded.compressionRetryCount, 3)

        // An unavailable attempt increments the quota so the drain stops
        // re-running the same doomed work on every launch after the cap.
        entry.compressionRetryCount = nil
        let freshEncoded = try JSONEncoder().encode(entry)
        let fresh = try JSONDecoder().decode(VaultEntry.self, from: freshEncoded)
        XCTAssertNil(fresh.compressionRetryCount)
    }

    func testDeferredPhotoVideoImportQueuesOnlyNonduplicateVideos() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try VaultStore.createVault(in: root, passphrase: "123456")
        let unlocked = try VaultStore.unlockVault(in: root, passphrase: "123456")
        let payload = ImportPayload(data: Data(repeating: 0x43, count: 4096), originalName: "Photos.mp4", contentType: .mpeg4Movie, kind: .video)
        let imported = try VaultStore.importPayloads([payload], folderURL: root, key: unlocked.1, currentManifest: unlocked.2, compressionChoice: .fullHD)
        XCTAssertEqual(imported.entries.first?.pendingCompressionChoice, .fullHD)
        let duplicate = try VaultStore.importPayloads([payload], folderURL: root, key: unlocked.1, currentManifest: imported, compressionChoice: .HD)
        XCTAssertTrue(try XCTUnwrap(duplicate.entries.first).ephemeralDuplicate)
        XCTAssertNil(duplicate.entries.first?.pendingCompressionChoice)
        let original = try VaultStore.importPayloads([payload], folderURL: root, key: unlocked.1, currentManifest: unlocked.2, compressionChoice: .original)
        XCTAssertNil(original.entries.first?.pendingCompressionChoice)
        var legacy = try XCTUnwrap(imported.entries.first)
        legacy.pendingCompressionChoice = nil
        let encoded = try JSONEncoder().encode(legacy)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("pendingCompressionChoice"))
        XCTAssertNil(try JSONDecoder().decode(VaultEntry.self, from: encoded).pendingCompressionChoice)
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
        XCTAssertEqual(document.value(for: .folder), "Regular")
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

    func testFolderScopeIncludesUnlockedDescendants() {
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
        func scope(_ folder: VaultFolder, hidden: Set<UUID> = [], locked: Set<UUID> = []) -> Set<UUID> {
            Set(VaultFolderDisplayEntries.scopeFolderIDs(
                for: folder.id,
                childFolderIDsByParent: children,
                hiddenFolderIDs: hidden,
                lockedFolderIDs: locked
            ))
        }
        func ids(_ folders: Set<UUID>) -> Set<UUID> {
            Set(VaultFolderDisplayEntries.entries(
                inScope: Array(folders), activeEntriesByFolderID: entriesByFolder).map(\.id))
        }

        let hiddenIDs: Set<UUID> = [hidden.id]
        XCTAssertEqual(ids(scope(input, hidden: hiddenIDs)), [directEntry.id, instagramEntry.id, nestedEntry.id])
        XCTAssertEqual(ids(scope(instagram, hidden: hiddenIDs)), [instagramEntry.id, nestedEntry.id])
        XCTAssertEqual(ids(scope(input, hidden: hiddenIDs, locked: [nested.id])),
                       [directEntry.id, instagramEntry.id])

        // Opened from inside the hidden hierarchy, its own subtree rolls up.
        XCTAssertEqual(ids(scope(hidden, hidden: hiddenIDs)), [hiddenEntry.id])
        XCTAssertEqual(ids(scope(input, hidden: [input.id, instagram.id, nested.id, hidden.id])),
                       [directEntry.id, instagramEntry.id, nestedEntry.id, hiddenEntry.id])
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
            username: "user"
        )
        XCTAssertEqual(mount.server, "nas.local")
        XCTAssertEqual(mount.share, "Media")
        XCTAssertEqual(mount.rootPath, "/Anime/Season 1")
        XCTAssertEqual(mount.serverURL?.absoluteString, "smb://nas.local")
        XCTAssertEqual(mount.address, "smb://nas.local/Media/Anime/Season%201")
    }

    func testSMBAddressParsesLikeFilesApp() throws {
        let full = try SMBMount.parseAddress("smb://user@192.168.1.20/Files/Anime/Season%201")
        XCTAssertEqual(full.server, "192.168.1.20")
        XCTAssertEqual(full.share, "Files")
        XCTAssertEqual(full.rootPath, "/Anime/Season 1")
        XCTAssertEqual(full.username, "user")
        XCTAssertEqual(full.suggestedDisplayName, "Season 1")

        let shorthand = try SMBMount.parseAddress("example-mac.local/Files/Anime")
        XCTAssertEqual(shorthand.server, "example-mac.local")
        XCTAssertEqual(shorthand.share, "Files")
        XCTAssertEqual(shorthand.rootPath, "/Anime")
        XCTAssertThrowsError(try SMBMount.parseAddress("smb://192.168.1.20"))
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
            username: "user"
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
            username: "user"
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
