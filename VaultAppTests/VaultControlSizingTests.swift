import XCTest
@testable import VaultApp

final class VaultControlSizingTests: XCTestCase {
    func testActionTargetsUseTheSharedFortyEightPointHeight() {
        XCTAssertEqual(VaultControlSizing.actionHeight, 48)
        XCTAssertEqual(VaultControlSizing.iconActionSize, 48)
    }

    func testVisibleActionLabelRemainsSmallerThanItsHitTarget() {
        XCTAssertLessThan(
            VaultControlSizing.compactActionLabelHeight,
            VaultControlSizing.actionHeight
        )
    }
}

@MainActor
final class VaultEntryTransferStateTests: XCTestCase {
    func testOperationCarriesCurrentItemAndProgressThroughCompletion() {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        let previewURL = URL(fileURLWithPath: "/tmp/current-photo.jpg")
        let operationID = state.log(
            "Importing Photos",
            detail: "Preparing",
            progress: 0,
            currentItemName: "Photo 1",
            systemImage: "photo",
            cancellation: {}
        )

        state.update(
            operationID,
            detail: "Encrypting item 2 of 4",
            progress: 0.5,
            currentItemName: "Photo 2",
            previewURL: previewURL
        )

        XCTAssertEqual(state.operations.count, 1)
        XCTAssertEqual(state.operations[0].detail, "Encrypting item 2 of 4")
        XCTAssertEqual(state.operations[0].progress, 0.5)
        XCTAssertEqual(state.operations[0].currentItemName, "Photo 2")
        XCTAssertEqual(state.operations[0].previewURL, previewURL)
        XCTAssertTrue(state.canCancel(operationID))

        state.complete(operationID, label: "Imported Photos")

        XCTAssertEqual(state.operations.count, 1)
        XCTAssertFalse(state.operations[0].isActive)
        XCTAssertEqual(state.operations[0].progress, 1)
        XCTAssertEqual(state.activeOperationCount, 0)
    }

    func testCancellationMarksTheSameOperationAndInvokesHandler() {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        var cancellationInvoked = false
        let operationID = state.log("Importing", cancellation: { cancellationInvoked = true })

        state.cancel(operationID)

        XCTAssertTrue(cancellationInvoked)
        XCTAssertTrue(state.isCancellationRequested(operationID))
        XCTAssertFalse(state.operations[0].isActive)
        XCTAssertTrue(state.operations[0].label.hasPrefix("Cancelled:"))
        XCTAssertEqual(state.activeOperationCount, 0)
    }

    func testProgressUpdatesCoalesceInsteadOfFiringPerByte() {
        let reporter = VaultProgressReporter(minimumInterval: 60)

        XCTAssertTrue(reporter.shouldReport())
        XCTAssertFalse(reporter.shouldReport())
        XCTAssertFalse(reporter.shouldReport())
    }

    func testCancelledDownloadKeepsItsProgressRowInsteadOfFailing() {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        let operationID = state.log(
            "Downloading: clip.mp4",
            progress: 0.25,
            cancellation: {}
        )

        state.update(operationID, progress: 0.5)
        XCTAssertEqual(state.operations[0].progress, 0.5)

        state.cancel(operationID)
        state.finishCancellation(operationID)

        XCTAssertFalse(state.operations[0].isError)
        XCTAssertFalse(state.operations[0].isActive)
        XCTAssertEqual(state.activeOperationCount, 0)
    }

    func testClearCompletedKeepsRunningOperations() {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        let runningID = state.log("Running", cancellation: {})
        let completedID = state.log("Finished")
        state.complete(completedID)

        state.clearCompleted()

        XCTAssertEqual(state.operations.map(\.id), [runningID])
        XCTAssertEqual(state.activeOperationCount, 1)
        XCTAssertTrue(state.canCancel(runningID))
    }

    func testCancellingKeyedOperationSuppressesTheNextForegroundPass() {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        let key = VaultViewModel.sharedInboxOperationKey
        let operationID = state.log("Importing shared items", key: key, cancellation: {})

        XCTAssertFalse(state.isSuppressed(key: key))

        state.cancel(operationID)

        XCTAssertTrue(state.isSuppressed(key: key))

        state.resumeAllSuppressed()

        XCTAssertFalse(state.isSuppressed(key: key))
    }

