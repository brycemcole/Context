import Foundation

@MainActor
final class VaultCloudDownloadProgress {
    private let query = NSMetadataQuery()
    private let continuation: AsyncStream<Double?>.Continuation
    private var observers: [NSObjectProtocol] = []

    /// Emits the download fraction each time iCloud reports a change, so
    /// callers redraw on real updates instead of guessing on a timer.
    let updates: AsyncStream<Double?>

    init(url: URL) {
        let (stream, continuation) = AsyncStream.makeStream(of: Double?.self, bufferingPolicy: .bufferingNewest(1))
        updates = stream
        self.continuation = continuation
        query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope, NSMetadataQueryUbiquitousDataScope]
        query.searchItems = [url]
        query.predicate = NSPredicate(format: "%K == %@", NSMetadataItemFSNameKey, url.lastPathComponent)
        query.valueListAttributes = [
            NSMetadataUbiquitousItemPercentDownloadedKey,
            NSMetadataUbiquitousItemIsDownloadingKey
        ]
        query.notificationBatchingInterval = 0.25
        for name in [NSNotification.Name.NSMetadataQueryDidStartGathering,
                     .NSMetadataQueryGatheringProgress,
                     .NSMetadataQueryDidUpdate,
                     .NSMetadataQueryDidFinishGathering] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: query, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.emit() }
            })
        }
        query.start()
    }

    func stop() {
        query.stop()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        continuation.finish()
    }

    private func emit() {
        continuation.yield(snapshot().fraction)
    }

    func snapshot() -> (fraction: Double?, isDownloading: Bool) {
        query.disableUpdates()
        defer { query.enableUpdates() }
        guard let item = query.results.first as? NSMetadataItem else { return (nil, false) }
        let percent = item.value(forAttribute: NSMetadataUbiquitousItemPercentDownloadedKey) as? NSNumber
        let downloading = item.value(forAttribute: NSMetadataUbiquitousItemIsDownloadingKey) as? NSNumber
        let fraction = percent.flatMap { value -> Double? in
            guard value.doubleValue.isFinite else { return nil }
            return min(1, max(0, value.doubleValue / 100))
        }
        return (fraction, downloading?.boolValue == true)
    }
}

/// Mirrors the local encrypted vault into iCloud without putting iCloud on
/// the import critical path. The local directory remains the source of truth
/// while an operation is in progress; the cloud copy is only a later backup
/// and cross-device handoff.
enum VaultSyncService {
    enum SyncError: LocalizedError {
        case cloudFileUnavailable(String)
        case incompleteCloudCopy(String)
        case missingCloudFile(String)

        var errorDescription: String? {
            switch self {
            case .cloudFileUnavailable(let name):
                return "iCloud has not finished providing \(name). Try again when the connection is stable."
            case .incompleteCloudCopy(let name):
                return "The iCloud copy of \(name) was incomplete. Try again when the connection is stable."
            case .missingCloudFile:
                return "This file is not available in the iCloud mirror. Open Context on the device that imported it and let it finish syncing, then try again."
            }
        }
    }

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
    /// Bound on how long one evicted iCloud file may take to materialize
    /// before a hydrate pass reports it as unavailable.
    private static let cloudMaterializationTimeout: TimeInterval = 300
    /// Previews are asked for constantly while the reader scrolls, so they only
    /// wait a moment for iCloud before the cell falls back to retrying later.
    private static let cloudPreviewMaterializationTimeout: TimeInterval = 4
    private static let cloudMaterializationPollInterval: TimeInterval = 0.25
    /// iCloud file-provider calls can block their thread for seconds, or
    /// indefinitely when the daemon stalls. Swift's cooperative pool never
    /// grows past the core count, so a few stuck hydrations there starved every
    /// thumbnail decode until relaunch. GCD adds threads around blocked ones.
    private static let fileProviderQueue = DispatchQueue(
        label: "vault.file-provider",
        qos: .utility,
        attributes: .concurrent
    )

    /// Status calls give up after this long so a stalled daemon surfaces as an
    /// error instead of holding the single foreground download slot forever.
    private static let fileProviderCallTimeout: TimeInterval = 45

    private final class FileProviderCall<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var outcome: Result<T, Error>?

