import CryptoKit
import UIKit
import XCTest
import UniformTypeIdentifiers
import ZIPFoundation
@testable import VaultApp

final class VaultFunctionalIntegrityTests: XCTestCase {
    func testTappedCloudDownloadStartsWhileBothBackgroundSlotsAreBusy() async {
        let limiter = VaultCloudHydrationLimiter()
        await limiter.acquire(priority: .background)
        await limiter.acquire(priority: .background)
        let started = expectation(description: "Tapped download starts before background work finishes")
        let tap = Task {
            await limiter.acquire(priority: .userInitiated)
            started.fulfill()
            await limiter.release(priority: .userInitiated)
        }
        await fulfillment(of: [started], timeout: 1)
        await limiter.release(priority: .background)
        await limiter.release(priority: .background)
        await tap.value
    }

    @MainActor
    func testOrdinaryFolderNavigationDoesNotRebuildLibrary() async throws {
        var context = try makeVault(named: "FolderNavigation")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let folder = VaultFolder(id: UUID(), name: "Photos", createdAt: Date())
        context.manifest.folders = [folder]
        let model = VaultViewModel(testFolderURL: context.root, key: context.key, manifest: context.manifest)
        for _ in 0..<50 where model.libraryRevision == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let revision = model.libraryRevision
        for _ in 0..<3 {
            model.markFolderUnlocked(folder)
            model.openFolder(folder)
            model.goHome()
        }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(model.unlockedFolderIDs.isEmpty)
        XCTAssertEqual(model.libraryRevision, revision)
    }

    override func tearDown() {
        VaultStore.testBeforeManifestWrite = nil
        LargeMediaCompressionService.cleanupAbandonedWork()
        super.tearDown()
    }