    func testCompletedKeyedOperationDoesNotSuppressLaterRuns() {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        let key = VaultViewModel.linkWorkOperationKey(UUID())
        let operationID = state.log("Resolving link", key: key, cancellation: {})

        state.complete(operationID, label: "Resolved")

        XCTAssertFalse(state.isSuppressed(key: key))
    }

    func testCancelAllCancelsEveryOwnedTask() async {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        let first = Task { try? await Task.sleep(for: .seconds(30)) }
        let second = Task { try? await Task.sleep(for: .seconds(30)) }
        state.log("First", key: "first", cancellation: { first.cancel() })
        state.log("Second", key: "second", cancellation: { second.cancel() })

        state.cancelAll()
        await Task.yield()

        XCTAssertTrue(first.isCancelled)
        XCTAssertTrue(second.isCancelled)
        XCTAssertEqual(state.activeOperationCount, 0)
        XCTAssertTrue(state.cancelledOperationKeys.isSuperset(of: ["first", "second"]))
    }

    func testCancelAllPausesViewDrivenArchivingWithNoLiveTask() {
        let defaults = Self.isolatedDefaults()
        let state = VaultEntryTransferState(defaults: defaults)

        // Nothing is running: per-cell archiving starts when a link scrolls
        // into view, so "Cancel All" has no handler to reach for.
        state.cancelAll()

        XCTAssertTrue(state.isSuppressed(key: VaultViewModel.socialLinkSweepOperationKey))
        XCTAssertTrue(
            VaultEntryTransferState(defaults: defaults)
                .isSuppressed(key: VaultViewModel.socialLinkSweepOperationKey)
        )
    }

    func testCancelledSharedInboxDoesNotStrandFutureShares() {
        let defaults = Self.isolatedDefaults()
        let key = VaultViewModel.sharedInboxOperationKey
        let state = VaultEntryTransferState(defaults: defaults)
        state.cancel(state.log("Importing shared items", key: key, cancellation: {}))

        XCTAssertTrue(state.isSuppressed(key: key))
        // Cancelling discards the pending items, so a relaunch must be free to
        // import anything shared afterwards.
        XCTAssertFalse(VaultEntryTransferState(defaults: defaults).isSuppressed(key: key))
    }

    func testCancelledSharedInboxCanClearItsSessionSuppression() {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        let key = VaultViewModel.sharedInboxOperationKey
        let operationID = state.log("Importing shared items", key: key, cancellation: {})

        state.cancel(operationID)
        state.clearSuppression(key: key)

        XCTAssertTrue(state.isCancellationRequested(operationID))
        XCTAssertFalse(state.isSuppressed(key: key))
    }

    func testSuppressionSurvivesRelaunch() {
        let defaults = Self.isolatedDefaults()
        let key = VaultViewModel.socialLinkSweepOperationKey
        let state = VaultEntryTransferState(defaults: defaults)
        state.cancel(state.log("Checking saved links", key: key, cancellation: {}))

        let relaunched = VaultEntryTransferState(defaults: defaults)

        XCTAssertTrue(relaunched.isSuppressed(key: key))

        relaunched.resumeAllSuppressed()

        XCTAssertFalse(VaultEntryTransferState(defaults: defaults).isSuppressed(key: key))
    }

    func testRunningOperationSurvivesHistoryLimitAndCanStillBeCancelled() {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        let key = VaultViewModel.linkWorkOperationKey(UUID())
        var didCancel = false
        let operationID = state.log("Archiving X post", key: key, cancellation: { didCancel = true })
        for index in 0..<60 { state.complete("Archived \(index)") }

        XCTAssertTrue(state.operations.contains { $0.id == operationID })

        state.cancel(operationID)

        XCTAssertTrue(didCancel)
        XCTAssertTrue(state.isSuppressed(key: key))
    }

    func testClearingNotificationsResetsBellStateWithoutAffectingNewWork() {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        let id = state.log("Importing Photos", progress: 0.4)
        state.fail(id, error: CocoaError(.fileReadUnknown))
        state.clearCompleted()
        XCTAssertTrue(state.operations.isEmpty)
        XCTAssertTrue(state.notificationGroups.isEmpty)
        XCTAssertEqual(state.activeOperationCount, 0)
        state.log("Importing Photos")
        XCTAssertEqual(state.activeOperationCount, 1)
    }