        func install(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock()
            if let outcome {
                lock.unlock()
                continuation.resume(with: outcome)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }

        func finish(_ result: Result<T, Error>) {
            lock.lock()
            guard outcome == nil else { lock.unlock(); return }
            outcome = result
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(with: result)
        }
    }

    /// Runs blocking file-provider work off the cooperative pool. Cancellation
    /// and `timeout` return to the caller immediately even if the underlying
    /// call never comes back, so a hung hydration cannot keep its slot.
    static func onFileProviderQueue<T: Sendable>(
        timeout: TimeInterval? = fileProviderCallTimeout,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let call = FileProviderCall<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                call.install(continuation)
                fileProviderQueue.async { call.finish(Result { try work() }) }
                if let timeout {
                    fileProviderQueue.asyncAfter(deadline: .now() + timeout) {
                        call.finish(.failure(SyncError.cloudFileUnavailable("iCloud did not respond")))
                    }
                }
            }
        } onCancel: {
            call.finish(.failure(CancellationError()))
        }
    }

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
        cloudRoot: URL,
        includesThumbnails: Bool = true,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> SyncResult {
        var names = Set<String>()
        var knownByteCounts: [String: Int64] = [:]
        for entry in entries where !entry.ephemeralDuplicate {
            names.insert(entry.blobName)
            // The encrypted manifest records the exact size of a body, which
            // stays authoritative even when iCloud only reports a dataless
            // placeholder for the mirror copy.
            if entry.encryptedByteCount > 0 {
                knownByteCounts[entry.blobName] = entry.encryptedByteCount
            }
            if includesThumbnails, let thumbnailBlobName = entry.thumbnailBlobName {
                names.insert(thumbnailBlobName)
            }
        }
        let result = try await hydrateBlobNames(
            names,
            knownByteCounts: knownByteCounts,
            localRoot: localRoot,
            cloudRoot: cloudRoot,
            onProgress: onProgress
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
    ) async throws -> Bool {
        guard !entry.ephemeralDuplicate, let thumbnailBlobName = entry.thumbnailBlobName else {
            return false
        }
        let result = try await hydrateBlobNames(
            [thumbnailBlobName],
            localRoot: localRoot,
            cloudRoot: cloudRoot,
            materializationTimeout: cloudPreviewMaterializationTimeout
        )
        // Every visible cell lands here. The completion check enumerates the
        // whole objects directory, so thumbnail callers share one check per
        // interval; body hydrations still check on every call.
        if shouldCheckRestoreAfterThumbnail() {
            try finishRestoreIfComplete(allEntries: allEntries, localRoot: localRoot)
        }
        return result.copiedFileCount > 0
            || FileManager.default.fileExists(
                atPath: localRoot
                    .appendingPathComponent(objectsDirectoryName, isDirectory: true)
                    .appendingPathComponent(thumbnailBlobName)
                    .path
            )
    }

    static func cancelCloudDownloads(for entries: [VaultEntry], cloudRoot: URL) {
        let objects = cloudRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true)
        for entry in entries where !entry.ephemeralDuplicate && entry.pinnedLocally != true {
            // Only bodies are worth abandoning. Thumbnails are tiny and are what
            // the grid is waiting on; evicting them mid-download left every
            // revealed hidden folder blank after a folder switch.
            let url = objects.appendingPathComponent(entry.blobName)
            let values = try? url.resourceValues(forKeys: [
                .isUbiquitousItemKey,
                .ubiquitousItemIsDownloadingKey
            ])
            guard values?.isUbiquitousItem == true,
                  values?.ubiquitousItemIsDownloading == true else { continue }
            try? FileManager.default.evictUbiquitousItem(at: url)
        }
    }

    /// Copies local encrypted files to the iCloud mirror. Objects are copied
    /// before the encrypted manifest so a remote reader never sees a new
    /// manifest before its referenced blobs have at least been handed to
    /// iCloud's file provider.
    ///
    /// `retainedBlobNames` is the authoritative set of blobs an up-to-date
    /// mirror should contain, taken from the unlocked manifest. Pass `nil`
    /// when the manifest is not available; the mirror is then only added to,
    /// never pruned.
    static func synchronize(
        localRoot: URL,
        cloudRoot: URL,
        retainedBlobNames: Set<String>? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) throws -> SyncResult {
        guard VaultStore.vaultExists(in: localRoot) else {
            throw VaultError.missingVault
        }
        try FileManager.default.createDirectory(at: cloudRoot, withIntermediateDirectories: true)
        return try copyVault(
            from: localRoot,
            to: cloudRoot,
            retainedBlobNames: retainedBlobNames,
            onProgress: onProgress
        )
    }

    /// The blob names an up-to-date mirror should hold. Trashed entries keep
    /// their bodies in the local trash directory and pending duplicates keep
    /// theirs in the staging directory, so neither belongs in the mirror.
    static func mirrorBlobNames(for entries: [VaultEntry]) -> Set<String> {
        Set(
            entries
                .filter { $0.deletedAt == nil && !$0.ephemeralDuplicate }
                .flatMap(associatedBlobNames(for:))
        )
    }

    static func isCloudRestorePending(localRoot: URL) -> Bool {
        FileManager.default.fileExists(atPath: localRoot.appendingPathComponent(restoreMarkerName).path)
    }

    /// Bytes in the mirror that no retained entry references. These accumulate
    /// when a device deletes an item while another mirror-writing device is
    /// mid-restore, or when an older build pruned against a partially
    /// hydrated local objects directory.
    static func strandedMirrorBytes(cloudRoot: URL, retainedBlobNames: Set<String>) -> (fileCount: Int, byteCount: Int64) {
        var count = 0
        var bytes: Int64 = 0
        for url in mirrorObjectURLs(cloudRoot: cloudRoot, retainedBlobNames: retainedBlobNames) {
            count += 1
            bytes += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return (count, bytes)
    }

    /// Deletes mirror objects no retained entry references. Local storage and
    /// the local trash are untouched, so a trashed item stays restorable.
    @discardableResult
    static func pruneStrandedMirrorObjects(cloudRoot: URL, retainedBlobNames: Set<String>) throws -> SyncResult {
        var removed = 0
        var bytes: Int64 = 0
        for url in mirrorObjectURLs(cloudRoot: cloudRoot, retainedBlobNames: retainedBlobNames) {
            let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            guard (try? FileManager.default.removeItem(at: url)) != nil else { continue }
            removed += 1
            bytes += size
        }
        return SyncResult(copiedFileCount: 0, removedFileCount: removed, copiedByteCount: bytes)
    }

    private static func mirrorObjectURLs(cloudRoot: URL, retainedBlobNames: Set<String>) -> [URL] {
        let objects = cloudRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true)
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: objects,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls.filter { url in
            url.lastPathComponent.hasSuffix(".vaultblob") && !retainedBlobNames.contains(url.lastPathComponent)
        }
    }

    private static func hydrateBlobNames(
        _ names: Set<String>,
        knownByteCounts: [String: Int64] = [:],
        localRoot: URL,
        cloudRoot: URL,
        materializationTimeout: TimeInterval = cloudMaterializationTimeout,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> SyncResult {
        let sourceObjects = cloudRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true)
        let destinationObjects = localRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: destinationObjects, withIntermediateDirectories: true)

        let sortedNames = names.sorted()
        var copiedFiles = 0
        var copiedBytes: Int64 = 0
        var resolvedCount = 0
        let totalCount = max(1, sortedNames.count)
        func reportResolved() {
            resolvedCount += 1
            onProgress?(Double(resolvedCount) / Double(totalCount))
        }

        // Kick off every needed download before waiting on the first one:
        // startDownloadingUbiquitousItem is only a request, and the file
        // provider fetches in parallel, so asking up front keeps blob N's
        // transfer from waiting behind blob N-1's full materialize-and-copy
        // cycle.
        struct PendingBlob {
            let name: String
            let source: URL
            let destination: URL
            let knownBytes: Int64
            let isPlaceholder: Bool
        }
        var pending: [PendingBlob] = []
        for name in sortedNames {
            try Task.checkCancellation()
            let source = sourceObjects.appendingPathComponent(name)
            let destination = destinationObjects.appendingPathComponent(name)
            let knownBytes = knownByteCounts[name] ?? 0
            let isPlaceholder: Bool? = try await onFileProviderQueue {
                // A complete local copy needs neither cloud bytes nor a cloud wait.
                // Leaving this check first is what keeps previews appearing while a
                // heavy body download owns the file provider.
                let expectedBytes = knownBytes > 0 ? knownBytes : byteCount(at: source)
                if isComplete(destination, comparedTo: expectedBytes) { return nil }

                guard FileManager.default.fileExists(atPath: source.path) || hasCloudPlaceholder(at: source) else {
                    throw SyncError.missingCloudFile(name)
                }
                let isPlaceholder = try cloudDownloadIsPending(at: source)
                if isPlaceholder {
                    try FileManager.default.startDownloadingUbiquitousItem(at: source)
                }
                return isPlaceholder
            }
            guard let isPlaceholder else {
                reportResolved()
                continue
            }
            pending.append(PendingBlob(
                name: name,
                source: source,
                destination: destination,
                knownBytes: knownBytes,
                isPlaceholder: isPlaceholder
            ))
        }

        for blob in pending {
            defer { reportResolved() }
            try Task.checkCancellation()
            // The local copy is missing or short, so the real bytes are needed.
            // iCloud hands back a dataless placeholder for an evicted file and
            // materializes it far more slowly than it accepts the request while
            // another download is saturating the file provider. Copying at that
            // moment produced empty mirror entries that then passed for usable
            // local bodies, so compression encoded nothing and thumbnails never
            // decrypted.
            try await waitForCloudMaterialization(
                at: blob.source,
                isPlaceholder: blob.isPlaceholder,
                timeout: materializationTimeout
            )
            let outcome = try await onFileProviderQueue(timeout: nil) { () -> (copied: Bool, bytes: Int64) in
                let materializedBytes = blob.knownBytes > 0 ? blob.knownBytes : byteCount(at: blob.source)
                if isComplete(blob.destination, comparedTo: materializedBytes) { return (false, materializedBytes) }

                let didCopy = try copyIfChanged(from: blob.source, to: blob.destination)
                guard isComplete(blob.destination, comparedTo: materializedBytes) else {
                    try? FileManager.default.removeItem(at: blob.destination)
                    throw SyncError.incompleteCloudCopy(blob.name)
                }
                return (didCopy, materializedBytes)
            }
            if outcome.copied {
                copiedFiles += 1
                copiedBytes += outcome.bytes
            }
        }
        return SyncResult(copiedFileCount: copiedFiles, removedFileCount: 0, copiedByteCount: copiedBytes)
    }

    /// A mirror file is only usable when it holds every expected byte. When the
    /// expected size is unknown, any non-empty copy counts: the local copy is
    /// then the only evidence available, and it was written by a path that
    /// verified its bytes first. An empty copy left by an interrupted iCloud
    /// fetch is always treated as missing so a later pass repairs it.
    private static func isComplete(_ url: URL, comparedTo expectedBytes: Int64) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let size = byteCount(at: url)
        guard expectedBytes > 0 else { return size > 0 }
        return size == expectedBytes
    }

    private static func byteCount(at url: URL) -> Int64 {
        // Attribute lookup instead of a cached URL resource value: the same URL
        // can be inspected before and after a copy, and a stale file size would
        // make a completed copy look truncated.
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func hasCloudPlaceholder(at url: URL) -> Bool {
        let placeholder = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).icloud")
        return FileManager.default.fileExists(atPath: placeholder.path)
    }

    /// Thumbnails for a restored library live in iCloud until needed, and a
    /// dataless copy takes seconds to materialize. Requesting them only when
    /// a cell appears meant a scrolling user always outran the download, so
    /// callers ask for the derivatives just ahead of the viewport. Evicted
    /// copies are only requested; bytes that already arrived are copied into
    /// the local mirror so the visible cell decrypts without touching iCloud.
    static func prefetchThumbnails(
        _ names: [String],
        localRoot: URL,
        cloudRoot: URL,
        isCancelled: () -> Bool = { false }
    ) {
        let sourceObjects = cloudRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true)
        let destinationObjects = localRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true)
        for name in names {
            guard !isCancelled() else { return }
            let destination = destinationObjects.appendingPathComponent(name)
            if isComplete(destination, comparedTo: 0) { continue }
            let source = sourceObjects.appendingPathComponent(name)
            guard let isPending = try? cloudDownloadIsPending(at: source) else { continue }
            if isPending {
                try? FileManager.default.startDownloadingUbiquitousItem(at: source)
                continue
            }
            let expectedBytes = byteCount(at: source)
            guard expectedBytes > 0 else { continue }
            _ = try? copyIfChanged(from: source, to: destination)
            if !isComplete(destination, comparedTo: expectedBytes) {
                try? FileManager.default.removeItem(at: destination)
            }
        }
    }

    static func cloudDownloadIsPending(at url: URL) throws -> Bool {
        if !FileManager.default.fileExists(atPath: url.path) {
            guard hasCloudPlaceholder(at: url) else {
                throw SyncError.missingCloudFile(url.lastPathComponent)
            }
            return true
        }
        var freshURL = url
        freshURL.removeAllCachedResourceValues()
        let values = try freshURL.resourceValues(forKeys: [
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemDownloadingErrorKey
        ])
        guard values.isUbiquitousItem == true,
              values.ubiquitousItemDownloadingStatus == .notDownloaded else { return false }
        if let error = values.ubiquitousItemDownloadingError { throw error }
        return true
    }

    /// The file provider only requests the bytes when asked; reading the file
    /// before its download status settles is what produced placeholder copies,
    /// so wait for the bytes before the source is read. The wait suspends
    /// rather than sleeps so it never pins a cooperative thread.
    static func waitForCloudMaterialization(
        at url: URL,
        isPlaceholder: Bool,
        timeout: TimeInterval,
        isPending: @escaping @Sendable (URL) throws -> Bool = cloudDownloadIsPending
    ) async throws {
        guard isPlaceholder else { return }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))
        while true {
            try Task.checkCancellation()
            if try await !onFileProviderQueue({ try isPending(url) }) { return }
            guard clock.now < deadline else {
                throw SyncError.cloudFileUnavailable(url.lastPathComponent)
            }
            try await Task.sleep(for: .seconds(cloudMaterializationPollInterval))
        }
    }

    private static let restoreCheckLock = NSLock()
    nonisolated(unsafe) private static var lastThumbnailRestoreCheck = Date.distantPast

    private static func shouldCheckRestoreAfterThumbnail() -> Bool {
        restoreCheckLock.lock()
        defer { restoreCheckLock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(lastThumbnailRestoreCheck) >= 5 else { return false }
        lastThumbnailRestoreCheck = now
        return true
    }

    private static func finishRestoreIfComplete(allEntries: [VaultEntry], localRoot: URL) throws {
        let marker = localRoot.appendingPathComponent(restoreMarkerName)
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        let objects = localRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true)
        let expectedNames = Set(
            allEntries
                .filter { !$0.ephemeralDuplicate && $0.deletedAt == nil }
                .flatMap { entry -> [String] in
                    // A body that was reclaimed locally is covered by the
                    // mirror already, so waiting for it to come back would
                    // leave the restore marker in place forever.
                    guard !entry.offloadedToCloud else { return [] }
                    return associatedBlobNames(for: entry)
                }
        )
        // One enumeration with prefetched sizes instead of one stat syscall
        // per expected blob: this check runs from every visible thumbnail
        // cell while a restore marker exists.
        let storedURLs = (try? FileManager.default.contentsOfDirectory(
            at: objects,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        var completeNames = Set<String>()
        completeNames.reserveCapacity(storedURLs.count)
        for url in storedURLs
        where ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0 {
            completeNames.insert(url.lastPathComponent)
        }
        guard expectedNames.isSubset(of: completeNames) else { return }
        try FileManager.default.removeItem(at: marker)
    }

    private static func associatedBlobNames(for entry: VaultEntry) -> [String] {
        [entry.blobName] + (entry.thumbnailBlobName.map { [$0] } ?? [])
    }

    private static func copyVault(
        from sourceRoot: URL,
        to destinationRoot: URL,
        retainedBlobNames: Set<String>?,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) throws -> SyncResult {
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
        var completedUnits = 0
        var totalUnits = 3

        func reportProgress() {
            completedUnits += 1
            onProgress?(min(1, Double(completedUnits) / Double(max(1, totalUnits))))
        }

        let sourceObjects = sourceRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true)
        let destinationObjects = destinationRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: destinationObjects, withIntermediateDirectories: true)

        if FileManager.default.fileExists(atPath: sourceObjects.path) {
            let sourceFiles = try FileManager.default.contentsOfDirectory(
                at: sourceObjects,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ).filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            totalUnits += sourceFiles.count

            for sourceFile in sourceFiles {
                // A blob the manifest no longer retains must not be re-uploaded
                // by a device that still has a stale local copy.
                if let retainedBlobNames,
                   sourceFile.lastPathComponent.hasSuffix(".vaultblob"),
                   !retainedBlobNames.contains(sourceFile.lastPathComponent) {
                    continue
                }
                let destinationFile = destinationObjects.appendingPathComponent(sourceFile.lastPathComponent)
                let copied = try copyIfChanged(from: sourceFile, to: destinationFile)
                if copied {
                    copiedFiles += 1
                    copiedBytes += Int64((try? sourceFile.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
                reportProgress()
            }

            // Pruning is driven by the manifest, not by which bodies happen to
            // be materialized locally. On a partially hydrated device the local
            // objects directory is a subset of the library, so using it as the
            // retention set would delete cloud bodies the vault still needs.
            if let retainedBlobNames {
                let destinationFiles = try FileManager.default.contentsOfDirectory(
                    at: destinationObjects,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )
                for destinationFile in destinationFiles
                    where (try? destinationFile.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                    && destinationFile.lastPathComponent.hasSuffix(".vaultblob")
                    && !retainedBlobNames.contains(destinationFile.lastPathComponent) {
                    orphanedDestinationFiles.append(destinationFile)
                }
            }
        }

        // A pending journal is intentionally copied before the final manifest.
        // VaultStore can use it to recover an interrupted local commit.
        let sourceJournal = sourceRoot.appendingPathComponent(manifestJournalName)
        let destinationJournalURL = destinationRoot.appendingPathComponent(manifestJournalName)
        if FileManager.default.fileExists(atPath: sourceJournal.path) {
            if try copyIfChanged(from: sourceJournal, to: destinationJournalURL) {
                copiedFiles += 1
                copiedBytes += Int64((try? sourceJournal.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        } else if FileManager.default.fileExists(atPath: destinationJournalURL.path) {
            // The local commit finished, so its journal is gone. A journal left
            // behind in the mirror is replayed by every reader and silently
            // resurrects entries that have since been deleted.
            try FileManager.default.removeItem(at: destinationJournalURL)
            removedFiles += 1
        }
        reportProgress()

        if try retiredPINConfigWins(over: sourceConfig, retired: destinationConfig) {
            // Another device retired the PIN. A stale config here must adopt
            // that one, never push its PIN-wrapped key back into the mirror.
            _ = try copyIfChanged(from: destinationConfig, to: sourceConfig)
        } else if try copyIfChanged(from: sourceConfig, to: destinationConfig) {
            copiedFiles += 1
            copiedBytes += Int64((try? sourceConfig.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        reportProgress()

        let sourceManifest = sourceRoot.appendingPathComponent(manifestFileName)
        let destinationManifest = destinationRoot.appendingPathComponent(manifestFileName)
        if try copyIfChanged(from: sourceManifest, to: destinationManifest) {
            copiedFiles += 1
            copiedBytes += Int64((try? sourceManifest.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        reportProgress()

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
        do {
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            // A file provider (iCloud Drive) can materialize the destination
            // between the removal above and this move. Remove what appeared
            // and retry once instead of surfacing a "same name" failure.
            try FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
        return true
    }

    private static func vaultID(at configURL: URL) throws -> UUID? {
        try config(at: configURL).vaultId
    }

    private static func config(at configURL: URL) throws -> VaultConfig {
        let data = try Data(contentsOf: configURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(VaultConfig.self, from: data)
    }

    static func retiredPINConfigWins(over candidateURL: URL, retired retiredURL: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: retiredURL.path),
              FileManager.default.fileExists(atPath: candidateURL.path) else { return false }
        let retired = try config(at: retiredURL)
        let candidate = try config(at: candidateURL)
        return retired.wrappedMasterKeyBase64 == nil
            && retired.recoveryWrappedMasterKeyBase64 != nil
            && candidate.wrappedMasterKeyBase64 != nil
    }
}
