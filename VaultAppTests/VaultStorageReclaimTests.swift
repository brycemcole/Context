import XCTest
import UniformTypeIdentifiers
@testable import VaultApp

final class VaultStorageReclaimTests: XCTestCase {
    private let day: TimeInterval = 24 * 60 * 60

    private func makeRoots() throws -> (local: URL, cloud: URL, cleanup: URL) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultReclaimTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let local = base.appendingPathComponent("local", isDirectory: true)
        let cloud = base.appendingPathComponent("cloud", isDirectory: true)
        for root in [local, cloud] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("objects", isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        return (local, cloud, base)
    }

    private func writeBlob(_ name: String, bytes: Int, in root: URL) throws {
        let url = root.appendingPathComponent("objects", isDirectory: true).appendingPathComponent(name)
        try Data(repeating: 0x41, count: bytes).write(to: url)
    }

    private func entry(
        blobName: String,
        byteCount: Int64,
        lastAccessedAt: Date?,
        importedAt: Date = Date(timeIntervalSince1970: 0),
        favorite: Bool = false,
        thumbnailBlobName: String? = nil,
        pendingCompression: Bool = false,
        offloadedAt: Date? = nil,
        pinnedLocally: Bool = false
    ) -> VaultEntry {
        VaultEntry(
            id: UUID(),
            originalName: blobName,
            contentTypeIdentifier: UTType.jpeg.identifier,
            importedAt: importedAt,
            plainByteCount: byteCount,
            encryptedByteCount: byteCount,
            blobName: blobName,
            kind: .photo,
            folderID: nil,
            deletedAt: nil,
            thumbnailBlobName: thumbnailBlobName,
            isFavorite: favorite ? true : nil,
            pendingCompressionChoice: pendingCompression ? .fullHD : nil,
            lastAccessedAt: lastAccessedAt,
            offloadedAt: offloadedAt,
            pinnedLocally: pinnedLocally ? true : nil
        )
    }