    func testRelatedImportsKeepProgressAndFailuresInOneGroup() {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        let first = state.log("Importing Photos", progress: 0)
        state.complete(first, label: "Photos saved")
        let second = state.log("Importing Photos", progress: 0.5)
        state.log("Cloud sync", progress: 0.1)
        let group = state.notificationGroups.first { $0.title == "Photo imports" }
        XCTAssertEqual(group?.operations.count, 2)
        XCTAssertEqual(group?.progress, 0.75)
        state.fail(second, error: CocoaError(.fileReadUnknown))
        XCTAssertEqual(state.notificationGroups.first { $0.title == "Photo imports" }?.failureCount, 1)
        XCTAssertEqual(state.activeOperationCount, 1)
        state.clearCompleted()
        XCTAssertEqual(state.notificationGroups.count, 1)
        XCTAssertEqual(state.notificationGroups.first?.title, "Cloud sync")
    }

    func testMediaCompressionTracksBatchTotalAndSummary() {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        let op1 = state.log("Compressing video1.mp4", batchTotal: 43)
        var group = state.notificationGroups.first { $0.title == "Media compression" }
        XCTAssertEqual(group?.totalCount, 43)
        XCTAssertEqual(group?.finishedCount, 0)
        XCTAssertTrue(group?.summary.contains("0 of 43 tasks finished") == true)

        state.complete(op1, label: "Compressed video1.mp4")
        let op2 = state.log("Compressing video2.mp4", batchTotal: 43)
        group = state.notificationGroups.first { $0.title == "Media compression" }
        XCTAssertEqual(group?.totalCount, 43)
        XCTAssertEqual(group?.finishedCount, 1)
        XCTAssertTrue(group?.summary.contains("1 of 43 tasks finished") == true)
        XCTAssertTrue(group?.summary.contains("1 completed") == true)

        state.complete(op2, label: "Compressed video2.mp4")
        group = state.notificationGroups.first { $0.title == "Media compression" }
        XCTAssertEqual(group?.finishedCount, 2)
        XCTAssertTrue(group?.summary.contains("2 of 43 tasks finished") == true)
    }

    func testBatchItemsTrackLifecycleAndMetadata() {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        let operationID = state.log("Importing Photos", progress: 0, cancellation: {})
        let first = VaultEntryTransferState.Operation.Item(id: UUID(), name: "IMG_0001.heic")
        let second = VaultEntryTransferState.Operation.Item(id: UUID(), name: "IMG_0002.heic")

        state.setItems(operationID, [first, second])
        state.updateItem(operationID, first.id, kind: "Photo", byteCount: 1_572_864, preview: .photoAsset("asset-1"))

        state.beginItem(operationID, first.id)
        XCTAssertEqual(state.operations[0].items[0].state, .running)
        XCTAssertEqual(state.operations[0].items[1].state, .queued)

        state.finishItem(operationID, first.id, state: .completed)
        state.finishItem(operationID, second.id, state: .failed)

        let items = state.operations[0].items
        XCTAssertEqual(items[0].state, .completed)
        XCTAssertEqual(items[0].byteCount, 1_572_864)
        XCTAssertTrue(items[0].statusSummary.hasPrefix("Photo · "))
        XCTAssertTrue(items[0].statusSummary.contains("MB"))
        XCTAssertEqual(items[1].state, .failed)
    }

    func testCancelItemOnlyMarksTheTargetItem() {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        let operationID = state.log("Importing Photos", progress: 0, cancellation: {})
        let first = VaultEntryTransferState.Operation.Item(id: UUID(), name: "IMG_0001.heic")
        let second = VaultEntryTransferState.Operation.Item(id: UUID(), name: "IMG_0002.heic")
        state.setItems(operationID, [first, second])
        var cancelledID: UUID?
        state.setItemCancellation(operationID, first.id) { cancelledID = first.id }
        state.setItemCancellation(operationID, second.id) {}

        XCTAssertTrue(state.canCancelItem(operationID, first.id))
        state.cancelItem(operationID, first.id)

        XCTAssertEqual(cancelledID, first.id)
        XCTAssertEqual(state.operations[0].items[0].state, .cancelled)
        XCTAssertEqual(state.operations[0].items[1].state, .queued)
        XCTAssertFalse(state.canCancelItem(operationID, first.id))
        XCTAssertTrue(state.canCancelItem(operationID, second.id))
        XCTAssertTrue(state.operations[0].isActive)
    }