    @MainActor
    func testRenderedArchiveRepairPreservesEntryAndFolder() async throws {
        var context = try makeVault(named: "RenderedRepair")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let folder = VaultFolder(id: UUID(), name: "Import", createdAt: Date())
        context.manifest.folders = [folder]
        let image = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100)).image { renderer in
            UIColor.blue.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        }.jpegData(compressionQuality: 0.8)!
        let source = try XCTUnwrap(URL(string: "https://example.com/product"))
        context.manifest = try VaultStore.importPayloads([
            ImportPayload(data: Data("old challenge archive".utf8), originalName: "product.contextpage", contentType: .contextPage, kind: .document, sourceURL: source.absoluteString, thumbnailData: image)
        ], folderURL: context.root, key: context.key, currentManifest: context.manifest, destinationFolderID: folder.id)
        let entry = try XCTUnwrap(context.manifest.entries.first)
        let model = VaultViewModel(testFolderURL: context.root, key: context.key, manifest: context.manifest)
        model.setFavorite(true, for: entry)
        let repaired = await model.repairWebPageArchive(entry: entry, html: "<html><head><title>Real product</title></head><body><p>A leather jacket with a cotton lining and polished metal zip fastening.</p></body></html>", sourceURL: source, preservedImage: nil)
        XCTAssertEqual(repaired?.title, "Real product")
        let saved = try VaultStore.unlockVault(in: context.root, key: context.key).2
        let updated = try XCTUnwrap(saved.entries.first)
        XCTAssertEqual(updated.id, entry.id)
        XCTAssertEqual(updated.folderID, folder.id)
        XCTAssertTrue(updated.favorite)
        XCTAssertNotNil(updated.thumbnailBlobName)
        XCTAssertNotEqual(updated.blobName, entry.blobName)
        let preview = try VaultStore.decryptedPreviewURL(for: updated, folderURL: context.root, key: context.key)
        let loaded = try WebPageArchiveService.loadPage(at: preview)
        defer { loaded.removeExtractedFiles() }
        XCTAssertEqual(loaded.document.title, "Real product")
        XCTAssertNotNil(loaded.heroURL)
    }

    @MainActor
    func testLinkeeperQueueOpensImportAndSupportsActivityCancellation() async throws {
        let context = try makeVault(named: "LinkeeperQueue")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = VaultViewModel(testFolderURL: context.root, key: context.key, manifest: context.manifest)
        let bookmarks = try LinkeeperImport.parse("date - [First](https://example.com/first)").bookmarks
        XCTAssertTrue(model.queueLinkeeperImport(bookmarks, archivePages: false))
        XCTAssertEqual(model.currentFolderName, "Import")
        XCTAssertFalse(model.queueLinkeeperImport(bookmarks, archivePages: false))
        let operation = try XCTUnwrap(model.entryTransferState.operations.last)
        XCTAssertTrue(model.entryTransferState.canCancel(operation.id))
        model.entryTransferState.cancel(operation.id)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(model.manifest.entries.isEmpty)
        XCTAssertFalse(model.entryTransferState.operations.last?.isActive ?? true)
    }

    @MainActor
    func testLinkeeperSkipsTrackingVariantsWithoutDuplicateReview() async throws {
        let context = try makeVault(named: "LinkeeperDuplicates")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = VaultViewModel(testFolderURL: context.root, key: context.key, manifest: context.manifest)
        let first = try LinkeeperImport.parse("date - [First](https://example.com/item?id=1&utm_source=email)").bookmarks
        _ = await model.importLinkeeperBookmarks(first, archivePages: false) { _ in }
        let next = try LinkeeperImport.parse("date - [Again](https://example.com/item?id=1&fbclid=abc#top)").bookmarks
        let result = await model.importLinkeeperBookmarks(next, archivePages: false) { _ in }
        XCTAssertTrue(result.contains("1 already saved"), result)
        XCTAssertEqual(model.manifest.entries.count, 1)
        XCTAssertTrue(model.duplicateReviewEntries.isEmpty)
    }

    @MainActor
    func testLinkeeperImportPersistsOneFolderAndSkipsRepeatedURLs() async throws {
        let context = try makeVault(named: "Linkeeper")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = VaultViewModel(testFolderURL: context.root, key: context.key, manifest: context.manifest)
        let bookmarks = try LinkeeperImport.parse("""
        ## First folder
        4/10/2025, 12:19:59 PM - [First title](https://example.com/first)
        ## Second folder
        4/10/2025, 12:20:59 PM - [Second title](https://example.com/second)
        """).bookmarks
        let result = await model.importLinkeeperBookmarks(bookmarks, archivePages: false) { _ in }
        XCTAssertTrue(result.contains("Saved 2 to Import"), result)
        let repeated = await model.importLinkeeperBookmarks(bookmarks, archivePages: false) { _ in }
        XCTAssertTrue(repeated.contains("2 already saved"), repeated)
        let saved = try VaultStore.unlockVault(in: context.root, key: context.key).2
        XCTAssertEqual(saved.entries.count, 2)
        let folder = try XCTUnwrap(saved.folders?.first { $0.name == "Import" })
        XCTAssertTrue(saved.entries.allSatisfy { $0.folderID == folder.id && $0.kind == .link })
        XCTAssertEqual(Set(saved.entries.compactMap(\.sourceURL)), Set(bookmarks.map { $0.url.absoluteString }))
        XCTAssertEqual(saved.folders?.filter { $0.name == "Import" }.count, 1)
    }

    @MainActor
    func testParallelImportsKeepSuccessfulFilesWhenOneSourceFails() async throws {
        let context = try makeVault(named: "ParallelFailure")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = VaultViewModel(testFolderURL: context.root, key: context.key, manifest: context.manifest)
        let urls = try (0..<5).map { index in
            let url = context.root.appendingPathComponent("source-\(index).txt")
            if index != 2 { try Data("contents-\(index)".utf8).write(to: url) }
            return url
        }
        let success = await model.importDocumentURLs(urls)
        XCTAssertTrue(success)
        XCTAssertEqual(model.manifest.entries.count, 4)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.entryTransferState.operations.contains {
            $0.isError && $0.detail.contains("source-2.txt")
        })
        XCTAssertEqual(model.entryTransferState.operations.first?.progress, 1)
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(try VaultStore.unlockVault(in: context.root, key: context.key).2.entries.count, 4)
        model.lock()
    }

    @MainActor
    func testParallelRestorationReconnectsCoverWhenAnotherItemCreatesTheFolderFirst() async throws {
        var source = try makeVault(named: "ParallelRestoreSource")
        defer { try? FileManager.default.removeItem(at: source.root) }
        let destination = try makeVault(named: "ParallelRestoreDestination")
        defer { try? FileManager.default.removeItem(at: destination.root) }
        var folder = VaultFolder(id: UUID(), name: "Restored", createdAt: Date())
        source.manifest.folders = [folder]
        source.manifest = try VaultStore.importPayloads([
            ImportPayload(data: Data("cover".utf8), originalName: "cover.txt", contentType: .plainText, kind: .document),
            ImportPayload(data: Data("other".utf8), originalName: "other.txt", contentType: .plainText, kind: .document)
        ], folderURL: source.root, key: source.key, currentManifest: source.manifest, destinationFolderID: folder.id)
        let cover = try XCTUnwrap(source.manifest.entries.first { $0.originalName == "cover.txt" })
        let other = try XCTUnwrap(source.manifest.entries.first { $0.originalName == "other.txt" })
        folder.coverEntryID = cover.id
        let model = VaultViewModel(testFolderURL: destination.root, key: destination.key, manifest: destination.manifest)
        let gate = ParallelImportGate()
        let started = expectation(description: "Cover preparation held")
        model.testBeforeImportPreparation = {
            if await gate.arrive() == 1 {
                started.fulfill()
                await gate.wait()
            }
        }
        let importing = Task {
            await model.importPayloads([
                ImportPayload(data: Data("cover".utf8), originalName: cover.originalName, contentType: .plainText, kind: .document, restorationMetadata: cover),
                ImportPayload(data: Data("other".utf8), originalName: other.originalName, contentType: .plainText, kind: .document, restorationMetadata: other)
            ], destinationFolderID: nil, restorationFolders: [folder])
        }
        await fulfillment(of: [started], timeout: 5)
        for _ in 0..<100 {
            if model.manifest.entries.count == 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.manifest.entries.count, 1)
        await gate.release()
        let success = await importing.value
        XCTAssertTrue(success)
        let saved = try VaultStore.unlockVault(in: destination.root, key: destination.key).2
        XCTAssertEqual(saved.folders?.count, 1)
        XCTAssertEqual(saved.entries.count, 2)
        XCTAssertTrue(saved.entries.allSatisfy { $0.folderID == folder.id })
        XCTAssertEqual(saved.folders?.first?.coverEntryID, saved.entries.first { $0.originalName == "cover.txt" }?.id)
        model.lock()
    }

    @MainActor
    func testParallelFilesPublishCompletedItemsBeforeTheFirstItemFinishes() async throws {
        let context = try makeVault(named: "ParallelFiles")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = VaultViewModel(testFolderURL: context.root, key: context.key, manifest: context.manifest)
        let gate = ParallelImportGate()
        let firstStarted = expectation(description: "First worker started")
        model.testBeforeImportPreparation = {
            if await gate.arrive() == 1 {
                firstStarted.fulfill()
                await gate.wait()
            }
        }
        let urls = try (0..<6).map { index in
            let url = context.root.appendingPathComponent("file-\(index).txt")
            try Data("contents-\(index)".utf8).write(to: url)
            return url
        }
        let importing = Task { await model.importDocumentURLs(urls) }
        await fulfillment(of: [firstStarted], timeout: 5)
        for _ in 0..<250 {
            if model.manifest.entries.count == 5 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.manifest.entries.count, 5, "Other workers must keep publishing while the first is blocked")
        if let entry = model.manifest.entries.first { model.setFavorite(true, for: entry) }
        await gate.release()
        let success = await importing.value
        XCTAssertTrue(success)
        let saved = try VaultStore.unlockVault(in: context.root, key: context.key).2
        XCTAssertEqual(saved.entries.count, urls.count)
        XCTAssertEqual(saved.entries.filter(\.favorite).count, 1)
        for entry in saved.entries {
            let source = context.root.appendingPathComponent(entry.originalName)
            XCTAssertEqual(try VaultStore.decryptEntry(entry, folderURL: context.root, key: context.key), try Data(contentsOf: source))
        }
        model.lock()
    }

    func testLocalImportResourcesScaleWithCoresMemoryAndTemperature() {
        func limit(cores: Int = 6, memory: UInt64 = 2_000_000_000, thermal: ProcessInfo.ThermalState = .nominal) -> Int {
            VaultLocalImportResources(processorCount: cores, availableMemory: memory, thermalState: thermal).concurrencyLimit
        }
        XCTAssertEqual(limit(), 6)
        XCTAssertEqual(limit(cores: 12, memory: 4_000_000_000), 12)
        XCTAssertEqual(limit(thermal: .fair), 6)
        XCTAssertEqual(limit(thermal: .serious), 3)
        XCTAssertEqual(limit(thermal: .critical), 1)
        XCTAssertEqual(limit(memory: 512 * 1024 * 1024), 2)
        XCTAssertEqual(limit(memory: 256 * 1024 * 1024), 1)
        XCTAssertEqual(limit(memory: 0), 1)
        XCTAssertEqual(limit(cores: 0), 1)
    }

    func testLocalImportLimiterBacksOffRecoversAndCancelsWaitingWork() async throws {
        let resources = ImportResourceProbe()
        let limiter = VaultLocalImportLimiter { await resources.snapshot() }
        for _ in 0..<4 { try await limiter.acquire() }
        let cancelled = Task { try await limiter.acquire() }
        try await Task.sleep(for: .milliseconds(100))
        cancelled.cancel()
        do {
            try await cancelled.value
            XCTFail("A cancelled import must not consume a slot")
        } catch is CancellationError {
        }
        await resources.setThermalState(.critical)
        let arrivals = ParallelImportGate()
        let admitted = expectation(description: "Waiting import resumes after resources recover")
        let waiting = Task {
            try await limiter.acquire()
            _ = await arrivals.arrive()
            admitted.fulfill()
        }
        for _ in 0..<3 { await limiter.release() }
        try await Task.sleep(for: .milliseconds(150))
        let beforeRecovery = await arrivals.arrivals
        XCTAssertEqual(beforeRecovery, 0, "Thermal pressure must prevent new work while an import remains active")
        await resources.setThermalState(.nominal)
        await fulfillment(of: [admitted], timeout: 3)
        waiting.cancel()
        try await waiting.value
        await limiter.release()
        await limiter.release()
        for _ in 0..<4 { try await limiter.acquire() }
        for _ in 0..<4 { await limiter.release() }
    }

    @MainActor
    func testParallelPayloadDuplicatesShareOneOriginalAndOneDuplicatesFolder() async throws {
        let context = try makeVault(named: "ParallelDuplicates")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = VaultViewModel(
            testFolderURL: context.root, key: context.key, manifest: context.manifest,
            importResources: { VaultLocalImportResources(processorCount: 4, availableMemory: 2_000_000_000, thermalState: .nominal) }
        )
        let gate = ParallelImportGate()
        let started = expectation(description: "Four workers preparing the same snapshot")
        started.expectedFulfillmentCount = 4
        model.testBeforeImportPreparation = {
            if await gate.arrive() <= 4 {
                started.fulfill()
                await gate.wait()
            }
        }
        let payloads = (0..<6).map {
            ImportPayload(data: Data("same-content".utf8), originalName: "copy-\($0).txt", contentType: .plainText, kind: .document)
        }
        let importing = Task { await model.importPayloads(payloads, destinationFolderID: nil) }
        await fulfillment(of: [started], timeout: 5)
        XCTAssertTrue(model.manifest.entries.isEmpty)
        await gate.release()
        let success = await importing.value
        XCTAssertTrue(success)
        let saved = try VaultStore.unlockVault(in: context.root, key: context.key).2
        XCTAssertEqual(saved.entries.count, payloads.count)
        let originals = saved.entries.filter { !$0.ephemeralDuplicate }
        XCTAssertEqual(originals.count, 1)
        let duplicates = saved.entries.filter(\.ephemeralDuplicate)
        XCTAssertEqual(duplicates.count, 5)
        let folders = (saved.folders ?? []).filter { $0.name == "Duplicates" }
        XCTAssertEqual(folders.count, 1)
        XCTAssertTrue(duplicates.allSatisfy { $0.folderID == folders.first?.id && $0.duplicateOfEntryID == originals.first?.id })
        for entry in saved.entries {
            XCTAssertEqual(try VaultStore.decryptEntry(entry, folderURL: context.root, key: context.key), payloads[0].data)
        }
        VaultStore.discardUncommittedEntries(duplicates, folderURL: context.root)
        model.lock()
    }

    @MainActor
    func testParallelFileCancellationStopsQueuedWorkAndReleasesAllWorkers() async throws {
        let context = try makeVault(named: "ParallelCancellation")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = VaultViewModel(
            testFolderURL: context.root, key: context.key, manifest: context.manifest,
            importResources: { VaultLocalImportResources(processorCount: 4, availableMemory: 2_000_000_000, thermalState: .nominal) }
        )
        let gate = ParallelImportGate()
        let started = expectation(description: "Four workers started")
        started.expectedFulfillmentCount = 4
        model.testBeforeImportPreparation = {
            _ = await gate.arrive()
            started.fulfill()
            await gate.wait()
        }
        let urls = try (0..<6).map { index in
            let url = context.root.appendingPathComponent("cancel-\(index).txt")
            try Data("cancel-\(index)".utf8).write(to: url)
            return url
        }
        let importing = Task { await model.importDocumentURLs(urls) }
        await fulfillment(of: [started], timeout: 5)
        let operation = try XCTUnwrap(model.entryTransferState.operations.first(where: \.isActive))
        model.entryTransferState.cancel(operation.id)
        await gate.release()
        let success = await importing.value
        XCTAssertFalse(success)
        let arrivals = await gate.arrivals
        XCTAssertEqual(arrivals, 4)
        XCTAssertTrue(model.manifest.entries.isEmpty)
        XCTAssertTrue(try objectFiles(in: context.root).isEmpty)
        XCTAssertFalse(model.isBusy)
        model.testBeforeImportPreparation = nil
        let retried = await model.importDocumentURLs([urls[0]])
        XCTAssertTrue(retried)
        model.lock()
    }

    @MainActor
    func testPhotosFileLoadsAndFilesShareTheSameResourceLimit() async throws {
        let context = try makeVault(named: "PhotosAndFiles")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = VaultViewModel(
            testFolderURL: context.root, key: context.key, manifest: context.manifest,
            importResources: { VaultLocalImportResources(processorCount: 4, availableMemory: 2_000_000_000, thermalState: .nominal) }
        )
        let gate = ParallelImportGate()
        let started = expectation(description: "Four Photos loads started")
        started.expectedFulfillmentCount = 4
        let sources = try (0..<5).map { index in
            let url = context.root.appendingPathComponent("asset-\(index).data")
            try Data(repeating: UInt8(index), count: 1024 * 1024).write(to: url)
            return url
        }
        var temporaryDirectories: [URL] = []
        let photos = (0..<4).map { index in
            Task {
                try await model.importLocalFile(destinationFolderID: nil, sourceApplication: "Photos") {
                    started.fulfill()
                    await gate.wait()
                    let file = try await PhotoImportFile.copy(from: sources[index])
                    let directory = file.url.deletingLastPathComponent()
                    temporaryDirectories.append(directory)
                    return VaultLocalImportFile(url: file.url, cleanupDirectory: directory)
                }
            }
        }
        await fulfillment(of: [started], timeout: 5)
        model.testBeforeImportPreparation = { _ = await gate.arrive() }
        let files = Task { await model.importDocumentURLs([sources[4]]) }
        try await Task.sleep(for: .milliseconds(100))
        let beforeRelease = await gate.arrivals
        XCTAssertEqual(beforeRelease, 0, "Files must share the slots held by Photos loads")
        await gate.release()
        for photo in photos {
            let ids = try await photo.value
            XCTAssertEqual(ids.count, 1)
        }
        let filesSucceeded = await files.value
        XCTAssertTrue(filesSucceeded)
        XCTAssertEqual(model.manifest.entries.count, 5)
        XCTAssertEqual(model.manifest.entries.filter { $0.sourceApplication == "Photos" }.count, 4)
        XCTAssertEqual(temporaryDirectories.count, 4)
        XCTAssertTrue(temporaryDirectories.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(sources.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        for entry in model.manifest.entries {
            XCTAssertEqual(try VaultStore.decryptEntry(entry, folderURL: context.root, key: context.key), try Data(contentsOf: context.root.appendingPathComponent(entry.originalName)))
        }
        model.lock()
    }

    @MainActor
    func testFavoritesAndMovesPersistWhilePayloadImportIsPreparing() async throws {
        try await verifyEditsDuringImport(fileBacked: false)
    }

    @MainActor
    func testFavoritesAndMovesPersistWhileFileImportIsPreparing() async throws {
        try await verifyEditsDuringImport(fileBacked: true)
    }

    @MainActor
    private func verifyEditsDuringImport(fileBacked: Bool) async throws {
        var context = try makeVault(named: "ConcurrentEdits")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let destination = VaultFolder(id: UUID(), name: "Import destination", createdAt: Date())
        context.manifest.folders = [destination]
        context.manifest = try VaultStore.importPayloads([
            ImportPayload(data: Data("existing".utf8), originalName: "existing.txt", contentType: .plainText, kind: .document)
        ], folderURL: context.root, key: context.key, currentManifest: context.manifest)
        let entry = try XCTUnwrap(context.manifest.entries.first)
        let model = VaultViewModel(testFolderURL: context.root, key: context.key, manifest: context.manifest)
        let gate = ImportPreparationGate()
        let started = expectation(description: "Import preparation started")
        model.testBeforeImportPreparation = {
            started.fulfill()
            await gate.wait()
        }
        let source = context.root.appendingPathComponent("incoming.txt")
        try Data("incoming".utf8).write(to: source)
        let importing = Task {
            if fileBacked {
                return await model.importDocumentURLs([source], destinationFolderID: destination.id)
            }
            return await model.importPayloads([
                ImportPayload(data: Data("incoming".utf8), originalName: "incoming.txt", contentType: .plainText, kind: .document)
            ], destinationFolderID: destination.id)
        }
        await fulfillment(of: [started], timeout: 5)
        model.setFavorite(true, for: entry)
        model.setFavorite(false, for: entry)
        model.setFavorite(true, for: entry)
        model.setFavorite(true, for: destination)
        model.move(entry, to: destination.id)
        model.undoLastAction()
        XCTAssertNil(model.manifest.entries.first?.folderID)
        model.move(entry, to: destination.id)
        XCTAssertEqual(model.manifest.entries.first?.favorite, true)
        XCTAssertEqual(model.manifest.entries.first?.folderID, destination.id)
        XCTAssertEqual(model.manifest.folders?.first?.favorite, true)
        XCTAssertEqual(model.manifest.entries.count, 1)

        let root = context.root
        let key = context.key
        var savedDuringImport = false
        for _ in 0..<100 {
            let saved = try await Task.detached {
                try VaultStore.unlockVault(in: root, key: key).2
            }.value
            if saved.entries.first?.favorite == true,
               saved.entries.first?.folderID == destination.id,
               saved.folders?.first?.favorite == true {
                savedDuringImport = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(savedDuringImport, "Metadata must reach disk before import preparation finishes")
        await gate.release()
        let succeeded = await importing.value
        XCTAssertTrue(succeeded)
        let saved = try VaultStore.unlockVault(in: root, key: key).2
        XCTAssertEqual(saved.entries.count, 2)
        XCTAssertEqual(saved.entries.first(where: { $0.id == entry.id })?.favorite, true)
        XCTAssertEqual(saved.entries.first(where: { $0.id == entry.id })?.folderID, destination.id)
        XCTAssertTrue(saved.entries.allSatisfy { $0.folderID == destination.id })
        XCTAssertEqual(saved.folders?.first?.favorite, true)
        model.lock()
    }

    func testPreparedImportPreservesNewerEditsAndDoesNotResurrectDeletedFolders() throws {
        var context = try makeVault(named: "PreparedImportMerge")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let folder = VaultFolder(id: UUID(), name: "Destination", createdAt: Date())
        context.manifest.folders = [folder]
        context.manifest = try VaultStore.importPayloads([
            ImportPayload(data: Data("original".utf8), originalName: "original.txt", contentType: .plainText, kind: .document)
        ], folderURL: context.root, key: context.key, currentManifest: context.manifest)
        let prepared = try VaultStore.importPayloads([
            ImportPayload(data: Data("prepared".utf8), originalName: "prepared.txt", contentType: .plainText, kind: .document)
        ], folderURL: context.root, key: context.key, currentManifest: context.manifest, destinationFolderID: folder.id, persistManifest: false)
        XCTAssertEqual(try VaultStore.unlockVault(in: context.root, key: context.key).2.entries.count, 1)
        var current = context.manifest
        current.entries[0].isFavorite = true
        current.entries[0].originalName = "Renamed.txt"
        current.entries[0].userNotes = "Edited while importing"
        current.folders = []
        current.deletedFolderIDs = [folder.id]
        let merged = VaultStore.mergingPreparedImport(prepared, baseline: context.manifest, into: current)
        XCTAssertEqual(merged.entries.count, 2)
        XCTAssertEqual(merged.entries.last, current.entries.first)
        XCTAssertNil(merged.entries.first?.folderID)
        XCTAssertTrue(merged.folders?.isEmpty == true)
        XCTAssertEqual(merged.deletedFolderIDs, [folder.id])
        let saved = try VaultStore.saveManifest(merged, folderURL: context.root, key: context.key)
        let reopened = try VaultStore.unlockVault(in: context.root, key: context.key).2
        XCTAssertEqual(Set(reopened.entries.map(\.id)), Set(saved.entries.map(\.id)))
        XCTAssertTrue(reopened.folders?.isEmpty == true)
        XCTAssertEqual(reopened.deletedFolderIDs, [folder.id])
        let original = try XCTUnwrap(reopened.entries.first(where: { $0.id == current.entries[0].id }))
        XCTAssertTrue(original.favorite)
        XCTAssertEqual(original.originalName, "Renamed.txt")
        XCTAssertEqual(original.userNotes, "Edited while importing")
    }

    @MainActor
    func testLockKeepsQueuedFavoriteSaveWithoutRepublishingPrivateEntries() async throws {
        var context = try makeVault(named: "FavoriteBeforeLock")
        defer { try? FileManager.default.removeItem(at: context.root) }
        context.manifest = try VaultStore.importPayloads([
            ImportPayload(data: Data("favorite".utf8), originalName: "favorite.txt", contentType: .plainText, kind: .document)
        ], folderURL: context.root, key: context.key, currentManifest: context.manifest)
        let model = VaultViewModel(testFolderURL: context.root, key: context.key, manifest: context.manifest)
        model.setFavorite(true, for: try XCTUnwrap(context.manifest.entries.first))
        model.lock()
        let root = context.root
        let key = context.key
        var persisted = false
        for _ in 0..<100 {
            let saved = try await Task.detached { try VaultStore.unlockVault(in: root, key: key).2 }.value
            if saved.entries.first?.favorite == true {
                persisted = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(persisted)
        XCTAssertFalse(model.isUnlocked)
        XCTAssertTrue(model.manifest.entries.isEmpty)
    }

    @MainActor
    func testPreparedImportCommitFailureRemovesUnreferencedFiles() async throws {
        let context = try makeVault(named: "PreparedImportFailure")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = VaultViewModel(testFolderURL: context.root, key: context.key, manifest: context.manifest)
        VaultStore.testBeforeManifestWrite = { throw TestFailure.injected }
        let succeeded = await model.importPayloads([
            ImportPayload(data: Data("prepared".utf8), originalName: "prepared.txt", contentType: .plainText, kind: .document)
        ], destinationFolderID: nil)
        XCTAssertFalse(succeeded)
        XCTAssertTrue(model.manifest.entries.isEmpty)
        XCTAssertTrue(try objectFiles(in: context.root).isEmpty)
        VaultStore.testBeforeManifestWrite = nil
        XCTAssertTrue(try VaultStore.unlockVault(in: context.root, key: context.key).2.entries.isEmpty)
        model.lock()
    }

    @MainActor
    func testLockDuringImportDiscardsPreparedFilesWithoutRestoringSession() async throws {
        let context = try makeVault(named: "ImportSessionChange")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = VaultViewModel(testFolderURL: context.root, key: context.key, manifest: context.manifest)
        let gate = ImportPreparationGate()
        let started = expectation(description: "Import started")
        model.testBeforeImportPreparation = {
            started.fulfill()
            await gate.wait()
        }
        let importing = Task {
            await model.importPayloads([
                ImportPayload(data: Data("private".utf8), originalName: "private.txt", contentType: .plainText, kind: .document)
            ], destinationFolderID: nil)
        }
        await fulfillment(of: [started], timeout: 5)
        model.lock()
        await gate.release()
        let succeeded = await importing.value
        XCTAssertFalse(succeeded)
        XCTAssertFalse(model.isUnlocked)
        XCTAssertTrue(model.manifest.entries.isEmpty)
        XCTAssertTrue(try objectFiles(in: context.root).isEmpty)
        XCTAssertTrue(try VaultStore.unlockVault(in: context.root, key: context.key).2.entries.isEmpty)
    }

    func testLargeSharedFilesStayFileBackedAndRoundTripSequentially() throws {
        var context = try makeVault(named: "LargeShareInbox")
        defer { try? FileManager.default.removeItem(at: context.root) }
        let capturedAt = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<3 {
            let source = context.root.appendingPathComponent("shared-\(index).data")
            FileManager.default.createFile(atPath: source.path, contents: nil)
            let handle = try FileHandle(forWritingTo: source)
            try handle.truncate(atOffset: UInt64(32 * 1024 * 1024 + index))
            try handle.close()
            let prepared = try SharedContentSniffer.prepareInboxFile(
                at: source, declaredType: .data, suggestedName: "File-\(index).bin"
            )
            XCTAssertNil(prepared.data)
            context.manifest = try VaultStore.importFile(
                at: source, folderURL: context.root, key: context.key,
                currentManifest: context.manifest, originalName: "File-\(index).bin",
                sourceApplication: "Files", contentType: prepared.type, capturedAt: capturedAt
            )
            let entry = try XCTUnwrap(context.manifest.entries.first)
            XCTAssertEqual(entry.plainByteCount, Int64(32 * 1024 * 1024 + index))
            XCTAssertEqual(entry.capturedAt, capturedAt)
            XCTAssertEqual(entry.sourceApplication, "Files")
            let blob = context.root.appendingPathComponent("objects").appendingPathComponent(entry.blobName)
            XCTAssertTrue(VaultCrypto.isStreamingBlob(at: blob))
            let restored = context.root.appendingPathComponent("restored-\(index)")
            try VaultCrypto.decryptFile(at: blob, to: restored, key: context.key, purpose: "blob:\(entry.id.uuidString)")
            XCTAssertEqual(try VaultCrypto.sha256File(at: source), try VaultCrypto.sha256File(at: restored))
        }
        XCTAssertEqual(context.manifest.entries.count, 3)
    }

    func testSmallSharedLinkKeepsInlineRepresentation() throws {
        let root = try temporaryDirectory(named: "SharedLink")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("link.data")
        let data = Data("https://example.com/post".utf8)
        try data.write(to: source)
        let prepared = try SharedContentSniffer.prepareInboxFile(at: source, declaredType: .data, suggestedName: "link")
        XCTAssertEqual(prepared.data, data)
        XCTAssertEqual(prepared.type, .url)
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
            XCTAssertEqual(try Data(contentsOf: encrypted).prefix(4), Data([0x56, 0x4C, 0x54, 0x36]))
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
        damaged[100] ^= 0xFF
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

        XCTAssertThrowsError(try VaultStore.permanentlyDelete(ids: [entry.id], folderURL: context.root, key: context.key, currentManifest: context.manifest))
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

    func testPixeldrainListLinksAreDetectedAndParsedIntoAlbumItems() throws {
        XCTAssertTrue(PixeldrainMediaService.isPixeldrainURL(URL(string: "https://pixeldrain.com/l/abc123")!))
        XCTAssertTrue(PixeldrainMediaService.isPixeldrainListURL(URL(string: "https://pixeldrain.com/l/abc123")!))
        XCTAssertTrue(PixeldrainMediaService.isPixeldrainListURL(URL(string: "https://pixeldrain.in/l/abc123")!))
        XCTAssertFalse(PixeldrainMediaService.isPixeldrainListURL(URL(string: "https://pixeldrain.com/u/abc123")!))
        XCTAssertFalse(PixeldrainMediaService.isPixeldrainListURL(URL(string: "https://example.com/l/abc123")!))

        let album = PixeldrainMediaService.parseAlbum(
            json: [
                "success": true,
                "title": "Trip Photos",
                "files": [
                    [
                        "id": "fileA",
                        "name": "beach.jpg",
                        "mime_type": "image/jpeg",
                        "thumbnail_href": "/api/file/fileA/thumbnail"
                    ],
                    [
                        "id": "fileB",
                        "name": "climb.mp4",
                        "mime_type": "video/mp4"
                    ]
                ]
            ],
            sourceURL: URL(string: "https://pixeldrain.com/l/abc123")!
        )
        let parsed = try XCTUnwrap(album)
        XCTAssertEqual(parsed.title, "Trip Photos")
        XCTAssertEqual(parsed.items.count, 2)
        XCTAssertEqual(parsed.items[0].pageURL.absoluteString, "https://pixeldrain.com/api/file/fileA")
        XCTAssertEqual(
            parsed.items[0].thumbnailURL?.absoluteString,
            "https://pixeldrain.com/api/file/fileA/thumbnail"
        )
        XCTAssertFalse(parsed.items[0].isVideo)
        XCTAssertTrue(parsed.items[1].isVideo)
        XCTAssertEqual(parsed.items[1].thumbnailURL?.absoluteString, "https://pixeldrain.com/api/file/fileB/thumbnail")
        XCTAssertTrue(parsed.nextPageURL == nil)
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

private actor ImportPreparationGate {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor ParallelImportGate {
    private(set) var arrivals = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func arrive() -> Int {
        arrivals += 1
        return arrivals
    }

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private actor ImportResourceProbe {
    private var thermalState: ProcessInfo.ThermalState = .nominal

    func snapshot() -> VaultLocalImportResources {
        VaultLocalImportResources(processorCount: 4, availableMemory: 2_000_000_000, thermalState: thermalState)
    }

    func setThermalState(_ state: ProcessInfo.ThermalState) {
        thermalState = state
    }
}