    private func localBodyExists(_ entry: VaultEntry, in root: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: root.appendingPathComponent("objects", isDirectory: true)
                .appendingPathComponent(entry.blobName).path
        )
    }

    func testCancelledOffloadPreservesLocalAndCloudCopies() async throws {
        let (local, cloud, cleanup) = try makeRoots()
        defer { try? FileManager.default.removeItem(at: cleanup) }
        let entry = entry(blobName: "cancelled.vaultblob", byteCount: 512, lastAccessedAt: nil)
        try writeBlob(entry.blobName, bytes: 512, in: local)
        try writeBlob(entry.blobName, bytes: 512, in: cloud)
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try VaultStorageReclaimService.offload(
                entries: [entry], folderURL: local, cloudRoot: cloud,
                retentionDays: 0, budgetByteCount: 0
            )
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled cleanup must stop before removing files")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertTrue(localBodyExists(entry, in: local))
        XCTAssertTrue(localBodyExists(entry, in: cloud))
    }

    func testOffloadRemovesBodyOnlyWhenTheMirrorCopyMatches() throws {
        let (local, cloud, cleanup) = try makeRoots()
        defer { try? FileManager.default.removeItem(at: cleanup) }

        let mirrored = entry(blobName: "mirrored.vaultblob", byteCount: 4_096, lastAccessedAt: Date().addingTimeInterval(-60 * day))
        let unmirrored = entry(blobName: "unmirrored.vaultblob", byteCount: 2_048, lastAccessedAt: Date().addingTimeInterval(-60 * day))
        let resized = entry(blobName: "resized.vaultblob", byteCount: 1_000, lastAccessedAt: Date().addingTimeInterval(-60 * day))
        for entry in [mirrored, unmirrored, resized] {
            try writeBlob(entry.blobName, bytes: Int(entry.encryptedByteCount), in: local)
        }
        try writeBlob(mirrored.blobName, bytes: 4_096, in: cloud)
        try writeBlob(resized.blobName, bytes: 999, in: cloud)

        let outcome = try VaultStorageReclaimService.offload(
            entries: [mirrored, unmirrored, resized],
            folderURL: local,
            cloudRoot: cloud,
            retentionDays: 30
        )

        XCTAssertEqual(outcome.offloadedEntryIDs, [mirrored.id])
        XCTAssertEqual(outcome.reclaimedByteCount, 4_096)
        XCTAssertFalse(localBodyExists(mirrored, in: local))
        XCTAssertTrue(localBodyExists(unmirrored, in: local))
        XCTAssertTrue(localBodyExists(resized, in: local))
        // Both the missing and the wrong-sized mirror copy stay deferred.
        XCTAssertEqual(outcome.deferredEntryCount, 2)
        XCTAssertTrue(localBodyExists(mirrored, in: cloud), "the mirror copy must survive the purge")
    }

    func testOffloadKeepsRecentlyUsedFavoritesAndQueuedCompression() throws {
        let (local, cloud, cleanup) = try makeRoots()
        defer { try? FileManager.default.removeItem(at: cleanup) }

        let recent = entry(blobName: "recent.vaultblob", byteCount: 512, lastAccessedAt: Date().addingTimeInterval(-day))
        let favorite = entry(blobName: "favorite.vaultblob", byteCount: 512, lastAccessedAt: Date().addingTimeInterval(-90 * day), favorite: true)
        let compressing = entry(blobName: "compressing.vaultblob", byteCount: 512, lastAccessedAt: Date().addingTimeInterval(-90 * day), pendingCompression: true)
        let entries = [recent, favorite, compressing]
        for entry in entries {
            try writeBlob(entry.blobName, bytes: 512, in: local)
            try writeBlob(entry.blobName, bytes: 512, in: cloud)
        }

        XCTAssertTrue(VaultStorageReclaimService.offloadCandidates(entries: entries, retentionDays: 30).isEmpty)

        let outcome = try VaultStorageReclaimService.offload(
            entries: entries,
            folderURL: local,
            cloudRoot: cloud,
            retentionDays: 30
        )
        XCTAssertTrue(outcome.offloadedEntryIDs.isEmpty)
        for entry in entries {
            XCTAssertTrue(localBodyExists(entry, in: local))
        }
    }

    func testImportDateIsTheFallbackAccessTime() throws {
        let (local, cloud, cleanup) = try makeRoots()
        defer { try? FileManager.default.removeItem(at: cleanup) }

        let neverOpened = entry(
            blobName: "never.vaultblob",
            byteCount: 256,
            lastAccessedAt: nil,
            importedAt: Date().addingTimeInterval(-45 * day)
        )
        try writeBlob(neverOpened.blobName, bytes: 256, in: local)
        try writeBlob(neverOpened.blobName, bytes: 256, in: cloud)

        XCTAssertEqual(
            VaultStorageReclaimService.offloadCandidates(entries: [neverOpened], retentionDays: 30).map(\.id),
            [neverOpened.id]
        )
        XCTAssertTrue(
            VaultStorageReclaimService.offloadCandidates(entries: [neverOpened], retentionDays: 90).isEmpty
        )
    }

    func testSummarySplitsLocalFromCloudOnlyBytes() throws {
        let (local, cloud, cleanup) = try makeRoots()
        defer { try? FileManager.default.removeItem(at: cleanup) }

        let onDevice = entry(blobName: "here.vaultblob", byteCount: 1_024, lastAccessedAt: Date().addingTimeInterval(-day))
        let inCloud = entry(blobName: "there.vaultblob", byteCount: 3_000, lastAccessedAt: Date().addingTimeInterval(-100 * day))
        try writeBlob(onDevice.blobName, bytes: 1_024, in: local)

        let summary = try XCTUnwrap(
            VaultStorageReclaimService.summary(entries: [onDevice, inCloud], folderURL: local)
        )
        XCTAssertEqual(summary.localEntryCount, 1)
        XCTAssertEqual(summary.localByteCount, 1_024)
        XCTAssertEqual(summary.cloudOnlyEntryCount, 1)
        XCTAssertEqual(summary.cloudOnlyByteCount, 3_000)
        XCTAssertFalse(localBodyExists(inCloud, in: cloud))
    }

    func testHealthReportTreatsAReclaimedBodyAsExpectedRatherThanMissing() throws {
        let (local, _, cleanup) = try makeRoots()
        defer { try? FileManager.default.removeItem(at: cleanup) }

        let offloaded = entry(
            blobName: "body.vaultblob",
            byteCount: 9_000,
            lastAccessedAt: Date().addingTimeInterval(-120 * day),
            thumbnailBlobName: "thumb.vaultblob",
            offloadedAt: Date()
        )
        try writeBlob("thumb.vaultblob", bytes: 300, in: local)

        let report = try VaultStore.healthReport(
            in: local,
            manifest: VaultManifest(version: 4, updatedAt: Date(), entries: [offloaded], folders: [])
        )
        XCTAssertTrue(report.isHealthy)
        XCTAssertEqual(report.cloudOnlyFileCount, 1)
        XCTAssertTrue(report.orphanedFileNames.isEmpty)
    }

    func testRetentionNeverKeepsEverythingWhenPickingForever() {
        XCTAssertNil(VaultCloudOffloadRetention.never.days)
        XCTAssertEqual(VaultCloudOffloadRetention.immediately.days, 0)
        XCTAssertEqual(VaultCloudOffloadRetention.sevenDays.days, 7)
        XCTAssertEqual(VaultCloudOffloadRetention.thirtyDays.days, 30)
        XCTAssertEqual(VaultCloudOffloadRetention.ninetyDays.days, 90)
        let freshDefaults = UserDefaults(suiteName: UUID().uuidString) ?? .standard
        XCTAssertEqual(VaultCloudOffloadRetention.current(defaults: freshDefaults), .immediately)
    }

    func testBudgetDropsTheLeastRecentlyUsedBodyEvenWhenRecentlyAccessed() throws {
        let (local, cloud, cleanup) = try makeRoots()
        defer { try? FileManager.default.removeItem(at: cleanup) }

        let oldest = entry(blobName: "oldest.vaultblob", byteCount: 600, lastAccessedAt: Date().addingTimeInterval(-20 * day))
        let middle = entry(blobName: "middle.vaultblob", byteCount: 600, lastAccessedAt: Date().addingTimeInterval(-5 * day))
        let newest = entry(blobName: "newest.vaultblob", byteCount: 600, lastAccessedAt: Date().addingTimeInterval(-1 * day))
        for entry in [oldest, middle, newest] {
            try writeBlob(entry.blobName, bytes: 600, in: local)
            try writeBlob(entry.blobName, bytes: 600, in: cloud)
        }

        let outcome = try VaultStorageReclaimService.offload(
            entries: [oldest, middle, newest],
            folderURL: local,
            cloudRoot: cloud,
            retentionDays: 30,
            budgetByteCount: 1_500
        )

        XCTAssertEqual(outcome.offloadedEntryIDs, [oldest.id])
        XCTAssertEqual(outcome.reclaimedByteCount, 600)
        XCTAssertFalse(localBodyExists(oldest, in: local))
        XCTAssertTrue(localBodyExists(middle, in: local))
        XCTAssertTrue(localBodyExists(newest, in: local))
    }

    func testPinnedBodiesSurviveRetentionAndBudgetPasses() throws {
        let (local, cloud, cleanup) = try makeRoots()
        defer { try? FileManager.default.removeItem(at: cleanup) }

        let pinned = entry(
            blobName: "pinned.vaultblob",
            byteCount: 900,
            lastAccessedAt: Date().addingTimeInterval(-90 * day),
            pinnedLocally: true
        )
        try writeBlob(pinned.blobName, bytes: 900, in: local)
        try writeBlob(pinned.blobName, bytes: 900, in: cloud)

        XCTAssertTrue(
            VaultStorageReclaimService.offloadCandidates(entries: [pinned], retentionDays: 7).isEmpty
        )
        let outcome = try VaultStorageReclaimService.offload(
            entries: [pinned],
            folderURL: local,
            cloudRoot: cloud,
            retentionDays: 7,
            budgetByteCount: 0
        )
        XCTAssertTrue(outcome.offloadedEntryIDs.isEmpty)
        XCTAssertTrue(localBodyExists(pinned, in: local))
    }
}