    func testCancellingOperationCascadesToPendingItems() {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        let operationID = state.log("Importing Photos", progress: 0, cancellation: {})
        let done = VaultEntryTransferState.Operation.Item(id: UUID(), name: "done.heic")
        let running = VaultEntryTransferState.Operation.Item(id: UUID(), name: "running.heic")
        let queued = VaultEntryTransferState.Operation.Item(id: UUID(), name: "queued.heic")
        state.setItems(operationID, [done, running, queued])
        state.finishItem(operationID, done.id, state: .completed)
        state.beginItem(operationID, running.id)

        state.cancel(operationID)

        let items = state.operations[0].items
        XCTAssertEqual(items[0].state, .completed)
        XCTAssertEqual(items[1].state, .cancelled)
        XCTAssertEqual(items[2].state, .cancelled)
        XCTAssertFalse(state.canCancelItem(operationID, queued.id))
    }

    func testItemCancellationHandlerOnlyAppliesToQueuedItemsOnLiveOperations() {
        let state = VaultEntryTransferState(defaults: Self.isolatedDefaults())
        let operationID = state.log("Importing Photos", progress: 0, cancellation: {})
        let item = VaultEntryTransferState.Operation.Item(id: UUID(), name: "IMG_0001.heic")
        state.setItems(operationID, [item])
        state.beginItem(operationID, item.id)

        var cancelled = false
        state.setItemCancellation(operationID, item.id) { cancelled = true }

        XCTAssertFalse(cancelled)
        XCTAssertFalse(state.canCancelItem(operationID, item.id))
    }

    func testExpiredLinkRetryDeadlinesAreDropped() {
        let defaults = Self.isolatedDefaults()
        let expired = UUID()
        let pending = UUID()
        let now = Date()
        defaults.set(
            [
                expired.uuidString: now.addingTimeInterval(-60).timeIntervalSince1970,
                pending.uuidString: now.addingTimeInterval(600).timeIntervalSince1970,
            ],
            forKey: VaultViewModel.linkRetryScheduleDefaultsKey
        )

        let schedule = VaultViewModel.loadLinkMetadataRetrySchedule(defaults: defaults, now: now)

        XCTAssertNil(schedule[expired])
        XCTAssertNotNil(schedule[pending])
    }

    static func isolatedDefaults() -> UserDefaults {
        let suite = "test.\(UUID().uuidString)"
        UserDefaults().removePersistentDomain(forName: suite)
        return UserDefaults(suiteName: suite)!
    }
}

@MainActor
final class VaultOperationNamingTests: XCTestCase {
    func testSocialPostURLBecomesAccountAndIdentifier() {
        let url = URL(string: "https://x.com/someaccount/status/1234567890")!
        XCTAssertEqual(
            VaultViewModel.linkPathDescriptor(for: url),
            "x.com/someaccount/1234567890"
        )
    }

    func testProfileURLKeepsTheAccountName() {
        let url = URL(string: "https://www.x.com/someaccount")!
        XCTAssertEqual(VaultViewModel.linkPathDescriptor(for: url), "x.com/someaccount")
    }

    func testBareHostHasNoDescriptor() {
        let url = URL(string: "https://x.com")!
        XCTAssertNil(VaultViewModel.linkPathDescriptor(for: url))
    }

    func testSharedItemPrefersSourceURLOverHostOnlyName() {
        let metadata = SharedInboxMetadata(
            id: UUID(),
            originalName: "x.com",
            contentTypeIdentifier: "public.url",
            createdAt: Date(),
            sourceURL: "https://x.com/someaccount/status/987"
        )
        XCTAssertEqual(
            VaultViewModel.operationDisplayName(for: metadata),
            "x.com/someaccount/987"
        )
    }

    func testSharedItemFallsBackToOriginalNameWithoutSourceURL() {
        let metadata = SharedInboxMetadata(
            id: UUID(),
            originalName: "vacation.jpg",
            contentTypeIdentifier: "public.jpeg",
            createdAt: Date()
        )
        XCTAssertEqual(VaultViewModel.operationDisplayName(for: metadata), "vacation.jpg")
    }

