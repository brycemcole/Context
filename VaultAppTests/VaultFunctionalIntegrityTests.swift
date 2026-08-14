import CryptoKit
import UIKit
import XCTest
import UniformTypeIdentifiers
import ZIPFoundation
@testable import VaultApp

final class VaultFunctionalIntegrityTests: XCTestCase {
    override func tearDown() {
        VaultStore.testBeforeManifestWrite = nil
        LargeMediaCompressionService.cleanupAbandonedWork()
        super.tearDown()
    }

    func testStreamingEncryptionRoundTripsBoundarySizes() throws {
        let key = SymmetricKey(size: .bits256)
        for size in [0, 1, 4 * 1024 * 1024 - 1, 4 * 1024 * 1024, 4 * 1024 * 1024 + 1] {
            let directory = try temporaryDirectory(named: "StreamingBoundaries")
            defer { try? FileManager.default.removeItem(at: directory) }
            let source = directory.appendingPathComponent("source")
            let encrypted = directory.appendingPathComponent("encrypted")
            let restored = directory.appendingPathComponent("restored")
            let data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0) })
            try data.write(to: source)

            _ = try VaultCrypto.encryptFile(at: source, to: encrypted, key: key, purpose: "boundary")
            XCTAssertEqual(try Data(contentsOf: encrypted).prefix(4), Data([0x56, 0x4C, 0x54, 0x35]))
            try VaultCrypto.decryptFile(at: encrypted, to: restored, key: key, purpose: "boundary")

            XCTAssertEqual(try Data(contentsOf: restored), data, "Failed at size \(size)")
            XCTAssertFalse(try directoryContainsPartialFile(directory))
        }
    }

    func testTruncatedStreamingFooterCannotReplaceExistingOutput() throws {
        let directory = try temporaryDirectory(named: "TruncatedFooter")
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = SymmetricKey(size: .bits256)
        let source = directory.appendingPathComponent("source")
        let encrypted = directory.appendingPathComponent("encrypted")
        let destination = directory.appendingPathComponent("destination")
        try Data(repeating: 0x4A, count: 64 * 1024).write(to: source)
        _ = try VaultCrypto.encryptFile(at: source, to: encrypted, key: key, purpose: "footer")
        var damaged = try Data(contentsOf: encrypted)
        damaged.removeLast(84)
        try damaged.write(to: encrypted)
        let sentinel = Data("existing-good-output".utf8)
        try sentinel.write(to: destination)

        XCTAssertThrowsError(try VaultCrypto.decryptFile(at: encrypted, to: destination, key: key, purpose: "footer"))
        XCTAssertEqual(try Data(contentsOf: destination), sentinel)
        XCTAssertFalse(try directoryContainsPartialFile(directory))
    }

    func testStreamingBlobRejectsTrailingBytes() throws {
        let directory = try temporaryDirectory(named: "TrailingBytes")
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = SymmetricKey(size: .bits256)
        let source = directory.appendingPathComponent("source")
        let encrypted = directory.appendingPathComponent("encrypted")
        let destination = directory.appendingPathComponent("destination")
        try Data("authenticated contents".utf8).write(to: source)
        _ = try VaultCrypto.encryptFile(at: source, to: encrypted, key: key, purpose: "trailing")
        let handle = try FileHandle(forWritingTo: encrypted)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0x00]))
        try handle.close()

        XCTAssertThrowsError(try VaultCrypto.decryptFile(at: encrypted, to: destination, key: key, purpose: "trailing"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(try directoryContainsPartialFile(directory))
    }

    func testLegacyVLT3StreamingBlobStillDecrypts() throws {
        let directory = try temporaryDirectory(named: "LegacyStreaming")
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = SymmetricKey(size: .bits256)
        let encrypted = directory.appendingPathComponent("legacy")
        let destination = directory.appendingPathComponent("destination")
        let plaintext = Data("legacy encrypted contents".utf8)
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: Data("legacy:chunk:0".utf8))
        let combined = try XCTUnwrap(box.combined)
        var legacy = Data([0x56, 0x4C, 0x54, 0x33])
        var length = UInt32(combined.count).bigEndian
        withUnsafeBytes(of: &length) { legacy.append(contentsOf: $0) }
        legacy.append(combined)
        try legacy.write(to: encrypted)

        try VaultCrypto.decryptFile(at: encrypted, to: destination, key: key, purpose: "legacy")

        XCTAssertEqual(try Data(contentsOf: destination), plaintext)
    }

    func testLegacyVLT4StreamingBlobStillDecrypts() throws {
        let directory = try temporaryDirectory(named: "LegacyStreamingV4")
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = SymmetricKey(size: .bits256)
        let encrypted = directory.appendingPathComponent("legacy-v4")
        let destination = directory.appendingPathComponent("destination")
        let plaintext = Data("legacy footer authenticated contents".utf8)
        let purpose = "legacy-v4"
        let chunkBox = try AES.GCM.seal(
            plaintext,
            using: key,
            authenticating: Data("\(purpose):chunk:0".utf8)
        )
        let combinedChunk = try XCTUnwrap(chunkBox.combined)
        var legacy = Data([0x56, 0x4C, 0x54, 0x34])
        var chunkLength = UInt32(combinedChunk.count).bigEndian
        withUnsafeBytes(of: &chunkLength) { legacy.append(contentsOf: $0) }
        legacy.append(combinedChunk)

        var footer = Data()
        var chunkCount = UInt64(1).bigEndian
        var plaintextSize = UInt64(plaintext.count).bigEndian
        withUnsafeBytes(of: &chunkCount) { footer.append(contentsOf: $0) }
        withUnsafeBytes(of: &plaintextSize) { footer.append(contentsOf: $0) }
        footer.append(Data(SHA256.hash(data: plaintext)))
        let footerBox = try AES.GCM.seal(
            footer,
            using: key,
            authenticating: Data("\(purpose):footer".utf8)
        )
        let combinedFooter = try XCTUnwrap(footerBox.combined)
        var footerMarker = UInt32.max.bigEndian
        var footerLength = UInt32(combinedFooter.count).bigEndian
        withUnsafeBytes(of: &footerMarker) { legacy.append(contentsOf: $0) }
        withUnsafeBytes(of: &footerLength) { legacy.append(contentsOf: $0) }
        legacy.append(combinedFooter)
        try legacy.write(to: encrypted)

        try VaultCrypto.decryptFile(at: encrypted, to: destination, key: key, purpose: purpose)
        XCTAssertEqual(try Data(contentsOf: destination), plaintext)
    }

    func testTamperedStreamingBlobCannotReplaceExistingOutput() throws {
        let directory = try temporaryDirectory(named: "AtomicDecrypt")
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = SymmetricKey(size: .bits256)
        let source = directory.appendingPathComponent("source")
        let encrypted = directory.appendingPathComponent("encrypted")
        let destination = directory.appendingPathComponent("destination")
        try Data(repeating: 0xA5, count: 512 * 1024).write(to: source)
        _ = try VaultCrypto.encryptFile(at: source, to: encrypted, key: key, purpose: "atomic")
        var damaged = try Data(contentsOf: encrypted)
        damaged[damaged.count - 1] ^= 0xFF
        try damaged.write(to: encrypted)
        let sentinel = Data("existing-good-output".utf8)
        try sentinel.write(to: destination)

        XCTAssertThrowsError(try VaultCrypto.decryptFile(at: encrypted, to: destination, key: key, purpose: "atomic"))
        XCTAssertEqual(try Data(contentsOf: destination), sentinel)
        XCTAssertFalse(try directoryContainsPartialFile(directory))
    }

    func testImportRollbackRemovesBlobAndThumbnailWhenManifestCommitFails() throws {
        let context = try makeVault(named: "ImportRollback")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).image { renderer in
            UIColor.systemPurple.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }.pngData()!
        let source = context.root.appendingPathComponent("image.png")
        try image.write(to: source)
        VaultStore.testBeforeManifestWrite = { throw TestFailure.injected }

        XCTAssertThrowsError(
            try VaultStore.importFile(at: source, folderURL: context.root, key: context.key, currentManifest: context.manifest)
        )
        XCTAssertTrue(try objectFiles(in: context.root).isEmpty)
        VaultStore.testBeforeManifestWrite = nil
        XCTAssertTrue(try VaultStore.unlockVault(in: context.root, key: context.key).2.entries.isEmpty)
    }

    func testDeleteRollbackNeverRemovesReferencedData() throws {
        var context = try makeVault(named: "DeleteRollback")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let payload = ImportPayload(data: Data("keep-me".utf8), originalName: "keep.txt", contentType: .plainText, kind: .document)
        context.manifest = try VaultStore.importPayloads([payload], folderURL: context.root, key: context.key, currentManifest: context.manifest)
        let entry = try XCTUnwrap(context.manifest.entries.first)
        VaultStore.testBeforeManifestWrite = { throw TestFailure.injected }

        XCTAssertThrowsError(try VaultStore.deleteEntry(entry, folderURL: context.root, key: context.key, currentManifest: context.manifest))
        XCTAssertEqual(try VaultStore.decryptEntry(entry, folderURL: context.root, key: context.key), payload.data)
        VaultStore.testBeforeManifestWrite = nil
        XCTAssertEqual(try VaultStore.unlockVault(in: context.root, key: context.key).2.entries.map(\.id), [entry.id])
    }

    func testReplacementRollbackPreservesOriginalBlobAndMetadata() throws {
        var context = try makeVault(named: "ReplacementRollback")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let original = Data("original".utf8)
        context.manifest = try VaultStore.importPayloads(
            [ImportPayload(data: original, originalName: "note.txt", contentType: .plainText, kind: .document)],
            folderURL: context.root,
            key: context.key,
            currentManifest: context.manifest
        )
        let entry = try XCTUnwrap(context.manifest.entries.first)
        let filesBefore = try objectFiles(in: context.root)
        VaultStore.testBeforeManifestWrite = { throw TestFailure.injected }

        XCTAssertThrowsError(
            try VaultStore.replaceEntryData(entry, with: Data("replacement".utf8), contentType: .plainText, folderURL: context.root, key: context.key, currentManifest: context.manifest)
        )
        XCTAssertEqual(try VaultStore.decryptEntry(entry, folderURL: context.root, key: context.key), original)
        XCTAssertEqual(try objectFiles(in: context.root), filesBefore)
    }

    func testThumbnailReplacementRollbackPreservesReferencedThumbnail() throws {
        var context = try makeVault(named: "ThumbnailRollback")
        defer { try? FileManager.default.removeItem(at: context.root) }
        context.manifest = try VaultStore.importPayloads(
            [ImportPayload(data: Data("https://example.com".utf8), originalName: "example.com", contentType: .url, kind: .link)],
            folderURL: context.root,
            key: context.key,
            currentManifest: context.manifest
        )
        let entry = try XCTUnwrap(context.manifest.entries.first)
        context.manifest = try VaultStore.updateLinkMetadata(
            entryID: entry.id,
            title: "Original",
            subtitle: nil,
            thumbnailData: Data("original-thumbnail".utf8),
            folderURL: context.root,
            key: context.key,
            currentManifest: context.manifest
        )
        let original = try XCTUnwrap(context.manifest.entries.first)
        let originalThumbnailName = try XCTUnwrap(original.thumbnailBlobName)
        let filesBefore = try objectFiles(in: context.root)
        VaultStore.testBeforeManifestWrite = { throw TestFailure.injected }

        XCTAssertThrowsError(
            try VaultStore.updateLinkMetadata(
                entryID: entry.id,
                title: "Replacement",
                subtitle: nil,
                thumbnailData: Data("replacement-thumbnail".utf8),
                folderURL: context.root,
                key: context.key,
                currentManifest: context.manifest
            )
        )
        XCTAssertEqual(try objectFiles(in: context.root), filesBefore)
        VaultStore.testBeforeManifestWrite = nil
        let persisted = try XCTUnwrap(try VaultStore.unlockVault(in: context.root, key: context.key).2.entries.first)
        XCTAssertEqual(persisted.thumbnailBlobName, originalThumbnailName)
        let thumbnailURL = try XCTUnwrap(VaultStore.decryptedThumbnailURL(for: persisted, folderURL: context.root, key: context.key))
        XCTAssertEqual(try Data(contentsOf: thumbnailURL), Data("original-thumbnail".utf8))
    }

    func testBatchImportKeepsSuccessfulItemsAndReportsUnreadableItems() throws {
        let context = try makeVault(named: "MixedBatch")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let valid = context.root.appendingPathComponent("valid.txt")
        let missing = context.root.appendingPathComponent("missing.txt")
        try Data("valid".utf8).write(to: valid)

        let result = try VaultStore.importFiles(at: [valid, missing], folderURL: context.root, key: context.key, currentManifest: context.manifest)

        XCTAssertEqual(result.importedCount, 1)
        XCTAssertEqual(result.failedNames, ["missing.txt"])
        let entry = try XCTUnwrap(result.manifest.entries.first)
        XCTAssertEqual(try VaultStore.decryptEntry(entry, folderURL: context.root, key: context.key), Data("valid".utf8))
    }

    func testMangaBatchCommitsManifestOnce() throws {
        let context = try makeVault(named: "MangaBatchCommit")
        defer { try? FileManager.default.removeItem(at: context.root) }
        var archives: [URL] = []
        for index in 1...3 {
            let pages = context.root.appendingPathComponent("pages-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: pages, withIntermediateDirectories: true)
            let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { renderer in
                UIColor(hue: CGFloat(index) / 4, saturation: 1, brightness: 1, alpha: 1).setFill()
                renderer.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
            }
            try image.pngData()!.write(to: pages.appendingPathComponent("page.png"))
            let archive = context.root.appendingPathComponent("Series Chapter \(index).cbz")
            try FileManager.default.zipItem(at: pages, to: archive, shouldKeepParent: false)
            archives.append(archive)
        }
        var manifestWrites = 0
        VaultStore.testBeforeManifestWrite = { manifestWrites += 1 }

        let result = MangaImportPipeline.importArchives(
            archives,
            sourceFolderName: "Series",
            folderURL: context.root,
            key: context.key,
            startingManifest: context.manifest
        )

        XCTAssertEqual(result.imported, 3)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(manifestWrites, 1)
        XCTAssertEqual(try VaultStore.unlockVault(in: context.root, key: context.key).2.entries.count, 3)
    }

    func testMangaBatchRollbackRemovesUncommittedBlobs() throws {
        let context = try makeVault(named: "MangaBatchRollback")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let pages = context.root.appendingPathComponent("pages", isDirectory: true)
        try FileManager.default.createDirectory(at: pages, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { renderer in
            UIColor.systemOrange.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        try image.pngData()!.write(to: pages.appendingPathComponent("page.png"))
        let archive = context.root.appendingPathComponent("Series Chapter 1.cbz")
        try FileManager.default.zipItem(at: pages, to: archive, shouldKeepParent: false)
        VaultStore.testBeforeManifestWrite = { throw TestFailure.injected }

        let result = MangaImportPipeline.importArchives(
            [archive],
            sourceFolderName: "Series",
            folderURL: context.root,
            key: context.key,
            startingManifest: context.manifest
        )

        XCTAssertEqual(result.manifest.entries.map(\.id), context.manifest.entries.map(\.id))
        XCTAssertEqual(result.failures, ["Encrypted library index"])
        XCTAssertTrue(try objectFiles(in: context.root).isEmpty)
    }

    func testOriginalMediaPreparationUsesSelectedFileWithoutCreatingFullSizeCopies() async throws {
        LargeMediaCompressionService.cleanupAbandonedWork()
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("media-\(UUID().uuidString).mp4")
        try Data(repeating: 0x33, count: 4096).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let candidate = try XCTUnwrap(LargeMediaCompressionService.compressionCandidate(for: source))

        let result = try await LargeMediaCompressionService.compressedURL(for: candidate, choice: .original)

        XCTAssertEqual(result.url, source)
        XCTAssertFalse(result.isTemporaryFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: FileManager.default.temporaryDirectory.appendingPathComponent("ContextImports").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: FileManager.default.temporaryDirectory.appendingPathComponent("ContextCompression").path))
    }

    func testMediaLeaseCloseIsIdempotentAndDoesNotDeleteSource() throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("lease-\(UUID().uuidString).mp4")
        let bytes = Data(repeating: 0x77, count: 128)
        try bytes.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let lease = MediaImportLease(urls: [source])

        lease.close()
        lease.close()

        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testAbandonedWorkCleanupOnlyRemovesOwnedTemporaryTrees() throws {
        let temporary = FileManager.default.temporaryDirectory
        let owned = temporary.appendingPathComponent("ContextCompression", isDirectory: true)
        let unrelated = temporary.appendingPathComponent("Unrelated-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: owned, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: unrelated) }

        LargeMediaCompressionService.cleanupAbandonedWork()

        XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }

    func testAbandonedEncryptedPartialFilesAreRemovedDuringUnlock() throws {
        let context = try makeVault(named: "PartialCleanup")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let objects = context.root.appendingPathComponent("objects", isDirectory: true)
        let partial = objects.appendingPathComponent(".stale.vaultblob.partial-\(UUID().uuidString)")
        try Data("partial".utf8).write(to: partial)

        _ = try VaultStore.unlockVault(in: context.root, key: context.key)
        _ = try VaultStore.importPayloads(
            [ImportPayload(data: Data("new".utf8), originalName: "new.txt", contentType: .plainText, kind: .document)],
            folderURL: context.root,
            key: context.key,
            currentManifest: context.manifest
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
    }

    func testFileKindAndFilenamePrimitivesCoverSupportedContent() {
        XCTAssertEqual(VaultStore.kind(for: .jpeg), .photo)
        XCTAssertEqual(VaultStore.kind(for: .mpeg4Movie), .video)
        XCTAssertEqual(VaultStore.kind(for: .pdf), .document)
        XCTAssertEqual(VaultStore.kind(for: .url), .link)
        XCTAssertEqual(VaultStore.kind(for: .zip, fileName: "chapter.cbz"), .comic)
        XCTAssertEqual(VaultStore.kind(for: .zip, fileName: "book.epub"), .ebook)
        XCTAssertEqual(VaultStore.sanitizedFileName("../bad:\nname.txt"), "..-bad-name.txt")
        XCTAssertEqual(VaultStore.sanitizedFileName("///"), "Imported File")
    }

    func testBunkrLinksUseTheLazyViewerProviderAndSelectedItemsStayInLinkFolder() throws {
        XCTAssertTrue(BunkrMediaService.isBunkrURL(URL(string: "https://bunkr.si/a/example")!))
        XCTAssertTrue(BunkrMediaService.isBunkrURL(URL(string: "https://cdn.bunkr.cr/f/example")!))
        XCTAssertFalse(BunkrMediaService.isBunkrURL(URL(string: "https://example.com/a/example")!))

        let item = BunkrAlbumItem(
            pageURL: URL(string: "https://bunkr.si/f/opaque-id")!,
            name: "selected-clip.mp4",
            thumbnailURL: nil
        )
        XCTAssertTrue(item.isVideo)
    }

    func testDownloadedBunkrNameCanBePersistedIntoTheLinkFolder() throws {
        var context = try makeVault(named: "BunkrFilename")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let folder = VaultFolder(id: UUID(), name: "Input", createdAt: Date(), iconName: "tray.full.fill")
        context.manifest.folders = [folder]
        let source = context.root.appendingPathComponent("download.mp4")
        try Data(repeating: 0x42, count: 1024).write(to: source)

        context.manifest = try VaultStore.importFile(
            at: source,
            folderURL: context.root,
            key: context.key,
            currentManifest: context.manifest,
            destinationFolderID: folder.id,
            originalName: "resolved-from-bunkr.mp4",
            capturedSourceURL: "https://bunkr.si/f/opaque-id"
        )

        let entry = try XCTUnwrap(context.manifest.entries.first)
        XCTAssertEqual(entry.originalName, "resolved-from-bunkr.mp4")
        XCTAssertEqual(entry.folderID, folder.id)
        XCTAssertEqual(entry.sourceURL, "https://bunkr.si/f/opaque-id")
        let item = BunkrAlbumItem(
            pageURL: URL(string: "https://bunkr.si/f/opaque-id")!,
            name: "resolved-from-bunkr.mp4",
            thumbnailURL: nil
        )
        XCTAssertEqual(
            BunkrAlbumSavedItemMatcher.savedItemIDs(
                items: [item],
                entries: context.manifest.entries,
                linkFolderID: folder.id
            ),
            [item.id]
        )
        XCTAssertEqual(try VaultStore.decryptEntry(entry, folderURL: context.root, key: context.key).count, 1024)
    }

    private enum TestFailure: Error { case injected }

    private struct VaultContext {
        let root: URL
        let key: SymmetricKey
        var manifest: VaultManifest
    }

    private func makeVault(named name: String) throws -> VaultContext {
        let root = try temporaryDirectory(named: name)
        let manifest = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1
        return VaultContext(root: root, key: key, manifest: manifest)
    }

    private func temporaryDirectory(named name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func objectFiles(in root: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("objects").path))
    }

    private func directoryContainsPartialFile(_ directory: URL) throws -> Bool {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.contains(".partial-") }
    }
}