    func testSharedURLUsesAnImmediateLinkPayload() throws {
        let url = URL(string: "https://www.instagram.com/p/ABC123/")!
        let metadata = SharedInboxMetadata(
            id: UUID(),
            originalName: "instagram.com",
            contentTypeIdentifier: "public.url",
            createdAt: Date(timeIntervalSince1970: 123),
            sourceURL: url.absoluteString,
            sourceApplication: "Instagram"
        )

        let payload = VaultViewModel.immediateLinkPayload(for: url, metadata: metadata)

        XCTAssertEqual(payload.kind, .link)
        XCTAssertEqual(payload.contentType, .url)
        XCTAssertEqual(payload.data, Data(url.absoluteString.utf8))
        XCTAssertEqual(payload.sourceURL, url.absoluteString)
        XCTAssertEqual(payload.capturedAt, metadata.createdAt)
        XCTAssertEqual(payload.sourceApplication, "Instagram")
    }

    func testOperationErrorsReadAsSentencesNotURLErrorCodes() {
        let unreachable = VaultOperationError.linkUnreachable("X").localizedDescription
        XCTAssertFalse(unreachable.contains("NSURLErrorDomain"))
        XCTAssertTrue(unreachable.contains("X"))

        let importFailure = VaultOperationError.importFailed(count: 3).localizedDescription
        XCTAssertTrue(importFailure.contains("3"))
    }
}

@MainActor
final class VaultImportOrderingTests: XCTestCase {
    func testPendingFoldersAreCarriedOntoALiveManifest() {
        let live = VaultFolder(id: UUID(), name: "Input", createdAt: Date())
        let staged = VaultFolder(id: UUID(), name: "X", createdAt: Date())

        let merged = VaultViewModel.mergingFolders(into: [live], pending: [live, staged])

        XCTAssertEqual(merged.count, 2)
        XCTAssertTrue(merged.contains { $0.id == staged.id })
    }

    func testMergingFoldersDoesNotDuplicateExistingEntries() {
        let shared = VaultFolder(id: UUID(), name: "Input", createdAt: Date())

        let merged = VaultViewModel.mergingFolders(into: [shared], pending: [shared])

        XCTAssertEqual(merged.map(\.id), [shared.id])
    }
}

final class VaultShareInboxCancellationTests: XCTestCase {
    func testDiscardPendingItemsReplacesInboxWithAnEmptyDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultShareInboxCancellation-\(UUID().uuidString)", isDirectory: true)
        let inbox = root.appendingPathComponent("ShareInbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let firstID = UUID().uuidString
        let secondID = UUID().uuidString
        try Data("first".utf8).write(to: inbox.appendingPathComponent("\(firstID).data"))
        try Data("{}".utf8).write(to: inbox.appendingPathComponent("\(firstID).json"))
        try Data("second".utf8).write(to: inbox.appendingPathComponent("\(secondID).data"))

        let discardedCount = try VaultShareInbox.discardPendingItems(in: inbox)

        XCTAssertEqual(discardedCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: inbox.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: inbox.path).isEmpty)
        XCTAssertFalse(
            try FileManager.default.contentsOfDirectory(atPath: root.path)
                .contains { $0.hasPrefix("ShareInbox-Discarded-") }
        )
    }
}

final class VaultSelectionRangeTests: XCTestCase {
    func testRangeReversesAndPreservesEarlierSelections() {
        let ids = (0..<6).map { _ in UUID() }
        let range = VaultSelectionRange(order: ids, anchor: ids[2], original: [ids[5]])
        XCTAssertEqual(range.selection(through: ids[4]), Set([ids[2], ids[3], ids[4], ids[5]]))
        XCTAssertEqual(range.selection(through: ids[2]), Set([ids[2], ids[5]]))
        XCTAssertEqual(range.selection(through: ids[0]), Set([ids[0], ids[1], ids[2], ids[5]]))
    }

    func testSelectedAnchorDeselectsRangeAndRestoresOnRetreat() {
        let ids = (0..<6).map { _ in UUID() }
        let range = VaultSelectionRange(order: ids, anchor: ids[1], original: Set(ids))
        XCTAssertEqual(range.selection(through: ids[4]), Set([ids[0], ids[5]]))
        XCTAssertEqual(range.selection(through: ids[2]), Set([ids[0], ids[3], ids[4], ids[5]]))
        XCTAssertEqual(range.selection(through: UUID()), Set(ids))
    }
}
