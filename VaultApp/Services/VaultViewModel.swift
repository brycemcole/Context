import CryptoKit
import AVFoundation
import BackgroundTasks
import Foundation
import LinkPresentation
import OSLog
import os
import QuickLookThumbnailing
import UIKit
import UniformTypeIdentifiers
import ZIPFoundation

/// LRU cache: hits and inserts reorder a doubly-linked list in O(1) instead
/// of scanning and compacting a recency array — this runs once per visible
/// grid cell per render, where the array version paid O(limit) per lookup.
struct BoundedCache<Key: Hashable, Value> {
    private final class Node {
        let key: Key
        var value: Value
        // Backward links are weak so the list never forms retain cycles; the
        // `nodes` dictionary and forward links own every node.
        weak var prev: Node?
        var next: Node?

        init(key: Key, value: Value) {
            self.key = key
            self.value = value
        }
    }

    private(set) var storage: [Key: Value] = [:]
    private var nodes: [Key: Node] = [:]
    private var head: Node?
    private var tail: Node?
    let limit: Int

    mutating func value(for key: Key) -> Value? {
        guard let node = nodes[key] else { return nil }
        touch(node)
        return node.value
    }

    @discardableResult
    mutating func insert(_ value: Value, for key: Key) -> Value? {
        let replaced = storage.updateValue(value, forKey: key)
        if let node = nodes[key] {
            node.value = value
            touch(node)
        } else {
            let node = Node(key: key, value: value)
            nodes[key] = node
            append(node)
            if storage.count > limit, let oldest = head {
                remove(oldest)
            }
        }
        return replaced
    }

    mutating func insertEvicting(_ value: Value, for key: Key) -> [Value] {
        var evicted: [Value] = []
        if let replaced = storage[key] { evicted.append(replaced) }
        if nodes[key] == nil, storage.count >= limit, let oldest = head {
            evicted.append(oldest.value)
        }
        insert(value, for: key)
        return evicted
    }

    @discardableResult
    mutating func removeValue(forKey key: Key) -> Value? {
        guard let node = nodes[key] else { return nil }
        unlink(node)
        nodes[key] = nil
        return storage.removeValue(forKey: key)
    }

    var values: [Value] { Array(storage.values) }

    mutating func removeAll() {
        var cursor = head
        while let node = cursor {
            cursor = node.next
            node.prev = nil
            node.next = nil
        }
        storage.removeAll(keepingCapacity: false)
        nodes.removeAll(keepingCapacity: false)
        head = nil
        tail = nil
    }

    // MARK: - Recency list (head = least recent, tail = most recent)

    private mutating func touch(_ node: Node) {
        guard tail !== node else { return }
        unlink(node)
        append(node)
    }

    private mutating func append(_ node: Node) {
        node.next = nil
        node.prev = tail
        tail?.next = node
        tail = node
        if head == nil { head = node }
    }

    private mutating func unlink(_ node: Node) {
        node.prev?.next = node.next
        node.next?.prev = node.prev
        if head === node { head = node.next }
        if tail === node { tail = node.prev }
        node.prev = nil
        node.next = nil
    }

    private mutating func remove(_ node: Node) {
        unlink(node)
        nodes[node.key] = nil
        storage[node.key] = nil
    }
}

private struct VaultLinkPreviewMetadata: Sendable {
    let title: String?
    let subtitle: String?
    let thumbnailData: Data?
}

enum VaultThumbnailLoadPriority: Int, Comparable, Sendable {
    case background = 1
    case nearby = 2
    case visible = 3

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var taskPriority: TaskPriority {
        switch self {
        case .background: .utility
        case .nearby: .userInitiated
        case .visible: .userInitiated
        }
    }
}

/// Limits thumbnail decoding without making the queue FIFO. A newly visible
/// cell should be able to pass work that was queued for cells the user just
/// scrolled past.
private actor VaultThumbnailWorkGate {
    private struct Waiter {
        let id: UUID
        let priority: VaultThumbnailLoadPriority
        let sequence: UInt64
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let limit: Int
    private var active = 0
    private var nextSequence: UInt64 = 0
    private var waiters: [Waiter] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    /// `ticket` lets a caller that retries keep the place in line it first
    /// took. Without it, a cell polling iCloud re-queued as the newest waiter
    /// on every attempt and kept beating cells that had waited longer.
    func acquire(priority: VaultThumbnailLoadPriority, ticket: UInt64? = nil) async -> Bool {
        if active < limit {
            active += 1
            return true
        }

        let id = UUID()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                nextSequence &+= 1
                waiters.append(Waiter(
                    id: id,
                    priority: priority,
                    sequence: ticket ?? nextSequence,
                    continuation: continuation
                ))
            }
        }, onCancel: {
            Task { await self.cancel(id: id) }
        })
    }

    func release() {
        active = max(0, active - 1)
        guard let index = nextWaiterIndex else { return }
        let waiter = waiters.remove(at: index)
        active += 1
        waiter.continuation.resume(returning: true)
    }

    private var nextWaiterIndex: Int? {
        guard !waiters.isEmpty else { return nil }
        return waiters.indices.max { lhs, rhs in
            let left = waiters[lhs]
            let right = waiters[rhs]
            if left.priority != right.priority {
                return left.priority < right.priority
            }
            // Prefer the most recently requested work within the same
            // priority. This follows a fast scroll into the current viewport.
            return left.sequence < right.sequence
        }
    }

    private func cancel(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }

    func cancelAll() {
        let pending = waiters
        waiters.removeAll(keepingCapacity: false)
        for waiter in pending {
            waiter.continuation.resume(returning: false)
        }
    }
}

/// iCloud file-provider calls block their thread, sometimes for seconds. They
/// run on one dedicated queue so a folder of prefetch requests can never
/// occupy the Swift concurrency pool that every thumbnail decode shares.
private final class VaultThumbnailPrefetcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "vault.thumbnail-prefetch", qos: .utility)
    private let lock = NSLock()
    private var generation = 0

    func cancelPending() {
        lock.withLock { generation &+= 1 }
    }

    func prefetch(_ names: [String], localRoot: URL, cloudRoot: URL) {
        let requested = lock.withLock { generation }
        queue.async { [self] in
            VaultSyncService.prefetchThumbnails(
                names,
                localRoot: localRoot,
                cloudRoot: cloudRoot,
                isCancelled: { self.lock.withLock { self.generation } != requested }
            )
        }
    }
}

private actor VaultThumbnailPipeline {
    private let workGate = VaultThumbnailWorkGate(limit: 3)
    private var activeWork: [UUID: Task<URL?, Error>] = [:]

    func createPreview(
        for entry: VaultEntry,
        folderURL: URL,
        key: SymmetricKey,
        priority: VaultThumbnailLoadPriority,
        allowsCloudDownload: Bool
    ) async throws -> URL? {
        guard await workGate.acquire(priority: priority) else { throw CancellationError() }

        let requestID = UUID()
        let work = Task.detached(priority: priority.taskPriority) {
            try Task.checkCancellation()
            return try Self.createPreviewSynchronously(for: entry, folderURL: folderURL, key: key, allowsCloudDownload: allowsCloudDownload)
        }
        activeWork[requestID] = work

        do {
            let result = try await withTaskCancellationHandler(operation: {
                try await work.value
            }, onCancel: {
                work.cancel()
            })
            activeWork.removeValue(forKey: requestID)
            await workGate.release()
            return result
        } catch {
            activeWork.removeValue(forKey: requestID)
            await workGate.release()
            throw error
        }
    }

    func cancelAll() async {
        for work in activeWork.values {
            work.cancel()
        }
        await workGate.cancelAll()
    }

    private nonisolated static func createPreviewSynchronously(
        for entry: VaultEntry,
        folderURL: URL,
        key: SymmetricKey,
        allowsCloudDownload: Bool
    ) throws -> URL? {
        guard entry.thumbnailBlobName != nil else { return nil }
        return try VaultStore.decryptedThumbnailURL(for: entry, folderURL: folderURL, key: key, allowsCloudDownload: allowsCloudDownload)
    }
}

/// Ordering class for work that must pass through the single import slot.
/// Anything the user just tapped outranks opportunistic background passes.
enum VaultWorkPriority {
    case userInitiated
    case background
}

private actor VaultImportGate {
    private var locked = false
    private var userWaiters: [CheckedContinuation<Void, Never>] = []
    private var backgroundWaiters: [CheckedContinuation<Void, Never>] = []

    func acquire(priority: VaultWorkPriority = .userInitiated) async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { continuation in
            switch priority {
            case .userInitiated: userWaiters.append(continuation)
            case .background: backgroundWaiters.append(continuation)
            }
        }
    }

    func release() {
        if !userWaiters.isEmpty {
            userWaiters.removeFirst().resume()
        } else if !backgroundWaiters.isEmpty {
            backgroundWaiters.removeFirst().resume()
        } else {
            locked = false
        }
    }
}

enum VaultLocalImportScheduler {
    /// Every in-flight import holds a manifest copy, a decoded thumbnail, and
    /// an encryption buffer, so a large multi-select was able to outrun the
    /// memory budget before the per-file limiter noticed. Start no more lanes
    /// than the device can actually fund.
    static var concurrencyLimit: Int { min(4, VaultLocalImportResources.current.concurrencyLimit) }

    @MainActor
    static func run(
        count: Int,
        shouldContinue: @MainActor () -> Bool = { true },
        operation: @escaping @MainActor @Sendable (Int) async -> Void
    ) async {
        await withTaskGroup(of: Void.self) { group in
            var nextIndex = 0
            for _ in 0..<min(count, concurrencyLimit) where !Task.isCancelled && shouldContinue() {
                let index = nextIndex
                nextIndex += 1
                group.addTask { await operation(index) }
            }
            while await group.next() != nil {
                guard !Task.isCancelled, shouldContinue() else {
                    group.cancelAll()
                    continue
                }
                if nextIndex < count {
                    let index = nextIndex
                    nextIndex += 1
                    group.addTask { await operation(index) }
                }
            }
        }
    }
}

struct VaultLocalImportResources: Sendable {
    let processorCount: Int
    let availableMemory: UInt64
    let thermalState: ProcessInfo.ThermalState

    static var current: Self {
#if targetEnvironment(simulator)
        let availableMemory = ProcessInfo.processInfo.physicalMemory / 4
#else
        let availableMemory = UInt64(os_proc_available_memory())
#endif
        return Self(
            processorCount: ProcessInfo.processInfo.activeProcessorCount,
            availableMemory: availableMemory,
            thermalState: ProcessInfo.processInfo.thermalState
        )
    }

    var concurrencyLimit: Int {
        let processors = max(1, processorCount)
        let memoryLimit = max(1, Int(min(UInt64(processors), availableMemory / (256 * 1024 * 1024))))
        let thermalLimit: Int
        switch thermalState {
        case .nominal, .fair: thermalLimit = processors
        case .serious: thermalLimit = max(1, processors / 2)
        case .critical: thermalLimit = 1
        @unknown default: thermalLimit = 1
        }
        return min(memoryLimit, thermalLimit)
    }
}

actor VaultLocalImportLimiter {
    private let resources: @Sendable () async -> VaultLocalImportResources
    private var active = 0

    init(resources: @escaping @Sendable () async -> VaultLocalImportResources = { .current }) {
        self.resources = resources
    }

    func acquire() async throws {
        while true {
            try Task.checkCancellation()
            let limit = await resources().concurrencyLimit
            try Task.checkCancellation()
            if active < limit {
                active += 1
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func release() {
        active = max(0, active - 1)
    }
}

struct VaultLocalImportFile: Sendable {
    let url: URL
    var originalName: String? = nil
    var contentType: UTType? = nil
    var cleanupDirectory: URL? = nil
}

private struct VaultImportCommitResult {
    let manifest: VaultManifest
    let entryIDs: Set<UUID>
}

private actor VaultConcurrencyLimiter {
    private let limit: Int
    private var active = 0
    private var userWaiters: [CheckedContinuation<Void, Never>] = []
    private var backgroundWaiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = max(1, limit) }

    func acquire(priority: VaultWorkPriority = .userInitiated) async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { continuation in
            switch priority {
            case .userInitiated: userWaiters.append(continuation)
            case .background: backgroundWaiters.append(continuation)
            }
        }
    }

    func release() {
        if !userWaiters.isEmpty {
            userWaiters.removeFirst().resume()
        } else if !backgroundWaiters.isEmpty {
            backgroundWaiters.removeFirst().resume()
        } else {
            active = max(0, active - 1)
        }
    }
}

struct VaultCloudHydrationLimiter: Sendable {
    private let background = VaultThumbnailWorkGate(limit: 2)
    private let foreground = VaultThumbnailWorkGate(limit: 1)

    private func limiter(for priority: VaultWorkPriority) -> VaultThumbnailWorkGate {
        switch priority {
        case .userInitiated: foreground
        case .background: background
        }
    }

    @discardableResult
    func acquire(priority: VaultWorkPriority) async -> Bool {
        await limiter(for: priority).acquire(priority: priority == .userInitiated ? .visible : .background)
    }

    func release(priority: VaultWorkPriority) async {
        await limiter(for: priority).release()
    }
}

actor VaultRequestPacer {
    private let minimumInterval: Duration
    private var nextStart: ContinuousClock.Instant?

    init(minimumInterval: Duration) {
        self.minimumInterval = minimumInterval
    }

    func waitForTurn() async throws {
        let clock = ContinuousClock()
        if let nextStart {
            if clock.now < nextStart {
                try await clock.sleep(until: nextStart)
            }
        }
        try Task.checkCancellation()
    }

    /// Starts the cooldown when a request workflow finishes, so the next X link
    /// waits the full interval instead of merely being spaced from the prior start.
    func recordCompletion() {
        nextStart = ContinuousClock().now.advanced(by: minimumInterval)
    }
}

/// Parallel imports fire several network fetches at once, but two requests
/// against the same host share cookies, rate limits, and extractor session
/// state. One lane per host keeps those requests from colliding while
/// unrelated hosts proceed concurrently.
actor VaultNetworkFetchGate {
    static let shared = VaultNetworkFetchGate()

    private var busyHosts = Set<String>()
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    static func normalizedHost(for url: URL) -> String? {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    func acquire(for url: URL) async {
        guard let host = Self.normalizedHost(for: url) else { return }
        if !busyHosts.contains(host) {
            busyHosts.insert(host)
            return
        }
        await withCheckedContinuation { continuation in
            waiters[host, default: []].append(continuation)
        }
    }

    func release(for url: URL) {
        guard let host = Self.normalizedHost(for: url) else { return }
        if let next = waiters[host]?.first {
            waiters[host]?.removeFirst()
            if waiters[host]?.isEmpty == true { waiters[host] = nil }
            next.resume()
        } else {
            busyHosts.remove(host)
        }
    }
}

private actor VaultManifestWriter {
    private var newestGeneration = 0

    func perform<T>(
        generation: Int,
        _ operation: @Sendable () throws -> T
    ) rethrows -> T? {
        guard generation >= newestGeneration else { return nil }
        newestGeneration = generation
        return try operation()
    }

    func save(
        _ manifest: VaultManifest,
        generation: Int,
        folderURL: URL,
        key: SymmetricKey
    ) throws -> VaultManifest? {
        try perform(generation: generation) {
            try VaultStore.saveManifest(manifest, folderURL: folderURL, key: key)
        }
    }
}

struct VaultVisibilityIndex: Sendable {
    let hiddenFolderIDs: Set<UUID>
    let concealedFolderIDs: Set<UUID>
    let aggregateVisibleFolderIDs: Set<UUID>
    /// Folders that sit under a private or PIN folder that is still locked.
    let lockedFolderIDs: Set<UUID>

    static func build(
        folders: [VaultFolder],
        unlockedFolderIDs: Set<UUID>
    ) -> VaultVisibilityIndex {
        let foldersByID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
        var hidden: Set<UUID> = []
        var concealed: Set<UUID> = []
        var aggregateVisible: Set<UUID> = []
        var locked: Set<UUID> = []

        for folder in folders {
            var current: VaultFolder? = folder
            var visited = Set<UUID>()
            var isHidden = false
            var isConcealed = false
            var isAggregateVisible = true
            var isLocked = false
            while let value = current, visited.insert(value.id).inserted {
                if value.hiddenFolder {
                    isHidden = true
                    isConcealed = true
                    isAggregateVisible = false
                }
                if value.privateFolder {
                    isConcealed = true
                    if !unlockedFolderIDs.contains(value.id) { isAggregateVisible = false }
                }
                if value.privateFolder || value.requiresPIN, !unlockedFolderIDs.contains(value.id) {
                    isLocked = true
                }
                current = value.parentID.flatMap { foldersByID[$0] }
            }
            if isHidden { hidden.insert(folder.id) }
            if isConcealed { concealed.insert(folder.id) }
            if isAggregateVisible { aggregateVisible.insert(folder.id) }
            if isLocked { locked.insert(folder.id) }
        }

        return VaultVisibilityIndex(
            hiddenFolderIDs: hidden,
            concealedFolderIDs: concealed,
            aggregateVisibleFolderIDs: aggregateVisible,
            lockedFolderIDs: locked
        )
    }
}

struct VaultLibraryDisplayIndexSnapshot: Sendable {
    let entriesByID: [UUID: VaultEntry]
    let activeEntriesByFolderID: [UUID: [VaultEntry]]
    let foldersByID: [UUID: VaultFolder]
    let childFolderIDsByParent: [UUID: [UUID]]
    let visibility: VaultVisibilityIndex
    let folderItemCounts: [UUID: Int]
    let folderPlainByteCounts: [UUID: Int64]
    let activeFavoriteEntries: [VaultEntry]
    let activeLinkEntriesByFolderID: [UUID?: [VaultEntry]]
    let duplicateReviewCount: Int
    let unreachableLinkCount: Int

    static func build(
        manifest: VaultManifest,
        unlockedFolderIDs: Set<UUID>
    ) -> VaultLibraryDisplayIndexSnapshot? {
        let folders = (manifest.folders ?? []).filter { $0.deletedAt == nil }
        let foldersByID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
        let entriesByID = Dictionary(uniqueKeysWithValues: manifest.entries.map { ($0.id, $0) })
        let childFolderIDsByParent = Dictionary(grouping: folders.compactMap { folder in
            folder.parentID.map { ($0, folder.id) }
        }, by: { $0.0 }).mapValues { $0.map(\.1) }

        guard !Task.isCancelled else { return nil }
        var counts: [UUID: Int] = [:]
        var byteCounts: [UUID: Int64] = [:]
        var groupedEntries: [UUID: [VaultEntry]] = [:]
        var favorites: [VaultEntry] = []
        var linksByFolder: [UUID?: [VaultEntry]] = [:]
        var duplicateCount = 0
        var unreachableCount = 0
        for (offset, entry) in manifest.entries.enumerated() where entry.deletedAt == nil {
            if offset.isMultiple(of: 64), Task.isCancelled { return nil }
            if let folderID = entry.folderID {
                counts[folderID, default: 0] += 1
                byteCounts[folderID, default: 0] += entry.plainByteCount
                groupedEntries[folderID, default: []].append(entry)
            }
            if entry.ephemeralDuplicate { duplicateCount += 1 } else if entry.favorite { favorites.append(entry) }
            if entry.unreachableLink { unreachableCount += 1 }
            if entry.kind == .link { linksByFolder[entry.folderID, default: []].append(entry) }
        }

        guard !Task.isCancelled else { return nil }
        return VaultLibraryDisplayIndexSnapshot(
            entriesByID: entriesByID,
            activeEntriesByFolderID: groupedEntries,
            foldersByID: foldersByID,
            childFolderIDsByParent: childFolderIDsByParent,
            visibility: VaultVisibilityIndex.build(
                folders: folders,
                unlockedFolderIDs: unlockedFolderIDs
            ),
            folderItemCounts: counts,
            folderPlainByteCounts: byteCounts,
            activeFavoriteEntries: favorites,
            activeLinkEntriesByFolderID: linksByFolder,
            duplicateReviewCount: duplicateCount,
            unreachableLinkCount: unreachableCount
        )
    }
}

struct VaultLibrarySearchIndexSnapshot: Sendable {
    /// Field-split searchable projection. This is intentionally separate from
    /// the display index: OCR and transcript normalization can be substantially
    /// more expensive than grouping the entries needed for the first frame.
    let searchDocumentsByID: [UUID: VaultSearchDocument]
    /// Cheap per-entry change keys that let the next rebuild reuse documents
    /// without comparing whole entries (and their bulk OCR text).
    let reuseKeysByID: [UUID: VaultSearchReuseKey]
    /// Tags from entries that may appear in aggregate views. Keeping this
    /// privacy-filtered prevents suggestions from revealing concealed folders.
    let visibleTagCounts: [String: Int]

    static func build(
        manifest: VaultManifest,
        displayIndex: VaultLibraryDisplayIndexSnapshot,
        previousReuseKeys: [UUID: VaultSearchReuseKey] = [:],
        previousFolders: [VaultFolder] = [],
        previousDocuments: [UUID: VaultSearchDocument] = [:]
    ) -> VaultLibrarySearchIndexSnapshot? {
        let canReuseFolderPaths = previousFolders == (manifest.folders ?? [])
        var folderPathCache: [UUID: String] = [:]
        folderPathCache.reserveCapacity(displayIndex.foldersByID.count)

        func folderPath(for folderID: UUID?) -> String {
            guard let folderID else { return "" }
            if let cached = folderPathCache[folderID] { return cached }

            var names: [String] = []
            var currentID: UUID? = folderID
            var visited = Set<UUID>()
            while let id = currentID,
                  visited.insert(id).inserted,
                  let folder = displayIndex.foldersByID[id] {
                names.append(folder.name)
                currentID = folder.parentID
            }
            let path = names.reversed().joined(separator: " ")
            folderPathCache[folderID] = path
            return path
        }

        var searchDocuments: [UUID: VaultSearchDocument] = [:]
        var reuseKeys: [UUID: VaultSearchReuseKey] = [:]
        var visibleTagCounts: [String: Int] = [:]
        searchDocuments.reserveCapacity(manifest.entries.count)
        reuseKeys.reserveCapacity(manifest.entries.count)
        for (offset, entry) in manifest.entries.enumerated() {
            if offset.isMultiple(of: 64), Task.isCancelled { return nil }
            guard entry.deletedAt == nil, !entry.ephemeralDuplicate else { continue }
            let mayAppearInAggregate = entry.folderID.map(
                displayIndex.visibility.aggregateVisibleFolderIDs.contains
            ) ?? true
            guard mayAppearInAggregate else { continue }

            let folderID = entry.folderID
            let path = folderPath(for: folderID)
            let reuseKey = VaultSearchReuseKey(entry: entry, folderPath: path)
            reuseKeys[entry.id] = reuseKey
            if canReuseFolderPaths, previousReuseKeys[entry.id] == reuseKey,
               let cached = previousDocuments[entry.id] {
                searchDocuments[entry.id] = cached
            } else {
                searchDocuments[entry.id] = VaultSearchDocument.make(entry: entry, folderPath: path)
            }
            for tag in entry.tags ?? [] {
                let normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !normalized.isEmpty else { continue }
                visibleTagCounts[normalized, default: 0] += 1
            }
        }

        guard !Task.isCancelled else { return nil }
        return VaultLibrarySearchIndexSnapshot(
            searchDocumentsByID: searchDocuments,
            reuseKeysByID: reuseKeys,
            visibleTagCounts: visibleTagCounts
        )
    }
}

struct VaultLibraryIndexSnapshot: Sendable {
    let displayIndex: VaultLibraryDisplayIndexSnapshot
    let searchIndex: VaultLibrarySearchIndexSnapshot

    var entriesByID: [UUID: VaultEntry] { displayIndex.entriesByID }
    var searchDocumentsByID: [UUID: VaultSearchDocument] { searchIndex.searchDocumentsByID }
    var searchReuseKeysByID: [UUID: VaultSearchReuseKey] { searchIndex.reuseKeysByID }
    var tagCounts: [String: Int] { searchIndex.visibleTagCounts }
    var activeEntriesByFolderID: [UUID: [VaultEntry]] { displayIndex.activeEntriesByFolderID }
    var foldersByID: [UUID: VaultFolder] { displayIndex.foldersByID }
    var childFolderIDsByParent: [UUID: [UUID]] { displayIndex.childFolderIDsByParent }
    var visibility: VaultVisibilityIndex { displayIndex.visibility }
    var folderItemCounts: [UUID: Int] { displayIndex.folderItemCounts }
    var folderPlainByteCounts: [UUID: Int64] { displayIndex.folderPlainByteCounts }

    static func build(
        manifest: VaultManifest,
        unlockedFolderIDs: Set<UUID>
    ) -> VaultLibraryIndexSnapshot? {
        guard let displayIndex = VaultLibraryDisplayIndexSnapshot.build(
            manifest: manifest,
            unlockedFolderIDs: unlockedFolderIDs
        ), let searchIndex = VaultLibrarySearchIndexSnapshot.build(
            manifest: manifest,
            displayIndex: displayIndex
        ) else { return nil }
        return VaultLibraryIndexSnapshot(displayIndex: displayIndex, searchIndex: searchIndex)
    }
}

enum VaultFolderDisplayEntries {
    /// The folder plus every descendant the user can currently open, parent
    /// first. Locked folders never roll up. Hidden subfolders roll up only when
    /// the opened folder is itself inside the hidden hierarchy.
    static func scopeFolderIDs(
        for folderID: UUID,
        childFolderIDsByParent: [UUID: [UUID]],
        hiddenFolderIDs: Set<UUID>,
        lockedFolderIDs: Set<UUID>
    ) -> [UUID] {
        let insideHidden = hiddenFolderIDs.contains(folderID)
        var result: [UUID] = []
        var visited: Set<UUID> = []
        var pending = [folderID]
        while let id = pending.popLast() {
            guard visited.insert(id).inserted else { continue }
            result.append(id)
            for childID in childFolderIDsByParent[id, default: []].reversed() {
                guard !lockedFolderIDs.contains(childID),
                      insideHidden || !hiddenFolderIDs.contains(childID) else { continue }
                pending.append(childID)
            }
        }
        return result
    }

    static func entries(
        inScope scope: [UUID],
        activeEntriesByFolderID: [UUID: [VaultEntry]]
    ) -> [VaultEntry] {
        scope.flatMap { activeEntriesByFolderID[$0, default: []] }
    }

    /// A folder's Favorites scope: the folder itself plus every descendant
    /// that may appear in aggregate views.
    static func favoriteScopeFolderIDs(
        for folderID: UUID,
        childFolderIDsByParent: [UUID: [UUID]],
        aggregateVisibleFolderIDs: Set<UUID>
    ) -> Set<UUID> {
        var result: Set<UUID> = [folderID]
        var pending = childFolderIDsByParent[folderID, default: []]
        while let childID = pending.popLast() {
            guard aggregateVisibleFolderIDs.contains(childID),
                  result.insert(childID).inserted else { continue }
            pending.append(contentsOf: childFolderIDsByParent[childID, default: []])
        }
        return result
    }
}

struct VaultHiddenEntryPreparation: Sendable {
    let manifest: VaultManifest
    let hiddenFolderID: UUID
    let entryIDs: Set<UUID>
}

enum VaultHiddenEntryOrganizer {
    static func prepareHide(entryIDs: Set<UUID>, in manifest: VaultManifest) -> VaultHiddenEntryPreparation? {
        guard !entryIDs.isEmpty else { return nil }
        var updated = manifest
        var folders = updated.folders ?? []
        let hiddenFolder: VaultFolder
        if let existing = folders.first(where: {
            $0.parentID == nil
                && $0.hiddenFolder
                && $0.name.caseInsensitiveCompare("Hidden") == .orderedSame
        }) {
            hiddenFolder = existing
        } else {
            let occupiedNames = Set(folders.filter { $0.parentID == nil }.map { $0.name.localizedLowercase })
            let preferredNames = ["Hidden", "Hidden Items"]
            var name = preferredNames.first(where: { !occupiedNames.contains($0.localizedLowercase) }) ?? "Hidden Items 2"
            var suffix = 3
            while occupiedNames.contains(name.localizedLowercase) {
                name = "Hidden Items \(suffix)"
                suffix += 1
            }
            hiddenFolder = VaultFolder(
                id: UUID(),
                name: name,
                createdAt: Date(),
                iconName: "eye.slash.fill",
                isHidden: true
            )
            folders.append(hiddenFolder)
        }

        var preparedIDs: Set<UUID> = []
        for index in updated.entries.indices where entryIDs.contains(updated.entries[index].id) {
            guard updated.entries[index].deletedAt == nil,
                  !VaultVisibilityPolicy.isInHiddenHierarchy(
                    folderID: updated.entries[index].folderID,
                    folders: folders
                  ) else { continue }
            updated.entries[index].hiddenFromFolderID = updated.entries[index].folderID
            updated.entries[index].folderID = hiddenFolder.id
            preparedIDs.insert(updated.entries[index].id)
        }
        guard !preparedIDs.isEmpty else { return nil }
        updated.folders = folders
        updated.updatedAt = Date()
        return VaultHiddenEntryPreparation(
            manifest: updated,
            hiddenFolderID: hiddenFolder.id,
            entryIDs: preparedIDs
        )
    }

    static func prepareUnhide(entryID: UUID, in manifest: VaultManifest) -> (manifest: VaultManifest, destination: UUID?)? {
        var updated = manifest
        let folders = updated.folders ?? []
        guard let index = updated.entries.firstIndex(where: { $0.id == entryID && $0.deletedAt == nil }),
              VaultVisibilityPolicy.isInHiddenHierarchy(
                folderID: updated.entries[index].folderID,
                folders: folders
              ) else { return nil }
        let requestedDestination = updated.entries[index].hiddenFromFolderID
        let destination = requestedDestination.flatMap { folderID in
            folders.contains(where: { $0.id == folderID })
                && !VaultVisibilityPolicy.isInHiddenHierarchy(folderID: folderID, folders: folders)
                ? folderID
                : nil
        }
        updated.entries[index].folderID = destination
        updated.entries[index].hiddenFromFolderID = nil
        updated.updatedAt = Date()
        return (updated, destination)
    }
}

struct VaultInputSourceDestination: Hashable, Sendable {
    let name: String
    let iconName: String
}

enum VaultInputSourceClassifier {
    static func destination(for entry: VaultEntry) -> VaultInputSourceDestination? {
        destination(
            sourceApplication: entry.sourceApplication,
            sourceURL: entry.sourceURL,
            originalName: entry.originalName,
            kind: entry.kind
        )
    }

    static func destination(
        sourceApplication: String?,
        sourceURL: String?,
        originalName: String,
        kind: VaultItemKind
    ) -> VaultInputSourceDestination? {
        let app = sourceApplication?.trimmingCharacters(in: .whitespacesAndNewlines).localizedLowercase ?? ""
        let rawURL = sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let host = URL(string: rawURL)?.host?.localizedLowercase ?? rawURL.localizedLowercase
        let name = originalName.localizedLowercase

        func matches(_ domains: String...) -> Bool {
            domains.contains { domain in
                host == domain || host.hasSuffix(".\(domain)") || host.contains(domain)
            }
        }
        func appContains(_ values: String...) -> Bool {
            values.contains { app.contains($0) }
        }

        if matches("instagram.com", "cdninstagram.com") || appContains("instagram") {
            return .init(name: "Instagram", iconName: "camera.fill")
        }
        if matches("tumblr.com") || appContains("tumblr") || name.contains("tumblr") {
            return .init(name: "Tumblr", iconName: "text.bubble.fill")
        }
        if matches("threads.net") || appContains("threads") {
            return .init(name: "Threads", iconName: "at")
        }
        if matches("tiktok.com", "tiktokcdn.com") || appContains("tiktok") {
            return .init(name: "TikTok", iconName: "music.note")
        }
        if matches("x.com", "twitter.com", "t.co", "twimg.com") || appContains("twitter", "tweetbot") {
            return .init(name: "X", iconName: "bubble.left.and.bubble.right.fill")
        }
        if matches("reddit.com", "redd.it") || appContains("reddit") || name.contains("reddit") {
            return .init(name: "Reddit", iconName: "bubble.left.fill")
        }
        if matches("youtube.com", "youtu.be", "googlevideo.com") || appContains("youtube") {
            return .init(name: "YouTube", iconName: "play.rectangle.fill")
        }
        if matches("facebook.com", "fb.watch", "fbsbx.com") || appContains("facebook") {
            return .init(name: "Facebook", iconName: "person.2.fill")
        }
        if matches("bunkr.cr", "bunkrr.su", "bunkr.site", "bunkr.fi") || appContains("bunkr") {
            return .init(name: "Bunkr", iconName: "archivebox.fill")
        }
        if matches("pixeldrain.com") || appContains("pixeldrain") {
            return .init(name: "Pixeldrain", iconName: "archivebox.fill")
        }
        if appContains("photos", "photo library") {
            return .init(name: "Photos", iconName: "photo.on.rectangle.angled")
        }
        if appContains("files", "documentsapp", "file provider") {
            return .init(name: "Files", iconName: "folder.fill")
        }
        if appContains("safari") {
            return .init(name: "Safari", iconName: "safari.fill")
        }
        if appContains("messages", "mobilesms") {
            return .init(name: "Messages", iconName: "message.fill")
        }
        if appContains("context") {
            return .init(name: "Context", iconName: "app.fill")
        }
        if !rawURL.isEmpty || kind == .link {
            return .init(name: "Web", iconName: "globe")
        }
        if originalName.hasPrefix("Photo-") || originalName.hasPrefix("Video-") {
            return .init(name: "Photos", iconName: "photo.on.rectangle.angled")
        }
        return nil
    }
}

struct VaultInputOrganizationResult: Sendable {
    let manifest: VaultManifest
    let movedCount: Int
    let createdFolderCount: Int
    let unclassifiedCount: Int
    let previousDestinations: [UUID: UUID?]
}

enum VaultInputOrganizer {
    static func organize(_ manifest: VaultManifest) -> VaultInputOrganizationResult? {
        guard let inputFolder = (manifest.folders ?? []).first(where: {
            $0.parentID == nil && $0.name.caseInsensitiveCompare("Input") == .orderedSame
        }) else { return nil }

        var updated = manifest
        var folders = updated.folders ?? []
        let candidateIndices = updated.entries.indices.filter {
            let entry = updated.entries[$0]
            return entry.folderID == inputFolder.id && entry.deletedAt == nil && !entry.ephemeralDuplicate
        }
        var classified: [Int: VaultInputSourceDestination] = [:]
        var unclassifiedCount = 0
        for index in candidateIndices {
            if let destination = VaultInputSourceClassifier.destination(for: updated.entries[index]) {
                classified[index] = destination
            } else {
                unclassifiedCount += 1
            }
        }

        var destinationIDs: [VaultInputSourceDestination: UUID] = [:]
        var createdFolderCount = 0
        for destination in Set(classified.values).sorted(by: {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }) {
            if let existing = folders.first(where: {
                $0.parentID == inputFolder.id
                    && $0.name.caseInsensitiveCompare(destination.name) == .orderedSame
            }) {
                destinationIDs[destination] = existing.id
            } else {
                let folder = VaultFolder(
                    id: UUID(),
                    name: destination.name,
                    createdAt: Date(),
                    iconName: destination.iconName,
                    parentID: inputFolder.id
                )
                folders.append(folder)
                destinationIDs[destination] = folder.id
                createdFolderCount += 1
            }
        }

        var movedCount = 0
        var previousDestinations: [UUID: UUID?] = [:]
        for (index, destination) in classified {
            guard let destinationID = destinationIDs[destination] else { continue }
            let entryID = updated.entries[index].id
            previousDestinations[entryID] = updated.entries[index].folderID
            updated.entries[index].folderID = destinationID
            movedCount += 1
        }
        guard movedCount > 0 else {
            return VaultInputOrganizationResult(
                manifest: manifest,
                movedCount: 0,
                createdFolderCount: 0,
                unclassifiedCount: unclassifiedCount,
                previousDestinations: [:]
            )
        }
        updated.folders = folders
        updated.updatedAt = Date()
        return VaultInputOrganizationResult(
            manifest: updated,
            movedCount: movedCount,
            createdFolderCount: createdFolderCount,
            unclassifiedCount: unclassifiedCount,
            previousDestinations: previousDestinations
        )
    }
}

@MainActor
final class VaultEntrySyncState: ObservableObject {
    @Published var syncingEntryIDs: Set<UUID> = []
}

/// Coalesces progress callbacks arriving from transport and export queues so
/// the activity sheet is not rebuilt for every received byte.
final class VaultProgressReporter: @unchecked Sendable {
    private let lock = NSLock()
    private let minimumInterval: TimeInterval
    private var lastReport: TimeInterval = 0

    init(minimumInterval: TimeInterval = 0.2) {
        self.minimumInterval = minimumInterval
    }

    func shouldReport() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date().timeIntervalSinceReferenceDate
        guard now - lastReport >= minimumInterval else { return false }
        lastReport = now
        return true
    }
}

@MainActor
final class VaultEntryTransferState: ObservableObject {
    let entrySyncState = VaultEntrySyncState()
    var syncingEntryIDs: Set<UUID> {
        get { entrySyncState.syncingEntryIDs }
        set { entrySyncState.syncingEntryIDs = newValue }
    }
    @Published var progress: Double?
    @Published var status = "Encrypted locally"

    // Operation log for debugging
    struct Operation: Identifiable {
        enum State {
            case running
            case completed
            case failed
            case cancelled
        }

        /// Where an item's thumbnail comes from. Photo-library imports have no
        /// file on disk until they land in the vault, so they are identified by
        /// their PHAsset and rendered with PHImageManager instead.
        enum ItemPreview: Equatable {
            case file(URL)
            case remote(URL)
            case photoAsset(String)
        }

        struct Item: Identifiable {
            enum State {
                case queued
                case running
                case completed
                case failed
                case cancelled
            }

            let id: UUID
            var name: String
            var state: State = .queued
            var kind: String? = nil
            var byteCount: Int64? = nil
            var preview: ItemPreview? = nil

            var statusSummary: String {
                var parts = [kind ?? "Item"]
                if let byteCount, byteCount > 0 {
                    parts.append(ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file))
                }
                return parts.joined(separator: " · ")
            }
        }

        struct ItemUpdate {
            let id: UUID
            let name: String?
            let kind: String?
            let byteCount: Int64?
            let preview: ItemPreview?
        }

        let id: UUID
        let timestamp = Date()
        var label: String
        var detail: String
        var state: State
        var progress: Double? = nil
        var currentItemName: String? = nil
        var previewURL: URL? = nil
        var systemImage = "arrow.triangle.2.circlepath"
        var category = "Other"
        var batchTotal: Int? = nil
        var items: [Item] = []

        var isError: Bool { state == .failed }
        var isActive: Bool { state == .running }
    }
    @Published var operations: [Operation] = []
    var activeOperationCount: Int { operations.filter(\.isActive).count }
    private var cancellationHandlers: [UUID: () -> Void] = [:]
    private var itemCancellationHandlers: [UUID: [UUID: () -> Void]] = [:]
    private var cancelledOperationIDs: Set<UUID> = []
    /// Stable identity for repeatable background work, so a cancelled
    /// operation is not silently restarted by the next foreground pass.
    private var operationKeys: [UUID: String] = [:]
    /// Persisted so cancelling repeatable work survives a relaunch. Without
    /// this, force-quitting the app silently resumes everything the user just
    /// dismissed on the very next unlock.
    static let suppressedKeysDefaultsKey = "activity.suppressedOperationKeys"
    private let defaults: UserDefaults
    @Published private(set) var cancelledOperationKeys: Set<String> = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.array(forKey: Self.suppressedKeysDefaultsKey) as? [String] ?? []
        cancelledOperationKeys = Set(stored.filter(Self.suppressionOutlivesLaunch))
    }

    /// Only derived, repeatable work stays paused across launches. Cancelling
    /// a shared-inbox drain already discards those pending items, so latching
    /// that key would strand every *future* share instead.
    static func suppressionOutlivesLaunch(_ key: String) -> Bool {
        key == VaultViewModel.socialLinkSweepOperationKey || key.hasPrefix(VaultViewModel.linkWorkKeyPrefix)
    }

    private func persistSuppressedKeys() {
        let durable = cancelledOperationKeys.filter(Self.suppressionOutlivesLaunch)
        if durable.isEmpty {
            defaults.removeObject(forKey: Self.suppressedKeysDefaultsKey)
        } else {
            defaults.set(Array(durable), forKey: Self.suppressedKeysDefaultsKey)
        }
    }

    /// Latches a key without needing a live operation to cancel. View-driven
    /// work has no single task to stop, so pausing it means recording the key.
    func suppress(key: String) {
        guard cancelledOperationKeys.insert(key).inserted else { return }
        persistSuppressedKeys()
    }

    @discardableResult
    func log(
        _ label: String,
        detail: String = "",
        isError: Bool = false,
        progress: Double? = nil,
        currentItemName: String? = nil,
        previewURL: URL? = nil,
        systemImage: String = "arrow.triangle.2.circlepath",
        batchTotal: Int? = nil,
        key: String? = nil,
        cancellation: (() -> Void)? = nil
    ) -> UUID {
        let id = UUID()
        let op = Operation(
            id: id,
            label: label,
            detail: detail,
            state: isError ? .failed : .running,
            progress: progress,
            currentItemName: currentItemName,
            previewURL: previewURL,
            systemImage: systemImage,
            category: Self.notificationCategory(label),
            batchTotal: batchTotal
        )
        operations.append(op)
        trimHistory()
        if !isError {
            cancellationHandlers[id] = cancellation
            if let key { operationKeys[id] = key }
        }
        return id
    }

    func update(
        _ id: UUID,
        label: String? = nil,
        detail: String? = nil,
        progress: Double? = nil,
        currentItemName: String? = nil,
        previewURL: URL? = nil,
        systemImage: String? = nil
    ) {
        guard let index = operations.firstIndex(where: { $0.id == id && $0.isActive }) else { return }
        if let label { operations[index].label = label }
        if let detail { operations[index].detail = detail }
        if let progress { operations[index].progress = min(max(progress, 0), 1) }
        if let currentItemName { operations[index].currentItemName = currentItemName }
        if let previewURL { operations[index].previewURL = previewURL }
        if let systemImage { operations[index].systemImage = systemImage }
    }

    // MARK: Per-item batch tracking

    /// Publishes the roster of items a batch operation will process. Metadata
    /// (size, thumbnail) can trail via `updateItem` once it is resolved.
    func setItems(_ operationID: UUID, _ items: [Operation.Item]) {
        guard let index = operations.firstIndex(where: { $0.id == operationID && $0.isActive }) else { return }
        operations[index].items = items
    }

    func beginItem(_ operationID: UUID, _ itemID: UUID) {
        mutateItem(operationID, itemID) { $0.state = .running }
    }

    func updateItem(
        _ operationID: UUID,
        _ itemID: UUID,
        name: String? = nil,
        kind: String? = nil,
        byteCount: Int64? = nil,
        preview: Operation.ItemPreview? = nil
    ) {
        mutateItem(operationID, itemID) { item in
            if let name { item.name = name }
            if let kind { item.kind = kind }
            if let byteCount { item.byteCount = byteCount }
            if let preview { item.preview = preview }
        }
    }

    func updateItems(_ operationID: UUID, _ updates: [Operation.ItemUpdate]) {
        guard let index = operations.firstIndex(where: { $0.id == operationID && $0.isActive }),
              !updates.isEmpty else { return }
        let updatesByID = Dictionary(uniqueKeysWithValues: updates.map { ($0.id, $0) })
        var operation = operations[index]
        for itemIndex in operation.items.indices {
            guard let update = updatesByID[operation.items[itemIndex].id] else { continue }
            if let name = update.name { operation.items[itemIndex].name = name }
            if let kind = update.kind { operation.items[itemIndex].kind = kind }
            if let byteCount = update.byteCount { operation.items[itemIndex].byteCount = byteCount }
            if let preview = update.preview { operation.items[itemIndex].preview = preview }
        }
        operations[index] = operation
    }

    func finishItem(_ operationID: UUID, _ itemID: UUID, state: Operation.Item.State) {
        mutateItem(operationID, itemID) { $0.state = state }
        itemCancellationHandlers[operationID]?[itemID] = nil
    }

    func setItemCancellation(_ operationID: UUID, _ itemID: UUID, handler: @escaping () -> Void) {
        guard let operation = operations.first(where: { $0.id == operationID && $0.isActive }),
              operation.items.contains(where: { $0.id == itemID && $0.state == .queued }) else { return }
        itemCancellationHandlers[operationID, default: [:]][itemID] = handler
    }

    func canCancelItem(_ operationID: UUID, _ itemID: UUID) -> Bool {
        guard let operation = operations.first(where: { $0.id == operationID }) else { return false }
        guard operation.isActive,
              let item = operation.items.first(where: { $0.id == itemID }),
              item.state == .queued else { return false }
        return itemCancellationHandlers[operationID]?[itemID] != nil
    }

    func cancelItem(_ operationID: UUID, _ itemID: UUID) {
        guard let handler = itemCancellationHandlers[operationID]?.removeValue(forKey: itemID) else { return }
        finishItem(operationID, itemID, state: .cancelled)
        handler()
    }

    private func mutateItem(_ operationID: UUID, _ itemID: UUID, _ mutate: (inout Operation.Item) -> Void) {
        guard let index = operations.firstIndex(where: { $0.id == operationID }) else { return }
        guard let itemIndex = operations[index].items.firstIndex(where: { $0.id == itemID }) else { return }
        mutate(&operations[index].items[itemIndex])
    }

    func complete(_ label: String, detail: String = "") {
        operations.append(Operation(id: UUID(), label: "✓ \(label)", detail: detail, state: .completed, systemImage: "checkmark.circle.fill", category: Self.notificationCategory(label)))
        trimHistory()
    }

    func complete(_ id: UUID, label: String? = nil, detail: String = "") {
        guard let index = operations.firstIndex(where: { $0.id == id && $0.isActive }) else { return }
        operations[index].state = .completed
        operations[index].label = "✓ \(label ?? operations[index].label)"
        operations[index].progress = 1
        if !detail.isEmpty { operations[index].detail = detail }
        cancellationHandlers[id] = nil
        itemCancellationHandlers[id] = nil
        operationKeys[id] = nil
    }

    func fail(_ label: String, error: Error) {
        let msg = error.localizedDescription
        operations.append(Operation(id: UUID(), label: "✗ \(label)", detail: msg, state: .failed, systemImage: "exclamationmark.triangle.fill", category: Self.notificationCategory(label)))
        trimHistory()
    }

    func fail(_ id: UUID, error: Error) {
        guard let index = operations.firstIndex(where: { $0.id == id && $0.isActive }) else { return }
        operations[index].state = .failed
        operations[index].label = "✗ \(operations[index].label)"
        operations[index].detail = error.localizedDescription
        cancellationHandlers[id] = nil
        itemCancellationHandlers[id] = nil
        operationKeys[id] = nil
    }

    func canCancel(_ id: UUID) -> Bool { cancellationHandlers[id] != nil }

    func isCancellationRequested(_ id: UUID) -> Bool { cancelledOperationIDs.contains(id) }

    /// True once the user has cancelled a keyed operation. Repeatable
    /// background passes consult this so returning to the app does not
    /// immediately re-queue work the user just dismissed.
    func isSuppressed(key: String) -> Bool { cancelledOperationKeys.contains(key) }

    func clearSuppression(key: String) {
        cancelledOperationKeys.remove(key)
        persistSuppressedKeys()
    }

    func resumeAllSuppressed() {
        cancelledOperationKeys.removeAll()
        persistSuppressedKeys()
    }

    func cancel(_ id: UUID) {
        guard let cancellation = cancellationHandlers.removeValue(forKey: id) else { return }
        cancelledOperationIDs.insert(id)
        if let key = operationKeys.removeValue(forKey: id) {
            cancelledOperationKeys.insert(key)
            persistSuppressedKeys()
        }
        cancellation()
        guard let index = operations.firstIndex(where: { $0.id == id && $0.isActive }) else { return }
        operations[index].state = .cancelled
        operations[index].label = "Cancelled: \(operations[index].label)"
        // The batch task stops with the operation, so anything still queued or
        // in flight will never report back on its own.
        for itemIndex in operations[index].items.indices
        where [.queued, .running].contains(operations[index].items[itemIndex].state) {
            operations[index].items[itemIndex].state = .cancelled
        }
        itemCancellationHandlers[id] = nil
    }

    func finishCancellation(_ id: UUID) {
        guard let index = operations.firstIndex(where: { $0.id == id && $0.isActive }) else { return }
        operations[index].state = .cancelled
        for itemIndex in operations[index].items.indices
        where [.queued, .running].contains(operations[index].items[itemIndex].state) {
            operations[index].items[itemIndex].state = .cancelled
        }
        cancellationHandlers[id] = nil
        itemCancellationHandlers[id] = nil
        operationKeys[id] = nil
    }

    var onCancelAll: (() -> Void)? = nil

    func cancelAll() {
        for id in Array(cancellationHandlers.keys) { cancel(id) }
        // Social archiving is also driven per-cell by the library view, so
        // there is usually no live task to cancel — scrolling past a post is
        // enough to start one. Latch the sweep key so the whole class of work
        // stays off until the user resumes it.
        suppress(key: VaultViewModel.socialLinkSweepOperationKey)
        onCancelAll?()
    }

    struct NotificationGroup: Identifiable {
        let id: UUID
        let title: String
        var operations: [Operation]

        var isActive: Bool { operations.contains(where: \.isActive) }
        var failureCount: Int { operations.filter(\.isError).count }
        var finishedCount: Int { operations.filter { !$0.isActive }.count }
        var totalCount: Int {
            let explicitTotal = operations.compactMap(\.batchTotal).last
            return max(operations.count, explicitTotal ?? operations.count)
        }
        var progress: Double? {
            let total = Double(totalCount)
            guard total > 0 else { return nil }
            guard !operations.contains(where: { $0.isActive && $0.progress == nil }) else { return nil }
            let completedWeight = operations.reduce(0.0) { sum, op in
                sum + (op.isActive ? (op.progress ?? 0.0) : 1.0)
            }
            return min(1.0, max(0.0, completedWeight / total))
        }
        var summary: String {
            let completed = operations.filter { $0.state == .completed }.count
            let cancelled = operations.filter { $0.state == .cancelled }.count
            var parts = ["\(finishedCount) of \(totalCount) tasks finished"]
            if completed > 0 { parts.append("\(completed) completed") }
            if failureCount > 0 { parts.append("\(failureCount) failed") }
            if cancelled > 0 { parts.append("\(cancelled) cancelled") }
            return parts.joined(separator: " · ")
        }
    }

    var notificationGroups: [NotificationGroup] {
        var groups: [NotificationGroup] = []
        for operation in operations {
            if let index = groups.lastIndex(where: {
                $0.title == operation.category && operation.timestamp.timeIntervalSince($0.operations.last!.timestamp) < 300
            }) {
                groups[index].operations.append(operation)
            } else {
                groups.append(NotificationGroup(id: operation.id, title: operation.category, operations: [operation]))
            }
        }
        return groups.reversed()
    }

    private static func notificationCategory(_ label: String) -> String {
        let label = label.lowercased()
        if label.contains("import") || label.hasPrefix("adding ") {
            if label.contains("photo") { return "Photo imports" }
            if label.contains("shared") || label.contains("input") { return "Shared imports" }
            return "Imports"
        }
        if label.contains("archiv") || label.contains("link") || label.contains("resolv") { return "Saved links" }
        if label.contains("compress") { return "Media compression" }
        if label.contains("download") { return "Downloads" }
        if label.contains("sync") || label.contains("cloud") { return "Cloud sync" }
        return "Other"
    }

    private func trimHistory() {
        let activeCategories = Set(operations.filter(\.isActive).map(\.category))
        let prunable = operations.filter { !$0.isActive && !activeCategories.contains($0.category) }
        let removed = Set(prunable.prefix(max(0, prunable.count - 50)).map(\.id))
        operations.removeAll { removed.contains($0.id) }
        cancelledOperationIDs.subtract(removed)
    }

    func clearCompleted() {
        let removedIDs = Set(operations.filter { !$0.isActive }.map(\.id))
        operations.removeAll { !$0.isActive }
        cancelledOperationIDs.subtract(removedIDs)
        if operations.isEmpty {
            progress = nil
            status = "Encrypted locally"
        }
    }
}

@MainActor
final class VaultViewModel: ObservableObject {
    private static func recordSharedImportFailure(_ error: Error, stage: String) {
        VaultPrivacyLog.failure("shared import failed", error: error, category: "import-\(stage)")
    }

    private static func isUnreadableLegacySharedFile(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoPermissionError
    }

    func recordImportFailure(_ error: Error, label: String = "Import failed") {
        let nsError = error as NSError
        guard !(error is CancellationError), nsError.code != NSUserCancelledError else { return }
        entryTransferState.fail(label, error: error)
    }

    func recordImportFailure(_ message: String, label: String = "Import failed") {
        entryTransferState.fail(label, error: VaultImportFailure(message: message))
    }
    private enum PendingUndo {
        case trash(Set<UUID>)
        case move([UUID: UUID?])
        case favoriteEntry(UUID, Bool)
        case favoriteFolder(UUID, Bool)
    }

    static let socialLinkSweepOperationKey = "sweep.socialLinks"
    static let sharedInboxOperationKey = "import.sharedInbox"
    static let linkWorkKeyPrefix = "link."

    static func linkWorkOperationKey(_ entryID: UUID) -> String { "\(linkWorkKeyPrefix)\(entryID.uuidString)" }

    /// Link entries are frequently named after their host alone, so an
    /// Activity row would otherwise read "x.com" for hundreds of different
    /// posts. Prefer a real title, then the account/post path from the URL,
    /// and only fall back to the bare host.
    static func operationDisplayName(for entry: VaultEntry, sourceURL: URL?) -> String {
        if let title = entry.linkTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if let sourceURL, let descriptor = linkPathDescriptor(for: sourceURL) {
            return descriptor
        }
        return entry.originalName
    }

    /// Builds "@account · post" style text from a social URL path so each
    /// item in a long sweep is individually identifiable.
    static func linkPathDescriptor(for url: URL) -> String? {
        let host = url.host?.lowercased().replacingOccurrences(of: "www.", with: "") ?? ""
        let components = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        guard !components.isEmpty else { return nil }

        if let account = components.first, components.count == 1 {
            return "\(host)/\(account)"
        }
        // Social post URLs are usually /<account>/<type>/<id>; showing the
        // account plus the trailing identifier stays short but unique.
        if let account = components.first, let identifier = components.last, account != identifier {
            return "\(host)/\(account)/\(identifier)"
        }
        return "\(host)/\(components.joined(separator: "/"))"
    }

    /// Same idea for pending share-extension items, which are also often
    /// named after the host they came from.
    static func operationDisplayName(for metadata: SharedInboxMetadata) -> String {
        if let raw = metadata.sourceURL,
           let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           let descriptor = linkPathDescriptor(for: url) {
            return descriptor
        }
        return metadata.originalName
    }

    static func immediateLinkPayload(
        for url: URL,
        metadata: SharedInboxMetadata
    ) -> ImportPayload {
        ImportPayload(
            data: Data(url.absoluteString.utf8),
            originalName: url.host?.replacingOccurrences(of: "www.", with: "") ?? "Saved Link",
            contentType: .url,
            kind: .link,
            capturedAt: metadata.createdAt,
            sourceURL: metadata.sourceURL ?? url.absoluteString,
            sourceApplication: metadata.sourceApplication
        )
    }

    /// Adds folders staged by an in-flight import pass onto a freshly read
    /// manifest without clobbering folders committed by other work.
    static func mergingFolders(into live: [VaultFolder], pending: [VaultFolder]) -> [VaultFolder] {
        var merged = live
        let existingIDs = Set(live.map(\.id))
        for folder in pending where !existingIDs.contains(folder.id) {
            merged.append(folder)
        }
        return merged
    }

    @Published private(set) var folderURL: URL?
    @Published private(set) var storageKind: VaultStorageKind?
    @Published private(set) var hasVault = false
    @Published private(set) var isUnlocked = false
    private var manifestStorage: VaultManifest = .empty
    private(set) var manifest: VaultManifest {
        get { manifestStorage }
        set { applyManifest(newValue) }
    }
    @Published private(set) var libraryRevision = 0
    @Published private(set) var searchRevision = 0
    @Published private(set) var visibilityRevision = 0
    @Published private(set) var isSearchIndexReady = false
    @Published private(set) var isBusy = false
    @Published private(set) var isRestoringVault = true
    /// Existing vaults stay on a neutral launch surface until device-only
    /// automatic unlock either succeeds or definitively falls back to setup.
    /// This prevents the PIN screen from flashing during a normal launch.
    @Published private(set) var isWaitingForAutomaticUnlock = true
    let entryTransferState = VaultEntryTransferState()
    var syncingEntryIDs: Set<UUID> { entryTransferState.syncingEntryIDs }
    var transferProgress: Double? {
        get { entryTransferState.progress }
        set { entryTransferState.progress = newValue }
    }
    var syncStatus: String {
        get { entryTransferState.status }
        set { entryTransferState.status = newValue }
    }
    @Published private(set) var selectedFolderID: UUID? {
        didSet {
            guard oldValue != selectedFolderID else { return }
            if isHiddenFolderSelected {
                pauseAutomaticWorkForHiddenBrowsing()
            } else {
                hiddenBrowsingSweepTask?.cancel()
                hiddenBrowsingSweepTask = nil
                // Only leaving a hidden folder lifts the pause. Resuming on every
                // folder tap rescanned the whole manifest on the main actor.
                let leftHiddenFolder = oldValue
                    .flatMap { foldersByID[$0] }
                    .map(folderIsInHiddenHierarchy) ?? false
                if leftHiddenFolder { resumeDeferredCompression() }
            }
        }
    }
    @Published private(set) var unlockedFolderIDs: Set<UUID> = [] {
        didSet {
            guard oldValue != unlockedFolderIDs else { return }
            refreshVisibilityIndex()
            tagCounts.removeAll(keepingCapacity: true)
            scheduleRebuildLibraryIndex()
        }
    }
    @Published var errorMessage: String? {
        didSet {
            guard let message = errorMessage, !message.isEmpty else { return }
            // A name collision during a download, import, or move is not a
            // failure the user should answer: the vault already holds the
            // item, so keep it, route the new copy to Duplicates, and stay
            // quiet. Clearing the message here stops the global alert from
            // presenting; the failure is still captured in the log.
            if message.localizedCaseInsensitiveContains("same name")
                || message.localizedCaseInsensitiveContains("already exists") {
                VaultPrivacyLog.error("suppressed duplicate-name alert: \(message)", category: "ui")
                statusMessage = "Skipped an item that already exists in your vault."
                errorMessage = nil
                return
            }
            // Central capture point: everything the user is told about a
            // failure is also recorded in the anonymous diagnostics log.
            VaultPrivacyLog.error("user-facing failure: \(message)", category: "ui")
        }
    }
    @Published var statusMessage: String?
    @Published private(set) var requiresSessionAuthentication = false
    @Published private(set) var recoveryCode: String?
    /// Raised after an unlock while the vault still stores a PIN-wrapped key,
    /// or while an issued recovery code has never been typed back.
    @Published var isRecoveryCodeCheckPresented = false
    private static let unconfirmedRecoveryVaultKey = "security.unconfirmedRecoveryVaultID"
    @Published private(set) var healthReport: VaultHealthReport?
    @Published private(set) var integrityReport: VaultIntegrityReport?
    @Published private(set) var isVerifyingIntegrity = false
    @Published private(set) var integrityProgress: Double?
    @Published private(set) var storageBreakdown: VaultStorageBreakdown?
    /// Encrypted bytes sitting in the iCloud mirror that no retained entry
    /// references. Non-nil only for iCloud storage once measured.
    @Published private(set) var strandedCloudStorage: (fileCount: Int, byteCount: Int64)?
    /// Local versus cloud-only bodies, so Settings can show what the reclaim
    /// layer is actually holding back without re-deriving it from health.
    @Published private(set) var cloudOffloadSummary: VaultStorageReclaimService.Summary?
    @Published private(set) var isReclaimingCloudStorage = false
    var isCloudBackedStorage: Bool {
        storageKind == .iCloudContainer && cloudFolderURL != nil
    }
    private var forcedOffloadEntryIDs: Set<UUID> = []
    @Published private(set) var isExportingBackup = false
    @Published private(set) var backupProgress: Double?
    @Published private(set) var undoLabel: String?
    @Published private(set) var undoToastRevision = 0
    @Published private(set) var isOCRIndexing = false
    @Published private(set) var ocrIndexProgress: Double?
    @Published private(set) var ocrIndexStatus: String?
    @Published private(set) var isTranscribing = false
    @Published private(set) var transcriptionProgress: Double?
    @Published private(set) var transcriptionStatus: String?
    /// Set when iOS reports the screen is being captured or recorded while a
    /// session is unlocked. Purely advisory: content is never withheld, but the
    /// user is told, because a vault that leaks silently is worse than one that
    /// says so.
    @Published private(set) var isScreenCaptured = false
    /// Search text requested by a Shortcuts intent, consumed by the home view.
    @Published var pendingSearchQuery: String?
    @Published var pendingMangaResume: MangaReadingResume?

    private var config: VaultConfig?
    private var linkeeperImportTask: Task<Void, Never>?
    private var vaultSessionID = UUID()
    private var key: SymmetricKey? {
        didSet { vaultSessionID = UUID() }
    }
    var semanticIndexAccess: (folderURL: URL, key: SymmetricKey, vaultID: UUID)? {
        guard let folderURL, let key, let vaultID = config?.vaultId else { return nil }
        return (folderURL, key, vaultID)
    }
    /// The active vault directory is always local app storage. In iCloud
    /// mode this is the background mirror target, never the import path.
    private var cloudFolderURL: URL?
    private var thumbnailPrefetchOrder: [UUID] = []
    private var thumbnailRequestTicket: UInt64 = 0
    private var thumbnailPrefetchPositions: [UUID: Int] = [:]
    private var thumbnailPrefetchRequestedIDs = Set<UUID>()
    private let thumbnailPrefetcher = VaultThumbnailPrefetcher()
    private var previewCache = BoundedCache<UUID, URL>(limit: 12)
    private var previewRequestTasks: [UUID: Task<URL, Error>] = [:]
    private var previewRequestConsumers: [UUID: Set<UUID>] = [:]
    private var thumbnailCache = BoundedCache<UUID, URL>(limit: 1_000)
    private var comicPageCache = BoundedCache<String, URL>(limit: 200)
    private var comicPagePathsCache = BoundedCache<UUID, [String]>(limit: 12)
    private var comicPagePathsRequestTasks: [UUID: Task<[String], Error>] = [:]
    private var comicPageRequestTasks: [String: Task<URL?, Never>] = [:]
    // Two wide: extraction writes plaintext page files (bitmaps have their own
    // gate), and one lane of background prefetch alongside the visible page
    // keeps the 40-page runway from filling strictly serially. The gate is
    // priority-aware, so a newly visible page still jumps the queue.
    private let comicPageWorkGate = VaultThumbnailWorkGate(limit: 2)
    private var thumbnailBackfillTasks: [UUID: Task<Void, Never>] = [:]
    private var thumbnailBackfillCancellationTasks: [UUID: Task<Void, Never>] = [:]
    private var linkMetadataFetches: Set<UUID> = []
    private var pageArchivesInFlight = Set<UUID>()
    private var linkMetadataTasks: [UUID: Task<Void, Never>] = [:]
    private var linkMetadataRetryAfter: [UUID: Date] = VaultViewModel.loadLinkMetadataRetrySchedule()
    private var entriesByID: [UUID: VaultEntry] = [:]
    private var searchDocumentsByID: [UUID: VaultSearchDocument] = [:]
    private var searchReuseKeysByID: [UUID: VaultSearchReuseKey] = [:]
    private var searchIndexedFolders: [VaultFolder] = []

    var libraryQuerySnapshot: VaultLibraryQuerySnapshot {
        VaultLibraryQuerySnapshot(
            manifest: manifest,
            foldersByID: foldersByID,
            activeEntriesByFolderID: activeEntriesByFolderID,
            childFolderIDsByParent: childFolderIDsByParent,
            visibleFolderIDs: aggregateVisibleFolderIDs,
            hiddenFolderIDs: hiddenHierarchyFolderIDs,
            lockedFolderIDs: lockedHierarchyFolderIDs,
            searchDocuments: searchDocumentsByID,
            searchReuseKeys: searchReuseKeysByID
        )
    }
    private(set) var tagCounts: [String: Int] = [:]
    private var activeEntriesByFolderID: [UUID: [VaultEntry]] = [:]
    private var foldersByID: [UUID: VaultFolder] = [:]
    private var childFolderIDsByParent: [UUID: [UUID]] = [:]
    private var hiddenHierarchyFolderIDs: Set<UUID> = []
    private var lockedHierarchyFolderIDs: Set<UUID> = []
    private var concealedHierarchyFolderIDs: Set<UUID> = []
    private var aggregateVisibleFolderIDs: Set<UUID> = []
    private(set) var folderItemCounts: [UUID: Int] = [:]
    private var activeFavoriteEntries: [VaultEntry] = []
    private var bunkrSourceURLs: [UUID: URL] = [:]
    private var nonBunkrLinkIDs: Set<UUID> = []
    private var activeLinkEntriesByFolderID: [UUID?: [VaultEntry]] = [:]
    private var folderPlainByteCounts: [UUID: Int64] = [:]
    private var libraryIndexTask: Task<Void, Never>?
    private var libraryIndexGeneration = 0
    private var isApplyingPreparedLibraryIndex = false
    private var uploadMonitorTask: Task<Void, Never>?
    private var entryUploadMonitorTask: Task<Void, Never>?
    private var cloudSyncTask: Task<Void, Never>?
    private var cloudSyncGeneration = 0
    private var cloudOffloadTask: Task<Void, Never>?
    private var cloudReclaimWork: Task<VaultStorageReclaimService.Outcome, Error>?
    private var activeCloudHydrationCount = 0
    private var cloudOffloadBackgroundTask = UIBackgroundTaskIdentifier.invalid
    /// Access times are accumulated here and folded into the manifest in
    /// batches. Opening a grid of photos would otherwise rewrite the encrypted
    /// index once per cell.
    private var accessJournal: [UUID: Date] = [:]
    private var accessJournalFlushTask: Task<Void, Never>?
    private var pendingRestoredEntryIDs = Set<UUID>()
    private var restoredEntriesFlushTask: Task<Void, Never>?
    private var hiddenBrowsingSweepTask: Task<Void, Never>?
    private var maintenanceObserver: NSObjectProtocol?
    private var pendingMaintenanceTask: BGTask?
    private var isRunningBackgroundLibraryPass = false
    /// The library queue can drain while iOS has granted background time, not
    /// only while the app is on screen.
    private var canRunLibraryWork: Bool {
        isRunningBackgroundLibraryPass || UIApplication.shared.applicationState == .active
    }
    /// Access is written back only when it moved by more than this, so opening
    /// the same item repeatedly does not rewrite the encrypted index.
    private static let accessJournalGranularity: TimeInterval = 60 * 60
    private let thumbnailPipeline = VaultThumbnailPipeline()
    private let thumbnailBackfillLimiter = VaultThumbnailWorkGate(limit: 1)
    private let importGate = VaultImportGate()
    private let preparedImportCommitGate = VaultImportGate()
    private var localImportLimiter = VaultLocalImportLimiter()
    private var localImportBatchCount = 0
    private var deferredCompressionTask: Task<Void, Never>?
    private var compactEncodingTask: Task<Void, Never>?
    private var deferredCompressionBackgroundTask = UIBackgroundTaskIdentifier.invalid
    private var deferredCompressionItemTasks: [UUID: Task<Void, Never>] = [:]
    private var mediaImportBatchCount = 0
    private var manifestPublishPending = false
    private var autoDownloadTasks: [UUID: Task<Void, Never>] = [:]
    private var videoDownloadTasks: [UUID: Task<Void, Never>] = [:]
    private var bunkrDownloadTasks: [String: Task<Bool, Never>] = [:]
    private var cancelledEntryDownloads: Set<UUID> = []
    private var cancelledFolderDownloadTokens: Set<UUID> = []
    private var activeEntryHydrationTasks: [UUID: Task<Void, Error>] = [:]
    private var activeFolderHydrationTasks: [UUID: Task<Void, Error>] = [:]
    private let backgroundLinkCommitGate = VaultImportGate()
    private let linkMetadataLimiter = VaultConcurrencyLimiter(limit: 4)
    private let mediaDownloadLimiter = VaultConcurrencyLimiter(limit: 2)
    private let cloudHydrationLimiter = VaultCloudHydrationLimiter()
    /// Thumbnail hydration gets its own lanes so a bulk body download holding
    /// every body slot cannot leave visible cells without their previews.
    private let thumbnailHydrationLimiter = VaultThumbnailWorkGate(limit: 4)
    private let ocrWorkLimiter = VaultConcurrencyLimiter(limit: 1)
    private let xRequestLimiter = VaultConcurrencyLimiter(limit: 1)
    private let xRequestPacer = VaultRequestPacer(minimumInterval: .seconds(3))
    private let manifestWriter = VaultManifestWriter()
    private var manifestGeneration = 0
    private var deferredManifestSaveTask: Task<Void, Never>?
    private var foregroundInboxRetryTask: Task<Void, Never>?
    private var sharedInboxDrainTask: Task<Void, Never>?
    private var committedSharedInboxEntryIDs: [UUID: UUID] = [:]
#if DEBUG
    var testDeferredSharedLinkResolver: (@MainActor (VaultEntry) async -> ImportPayload?)?
    var testSocialArchiveResolver: (@MainActor (URL) async -> ImportPayload?)?
    var testManifestPersistFailureCount = 0
#endif
    private var socialLinkMigrationTask: Task<Void, Never>?
    private var activationInFlight = false
    private var isDrainingSharedInbox = false
    private var sessionBiometricCheckInFlight = false
    private var pendingUndo: PendingUndo?
    private var hiddenFolderBackgroundedAt: Date?
    /// Session lock bookkeeping. `sessionBackgroundedAt` is cleared as soon as
    /// activation decides whether re-authentication is required.
    private var sessionBackgroundedAt: Date?
    private var lastInteractionAt: Date?
    private var idleLockTask: Task<Void, Never>?
    private var ocrIndexTask: Task<Void, Never>?
    private var transcriptionTask: Task<Void, Never>?
    private var ocrEntryTasks: [UUID: Task<Void, Never>] = [:]

    init() {
        // iOS wakes the app through a background processing task to run
        // maintenance. The vault key only exists while a session is unlocked,
        // so a run that arrives while locked completes without touching data.
        maintenanceObserver = NotificationCenter.default.addObserver(
            forName: ContextBackgroundMaintenance.storageReclaimRequest,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let claim = notification.object as? ContextBackgroundMaintenance.Claim
            Task { @MainActor [weak self] in
                await self?.runBackgroundMaintenance(claim: claim)
            }
        }
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-ui-testing") || arguments.contains("-ui-testing-content") {
            configureUITestFixture(includeContent: arguments.contains("-ui-testing-content"))
            isRestoringVault = false
            return
        }
        entryTransferState.onCancelAll = { [weak self] in
            self?.cancelAllDeferredCompression()
        }
        useDefaultICloudLocation()
    }

    func undoLastAction() {
        guard let action = pendingUndo else { return }
        pendingUndo = nil
        undoLabel = nil
        switch action {
        case .trash(let ids):
            restoreFromTrash(entryIDs: ids)
        case .move(let destinations):
            restoreMoveDestinations(destinations)
        case .favoriteEntry(let id, let previous):
            guard let entry = entry(withID: id) else { return }
            setFavorite(previous, for: entry, registersUndo: false)
        case .favoriteFolder(let id, let previous):
            guard let folder = folder(withID: id) else { return }
            setFavorite(previous, for: folder, registersUndo: false)
        }
    }

    private func registerUndo(_ action: PendingUndo, label: String = "Undo") {
        pendingUndo = action
        undoLabel = label
        switch action {
        case .trash, .move: undoToastRevision &+= 1
        case .favoriteEntry, .favoriteFolder: break
        }
    }

    var duplicateReviewEntries: [VaultEntry] {
        manifest.entries.filter { $0.deletedAt == nil && $0.ephemeralDuplicate }
    }

    /// A vault whose config still holds a PIN-wrapped key. That copy stays
    /// until the user confirms their recovery code.
    var hasRetirablePIN: Bool { config?.wrappedMasterKeyBase64 != nil }

    /// Issues a new recovery code, which immediately replaces the old one. It
    /// is marked unconfirmed until typed back, so a code the user never saved
    /// is asked about again on the next unlock instead of silently becoming
    /// the only way in.
    func generateRecoveryCode() async -> String? {
        guard let folderURL, let key else { return nil }
        isBusy = true
        defer { isBusy = false }
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try VaultStore.createRecoveryCode(in: folderURL, key: key)
            }.value
            config = result.0
            recoveryCode = result.1
            UserDefaults.standard.set(result.0.vaultId.uuidString, forKey: Self.unconfirmedRecoveryVaultKey)
            scheduleICloudUploadMonitoring()
            return result.1
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Checks the typed code against the stored recovery copy. For vaults that
    /// still carry a PIN-wrapped key, a match is also what deletes it.
    func confirmRecoveryCode(_ code: String) async -> Bool {
        guard let folderURL, let key else { return false }
        isBusy = true
        defer { isBusy = false }
        do {
            let updated = try await Task.detached(priority: .userInitiated) {
                try VaultStore.retirePIN(in: folderURL, key: key, recoveryCode: code)
            }.value
            config = updated
            recoveryCode = nil
            isRecoveryCodeCheckPresented = false
            UserDefaults.standard.removeObject(forKey: Self.unconfirmedRecoveryVaultKey)
            scheduleICloudUploadMonitoring()
            statusMessage = "Recovery code confirmed."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Only a vault that still has its PIN can defer the check; the PIN is
    /// the fallback in the meantime.
    func postponeRecoveryCodeCheck() {
        guard hasRetirablePIN else { return }
        isRecoveryCodeCheckPresented = false
    }

    func clearDisplayedRecoveryCode() { recoveryCode = nil }

    /// Consumes a pending error so a presented sheet can show it inline. The
    /// app-level alert cannot appear above a sheet, so an uncleared message
    /// would otherwise surface only after the sheet is dismissed.
    func takeErrorMessage() -> String? {
        defer { errorMessage = nil }
        return errorMessage
    }

    func checkStorageHealth() async {
        guard let folderURL else { return }
        let snapshot = manifest
        do {
            healthReport = try await Task.detached(priority: .utility) {
                try VaultStore.healthReport(in: folderURL, manifest: snapshot)
            }.value
            storageBreakdown = try await Task.detached(priority: .utility) {
                try VaultStore.storageBreakdown(in: folderURL, manifest: snapshot)
            }.value
        } catch {
            errorMessage = error.localizedDescription
        }
        await measureStrandedCloudStorage()
        await refreshCloudOffloadSummary()
    }

    /// Measures mirror-only waste. The local breakdown cannot see it, which is
    /// how an iCloud vault grows far past the size of its local library.
    private func measureStrandedCloudStorage() async {
        guard storageKind == .iCloudContainer, let cloudRoot = cloudFolderURL, isUnlocked else {
            strandedCloudStorage = nil
            return
        }
        let retained = VaultSyncService.mirrorBlobNames(for: manifest.entries)
        let measured = await Task.detached(priority: .utility) {
            VaultSyncService.strandedMirrorBytes(cloudRoot: cloudRoot, retainedBlobNames: retained)
        }.value
        strandedCloudStorage = measured.fileCount == 0 ? nil : measured
    }

    /// Deletes mirror objects the vault no longer retains. Local files and the
    /// local trash are untouched, so trashed items stay restorable.
    func reclaimStrandedCloudStorage() async {
        guard storageKind == .iCloudContainer, let cloudRoot = cloudFolderURL, isUnlocked else { return }
        let retained = VaultSyncService.mirrorBlobNames(for: manifest.entries)
        isBusy = true
        defer { isBusy = false }
        do {
            let result = try await Task.detached(priority: .utility) {
                try VaultSyncService.pruneStrandedMirrorObjects(cloudRoot: cloudRoot, retainedBlobNames: retained)
            }.value
            statusMessage = result.removedFileCount == 0
                ? "The iCloud mirror was already current."
                : "Removed \(ByteCountFormatter.string(fromByteCount: result.copiedByteCount, countStyle: .file)) from iCloud."
            await measureStrandedCloudStorage()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Local storage reclaim

    /// Gives back local space for bodies the user has not opened recently.
    ///
    /// Nothing is removed until a same-size, fully uploaded copy exists in the
    /// iCloud mirror, so deleting locally can never remove the last copy.
    /// Offloaded items keep their encrypted thumbnail, which is why the
    /// library still browses normally and only downloads on open.
    func reclaimCloudBackedStorage(force: Bool = false) async {
        guard storageKind == .iCloudContainer,
              let folderURL,
              let cloudRoot = cloudFolderURL,
              isUnlocked,
              !isReclaimingCloudStorage,
              activeCloudHydrationCount == 0 else { return }
        guard VaultCloudOffload.isEnabled() || force else { return }
        guard VaultStorageReclaimService.hasCloudMirror(cloudRoot: cloudRoot) else { return }
        let retentionDays = VaultCloudOffloadRetention.current().days
        let budgetByteCount = VaultOffloadBudget.current().byteCount
        guard retentionDays != nil || budgetByteCount != nil else {
            await refreshCloudOffloadSummary()
            return
        }
        guard mediaImportBatchCount == 0,
              localImportBatchCount == 0,
              deferredCompressionTask == nil,
              !isExportingBackup,
              !isVerifyingIntegrity else { return }

        isReclaimingCloudStorage = true
        defer { isReclaimingCloudStorage = false }
        // Access recorded during this session has to land before the window is
        // judged, or an item read a minute ago would look untouched.
        flushAccessJournal()
        let snapshot = manifest
        let forcedIDs = forcedOffloadEntryIDs
        forcedOffloadEntryIDs = []
        let operationID = entryTransferState.log(
            "Freeing up local storage",
            detail: "Checking which local copies are safely stored in iCloud",
            progress: 0,
            systemImage: "icloud.and.arrow.up",
            cancellation: { [weak self] in self?.cloudReclaimWork?.cancel() }
        )
        let onProgress = operationProgressHandler(for: operationID)
        do {
            let work = Task.detached(priority: .utility) {
                try VaultStorageReclaimService.offload(
                    entries: snapshot.entries,
                    folderURL: folderURL,
                    cloudRoot: cloudRoot,
                    retentionDays: retentionDays,
                    budgetByteCount: budgetByteCount,
                    forceOffloadEntryIDs: forcedIDs,
                    onProgress: onProgress
                )
            }
            cloudReclaimWork = work
            defer { cloudReclaimWork = nil }
            let outcome = try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
            if Task.isCancelled {
                entryTransferState.finishCancellation(operationID)
            } else if isUnlocked {
                applyCloudOffload(outcome, operationID: operationID)
            } else {
                // The session locked while the pass ran. The bodies are gone,
                // and the manifest simply keeps a stale flag that the next
                // pass corrects, so nothing needs writing here.
                VaultPrivacyLog.event("local storage reclaim finished while locked", category: "storage")
            }
        } catch is CancellationError {
            entryTransferState.finishCancellation(operationID)
            forcedOffloadEntryIDs.formUnion(forcedIDs)
        } catch {
            entryTransferState.fail(operationID, error: error)
            VaultPrivacyLog.failure("local storage reclaim failed", error: error, category: "storage")
        }
        await refreshCloudOffloadSummary()
    }

    func setPinnedLocally(_ pinned: Bool, for entry: VaultEntry) {
        updateEntries(ids: [entry.id]) { $0.pinnedLocally = pinned ? true : nil }
        guard !pinned else {
            Task { await downloadEntry(entry, userInitiated: true) }
            return
        }
        forcedOffloadEntryIDs.insert(entry.id)
        startBackgroundCloudOffload()
    }

    private func applyCloudOffload(
        _ outcome: VaultStorageReclaimService.Outcome,
        operationID: UUID
    ) {
        guard !outcome.offloadedEntryIDs.isEmpty else {
            let detail = outcome.deferredEntryCount > 0
                ? "Waiting on iCloud to finish uploading"
                : "Everything on this iPhone was used recently"
            entryTransferState.complete(operationID, label: "Nothing to free up", detail: detail)
            return
        }
        let ids = Set(outcome.offloadedEntryIDs)
        let offloadedAt = outcome.checkedAt
        updateEntries(ids: ids) { entry in
            entry.offloadedAt = offloadedAt
        }
        releaseDecryptedCopies(of: ids)
        let size = ByteCountFormatter.string(fromByteCount: outcome.reclaimedByteCount, countStyle: .file)
        let noun = ids.count == 1 ? "item" : "items"
        statusMessage = "Freed \(size) · \(ids.count) \(noun) now download on open."
        entryTransferState.complete(
            operationID,
            label: "Freed \(size)",
            detail: "\(ids.count) \(noun) will download when opened"
        )
        VaultPrivacyLog.event("offloaded local bodies", category: "storage")
    }

    /// Drops decrypted scratch copies of bodies that just left the device.
    /// They live in the temporary directory, but leaving them behind would
    /// mean the space was never actually reclaimed.
    private func releaseDecryptedCopies(of ids: Set<UUID>) {
        var urls: [URL] = []
        for id in ids {
            if let cached = previewCache.removeValue(forKey: id) { urls.append(cached) }
        }
        guard !urls.isEmpty else { return }
        Task.detached(priority: .utility) {
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Local versus cloud-only bodies, for the storage screen.
    private func refreshCloudOffloadSummary() async {
        guard let folderURL, isUnlocked else {
            cloudOffloadSummary = nil
            return
        }
        let snapshot = manifest
        cloudOffloadSummary = await Task.detached(priority: .utility) {
            VaultStorageReclaimService.summary(entries: snapshot.entries, folderURL: folderURL)
        }.value
    }

    /// Records that the user actually looked at an item, which is what keeps
    /// its local body inside the retention window.
    func noteEntryAccessed(_ entryID: UUID) {
        let date = Date()
        guard let entry = manifest.entries.first(where: { $0.id == entryID }) else { return }
        if let existing = entry.lastAccessedAt,
           date.timeIntervalSince(existing) <= Self.accessJournalGranularity {
            return
        }
        // Buffer the touch and fold many entries into one manifest save;
        // saving here would rewrite the encrypted index once per opened cell.
        accessJournal[entryID] = date
        scheduleAccessJournalFlush()
    }

    /// Folds recorded access into the manifest. Batched, because opening a
    /// folder of photos would otherwise rewrite the encrypted index once per
    /// cell, and forced before a reclaim pass, which is the only reader that
    /// needs fresh timestamps.
    func flushAccessJournal() {
        accessJournalFlushTask?.cancel()
        accessJournalFlushTask = nil
        guard isUnlocked, !accessJournal.isEmpty else { return }
        let recorded = accessJournal
        accessJournal.removeAll(keepingCapacity: true)

        var knownDates: [UUID: Date?] = [:]
        for entry in manifest.entries { knownDates[entry.id] = entry.lastAccessedAt }
        let granularity = Self.accessJournalGranularity
        let meaningful = recorded.filter { id, date in
            guard let existing = knownDates[id] else { return false }
            guard let existing else { return true }
            return date.timeIntervalSince(existing) > granularity
        }
        guard !meaningful.isEmpty else { return }
        updateEntries(ids: Set(meaningful.keys)) { entry in
            guard let date = meaningful[entry.id] else { return }
            if let existing = entry.lastAccessedAt, date.timeIntervalSince(existing) <= granularity { return }
            entry.lastAccessedAt = date
        }
    }

    private func scheduleAccessJournalFlush() {
        guard accessJournalFlushTask == nil else { return }
        accessJournalFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(300))
            guard let self, !Task.isCancelled else { return }
            self.accessJournalFlushTask = nil
            self.flushAccessJournal()
        }
    }

    /// Clears the cloud-only flag for entries whose body is back on device.
    /// Downloads finish one at a time, so restorations are batched and applied
    /// to the indexes in place; republishing the manifest per download rebuilt
    /// the whole library index and every visible view each time.
    private func markLocalCopiesRestored(entryIDs: Set<UUID>) {
        guard !entryIDs.isEmpty else { return }
        let now = Date()
        for id in entryIDs { accessJournal[id] = now }
        scheduleAccessJournalFlush()
        pendingRestoredEntryIDs.formUnion(entryIDs)
        guard restoredEntriesFlushTask == nil else { return }
        restoredEntriesFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            self.restoredEntriesFlushTask = nil
            self.applyRestoredLocalCopies()
        }
    }

    private func applyRestoredLocalCopies() {
        let ids = pendingRestoredEntryIDs
        pendingRestoredEntryIDs.removeAll()
        guard isUnlocked, !ids.isEmpty else { return }
        var updated = manifestStorage
        var changed: [VaultEntry] = []
        for index in updated.entries.indices
        where updated.entries[index].offloadedAt != nil && ids.contains(updated.entries[index].id) {
            updated.entries[index].offloadedAt = nil
            changed.append(updated.entries[index])
        }
        guard !changed.isEmpty else { return }
        updated.updatedAt = Date()
        manifestStorage = updated
        changed.forEach(replaceIndexedEntry)
        scheduleDeferredManifestPersistence()
    }

    /// Runs one reclaim pass while iOS still lets the app finish its work.
    private func startBackgroundCloudOffload() {
        guard storageKind == .iCloudContainer,
              isUnlocked,
              VaultCloudOffload.isEnabled(),
              VaultCloudOffloadRetention.current().days != nil || VaultOffloadBudget.current().byteCount != nil,
              cloudOffloadBackgroundTask == .invalid else { return }
        cloudOffloadBackgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "Free up local storage"
        ) { [weak self] in
            Task { @MainActor [weak self] in
                self?.cloudOffloadTask?.cancel()
                self?.endCloudOffloadBackgroundTask()
            }
        }
        cloudOffloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.reclaimCloudBackedStorage()
            self.cloudOffloadTask = nil
            self.endCloudOffloadBackgroundTask()
        }
    }

    private func endCloudOffloadBackgroundTask() {
        guard cloudOffloadBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(cloudOffloadBackgroundTask)
        cloudOffloadBackgroundTask = .invalid
    }

    /// Entry point for the background processing task. A run that arrives while
    /// the vault is locked has no key to read the index with, so it finishes
    /// immediately and waits for the next opportunity.
    private func runBackgroundMaintenance(claim: ContextBackgroundMaintenance.Claim?) async {
        guard let task = claim?.take() else { return }
        pendingMaintenanceTask = task
        task.expirationHandler = { [weak self] in
            Task { @MainActor [weak self] in
                self?.cloudOffloadTask?.cancel()
                self?.cancelBackgroundLibraryPass()
                self?.finishMaintenanceTask(success: false)
            }
        }
        guard isUnlocked else {
            finishMaintenanceTask(success: false)
            return
        }
        await reclaimCloudBackedStorage()
        await runBackgroundLibraryPass()
        finishMaintenanceTask(success: true)
    }

    /// Re-encodes the library while iOS grants background time. Progress is
    /// persisted per item, so an expired grant resumes on the next run.
    private func runBackgroundLibraryPass() async {
        guard VaultStorageOptimization.isEnabled(), isUnlocked, !requiresSessionAuthentication,
              !isHiddenFolderSelected, pendingMaintenanceTask != nil else { return }
        queueLibraryOptimization()
        isRunningBackgroundLibraryPass = true
        resumeDeferredCompression()
        let mediaPass = deferredCompressionTask
        let documentPass = compactEncodingTask
        await mediaPass?.value
        await documentPass?.value
    }

    private func cancelBackgroundLibraryPass() {
        isRunningBackgroundLibraryPass = false
        deferredCompressionTask?.cancel()
        compactEncodingTask?.cancel()
    }

    /// Completes the pending background task exactly once. The expiry handler
    /// and the normal return path both land here, so a deadline that fires
    /// mid-pass cannot double-complete it.
    private func finishMaintenanceTask(success: Bool) {
        isRunningBackgroundLibraryPass = false
        guard let task = pendingMaintenanceTask else { return }
        pendingMaintenanceTask = nil
        task.setTaskCompleted(success: success)
    }

    /// Decrypts stored blobs and authenticates their AES-GCM tags. A quick
    /// check samples the most recent imports; a full check reads everything.
    func verifyIntegrity(full: Bool) async {
        guard let folderURL, let key, !isVerifyingIntegrity else { return }
        isVerifyingIntegrity = true
        integrityProgress = 0
        defer {
            isVerifyingIntegrity = false
            integrityProgress = nil
        }
        let snapshot = manifest
        let limit = full ? nil : 40
        let progressBox = VaultProgressBox()
        let monitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, self.isVerifyingIntegrity else { return }
                self.integrityProgress = await progressBox.value
            }
        }
        defer { monitor.cancel() }

        do {
            let report = try await Task.detached(priority: .utility) {
                try VaultStore.verifyIntegrity(
                    in: folderURL,
                    manifest: snapshot,
                    key: key,
                    sampleLimit: limit,
                    progress: { value in Task { await progressBox.set(value) } }
                )
            }.value
            integrityReport = report
            if report.isHealthy {
                statusMessage = report.wasSampled
                    ? "Verified \(report.verifiedCount) recent items. All decrypted correctly."
                    : "Verified all \(report.verifiedCount) items. All decrypted correctly."
            } else {
                statusMessage = "\(report.failedEntryIDs.count) item(s) could not be decrypted."
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Imports a freshly recorded voice memo and transcribes it immediately —
    /// recording is explicitly user initiated, exactly like Transcribe Library.
    func importVoiceMemo(_ payload: ImportPayload) async -> Bool {
        guard await importPayloads([payload], destinationFolderID: selectedFolderID) else { return false }
        if let entry = manifest.entries.first(where: {
            $0.originalName == payload.originalName && $0.kind == .audio && $0.deletedAt == nil
        }) {
            statusMessage = "Transcribing memo…"
            await transcribeEntry(entry)
        }
        return true
    }

    /// Transcribes a single entry on demand and stores the transcript in the
    /// encrypted manifest, mirroring the batch library pass.
    func transcribeEntry(_ entry: VaultEntry) async {
        guard isUnlocked,
              entry.deletedAt == nil,
              !entry.ephemeralDuplicate,
              entry.transcriptVersion != VaultTranscriptionService.currentVersion,
              VaultTranscriptionService.supports(entry.contentType) else { return }
        guard let url = await previewURL(for: entry) else { return }
        let text = await VaultTranscriptionService.transcribe(url: url)
        mutateManifestAndPersist(syncMessage: text == nil ? "Transcription unavailable for this recording" : "Added encrypted transcript") { manifest in
            guard let index = manifest.entries.firstIndex(where: { $0.id == entry.id && $0.blobName == entry.blobName }) else { return }
            manifest.version = max(manifest.version, 4)
            manifest.entries[index].transcriptText = text
            manifest.entries[index].transcriptIndexedAt = Date()
            manifest.entries[index].transcriptVersion = VaultTranscriptionService.currentVersion
        }
    }

    /// Re-checks a small batch of saved links so dead references surface
    /// instead of accumulating silently. Honors the link-preview privacy
    /// toggle: if the user does not want Context contacting sites, it doesn't.
    func refreshStaleLinkHealth() async {
        guard isUnlocked else { return }
        let allowsNetwork = UserDefaults.standard.object(forKey: "privacy.fetchLinkPreviews") as? Bool ?? true
        guard allowsNetwork else { return }

        let candidates = Array(
            VaultLinkHealthService.candidates(in: manifest.entries)
                .prefix(VaultLinkHealthService.batchLimit)
        )
        guard !candidates.isEmpty else { return }

        // Checked concurrently with a small cap: serial checks made the batch
        // take the SUM of up-to-20s timeouts instead of the MAX, and the
        // single manifest write at the end kept results out of reach of an
        // app suspension until every link answered.
        let checked = await withTaskGroup(
            of: (VaultEntry, VaultLinkHealthService.Result?).self
        ) { group in
            var iterator = candidates.makeIterator()
            var collected: [(VaultEntry, VaultLinkHealthService.Result?)] = []
            func addNext() {
                guard let entry = iterator.next() else { return }
                group.addTask {
                    let result = await VaultLinkHealthService.check(entry)
                    return (entry, result)
                }
            }
            for _ in 0..<VaultLinkHealthService.checkConcurrency { addNext() }
            while let pair = await group.next() {
                collected.append(pair)
                addNext()
            }
            return collected
        }
        let results = checked.compactMap { pair in pair.1.map { (entryID: pair.0.id, result: $0) } }
        guard !results.isEmpty else { return }

        var updated = manifest
        let now = Date()
        var changed = false
        for item in results {
            guard let index = updated.entries.firstIndex(where: { $0.id == item.entryID }) else { continue }
            updated.entries[index].linkLastCheckedAt = now
            updated.entries[index].linkLastStatusCode = item.result.statusCode
            updated.entries[index].linkIsUnreachable = item.result.isUnreachable ? true : nil
            changed = true
        }
        guard changed else { return }
        updated.updatedAt = now
        manifest = updated
        persistCurrentManifestInBackground()
    }

    /// Maintained by the off-main library index so toolbar badges never scan
    /// the whole manifest while a view renders.
    private(set) var unreachableLinkCount = 0
    private(set) var duplicateReviewCount = 0

    /// Entries flagged as dead links, oldest check first — the input for the
    /// link-rot autopsy report.
    var unreachableLinkEntries: [VaultEntry] {
        manifest.entries
            .filter { $0.deletedAt == nil && $0.unreachableLink }
            .sorted { ($0.linkLastCheckedAt ?? .distantPast) < ($1.linkLastCheckedAt ?? .distantPast) }
    }

    /// User-initiated re-check of a single dead link from the report sheet.
    func recheckLinkHealth(for entry: VaultEntry) async {
        guard let result = await VaultLinkHealthService.check(entry) else { return }
        var updated = manifest
        guard let index = updated.entries.firstIndex(where: { $0.id == entry.id }) else { return }
        updated.entries[index].linkLastCheckedAt = Date()
        updated.entries[index].linkLastStatusCode = result.statusCode
        updated.entries[index].linkIsUnreachable = result.isUnreachable ? true : nil
        updated.updatedAt = Date()
        manifest = updated
        persistCurrentManifestInBackground()
        if !result.isUnreachable {
            statusMessage = "Link is alive again."
        }
    }

    /// Asks the Wayback Machine to capture a link's target now. The link entry
    /// itself is untouched; the capture lives at archive.org.
    func requestWaybackSnapshot(for entry: VaultEntry) async -> Bool {
        guard let url = VaultLinkHealthService.url(for: entry) else { return false }
        statusMessage = "Requesting a Wayback Machine capture…"
        let accepted = await WaybackMachineService.requestSnapshot(of: url)
        statusMessage = accepted
            ? "Wayback capture requested. The copy usually appears within a few minutes."
            : "The Wayback Machine refused the capture request. It may be rate limiting."
        return accepted
    }

    /// Items the user started but has not finished, most recent first.
    ///
    /// Reading position, elapsed time, and completion were already persisted;
    /// nothing surfaced them, so resuming meant navigating back by memory.
    func continueReadingEntries(limit: Int = 12) -> [VaultEntry] {
        manifest.entries
            .filter { entry in
                guard entry.deletedAt == nil, !entry.ephemeralDuplicate else { return false }
                guard entry.lastReadAt != nil, entry.completedAt == nil else { return false }
                // Only content with a meaningful resume position qualifies.
                let hasPosition = (entry.lastPageIndex ?? 0) > 0 || (entry.lastChapterIndex ?? 0) > 0
                guard hasPosition else { return false }
                return entryCanAppearInAggregate(entry)
            }
            .sorted { ($0.lastReadAt ?? .distantPast) > ($1.lastReadAt ?? .distantPast) }
            .prefix(limit)
            .map { $0 }
    }

    /// Fractional progress through an item, when its length is known.
    func readingProgress(for entry: VaultEntry) -> Double? {
        guard let pageCount = entry.pageCount, pageCount > 1,
              let lastPage = entry.lastPageIndex else { return nil }
        return min(1, max(0, Double(lastPage) / Double(pageCount - 1)))
    }

    /// Permanently deletes trashed items whose retention window has elapsed.
    /// Runs on activation so space is reclaimed without the user remembering
    /// to empty the trash. `.forever` disables it entirely.
    func purgeExpiredTrash() async {
        let retention = VaultTrashRetention.current()
        guard retention.days != nil, isUnlocked else { return }
        let expired = VaultTrashRetention.expiredEntryIDs(
            in: manifest.entries,
            retention: retention
        )
        guard !expired.isEmpty else { return }
        await permanentlyDelete(entryIDs: expired)
        statusMessage = "Removed \(expired.count) expired item\(expired.count == 1 ? "" : "s") from Trash."
    }

    /// Removes encrypted files no manifest entry references.
    func reclaimOrphanedStorage() async {
        guard let folderURL else { return }
        let snapshot = manifest
        do {
            let reclaimed = try await Task.detached(priority: .utility) {
                try VaultStore.removeOrphanedObjects(in: folderURL, manifest: snapshot)
            }.value
            statusMessage = reclaimed > 0
                ? "Reclaimed \(ByteCountFormatter.string(fromByteCount: reclaimed, countStyle: .file))."
                : "No unreferenced files to remove."
            await checkStorageHealth()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Writes a passphrase-protected archive of the whole library.
    func exportBackup(to destination: URL, passphrase: String) async -> Bool {
        guard let folderURL, let key, !isExportingBackup else { return false }
        isExportingBackup = true
        backupProgress = 0
        defer {
            isExportingBackup = false
            backupProgress = nil
        }
        let snapshot = manifest
        let progressBox = VaultProgressBox()
        let monitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, self.isExportingBackup else { return }
                self.backupProgress = await progressBox.value
            }
        }
        defer { monitor.cancel() }

        // A backup must be a complete recovery point, and restoring from it
        // must not depend on the network. Anything that lives only in iCloud
        // is pulled back first, with the reason shown instead of a bare
        // "unreadable item" failure.
        let cloudOnly = manifest.entries.filter {
            $0.deletedAt == nil && !$0.ephemeralDuplicate && $0.offloadedToCloud
        }
        if !cloudOnly.isEmpty {
            guard cloudFolderURL != nil else {
                errorMessage = "Some items live only in iCloud. Reconnect iCloud storage to back them up."
                return false
            }
            statusMessage = "Downloading \(cloudOnly.count) item\(cloudOnly.count == 1 ? "" : "s") from iCloud for the backup…"
            for entry in cloudOnly {
                guard await downloadEntry(entry, userInitiated: true) else {
                    errorMessage = "Couldn’t download everything for the backup, so no backup was written. Try again on a stable connection."
                    return false
                }
            }
        }
        do {
            try await Task.detached(priority: .utility) {
                try VaultBackupService.exportArchive(
                    manifest: snapshot,
                    folderURL: folderURL,
                    key: key,
                    passphrase: passphrase,
                    to: destination,
                    progress: { value in
                        let fraction = value.total == 0 ? 1 : Double(value.completed) / Double(value.total)
                        Task { await progressBox.set(fraction) }
                    }
                )
            }.value
            statusMessage = "Backup written. Keep its passphrase somewhere safe — it cannot be recovered."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Restores an archive additively: restored items are imported as new
    /// entries and never overwrite what is already in the vault.
    func importBackup(from url: URL, passphrase: String) async -> Bool {
        guard folderURL != nil, key != nil else { return false }
        isBusy = true
        defer { isBusy = false }
        do {
            let contents = try await Task.detached(priority: .userInitiated) {
                try VaultBackupService.decodeArchive(at: url, passphrase: passphrase)
            }.value
            let payloads = try VaultBackupService.importPayloads(from: contents)
            guard !payloads.isEmpty else {
                statusMessage = "That backup contained no restorable items."
                return false
            }
            let imported = await importPayloads(
                payloads,
                destinationFolderID: nil,
                restorationFolders: contents.manifest.folders ?? []
            )
            statusMessage = imported
                ? "Restored \(payloads.count) item(s) from backup."
                : "Nothing could be restored from that backup."
            return imported
        } catch {
            recordImportFailure(error, label: "Backup import failed")
            return false
        }
    }

    var ocrEligibleEntryCount: Int {
        manifest.entries.filter {
            $0.deletedAt == nil && !$0.ephemeralDuplicate && VaultOCRService.supports($0.contentType)
        }.count
    }

    var ocrIndexedEntryCount: Int {
        manifest.entries.filter { $0.ocrVersion == VaultOCRService.currentVersion }.count
    }

    /// Indexes existing content only after an explicit user action. It is
    /// intentionally never launched as a whole-library startup migration.
    func indexLibraryOnDevice() {
        guard ocrIndexTask == nil, isUnlocked else { return }
        ocrIndexTask = Task { [weak self] in
            guard let self else { return }
            self.isOCRIndexing = true
            self.ocrIndexProgress = 0
            defer {
                self.isOCRIndexing = false
                self.ocrIndexProgress = nil
                self.ocrIndexTask = nil
            }

            let containsHiddenCandidates = self.manifest.entries.contains {
                $0.deletedAt == nil
                    && $0.ocrVersion != VaultOCRService.currentVersion
                    && VaultOCRService.supports($0.contentType)
                    && self.entryIsInHiddenFolder($0)
            }
            let mayIndexHidden = containsHiddenCandidates
                ? await VaultBiometrics.authenticateHiddenFolders()
                : true
            let candidates = self.manifest.entries.filter {
                $0.deletedAt == nil
                    && !$0.ephemeralDuplicate
                    && $0.ocrVersion != VaultOCRService.currentVersion
                    && VaultOCRService.supports($0.contentType)
                    && (mayIndexHidden || !self.entryIsInHiddenFolder($0))
            }
            guard !candidates.isEmpty else {
                self.ocrIndexStatus = containsHiddenCandidates && !mayIndexHidden
                    ? "Hidden items were not indexed. Face ID is required."
                    : "On-device text index is up to date."
                return
            }

            var pending: [(id: UUID, blobName: String, text: String?)] = []
            var completed = 0
            for entry in candidates {
                guard !Task.isCancelled else { break }
                self.ocrIndexStatus = "Indexing \(entry.originalName) on this device"
                let text: String?
                if let url = await self.previewURL(for: entry), !Task.isCancelled {
                    text = await VaultOCRService.extractText(from: url, contentType: entry.contentType)
                } else {
                    text = nil
                }
                pending.append((entry.id, entry.blobName, text))
                completed += 1
                self.ocrIndexProgress = Double(completed) / Double(candidates.count)
                if pending.count == 4 || completed == candidates.count {
                    let batch = pending
                    pending.removeAll(keepingCapacity: true)
                    self.mutateManifestAndPersist(syncMessage: "Updating encrypted text index") { updated in
                        updated.version = max(updated.version, 4)
                        for result in batch {
                            guard let index = updated.entries.firstIndex(where: {
                                $0.id == result.id && $0.blobName == result.blobName
                            }) else { continue }
                            updated.entries[index].ocrText = result.text
                            updated.entries[index].ocrIndexedAt = Date()
                            updated.entries[index].ocrVersion = VaultOCRService.currentVersion
                        }
                    }
                }
            }
            if Task.isCancelled {
                self.ocrIndexStatus = "On-device indexing paused."
            } else {
                self.ocrIndexStatus = "Indexed \(completed) item\(completed == 1 ? "" : "s") entirely on device."
                self.statusMessage = self.ocrIndexStatus
            }
        }
    }

    func cancelOnDeviceOCRIndexing() {
        ocrIndexTask?.cancel()
    }

    var transcriptionEligibleEntryCount: Int {
        manifest.entries.filter {
            $0.deletedAt == nil
                && !$0.ephemeralDuplicate
                && VaultTranscriptionService.supports($0.contentType)
        }.count
    }

    var transcribedEntryCount: Int {
        manifest.entries.filter { $0.transcriptVersion == VaultTranscriptionService.currentVersion }.count
    }

    /// Transcribes audio and video on this device so recordings become
    /// searchable the same way images and PDFs already are. Explicitly user
    /// initiated, never a startup migration.
    func transcribeLibraryOnDevice() {
        guard transcriptionTask == nil, isUnlocked else { return }
        transcriptionTask = Task { [weak self] in
            guard let self else { return }
            self.isTranscribing = true
            self.transcriptionProgress = 0
            defer {
                self.isTranscribing = false
                self.transcriptionProgress = nil
                self.transcriptionTask = nil
            }

            guard VaultTranscriptionService.isAvailable else {
                self.transcriptionStatus = "On-device speech recognition is not available on this device."
                return
            }
            guard await VaultTranscriptionService.requestAuthorization() else {
                self.transcriptionStatus = "Speech recognition permission is required."
                return
            }

            // Hidden content follows the same rule as OCR indexing.
            let containsHidden = self.manifest.entries.contains {
                $0.deletedAt == nil
                    && $0.transcriptVersion != VaultTranscriptionService.currentVersion
                    && VaultTranscriptionService.supports($0.contentType)
                    && self.entryIsInHiddenFolder($0)
            }
            let mayIndexHidden = containsHidden
                ? await VaultBiometrics.authenticateHiddenFolders()
                : true

            let candidates = self.manifest.entries.filter {
                $0.deletedAt == nil
                    && !$0.ephemeralDuplicate
                    && $0.transcriptVersion != VaultTranscriptionService.currentVersion
                    && VaultTranscriptionService.supports($0.contentType)
                    && (mayIndexHidden || !self.entryIsInHiddenFolder($0))
            }
            guard !candidates.isEmpty else {
                self.transcriptionStatus = containsHidden && !mayIndexHidden
                    ? "Hidden items were not transcribed. Face ID is required."
                    : "Transcripts are up to date."
                return
            }

            var completed = 0
            for entry in candidates {
                guard !Task.isCancelled else { break }
                self.transcriptionStatus = "Transcribing \(entry.originalName) on this device"
                var text: String?
                if let url = await self.previewURL(for: entry), !Task.isCancelled {
                    text = await VaultTranscriptionService.transcribe(url: url)
                }
                completed += 1
                self.transcriptionProgress = Double(completed) / Double(candidates.count)
                let id = entry.id
                let blobName = entry.blobName
                let resolved = text
                self.mutateManifestAndPersist(syncMessage: "Updating encrypted transcript index") { updated in
                    guard let index = updated.entries.firstIndex(where: {
                        $0.id == id && $0.blobName == blobName
                    }) else { return }
                    updated.version = max(updated.version, 4)
                    updated.entries[index].transcriptText = resolved
                    updated.entries[index].transcriptIndexedAt = Date()
                    updated.entries[index].transcriptVersion = VaultTranscriptionService.currentVersion
                }
            }

            if Task.isCancelled {
                self.transcriptionStatus = "Transcription paused."
            } else {
                self.transcriptionStatus = "Transcribed \(completed) item\(completed == 1 ? "" : "s") entirely on device."
                self.statusMessage = self.transcriptionStatus
            }
        }
    }

    func cancelTranscription() {
        transcriptionTask?.cancel()
    }

    /// Opportunistically indexes only an item the user actually opens. This
    /// keeps normal launch and scrolling free of whole-library OCR work.
    func indexEntryOnDeviceIfNeeded(_ entry: VaultEntry) {
        guard isUnlocked,
              entry.deletedAt == nil,
              entry.ocrVersion != VaultOCRService.currentVersion,
              VaultOCRService.supports(entry.contentType),
              ocrEntryTasks[entry.id] == nil else { return }
        let id = entry.id
        ocrEntryTasks[id] = Task { [weak self] in
            guard let self else { return }
            await self.ocrWorkLimiter.acquire()
            defer {
                Task { await self.ocrWorkLimiter.release() }
                self.ocrEntryTasks[id] = nil
            }
            guard !Task.isCancelled,
                  let current = self.entry(withID: id),
                  current.blobName == entry.blobName,
                  let url = await self.previewURL(for: current) else { return }
            let text = await VaultOCRService.extractText(from: url, contentType: current.contentType)
            guard !Task.isCancelled else { return }
            self.mutateManifestAndPersist(syncMessage: "Updating encrypted text index") { updated in
                guard let index = updated.entries.firstIndex(where: {
                    $0.id == id && $0.blobName == current.blobName
                }) else { return }
                updated.version = max(updated.version, 4)
                updated.entries[index].ocrText = text
                updated.entries[index].ocrIndexedAt = Date()
                updated.entries[index].ocrVersion = VaultOCRService.currentVersion
            }
        }
    }

    private func configureUITestFixture(includeContent: Bool = false) {
        UserDefaults.standard.removeObject(forKey: "storage.scopePreferences")
        UserDefaults.standard.removeObject(forKey: "storage.recentEntryIDs")
        if let pendingItems = try? VaultShareInbox.pendingItems() {
            for item in pendingItems { VaultShareInbox.remove(item) }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StorageUITestVault", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let unlocked = try VaultStore.createVault(in: root)
            folderURL = root
            storageKind = .appContainer
            config = unlocked.0
            key = unlocked.1
            manifest = unlocked.2
            if includeContent {
                let parent = VaultFolder(id: UUID(), name: "Series", createdAt: Date(), iconName: "books.vertical.fill")
                let first = VaultFolder(id: UUID(), name: "Volume 1", createdAt: Date(), iconName: "book.fill", parentID: parent.id)
                let second = VaultFolder(id: UUID(), name: "Volume 2", createdAt: Date(), iconName: "book.fill", parentID: parent.id)
                let manga = VaultFolder(id: UUID(), name: "Manga", createdAt: Date(), iconName: "books.vertical.fill")
                let comicSeries = VaultFolder(id: UUID(), name: "UI Manga", createdAt: Date(), iconName: "books.vertical.fill", isPrivate: true, parentID: manga.id)
                let hidden = VaultFolder(id: UUID(), name: "Hidden Archive", createdAt: Date(), iconName: "eye.slash.fill", isHidden: true)
                let lockedID = UUID()
                let lockedDigest = SHA256.hash(data: Data("folder:\(lockedID.uuidString):123456".utf8))
                let locked = VaultFolder(
                    id: lockedID,
                    name: "Locked Vault",
                    createdAt: Date(),
                    iconName: "lock.fill",
                    isPrivate: true,
                    pinHash: Data(lockedDigest).base64EncodedString()
                )
                manifest.folders = [parent, first, second, manga, comicSeries, hidden, locked]
                let requestedGridCount = ProcessInfo.processInfo.arguments.contains("-ui-testing-large-library")
                    ? 120 : (ProcessInfo.processInfo.environment["UI_TEST_SCROLL_GRID_COUNT"].flatMap(Int.init) ?? 2)
                let images = (0..<max(2, requestedGridCount)).map { index -> ImportPayload in
                    let color = requestedGridCount == 2
                        ? [UIColor.systemRed, UIColor.systemBlue][index]
                        : UIColor(hue: CGFloat((index * 11) % 30) / 30, saturation: 0.72, brightness: 0.86, alpha: 1)
                    let image = UIGraphicsImageRenderer(size: CGSize(width: 180, height: 240)).image { context in
                        color.setFill()
                        context.fill(CGRect(x: 0, y: 0, width: 180, height: 240))
                        if requestedGridCount > 2 {
                            var seed = UInt64(index + 1) &* 0x9E3779B97F4A7C15
                            for row in 0..<8 {
                                for column in 0..<6 {
                                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                                    guard seed & 1 == 1 else { continue }
                                    UIColor.white.withAlphaComponent(0.86).setFill()
                                    context.fill(CGRect(x: column * 30, y: row * 30, width: 30, height: 30))
                                }
                            }
                        }
                    }
                    return ImportPayload(data: image.jpegData(compressionQuality: 0.9)!, originalName: "Page \(index + 1).jpg", contentType: .jpeg, kind: .photo)
                }
                manifest = try VaultStore.importPayloads(images, folderURL: root, key: unlocked.1, currentManifest: manifest, destinationFolderID: parent.id)
                if let encodedGIF = ProcessInfo.processInfo.environment["UI_TEST_GIF"],
                   let gif = Data(base64Encoded: encodedGIF) {
                    manifest = try VaultStore.importPayloads(
                        [ImportPayload(data: gif, originalName: "Animated Fixture.gif", contentType: .gif, kind: .photo)],
                        folderURL: root, key: unlocked.1, currentManifest: manifest
                    )
                }
                if let markdown = ProcessInfo.processInfo.environment["UI_TEST_MARKDOWN"] {
                    manifest = try VaultStore.importPayloads(
                        [ImportPayload(data: Data(markdown.utf8), originalName: "B67801C6-8265-40B2-B676-FIXTURE.md", contentType: UTType(filenameExtension: "md") ?? .plainText, kind: .document)],
                        folderURL: root, key: unlocked.1, currentManifest: manifest
                    )
                }
                let bunkrFixtureURL = ProcessInfo.processInfo.environment["UI_TEST_BUNKR_ALBUM_URL"]
                    ?? (ProcessInfo.processInfo.environment["UI_TEST_BUNKR_LINK"] == "1"
                        ? "https://bunkr.cr/a/context-ui-fixture" : nil)
                if let bunkrFixtureURL {
                    let payload = ImportPayload(
                        data: Data(bunkrFixtureURL.utf8),
                        originalName: "Bunkr Album Fixture",
                        contentType: .url,
                        kind: .link,
                        capturedAt: Date(),
                        sourceURL: bunkrFixtureURL,
                        sourceApplication: "Context"
                    )
                    manifest = try VaultStore.importPayloads(
                        [payload],
                        folderURL: root,
                        key: unlocked.1,
                        currentManifest: manifest,
                        destinationFolderID: nil
                    )
                }
                if ProcessInfo.processInfo.environment["UI_TEST_SOCIAL_POST"] == "1" {
                    let mediaRoot = root.appendingPathComponent("UISocialPostMedia", isDirectory: true)
                    try FileManager.default.createDirectory(at: mediaRoot, withIntermediateDirectories: true)
                    var mediaURLs: [URL] = []
                    var mediaItems: [SocialPostArchiveDocument.Media] = []
                    for (index, color) in [UIColor.systemPink, UIColor.systemIndigo].enumerated() {
                        let image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 750)).image { context in
                            color.setFill()
                            context.fill(CGRect(x: 0, y: 0, width: 600, height: 750))
                        }
                        let data = image.jpegData(compressionQuality: 0.85) ?? Data()
                        let url = mediaRoot.appendingPathComponent(String(format: "%02d.jpg", index + 1))
                        try data.write(to: url)
                        mediaURLs.append(url)
                        mediaItems.append(.init(id: index, kind: .photo, path: String(format: "media/%02d.jpg", index + 1), sourceURL: "https://example.com/\(index).jpg", contentTypeIdentifier: "public.jpeg", byteCount: Int64(data.count), width: 600, height: 750))
                    }
                    let isXFixture = ProcessInfo.processInfo.environment["UI_TEST_SOCIAL_PLATFORM"] == "X"
                    let isTumblrFixture = ProcessInfo.processInfo.environment["UI_TEST_SOCIAL_PLATFORM"] == "Tumblr"
                    let document = SocialPostArchiveDocument(
                        version: 1,
                        platform: isXFixture ? "X" : isTumblrFixture ? "Tumblr" : "Instagram",
                        sourceURL: isXFixture ? "https://x.com/socialfixture/status/123456789" : isTumblrFixture ? "https://www.tumblr.com/socialfixture/123456789" : "https://www.instagram.com/p/ContextUIFixture/",
                        postID: isXFixture ? "123456789" : "ContextUIFixture",
                        author: .init(displayName: "Social Fixture", handle: "socialfixture", profileURL: nil, avatarPath: nil),
                        text: "Fixture social post",
                        postedAt: Date(),
                        media: mediaItems
                    )
                    let archive = try SocialPostArchiveService.createArchiveDataForTesting(document: document, mediaFiles: mediaURLs)
                    manifest = try VaultStore.importPayloads(
                        [ImportPayload(
                            data: archive,
                            originalName: "socialfixture-ContextUIFixture.\(SocialPostArchiveService.fileExtension)",
                            contentType: .contextSocialPost,
                            kind: .document,
                            sourceURL: document.sourceURL,
                            displayTitle: document.author.displayName
                        )],
                        folderURL: root,
                        key: unlocked.1,
                        currentManifest: manifest,
                        destinationFolderID: nil
                    )
                }
                if ProcessInfo.processInfo.environment["UI_TEST_VIDEO_MENU"] == "1" {
                    let video = ImportPayload(
                        data: Data(repeating: 0x42, count: 1_000_000),
                        originalName: "Compression Sample.mp4",
                        contentType: .mpeg4Movie,
                        kind: .video
                    )
                    manifest = try VaultStore.importPayloads(
                        [video],
                        folderURL: root,
                        key: unlocked.1,
                        currentManifest: manifest,
                        destinationFolderID: parent.id
                    )
                }
                let comicSource = root.appendingPathComponent("UITestComic", isDirectory: true)
                try FileManager.default.createDirectory(at: comicSource, withIntermediateDirectories: true)
                for (index, color) in [UIColor.systemPurple, UIColor.systemOrange, UIColor.systemTeal].enumerated() {
                    let page = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 480)).image { context in color.setFill(); context.fill(CGRect(x: 0, y: 0, width: 320, height: 480)) }
                    try page.jpegData(compressionQuality: 0.85)?.write(to: comicSource.appendingPathComponent("\(index + 1).jpg"))
                }
                try Data("<ComicInfo><Series>UI Manga</Series><Title>Chapter One</Title><Number>1</Number></ComicInfo>".utf8).write(to: comicSource.appendingPathComponent("ComicInfo.xml"))
                let comicURL = root.appendingPathComponent("UI Manga Ch 1.cbz")
                try FileManager.default.zipItem(at: comicSource, to: comicURL, shouldKeepParent: false)
                let metadata = try BookArchiveService.inspectComic(at: comicURL).metadata
                manifest = try VaultStore.importFile(at: comicURL, folderURL: root, key: unlocked.1, currentManifest: manifest, destinationFolderID: comicSeries.id, bookMetadata: metadata)
                if ProcessInfo.processInfo.environment["UI_TEST_RECENT_LIBRARY"] == "1",
                   let comic = manifest.entries.first(where: { $0.folderID == comicSeries.id }) {
                    UserDefaults.standard.set([comic.id.uuidString], forKey: "storage.recentEntryIDs")
                    unlockedFolderIDs.insert(comicSeries.id)
                }
                if ProcessInfo.processInfo.environment["UI_TEST_MIXED_RECENT_GRID"] == "1",
                   let comic = manifest.entries.first(where: { $0.folderID == comicSeries.id }),
                   let photo = manifest.entries.first(where: { $0.folderID == parent.id }) {
                    UserDefaults.standard.set([comic.id.uuidString, photo.id.uuidString], forKey: "storage.recentEntryIDs")
                    unlockedFolderIDs.insert(comicSeries.id)
                }
                if ProcessInfo.processInfo.environment["UI_TEST_FAVORITES"] == "1" {
                    if let folderIndex = manifest.folders?.firstIndex(where: { $0.id == comicSeries.id }) {
                        manifest.folders?[folderIndex].isFavorite = true
                    }
                    unlockedFolderIDs.insert(comicSeries.id)
                    for entryIndex in manifest.entries.indices where manifest.entries[entryIndex].folderID == parent.id {
                        manifest.entries[entryIndex].isFavorite = true
                    }
                }
            }
            if let count = ProcessInfo.processInfo.arguments.contains("-ui-testing-large-library")
                ? 10_000 : ProcessInfo.processInfo.environment["UI_TEST_LIBRARY_COUNT"].flatMap(Int.init),
               let template = manifest.entries.first(where: { $0.kind == .photo }) {
                var expanded = manifest
                for index in 0..<min(count, 50_000) {
                    var entry = template
                    entry.id = UUID()
                    entry.thumbnailBlobName = nil
                    entry.blobName = "scale-\(entry.id.uuidString).vaultblob"
                    entry.originalName = "Scale Photo \(index).jpg"
                    entry.importedAt = template.importedAt.addingTimeInterval(-Double(index + 1))
                    expanded.entries.append(entry)
                }
                manifest = expanded
            }
            hasVault = true
            isUnlocked = true
            updateShareDestinationCatalog(from: manifest.folders ?? [])
            let repeatsMenuRefresh = ProcessInfo.processInfo.environment["UI_TEST_CONTEXT_MENU_REFRESH"] == "1"
            if ProcessInfo.processInfo.environment["UI_TEST_LIBRARY_REVISION_PULSE"] == "1" || repeatsMenuRefresh {
                Task { [weak self] in
                    for _ in 0..<(repeatsMenuRefresh ? 90 : 10) {
                        try? await Task.sleep(for: .seconds(repeatsMenuRefresh ? 1 : 3))
                        guard let self, !Task.isCancelled else { return }
                        var refreshed = self.manifest
                        refreshed.updatedAt = Date()
                        if repeatsMenuRefresh {
                            for index in refreshed.entries.indices {
                                refreshed.entries[index].plainByteCount += 1024
                            }
                        }
                        self.manifest = refreshed
                    }
                }
            }
            if ProcessInfo.processInfo.environment["UI_TEST_NOTIFICATIONS"] == "1" {
                let first = entryTransferState.log("Importing Photos", progress: 0)
                entryTransferState.complete(first, label: "Imported 4 photos")
                let second = entryTransferState.log("Importing Photos", progress: 0)
                entryTransferState.fail(second, error: CocoaError(.fileReadUnknown))
            }
            if let rawCount = ProcessInfo.processInfo.environment["UI_TEST_SHARED_INBOX_COUNT"],
               let count = Int(rawCount), count > 0 {
                for index in 1...count {
                    let color = [UIColor.systemRed, .systemBlue, .systemGreen, .systemOrange, .systemPurple][(index - 1) % 5]
                    let image = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 120)).image { context in
                        color.setFill()
                        context.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
                    }
                    if let data = image.jpegData(compressionQuality: 0.85) {
                        try VaultShareInbox.save(
                            data: data,
                            originalName: "Shared Photo \(index).jpg",
                            contentTypeIdentifier: UTType.jpeg.identifier
                        )
                    }
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    var folderLabel: String {
        guard let folderURL else {
            return "No folder selected"
        }

        switch storageKind {
        case .appContainer:
            return "App Storage"
        case .iCloudContainer:
            return "iCloud Drive / Storage"
        case .externalFolder:
            return folderURL.lastPathComponent
        case nil:
            return folderURL.lastPathComponent
        }
    }

    var folderDetail: String {
        guard let folderURL else {
            return "Choose a folder to start."
        }

        switch storageKind {
        case .appContainer:
            return "Deleted with the app"
        case .iCloudContainer:
            return "Encrypted locally first; iCloud sync runs separately"
        case .externalFolder:
            return folderURL.path
        case nil:
            return folderURL.path
        }
    }

    var currentFolders: [VaultFolder] { (manifest.folders ?? []).filter { $0.deletedAt == nil } }

    func entry(withID id: UUID) -> VaultEntry? { entriesByID[id] }

    func entry(_ entry: VaultEntry, matchesSearch query: String) -> Bool {
        searchMatch(for: entry, query: VaultSearchQuery.parse(query)) != nil
    }

    /// Field-aware match used for filtering, ranking, and result explanations.
    func searchMatch(for entry: VaultEntry, query: VaultSearchQuery) -> VaultSearchMatch? {
        guard !query.isEmpty else {
            return VaultSearchMatch(score: 0, matchedFields: [], snippet: nil)
        }
        let document = searchDocumentsByID[entry.id]
            ?? VaultSearchDocument.make(entry: entry, folderPath: "")
        return VaultSearchEngine.match(document: document, query: query)
    }

    /// Tags across the visible library, most used first. Hidden and private
    /// content is excluded the same way it is excluded from aggregates.
    var visibleTagCounts: [(tag: String, count: Int)] {
        tagCounts
            .map { (tag: $0.key, count: $0.value) }
            .sorted {
                $0.count != $1.count
                    ? $0.count > $1.count
                    : $0.tag.localizedStandardCompare($1.tag) == .orderedAscending
            }
    }

    func folder(_ folder: VaultFolder, matchesSearch query: String) -> Bool {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines).localizedLowercase
        guard !normalized.isEmpty else { return true }
        var names = [folder.name]
        var cursor = folder.parentID.flatMap { foldersByID[$0] }
        var visited: Set<UUID> = [folder.id]
        while let current = cursor, visited.insert(current.id).inserted {
            names.append(current.name)
            cursor = current.parentID.flatMap { foldersByID[$0] }
        }
        let corpus = names.reversed().joined(separator: " ").localizedLowercase
        return normalized.split(whereSeparator: \.isWhitespace)
            .allSatisfy { corpus.localizedStandardContains(String($0)) }
    }

    /// A folder shows its own items plus those of every unlocked subfolder.
    func activeEntriesForDisplay(in folderID: UUID) -> [VaultEntry] {
        guard foldersByID[folderID] != nil else { return [] }
        return VaultFolderDisplayEntries.entries(
            inScope: VaultFolderDisplayEntries.scopeFolderIDs(
                for: folderID,
                childFolderIDsByParent: childFolderIDsByParent,
                hiddenFolderIDs: hiddenHierarchyFolderIDs,
                lockedFolderIDs: lockedHierarchyFolderIDs
            ),
            activeEntriesByFolderID: activeEntriesByFolderID
        )
    }

    /// Expose foldersByID for the view's filteredEntries computation.
    var foldersByIDForView: [UUID: VaultFolder] { foldersByID }
    func folder(withID id: UUID) -> VaultFolder? { foldersByID[id] }
    func entries(inFolderID id: UUID) -> [VaultEntry] { activeEntriesByFolderID[id, default: []] }

    var currentFolderName: String? {
        guard let selectedFolderID else { return nil }
        return currentFolders.first(where: { $0.id == selectedFolderID })?.name
    }

    private var trashedEntriesCache: [VaultEntry] = []
    private var trashedFoldersCache: [VaultFolder] = []

    var trashedEntries: [VaultEntry] { trashedEntriesCache }

    var trashedFolders: [VaultFolder] { trashedFoldersCache }

    func itemCount(in folder: VaultFolder) -> Int {
        folderItemCounts[folder.id, default: 0]
    }

    func plainByteCount(in folder: VaultFolder) -> Int64 {
        folderPlainByteCounts[folder.id, default: 0]
    }

    func restoreSavedLocation() {
        do {
            guard let kind = savedStorageKind() else { return }
            if kind == .iCloudContainer {
                configureICloudLocation(cloudURL: try VaultFileAccess.iCloudContainerURL())
            } else if let saved = try VaultFileAccess.restoreSavedLocation() {
                stopCloudSync()
                cloudFolderURL = nil
                folderURL = saved
                storageKind = kind
                hasVault = VaultStore.vaultExists(in: saved)
            }
            isWaitingForAutomaticUnlock = false
        } catch {
            stopCloudSync()
            folderURL = nil
            cloudFolderURL = nil
            storageKind = nil
            hasVault = false
            isWaitingForAutomaticUnlock = false
            errorMessage = error.localizedDescription
        }
    }

    func useAppStorage() {
        perform {
            stopCloudSync()
            let url = try VaultFileAccess.saveAppContainerLocation()
            cloudFolderURL = nil
            folderURL = url
            storageKind = .appContainer
            hasVault = VaultStore.vaultExists(in: url)
            isUnlocked = false
            clearSearchIndex()
            manifest = .empty
            isWaitingForAutomaticUnlock = false
            statusMessage = "Using App Storage."
        }
    }

    func useExternalFolder(_ url: URL) {
        perform {
            stopCloudSync()
            let savedURL = try VaultFileAccess.saveExternalLocation(url)
            cloudFolderURL = nil
            folderURL = savedURL
            storageKind = .externalFolder
            hasVault = VaultStore.vaultExists(in: savedURL)
            isUnlocked = false
            clearSearchIndex()
            manifest = .empty
            isWaitingForAutomaticUnlock = false
            statusMessage = "Folder selected."
        }
    }

    func useICloudStorage() {
        perform {
            let cloudURL = try VaultFileAccess.saveICloudContainerLocation()
            configureICloudLocation(cloudURL: cloudURL)
            if !isRestoringVault { isWaitingForAutomaticUnlock = false }
            statusMessage = "Using iCloud Drive."
        }
    }

    func syncToICloudNow() {
        guard storageKind == .iCloudContainer else {
            statusMessage = "This storage is already local-only."
            return
        }
        statusMessage = "Cloud sync queued."
        scheduleICloudUploadMonitoring()
    }

    private func clearLocalVaultAccess() {
        clearPreviewCache()
        Task.detached(priority: .utility) { VaultStore.removeDecryptedScratchFiles() }
        clearSearchIndex()
        stopCloudSync()
        VaultBiometrics.remove()
        VaultAutomaticUnlock.remove()
        VaultFileAccess.clearSavedLocation()
        folderURL = nil
        cloudFolderURL = nil
        storageKind = nil
        hasVault = false
        isUnlocked = false
        isWaitingForAutomaticUnlock = false
        manifest = .empty
        config = nil
        key = nil
        selectedFolderID = nil
        unlockedFolderIDs.removeAll()
        requiresSessionAuthentication = false
    }

    func createVault() {
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                guard let folderURL else { throw VaultError.missingFolder }
                let created = try await Task.detached(priority: .userInitiated) {
                    try VaultStore.createVault(in: folderURL)
                }.value
                try VaultBiometrics.save(created.1)
                UserDefaults.standard.set(created.0.vaultId.uuidString, forKey: Self.unconfirmedRecoveryVaultKey)
                recoveryCode = created.3
                await finishUnlock((created.0, created.1, created.2), message: "Storage created.", storesBiometricKey: false)
                await reconcileTrashStorage()
                await repairOpaqueMediaEntries()
                await drainSharedInbox()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// The lock screen's code field. A recovery code always works; six digits
    /// are checked against the duress PIN and, for vaults not yet upgraded,
    /// the legacy storage PIN.
    func unlock(code: String) {
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
                let isPIN = trimmed.count == 6 && trimmed.allSatisfy(\.isNumber)
                if isPIN, VaultDuressPIN.matches(trimmed) {
                    clearLocalVaultAccess()
                    statusMessage = "Choose a storage location to get started."
                    return
                }
                guard let folderURL else { throw VaultError.missingFolder }
                let unlocked = try await Task.detached(priority: .userInitiated) {
                    if isPIN { return try VaultStore.unlockVault(in: folderURL, passphrase: trimmed) }
                    return try VaultStore.unlockVault(in: folderURL, recoveryCode: trimmed)
                }.value
                await finishUnlock(unlocked, message: "Storage unlocked.")
                await reconcileTrashStorage()
                await repairOpaqueMediaEntries()
                await drainSharedInbox()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func finishUnlock(
        _ unlocked: (VaultConfig, SymmetricKey, VaultManifest),
        message: String? = nil,
        storesBiometricKey: Bool = true
    ) async {
        // Build only the structural display index before publishing the unlocked
        // home screen. OCR/transcript search normalization is deliberately deferred
        // until after the first frame; it is not required to render the library.
        let unlockedFolders = unlockedFolderIDs
        let preparedDisplayIndex = await Task.detached(priority: .userInitiated) {
            VaultLibraryDisplayIndexSnapshot.build(
                manifest: unlocked.2,
                unlockedFolderIDs: unlockedFolders
            )
        }.value
        config = unlocked.0
        key = unlocked.1
        // Invalidate any empty/stale index work scheduled while the storage
        // location was being restored. It must not overwrite this prepared
        // launch snapshot after the home screen appears.
        libraryIndexGeneration &+= 1
        let launchIndexGeneration = libraryIndexGeneration
        libraryIndexTask?.cancel()
        libraryIndexTask = nil
        clearSearchIndex()
        isApplyingPreparedLibraryIndex = preparedDisplayIndex != nil
        manifest = unlocked.2
        isApplyingPreparedLibraryIndex = false
        if let preparedDisplayIndex { applyLibraryDisplayIndex(preparedDisplayIndex) }
        // Show UI immediately — migrations run after render
        isUnlocked = true
        updateShareDestinationCatalog(from: unlocked.2.folders ?? [])
        hasVault = true
        isRestoringVault = false
        isWaitingForAutomaticUnlock = false
        var hasBiometricKey = !storesBiometricKey
        if storesBiometricKey {
            do {
                try VaultBiometrics.save(unlocked.1)
                hasBiometricKey = true
            } catch {
                VaultPrivacyLog.failure("biometric key save failed", error: error, category: "biometrics")
            }
        }
        // The legacy key goes only once its replacement exists, so a failed
        // Keychain write never leaves this device with no unlock path at all.
        if !ContextSecurityPolicy.requiresFaceIDOnLaunch() {
            try? VaultAutomaticUnlock.save(unlocked.1)
        } else if hasBiometricKey {
            VaultAutomaticUnlock.remove()
        }
        isRecoveryCodeCheckPresented = unlocked.0.wrappedMasterKeyBase64 != nil
            || UserDefaults.standard.string(forKey: Self.unconfirmedRecoveryVaultKey) == unlocked.0.vaultId.uuidString
        statusMessage = message
        resumeDeferredCompression()
        // Local unlock is complete before any cloud work begins. A saved
        // vault can now be mirrored opportunistically without delaying the
        // first frame or the import UI.
        scheduleICloudUploadMonitoring()
        if let preparedDisplayIndex {
            scheduleRebuildLibrarySearchIndex(
                manifestSnapshot: unlocked.2,
                displayIndex: preparedDisplayIndex,
                generation: launchIndexGeneration
            )
        }
        // Defer expensive migrations to after first frame renders, but retain
        // the task so Activity cancellation can stop the actual work.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.migrateMangaLibraryIfNeeded()
            self.migrateBooksLibraryIfNeeded()
            self.migrateSystemLibraryVisibilityIfNeeded()
            await self.migrateMarkdownFilesToNotesIfNeeded()
        }
    }

    /// The normal launch path, so it stays quiet: no status banner on success.
    func unlockWithFaceID() async {
        guard !isUnlocked, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            errorMessage = nil
            guard let folderURL else { throw VaultError.missingFolder }
            let key: SymmetricKey
            let migratesLegacyKey: Bool
            if let savedKey = try? VaultAutomaticUnlock.load() {
                let requiresFaceID = ContextSecurityPolicy.requiresFaceIDOnLaunch()
                if requiresFaceID {
                    try await VaultBiometrics.authenticateDeviceOwner(reason: "Unlock your encrypted storage")
                }
                key = savedKey
                migratesLegacyKey = requiresFaceID
            } else {
                key = try await VaultBiometrics.load()
                migratesLegacyKey = false
            }
            let unlocked = try await Task.detached(priority: .userInitiated) {
                try VaultStore.unlockVault(in: folderURL, key: key)
            }.value
            await finishUnlock(unlocked, storesBiometricKey: migratesLegacyKey)
            await reconcileTrashStorage()
            await repairOpaqueMediaEntries()
            await drainSharedInbox()
        } catch {
            isRestoringVault = false
            isWaitingForAutomaticUnlock = false
            statusMessage = "Use Face ID or your recovery code to unlock."
        }
    }

    func applicationDidBecomeActive() async {
        defer {
            endDeferredCompressionBackgroundTask()
            resumeDeferredCompression()
        }
        if ContextQuickActions.consumePendingEgressBoot() {
            // "Open Safe" is the intentionally discreet egress boot. Reuse the
            // established duress behavior: forget only local access and keys;
            // never delete or modify the encrypted vault itself.
            clearLocalVaultAccess()
            statusMessage = "Choose a storage location to get started."
            return
        }
        // Decide the lock posture before anything else touches content.
        if ContextSecurityPolicy.requiresReauthentication(
            backgroundedAt: sessionBackgroundedAt,
            now: Date(),
            interval: autoLockInterval
        ) {
            requireSessionAuthentication()
        }
        sessionBackgroundedAt = nil
        noteUserInteraction()
        if let backgroundedAt = hiddenFolderBackgroundedAt,
           Date().timeIntervalSince(backgroundedAt) >= 30 {
            selectedFolderID = nil
            unlockedFolderIDs.removeAll()
        }
        hiddenFolderBackgroundedAt = nil
        guard !isRestoringVault else { return }
        guard !activationInFlight else { return }
        activationInFlight = true
        defer { activationInFlight = false }
        if isUnlocked {
            await drainSharedInbox()
            scheduleForegroundInboxRetries()
            await purgeExpiredTrash()
            await refreshStaleLinkHealth()
            await refreshCloudOffloadSummary()
        } else if hasVault {
            // The Face ID sheet itself makes the scene inactive and then
            // active again, so prompt once per foreground visit; a cancelled
            // prompt must not immediately reopen.
            guard !hasPromptedFaceIDThisVisit else { return }
            hasPromptedFaceIDThisVisit = true
            await unlockWithFaceID()
        } else {
            isRestoringVault = false
            isWaitingForAutomaticUnlock = false
        }
    }

    private var hasPromptedFaceIDThisVisit = false

    func applicationDidEnterBackground() {
        hasPromptedFaceIDThisVisit = false
        beginDeferredCompressionBackgroundTaskIfNeeded()
        hiddenFolderBackgroundedAt = isHiddenFolderSelected ? Date() : nil
        sessionBackgroundedAt = isUnlocked ? Date() : nil
        idleLockTask?.cancel()
        idleLockTask = nil
        // Leaving the app is the natural moment to give back space: uploads
        // have settled, and nobody is scrolling through the grid that would
        // immediately pull the bodies back.
        flushAccessJournal()
        flushPendingManifestPersistence()
        startBackgroundCloudOffload()
        ContextBackgroundMaintenance.scheduleStorageReclaim()
    }

    // MARK: - Session lock posture

    var autoLockInterval: ContextAutoLockInterval {
        ContextSecurityPolicy.interval(
            forKey: ContextSecurityPolicy.autoLockDefaultsKey,
            fallback: ContextSecurityPolicy.defaultAutoLock
        )
    }

    var idleLockInterval: ContextAutoLockInterval {
        ContextSecurityPolicy.interval(
            forKey: ContextSecurityPolicy.idleLockDefaultsKey,
            fallback: ContextSecurityPolicy.defaultIdleLock
        )
    }

    /// Records foreground activity and restarts the idle countdown. Called from
    /// the root view's interaction hooks rather than from every control, so an
    /// active reading session is never interrupted mid-page.
    func noteUserInteraction() {
        lastInteractionAt = Date()
        scheduleIdleLockCheck()
    }

    private func scheduleIdleLockCheck() {
        idleLockTask?.cancel()
        guard isUnlocked,
              !requiresSessionAuthentication,
              let timeout = idleLockInterval.timeout,
              timeout > 0 else {
            idleLockTask = nil
            return
        }
        idleLockTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(timeout))
            } catch {
                return
            }
            guard let self, self.isUnlocked else { return }
            guard ContextSecurityPolicy.requiresIdleReauthentication(
                lastInteractionAt: self.lastInteractionAt,
                now: Date(),
                interval: self.idleLockInterval
            ) else { return }
            self.requireSessionAuthentication()
        }
    }

    func updateScreenCaptureState(_ isCaptured: Bool) {
        guard isScreenCaptured != isCaptured else { return }
        isScreenCaptured = isCaptured
        guard isUnlocked else { return }
        if isCaptured {
            statusMessage = "Screen recording is active. Context content is visible to the recording."
        }
    }

    func noteScreenshotTaken() {
        guard isUnlocked, screenshotWarningsEnabled else { return }
        statusMessage = isHiddenFolderSelected
            ? "Screenshot saved to Photos — it contains hidden folder content and is not encrypted."
            : "Screenshot saved to Photos outside your encrypted storage."
    }

    private var screenshotWarningsEnabled: Bool {
        UserDefaults.standard.object(forKey: ContextSecurityPolicy.screenshotWarningDefaultsKey) as? Bool ?? true
    }

    var isHiddenFolderSelected: Bool {
        guard let selectedFolderID,
              let folder = foldersByID[selectedFolderID] else { return false }
        return folderIsInHiddenHierarchy(folder)
    }

    func configureDuressPIN(duressPIN: String, confirmation: String) async -> Bool {
        do {
            try validatePIN(duressPIN)
            guard duressPIN == confirmation else { throw VaultError.passphrasesDoNotMatch }
            if hasRetirablePIN, let folderURL {
                let opensVault = (try? await Task.detached(priority: .userInitiated) {
                    try VaultStore.unlockVault(in: folderURL, passphrase: duressPIN)
                }.value) != nil
                guard !opensVault else {
                    errorMessage = "The duress PIN must be different from your old storage PIN."
                    return false
                }
            }
            try await VaultBiometrics.authenticateDeviceOwner(reason: "Set a duress PIN")
            try VaultDuressPIN.save(duressPIN)
            statusMessage = "Duress PIN enabled."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func setRequiresFaceIDOnLaunch(_ required: Bool) {
        UserDefaults.standard.set(required, forKey: ContextSecurityPolicy.faceIDOnLaunchDefaultsKey)
        if required {
            VaultAutomaticUnlock.remove()
        } else if let key {
            try? VaultAutomaticUnlock.save(key)
        }
    }

    func removeDuressPIN() {
        VaultDuressPIN.remove()
        statusMessage = "Duress PIN removed."
    }

    func validateSessionRecoveryCode(_ code: String) async -> Bool {
        guard isUnlocked, let folderURL else { return false }
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try VaultStore.unlockVault(in: folderURL, recoveryCode: code)
            }.value
            return true
        } catch { return false }
    }

    func requireSessionAuthentication() {
        guard isUnlocked else { return }
        requiresSessionAuthentication = true
        idleLockTask?.cancel()
        idleLockTask = nil
    }

    func completeSessionAuthentication() {
        defer { resumeDeferredCompression() }
        let shouldDrainSharedInbox = requiresSessionAuthentication && isUnlocked
        requiresSessionAuthentication = false
        noteUserInteraction()
        if shouldDrainSharedInbox {
            Task {
                await drainSharedInbox()
                scheduleForegroundInboxRetries()
            }
        }
    }

    /// The share extension and the app can overlap during the foreground handoff.
    /// Keep checking briefly so an item whose metadata lands just after activation
    /// appears without requiring a force-quit and second launch.
    private func scheduleForegroundInboxRetries() {
        foregroundInboxRetryTask?.cancel()
        foregroundInboxRetryTask = Task { @MainActor [weak self] in
            for delay in [Duration.milliseconds(350), .seconds(1), .seconds(2), .seconds(4)] {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard let self, self.isUnlocked, !self.requiresSessionAuthentication else { return }
                await self.drainSharedInbox()
            }
        }
    }

    func authenticatePreservedSessionWithBiometrics() async -> Bool {
        guard requiresSessionAuthentication, !sessionBiometricCheckInFlight else { return false }
        sessionBiometricCheckInFlight = true
        defer { sessionBiometricCheckInFlight = false }
        let success = await VaultBiometrics.authenticateSession()
        if success { completeSessionAuthentication() }
        return success
    }

    func lock() {
        VaultSemanticSearch.shared.lock()
        linkeeperImportTask?.cancel()
        deferredCompressionTask?.cancel()
        compactEncodingTask?.cancel()
        endDeferredCompressionBackgroundTask()
        clearPreviewCache()
        Task.detached(priority: .utility) { VaultStore.removeDecryptedScratchFiles() }
        clearSearchIndex()
        key = nil
        isUnlocked = false
        isWaitingForAutomaticUnlock = false
        idleLockTask?.cancel()
        idleLockTask = nil
        restoredEntriesFlushTask?.cancel()
        restoredEntriesFlushTask = nil
        pendingRestoredEntryIDs.removeAll()
        sessionBackgroundedAt = nil
        lastInteractionAt = nil
        manifest = .empty
        selectedFolderID = nil
        unlockedFolderIDs.removeAll()
        statusMessage = "Storage locked."
    }

    @discardableResult
    func importDocumentURLs(_ urls: [URL], destinationFolderID: UUID? = nil, compressionChoices: [URL: MediaCompressionChoice] = [:]) async -> Bool {
        guard !urls.isEmpty, key != nil, folderURL != nil else { return false }
        beginLocalImportBatch()
        defer { endLocalImportBatch() }
        errorMessage = nil
        let sessionID = vaultSessionID
        let destination = destinationFolderID ?? selectedFolderID
        var batchTask: Task<Void, Never>?
        let operationID = entryTransferState.log(
            "Importing \(urls.count) item(s)",
            detail: "Preparing files",
            progress: 0,
            currentItemName: urls.first?.lastPathComponent,
            previewURL: urls.first,
            systemImage: "doc.fill",
            cancellation: { batchTask?.cancel() }
        )
        var importedIDs = Set<UUID>()
        var failedNames: [String] = []
        var completedCount = 0
        // Heaviest first: with a fixed lane count the total import time is set
        // by the biggest file, so it has to start before the small ones, not
        // wherever it happened to fall in the picker order.
        let orderedURLs = await Task.detached(priority: .userInitiated) { () -> [URL] in
            urls.map { url in (url, (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
                .sorted { $0.1 > $1.1 }
                .map(\.0)
        }.value
        let task = Task {
            await VaultLocalImportScheduler.run(count: orderedURLs.count, shouldContinue: {
                self.vaultSessionID == sessionID && !self.entryTransferState.isCancellationRequested(operationID)
            }) { index in
                let url = orderedURLs[index]
                do {
                    let ids = try await self.importLocalFile(destinationFolderID: destination, sourceApplication: "Files", compressionChoice: compressionChoices[url]) {
                        VaultLocalImportFile(url: url)
                    }
                    importedIDs.formUnion(ids)
                } catch is CancellationError {
                } catch {
                    failedNames.append(url.lastPathComponent)
                }
                completedCount += 1
                self.entryTransferState.update(
                    operationID,
                    detail: "Imported \(importedIDs.count) of \(urls.count)",
                    progress: Double(completedCount) / Double(urls.count),
                    currentItemName: url.lastPathComponent,
                    previewURL: url
                )
            }
        }
        batchTask = task
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        batchTask = nil
        let cancelled = Task.isCancelled || vaultSessionID != sessionID || entryTransferState.isCancellationRequested(operationID)
        if cancelled {
            entryTransferState.finishCancellation(operationID)
            statusMessage = "Import stopped after \(importedIDs.count) of \(urls.count) items."
        } else if !importedIDs.isEmpty {
            entryTransferState.complete(operationID, label: "Import done", detail: "\(importedIDs.count) of \(urls.count) imported")
            statusMessage = "Imported \(importedIDs.count) item\(importedIDs.count == 1 ? "" : "s")."
        } else {
            let message = failedNames.isEmpty
                ? VaultOperationError.importFailed(count: urls.count).localizedDescription
                : "\(failedNames.count) item\(failedNames.count == 1 ? "" : "s") could not be imported: \(failedNames.prefix(3).joined(separator: ", "))\(failedNames.count > 3 ? "…" : "")"
            entryTransferState.fail(operationID, error: VaultImportFailure(message: message))
        }
        if !failedNames.isEmpty && !cancelled && !importedIDs.isEmpty {
            let message = "\(failedNames.count) item\(failedNames.count == 1 ? "" : "s") could not be imported: \(failedNames.prefix(3).joined(separator: ", "))\(failedNames.count > 3 ? "…" : "")"
            recordImportFailure(message)
        }
        if vaultSessionID == sessionID {
            routeNewReadingEntriesToBooks(previousIDs: Set(manifest.entries.map(\.id)).subtracting(importedIDs))
            finishLocalImports(importedIDs, destinationFolderID: destination)
        }
        return !importedIDs.isEmpty
    }

    func importLocalFile(
        destinationFolderID: UUID?,
        sourceApplication: String,
        compressionChoice: MediaCompressionChoice? = nil,
        load: @MainActor () async throws -> VaultLocalImportFile
    ) async throws -> Set<UUID> {
        let sessionID = vaultSessionID
        try await localImportLimiter.acquire()
        defer { Task { await localImportLimiter.release() } }
        try Task.checkCancellation()
        guard sessionID == vaultSessionID, let folderURL, let key else { throw CancellationError() }
        let file = try await load()
        defer {
            if let directory = file.cleanupDirectory { try? FileManager.default.removeItem(at: directory) }
        }
        try Task.checkCancellation()
        guard sessionID == vaultSessionID else { throw CancellationError() }
        let baseline = manifest
        let result = try await prepareAndCommitImport(baseline: baseline, folderURL: folderURL, key: key) {
            try VaultStore.importFile(
                at: file.url,
                folderURL: folderURL,
                key: key,
                currentManifest: baseline,
                destinationFolderID: destinationFolderID,
                persistManifest: false,
                originalName: file.originalName,
                sourceApplication: sourceApplication,
                contentType: file.contentType,
                compressionChoice: compressionChoice
            )
        }
        return result.entryIDs
    }

    func finishLocalImports(_ ids: Set<UUID>, destinationFolderID: UUID?) {
        let newIDs = Set(manifest.entries.filter { ids.contains($0.id) && !$0.ephemeralDuplicate }.map(\.id))
        syncStatus = localSaveStatus()
        scheduleEntryUploadMonitoring(newIDs)
        for entry in manifest.entries where newIDs.contains(entry.id) {
            scheduleDeferredLinkEnrichment(for: entry)
        }
        Task { await applyAutomaticNames(to: newIDs, destinationFolderID: destinationFolderID) }
    }

    private func beginLocalImportBatch() {
        localImportBatchCount += 1
        isBusy = true
        beginMediaImportBatch()
    }

    private func endLocalImportBatch() {
        localImportBatchCount = max(0, localImportBatchCount - 1)
        if localImportBatchCount == 0 { isBusy = false }
        endMediaImportBatch()
    }

    func importMangaFolder(_ directory: URL) async {
        await importGate.acquire()
        defer { Task { await importGate.release() } }
        guard let folderURL, let key else { return }
        let didAccess = directory.startAccessingSecurityScopedResource()
        defer { if didAccess { directory.stopAccessingSecurityScopedResource() } }
        let archives: [URL] = await Task.detached(priority: .utility) { () -> [URL] in
            let keys: [URLResourceKey] = [.isRegularFileKey]
            guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: keys) else { return [] }
            return enumerator.compactMap { $0 as? URL }
                .filter { $0.pathExtension.lowercased() == "cbz" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }.value
        guard !archives.isEmpty else {
            recordImportFailure("No CBZ files were found in that folder.", label: "Manga import failed")
            return
        }

        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        let startingManifest = manifest
        let sessionID = vaultSessionID
        transferProgress = 0.05
        syncStatus = "Importing \(archives.count) manga files in background"
        let sourceFolderName = directory.lastPathComponent
        let result = await Task.detached(priority: .userInitiated) {
            MangaImportPipeline.importArchives(
                archives,
                sourceFolderName: sourceFolderName,
                folderURL: folderURL,
                key: key,
                startingManifest: startingManifest,
                persistManifest: false
            )
        }.value
        do {
            _ = try await commitPreparedImport(result.manifest, baseline: startingManifest, folderURL: folderURL, key: key, sessionID: sessionID)
        } catch {
            recordImportFailure(error, label: "Manga import failed")
            transferProgress = nil
            return
        }
        let imported = result.imported
        let duplicates = result.duplicates
        let failures = result.failures
        transferProgress = nil
        statusMessage = duplicates == 0
            ? "Imported \(imported) manga chapter\(imported == 1 ? "" : "s") into series folders."
            : "Imported \(imported) missing chapter\(imported == 1 ? "" : "s"); \(duplicates) duplicate\(duplicates == 1 ? "" : "s") staged temporarily."
        if !failures.isEmpty {
            recordImportFailure("Could not import: \(failures.prefix(3).joined(separator: ", "))", label: "Manga import failed")
        }
        syncStatus = localSaveStatus("Manga saved")
    }

    /// Downloads a browsed source chapter, packs it into a CBZ, and imports it
    /// into the vault's manga shelf. Returns the created entry so the UI can
    /// open the reader.
    @discardableResult
    func importSourceChapter(
        _ chapter: MangaSourceChapter,
        item: MangaSourceItem,
        source: MangaSource
    ) async -> VaultEntry? {
        await importGate.acquire()
        defer { Task { await importGate.release() } }
        guard let folderURL, let key else { return nil }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        let baseline = manifest
        let sessionID = vaultSessionID
        do {
            let result = try await MangaSourceImport.importChapter(
                item: item,
                chapter: chapter,
                sourceName: source.name,
                folderURL: folderURL,
                key: key,
                currentManifest: baseline,
                mangaRootID: nil,
                persistManifest: false
            )
            _ = try await commitPreparedImport(result.manifest, baseline: baseline, folderURL: folderURL, key: key, sessionID: sessionID)
            statusMessage = "Imported \(result.entry.bookTitle ?? result.entry.originalName)"
            return result.entry
        } catch {
            recordImportFailure(error, label: "Manga import failed")
            return nil
        }
    }

    /// Adds a manga series to the library as an immediate, queued promise.
    /// The series folder is created right away and a background task is
    /// started that downloads chapters one at a time (paced to respect the
    /// source's rate limits), importing each into the folder as it lands.
    @discardableResult
    func queueMangaImport(
        item: MangaSourceItem,
        source: MangaSource
    ) async -> UUID? {
        guard folderURL != nil, key != nil else { return nil }
        guard let adapter = MangaSourceRegistry.adapter(for: source) else {
            recordImportFailure("This source has no live adapter yet.", label: "Manga import failed")
            return nil
        }
        let folderID = registerMangaSeriesFolder(for: item.title)
        guard folderID != nil else {
            recordImportFailure("Could not create the manga series folder.", label: "Manga import failed")
            return nil
        }

        let operationID = entryTransferState.log(
            "Adding \(item.title)",
            detail: "Queued",
            progress: 0,
            currentItemName: item.title,
            systemImage: "arrow.down.circle"
        )
        statusMessage = "Added \(item.title) to your library — downloading chapters…"

        Task { [weak self] in
            guard let self else { return }
            do {
                let chapters = try await adapter.chapters(for: item)
                guard !chapters.isEmpty else {
                    await MainActor.run {
                        self.entryTransferState.fail(operationID, error: MangaSourceImport.ImportError.noChapters)
                        self.statusMessage = "No downloadable chapters for \(item.title)."
                    }
                    return
                }
                let ordered = chapters.sorted { lhs, rhs in
                    let l = lhs.chapter ?? .greatestFiniteMagnitude
                    let r = rhs.chapter ?? .greatestFiniteMagnitude
                    return l == r
                        ? (lhs.publishedAt ?? .distantPast) < (rhs.publishedAt ?? .distantPast)
                        : l < r
                }
                var imported = 0
                var failed = 0
                let total = ordered.count
                for chapter in ordered {
                    try Task.checkCancellation()
                    if await self.importSourceChapter(chapter, item: item, source: source) != nil {
                        imported += 1
                        self.entryTransferState.update(
                            operationID,
                            detail: "Imported \(imported) of \(total) chapters",
                            progress: Double(imported) / Double(total),
                            currentItemName: chapter.chapter.map { "Chapter \($0)" } ?? item.title
                        )
                    } else {
                        failed += 1
                    }
                }
                await MainActor.run {
                    if imported == 0 && failed > 0 {
                        self.entryTransferState.fail(operationID, error: MangaSourceImport.ImportError.downloadFailed(item.title))
                        self.statusMessage = "Could not download any chapters for \(item.title)."
                    } else {
                        self.entryTransferState.complete(operationID, detail: "Imported \(imported) chapter\(imported == 1 ? "" : "s") — \(failed) skipped")
                        self.statusMessage = "Added \(item.title) to your library."
                    }
                }
            } catch {
                await MainActor.run {
                    self.entryTransferState.fail(operationID, error: error)
                }
            }
        }
        return folderID
    }

    private func registerMangaSeriesFolder(for title: String) -> UUID? {
        let normalized = BookArchiveService.normalizedSeriesTitle(title)
        if let existing = currentFolders.first(where: {
            $0.parentID != nil && BookArchiveService.normalizedSeriesTitle($0.name).caseInsensitiveCompare(normalized) == .orderedSame
        }) {
            return existing.id
        }
        let mangaID = currentFolders.first(where: {
            $0.parentID == nil && $0.name.caseInsensitiveCompare("Manga") == .orderedSame
        })?.id
        createFolder(named: normalized, iconName: "books.vertical.fill", parentID: mangaID)
        return currentFolders.first(where: {
            $0.parentID == mangaID && BookArchiveService.normalizedSeriesTitle($0.name).caseInsensitiveCompare(normalized) == .orderedSame
        })?.id
    }

    @discardableResult
    func importPayloads(_ payloads: [ImportPayload]) async -> Bool {
        await importPayloads(payloads, destinationFolderID: selectedFolderID)
    }

    @discardableResult
    func replaceArchive(_ entry: VaultEntry, with media: [LoadedSocialPostArchive.Media], sourceApplication: String? = nil, sourceURL: String? = nil) async -> Bool {
        guard await saveArchiveMedia(media, sourceApplication: sourceApplication, sourceURL: sourceURL, destinationFolderID: entry.folderID) else { return false }
        moveToTrash(entryIDs: [entry.id])
        statusMessage = "Saved media to the folder and replaced the post."
        return true
    }

    @discardableResult
    func saveArchiveMedia(_ media: [LoadedSocialPostArchive.Media], sourceApplication: String? = nil, sourceURL: String? = nil, destinationFolderID: UUID?) async -> Bool {
        guard !media.isEmpty else { return false }
        var payloads: [ImportPayload] = []
        for item in media {
            guard let url = try? await item.preparedFileURL(),
                  let data = await Task.detached(priority: .userInitiated, operation: {
                      try? Data(contentsOf: url)
                  }).value else { continue }
            let contentType = UTType(item.metadata.contentTypeIdentifier) ?? (item.metadata.kind == .photo ? .jpeg : .mpeg4Movie)
            let ext = contentType.preferredFilenameExtension ?? (item.metadata.kind == .photo ? "jpg" : "mp4")
            payloads.append(ImportPayload(
                data: data,
                originalName: "post-\(item.id + 1).\(ext)",
                contentType: contentType,
                kind: VaultStore.kind(for: contentType),
                capturedAt: Date(),
                sourceURL: item.metadata.sourceURL,
                sourceApplication: sourceApplication ?? sourceURL
            ))
        }
        guard !payloads.isEmpty else {
            recordImportFailure("No media could be read from this archive.")
            return false
        }
        let ok = await importPayloads(payloads, destinationFolderID: destinationFolderID)
        statusMessage = ok ? "Saved \(payloads.count) item\(payloads.count == 1 ? "" : "s") from the archive." : statusMessage
        return ok
    }

    @discardableResult
    func importPayloads(
        _ payloads: [ImportPayload],
        destinationFolderID: UUID?,
        restorationFolders: [VaultFolder] = [],
        compressionChoice: MediaCompressionChoice? = nil
    ) async -> Bool {
        guard !payloads.isEmpty, let folderURL, let key else { return false }
        beginLocalImportBatch()
        defer { endLocalImportBatch() }
        errorMessage = nil
        let sessionID = vaultSessionID
        var importedIDs = Set<UUID>()
        var failedNames: [String] = []
        // Heaviest first so the biggest payloads claim lanes before the small
        // ones instead of leaving them waiting behind a long tail.
        let orderedPayloads = payloads.sorted { $0.data.count > $1.data.count }
        await VaultLocalImportScheduler.run(count: orderedPayloads.count, shouldContinue: { self.vaultSessionID == sessionID }) { index in
            let payload = orderedPayloads[index]
            do {
                try await self.localImportLimiter.acquire()
                defer { Task { await self.localImportLimiter.release() } }
                try Task.checkCancellation()
                guard self.vaultSessionID == sessionID else { throw CancellationError() }
                let baseline = self.manifest
                let result = try await self.prepareAndCommitImport(baseline: baseline, folderURL: folderURL, key: key) {
                    try VaultStore.importPayloads(
                        [payload],
                        folderURL: folderURL,
                        key: key,
                        currentManifest: baseline,
                        destinationFolderID: destinationFolderID,
                        restorationFolders: restorationFolders,
                        compressionChoice: compressionChoice,
                        persistManifest: false
                    )
                }
                importedIDs.formUnion(result.entryIDs)
            } catch is CancellationError {
            } catch {
                failedNames.append(payload.originalName)
            }
            self.statusMessage = "Imported \(importedIDs.count) of \(payloads.count) item\(payloads.count == 1 ? "" : "s")"
        }
        let duplicateCount = manifest.entries.filter { importedIDs.contains($0.id) && $0.ephemeralDuplicate }.count
        let newCount = max(0, importedIDs.count - duplicateCount)
        statusMessage = duplicateCount == 0
            ? "Imported \(newCount) item\(newCount == 1 ? "" : "s")."
            : "Imported \(newCount) new item\(newCount == 1 ? "" : "s"); \(duplicateCount) duplicate\(duplicateCount == 1 ? "" : "s") staged temporarily."
        if !failedNames.isEmpty {
            let message = "\(failedNames.count) item\(failedNames.count == 1 ? "" : "s") could not be imported: \(failedNames.prefix(3).joined(separator: ", "))\(failedNames.count > 3 ? "…" : "")"
            recordImportFailure(message)
        }
        if vaultSessionID == sessionID { finishLocalImports(importedIDs, destinationFolderID: destinationFolderID) }
        return !importedIDs.isEmpty
    }

    func previewURL(for entry: VaultEntry) async -> URL? {
        noteEntryAccessed(entry.id)
        if let cached = previewCache.value(for: entry.id), FileManager.default.fileExists(atPath: cached.path) { return cached }
        if let request = previewRequestTasks[entry.id] {
            return try? await awaitPreviewRequest(request, entryID: entry.id)
        }
        guard let folderURL, let key else { return nil }
        let request = Task { [weak self] in
            let available = await Task.detached(priority: .userInitiated) {
                VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL)
            }.value
            if !available {
                guard let self, await self.downloadEntry(entry, userInitiated: true) else {
                    throw CancellationError()
                }
            }
            try Task.checkCancellation()
            let decrypt = Task.detached(priority: .userInitiated) {
                try VaultStore.decryptedPreviewURL(for: entry, folderURL: folderURL, key: key)
            }
            return try await withTaskCancellationHandler {
                try await decrypt.value
            } onCancel: {
                decrypt.cancel()
            }
        }
        previewRequestTasks[entry.id] = request
        do {
            let url = try await awaitPreviewRequest(request, entryID: entry.id)
            previewRequestTasks[entry.id] = nil
            if let evicted = previewCache.insert(url, for: entry.id), evicted != url { try? FileManager.default.removeItem(at: evicted) }
            return url
        } catch is CancellationError {
            previewRequestTasks[entry.id] = nil
            return nil
        } catch {
            previewRequestTasks[entry.id] = nil
            entryTransferState.fail("Open " + entry.originalName, error: error)
            return nil
        }
    }

    private func awaitPreviewRequest(_ request: Task<URL, Error>, entryID: UUID) async throws -> URL {
        let consumer = UUID()
        previewRequestConsumers[entryID, default: []].insert(consumer)
        defer { releasePreviewConsumer(consumer, entryID: entryID) }
        return try await withTaskCancellationHandler {
            let url = try await request.value
            try Task.checkCancellation()
            return url
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.releasePreviewConsumer(consumer, entryID: entryID)
            }
        }
    }

    private func releasePreviewConsumer(_ consumer: UUID, entryID: UUID) {
        guard previewRequestConsumers[entryID]?.remove(consumer) != nil else { return }
        if previewRequestConsumers[entryID]?.isEmpty == true {
            previewRequestConsumers[entryID] = nil
            previewRequestTasks[entryID]?.cancel()
        }
    }

    /// Returns a playable asset for a video entry. Prefers a random-access
    /// streaming asset — playback can start almost immediately, without
    /// decrypting the whole file first. When the blob is not on the device,
    /// the asset streams the iCloud mirror placeholder directly, so playback
    /// begins on the first buffered chunks instead of after a full hydrate;
    /// falls back to the older full-download + full-decrypt-then-play path
    /// for legacy blob formats or if no streamable blob exists anywhere.
    /// The `retained` value must be kept alive by the caller for as long as
    /// the asset is in use; it's `nil` on the fallback path.
    func videoPlaybackAsset(for entry: VaultEntry) async -> (asset: AVURLAsset, retained: AnyObject?)? {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-ui-testing-content"),
           ProcessInfo.processInfo.environment["UI_TEST_DELAY_PLAYBACK"] == "1" {
            try? await Task.sleep(for: .seconds(6))
        }
        #endif
        noteEntryAccessed(entry.id)
        guard let folderURL, let key else { return nil }
        let contentTypeIdentifier = entry.contentType.identifier
        let cloudRoot = cloudFolderURL
        let streamed = await Task.detached(priority: .userInitiated) {
            VaultViewModel.makeStreamingPlaybackAsset(
                entry: entry,
                folderURL: folderURL,
                cloudRoot: cloudRoot,
                key: key,
                contentTypeIdentifier: contentTypeIdentifier
            )
        }.value
        if let streamed {
            return (streamed.asset, streamed.retained)
        }
        if !VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL) {
            guard await downloadEntry(entry, userInitiated: true) else { return nil }
        }
        let hydratedStream = await Task.detached(priority: .userInitiated) {
            VaultViewModel.makeStreamingPlaybackAsset(
                entry: entry,
                folderURL: folderURL,
                cloudRoot: cloudRoot,
                key: key,
                contentTypeIdentifier: contentTypeIdentifier
            )
        }.value
        if let streamed = hydratedStream {
            return (streamed.asset, streamed.retained)
        }
        guard let url = await previewURL(for: entry) else { return nil }
        return (AVURLAsset(url: url), nil)
    }

    /// The file opening this entry will read, when that file still has to come
    /// down from iCloud; `nil` when its bytes are already on this iPhone.
    /// Mirrors the order `makeStreamingPlaybackAsset` and `previewURL` use.
    func pendingCloudDownloadURL(for entry: VaultEntry) async -> URL? {
        guard !entry.ephemeralDuplicate, let folderURL else { return nil }
        let cloudRoot = cloudFolderURL
        return await Task.detached(priority: .userInitiated) { () -> URL? in
            func isPending(_ url: URL) -> Bool {
                guard let values = try? url.resourceValues(forKeys: [
                    .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
                ]), values.isUbiquitousItem == true else { return false }
                return values.ubiquitousItemDownloadingStatus == .notDownloaded
            }
            if VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL) {
                let localURL = VaultStore.blobFileURL(for: entry, folderURL: folderURL)
                return isPending(localURL) ? localURL : nil
            }
            guard let cloudRoot else { return nil }
            let mirrorURL = VaultStore.mirrorBlobURL(for: entry, cloudRoot: cloudRoot)
            return isPending(mirrorURL) ? mirrorURL : nil
        }.value
    }

    /// Builds the streaming asset from whichever copy of the blob exists:
    /// the local one when present, otherwise the iCloud mirror placeholder.
    /// Returns `nil` when there is nothing streamable, letting the caller
    /// fall back to the full-download path.
    private nonisolated static func makeStreamingPlaybackAsset(
        entry: VaultEntry,
        folderURL: URL,
        cloudRoot: URL?,
        key: SymmetricKey,
        contentTypeIdentifier: String
    ) -> (asset: AVURLAsset, retained: VaultVideoResourceLoaderDelegate)? {
        let purpose = "blob:\(entry.id.uuidString)"
        let localURL = VaultStore.blobFileURL(for: entry, folderURL: folderURL)
        if VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL) {
            // A vault whose working directory is itself a ubiquity folder
            // keeps placeholders here too; ask iCloud to start fetching what
            // playback will need while the reader streams what's arrived.
            VaultStore.requestDownloadIfNeeded(at: localURL)
            if let playback = makeAssetIfPossible(
                blobURL: localURL,
                accessFolderURL: folderURL,
                key: key,
                purpose: purpose,
                contentTypeIdentifier: contentTypeIdentifier
            ) {
                return playback
            }
        }
        guard !entry.ephemeralDuplicate else { return nil }
        let accessRoot = cloudRoot ?? folderURL
        let mirrorURL = VaultStore.mirrorBlobURL(for: entry, cloudRoot: accessRoot)
        guard FileManager.default.fileExists(atPath: mirrorURL.path) else { return nil }
        VaultStore.requestDownloadIfNeeded(at: mirrorURL)
        return makeAssetIfPossible(
            blobURL: mirrorURL,
            accessFolderURL: accessRoot,
            key: key,
            purpose: purpose,
            contentTypeIdentifier: contentTypeIdentifier
        )
    }

    private nonisolated static func makeAssetIfPossible(
        blobURL: URL,
        accessFolderURL: URL,
        key: SymmetricKey,
        purpose: String,
        contentTypeIdentifier: String
    ) -> (asset: AVURLAsset, retained: VaultVideoResourceLoaderDelegate)? {
        let playback = try? VaultVideoResourceLoaderDelegate.makeAsset(
            blobURL: blobURL,
            accessFolderURL: accessFolderURL,
            key: key,
            purpose: purpose,
            contentTypeIdentifier: contentTypeIdentifier
        )
        guard let playback else { return nil }
        return (playback.asset, playback.delegate)
    }

    /// Rewrites a note's encrypted document in place. The entry identity,
    /// folder, tags, and favorite state are preserved; only the blob and the
    /// searchable body text change.
    func saveNoteDocument(_ document: NoteDocument, for entry: VaultEntry) async -> Bool {
        guard isUnlocked, let folderURL, let key else { return false }
        do {
            let data = try VaultNoteService.encode(document)
            let searchable = VaultNoteService.searchableText(for: document)
            let snapshot = manifest
            let updated = try await Task.detached(priority: .userInitiated) {
                try VaultStore.replaceEntryData(
                    entry,
                    with: data,
                    contentType: .contextNote,
                    folderURL: folderURL,
                    key: key,
                    currentManifest: snapshot,
                    preserveOriginalName: true
                )
            }.value
            manifest = updated
            previewRequestTasks[entry.id]?.cancel()
            previewRequestTasks[entry.id] = nil
            if let stale = previewCache.removeValue(forKey: entry.id) { try? FileManager.default.removeItem(at: stale) }
            mutateManifestAndPersist(syncMessage: "Updated encrypted note") { manifest in
                guard let index = manifest.entries.firstIndex(where: { $0.id == entry.id }) else { return }
                manifest.entries[index].linkTitle = document.title.isEmpty ? "New Note" : document.title
                manifest.entries[index].linkSubtitle = VaultNoteService.cardPreview(from: searchable ?? "")
                manifest.entries[index].ocrText = searchable
                manifest.entries[index].ocrIndexedAt = Date()
                manifest.entries[index].ocrVersion = VaultOCRService.currentVersion
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func saveMarkdownFile(_ text: String, for entry: VaultEntry) async -> Bool {
        guard isUnlocked, let folderURL, let key else { return false }
        do {
            let data = Data(text.utf8)
            let searchable = VaultNoteService.searchableText(for: VaultNoteService.makeDocument(title: "", body: text))
            let snapshot = manifest
            let updated = try await Task.detached(priority: .userInitiated) {
                try VaultStore.replaceEntryData(
                    entry,
                    with: data,
                    contentType: entry.contentType,
                    folderURL: folderURL,
                    key: key,
                    currentManifest: snapshot,
                    preserveOriginalName: true
                )
            }.value
            manifest = updated
            previewRequestTasks[entry.id]?.cancel()
            previewRequestTasks[entry.id] = nil
            if let stale = previewCache.removeValue(forKey: entry.id) { try? FileManager.default.removeItem(at: stale) }
            let summary = VaultNoteService.markdownSummary(text)
            mutateManifestAndPersist(syncMessage: "Updated Markdown file") { manifest in
                guard let index = manifest.entries.firstIndex(where: { $0.id == entry.id }) else { return }
                manifest.entries[index].kind = .note
                manifest.entries[index].linkTitle = summary.title
                manifest.entries[index].linkSubtitle = summary.preview
                manifest.entries[index].ocrText = searchable
                manifest.entries[index].ocrIndexedAt = Date()
                manifest.entries[index].ocrVersion = VaultOCRService.currentVersion
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func thumbnailURL(
        for entry: VaultEntry,
        priority: VaultThumbnailLoadPriority = .visible,
        allowsCloudHydration: Bool = true
    ) async -> URL? {
        if entry.isMarkdownFile { return nil }
        let isHidden = entryIsInHiddenFolder(entry)
        thumbnailBackfillCancellationTasks.removeValue(forKey: entry.id)?.cancel()
        if let cached = thumbnailCache.value(for: entry.id), FileManager.default.fileExists(atPath: cached.path) { return cached }
        guard let folderURL, let key else { return nil }
        if entry.thumbnailBlobName == nil {
            // A revealed hidden item may rebuild its derivative from its own
            // encrypted original, but never contacts a link's website.
            guard !isHidden || entry.kind != .link || allowsHiddenLinkPreviewFetch else { return nil }
            if entry.kind == .link {
                guard priority == .visible else { return nil }
                await enrichLinkMetadataIfNeeded(for: entry)
                guard !Task.isCancelled,
                      let refreshed = manifest.entries.first(where: { $0.id == entry.id }),
                      refreshed.thumbnailBlobName != nil else { return nil }
                return await thumbnailURL(
                    for: refreshed,
                    priority: priority,
                    allowsCloudHydration: allowsCloudHydration
                )
            }
            let isAvailable = await Task.detached(priority: .utility) {
                VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL)
            }.value
            guard isAvailable || (allowsCloudHydration && priority == .visible) else { return nil }
            guard let backfill = scheduleThumbnailBackfill(for: entry, priority: priority) else {
                return nil
            }
            guard priority == .visible else { return nil }
            await backfill.value
            guard !Task.isCancelled,
                  let refreshed = entriesByID[entry.id],
                  refreshed.thumbnailBlobName != nil else { return nil }
            return await thumbnailURL(
                for: refreshed,
                priority: priority,
                allowsCloudHydration: allowsCloudHydration
            )
        }
        let deadline = Date().addingTimeInterval(priority == .visible ? 180 : 12)
        thumbnailRequestTicket &+= 1
        let ticket = thumbnailRequestTicket
        var attempt = 0
        repeat {
            guard !Task.isCancelled else { return nil }
            if let url = try? await thumbnailPipeline.createPreview(
                for: entry,
                folderURL: folderURL,
                key: key,
                priority: priority,
                allowsCloudDownload: allowsCloudHydration
            ) {
                guard !Task.isCancelled else { return nil }
                for evicted in thumbnailCache.insertEvicting(url, for: entry.id) where evicted != url {
                    try? FileManager.default.removeItem(at: evicted)
                }
                return url
            }
            guard allowsCloudHydration, !Task.isCancelled else { return nil }
            await hydrateThumbnailFromCloudIfNeeded(entry, localRoot: folderURL, priority: priority, ticket: ticket)
            attempt += 1
            do {
                // Back off while iCloud materializes the derivative so waiting
                // cells stop competing for hydration lanes they cannot use yet.
                try await Task.sleep(for: .milliseconds(min(2_000, 150 << min(attempt, 4))))
            } catch {
                return nil
            }
        } while Date() < deadline

        return nil
    }

    func renewThumbnailBackfill(for entryID: UUID) {
        thumbnailBackfillCancellationTasks.removeValue(forKey: entryID)?.cancel()
    }

    func cancelThumbnailBackfill(for entryID: UUID) {
        thumbnailBackfillCancellationTasks.removeValue(forKey: entryID)?.cancel()
        thumbnailBackfillCancellationTasks[entryID] = Task { @MainActor [weak self] in
            do {
                // SwiftUI can transiently remove and recreate a still-visible
                // cell while an import publishes its manifest. Give the new
                // cell time to renew demand before cancelling useful work.
                try await Task.sleep(for: .milliseconds(600))
            } catch {
                return
            }
            guard let self else { return }
            self.thumbnailBackfillTasks.removeValue(forKey: entryID)?.cancel()
            self.thumbnailBackfillCancellationTasks[entryID] = nil
        }
    }

    /// Records the library's display order so a visible cell can ask for the
    /// thumbnails that will scroll in next.
    func setThumbnailPrefetchOrder(_ entries: [VaultEntry]) {
        let ids = entries.map(\.id)
        guard ids != thumbnailPrefetchOrder else { return }
        thumbnailPrefetcher.cancelPending()
        thumbnailPrefetchRequestedIDs.removeAll()
        thumbnailPrefetchOrder = ids
        thumbnailPrefetchPositions = Dictionary(
            ids.enumerated().map { ($1, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    func prefetchThumbnails(near entryID: UUID) {
        guard let cloudRoot = cloudFolderURL,
              let localRoot = folderURL,
              let position = thumbnailPrefetchPositions[entryID] else { return }
        let lower = max(0, position - 12)
        let upper = min(thumbnailPrefetchOrder.count, position + 49)
        guard lower < upper else { return }
        var names: [String] = []
        for id in thumbnailPrefetchOrder[lower..<upper]
        where thumbnailPrefetchRequestedIDs.insert(id).inserted {
            guard let entry = entriesByID[id],
                  !entry.ephemeralDuplicate,
                  let name = entry.thumbnailBlobName,
                  thumbnailCache.value(for: id) == nil else { continue }
            names.append(name)
        }
        guard !names.isEmpty else { return }
        thumbnailPrefetcher.prefetch(names, localRoot: localRoot, cloudRoot: cloudRoot)
    }

    @discardableResult
    private func scheduleThumbnailBackfill(
        for entry: VaultEntry,
        priority: VaultThumbnailLoadPriority
    ) -> Task<Void, Never>? {
        if let existing = thumbnailBackfillTasks[entry.id], !existing.isCancelled { return existing }
        guard entry.thumbnailBlobName == nil,
              // Links own remote metadata thumbnails. Every locally stored
              // document/media type is a Quick Look candidate when it becomes
              // visible, including EPUB and formats imported before previews
              // were generated at import time.
              entry.kind != .link,
              let folderURL,
              let key else {
            return nil
        }

        let entryID = entry.id
        let task = Task(priority: priority.taskPriority) { [weak self] in
            guard let self else { return }
            defer {
                Task { @MainActor [weak self] in
                    self?.thumbnailBackfillTasks[entryID] = nil
                }
            }

            guard await self.thumbnailBackfillLimiter.acquire(priority: priority) else { return }
            var holdsBackfillSlot = true
            defer {
                if holdsBackfillSlot {
                    Task { await self.thumbnailBackfillLimiter.release() }
                }
            }

            do {
                try Task.checkCancellation()
                let available = await Task.detached(priority: .utility) {
                    VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL)
                }.value
                if !available {
                    // A body download can take minutes. Holding the only
                    // backfill permit through it left every local item that
                    // could render immediately waiting behind one iCloud fetch.
                    holdsBackfillSlot = false
                    await self.thumbnailBackfillLimiter.release()
                    guard await self.downloadEntry(entry, allowsHiddenEntry: true) else { return }
                    try Task.checkCancellation()
                    guard await self.thumbnailBackfillLimiter.acquire(priority: priority) else { return }
                    holdsBackfillSlot = true
                }
                try Task.checkCancellation()
                let work = Task.detached(priority: .utility) {
                    try VaultStore.generateThumbnailData(
                        for: entry,
                        folderURL: folderURL,
                        key: key
                    )
                }
                var thumbnailData = try await withTaskCancellationHandler(operation: {
                    try await work.value
                }, onCancel: {
                    work.cancel()
                })
                // The native generators above handle images, video, comics,
                // social post archives, and PDFs. Quick Look fills the same
                // encrypted-thumbnail cache for EPUB and other formats.
                let isHiddenEntry = self.entryIsInHiddenFolder(entry) && !self.allowsHiddenLinkPreviewFetch
                if thumbnailData == nil, entry.isSocialPostArchive, !isHiddenEntry,
                   UserDefaults.standard.object(forKey: "privacy.fetchLinkPreviews") as? Bool != false,
                   let url = entry.sourceURL.flatMap(URL.init(string:)) {
                    if let payload = await self.resolveGatedSharedMedia(from: url) {
                        thumbnailData = payload.thumbnailData
                    }
                }
                if thumbnailData == nil, entry.isWebPageArchive || entry.isStoreLinkArchive, !isHiddenEntry,
                   UserDefaults.standard.object(forKey: "privacy.fetchLinkPreviews") as? Bool != false,
                   let url = entry.sourceURL.flatMap(URL.init(string:)) {
                    thumbnailData = await WebPageArchiveService.thumbnailData(for: url)
                }
                if thumbnailData == nil, !entry.isWebPageArchive, !entry.isStoreLinkArchive, !entry.isSocialPostArchive, let preview = await self.previewURL(for: entry) {
                    let scale: CGFloat = 2.0
                    let request = QLThumbnailGenerator.Request(
                        fileAt: preview,
                        size: CGSize(width: 768, height: 768),
                        scale: scale,
                        representationTypes: .thumbnail
                    )
                    if let representation = try? await QLThumbnailGenerator.shared
                        .generateBestRepresentation(for: request) {
                        thumbnailData = representation.uiImage.jpegData(
                            compressionQuality: VaultThumbnailFormat.jpegQuality
                        )
                    }
                }
                guard let thumbnailData, !thumbnailData.isEmpty, !Task.isCancelled else { return }

                // Thumbnail generation may overlap encryption, but committing
                // its manifest update must wait for the sequential import slot.
                // Waiting for that slot must not pin the single backfill permit,
                // or one queued import starves every other thumbnail.
                if holdsBackfillSlot {
                    holdsBackfillSlot = false
                    await self.thumbnailBackfillLimiter.release()
                }
                await self.importGate.acquire(priority: .background)
                defer { Task { await self.importGate.release() } }
                try Task.checkCancellation()
                self.manifestGeneration += 1
                let generation = self.manifestGeneration
                let currentManifest = self.manifest
                guard currentManifest.entries.first(where: { $0.id == entryID })?.thumbnailBlobName == nil else {
                    return
                }
                let saved = try await self.manifestWriter.perform(generation: generation) {
                    try VaultStore.addThumbnailData(
                        thumbnailData,
                        for: entryID,
                        folderURL: folderURL,
                        key: key,
                        currentManifest: currentManifest
                    )
                }
                if generation == self.manifestGeneration, let saved {
                    self.applyThumbnailBackfillManifest(saved, entryID: entryID)
                    self.scheduleICloudUploadMonitoring()
                }
            } catch is CancellationError {
                return
            } catch {
                // A missing or temporarily unavailable original is not a
                // user-facing import failure; retry on a later visible pass.
            }
        }
        thumbnailBackfillTasks[entry.id] = task
        return task
    }

    private func applyThumbnailBackfillManifest(_ saved: VaultManifest, entryID: UUID) {
        guard let updated = saved.entries.first(where: { $0.id == entryID }) else { return }
        manifestStorage = saved
        replaceIndexedEntry(updated)
    }

    private func replaceIndexedEntry(_ updated: VaultEntry) {
        entriesByID[updated.id] = updated
        guard let folderID = updated.folderID,
              var entries = activeEntriesByFolderID[folderID],
              let index = entries.firstIndex(where: { $0.id == updated.id }) else { return }
        entries[index] = updated
        activeEntriesByFolderID[folderID] = entries
    }

    private func applyManifest(_ updated: VaultManifest) {
        let previous = manifestStorage
        if mediaImportBatchCount == 0 {
            objectWillChange.send()
        } else {
            manifestPublishPending = true
        }
        manifestStorage = updated
        if previous.folders != updated.folders {
            refreshVisibilityIndex()
            if isUnlocked { updateShareDestinationCatalog(from: updated.folders ?? []) }
        }
        tagCounts.removeAll(keepingCapacity: true)
        // Trash projections are read during body evaluation (the trash badge),
        // so they are materialized here — once per manifest change — instead
        // of filter+sorting the whole manifest on every render pass.
        trashedEntriesCache = updated.entries.filter { $0.deletedAt != nil }
            .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
        trashedFoldersCache = (updated.folders ?? []).filter { $0.deletedAt != nil }
            .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
        if !isApplyingPreparedLibraryIndex { scheduleRebuildLibraryIndex() }
    }

    private func updateShareDestinationCatalog(from folders: [VaultFolder]) {
        let destinations = Self.shareDestinations(from: folders)
        Task.detached(priority: .utility) {
            do {
                try VaultShareDestinationStore.save(destinations)
            } catch {
                VaultPrivacyLog.failure(
                    "share destination catalog update failed",
                    error: error,
                    category: "share-extension"
                )
            }
        }
    }

    static func shareDestinations(from folders: [VaultFolder]) -> [VaultShareDestination] {
        let active = folders.filter { $0.deletedAt == nil }
        let foldersByID = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0) })
        func isPrivateOrPINProtected(_ folder: VaultFolder) -> Bool {
            var current: VaultFolder? = folder
            var visited = Set<UUID>()
            while let value = current, visited.insert(value.id).inserted {
                if value.privateFolder || value.requiresPIN { return true }
                current = value.parentID.flatMap { foldersByID[$0] }
            }
            return false
        }
        return active.compactMap { folder -> VaultShareDestination? in
            guard !isPrivateOrPINProtected(folder),
                  folder.name.caseInsensitiveCompare("Input") != .orderedSame
            else { return nil }
            return VaultShareDestination(
                id: folder.id,
                name: folder.name,
                iconName: folder.displayIconName,
                parentID: folder.parentID,
                isHidden: VaultVisibilityPolicy.isInHiddenHierarchy(folderID: folder.id, folders: active),
                sortIndex: folder.sortIndex
            )
        }
    }

    static func requestedSharedDestinationID(
        metadata: SharedInboxMetadata,
        folders: [VaultFolder],
        inputFolderID: UUID
    ) -> UUID? {
        guard let requestedID = metadata.destinationFolderID else { return nil }
        guard shareDestinations(from: folders).contains(where: { $0.id == requestedID }) else {
            return inputFolderID
        }
        return requestedID
    }

    /// Runs the network half of a shared link after it is already saved:
    /// ordinary media pages become their media or a page archive, while social
    /// posts and everything else go through the regular enrichment pass.
    private func scheduleDeferredSharedLinkWork(for entry: VaultEntry) {
        guard entry.kind == .link, !entryIsInHiddenFolder(entry) || allowsHiddenLinkPreviewFetch else { return }
        Task(priority: .utility) { @MainActor [weak self] in
            guard let self else { return }
#if DEBUG
            if let resolver = self.testDeferredSharedLinkResolver {
                guard let payload = await resolver(entry) else { return }
                _ = await self.replaceSavedLink(
                    entry,
                    with: payload,
                    capturedAt: entry.capturedAt,
                    sourceApplication: entry.sourceApplication
                )
                return
            }
#endif
            if let url = await self.storedLinkURL(for: entry), TumblrMediaService.isTumblrURL(url) {
                let outcome = await self.migrateLegacySocialLinkIfNeeded(for: entry, sourceURL: url)
                if outcome == .archived || outcome == .unavailable { return }
            }
            if let url = await self.storedLinkURL(for: entry),
               self.socialArchiveProvider(for: url) == nil,
               Self.shouldConvertWebLink(url),
               await self.convertSavedWebLink(entry, url: url) {
                return
            }
            if let url = await self.storedLinkURL(for: entry),
               self.socialArchiveProvider(for: url) == nil,
               await self.archiveFullPage(for: entry, quiet: true) != nil {
                return
            }
            await self.enrichLinkMetadataIfNeeded(for: entry)
        }
    }

#if DEBUG
    func testDrainSharedInbox(_ items: [SharedInboxItem]) async {
        await performSharedInboxDrain(items: items)
    }
#endif

    private func convertSavedWebLink(_ entry: VaultEntry, url: URL) async -> Bool {
        guard let folderURL, let key else { return false }
        guard linkMetadataFetches.insert(entry.id).inserted else { return false }
        defer { linkMetadataFetches.remove(entry.id) }
        await linkMetadataLimiter.acquire()
        defer { Task { await linkMetadataLimiter.release() } }
        guard !Task.isCancelled, let payload = await resolveGatedWebLinkMedia(from: url) else { return false }
        return await replaceSavedLink(
            entry,
            with: payload,
            capturedAt: entry.capturedAt,
            sourceApplication: entry.sourceApplication
        )
    }

    private func replaceSavedLink(
        _ entry: VaultEntry,
        with payload: ImportPayload,
        capturedAt: Date?,
        sourceApplication: String?
    ) async -> Bool {
        guard let folderURL, let key else { return false }
        var replacement = payload
        replacement.capturedAt = replacement.capturedAt ?? capturedAt
        replacement.sourceApplication = replacement.sourceApplication ?? sourceApplication
        let replacementPayload = replacement

        await importGate.acquire(priority: .background)
        defer { Task { await importGate.release() } }
        guard !Task.isCancelled,
              manifest.entries.contains(where: { $0.id == entry.id && $0.kind == .link }) else { return false }
        let currentManifest = manifest
        manifestGeneration += 1
        let generation = manifestGeneration
        do {
            guard let replaced = try await manifestWriter.perform(generation: generation, {
                try VaultStore.replaceEntryWithPayload(
                    entry,
                    with: replacementPayload,
                    folderURL: folderURL,
                    key: key,
                    currentManifest: currentManifest
                )
            }) else { return false }
            manifest = replaced
            thumbnailCache.removeValue(forKey: entry.id)
            previewCache.removeValue(forKey: entry.id)
            scheduleICloudUploadMonitoring()
            return true
        } catch {
            return false
        }
    }

    private func scheduleDeferredLinkEnrichment(for entry: VaultEntry) {
        guard entry.kind == .link, !entryIsInHiddenFolder(entry) || allowsHiddenLinkPreviewFetch else { return }
        Task(priority: .utility) { @MainActor [weak self] in
            await self?.enrichLinkMetadataIfNeeded(for: entry)
        }
    }

    var allowsHiddenLinkPreviewFetch: Bool {
        UserDefaults.standard.object(forKey: "privacy.fetchHiddenLinkPreviews") as? Bool ?? true
    }

    func enrichLinkMetadataIfNeeded(for entry: VaultEntry) async {
        guard !entryIsInHiddenFolder(entry) || allowsHiddenLinkPreviewFetch else { return }
        if let existing = linkMetadataTasks[entry.id] {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performLinkMetadataEnrichment(for: entry)
        }
        linkMetadataTasks[entry.id] = task
        await task.value
        linkMetadataTasks[entry.id] = nil
    }

    private func fetchQuickLinkMetadata(for url: URL) async -> VaultLinkPreviewMetadata? {
        // Enrichment starts one task per entry, so a bulk link import hammers
        // each host with simultaneous preview requests without this.
        await VaultNetworkFetchGate.shared.acquire(for: url)
        defer { Task { await VaultNetworkFetchGate.shared.release(for: url) } }
        let provider = LPMetadataProvider()
        provider.timeout = 6
        provider.shouldFetchSubresources = true
        guard let metadata = try? await provider.startFetchingMetadata(for: url) else { return nil }

        let title = metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle = metadata.url?.host?.replacingOccurrences(of: "www.", with: "")
            ?? url.host?.replacingOccurrences(of: "www.", with: "")
        var thumbnailData: Data?
        if let imageProvider = metadata.imageProvider,
           imageProvider.canLoadObject(ofClass: UIImage.self),
           let image = try? await loadSharedImage(from: imageProvider) {
            thumbnailData = image.preparingThumbnail(of: CGSize(
                width: VaultThumbnailFormat.maxPixelSize,
                height: VaultThumbnailFormat.maxPixelSize
            ))?.jpegData(compressionQuality: VaultThumbnailFormat.jpegQuality)
        }
        guard title?.isEmpty == false || subtitle?.isEmpty == false || thumbnailData != nil else { return nil }
        return VaultLinkPreviewMetadata(
            title: title?.isEmpty == false ? title : nil,
            subtitle: subtitle?.isEmpty == false ? subtitle : nil,
            thumbnailData: thumbnailData
        )
    }

    private func commitLinkPreviewMetadata(
        entryID: UUID,
        metadata: VaultLinkPreviewMetadata,
        folderURL: URL,
        key: SymmetricKey
    ) async throws -> Bool {
        try await commitLinkMetadata(
            entryID: entryID,
            title: metadata.title,
            subtitle: metadata.subtitle,
            thumbnailData: metadata.thumbnailData,
            folderURL: folderURL,
            key: key,
            metadataVersion: 1,
            resolvedVideoURL: nil,
            clearResolvedVideoURL: false
        )
    }

    /// A link card with no title, subtitle, poster, or video reads as blank in
    /// the library. Treat that as unresolved even when the manifest already
    /// carries the metadata version, so an earlier failed pass cannot strand
    /// the entry until the hour-long refresh window expires.
    private func entryHasLinkMetadata(_ entry: VaultEntry) -> Bool {
        if entry.linkTitle?.isEmpty == false { return true }
        if entry.linkSubtitle?.isEmpty == false { return true }
        if entry.linkResolvedVideoURL?.isEmpty == false { return true }
        if entry.thumbnailBlobName?.isEmpty == false { return true }
        return false
    }

    private func performLinkMetadataEnrichment(for entry: VaultEntry) async {
        let shouldFetchPreviews = UserDefaults.standard.object(forKey: "privacy.fetchLinkPreviews") as? Bool ?? true
        guard shouldFetchPreviews else { return }
        guard entry.kind == .link, let folderURL, let key else { return }
        guard !entryTransferState.isSuppressed(key: Self.linkWorkOperationKey(entry.id)) else { return }
        guard let preview = await previewURL(for: entry),
              let data = try? Data(contentsOf: preview),
              let rawURL = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: rawURL) else { return }

        let isTweet = TweetMetadataService.isTweetURL(url)
        let isInstagram = InstagramMediaService.isInstagramURL(url)
        let isTumblr = TumblrMediaService.isTumblrURL(url)
        let isReddit = RedditMediaService.isRedditURL(url)
        let isRedgifs = RedgifsMediaService.isRedgifsURL(url)
        let isGofile = GofileMediaService.isGofileURL(url)
        let isBunkr = BunkrMediaService.isBunkrURL(url)
        let isTurbo = TurboImageHostMediaService.isTurboImageHostURL(url)
        let isPixeldrain = PixeldrainMediaService.isPixeldrainURL(url)
        let isPixeldrainList = PixeldrainMediaService.isPixeldrainListURL(url)
        if let retryAfter = linkMetadataRetryAfter[entry.id], retryAfter > Date() { return }

        guard linkMetadataFetches.insert(entry.id).inserted else { return }
        defer { linkMetadataFetches.remove(entry.id) }

        let isArchivableSocial = socialArchiveProvider(for: url) != nil
        let isMediaLink = isTweet || isInstagram || isTumblr || isReddit || isRedgifs || isGofile || isBunkr || isTurbo || isPixeldrain || isArchivableSocial
        let requiredMetadataVersion = isMediaLink ? (isBunkr || isPixeldrainList ? 7 : 6) : 2
        if !isArchivableSocial,
           let fetched = entry.linkMetadataFetchedAt,
           Date().timeIntervalSince(fetched) < 60 * 60,
           (entry.linkMetadataVersion ?? 0) >= requiredMetadataVersion,
           entryHasLinkMetadata(entry) { return }
        await linkMetadataLimiter.acquire()
        defer { Task { await linkMetadataLimiter.release() } }
        guard !Task.isCancelled else { return }

        let resolveOperationID: UUID?
        if isMediaLink {
            let host = url.host ?? "unknown"
            resolveOperationID = entryTransferState.log(
                "Resolving \(host) post",
                detail: Self.linkPathDescriptor(for: url) ?? url.absoluteString,
                currentItemName: Self.operationDisplayName(for: entry, sourceURL: url),
                previewURL: url,
                systemImage: "network",
                key: Self.linkWorkOperationKey(entry.id),
                cancellation: { [weak self] in self?.linkMetadataTasks[entry.id]?.cancel() }
            )
        } else {
            resolveOperationID = nil
        }

        var title: String?
        var subtitle: String?
        var thumbnailData: Data?
        var resolvedVideoURL: String?

        // Helper to download thumbnail from URL
        func downloadThumb(_ thumbURL: URL?) async {
            guard let thumbURL, let imgData = await TweetMetadataService.fetchImageData(from: thumbURL),
                  let image = UIImage(data: imgData) else { return }
            thumbnailData = image.preparingThumbnail(of: CGSize(width: 480, height: 480))?
                .jpegData(compressionQuality: 0.78)
        }

        if isTweet {
            await xRequestLimiter.acquire()
            defer {
                Task {
                    await xRequestPacer.recordCompletion()
                    await xRequestLimiter.release()
                }
            }
            guard !Task.isCancelled else { return }
            do {
                try await xRequestPacer.waitForTurn()
            } catch {
                return
            }
        }

        var mediaLinkResolved = !isMediaLink
        // Archivable posts (X, Instagram, Reddit, Tumblr) carry full text,
        // author, and every media item. The lightweight enrichment pass must
        // not downgrade them into media-only link cards or replace the archive
        // with a bare video: an Instagram reel is a post, not a movie file.
        let archiveProvider = socialArchiveProvider(for: url)
        var archiveOutcome: SocialLinkMigrationOutcome?
        if let archiveProvider {
            let outcome = await migrateLegacySocialLinkIfNeeded(for: entry, sourceURL: url, claimedByCaller: isTumblr)
            archiveOutcome = outcome
            mediaLinkResolved = outcome == .archived
            if outcome == .archived {
                if let resolveOperationID {
                    entryTransferState.complete(
                        resolveOperationID,
                        label: "Archived: \(Self.operationDisplayName(for: entry, sourceURL: url))",
                        detail: "Saved as \(["X", "Instagram"].contains(archiveProvider) ? "an" : "a") \(archiveProvider) post"
                    )
                }
                return
            }
        }
        // The archive pass did not replace the entry — a private, removed, or
        // rate-limited post, or work that is still queued. Fill the card from
        // the post's own metadata so the link never stays blank, and let the
        // archive pass retry on its own schedule.
        if isTweet {
            if let tweet = await TweetMetadataService.fetch(for: url) {
                mediaLinkResolved = true
                title = tweet.displayTitle
                subtitle = tweet.text
                await downloadThumb(tweet.imageURL)
                if let bestVideo = tweet.videoURLs.first {
                    resolvedVideoURL = bestVideo.absoluteString
                }
            }
        } else if isInstagram {
            if let ig = await InstagramMediaService.fetchMedia(for: url) {
                mediaLinkResolved = true
                title = ig.author
                subtitle = ig.caption
                if let bestVideo = ig.videoURLs.first {
                    resolvedVideoURL = bestVideo.absoluteString
                }
                // A post that could not be archived still shows its own poster
                // instead of an empty tile.
                await downloadThumb(ig.media.first?.thumbnailURL ?? ig.imageURLs.first)
            }
        } else if isTumblr {
            if let tumblr = await TumblrMediaService.fetchPost(for: url) {
                mediaLinkResolved = true
                title = tumblr.title.isEmpty ? tumblr.author : tumblr.title
                subtitle = tumblr.text
                if let bestVideo = tumblr.videoURLs.first {
                    resolvedVideoURL = bestVideo.absoluteString
                } else if let bestImage = tumblr.imageURLs.first {
                    resolvedVideoURL = bestImage.absoluteString
                }
            }
        } else if isReddit {
            if let result = await RedditMediaService.fetchMedia(for: url) {
                mediaLinkResolved = true
                title = result.title
                subtitle = "reddit.com"
                if let thumb = result.thumbnailURL { await downloadThumb(thumb) }
                if let bestVideo = result.videoURLs.first {
                    resolvedVideoURL = bestVideo.absoluteString
                } else if let bestImage = result.imageURLs.first {
                    resolvedVideoURL = bestImage.absoluteString
                }
            }
        } else if isRedgifs {
            if let result = await RedgifsMediaService.fetchMedia(for: url) {
                mediaLinkResolved = true
                title = result.title
                subtitle = "redgifs.com"
                if let thumb = result.thumbnailURL { await downloadThumb(thumb) }
                if let bestVideo = result.videoURLs.first {
                    resolvedVideoURL = bestVideo.absoluteString
                }
            }
        } else if isGofile {
            if let result = await GofileMediaService.fetchMedia(for: url) {
                mediaLinkResolved = true
                title = result.title
                subtitle = "gofile.io"
                if let thumb = result.thumbnailURL { await downloadThumb(thumb) }
                if let bestVideo = result.videoURLs.first {
                    resolvedVideoURL = bestVideo.absoluteString
                } else if let bestImage = result.imageURLs.first {
                    resolvedVideoURL = bestImage.absoluteString
                }
            }
        } else if isBunkr {
            if let result = await BunkrDownloaderService.fetchLinkMetadata(for: url) {
                mediaLinkResolved = true
                title = result.title
                subtitle = "bunkr • tap to browse"
                if let thumb = result.thumbnailURL { await downloadThumb(thumb) }
            }
        } else if isPixeldrainList {
            if let result = await BunkrDownloaderService.fetchLinkMetadata(for: url) {
                mediaLinkResolved = true
                title = result.title
                subtitle = "pixeldrain • tap to browse"
                if let thumb = result.thumbnailURL { await downloadThumb(thumb) }
            }
        } else if isTurbo {
            if let result = await TurboImageHostMediaService.fetchMedia(for: url) {
                mediaLinkResolved = true
                title = result.title
                subtitle = "turboimagehost.com"
                if let thumb = result.thumbnailURL { await downloadThumb(thumb) }
                if let bestImage = result.imageURLs.first {
                    resolvedVideoURL = bestImage.absoluteString
                }
            }
        } else if isPixeldrain {
            if let result = await PixeldrainMediaService.fetchMedia(for: url) {
                mediaLinkResolved = true
                title = result.title
                subtitle = "pixeldrain.com"
                if let thumb = result.thumbnailURL { await downloadThumb(thumb) }
                if let bestVideo = result.videoURLs.first {
                    resolvedVideoURL = bestVideo.absoluteString
                } else if let bestImage = result.imageURLs.first {
                    resolvedVideoURL = bestImage.absoluteString
                }
            }
        } else {
            let provider = LPMetadataProvider()
            provider.timeout = 12
            provider.shouldFetchSubresources = true
            let metadata = try? await provider.startFetchingMetadata(for: url)
            title = metadata?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            subtitle = metadata?.url?.host?.replacingOccurrences(of: "www.", with: "")
                ?? url.host?.replacingOccurrences(of: "www.", with: "")
            if let imageProvider = metadata?.imageProvider,
               imageProvider.canLoadObject(ofClass: UIImage.self),
               let image = try? await loadSharedImage(from: imageProvider) {
                thumbnailData = image.preparingThumbnail(of: CGSize(
                    width: VaultThumbnailFormat.maxPixelSize,
                    height: VaultThumbnailFormat.maxPixelSize
                ))?.jpegData(compressionQuality: VaultThumbnailFormat.jpegQuality)
            }
        }

        if thumbnailData == nil, !Task.isCancelled, socialArchiveProvider(for: url) == nil {
            thumbnailData = await WebPageArchiveService.thumbnailData(for: url)
        }

        if let resolveOperationID, entryTransferState.isCancellationRequested(resolveOperationID) {
            return
        }
        guard mediaLinkResolved else {
            scheduleLinkRetry(for: entry.id, after: isTweet ? 15 * 60 : 5 * 60)
            if let resolveOperationID {
                let error = if let archiveProvider {
                    await socialArchiveFailure(provider: archiveProvider, url: url)
                } else {
                    VaultOperationError.mediaUnavailable(url.host ?? "link")
                }
                entryTransferState.fail(resolveOperationID, error: error)
            }
            return
        }
        // A post whose archive could not be fetched keeps its backoff, so the
        // next archive attempt is paced instead of firing on every redraw.
        if archiveOutcome == nil {
            clearLinkRetry(for: entry.id)
        }

        do {
            let committed = try await commitLinkMetadata(
                entryID: entry.id,
                title: title?.isEmpty == false ? title : nil,
                subtitle: subtitle,
                thumbnailData: thumbnailData,
                folderURL: folderURL,
                key: key,
                metadataVersion: requiredMetadataVersion,
                resolvedVideoURL: resolvedVideoURL,
                clearResolvedVideoURL: isBunkr || isPixeldrainList
            )
            guard committed else {
                if let resolveOperationID {
                    entryTransferState.complete(
                        resolveOperationID,
                        label: "Skipped: \(Self.operationDisplayName(for: entry, sourceURL: url))",
                        detail: "Entry changed before metadata finished"
                    )
                }
                return
            }
            thumbnailCache.removeValue(forKey: entry.id)
            if isMediaLink {
                if resolvedVideoURL != nil {
                    if let resolveOperationID {
                        entryTransferState.complete(
                            resolveOperationID,
                            label: "Resolved: \(Self.operationDisplayName(for: entry, sourceURL: url))",
                            detail: "Video ready to download"
                        )
                    }
                } else {
                    let detail: String
                    if isBunkr || isPixeldrainList {
                        detail = "Album ready — open to choose media"
                    } else if archiveOutcome == .unavailable || archiveOutcome == .deferred {
                        detail = "Post details saved — archive will retry"
                    } else {
                        detail = "No video found — using thumbnail"
                    }
                    if let resolveOperationID {
                        entryTransferState.complete(
                            resolveOperationID,
                            label: "Resolved: \(Self.operationDisplayName(for: entry, sourceURL: url))",
                            detail: detail
                        )
                    }
                }
            }
        } catch {
            if let resolveOperationID {
                entryTransferState.fail(resolveOperationID, error: error)
            }
            // Keep the saved link usable when a site blocks metadata requests.
        }
    }

    static let linkRetryScheduleDefaultsKey = "links.retryAfter"

    /// The archive backoff has to outlive the process. It is the only thing
    /// stopping a link that keeps failing — a rate-limited X post, say — from
    /// being retried on every single cold launch.
    static func loadLinkMetadataRetrySchedule(
        defaults: UserDefaults = .standard,
        now: Date = Date()
    ) -> [UUID: Date] {
        guard let stored = defaults.dictionary(forKey: linkRetryScheduleDefaultsKey) as? [String: Double] else {
            return [:]
        }
        var schedule: [UUID: Date] = [:]
        for (rawID, interval) in stored {
            guard let id = UUID(uuidString: rawID) else { continue }
            let deadline = Date(timeIntervalSince1970: interval)
            guard deadline > now else { continue }
            schedule[id] = deadline
        }
        return schedule
    }

    private func persistLinkMetadataRetrySchedule() {
        let now = Date()
        linkMetadataRetryAfter = linkMetadataRetryAfter.filter { $0.value > now }
        if linkMetadataRetryAfter.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.linkRetryScheduleDefaultsKey)
        } else {
            let encoded = Dictionary(
                uniqueKeysWithValues: linkMetadataRetryAfter.map { ($0.key.uuidString, $0.value.timeIntervalSince1970) }
            )
            UserDefaults.standard.set(encoded, forKey: Self.linkRetryScheduleDefaultsKey)
        }
    }

    private func scheduleLinkRetry(for entryID: UUID, after interval: TimeInterval) {
        linkMetadataRetryAfter[entryID] = Date().addingTimeInterval(interval)
        persistLinkMetadataRetrySchedule()
    }

    private func clearLinkRetry(for entryID: UUID) {
        guard linkMetadataRetryAfter.removeValue(forKey: entryID) != nil else { return }
        persistLinkMetadataRetrySchedule()
    }

    /// Returns true for every archive-capable social post URL so legacy links
    /// never fall through to generic LinkPresentation/thumbnail enrichment.
    /// A network failure leaves the original link intact and schedules a later
    /// retry.
    func isArchivableSocialLink(_ url: URL) -> Bool {
        socialArchiveProvider(for: url) != nil
    }
    func archiveLinkOnDemand(_ entry: VaultEntry) async -> VaultEntry? {
        guard entry.kind == .link else { return nil }
        await retrySocialPostArchive(entry)
        return manifest.entries.first(where: { $0.id == entry.id })
    }

    func retrySocialPostArchive(_ entry: VaultEntry) async {
        _ = await retrySocialPostArchiveReportingOutcome(entry)
    }

    func waitForLinkWork(_ entryID: UUID, timeout: TimeInterval = 90) async {
        let deadline = Date().addingTimeInterval(timeout)
        while linkMetadataFetches.contains(entryID), Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    enum SocialPostArchiveRetryOutcome: Equatable {
        case archived
        case failed(String)
        case alreadyRunning
        case cancelled
    }

    func retrySocialPostArchiveReportingOutcome(_ entry: VaultEntry) async -> SocialPostArchiveRetryOutcome {
        guard let folderURL, let key else { return .failed("Unlock the vault before retrying this post.") }

        // Claim the entry before reading its stored source: source resolution
        // suspends, and a second retry must not reset state around the pass
        // that already owns this link.
        guard linkMetadataFetches.insert(entry.id).inserted else { return .alreadyRunning }
        defer { linkMetadataFetches.remove(entry.id) }

        // A saved copy can carry a login or consent URL where the share link
        // belongs, so accept any candidate a social provider recognises.
        let candidates = await storedLinkCandidates(for: entry)
        guard let sourceURL = preferredSocialArchiveSource(in: candidates),
              let provider = socialArchiveProvider(for: sourceURL) else {
            let failedID = entryTransferState.log(
                "Retrying archive",
                detail: entry.originalName,
                currentItemName: entry.originalName,
                systemImage: "arrow.clockwise",
                key: Self.linkWorkOperationKey(entry.id)
            )
            entryTransferState.fail(
                failedID,
                error: VaultImportFailure(message: "This item doesn’t point at a post Context can archive.")
            )
            return .failed("This item doesn’t point at a post Context can archive.")
        }

        let operationID = entryTransferState.log(
            "Retrying \(provider) archive",
            detail: Self.linkPathDescriptor(for: sourceURL) ?? sourceURL.absoluteString,
            currentItemName: Self.operationDisplayName(for: entry, sourceURL: sourceURL),
            previewURL: sourceURL,
            systemImage: "arrow.clockwise",
            key: Self.linkWorkOperationKey(entry.id)
        )

        entryTransferState.clearSuppression(key: Self.socialLinkSweepOperationKey)
        entryTransferState.clearSuppression(key: Self.linkWorkOperationKey(entry.id))
        clearLinkRetry(for: entry.id)

        guard entry.kind == .link || entry.isSocialPostArchive || entry.isArchivableSocialPost else {
            entryTransferState.fail(
                operationID,
                error: VaultImportFailure(message: "This item is stored as a file, so it can’t be replaced with a post archive.")
            )
            return .failed("This item is stored as a file, so it can’t be replaced with a post archive.")
        }

        let requiresVideo: Bool
        if provider == "Instagram" {
            requiresVideo = await archivedPostContainsVideo(entry)
        } else {
            requiresVideo = false
        }
        guard var payload = await resolveGatedSharedMedia(from: sourceURL, requiresInstagramVideo: requiresVideo) else {
            let error = await socialArchiveFailure(provider: provider, url: sourceURL)
            entryTransferState.fail(
                operationID,
                error: error
            )
            return .failed(error.localizedDescription)
        }
        payload.capturedAt = payload.capturedAt ?? entry.capturedAt
        payload.sourceApplication = payload.sourceApplication ?? entry.sourceApplication
        let replacementPayload = payload

        await importGate.acquire(priority: .userInitiated)
        defer { Task { await importGate.release() } }
        guard !Task.isCancelled else { return .cancelled }
        // Deleting the entry mid-flight is the one case that stays quiet.
        guard manifest.entries.contains(where: { $0.id == entry.id }) else { return .cancelled }

        let currentManifest = manifest
        manifestGeneration += 1
        let generation = manifestGeneration
        do {
            guard let replaced = try await manifestWriter.perform(generation: generation, {
                try VaultStore.replaceEntryWithPayload(
                    entry,
                    with: replacementPayload,
                    folderURL: folderURL,
                    key: key,
                    currentManifest: currentManifest
                )
            }) else { return .cancelled }
            manifest = replaced
            thumbnailCache.removeValue(forKey: entry.id)
            previewCache.removeValue(forKey: entry.id)
            entryTransferState.complete(
                operationID,
                label: entry.kind == .link ? "Archived: \(Self.operationDisplayName(for: entry, sourceURL: sourceURL))" : "Archive refreshed",
                detail: "Replaced with newly downloaded \(provider) content"
            )
            syncStatus = localSaveStatus(entry.kind == .link ? "Archived \(provider) post" : "Refreshed \(provider) archive")
            scheduleICloudUploadMonitoring()
            return .archived
        } catch {
            entryTransferState.fail(operationID, error: error)
            return .failed(error.localizedDescription)
        }
    }

    private func archivedPostContainsVideo(_ entry: VaultEntry) async -> Bool {
        if let rawSourceURL = entry.sourceURL,
           let sourceURL = URL(string: rawSourceURL),
           InstagramMediaService.isVideoPostURL(sourceURL) {
            return true
        }
        if let storedURL = await storedLinkURL(for: entry),
           InstagramMediaService.isVideoPostURL(storedURL) {
            return true
        }
        guard let archiveURL = await previewURL(for: entry),
              let archive = try? SocialPostArchiveService.loadArchive(at: archiveURL) else { return false }
        defer { archive.removeExtractedFiles() }
        if archive.document.media.contains(where: { $0.kind == .video }) {
            return true
        }
        return URL(string: archive.document.sourceURL).map(InstagramMediaService.isVideoPostURL) == true
    }

    /// What the archive pass did with a saved link. The enrichment pass needs
    /// to tell "the entry is now a post archive" apart from "the post could not
    /// be fetched", so a failed archive can still fill the link card instead of
    /// leaving it blank.
    enum SocialLinkMigrationOutcome {
        case archived
        case unavailable
        case deferred
        case notApplicable
    }

    @discardableResult
    private func migrateLegacySocialLinkIfNeeded(for entry: VaultEntry, sourceURL: URL, claimedByCaller: Bool = false) async -> SocialLinkMigrationOutcome {
        guard entry.kind == .link,
              !entryIsInHiddenFolder(entry) || allowsHiddenLinkPreviewFetch,
              let provider = socialArchiveProvider(for: sourceURL) else { return .notApplicable }
        // Both entry points into archiving are automatic — the launch sweep and
        // the library view's per-cell enrichment. Pausing archiving has to stop
        // both, or scrolling silently restarts everything the user cancelled.
        guard !entryTransferState.isSuppressed(key: Self.socialLinkSweepOperationKey),
              !entryTransferState.isSuppressed(key: Self.linkWorkOperationKey(entry.id)) else { return .deferred }
        if !claimedByCaller {
            guard linkMetadataFetches.insert(entry.id).inserted else { return .deferred }
        }
        defer { if !claimedByCaller { linkMetadataFetches.remove(entry.id) } }
        guard let folderURL, let key else { return .deferred }
        if let retryAfter = linkMetadataRetryAfter[entry.id], retryAfter > Date() { return .deferred }

        let operationID = entryTransferState.log(
            "Archiving \(provider) post",
            detail: Self.linkPathDescriptor(for: sourceURL) ?? sourceURL.absoluteString,
            currentItemName: Self.operationDisplayName(for: entry, sourceURL: sourceURL),
            previewURL: sourceURL,
            systemImage: "archivebox.fill",
            key: Self.linkWorkOperationKey(entry.id),
            cancellation: { [weak self] in
                self?.socialLinkMigrationTask?.cancel()
                self?.linkMetadataTasks[entry.id]?.cancel()
            }
        )
        guard !Task.isCancelled,
              !entryTransferState.isCancellationRequested(operationID) else { return .deferred }
        entryTransferState.update(
            operationID,
            detail: "Archiving the full \(provider) post",
            currentItemName: Self.operationDisplayName(for: entry, sourceURL: sourceURL),
            previewURL: sourceURL
        )
        guard var fetchedPayload = await resolveGatedSharedMedia(from: sourceURL) else {
            scheduleLinkRetry(for: entry.id, after: provider == "X" ? 15 * 60 : 10 * 60)
            entryTransferState.fail(
                operationID,
                error: await socialArchiveFailure(provider: provider, url: sourceURL)
            )
            return .unavailable
        }
        guard !entryTransferState.isCancellationRequested(operationID) else { return .deferred }
        fetchedPayload.capturedAt = fetchedPayload.capturedAt ?? entry.capturedAt
        fetchedPayload.sourceApplication = fetchedPayload.sourceApplication ?? entry.sourceApplication
        let payload = fetchedPayload

        await importGate.acquire(priority: .background)
        defer { Task { await importGate.release() } }
        guard !Task.isCancelled else {
            entryTransferState.complete(operationID, label: "Archive deferred", detail: "The link remains saved")
            return .deferred
        }
        guard manifest.entries.contains(where: { $0.id == entry.id && $0.kind == .link }) else {
            entryTransferState.complete(operationID, label: "Archive skipped", detail: "The saved link changed")
            return .deferred
        }

        let currentManifest = manifest
        manifestGeneration += 1
        let generation = manifestGeneration
        do {
            guard let migrated = try await manifestWriter.perform(generation: generation, {
                try VaultStore.replaceEntryWithPayload(
                    entry,
                    with: payload,
                    folderURL: folderURL,
                    key: key,
                    currentManifest: currentManifest
                )
            }) else {
                entryTransferState.complete(operationID, label: "Archive deferred", detail: "The link remains saved")
                return .deferred
            }
            manifest = migrated
            if let updated = migrated.entries.first(where: { $0.id == entry.id }) {
                entriesByID[entry.id] = updated
                if let folderID = updated.folderID, var entries = activeEntriesByFolderID[folderID],
                   let index = entries.firstIndex(where: { $0.id == entry.id }) {
                    entries[index] = updated
                    activeEntriesByFolderID[folderID] = entries
                }
            }
            clearLinkRetry(for: entry.id)
            thumbnailCache.removeValue(forKey: entry.id)
            previewCache.removeValue(forKey: entry.id)
            entryTransferState.complete(
                operationID,
                label: "Archived: \(Self.operationDisplayName(for: entry, sourceURL: sourceURL))",
                detail: "Saved as a \(provider) post"
            )
            syncStatus = localSaveStatus("Archived \(provider) post")
            scheduleICloudUploadMonitoring()
            return .archived
        } catch {
            scheduleLinkRetry(for: entry.id, after: provider == "X" ? 15 * 60 : 10 * 60)
            entryTransferState.fail(operationID, error: error)
            return .unavailable
        }
    }

    /// Converts every existing eligible social link into a full archive.
    /// The work is deliberately sequential: each archive can download
    /// multiple media objects, and a single serialized pass avoids a
    /// download burst while still processing the whole library.
    ///
    /// This is triggered manually from Settings rather than running
    /// automatically on unlock.
    func archiveSocialLinks() async {
        guard socialLinkMigrationTask == nil else { return }
        entryTransferState.clearSuppression(key: Self.socialLinkSweepOperationKey)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSocialLinkArchiveSweep()
        }
        socialLinkMigrationTask = task
        await task.value
        socialLinkMigrationTask = nil
    }

    var isSocialLinkArchiveRunning: Bool {
        socialLinkMigrationTask != nil
    }

    private func performSocialLinkArchiveSweep() async {
        let candidates = manifest.entries.filter { $0.deletedAt == nil && $0.kind == .link }
        guard !candidates.isEmpty else { return }
        guard !entryTransferState.isSuppressed(key: Self.socialLinkSweepOperationKey) else { return }

        let operationID = entryTransferState.log(
            "Checking saved links",
            detail: "Looking for social posts among \(candidates.count) link\(candidates.count == 1 ? "" : "s")",
            progress: 0,
            currentItemName: candidates.first?.originalName,
            systemImage: "link",
            key: Self.socialLinkSweepOperationKey,
            cancellation: { [weak self] in self?.socialLinkMigrationTask?.cancel() }
        )
        var eligibleCount = 0
        var migratedCount = 0

        for (index, entry) in candidates.enumerated() {
            guard !Task.isCancelled, !entryTransferState.isCancellationRequested(operationID) else { return }
            let sourceURL = await storedLinkURL(for: entry)
            entryTransferState.update(
                operationID,
                detail: "Checking link \(index + 1) of \(candidates.count)",
                progress: Double(index) / Double(candidates.count),
                currentItemName: Self.operationDisplayName(for: entry, sourceURL: sourceURL),
                previewURL: sourceURL
            )
            guard manifest.entries.contains(where: { $0.id == entry.id && $0.kind == .link }) else { continue }
            guard let sourceURL,
                  socialArchiveProvider(for: sourceURL) != nil else { continue }
            eligibleCount += 1
            _ = await migrateLegacySocialLinkIfNeeded(for: entry, sourceURL: sourceURL)
            if manifest.entries.first(where: { $0.id == entry.id })?.kind != .link {
                migratedCount += 1
            }
        }

        entryTransferState.complete(
            operationID,
            label: "Saved link check complete",
            detail: eligibleCount == 0
                ? "No social posts found"
                : migratedCount == 0
                ? "No social links could be archived yet"
                : "Archived \(migratedCount) of \(eligibleCount) social link\(eligibleCount == 1 ? "" : "s")"
        )
    }

    private func storedLinkCandidates(for entry: VaultEntry) async -> [URL] {
        var candidates: [URL] = []
        func append(_ url: URL?) {
            guard let url,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  !candidates.contains(url) else { return }
            candidates.append(url)
        }
        if let sourceURL = entry.sourceURL,
           let url = URL(string: sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)) {
            append(url)
        }
        if let preview = await previewURL(for: entry) {
            if let raw = try? String(contentsOf: preview, encoding: .utf8) {
                append(URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            if entry.isWebPageArchive || entry.isStoreLinkArchive,
               let page = try? WebPageArchiveService.loadPage(at: preview) {
                append(URL(string: page.document.sourceURL))
                page.removeExtractedFiles()
            }
            if entry.isSocialPostArchive,
               let post = try? SocialPostArchiveService.loadArchive(at: preview, extractMedia: false) {
                append(URL(string: post.document.sourceURL))
                post.removeExtractedFiles()
            }
        }
        append(URL(string: entry.originalName.trimmingCharacters(in: .whitespacesAndNewlines)))
        return candidates
    }

    private func preferredSocialArchiveSource(in candidates: [URL]) -> URL? {
        let socialCandidates = candidates.filter { socialArchiveProvider(for: $0) != nil }
        if let exactInstagramStory = socialCandidates.first(where: {
            guard InstagramMediaService.isInstagramURL($0) else { return false }
            let link = InstagramMediaService.link(from: $0)
            if link.storyMediaID != nil { return true }
            if case .story = link.kind { return true }
            return false
        }) {
            return exactInstagramStory
        }
        return socialCandidates.first
    }

    private func storedLinkURL(for entry: VaultEntry) async -> URL? {
        let candidates = await storedLinkCandidates(for: entry)
        return candidates.first(where: { socialArchiveProvider(for: $0) != nil }) ?? candidates.first
    }

    private func socialArchiveProvider(for url: URL) -> String? {
        guard ShareAttachmentPolicy.isArchivablePostURL(url) else { return nil }
        if TweetMetadataService.isTweetURL(url) { return "X" }
        if InstagramMediaService.isInstagramURL(url) { return "Instagram" }
        if RedditMediaService.isRedditURL(url) { return "Reddit" }
        if TumblrMediaService.isTumblrURL(url) { return "Tumblr" }
        if ThreadsMediaService.isThreadsURL(url) { return "Threads" }
        if TikTokMediaService.isTikTokURL(url) { return "TikTok" }
        return nil
    }

    /// A failed archive reports the provider's own explanation when there is
    /// one. Instagram publishes the reason through oEmbed, so the activity log
    /// can say "restricted by region or age" or "no longer exists" instead of
    /// listing every possibility.
    private func socialArchiveFailure(provider: String, url: URL) async -> VaultOperationError {
        var reason: String?
        var isResolverFixable = false
        if provider == "Instagram",
           let unavailability = await InstagramMediaService.unavailability(for: url) {
            reason = unavailability.message
            isResolverFixable = unavailability.isArchiveableWithResolver
        } else if provider == "Tumblr",
                  let tumblrReason = await TumblrMediaService.unavailabilityReason(for: url) {
            reason = tumblrReason
            isResolverFixable = true
        }
        guard let reason else { return .linkUnreachable(provider) }
        // Point at the fix instead of a dead end when the post is one an
        // authenticated session could reach and none is configured.
        let hint: String
        if provider == "Instagram", isResolverFixable, !(await InstagramWebSession.hasSession()) {
            hint = "\n\nSign in to Instagram in Context’s Settings, then try again."
        } else if isResolverFixable && !SocialResolver.isConfigured && provider != "Instagram" {
            hint = "\n\nAdd a Social Resolver in Settings to archive it."
        } else {
            hint = ""
        }
        return .linkWithheld(provider: provider, reason: reason + hint)
    }

    /// Link metadata and media replacements both rewrite the encrypted manifest.
    /// Serialize those background commits so independently completing downloads
    /// cannot overwrite each other's snapshots.
    private func commitLinkMetadata(
        entryID: UUID,
        title: String?,
        subtitle: String?,
        thumbnailData: Data?,
        folderURL: URL,
        key: SymmetricKey,
        metadataVersion: Int,
        resolvedVideoURL: String?,
        clearResolvedVideoURL: Bool
    ) async throws -> Bool {
        await backgroundLinkCommitGate.acquire()
        defer { Task { await backgroundLinkCommitGate.release() } }
        guard manifest.entries.contains(where: { $0.id == entryID && $0.kind == .link }) else { return false }
        let currentManifest = manifest
        let newManifest = try await Task.detached(priority: .utility) {
            try VaultStore.updateLinkMetadata(
                entryID: entryID,
                title: title,
                subtitle: subtitle,
                thumbnailData: thumbnailData,
                folderURL: folderURL,
                key: key,
                currentManifest: currentManifest,
                metadataVersion: metadataVersion,
                resolvedVideoURL: resolvedVideoURL,
                clearResolvedVideoURL: clearResolvedVideoURL
            )
        }.value
        manifest = newManifest
        if let updated = newManifest.entries.first(where: { $0.id == entryID }) {
            entriesByID[entryID] = updated
            if let folderID = updated.folderID, var entries = activeEntriesByFolderID[folderID],
               let index = entries.firstIndex(where: { $0.id == entryID }) {
                entries[index] = updated
                activeEntriesByFolderID[folderID] = entries
            }
        }
        return true
    }

    /// Downloads a resolved video URL and converts the link entry to a video entry.
    private func autoDownloadVideo(entryID: UUID, videoURL: URL, isInstagram: Bool, isTweet: Bool) async {
        await mediaDownloadLimiter.acquire(priority: .background)
        defer { Task { await mediaDownloadLimiter.release() } }
        guard !Task.isCancelled else { return }
        if isTweet {
            await xRequestLimiter.acquire()
            defer {
                Task {
                    await xRequestPacer.recordCompletion()
                    await xRequestLimiter.release()
                }
            }
            guard !Task.isCancelled else { return }
            do {
                try await xRequestPacer.waitForTurn()
            } catch {
                return
            }
        }
        guard let folderURL, let key,
              let entry = manifest.entries.first(where: { $0.id == entryID }),
              entry.kind == .link else { return }

        let name = entry.originalName
        let operationID = entryTransferState.log(
            "Downloading: \(name)",
            detail: videoURL.host ?? videoURL.absoluteString,
            progress: 0,
            systemImage: "arrow.down.circle",
            cancellation: { [weak self] in self?.autoDownloadTasks[entryID]?.cancel() }
        )
        let onProgress = operationProgressHandler(for: operationID)

        let downloaded: VaultDownloadedFile?
        if isInstagram {
            downloaded = await downloadInstagramMedia(url: videoURL, onProgress: onProgress)
        } else {
            // Use Referer for v.redd.it and bunkr CDN (they check it)
            let host = videoURL.host?.lowercased() ?? ""
            if host.contains("redd.it") || host.contains("bunkr") {
                downloaded = await downloadWithReferer(
                    url: videoURL,
                    referer: "https://\(host)/",
                    onProgress: onProgress
                )
            } else if host.contains("gofile") {
                downloaded = await VaultMediaDownloadService.download(
                    from: videoURL,
                    headers: await GofileMediaService.downloadHeaders(),
                    maxAttempts: 3,
                    onProgress: onProgress
                )
            } else {
                downloaded = await downloadWithRetry(url: videoURL, maxAttempts: 3, onProgress: onProgress)
            }
        }
        guard let downloaded else {
            if Task.isCancelled {
                entryTransferState.finishCancellation(operationID)
                return
            }
            entryTransferState.fail(operationID, error: VaultOperationError.downloadFailed(name))
            return
        }
        defer { downloaded.remove() }

        do {
            let committed = try await commitDownloadedLinkMedia(
                entryID: entryID,
                downloadedURL: downloaded.url,
                folderURL: folderURL,
                key: key
            )
            guard committed else {
                entryTransferState.complete(operationID, label: "Skipped \(name)", detail: "Entry changed before download finished")
                return
            }
            thumbnailCache.removeValue(forKey: entryID)
            previewCache.removeValue(forKey: entryID)
            entryTransferState.complete(operationID, label: "Downloaded \(name)", detail: ByteCountFormatter.string(fromByteCount: downloaded.byteCount, countStyle: .file))
        } catch {
            entryTransferState.fail(operationID, error: error)
        }
    }

    private func commitDownloadedLinkMedia(
        entryID: UUID,
        downloadedURL: URL,
        folderURL: URL,
        key: SymmetricKey
    ) async throws -> Bool {
        await backgroundLinkCommitGate.acquire()
        defer { Task { await backgroundLinkCommitGate.release() } }
        guard let currentEntry = manifest.entries.first(where: { $0.id == entryID }),
              currentEntry.kind == .link else { return false }
        let currentManifest = manifest
        manifest = try await Task.detached(priority: .utility) {
            try VaultStore.replaceEntryFile(
                currentEntry,
                with: downloadedURL,
                folderURL: folderURL,
                key: key,
                currentManifest: currentManifest
            )
        }.value
        return true
    }

    private func downloadWithReferer(
        url: URL,
        referer: String,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async -> VaultDownloadedFile? {
        await VaultMediaDownloadService.download(
            from: url,
            headers: [
                "Referer": referer,
                "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
            ],
            onProgress: onProgress
        )
    }

    func folderCoverURL(for folder: VaultFolder) async -> URL? {
        guard let id = folder.coverEntryID,
              let entry = entriesByID[id] else { return nil }
        return await thumbnailURL(for: entry)
    }

    func updateMangaMetadata(folder: VaultFolder, name rawName: String, coverData: Data?, contentType: UTType?) async {
        guard let folderURL, let key else { return }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            var updated = manifest
            let previousCoverID = folder.coverEntryID
            if let coverData {
                let oldIDs = Set(updated.entries.map(\.id))
                let importSnapshot = updated
                let imported = try await Task.detached(priority: .userInitiated) {
                    try VaultStore.importPayloads(
                        [ImportPayload(data: coverData, originalName: "\(name) Cover.\((contentType ?? .jpeg).preferredFilenameExtension ?? "jpg")", contentType: contentType ?? .jpeg, kind: .photo)],
                        folderURL: folderURL,
                        key: key,
                        currentManifest: importSnapshot,
                        destinationFolderID: folder.id
                    )
                }.value
                updated = imported
                if let newCover = updated.entries.first(where: { !oldIDs.contains($0.id) }),
                   let index = updated.folders?.firstIndex(where: { $0.id == folder.id }) {
                    updated.folders?[index].coverEntryID = newCover.id
                }
            }
            if let index = updated.folders?.firstIndex(where: { $0.id == folder.id }) {
                updated.folders?[index].name = name
            }
            if let previousCoverID,
               previousCoverID != updated.folders?.first(where: { $0.id == folder.id })?.coverEntryID,
               let oldCover = updated.entries.first(where: { $0.id == previousCoverID }) {
                updated = try VaultStore.permanentlyDelete(ids: [oldCover.id], folderURL: folderURL, key: key, currentManifest: updated)
            }
            updated.updatedAt = Date()
            manifest = try VaultStore.saveManifest(updated, folderURL: folderURL, key: key)
            thumbnailCache.removeValue(forKey: previousCoverID ?? UUID())
            statusMessage = "Manga metadata updated."
        } catch { errorMessage = error.localizedDescription }
    }

    func isEntryAvailableLocally(_ entry: VaultEntry) async -> Bool {
        guard let folderURL else { return false }
        return await Task.detached(priority: .utility) {
            VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL)
        }.value
    }

    /// Bridges a transport or export progress callback onto the matching
    /// activity row without updating the main actor for every byte.
    private func operationProgressHandler(for operationID: UUID) -> @Sendable (Double) -> Void {
        let reporter = VaultProgressReporter()
        let state = entryTransferState
        return { fraction in
            guard reporter.shouldReport() else { return }
            Task { @MainActor in
                state.update(operationID, progress: fraction)
            }
        }
    }

    func downloadCurrentFolder() async {
        guard let folderURL else { return }
        let entries = selectedFolderID.map { activeEntriesForDisplay(in: $0) }
            ?? manifest.entries.filter { $0.deletedAt == nil && $0.folderID == nil }
        guard !entries.isEmpty else { return }
        let token = UUID()
        let operationID = entryTransferState.log(
            "Downloading \(entries.count) item\(entries.count == 1 ? "" : "s")",
            detail: "Keeping an offline copy on this iPhone",
            progress: 0,
            systemImage: "icloud.and.arrow.down",
            cancellation: { [weak self] in
                self?.cancelledFolderDownloadTokens.insert(token)
                self?.activeFolderHydrationTasks[token]?.cancel()
            }
        )
        let onProgress = operationProgressHandler(for: operationID)
        defer {
            cancelledFolderDownloadTokens.remove(token)
            activeFolderHydrationTasks[token] = nil
        }
        isBusy = true
        transferProgress = 0.02
        syncStatus = "Downloading \(entries.count) encrypted item\(entries.count == 1 ? "" : "s")"
        do {
            // Availability is tracked incrementally: re-statting every entry
            // after each item and on every poll tick made a folder download
            // O(n²) filesystem calls.
            var availableIDs = await Task.detached(priority: .utility) {
                Set(entries.filter { VaultStore.isEntryAvailableLocally($0, folderURL: folderURL) }.map(\.id))
            }.value

            func reportProgress() {
                transferProgress = Double(availableIDs.count) / Double(entries.count)
                entryTransferState.update(operationID, progress: transferProgress ?? 0)
                syncStatus = "Downloaded \(availableIDs.count) of \(entries.count)"
            }
            reportProgress()

            if cloudFolderURL != nil {
                // Hydrate one entry at a time through the background queue so a
                // folder pass releases the limiter slot between items. A file the
                // user just tapped (userInitiated) can then jump the queue instead
                // of waiting behind an entire folder.
                for entry in entries {
                    guard !Task.isCancelled, !cancelledFolderDownloadTokens.contains(token) else { break }
                    guard !availableIDs.contains(entry.id) else { continue }
                    let hydration = Task {
                        try await hydrateEntriesFromCloud(
                            [entry],
                            localRoot: folderURL,
                            workPriority: .background,
                            onProgress: onProgress
                        )
                    }
                    activeFolderHydrationTasks[token] = hydration
                    try await hydration.value
                    activeFolderHydrationTasks[token] = nil
                    availableIDs.insert(entry.id)
                    reportProgress()
                }
            } else {
                try await Task.detached(priority: .utility) {
                    try VaultStore.requestICloudDownload(for: entries, folderURL: folderURL)
                }.value
            }
            var polls = 0
            while availableIDs.count < entries.count,
                  polls < 120,
                  !cancelledFolderDownloadTokens.contains(token),
                  !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                polls += 1
                // Only the entries still missing get re-checked.
                let missing = entries.filter { !availableIDs.contains($0.id) }
                let confirmed = await Task.detached(priority: .utility) {
                    Set(missing.filter { VaultStore.isEntryAvailableLocally($0, folderURL: folderURL) }.map(\.id))
                }.value
                availableIDs.formUnion(confirmed)
                reportProgress()
            }
            if cancelledFolderDownloadTokens.contains(token) {
                entryTransferState.finishCancellation(operationID)
                isBusy = false
                transferProgress = nil
                return
            }
            syncStatus = "Folder available offline • Encrypted"
            let restored = await Task.detached(priority: .utility) {
                entries.filter { VaultStore.isEntryAvailableLocally($0, folderURL: folderURL) }.map(\.id)
            }.value
            markLocalCopiesRestored(entryIDs: Set(restored))
            entryTransferState.complete(
                operationID,
                label: "Folder available offline",
                detail: "\(entries.count) item\(entries.count == 1 ? "" : "s") on this iPhone"
            )
        } catch is CancellationError {
            entryTransferState.finishCancellation(operationID)
        } catch {
            errorMessage = error.localizedDescription
            entryTransferState.fail(operationID, error: error)
        }
        isBusy = false
        transferProgress = nil
    }

    @discardableResult
    func downloadEntry(_ entry: VaultEntry, userInitiated: Bool = false, allowsHiddenEntry: Bool = false) async -> Bool {
        guard let folderURL else { return false }
        let available = await Task.detached(priority: .userInitiated) {
            VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL)
        }.value
        guard !Task.isCancelled else { return false }
        if available { return true }
        guard userInitiated || allowsHiddenEntry || !entryIsInHiddenFolder(entry) else { return false }

        let operation = "Download \(entry.originalName)"
        let operationID = entryTransferState.log(
            operation,
            detail: "Waiting for a download slot",
            systemImage: "icloud.and.arrow.down",
            cancellation: { [weak self] in
                self?.cancelledEntryDownloads.insert(entry.id)
                self?.activeEntryHydrationTasks[entry.id]?.cancel()
            }
        )
        let onProgress = operationProgressHandler(for: operationID)
        let sourceRoot = cloudFolderURL ?? folderURL
        let monitor = VaultCloudDownloadProgress(
            url: sourceRoot.appendingPathComponent("objects", isDirectory: true).appendingPathComponent(entry.blobName)
        )
        var hydrationStarted = false
        let startedAt = Date()
        let progressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if hydrationStarted {
                    let snapshot = monitor.snapshot()
                    let elapsed = Int(Date().timeIntervalSince(startedAt))
                    let detail: String
                    if let fraction = snapshot.fraction, fraction > 0 {
                        detail = fraction >= 1
                            ? "Saving downloaded file on this iPhone"
                            : "Downloading from iCloud · \(Int(fraction * 100))%"
                    } else {
                        detail = snapshot.isDownloading
                            ? "Downloading from iCloud · \(elapsed)s"
                            : "Waiting for iCloud · \(elapsed)s"
                    }
                    self.entryTransferState.update(
                        operationID,
                        detail: detail,
                        progress: snapshot.fraction.map { min($0, 0.99) }
                    )
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
        defer {
            progressTask.cancel()
            monitor.stop()
            cancelledEntryDownloads.remove(entry.id)
            activeEntryHydrationTasks[entry.id] = nil
        }
        do {
            if cloudFolderURL != nil {
                let hydration = Task {
                    try await hydrateEntriesFromCloud(
                        [entry],
                        localRoot: folderURL,
                        workPriority: userInitiated ? .userInitiated : .background,
                        onStart: { hydrationStarted = true },
                        onProgress: onProgress
                    )
                }
                activeEntryHydrationTasks[entry.id] = hydration
                try await withTaskCancellationHandler {
                    try await hydration.value
                } onCancel: {
                    hydration.cancel()
                }
            } else {
                hydrationStarted = true
                try await Task.detached(priority: .userInitiated) {
                    try VaultStore.requestICloudDownload(for: [entry], folderURL: folderURL)
                }.value
            }
            let deadline = Date().addingTimeInterval(Self.downloadPatience(for: entry))
            while Date() < deadline {
                guard !cancelledEntryDownloads.contains(entry.id) else {
                    entryTransferState.finishCancellation(operationID)
                    return false
                }
                let available = await Task.detached(priority: .utility) {
                    VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL)
                }.value
                if available {
                    entryTransferState.complete(operationID, detail: "Available on this iPhone")
                    markLocalCopiesRestored(entryIDs: [entry.id])
                    return true
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            throw CocoaError(.fileReadUnknown, userInfo: [
                NSLocalizedDescriptionKey: "iCloud did not finish downloading the file. Try again when the connection is stable."
            ])
        } catch is CancellationError {
            entryTransferState.finishCancellation(operationID)
            return false
        } catch {
            entryTransferState.fail(operationID, error: error)
            return false
        }
    }

    /// Heavy originals need far longer than a flat two-minute window to
    /// materialize from iCloud. Timing them out early made a queued compression
    /// look like it never tried to download at all before it gave up.
    private static func downloadPatience(for entry: VaultEntry) -> TimeInterval {
        let megabytes = Double(max(0, entry.encryptedByteCount)) / 1_000_000
        return min(1_800, max(180, 120 + megabytes))
    }

    private func hydrateEntriesFromCloud(
        _ entries: [VaultEntry],
        localRoot: URL,
        workPriority: VaultWorkPriority = .background,
        onStart: (@MainActor () -> Void)? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        guard let cloudRoot = cloudFolderURL else { return }
        activeCloudHydrationCount += 1
        defer { activeCloudHydrationCount -= 1 }
        if let reclaim = cloudReclaimWork {
            reclaim.cancel()
            _ = try? await reclaim.value
        }
        let allEntries = manifest.entries
        guard await cloudHydrationLimiter.acquire(priority: workPriority) else { throw CancellationError() }
        defer { Task { await cloudHydrationLimiter.release(priority: workPriority) } }
        try Task.checkCancellation()
        onStart?()
        let work = Task.detached(priority: workPriority == .userInitiated ? .userInitiated : .utility) {
            try await VaultSyncService.hydrate(
                entries: entries,
                allEntries: allEntries,
                localRoot: localRoot,
                cloudRoot: cloudRoot,
                includesThumbnails: false,
                onProgress: onProgress
            )
        }
        _ = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private func hydrateThumbnailFromCloudIfNeeded(
        _ entry: VaultEntry,
        localRoot: URL,
        priority: VaultThumbnailLoadPriority,
        ticket: UInt64
    ) async {
        // Hidden cells only render after the user reveals them, and a thumbnail
        // derivative is a small encrypted copy already in their own iCloud.
        guard let cloudRoot = cloudFolderURL else { return }
        let allEntries = manifest.entries
        guard await thumbnailHydrationLimiter.acquire(priority: priority, ticket: ticket) else { return }
        defer { Task { await thumbnailHydrationLimiter.release() } }
        guard !Task.isCancelled else { return }
        let work = Task.detached(priority: priority.taskPriority) {
            try await VaultSyncService.hydrateThumbnail(
                for: entry,
                allEntries: allEntries,
                localRoot: localRoot,
                cloudRoot: cloudRoot
            )
        }
        _ = try? await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    func repairOpaqueMediaEntries() async {
        guard isUnlocked, let folderURL, let key else { return }
        if opaqueRepairAttemptedIDs.isEmpty {
            let raw = UserDefaults.standard.stringArray(forKey: Self.opaqueRepairAttemptedDefaultsKey) ?? []
            opaqueRepairAttemptedIDs = Set(raw.compactMap(UUID.init(uuidString:)))
        }
        // Blobs we already failed to classify are skipped for good, and each
        // pass decrypts at most a handful: otherwise every launch pays a full
        // decrypt for an entry whose content sniffs to nothing.
        let candidates = Array(manifest.entries.filter {
            ($0.kind == .other || $0.contentType == .data || $0.originalName.lowercased().hasSuffix(".data"))
                && !opaqueRepairAttemptedIDs.contains($0.id)
        }.prefix(16))
        guard !candidates.isEmpty else { return }
        defer { persistOpaqueRepairAttempts() }
        do {
            var working = manifest
            var repaired = 0
            var attempted = 0
            for entry in candidates where attempted < Self.opaqueRepairPerPassLimit {
                let locallyAvailable = await Task.detached(priority: .utility) {
                    VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL)
                }.value
                guard locallyAvailable else { continue }
                let prepared = try await Task.detached(priority: .utility) { () -> (Data, UTType?, URL?) in
                    let stored = try VaultStore.decryptEntry(entry, folderURL: folderURL, key: key)
                    if let unwrapped = SharedContentSniffer.unwrapArchivedMedia(stored) {
                        return (unwrapped.data, unwrapped.type, nil)
                    }
                    if let url = SharedContentSniffer.textURL(in: stored) { return (stored, nil, url) }
                    let inferred = SharedContentSniffer.infer(data: stored, declaredType: .data)
                    let mediaType = inferred.conforms(to: .image) || inferred.conforms(to: .movie) || inferred.conforms(to: .video)
                        ? inferred : nil
                    return (stored, mediaType, nil)
                }.value
                attempted += 1
                opaqueRepairAttemptedIDs.insert(entry.id)
                let media: (data: Data, type: UTType)?
                if let url = prepared.2, let resolved = await resolveGatedSharedMedia(from: url) {
                    media = (resolved.data, resolved.contentType)
                } else if let type = prepared.1 {
                    media = (prepared.0, type)
                } else {
                    media = nil
                }
                guard let media else { continue }
                let snapshot = working
                working = try await Task.detached(priority: .utility) {
                    try VaultStore.replaceEntryData(
                        entry,
                        with: media.data,
                        contentType: media.type,
                        folderURL: folderURL,
                        key: key,
                        currentManifest: snapshot
                    )
                }.value
                repaired += 1
            }
            if repaired > 0 {
                manifest = working
                syncStatus = "Repaired \(repaired) media item\(repaired == 1 ? "" : "s") • Encrypted"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static let opaqueRepairAttemptedDefaultsKey = "vault.opaqueRepairAttemptedIDs"
    private static let opaqueRepairPerPassLimit = 8
    private var opaqueRepairAttemptedIDs: Set<UUID> = []

    /// Drops IDs for entries that no longer exist so the set cannot grow
    /// without bound across a vault's lifetime.
    private func persistOpaqueRepairAttempts() {
        let live = Set(manifest.entries.map(\.id))
        let pruned = opaqueRepairAttemptedIDs.intersection(live)
        opaqueRepairAttemptedIDs = pruned
        UserDefaults.standard.set(pruned.map(\.uuidString), forKey: Self.opaqueRepairAttemptedDefaultsKey)
    }

    func drainSharedInbox() async {
        guard sharedInboxDrainTask == nil else { return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSharedInboxDrain()
        }
        sharedInboxDrainTask = task
        await task.value
        sharedInboxDrainTask = nil
    }

    private func performSharedInboxDrain(items providedItems: [SharedInboxItem]? = nil) async {
        guard isUnlocked else { return }
        guard !entryTransferState.isSuppressed(key: Self.sharedInboxOperationKey) else { return }
        // The drain is re-entrant by nature: activation and the foreground
        // retry ladder both call it. Guard the pass itself instead of holding
        // the shared import slot, which would block user-initiated imports
        // behind the entire backlog.
        guard !isDrainingSharedInbox else { return }
        isDrainingSharedInbox = true
        defer { isDrainingSharedInbox = false }
        guard let folderURL, let key else { return }
        let items: [SharedInboxItem]
        if let providedItems {
            items = providedItems
        } else {
            guard let pending = try? VaultShareInbox.pendingItems() else { return }
            items = pending
        }
        guard !items.isEmpty else { return }
        let importOperationID = entryTransferState.log(
            "Importing \(items.count) shared item\(items.count == 1 ? "" : "s")",
            detail: "Waiting for the first shared item to decrypt",
            progress: 0,
            currentItemName: items.first.map { Self.operationDisplayName(for: $0.metadata) },
            previewURL: items.first?.dataURL,
            systemImage: "square.and.arrow.down.fill",
            key: Self.sharedInboxOperationKey,
            cancellation: { [weak self] in
                self?.sharedInboxDrainTask?.cancel()
                self?.foregroundInboxRetryTask?.cancel()
                let discardedCount = (try? VaultShareInbox.discardPendingItems()) ?? 0
                self?.errorMessage = nil
                self?.statusMessage = discardedCount == 0
                    ? "Shared import cancelled."
                    : "Cancelled and discarded \(discardedCount) pending shared item\(discardedCount == 1 ? "" : "s")."
            }
        )
        isBusy = true
        transferProgress = 0.05
        defer { isBusy = false }
        var workingManifest = manifest
        var folders = workingManifest.folders ?? []
        let inputFolder: VaultFolder
        if let existing = folders.first(where: { $0.name.caseInsensitiveCompare("Input") == .orderedSame }) {
            inputFolder = existing
        } else {
            inputFolder = VaultFolder(id: UUID(), name: "Input", createdAt: Date(), iconName: "tray.full.fill")
            folders.insert(inputFolder, at: 0)
            workingManifest.folders = folders
        }

        var importedCount = 0
        var discardedProtectedCount = 0
        var failedNames: [String] = []
        var completedCount = 0
        var committedInboxItems: [SharedInboxItem] = []
        // Intake never touches the network: links are saved as plain link
        // entries and sorted into their source folders immediately. Archiving
        // and preview fetches run afterwards from `deferredLinkEntries`.
        // Lanes overlap inbox file preparation while every manifest commit
        // still takes the shared import slot one item at a time.
        var deferredLinkEntries: [VaultEntry] = []
        await VaultLocalImportScheduler.run(count: items.count, shouldContinue: {
            !Task.isCancelled && !self.entryTransferState.isCancellationRequested(importOperationID)
        }) { index in
            let item = items[index]
            guard !Task.isCancelled, !self.entryTransferState.isCancellationRequested(importOperationID) else { return }
            self.entryTransferState.update(
                importOperationID,
                detail: "Importing shared item \(completedCount + 1) of \(items.count)",
                progress: Double(completedCount) / Double(items.count),
                currentItemName: Self.operationDisplayName(for: item.metadata),
                previewURL: item.dataURL
            )
            do {
                let prepared = try await Task.detached(priority: .utility) {
                    try SharedContentSniffer.prepareInboxFile(
                        at: item.dataURL,
                        declaredType: UTType(item.metadata.contentTypeIdentifier) ?? .data,
                        suggestedName: item.metadata.originalName
                    )
                }.value
                let effectiveData = prepared.data ?? Data()
                let type = prepared.type
                let requiresFileImport = prepared.data == nil
                let sharedURL: URL? = if type.conforms(to: .url),
                   let string = String(data: effectiveData, encoding: .utf8),
                   let url = URL(string: string.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    url
                } else {
                    nil
                }
                if let existingID = self.committedSharedInboxEntryIDs[item.metadata.id],
                   let existing = self.manifest.entries.first(where: { $0.id == existingID }) {
                    committedInboxItems.append(item)
                    if existing.kind == .link { deferredLinkEntries.append(existing) }
                    importedCount += 1
                    completedCount += 1
                    self.transferProgress = Double(completedCount) / Double(items.count)
                    return
                }
                let payload: ImportPayload
                if let sharedURL {
                    payload = Self.immediateLinkPayload(for: sharedURL, metadata: item.metadata)
                } else {
                    let fallbackType: UTType = type.conforms(to: .url) ? .url : type
                    let linkURL = type.conforms(to: .url) ? String(data: effectiveData, encoding: .utf8).flatMap(URL.init(string:)) : nil
                    payload = ImportPayload(
                        data: effectiveData,
                        originalName: linkURL?.host ?? (type.conforms(to: .url) ? "Saved Link" : item.metadata.originalName),
                        contentType: fallbackType,
                        kind: VaultStore.kind(for: fallbackType),
                        capturedAt: item.metadata.createdAt,
                        sourceURL: item.metadata.sourceURL ?? linkURL?.absoluteString,
                        sourceApplication: item.metadata.sourceApplication
                    )
                }
                guard !Task.isCancelled,
                      !self.entryTransferState.isCancellationRequested(importOperationID) else { return }
                let requestedDestination = Self.requestedSharedDestinationID(
                    metadata: item.metadata,
                    folders: folders,
                    inputFolderID: inputFolder.id
                )
                let sourceDestination = VaultInputSourceClassifier.destination(
                    sourceApplication: payload.sourceApplication,
                    sourceURL: payload.sourceURL,
                    originalName: payload.originalName,
                    kind: payload.kind
                )
                let destinationFolderID: UUID
                if let requestedDestination {
                    destinationFolderID = requestedDestination
                } else if let sourceDestination {
                    if let existing = folders.first(where: {
                        $0.parentID == inputFolder.id
                            && $0.name.caseInsensitiveCompare(sourceDestination.name) == .orderedSame
                    }) {
                        destinationFolderID = existing.id
                    } else {
                        let sourceFolder = VaultFolder(
                            id: UUID(),
                            name: sourceDestination.name,
                            createdAt: Date(),
                            iconName: sourceDestination.iconName,
                            parentID: inputFolder.id
                        )
                        folders.append(sourceFolder)
                        workingManifest.folders = folders
                        destinationFolderID = sourceFolder.id
                    }
                } else {
                    destinationFolderID = inputFolder.id
                }
                let previousEntryIDs = Set(self.manifest.entries.map(\.id))
                var savedManifest: VaultManifest?
                var failed = false
                var discardedProtectedFile = false
                // Take the shared import slot per item, not for the whole
                // backlog, so a photo the user just picked runs between two
                // shared items rather than after all of them.
                await self.importGate.acquire(priority: .background)
                guard !Task.isCancelled,
                      !self.entryTransferState.isCancellationRequested(importOperationID) else {
                    await self.importGate.release()
                    return
                }
                for _ in 0..<3 where savedManifest == nil && !failed {
                    // Re-read live state each attempt: a user import may have
                    // committed while this item waited for the slot.
                    var merged = self.manifest
                    // Folders staged by earlier iterations are not persisted
                    // yet, so carry them onto the live manifest rather than
                    // discarding this item's destination.
                    merged.folders = Self.mergingFolders(into: merged.folders ?? [], pending: folders)
                    let current = merged
                    do {
                        savedManifest = try await self.performPreparedImport(baseline: self.manifest, folderURL: folderURL, key: key, deferSave: true) {
                            if requiresFileImport {
                                return try VaultStore.importFile(
                                    at: item.dataURL,
                                    folderURL: folderURL,
                                    key: key,
                                    currentManifest: current,
                                    destinationFolderID: destinationFolderID,
                                    persistManifest: false,
                                    originalName: item.metadata.originalName,
                                    sourceApplication: item.metadata.sourceApplication,
                                    capturedSourceURL: item.metadata.sourceURL,
                                    contentType: type,
                                    capturedAt: item.metadata.createdAt
                                )
                            }
                            return try VaultStore.importPayloads(
                                [payload],
                                folderURL: folderURL,
                                key: key,
                                currentManifest: current,
                                destinationFolderID: destinationFolderID,
                                persistManifest: false
                            )
                        }
                    } catch {
                        Self.recordSharedImportFailure(error, stage: "file")
                        if Self.isUnreadableLegacySharedFile(error) {
                            VaultShareInbox.remove(item)
                            discardedProtectedCount += 1
                            discardedProtectedFile = true
                            failed = true
                        } else {
                            failed = true
                        }
                    }
                }
                await self.importGate.release()
                if discardedProtectedFile { return }
                guard let savedManifest else {
                    failedNames.append(item.metadata.originalName)
                    return
                }

                let newEntryIDs = Set(savedManifest.entries.map(\.id)).subtracting(previousEntryIDs)
                if let importedID = newEntryIDs.first {
                    self.committedSharedInboxEntryIDs[item.metadata.id] = importedID
                }
                workingManifest = self.manifest
                folders = self.manifest.folders ?? folders
                committedInboxItems.append(item)
                importedCount += 1
                completedCount += 1
                for entry in savedManifest.entries where newEntryIDs.contains(entry.id) && entry.kind == .link {
                    deferredLinkEntries.append(entry)
                }
                self.transferProgress = Double(completedCount) / Double(items.count)
                self.syncStatus = "Imported shared item \(completedCount) of \(items.count)"
                self.statusMessage = "Imported \(importedCount) of \(items.count) shared item\(items.count == 1 ? "" : "s")"
            } catch {
                Self.recordSharedImportFailure(error, stage: "prepare")
                failedNames.append(item.metadata.originalName)
            }
        }

        // Batched intake deferred the encrypted index writes; land the last
        // one before reporting completion so nothing is left pending.
        let manifestPersisted = await persistPendingManifestBeforeDeferredWork()
        if manifestPersisted {
            for item in committedInboxItems {
                VaultShareInbox.remove(item)
                committedSharedInboxEntryIDs[item.metadata.id] = nil
            }
        } else if !committedInboxItems.isEmpty {
            failedNames.append(contentsOf: committedInboxItems.map { $0.metadata.originalName })
        }
        let cancellationRequested = entryTransferState.isCancellationRequested(importOperationID)
        if !cancellationRequested && manifestPersisted {
            for entry in deferredLinkEntries { scheduleDeferredSharedLinkWork(for: entry) }
        }
        transferProgress = cancellationRequested
            ? Double(importedCount) / Double(items.count)
            : 1
        syncStatus = manifestPersisted
            ? localSaveStatus("Received \(importedCount) shared item\(importedCount == 1 ? "" : "s")")
            : localSaveStatus("Vault save pending")
        if cancellationRequested {
            syncStatus = localSaveStatus("Shared import stopped")
        } else if !manifestPersisted {
            let error = VaultImportFailure(message: "Items are in Input but not saved to the vault index yet. Retry the import to finish saving them.")
            entryTransferState.fail(importOperationID, error: error)
        } else if importedCount > 0 {
            entryTransferState.complete(
                importOperationID,
                label: "Imported \(importedCount) shared item\(importedCount == 1 ? "" : "s")",
                detail: "Items are available in Input as they finish"
            )
        } else if discardedProtectedCount > 0 {
            entryTransferState.complete(
                importOperationID,
                label: "Cleared \(discardedProtectedCount) unreadable queued item\(discardedProtectedCount == 1 ? "" : "s")",
                detail: "Share the original files again to import them"
            )
        } else {
            entryTransferState.fail(importOperationID, error: VaultOperationError.importFailed(count: items.count))
        }
        statusMessage = if cancellationRequested {
            "Shared import stopped after \(importedCount) of \(items.count) items."
        } else if !manifestPersisted {
            "\(importedCount) shared item\(importedCount == 1 ? " is" : "s are") waiting for the vault save to retry."
        } else if discardedProtectedCount > 0 {
            "Cleared \(discardedProtectedCount) unreadable queued item\(discardedProtectedCount == 1 ? "" : "s"). Share the originals again."
        } else {
            "Imported \(importedCount) item\(importedCount == 1 ? "" : "s") into Input."
        }
        if cancellationRequested {
            errorMessage = nil
            entryTransferState.clearSuppression(key: Self.sharedInboxOperationKey)
        } else if !failedNames.isEmpty {
            let sample = failedNames.prefix(3).joined(separator: ", ")
            entryTransferState.fail(
                "Input import failures",
                error: VaultImportFailure(message: "\(failedNames.count) shared item\(failedNames.count == 1 ? "" : "s") could not be imported: \(sample)\(failedNames.count > 3 ? "…" : "")")
            )
        }
        scheduleICloudUploadMonitoring()
    }

    @discardableResult
    func queueLinkeeperImport(
        _ bookmarks: [LinkeeperBookmark],
        archivePages: Bool,
        assignments: [String: LinkeeperFolderAssignment] = [:]
    ) -> Bool {
        guard isUnlocked, !bookmarks.isEmpty, linkeeperImportTask == nil else { return false }
        if !(manifest.folders ?? []).contains(where: { $0.parentID == nil && $0.name.caseInsensitiveCompare("Import") == .orderedSame }) {
            createFolder(named: "Import", iconName: "tray.full.fill")
        }
        guard let destination = (manifest.folders ?? []).first(where: { $0.parentID == nil && $0.name.caseInsensitiveCompare("Import") == .orderedSame }) else { return false }
        openFolder(destination)
        let operationID = entryTransferState.log(
            "Importing Linkeeper bookmarks", detail: "Checking for duplicates", progress: 0,
            systemImage: "square.and.arrow.down",
            cancellation: { [weak self] in self?.linkeeperImportTask?.cancel() }
        )
        linkeeperImportTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if Task.isCancelled { self.entryTransferState.finishCancellation(operationID) }
                self.linkeeperImportTask = nil
            }
            _ = await self.importLinkeeperBookmarks(
                bookmarks,
                archivePages: archivePages,
                assignments: assignments,
                operationID: operationID
            ) { _ in }
        }
        return true
    }

    /// Runs one link fetch with a ceiling on how long it may take. A bulk
    /// import is a long queue of independent network calls, and without this a
    /// single host that never answers holds up every bookmark behind it.
    private func withLinkImportTimeout<T: Sendable>(
        seconds: Double,
        _ work: @escaping @Sendable () async -> T?
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await work() }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    /// Turns the mapping chosen in the import sheet into concrete folder IDs,
    /// creating any new subfolders under Import up front so every bookmark in
    /// a category lands in the same place.
    private func resolveLinkeeperCategoryFolders(
        _ assignments: [String: LinkeeperFolderAssignment],
        importFolder: VaultFolder
    ) -> [String: UUID] {
        var resolved: [String: UUID] = [:]
        var created: [String: UUID] = [:]
        for (category, assignment) in assignments {
            switch assignment {
            case .importRoot:
                continue
            case .existing(let id):
                guard (manifest.folders ?? []).contains(where: { $0.id == id }) else { continue }
                resolved[category] = id
            case .newFolder(let rawName):
                let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let lowered = name.lowercased()
                if let reused = created[lowered] {
                    resolved[category] = reused
                    continue
                }
                if let existing = (manifest.folders ?? []).first(where: {
                    $0.parentID == importFolder.id && $0.name.caseInsensitiveCompare(name) == .orderedSame
                }) {
                    created[lowered] = existing.id
                    resolved[category] = existing.id
                    continue
                }
                let id = UUID()
                mutateManifestAndPersist(syncMessage: localSaveStatus("Folder saved")) { updated in
                    var folders = updated.folders ?? []
                    folders.append(VaultFolder(
                        id: id,
                        name: name,
                        createdAt: Date(),
                        iconName: "folder.fill",
                        parentID: importFolder.id
                    ))
                    updated.folders = folders
                }
                created[lowered] = id
                resolved[category] = id
            }
        }
        return resolved
    }

    func importLinkeeperBookmarks(
        _ bookmarks: [LinkeeperBookmark],
        archivePages: Bool,
        assignments: [String: LinkeeperFolderAssignment] = [:],
        operationID: UUID? = nil,
        progress: @escaping (String) -> Void
    ) async -> String {
        guard isUnlocked, folderURL != nil, key != nil else { return "Unlock Context before importing." }
        let sessionID = vaultSessionID
        let destination = (manifest.folders ?? []).first {
            $0.parentID == nil && $0.name.caseInsensitiveCompare("Import") == .orderedSame
        } ?? VaultFolder(id: UUID(), name: "Import", createdAt: Date(), iconName: "tray.full.fill")
        let categoryFolders = resolveLinkeeperCategoryFolders(assignments, importFolder: destination)
        var seen = Set<String>()
        // Reading a link's address out of its blob decrypts the entry, and for
        // one that is not downloaded yet it would also pull the file back from
        // iCloud. Doing that for a whole library before the first bookmark is
        // saved looks exactly like an import that never started, so the scan
        // stays on what is already local and reports itself while it runs.
        let existing = manifest.entries.filter { $0.deletedAt == nil }
        for (index, entry) in existing.enumerated() {
            guard !Task.isCancelled, vaultSessionID == sessionID else { break }
            if let source = entry.sourceURL.flatMap(URL.init(string:)) {
                seen.insert(LinkeeperImport.identity(for: source))
            } else if entry.kind == .link,
                      let folderURL,
                      VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL),
                      let source = await storedLinkURL(for: entry) {
                seen.insert(LinkeeperImport.identity(for: source))
            }
            if let operationID, index % 50 == 0 {
                entryTransferState.update(
                    operationID,
                    detail: "Checking existing items \(index + 1) of \(existing.count)"
                )
                await Task.yield()
            }
        }
        var archivedCount = 0
        var savedCount = 0
        var skippedCount = 0
        var failedCount = 0
        // Deduplicate the batch up front: with parallel lanes two copies of the
        // same bookmark could otherwise race past the seen-set together.
        var queue: [LinkeeperBookmark] = []
        queue.reserveCapacity(bookmarks.count)
        for bookmark in bookmarks {
            let identity = LinkeeperImport.identity(for: bookmark.url)
            let alreadySaved = manifest.entries.contains {
                $0.deletedAt == nil && $0.sourceURL.flatMap(URL.init(string:)).map { LinkeeperImport.identity(for: $0) } == identity
            }
            guard !seen.contains(identity), !alreadySaved else {
                skippedCount += 1
                continue
            }
            seen.insert(identity)
            queue.append(bookmark)
        }
        var completedCount = 0
        await VaultLocalImportScheduler.run(count: queue.count, shouldContinue: {
            !Task.isCancelled && self.vaultSessionID == sessionID && self.isUnlocked
        }) { index in
            let bookmark = queue[index]
            let identity = LinkeeperImport.identity(for: bookmark.url)
            if let operationID {
                self.entryTransferState.update(operationID,
                    detail: "\(completedCount + 1) of \(queue.count) · \(savedCount) saved · \(skippedCount) duplicates skipped",
                    progress: Double(completedCount) / Double(queue.count), currentItemName: bookmark.title,
                    previewURL: bookmark.url)
            }
            progress("\(completedCount + 1) of \(queue.count) · \(bookmark.title)")
            // Hold this host's single fetch lane across the item so waiting
            // for the lane never eats into the fetch's own timeout budget.
            await VaultNetworkFetchGate.shared.acquire(for: bookmark.url)
            defer { Task { await VaultNetworkFetchGate.shared.release(for: bookmark.url) } }
            var payload = ImportPayload(
                data: Data(bookmark.url.absoluteString.utf8),
                originalName: bookmark.title,
                contentType: .url,
                kind: .link,
                capturedAt: bookmark.savedAt,
                sourceURL: bookmark.url.absoluteString,
                sourceApplication: "Linkeeper",
                displayTitle: bookmark.title
            )
            var archived = false
            if archivePages {
                if self.socialArchiveProvider(for: bookmark.url) != nil {
                    // Social posts have to come in as archives here. Saved as a
                    // bare bookmark they are later resolved as loose media, so
                    // a reel arrives as a video file instead of a post. One
                    // unreachable post must not stall the rest of the queue,
                    // so a slow fetch gives up and the link stays a bookmark.
                    if let post = await self.withLinkImportTimeout(seconds: 25, {
                        await self.resolveSharedMedia(from: bookmark.url)
                    }) {
                        payload = post
                        payload.capturedAt = post.capturedAt ?? bookmark.savedAt
                        payload.sourceApplication = "Linkeeper"
                        archived = true
                    }
                } else if let page = await self.withLinkImportTimeout(seconds: 25, {
                    await WebPageArchiveService.archive(url: bookmark.url)
                }) {
                    payload = page.payload
                    payload.capturedAt = bookmark.savedAt
                    payload.displayTitle = bookmark.title
                    payload.sourceApplication = "Linkeeper"
                    archived = true
                }
            }
            guard !Task.isCancelled, self.vaultSessionID == sessionID, self.isUnlocked else { return }
            if self.manifest.entries.contains(where: {
                $0.deletedAt == nil && $0.sourceURL.flatMap(URL.init(string:)).map { LinkeeperImport.identity(for: $0) } == identity
            }) {
                skippedCount += 1
                return
            }
            let bookmarkDestination = bookmark.category.flatMap { categoryFolders[$0] } ?? destination.id
            let restorationFolders = bookmarkDestination == destination.id
                ? [destination]
                : [destination] + (self.manifest.folders ?? []).filter { $0.id == bookmarkDestination }
            if await self.importPayloads([payload], destinationFolderID: bookmarkDestination, restorationFolders: restorationFolders) {
                savedCount += 1
                if archived { archivedCount += 1 }
            } else {
                failedCount += 1
            }
            completedCount += 1
        }
        let stopped = Task.isCancelled || vaultSessionID != sessionID || !isUnlocked
        let summary = "\(stopped ? "Stopped. " : "")Saved \(savedCount) to Import: \(archivedCount) archived, \(savedCount - archivedCount) bookmarks. \(skippedCount) already saved; \(failedCount) failed."
        if let operationID {
            if stopped {
                entryTransferState.update(operationID, detail: summary)
                entryTransferState.finishCancellation(operationID)
            } else if failedCount > 0 {
                entryTransferState.fail(operationID, error: VaultOperationError.importFailed(count: failedCount))
            } else {
                entryTransferState.complete(operationID, label: "Linkeeper import finished", detail: summary)
            }
        }
        return summary
    }

    func archiveWebPage(_ rawValue: String) async {
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        if URL(string: value)?.scheme == nil { value = "https://" + value }
        guard let url = URL(string: value), let scheme = url.scheme, ["http", "https"].contains(scheme.lowercased()) else {
            errorMessage = "Enter a valid web address."
            return
        }
        if socialArchiveProvider(for: url) != nil {
            await importSocialLink(url, sourceApplication: "Context")
            return
        }
        statusMessage = "Archiving web page…"
        await VaultNetworkFetchGate.shared.acquire(for: url)
        var archived = await WebPageArchiveService.archive(url: url, rich: true)
        Task { await VaultNetworkFetchGate.shared.release(for: url) }
        if let page = archived, let store = await StoreLinkArchiveService.convert(page) { archived = store }
        guard var archived else {
            errorMessage = "Couldn't archive that page. It may be unreachable, or not an article."
            return
        }
        archived.payload.sourceApplication = "Context"
        if await importPayloads([archived.payload]) {
            let searchable = WebPageArchiveService.searchableText(for: archived.document)
            mutateManifestAndPersist(syncMessage: "Archived web page") { manifest in
                guard let index = manifest.entries.lastIndex(where: {
                    $0.deletedAt == nil && $0.sourceURL == archived.payload.sourceURL && ($0.isWebPageArchive || $0.isStoreLinkArchive)
                }) else { return }
                manifest.entries[index].ocrText = searchable
                manifest.entries[index].ocrIndexedAt = Date()
                manifest.entries[index].ocrVersion = VaultOCRService.currentVersion
            }
            statusMessage = "Archived: \(archived.document.title)"
        }
    }

    func saveLink(_ rawValue: String) async {
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        if URL(string: value)?.scheme == nil { value = "https://" + value }
        guard let url = URL(string: value), let scheme = url.scheme, ["http", "https"].contains(scheme.lowercased()) else {
            errorMessage = "Enter a valid web address."
            return
        }
        if socialArchiveProvider(for: url) != nil {
            await importSocialLink(url, sourceApplication: "Context")
            return
        }
        if BunkrMediaService.isBunkrURL(url) {
            await importBunkrAlbumLink(url, sourceApplication: "Context")
            return
        }
        if PixeldrainMediaService.isPixeldrainListURL(url) {
            await importPixeldrainListLink(url, sourceApplication: "Context")
            return
        }
        if Self.shouldConvertWebLink(url), await importWebLinkMedia(url, sourceApplication: "Context") {
            return
        }
        let payload = ImportPayload(
            data: Data(url.absoluteString.utf8),
            originalName: url.host?.replacingOccurrences(of: "www.", with: "") ?? "Saved Link",
            contentType: .url,
            kind: .link,
            capturedAt: Date(),
            sourceURL: url.absoluteString,
            sourceApplication: "Context"
        )
        guard await importPayloads([payload]),
              let saved = manifest.entries.last(where: { $0.kind == .link && $0.deletedAt == nil && $0.sourceURL == url.absoluteString }),
              !entryIsInHiddenFolder(saved) || allowsHiddenLinkPreviewFetch else { return }
        Task(priority: .utility) { @MainActor [weak self] in
            _ = await self?.archiveFullPage(for: saved, quiet: true)
        }
    }

    static let convertWebLinksDefaultsKey = "links.convertMediaPages"

    /// Ordinary web links default to their content: a photo or video page
    /// becomes that media, and a gallery becomes a local `.contextpost`.
    static func shouldConvertWebLink(_ url: URL) -> Bool {
        guard UserDefaults.standard.object(forKey: convertWebLinksDefaultsKey) as? Bool != false,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
        return !(BunkrMediaService.isBunkrURL(url)
            || PixeldrainMediaService.isPixeldrainURL(url)
            || PixeldrainMediaService.isPixeldrainListURL(url)
            || GofileMediaService.isGofileURL(url)
            || RedgifsMediaService.isRedgifsURL(url)
            || TurboImageHostMediaService.isTurboImageHostURL(url)
            || TweetMetadataService.isTweetURL(url)
            || InstagramMediaService.isInstagramURL(url)
            || RedditMediaService.isRedditURL(url)
            || TumblrMediaService.isTumblrURL(url)
            || ThreadsMediaService.isThreadsURL(url)
            || TikTokMediaService.isTikTokURL(url))
    }

    private func importWebLinkMedia(_ url: URL, sourceApplication: String?) async -> Bool {
        let label = Self.linkPathDescriptor(for: url) ?? url.absoluteString
        let operationID = entryTransferState.log(
            "Saving media from link",
            detail: label,
            currentItemName: label,
            previewURL: url,
            systemImage: "photo.on.rectangle.angled"
        )
        guard var payload = await resolveGatedWebLinkMedia(from: url) else {
            entryTransferState.complete(operationID, label: "Saved link", detail: "No saveable photos or videos on \(label)")
            return false
        }
        payload.capturedAt = payload.capturedAt ?? Date()
        payload.sourceApplication = payload.sourceApplication ?? sourceApplication
        guard await importPayloads([payload], destinationFolderID: selectedFolderID) else {
            entryTransferState.fail(operationID, error: VaultOperationError.importFailed(count: 1))
            return false
        }
        let detail = payload.contentType == .contextSocialPost ? "Page archived with its photos and videos" : "Saved as \(payload.kind == .video ? "a video" : "a photo")"
        entryTransferState.complete(operationID, label: "Saved: \(label)", detail: detail)
        return true
    }

    private func resolveGatedWebLinkMedia(from url: URL) async -> ImportPayload? {
        await VaultNetworkFetchGate.shared.acquire(for: url)
        defer { Task { await VaultNetworkFetchGate.shared.release(for: url) } }
        guard !Task.isCancelled else { return nil }
        if let direct = await directLinkedMediaPayload(from: url) {
            return direct
        }
        guard let capture = await WebPageMediaCaptureService.capture(url: url), !Task.isCancelled else { return nil }
        let headers = [
            "Referer": capture.pageURL.absoluteString,
            "User-Agent": WebPageMediaCaptureService.userAgent
        ]
        switch WebPageMediaCaptureService.classify(capture) {
        case .keepLink:
            return nil
        case .singleMedia(let item):
            guard var payload = await downloadedMediaPayload(from: item.url, headers: headers) else { return nil }
            payload.sourceURL = url.absoluteString
            if !capture.title.isEmpty { payload.displayTitle = capture.title }
            return payload
        case .pageArchive:
            return await SocialPostArchiveService.makeImportPayload(
                from: WebPageMediaCaptureService.archiveMetadata(for: capture),
                requestHeaders: headers,
                allowsPartialMedia: true
            )
        }
    }

    /// Asks for headers first so an HTML page is never downloaded twice.
    private func directLinkedMediaPayload(from url: URL) async -> ImportPayload? {
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "HEAD"
        request.setValue(WebPageMediaCaptureService.userAgent, forHTTPHeaderField: "User-Agent")
        let http = (try? await URLSession.shared.data(for: request))?.1 as? HTTPURLResponse
        let mime = http?.mimeType?.lowercased() ?? ""
        let headSaysMedia = http.map { (200..<400).contains($0.statusCode) } == true
            && (mime.hasPrefix("image/") || mime.hasPrefix("video/")) && !mime.contains("svg")
        // Many file hosts refuse HEAD, or label files as generic binary; a
        // media-looking path still deserves a real GET, sniffed by content.
        let headIsInconclusive = http == nil || mime.isEmpty
            || mime.contains("octet-stream") || mime.hasPrefix("binary/")
            || !(200..<400).contains(http?.statusCode ?? 0)
        guard headSaysMedia || (headIsInconclusive && Self.hasMediaFileExtension(url)) else { return nil }

        var headerSets = [["User-Agent": WebPageMediaCaptureService.userAgent]]
        if let scheme = url.scheme, let host = url.host {
            // Hotlink protection often only admits requests from the host's own pages.
            headerSets.append([
                "User-Agent": WebPageMediaCaptureService.userAgent,
                "Referer": "\(scheme)://\(host)/"
            ])
        }
        for headers in headerSets {
            guard !Task.isCancelled else { return nil }
            if var payload = await downloadedMediaPayload(from: url, headers: headers) {
                payload.sourceURL = url.absoluteString
                return payload
            }
        }
        return nil
    }

    nonisolated static func hasMediaFileExtension(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return false }
        return (type.conforms(to: .movie) || type.conforms(to: .video) || type.conforms(to: .image))
            && !type.conforms(to: .svg)
    }

    private func downloadedMediaPayload(from mediaURL: URL, headers: [String: String]) async -> ImportPayload? {
        guard let file = await VaultMediaDownloadService.download(from: mediaURL, headers: headers) else { return nil }
        defer { file.remove() }
        guard let data = try? Data(contentsOf: file.url, options: .mappedIfSafe) else { return nil }
        let response = URLResponse(url: mediaURL, mimeType: nil, expectedContentLength: data.count, textEncodingName: nil)
        return mediaPayload(data: data, response: response, sourceURL: mediaURL)
    }

    /// A Bunkr album is archived as a real folder, not a bare link entry: the
    /// folder shows up as a pill, renames, and re-icons exactly like every
    /// other folder, and every downloaded item lands inside it. The link entry
    /// lives inside the folder and still opens the album browser.
    func importBunkrAlbumLink(_ url: URL, sourceApplication: String? = nil) async {
        await importAlbumLink(
            url,
            fallbackName: "Bunkr",
            progressLabel: "Adding Bunkr album",
            savedDetail: "Album saved as a folder",
            sourceApplication: sourceApplication
        )
    }

    func importPixeldrainListLink(_ url: URL, sourceApplication: String? = nil) async {
        await importAlbumLink(
            url,
            fallbackName: "Pixeldrain",
            progressLabel: "Adding Pixeldrain list",
            savedDetail: "List saved as a folder",
            sourceApplication: sourceApplication
        )
    }

    private func importAlbumLink(
        _ url: URL,
        fallbackName: String,
        progressLabel: String,
        savedDetail: String,
        sourceApplication: String?
    ) async {
        let descriptor = Self.linkPathDescriptor(for: url) ?? url.absoluteString
        let operationID = entryTransferState.log(
            progressLabel,
            detail: descriptor,
            currentItemName: descriptor,
            previewURL: url,
            systemImage: "archivebox.fill"
        )
        let albumTitle = await BunkrDownloaderService.fetchLinkMetadata(for: url)?.title
        guard !Task.isCancelled else { return }
        let folderName = VaultStore.sanitizedFileName(albumTitle ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = folderName.isEmpty ? fallbackName : folderName
        guard let folderID = createFolder(named: name, iconName: "archivebox.fill", parentID: selectedFolderID) else {
            entryTransferState.fail(operationID, error: VaultOperationError.importFailed(count: 1))
            return
        }
        let payload = ImportPayload(
            data: Data(url.absoluteString.utf8),
            originalName: name,
            contentType: .url,
            kind: .link,
            capturedAt: Date(),
            sourceURL: url.absoluteString,
            sourceApplication: sourceApplication ?? "Context"
        )
        guard await importPayloads([payload], destinationFolderID: folderID) else {
            entryTransferState.fail(operationID, error: VaultOperationError.importFailed(count: 1))
            return
        }
        entryTransferState.complete(operationID, label: "Added \(name)", detail: savedDetail)
        statusMessage = "Added \(name) as a folder."
    }

    func importSocialLink(_ url: URL, sourceApplication: String? = nil) async {
        entryTransferState.clearSuppression(key: Self.socialLinkSweepOperationKey)
        guard let provider = socialArchiveProvider(for: url) else {
            await saveLink(url.absoluteString)
            return
        }
        let archiveLabel = Self.linkPathDescriptor(for: url) ?? url.absoluteString
        let operationID = entryTransferState.log(
            "Archiving \(provider) post",
            detail: archiveLabel,
            currentItemName: archiveLabel,
            previewURL: url,
            systemImage: "archivebox.fill"
        )
        guard let payload = await resolveGatedSharedMedia(from: url) else {
            entryTransferState.fail(operationID, error: VaultOperationError.linkUnreachable(provider))
            return
        }
        var archived = payload
        archived.capturedAt = archived.capturedAt ?? Date()
        archived.sourceApplication = archived.sourceApplication ?? sourceApplication
        let destination = selectedFolderID
        guard await importPayloads([archived], destinationFolderID: destination) else {
            entryTransferState.fail(operationID, error: VaultOperationError.importFailed(count: 1))
            return
        }
        entryTransferState.complete(operationID, label: "Archived: \(archiveLabel)", detail: "Saved as a \(provider) post")
    }


    /// Converts a saved link into a whole-page archive: fetches the article,
    /// extracts readable text plus the hero image, and rewrites the entry in
    /// place while preserving its folder, tags, and favorites.
    func repairWebPageArchive(entry: VaultEntry, html: String, sourceURL: URL, preservedImage: Data?) async -> WebPageArchiveDocument? {
        guard isUnlocked, let folderURL, let key else { return nil }
        let sessionID = vaultSessionID
        var retainedImage = preservedImage
        if retainedImage == nil, entry.thumbnailBlobName != nil, let url = await thumbnailURL(for: entry) {
            retainedImage = try? Data(contentsOf: url)
        }
        guard let archive = await WebPageArchiveService.archive(html: html, url: sourceURL, pageURL: sourceURL, preservedImage: retainedImage),
              !Task.isCancelled, vaultSessionID == sessionID else { return nil }
        await importGate.acquire(priority: .background)
        defer { Task { await importGate.release() } }
        guard !Task.isCancelled, vaultSessionID == sessionID,
              let current = manifest.entries.first(where: { $0.id == entry.id && $0.deletedAt == nil }),
              current.blobName == entry.blobName else { return nil }
        let operationID = entryTransferState.log("Recovering archived page", detail: archive.document.title, previewURL: sourceURL, systemImage: "doc.richtext")
        do {
            var replacement: VaultEntry?
            while replacement == nil {
                try Task.checkCancellation()
                guard vaultSessionID == sessionID else { throw CancellationError() }
                let snapshot = manifest
                guard let latest = snapshot.entries.first(where: { $0.id == entry.id && $0.deletedAt == nil }), latest.blobName == entry.blobName else { throw CancellationError() }
                manifestGeneration += 1
                let generation = manifestGeneration
                let saved = try await manifestWriter.perform(generation: generation) {
                    try VaultStore.replaceEntryWithPayload(latest, with: archive.payload, folderURL: folderURL, key: key, currentManifest: snapshot)
                }
                replacement = saved?.entries.first(where: { $0.id == entry.id })
            }
            guard vaultSessionID == sessionID, let replacement else { return nil }
            var updated = manifest
            guard let index = updated.entries.firstIndex(where: { $0.id == entry.id }) else { return nil }
            updated.entries[index].originalName = replacement.originalName
            updated.entries[index].contentTypeIdentifier = replacement.contentTypeIdentifier
            updated.entries[index].plainByteCount = replacement.plainByteCount
            updated.entries[index].encryptedByteCount = replacement.encryptedByteCount
            updated.entries[index].blobName = replacement.blobName
            updated.entries[index].kind = replacement.kind
            updated.entries[index].contentHash = replacement.contentHash
            updated.entries[index].thumbnailBlobName = replacement.thumbnailBlobName
            updated.entries[index].linkTitle = replacement.linkTitle
            updated.entries[index].linkSubtitle = replacement.linkSubtitle
            updated.entries[index].ocrText = WebPageArchiveService.searchableText(for: archive.document)
            updated.entries[index].ocrIndexedAt = Date()
            updated.entries[index].ocrVersion = VaultOCRService.currentVersion
            manifest = updated
            previewCache.removeValue(forKey: entry.id)
            thumbnailCache.removeValue(forKey: entry.id)
            while vaultSessionID == sessionID {
                manifestGeneration += 1
                let generation = manifestGeneration
                let saved = try await manifestWriter.save(manifest, generation: generation, folderURL: folderURL, key: key)
                if generation == manifestGeneration, let saved {
                    manifest = saved
                    scheduleICloudUploadMonitoring()
                    entryTransferState.complete(operationID, label: "Archived page recovered", detail: archive.document.title)
                    return archive.document
                }
            }
        } catch {
            entryTransferState.fail(operationID, error: error)
        }
        return nil
    }

    @discardableResult
    func archiveFullPage(for entry: VaultEntry, quiet: Bool = false) async -> VaultEntry? {
        guard entry.kind == .link, !entry.isWebPageArchive, !entry.isStoreLinkArchive else { return nil }
        guard let sourceURL = await storedLinkURL(for: entry) else {
            if !quiet { statusMessage = "That entry has no reachable URL." }
            return nil
        }
        if socialArchiveProvider(for: sourceURL) != nil {
            return await archiveLinkOnDemand(entry)
        }
        guard let folderURL, let key else { return nil }
        guard pageArchivesInFlight.insert(entry.id).inserted else { return nil }
        defer { pageArchivesInFlight.remove(entry.id) }
        if !quiet { statusMessage = "Archiving full page…" }
        await VaultNetworkFetchGate.shared.acquire(for: sourceURL)
        var archived = await WebPageArchiveService.archive(url: sourceURL, rich: true)
        Task { await VaultNetworkFetchGate.shared.release(for: sourceURL) }
        if let page = archived, let store = await StoreLinkArchiveService.convert(page) { archived = store }
        guard let archived else {
            if !quiet { errorMessage = "Couldn't archive that page. It may be unreachable, or not an article." }
            return nil
        }
        let searchable = WebPageArchiveService.searchableText(for: archived.document)
        do {
            let snapshot = manifest
            let updated = try await Task.detached(priority: .userInitiated) {
                try VaultStore.replaceEntryWithPayload(
                    entry,
                    with: archived.payload,
                    folderURL: folderURL,
                    key: key,
                    currentManifest: snapshot
                )
            }.value
            manifest = updated
            mutateManifestAndPersist(syncMessage: "Archived full page") { manifest in
                guard let index = manifest.entries.firstIndex(where: { $0.id == entry.id }) else { return }
                manifest.entries[index].ocrText = searchable
                manifest.entries[index].ocrIndexedAt = Date()
                manifest.entries[index].ocrVersion = VaultOCRService.currentVersion
            }
            statusMessage = "Archived: \(archived.document.title)"
            return manifest.entries.first(where: { $0.id == entry.id })
        } catch {
            if !quiet { errorMessage = error.localizedDescription }
            return nil
        }
    }

    /// Re-files a saved page archive of a product page as a product archive,
    /// from the copy already in the vault. Nothing is fetched, so a listing
    /// the shop has since removed still converts.
    @discardableResult
    func saveWebPageArchiveAsProduct(_ entry: VaultEntry) async -> VaultEntry? {
        guard entry.isWebPageArchive, !entry.isStoreLinkArchive, let folderURL, let key,
              let archiveURL = await previewURL(for: entry),
              let archiveData = try? Data(contentsOf: archiveURL),
              let page = try? WebPageArchiveService.loadPage(at: archiveURL) else {
            errorMessage = "That saved page could not be opened."
            return nil
        }
        let document = page.document
        page.removeExtractedFiles()
        var thumbnailData: Data?
        if entry.thumbnailBlobName != nil, let url = await thumbnailURL(for: entry) {
            thumbnailData = try? Data(contentsOf: url)
        }
        guard let converted = await StoreLinkArchiveService.convertSavedPage(
            archiveData: archiveData, document: document, thumbnailData: thumbnailData
        ) else {
            errorMessage = "Context couldn't find a product on that page."
            return nil
        }
        var payload = converted.payload
        payload.sourceApplication = entry.sourceApplication
        let searchable = WebPageArchiveService.searchableText(for: converted.document)
        do {
            let snapshot = manifest
            let updated = try await Task.detached(priority: .userInitiated) {
                try VaultStore.replaceEntryWithPayload(entry, with: payload, folderURL: folderURL, key: key, currentManifest: snapshot)
            }.value
            manifest = updated
            mutateManifestAndPersist(syncMessage: "Saved as product") { manifest in
                guard let index = manifest.entries.firstIndex(where: { $0.id == entry.id }) else { return }
                manifest.entries[index].ocrText = searchable
                manifest.entries[index].ocrIndexedAt = Date()
                manifest.entries[index].ocrVersion = VaultOCRService.currentVersion
            }
            statusMessage = "Saved as product: \(converted.document.store?.itemName ?? converted.document.title)"
            return manifest.entries.first(where: { $0.id == entry.id })
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func saveReadingState(entryID: UUID, page: Int? = nil, chapter: Int? = nil, pageCount: Int? = nil, highlights: [ReaderHighlight]? = nil) async {
        guard folderURL != nil, key != nil,
              let index = manifest.entries.firstIndex(where: { $0.id == entryID }) else { return }
        var updated = manifest
        if let page { updated.entries[index].lastPageIndex = page }
        if let chapter { updated.entries[index].lastChapterIndex = chapter }
        if let pageCount { updated.entries[index].pageCount = pageCount }
        if page != nil {
            updated.entries[index].lastReadAt = Date()
            if let page, let total = updated.entries[index].pageCount, page + 1 >= total {
                updated.entries[index].completedAt = updated.entries[index].completedAt ?? Date()
            }
        }
        if let highlights { updated.entries[index].readerHighlights = highlights }
        updated.updatedAt = Date()
        manifest = updated
        scheduleDeferredManifestPersistence()
    }

    func togglePageBookmark(entryID: UUID, page: Int) async -> Bool {
        guard let folderURL, let key,
              let index = manifest.entries.firstIndex(where: { $0.id == entryID }) else { return false }
        var updated = manifest
        var pages = Set(updated.entries[index].bookmarkedPages ?? [])
        let added: Bool
        if pages.contains(page) { pages.remove(page); added = false }
        else { pages.insert(page); added = true }
        updated.entries[index].bookmarkedPages = pages.sorted()
        updated.updatedAt = Date()
        if let saved = try? await Task.detached(priority: .utility, operation: {
            try VaultStore.saveManifest(updated, folderURL: folderURL, key: key)
        }).value { manifest = saved }
        return added
    }

    func toggleReportedPage(entryID: UUID, page: Int) async -> Bool {
        guard let folderURL, let key,
              let index = manifest.entries.firstIndex(where: { $0.id == entryID }) else { return false }
        var updated = manifest
        var pages = Set(updated.entries[index].reportedPages ?? [])
        let reported: Bool
        if pages.contains(page) { pages.remove(page); reported = false }
        else { pages.insert(page); reported = true }
        updated.entries[index].reportedPages = pages.sorted()
        updated.updatedAt = Date()
        if let saved = try? await Task.detached(priority: .utility, operation: {
            try VaultStore.saveManifest(updated, folderURL: folderURL, key: key)
        }).value { manifest = saved }
        return reported
    }

    func addReadingDuration(entryID: UUID, seconds: Double) async {
        guard seconds >= 1, folderURL != nil, key != nil,
              let index = manifest.entries.firstIndex(where: { $0.id == entryID }) else { return }
        var updated = manifest
        updated.entries[index].readingSeconds = (updated.entries[index].readingSeconds ?? 0) + seconds
        updated.entries[index].lastReadAt = Date()
        updated.updatedAt = Date()
        manifest = updated
        scheduleDeferredManifestPersistence()
    }

    func setComicReadState(entryIDs: Set<UUID>, read: Bool) async {
        guard !entryIDs.isEmpty, let folderURL, let key else { return }
        var updated = manifest
        let now = Date()
        for index in updated.entries.indices where entryIDs.contains(updated.entries[index].id) && updated.entries[index].kind == .comic {
            if read {
                updated.entries[index].lastPageIndex = max(0, (updated.entries[index].pageCount ?? 1) - 1)
                updated.entries[index].lastReadAt = now
                updated.entries[index].completedAt = now
            } else {
                updated.entries[index].lastPageIndex = nil
                updated.entries[index].lastReadAt = nil
                updated.entries[index].completedAt = nil
            }
        }
        updated.updatedAt = now
        do {
            manifest = try await Task.detached(priority: .utility) {
                try VaultStore.saveManifest(updated, folderURL: folderURL, key: key)
            }.value
        } catch { errorMessage = error.localizedDescription }
    }

    func comicPageURL(
        for entry: VaultEntry,
        pageIndex: Int,
        priority: VaultThumbnailLoadPriority = .visible
    ) async -> URL? {
        let cacheKey = "\(entry.id.uuidString)-\(pageIndex)"
        if let cached = comicPageCache.value(for: cacheKey), FileManager.default.fileExists(atPath: cached.path) { return cached }
        if let request = comicPageRequestTasks[cacheKey] { return await request.value }
        guard let archive = await previewURL(for: entry) else { return nil }
        let paths: [String]
        if let cachedPaths = comicPagePathsCache.value(for: entry.id) {
            paths = cachedPaths
        } else {
            let request: Task<[String], Error>
            if let active = comicPagePathsRequestTasks[entry.id] {
                request = active
            } else {
                request = Task.detached(priority: .utility) {
                    try BookArchiveService.comicPagePaths(at: archive)
                }
                comicPagePathsRequestTasks[entry.id] = request
            }
            guard let inspected = try? await request.value else {
                comicPagePathsRequestTasks[entry.id] = nil
                return nil
            }
            comicPagePathsRequestTasks[entry.id] = nil
            paths = inspected
            _ = comicPagePathsCache.insert(inspected, for: entry.id)
        }
        guard paths.indices.contains(pageIndex) else { return nil }

        // ZIP extraction is storage-heavy and synchronous. Serialize it so a
        // canceled run of look-ahead pages cannot pile up behind fast scrolling.
        // The priority-aware gate lets the newly visible page pass queued prefetch.
        guard await comicPageWorkGate.acquire(priority: priority) else { return nil }
        if let cached = comicPageCache.value(for: cacheKey), FileManager.default.fileExists(atPath: cached.path) {
            await comicPageWorkGate.release()
            return cached
        }
        if let request = comicPageRequestTasks[cacheKey] {
            await comicPageWorkGate.release()
            return await request.value
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ContextComicPages", isDirectory: true)
        let sourceExtension = URL(fileURLWithPath: paths[pageIndex]).pathExtension.lowercased()
        let fileExtension = sourceExtension.isEmpty ? "img" : sourceExtension
        let url = directory.appendingPathComponent("\(cacheKey).\(fileExtension)")
        let pagePath = paths[pageIndex]
        let request = Task.detached(priority: priority.taskPriority) { () -> URL? in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try BookArchiveService.extractComicPage(at: pagePath, from: archive, to: url)
                try? FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.complete],
                    ofItemAtPath: url.path
                )
                return url
            } catch {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
        }
        comicPageRequestTasks[cacheKey] = request
        let extracted = await request.value
        comicPageRequestTasks[cacheKey] = nil
        await comicPageWorkGate.release()
        if let extracted {
            let evicted = comicPageCache.insertEvicting(extracted, for: cacheKey).filter { $0 != extracted }
            removeComicPageFiles(evicted)
        }
        return extracted
    }

    func cachedComicPageURL(for entry: VaultEntry, pageIndex: Int) -> URL? {
        guard let cached = comicPageCache.value(for: "\(entry.id.uuidString)-\(pageIndex)"),
              FileManager.default.fileExists(atPath: cached.path) else { return nil }
        return cached
    }

    func trimComicPages(for entry: VaultEntry, before page: Int) {
        guard page > 0 else { return }
        let prefix = "\(entry.id.uuidString)-"
        let stale = comicPageCache.storage.filter { key, _ in
            guard key.hasPrefix(prefix), let index = Int(key.dropFirst(prefix.count)) else { return false }
            return index < page
        }
        guard !stale.isEmpty else { return }
        for key in stale.keys { comicPageCache.removeValue(forKey: key) }
        removeComicPageFiles(Array(stale.values))
    }

    private func removeComicPageFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task.detached(priority: .background) {
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
    }

    @discardableResult
    func prefetchComicPages(
        for entry: VaultEntry,
        around page: Int,
        maxPixelSize: Int = 3_072,
        ahead: Int = 6,
        behind: Int = 1
    ) async -> Int {
        let total = entry.pageCount ?? 0
        var readyCount = 0
        let indexes = MangaReaderLogic.prefetchPageIndexes(around: page, pageCount: total, ahead: ahead, behind: behind)
        for index in indexes {
            guard !Task.isCancelled else { return readyCount }
            guard let url = await comicPageURL(for: entry, pageIndex: index, priority: .background) else { continue }
            if await VaultImageLoader.mangaPageImage(
                at: url,
                maxPixelSize: maxPixelSize,
                priority: .utility
            ) != nil {
                readyCount += 1
            }
        }
        return readyCount
    }

    func prefetchComicPageFiles(for entry: VaultEntry, around page: Int, ahead: Int = 40) async {
        let indexes = MangaReaderLogic.extractedPrefetchPageIndexes(
            around: page,
            pageCount: entry.pageCount ?? 0,
            ahead: ahead
        )
        for index in indexes {
            guard !Task.isCancelled else { return }
            _ = await comicPageURL(for: entry, pageIndex: index, priority: .background)
        }
    }

    func refreshComicMetadata(for entry: VaultEntry, archiveURL: URL) async -> VaultEntry {
        guard let folderURL, let key,
              let inspection = try? await Task.detached(priority: .utility, operation: { try BookArchiveService.inspectComic(at: archiveURL) }).value,
              let index = manifest.entries.firstIndex(where: { $0.id == entry.id }) else { return entry }
        var updated = manifest
        updated.entries[index].bookSeries = inspection.metadata.series ?? entry.bookSeries
        updated.entries[index].bookTitle = inspection.metadata.title
        updated.entries[index].bookAuthor = inspection.metadata.author
        updated.entries[index].bookSummary = inspection.metadata.summary
        updated.entries[index].bookVolume = inspection.metadata.volume ?? entry.bookVolume
        updated.entries[index].bookChapter = inspection.metadata.chapter ?? entry.bookChapter
        updated.entries[index].pageCount = inspection.pagePaths.count
        updated.updatedAt = Date()
        if let saved = try? await Task.detached(priority: .utility, operation: {
            try VaultStore.saveManifest(updated, folderURL: folderURL, key: key)
        }).value {
            manifest = saved
            return saved.entries.first(where: { $0.id == entry.id }) ?? entry
        }
        return entry
    }

    func saveEditedPDF(entry: VaultEntry, data: Data, page: Int, pageCount: Int? = nil) async {
        guard let folderURL, let key else { return }
        let currentManifest = manifest
        do {
            var updated = try await Task.detached(priority: .userInitiated) {
                try VaultStore.replaceEntryData(entry, with: data, contentType: .pdf, folderURL: folderURL, key: key, currentManifest: currentManifest)
            }.value
            if let index = updated.entries.firstIndex(where: { $0.id == entry.id }) {
                updated.entries[index].lastPageIndex = page
                if let pageCount { updated.entries[index].pageCount = pageCount }
                updated.updatedAt = Date()
                let saveSnapshot = updated
                updated = try await Task.detached(priority: .utility) {
                    try VaultStore.saveManifest(saveSnapshot, folderURL: folderURL, key: key)
                }.value
            }
            manifest = updated
            clearPreviewCache()
            syncStatus = localSaveStatus("PDF changes saved")
            entryTransferState.syncingEntryIDs.insert(entry.id)
            scheduleEntryUploadMonitoring([entry.id])
        } catch { errorMessage = error.localizedDescription }
    }

    /// The single move-to-trash verb. Every removal outside the Trash view
    /// goes through this — files, folders, and duplicate-review entries
    /// alike. Trash holds all of them until they are restored or
    /// permanently deleted from Trash.
    func moveToTrash(entryIDs: Set<UUID> = [], folderIDs: Set<UUID> = []) {
        guard !entryIDs.isEmpty || !folderIDs.isEmpty, let folderURL, let key else { return }
        let targetFolderIDs = rawFolderDescendantIDs(of: folderIDs).intersection(
            Set((manifest.folders ?? []).filter { $0.deletedAt == nil }.map(\.id))
        )
        // A trashed folder carries its live entries into Trash with it.
        let targetEntryIDs = entryIDs.union(manifest.entries.lazy.filter {
            $0.deletedAt == nil && $0.folderID.map(targetFolderIDs.contains) == true
        }.map(\.id))
        let rootFolderNames = (manifest.folders ?? []).filter { folderIDs.contains($0.id) }.map(\.name)
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                while true {
                    let snapshot = manifest
                    manifestGeneration += 1
                    let generation = manifestGeneration
                    guard var moved = try await manifestWriter.perform(generation: generation, {
                        var value = snapshot
                        if !targetEntryIDs.isEmpty {
                            value = try VaultStore.moveToTrash(
                                ids: targetEntryIDs,
                                folderURL: folderURL,
                                key: key,
                                currentManifest: value
                            )
                        }
                        if !targetFolderIDs.isEmpty {
                            // Entries keep their folderID so the folder can
                            // still show its own contents when browsed from Trash.
                            let deletedAt = Date()
                            for index in (value.folders ?? []).indices where targetFolderIDs.contains(value.folders![index].id) {
                                value.folders![index].deletedAt = deletedAt
                            }
                            value.updatedAt = Date()
                            value = try VaultStore.saveManifest(value, folderURL: folderURL, key: key)
                        }
                        return value
                    }) else { continue }
                    manifest = moved
                    unlockedFolderIDs.subtract(targetFolderIDs)
                    if selectedFolderID.map(targetFolderIDs.contains) == true { selectedFolderID = nil }
                    let total = targetEntryIDs.count + targetFolderIDs.count
                    if entryIDs.isEmpty, targetFolderIDs.count == 1, let name = rootFolderNames.first {
                        statusMessage = "Moved \(name) to Trash."
                        syncStatus = localSaveStatus("Folder moved to Trash")
                    } else {
                        statusMessage = "Moved \(total) item\(total == 1 ? "" : "s") to Trash."
                        syncStatus = localSaveStatus("Moved to local Trash")
                    }
                    if !targetEntryIDs.isEmpty { registerUndo(.trash(targetEntryIDs)) }
                    scheduleICloudUploadMonitoring()
                    break
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// The single trash-restore verb: undoes trashing for files, folders,
    /// or a mixed Trash-view selection. Folder IDs expand to their subtree,
    /// and only currently-trashed entries are touched.
    func restoreFromTrash(entryIDs: Set<UUID> = [], folderIDs: Set<UUID> = []) {
        let targetFolderIDs = rawFolderDescendantIDs(of: folderIDs)
        let trashedEntryIDs = Set(manifest.entries.lazy.filter { $0.deletedAt != nil }.map { $0.id })
        let targetEntryIDs = entryIDs.intersection(trashedEntryIDs).union(manifest.entries.lazy.filter {
            $0.deletedAt != nil && $0.folderID.map(targetFolderIDs.contains) == true
        }.map { $0.id })
        guard !targetEntryIDs.isEmpty || !targetFolderIDs.isEmpty, let folderURL, let key else { return }
        let total = entryIDs.count + folderIDs.count
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                while true {
                    let snapshot = manifest
                    manifestGeneration += 1
                    let generation = manifestGeneration
                    guard let restored = try await manifestWriter.perform(generation: generation, {
                        try VaultStore.restoreFromTrash(
                            ids: targetEntryIDs,
                            folderIDs: targetFolderIDs,
                            folderURL: folderURL,
                            key: key,
                            currentManifest: snapshot
                        )
                    }) else { continue }
                    manifest = restored
                    syncStatus = localSaveStatus("Restored encrypted items")
                    statusMessage = "Restored \(total) item\(total == 1 ? "" : "s")."
                    scheduleICloudUploadMonitoring()
                    break
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// The single permanent-delete verb. Only the Trash view and the trash
    /// retention purge may call it: entries must already be trashed and
    /// folders must already be trashed subtrees, so nothing outside Trash
    /// can destroy data outright.
    func permanentlyDelete(entryIDs: Set<UUID> = [], folderIDs: Set<UUID> = []) async {
        let targetFolderIDs = rawFolderDescendantIDs(of: folderIDs)
        let trashedEntryIDs = Set(manifest.entries.lazy.filter { $0.deletedAt != nil }.map { $0.id })
        let targetEntryIDs = entryIDs.intersection(trashedEntryIDs).union(manifest.entries.lazy.filter {
            $0.deletedAt != nil && $0.folderID.map(targetFolderIDs.contains) == true
        }.map { $0.id })
        guard !targetEntryIDs.isEmpty || !targetFolderIDs.isEmpty, let folderURL, let key else { return }
        let total = entryIDs.count + folderIDs.count
        isBusy = true
        defer { isBusy = false }
        do {
            while true {
                let snapshot = manifest
                manifestGeneration += 1
                let generation = manifestGeneration
                guard var deleted = try await manifestWriter.perform(generation: generation, {
                    var value = snapshot
                    if !targetEntryIDs.isEmpty {
                        value = try VaultStore.permanentlyDelete(
                            ids: targetEntryIDs,
                            folderURL: folderURL,
                            key: key,
                            currentManifest: value
                        )
                    }
                    if !targetFolderIDs.isEmpty {
                        value.folders?.removeAll { targetFolderIDs.contains($0.id) }
                        value.deletedFolderIDs = Array(Set(value.deletedFolderIDs ?? []).union(targetFolderIDs))
                        value.updatedAt = Date()
                        value = try VaultStore.saveManifest(value, folderURL: folderURL, key: key)
                    }
                    return value
                }) else { continue }
                manifest = deleted
                statusMessage = "Permanently deleted \(total) item\(total == 1 ? "" : "s")."
                break
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func applyAutomaticNames(to entryIDs: Set<UUID>, destinationFolderID: UUID?) async {
        guard !entryIDs.isEmpty,
              let destinationFolderID,
              currentFolders.first(where: { $0.id == destinationFolderID })?.usesAutomaticNaming == true,
              let folderURL,
              let key else { return }

        var suggestions: [UUID: String] = [:]
        let candidates = manifest.entries.filter { entryIDs.contains($0.id) }
        // Vision and the on-device language model are expensive. Run a small
        // bounded batch concurrently to overlap OCR/classification without
        // allowing a large import to saturate memory and the Neural Engine.
        for start in stride(from: 0, to: candidates.count, by: 3) {
            let batch = Array(candidates[start..<min(start + 3, candidates.count)])
            let results = await withTaskGroup(of: (UUID, String?).self, returning: [(UUID, String?)].self) { group in
                for entry in batch {
                    group.addTask { [weak self] in
                        guard let self,
                              let url = await self.previewURL(for: entry) else { return (entry.id, nil) }
                        let name = await SmartFileNamingService.suggestedName(
                            for: url,
                            contentType: entry.contentType,
                            originalName: entry.originalName
                        )
                        return (entry.id, name)
                    }
                }
                var results: [(UUID, String?)] = []
                for await result in group {
                    results.append(result)
                }
                return results
            }
            for (id, name) in results {
                if let name { suggestions[id] = name }
            }
        }
        guard !suggestions.isEmpty else { return }

        var updated = manifest
        var occupied = Set(updated.entries.filter { !entryIDs.contains($0.id) }.map { $0.originalName.lowercased() })
        for index in updated.entries.indices {
            guard let suggestion = suggestions[updated.entries[index].id] else { continue }
            var candidate = suggestion
            let url = URL(fileURLWithPath: suggestion)
            let ext = url.pathExtension
            let stem = url.deletingPathExtension().lastPathComponent
            var suffix = 2
            while occupied.contains(candidate.lowercased()) {
                candidate = ext.isEmpty ? "\(stem) \(suffix)" : "\(stem) \(suffix).\(ext)"
                suffix += 1
            }
            updated.entries[index].originalName = candidate
            occupied.insert(candidate.lowercased())
        }
        updated.updatedAt = Date()
        do {
            manifest = try await Task.detached(priority: .utility) {
                try VaultStore.saveManifest(updated, folderURL: folderURL, key: key)
            }.value
            statusMessage = "Applied private on-device smart names."
        } catch { errorMessage = error.localizedDescription }
    }

    @discardableResult
    func createFolder(named rawName: String, iconName: String = "folder.fill", isPrivate: Bool = false, pin: String? = nil, isHidden: Bool = false, parentID: UUID? = nil, automaticNaming: Bool = false) -> UUID? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let id = UUID()
        let pinHash = pin.map { folderPINHash($0, folderID: id) }
        mutateManifestAndPersist(syncMessage: localSaveStatus("Folder saved")) { updated in
            var folders = updated.folders ?? []
            folders.append(VaultFolder(id: id, name: name, createdAt: Date(), iconName: iconName, isPrivate: isPrivate, pinHash: pinHash, isHidden: isHidden, parentID: parentID, automaticNamingEnabled: automaticNaming))
            updated.folders = folders
        }
        return id
    }

    func openFolder(_ folder: VaultFolder) { selectedFolderID = folder.id }
    func goHome() { selectedFolderID = nil }
    func markFolderUnlocked(_ folder: VaultFolder) {
        guard folder.privateFolder || folder.requiresPIN, !unlockedFolderIDs.contains(folder.id) else { return }
        unlockedFolderIDs.insert(folder.id)
    }

    /// Selects the Input inbox if it exists. Used by the Shortcuts intent.
    func openInputFolder() {
        guard let input = currentFolders.first(where: {
            $0.parentID == nil && $0.name.caseInsensitiveCompare("Input") == .orderedSame
        }) else {
            goHome()
            return
        }
        // Never auto-navigate into protected content from an automation.
        guard !folderIsInHiddenHierarchy(input), !input.privateFolder else { return }
        selectedFolderID = input.id
    }
    func authenticationRequiredFolder(for destination: VaultFolder) -> VaultFolder? {
        var chain: [VaultFolder] = []
        var current: VaultFolder? = destination
        while let folder = current {
            chain.append(folder)
            current = folder.parentID.flatMap { id in currentFolders.first { $0.id == id } }
        }
        return chain.reversed().first { folder in
            folder.requiresPIN && !unlockedFolderIDs.contains(folder.id)
        }
    }
    func setFavorite(_ favorite: Bool, for entry: VaultEntry, registersUndo: Bool = true) {
        guard let current = manifest.entries.first(where: { $0.id == entry.id }) else { return }
        mutateManifestAndPersist { updated in
            guard let index = updated.entries.firstIndex(where: { $0.id == entry.id }) else { return }
            updated.entries[index].isFavorite = favorite
        }
        statusMessage = favorite ? "Added to Favorites." : "Removed from Favorites."
        if registersUndo { registerUndo(.favoriteEntry(entry.id, current.favorite)) }
    }

    func setFavorite(_ favorite: Bool, for folder: VaultFolder, registersUndo: Bool = true) {
        guard let current = manifest.folders?.first(where: { $0.id == folder.id }) else { return }
        mutateManifestAndPersist { updated in
            guard let index = updated.folders?.firstIndex(where: { $0.id == folder.id }) else { return }
            updated.folders?[index].isFavorite = favorite
        }
        statusMessage = favorite ? "Added manga to Favorites." : "Removed manga from Favorites."
        if registersUndo { registerUndo(.favoriteFolder(folder.id, current.favorite)) }
    }

    func downloadFolder(_ folder: VaultFolder) async {
        let previous = selectedFolderID
        selectedFolderID = folder.id
        await downloadCurrentFolder()
        selectedFolderID = previous
    }

    var compressibleVideoEntries: [VaultEntry] {
        manifest.entries.filter {
            $0.deletedAt == nil
                && (!entryIsInHiddenFolder($0) || $0.folderID == selectedFolderID)
                && ($0.contentType.conforms(to: .movie) || $0.contentType.conforms(to: .video) || $0.kind == .video)
        }
    }

    var compressiblePhotoEntries: [VaultEntry] {
        manifest.entries.filter {
            $0.deletedAt == nil
                && (!entryIsInHiddenFolder($0) || $0.folderID == selectedFolderID)
                && $0.plainByteCount >= LargeMediaCompressionService.photoReviewThreshold
                && ($0.kind == .photo || $0.contentType.conforms(to: .image))
        }
    }

    var compressibleMediaEntries: [VaultEntry] {
        compressibleVideoEntries + compressiblePhotoEntries
    }

    func recompressVideos(ids: Set<UUID>, choice: MediaCompressionChoice) async {
        await recompressMedia(ids: ids, choice: choice)
    }

    func recompressMedia(ids: Set<UUID>, choice: MediaCompressionChoice) async {
        guard choice != .original, !ids.isEmpty else { return }
        let eligibleIDs = Set(compressibleMediaEntries.map(\.id))
        mutateManifestAndPersist { manifest in
            for index in manifest.entries.indices where ids.contains(manifest.entries[index].id) && eligibleIDs.contains(manifest.entries[index].id) {
                guard manifest.entries[index].deletedAt == nil, !manifest.entries[index].ephemeralDuplicate else { continue }
                manifest.entries[index].pendingCompressionChoice = choice
                manifest.entries[index].compressionRetryCount = nil
            }
        }
        resumeDeferredCompression()
        statusMessage = "Media compression queued. You can keep browsing."
    }

    func beginMediaImportBatch() {
        mediaImportBatchCount += 1
        deferredCompressionTask?.cancel()
    }

    func endMediaImportBatch() {
        mediaImportBatchCount = max(0, mediaImportBatchCount - 1)
        if mediaImportBatchCount == 0, manifestPublishPending {
            manifestPublishPending = false
            objectWillChange.send()
        }
        resumeDeferredCompression()
        if mediaImportBatchCount == 0 {
            startBackgroundCloudOffload()
        }
    }

    func resumeDeferredCompression() {
        resumeCompactEncoding()
        guard deferredCompressionTask == nil, mediaImportBatchCount == 0,
              isUnlocked, !requiresSessionAuthentication, !isHiddenFolderSelected,
              canRunLibraryWork,
              manifest.entries.contains(where: { $0.pendingCompressionChoice != nil && $0.deletedAt == nil && !$0.ephemeralDuplicate }) else { return }
        deferredCompressionTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.drainDeferredCompression()
            let wasCancelled = Task.isCancelled
            self.deferredCompressionTask = nil
            self.endDeferredCompressionBackgroundTask()
            if wasCancelled { self.resumeDeferredCompression() }
        }
    }

    private func beginDeferredCompressionBackgroundTaskIfNeeded() {
        guard deferredCompressionTask != nil,
              deferredCompressionBackgroundTask == .invalid else { return }
        deferredCompressionBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Finish media compression") { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.deferredCompressionTask?.cancel()
                self.endDeferredCompressionBackgroundTask()
            }
        }
    }

    private func endDeferredCompressionBackgroundTask() {
        guard deferredCompressionBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(deferredCompressionBackgroundTask)
        deferredCompressionBackgroundTask = .invalid
    }

    private func drainDeferredCompression() async {
        var attempted = Set<UUID>()
        while !Task.isCancelled, mediaImportBatchCount == 0, isUnlocked, !requiresSessionAuthentication,
              !isHiddenFolderSelected,
              canRunLibraryWork,
              let folderURL, let key,
              let entry = nextSmallestQueuedEntry(excluding: attempted, where: {
                  $0.pendingCompressionChoice != nil && $0.deletedAt == nil && !$0.ephemeralDuplicate
              }), let choice = entry.pendingCompressionChoice {
            attempted.insert(entry.id)
            if (entry.compressionRetryCount ?? 0) >= Self.maxDeferredCompressionAttempts {
                mutateManifestAndPersist { manifest in
                    guard let index = manifest.entries.firstIndex(where: { $0.id == entry.id }) else { return }
                    manifest.entries[index].pendingCompressionChoice = nil
                    manifest.entries[index].compressionRetryCount = nil
                }
                entryTransferState.fail(
                    "Could not compress \(entry.originalName)",
                    error: CompressionBlockedError(
                        originalName: entry.originalName,
                        choice: choice
                    )
                )
                continue
            }
            let remainingUnattempted = manifest.entries.filter {
                $0.pendingCompressionChoice != nil && $0.deletedAt == nil && !$0.ephemeralDuplicate && !attempted.contains($0.id)
            }.count
            let batchTotal = attempted.count + remainingUnattempted
            let currentItemIndex = attempted.count

            let operationID = entryTransferState.log(
                "Compressing \(entry.originalName)",
                detail: "\(choice.title) • \(compressionKindLabel(for: entry)) \(currentItemIndex) of \(batchTotal)",
                progress: 0,
                currentItemName: entry.originalName,
                systemImage: compressionSystemImage(for: entry),
                batchTotal: batchTotal,
                cancellation: { [weak self] in self?.cancelDeferredCompression(entryID: entry.id) }
            )
            let itemTask = Task(priority: .utility) { [weak self] in
                guard let self else { return }
                await self.performDeferredCompression(
                    entry: entry,
                    choice: choice,
                    folderURL: folderURL,
                    key: key,
                    operationID: operationID
                )
            }
            deferredCompressionItemTasks[entry.id] = itemTask
            await withTaskCancellationHandler {
                await itemTask.value
            } onCancel: {
                itemTask.cancel()
            }
            deferredCompressionItemTasks[entry.id] = nil
        }
    }

    private func compressionKindLabel(for entry: VaultEntry) -> String {
        if entry.isSocialPostArchive { return "Post" }
        return entry.kind == .photo || entry.contentType.conforms(to: .image) ? "Photo" : "Video"
    }

    private func compressionSystemImage(for entry: VaultEntry) -> String {
        if entry.isSocialPostArchive { return "text.below.photo.fill" }
        return entry.kind == .photo || entry.contentType.conforms(to: .image) ? "photo.fill" : "video.fill"
    }

    /// Cancels one queued compression and reverts it: the entry keeps its
    /// original file and leaves the compression queue instead of being retried
    /// on the next drain pass.
    private func cancelDeferredCompression(entryID: UUID) {
        deferredCompressionItemTasks[entryID]?.cancel()
        mutateManifestAndPersist { manifest in
            guard let index = manifest.entries.firstIndex(where: { $0.id == entryID }) else { return }
            manifest.entries[index].pendingCompressionChoice = nil
            manifest.entries[index].compressionRetryCount = nil
        }
    }

    func cancelAllDeferredCompression() {
        deferredCompressionTask?.cancel()
        deferredCompressionTask = nil
        endDeferredCompressionBackgroundTask()
        for (_, task) in deferredCompressionItemTasks { task.cancel() }
        deferredCompressionItemTasks.removeAll()
        mutateManifestAndPersist { manifest in
            for index in manifest.entries.indices {
                guard manifest.entries[index].pendingCompressionChoice != nil else { continue }
                manifest.entries[index].pendingCompressionChoice = nil
                manifest.entries[index].compressionRetryCount = nil
            }
        }
    }

    // MARK: - Storage optimization

    private func isMediaOptimizationCandidate(_ entry: VaultEntry) -> Bool {
        guard entry.deletedAt == nil, !entry.ephemeralDuplicate,
              entry.storageOptimizationVersion == nil, entry.pendingCompressionChoice == nil,
              !entryIsInHiddenFolder(entry) else { return false }
        let type = entry.contentType
        if entry.isSocialPostArchive {
            return entry.plainByteCount >= VaultStorageOptimization.minimumArchiveByteCount
        }
        if entry.kind == .video || type.conforms(to: .movie) || type.conforms(to: .video) {
            return entry.plainByteCount >= VaultStorageOptimization.minimumVideoByteCount
        }
        if entry.kind == .photo || type.conforms(to: .image) {
            return !type.conforms(to: .gif) && entry.plainByteCount >= VaultStorageOptimization.minimumPhotoByteCount
        }
        return false
    }

    private func isCompactEncodingCandidate(_ entry: VaultEntry) -> Bool {
        entry.deletedAt == nil && !entry.ephemeralDuplicate
            && entry.storageOptimizationVersion == nil && entry.pendingCompressionChoice == nil
            && !entryIsInHiddenFolder(entry)
            && entry.kind != .photo && entry.kind != .video
            && entry.plainByteCount >= VaultStorageOptimization.minimumDocumentByteCount
            && !VaultStorageOptimization.isPrecompressed(entry.contentType)
    }

    var storageOptimizationCandidateCount: Int {
        manifest.entries.reduce(0) { count, entry in
            count + (isMediaOptimizationCandidate(entry) || isCompactEncodingCandidate(entry) ? 1 : 0)
        }
    }

    /// Queues every not-yet-optimized photo and video through the deferred
    /// compression pipeline and re-encodes documents with compact encoding.
    /// Both passes persist their progress and resume after relaunch.
    func optimizeExistingStorage() {
        guard isUnlocked, VaultStorageOptimization.isEnabled() else { return }
        let queued = queueLibraryOptimization()
        resumeDeferredCompression()
        statusMessage = queued > 0
            ? "Optimizing \(queued) photos and videos. You can keep browsing."
            : "Optimizing documents. You can keep browsing."
    }

    /// Marks every not-yet-optimized photo, video, and post for re-encoding and
    /// arms the document pass. The queue lives in the manifest, so it survives
    /// relaunches and background runs.
    @discardableResult
    private func queueLibraryOptimization() -> Int {
        let choice = VaultStorageOptimization.mediaQuality()
        var queued = 0
        mutateManifestAndPersist { manifest in
            for index in manifest.entries.indices where isMediaOptimizationCandidate(manifest.entries[index]) {
                manifest.entries[index].pendingCompressionChoice = choice
                manifest.entries[index].compressionRetryCount = nil
                queued += 1
            }
        }
        UserDefaults.standard.set(true, forKey: VaultStorageOptimization.libraryPassPendingDefaultsKey)
        return queued
    }

    /// Picks the smallest queued entry not yet attempted in this pass, so quick
    /// wins land first and large videos wait their turn.
    private func nextSmallestQueuedEntry(excluding attempted: Set<UUID>, where isQueued: (VaultEntry) -> Bool) -> VaultEntry? {
        var next: VaultEntry?
        for entry in manifest.entries where !attempted.contains(entry.id) && isQueued(entry) {
            if next == nil || entry.plainByteCount < next!.plainByteCount {
                next = entry
            }
        }
        return next
    }

    private func resumeCompactEncoding() {
        guard compactEncodingTask == nil,
              UserDefaults.standard.bool(forKey: VaultStorageOptimization.libraryPassPendingDefaultsKey),
              VaultStorageOptimization.isEnabled(),
              isUnlocked, !requiresSessionAuthentication, !isHiddenFolderSelected,
              canRunLibraryWork else { return }
        compactEncodingTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.drainCompactEncoding()
            self.compactEncodingTask = nil
        }
    }

    private func drainCompactEncoding() async {
        let total = manifest.entries.filter(isCompactEncodingCandidate).count
        guard total > 0 else {
            UserDefaults.standard.removeObject(forKey: VaultStorageOptimization.libraryPassPendingDefaultsKey)
            return
        }
        let operationID = entryTransferState.log(
            "Compacting documents",
            detail: "0 of \(total)",
            progress: 0,
            systemImage: "doc.zipper",
            batchTotal: total,
            cancellation: { [weak self] in self?.compactEncodingTask?.cancel() }
        )
        var attempted = Set<UUID>()
        var savedBytes: Int64 = 0
        let workingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextCompressionInput", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workingDirectory) }

        while !Task.isCancelled, isUnlocked, !requiresSessionAuthentication, !isHiddenFolderSelected,
              VaultStorageOptimization.isEnabled(),
              canRunLibraryWork,
              let folderURL, let key,
              let entry = nextSmallestQueuedEntry(excluding: attempted, where: { isCompactEncodingCandidate($0) }) {
            attempted.insert(entry.id)
            entryTransferState.update(
                operationID,
                detail: "\(attempted.count) of \(total)",
                progress: Double(attempted.count - 1) / Double(total),
                currentItemName: entry.originalName
            )
            do {
                var isAvailable = await Task.detached(priority: .utility) {
                    VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL)
                }.value
                if !isAvailable, cloudFolderURL != nil {
                    isAvailable = await downloadEntry(entry)
                }
                try Task.checkCancellation()
                guard isAvailable else { continue }
                let prepared = try await Task.detached(priority: .utility) {
                    try VaultStore.reencodedEntryBlob(entry, folderURL: folderURL, key: key, workingDirectory: workingDirectory)
                }.value
                try? FileManager.default.removeItem(at: workingDirectory)
                try Task.checkCancellation()
                if prepared.encryptedByteCount < entry.encryptedByteCount * 97 / 100 {
                    if try await commitDeferredCompression(prepared, original: entry, folderURL: folderURL, key: key) {
                        savedBytes += entry.encryptedByteCount - prepared.encryptedByteCount
                    }
                } else {
                    VaultStore.discardUnreferencedReplacement(prepared, folderURL: folderURL, manifest: manifest)
                    mutateManifestAndPersist { manifest in
                        guard let index = manifest.entries.firstIndex(where: { $0.id == entry.id }) else { return }
                        manifest.entries[index].storageOptimizationVersion = VaultStorageOptimization.currentVersion
                    }
                }
            } catch {
                if Task.isCancelled { break }
            }
        }

        let saved = ByteCountFormatter.string(fromByteCount: savedBytes, countStyle: .file)
        if manifest.entries.contains(where: isCompactEncodingCandidate), Task.isCancelled || !isUnlocked
            || !canRunLibraryWork || !VaultStorageOptimization.isEnabled() {
            entryTransferState.complete(operationID, label: "Compacting paused", detail: "Saved \(saved) so far; resumes when Context is open")
        } else {
            UserDefaults.standard.removeObject(forKey: VaultStorageOptimization.libraryPassPendingDefaultsKey)
            entryTransferState.complete(operationID, label: "Compacted documents", detail: "Saved \(saved)")
        }
    }

    private func pauseAutomaticWorkForHiddenBrowsing() {
        deferredCompressionTask?.cancel()
        compactEncodingTask?.cancel()
        deferredCompressionItemTasks.values.forEach { $0.cancel() }
        linkMetadataTasks.values.forEach { $0.cancel() }
        autoDownloadTasks.values.forEach { $0.cancel() }
        hiddenBrowsingSweepTask?.cancel()
        hiddenBrowsingSweepTask = nil
        guard activeFolderHydrationTasks.isEmpty, let cloudRoot = cloudFolderURL else { return }
        let allEntries = manifest.entries
        let hiddenFolderIDs = hiddenHierarchyFolderIDs
        // One tracked sweep per visit. Untracked sweeps from earlier switches
        // kept running with a stale idea of the folder on screen, evicting the
        // originals that the folder now open needed for its thumbnails.
        hiddenBrowsingSweepTask = Task { [weak self] in
            // Rapid hops between hidden folders coalesce into a single sweep.
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            let candidates = await Task.detached(priority: .utility) {
                allEntries.filter { entry in
                    entry.folderID.map(hiddenFolderIDs.contains) == true
                }
            }.value
            var offset = 0
            while offset < candidates.count {
                guard !Task.isCancelled, let self, self.isHiddenFolderSelected,
                      self.activeFolderHydrationTasks.isEmpty else { return }
                // Demand is re-read for every chunk so a body the open folder
                // or an explicit download needs is never evicted.
                let browsedFolderIDs = self.selectedFolderID
                    .flatMap { self.foldersByID[$0] }
                    .map(self.folderDescendantIDs(of:)) ?? []
                let explicitEntryIDs = Set(self.activeEntryHydrationTasks.keys)
                let chunk = candidates[offset..<min(offset + 64, candidates.count)].filter { entry in
                    !explicitEntryIDs.contains(entry.id)
                        && entry.folderID.map(browsedFolderIDs.contains) != true
                }
                offset += 64
                guard !chunk.isEmpty else { continue }
                try? await VaultSyncService.onFileProviderQueue {
                    VaultSyncService.cancelCloudDownloads(for: chunk, cloudRoot: cloudRoot)
                }
            }
        }
    }

    private func performDeferredCompression(
        entry: VaultEntry,
        choice: MediaCompressionChoice,
        folderURL: URL,
        key: SymmetricKey,
        operationID: UUID
    ) async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextCompressionInput", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            var isAvailable = await Task.detached(priority: .utility) {
                VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL)
            }.value
            if !isAvailable, cloudFolderURL != nil {
                isAvailable = await downloadEntry(entry, allowsHiddenEntry: true)
            }
            try Task.checkCancellation()
            guard isAvailable else {
                recordFailedCompressionAttempt(entry, choice: choice)
                entryTransferState.complete(operationID, label: "Compression deferred", detail: "Waiting for a local copy of \(entry.originalName)")
                return
            }
            let source = try await Task.detached(priority: .utility) {
                try VaultStore.decryptedPreviewURL(for: entry, folderURL: folderURL, key: key, workingDirectory: directory)
            }.value
            entryTransferState.update(operationID, previewURL: source)
            try Task.checkCancellation()
            let result: MediaCompressionResult
            if entry.isSocialPostArchive {
                result = try await SocialPostArchiveService.reencodedArchiveResult(
                    sourceURL: source,
                    choice: choice,
                    onProgress: operationProgressHandler(for: operationID)
                )
            } else {
                result = try await LargeMediaCompressionService.compressedURL(
                    for: LargeMediaCandidate(url: source, byteCount: entry.plainByteCount),
                    choice: choice,
                    onProgress: operationProgressHandler(for: operationID)
                )
            }
            defer { LargeMediaCompressionService.cleanup(result) }
            try Task.checkCancellation()
            var prepared = entry
            if result.usesCompressedFile {
                let snapshot = VaultManifest(version: manifest.version, updatedAt: Date(), entries: [entry], folders: [])
                let staged = try await Task.detached(priority: .utility) {
                    try VaultStore.replaceEntryFile(entry, with: result.url, folderURL: folderURL, key: key, currentManifest: snapshot, persistManifest: false)
                }.value
                guard let replacement = staged.entries.first else { return }
                prepared = replacement
            }
            let didCommit = try await commitDeferredCompression(prepared, original: entry, folderURL: folderURL, key: key)
            if didCommit {
                clearFailedCompressionAttempt(entry)
                let retainedDetail = switch result.retentionReason {
                case .missingAudio:
                    "Original retained because the encoded copy lost its audio track"
                case .outputNotSmaller:
                    "Original retained because the encoded copy was not smaller"
                case .alreadyOptimized:
                    "Already stored efficiently"
                case .requestedOriginal, .none:
                    "Original retained"
                }
                entryTransferState.complete(operationID, label: result.usesCompressedFile ? "Compressed \(entry.originalName)" : "Kept \(entry.originalName)", detail: result.usesCompressedFile ? "Saved \(ByteCountFormatter.string(fromByteCount: result.bytesSaved, countStyle: .file))" : retainedDetail)
            } else {
                recordFailedCompressionAttempt(entry, choice: choice)
                entryTransferState.complete(operationID, label: "Compression deferred", detail: "Original retained")
            }
        } catch {
            if Task.isCancelled {
                entryTransferState.complete(operationID, label: "Compression paused", detail: "Original retained; resumes when Context is open")
                return
            }
            recordFailedCompressionAttempt(entry, choice: choice)
            entryTransferState.fail(operationID, error: error)
        }
    }

    private static let maxDeferredCompressionAttempts = 3

    /// Persist a consecutive-failure tally so an entry that cannot be
    /// materialized or re-encoded stops being re-tried on every launch.
    private func recordFailedCompressionAttempt(
        _ entry: VaultEntry,
        choice: MediaCompressionChoice
    ) {
        mutateManifestAndPersist { manifest in
            guard let index = manifest.entries.firstIndex(where: {
                $0.id == entry.id && $0.pendingCompressionChoice != nil
            }) else { return }
            manifest.entries[index].compressionRetryCount = (manifest.entries[index].compressionRetryCount ?? 0) + 1
        }
    }

    private func clearFailedCompressionAttempt(_ entry: VaultEntry) {
        mutateManifestAndPersist { manifest in
            guard let index = manifest.entries.firstIndex(where: { $0.id == entry.id }) else { return }
            manifest.entries[index].compressionRetryCount = nil
        }
    }

    private struct CompressionBlockedError: LocalizedError {
        let originalName: String
        let choice: MediaCompressionChoice

        var errorDescription: String? {
            "\(originalName) could not be compressed to \(choice.title). The original is kept; try again after the file is fully downloaded."
        }
    }

    private func commitDeferredCompression(_ prepared: VaultEntry, original: VaultEntry, folderURL: URL, key: SymmetricKey) async throws -> Bool {
        await importGate.acquire()
        defer { Task { await importGate.release() } }
        guard !Task.isCancelled, self.folderURL == folderURL, isUnlocked,
              let index = manifest.entries.firstIndex(where: { $0.id == original.id }),
              manifest.entries[index].deletedAt == nil,
              manifest.entries[index].blobName == original.blobName,
              manifest.entries[index].pendingCompressionChoice == original.pendingCompressionChoice else {
            if prepared.blobName != original.blobName {
                VaultStore.discardUnreferencedReplacement(prepared, folderURL: folderURL, manifest: manifest)
            }
            return false
        }
        deferredManifestSaveTask?.cancel()
        manifest.entries[index] = VaultStore.applyingCompressedFile(prepared, to: manifest.entries[index])
        manifest.entries[index].storageOptimizationVersion = VaultStorageOptimization.currentVersion
        do {
            while self.folderURL == folderURL, isUnlocked {
                manifest.updatedAt = Date()
                manifestGeneration += 1
                let generation = manifestGeneration
                let snapshot = manifest
                let saved = try await manifestWriter.save(snapshot, generation: generation, folderURL: folderURL, key: key)
                guard self.folderURL == folderURL, isUnlocked else { return false }
                guard generation == manifestGeneration, let saved else { continue }
                manifest = saved
                if prepared.blobName != original.blobName {
                    VaultStore.discardUnreferencedReplacement(original, folderURL: folderURL, manifest: saved)
                    if let cached = previewCache.removeValue(forKey: original.id) { try? FileManager.default.removeItem(at: cached) }
                    if let cached = thumbnailCache.removeValue(forKey: original.id) { try? FileManager.default.removeItem(at: cached) }
                    scheduleEntryUploadMonitoring([original.id])
                }
                return true
            }
            return false
        } catch {
            if self.folderURL == folderURL, isUnlocked,
               let currentIndex = manifest.entries.firstIndex(where: { $0.id == original.id && $0.blobName == prepared.blobName }) {
                manifest.entries[currentIndex] = VaultStore.applyingCompressedFile(original, to: manifest.entries[currentIndex])
                manifest.entries[currentIndex].pendingCompressionChoice = original.pendingCompressionChoice
                manifest.entries[currentIndex].storageOptimizationVersion = original.storageOptimizationVersion
            }
            throw error
        }
    }
    func goUpFolder() {
        guard let selectedFolderID,
              let folder = foldersByID[selectedFolderID] else {
            self.selectedFolderID = nil
            return
        }
        self.selectedFolderID = folder.parentID
    }

    func folderPINIsValid(_ pin: String, for folder: VaultFolder) -> Bool {
        guard let expected = folder.pinHash else { return true }
        return folderPINHash(pin, folderID: folder.id) == expected
    }

    /// True when the entry lives in a hidden, private, or PIN-protected folder, so a
    /// viewer showing it must not survive leaving the app.
    func entryIsInProtectedFolder(_ entry: VaultEntry) -> Bool {
        guard let folderID = entry.folderID else { return false }
        if concealedHierarchyFolderIDs.contains(folderID) || hiddenHierarchyFolderIDs.contains(folderID) { return true }
        var current = foldersByID[folderID]
        var visited = Set<UUID>()
        while let folder = current, visited.insert(folder.id).inserted {
            if folder.requiresPIN || folder.privateFolder || folder.hiddenFolder { return true }
            current = folder.parentID.flatMap { foldersByID[$0] }
        }
        return false
    }

    func entryIsInHiddenFolder(_ entry: VaultEntry) -> Bool {
        entry.folderID.map(hiddenHierarchyFolderIDs.contains) == true
    }

    func folderIsInHiddenHierarchy(_ folder: VaultFolder) -> Bool {
        hiddenHierarchyFolderIDs.contains(folder.id)
    }

    func entryCanAppearInAggregate(_ entry: VaultEntry) -> Bool {
        entry.folderID.map(aggregateVisibleFolderIDs.contains) ?? true
    }

    func folderCanAppearInAggregate(_ folder: VaultFolder) -> Bool {
        aggregateVisibleFolderIDs.contains(folder.id)
    }

    /// Active, non-duplicate favorites from the library index.
    var indexedFavoriteEntries: [VaultEntry] { activeFavoriteEntries }

    /// Active links directly inside a folder (nil is the library root).
    func indexedLinkEntries(inFolder folderID: UUID?) -> [VaultEntry] {
        activeLinkEntriesByFolderID[folderID] ?? []
    }

    func favoriteScopeFolderIDs(for folderID: UUID) -> Set<UUID> {
        VaultFolderDisplayEntries.favoriteScopeFolderIDs(
            for: folderID,
            childFolderIDsByParent: childFolderIDsByParent,
            aggregateVisibleFolderIDs: aggregateVisibleFolderIDs)
    }

    private func migrateMangaLibraryIfNeeded() {
        guard let vaultID = config?.vaultId, folderURL != nil, key != nil else { return }
        let migrationKey = "storage.mangaLibraryMigration.v2.\(vaultID.uuidString)"
        guard !UserDefaults.standard.bool(forKey: migrationKey) else { return }
        defer { UserDefaults.standard.set(true, forKey: migrationKey) }
        let comics = manifest.entries.filter {
            $0.kind == .comic && $0.deletedAt == nil && !$0.ephemeralDuplicate && !entryIsInHiddenFolder($0)
        }
        guard !comics.isEmpty else { return }
        var folders = manifest.folders ?? []
        let mangaID: UUID
        var changed = false
        if let existing = folders.first(where: { $0.parentID == nil && $0.name.caseInsensitiveCompare("Manga") == .orderedSame }) {
            mangaID = existing.id
        } else {
            let manga = VaultFolder(id: UUID(), name: "Manga", createdAt: Date(), iconName: "books.vertical.fill")
            folders.insert(manga, at: 0)
            mangaID = manga.id
            changed = true
        }
        let comicsByFolder = Dictionary(grouping: comics.compactMap { entry in
            entry.folderID.map { ($0, entry) }
        }, by: { $0.0 }).mapValues { $0.map(\.1) }
        let folderIndices = Dictionary(uniqueKeysWithValues: folders.indices.map { (folders[$0].id, $0) })
        let entryIndices = Dictionary(uniqueKeysWithValues: manifest.entries.indices.map { (manifest.entries[$0].id, $0) })
        for (folderID, entries) in comicsByFolder {
            guard let folderIndex = folderIndices[folderID] else { continue }
            let series = BookArchiveService.normalizedSeriesTitle(entries.compactMap(\.bookSeries).first ?? folders[folderIndex].name)
            if folders[folderIndex].name != series || folders[folderIndex].parentID != mangaID {
                folders[folderIndex].name = series
                folders[folderIndex].parentID = mangaID
                changed = true
            }
            let ordered = entries.sorted { ($0.bookChapter ?? $0.bookVolume ?? .greatestFiniteMagnitude) < ($1.bookChapter ?? $1.bookVolume ?? .greatestFiniteMagnitude) }
            for (position, entry) in ordered.enumerated() {
                guard let index = entryIndices[entry.id] else { continue }
                let number = entry.bookChapter ?? entry.bookVolume ?? Double(position + 1)
                let formatted = number.rounded() == number ? String(Int(number)) : String(number)
                let title = entry.bookChapter != nil ? "Chapter \(formatted)" : "Volume \(formatted)"
                if manifest.entries[index].originalName != title || manifest.entries[index].bookSeries != series {
                    manifest.entries[index].originalName = title
                    manifest.entries[index].bookSeries = series
                    changed = true
                }
            }
        }
        guard changed else { return }
        manifest.folders = folders
        manifest.updatedAt = Date()
        persistCurrentManifestInBackground()
    }

    private func migrateBooksLibraryIfNeeded() {
        guard let vaultID = config?.vaultId, folderURL != nil, key != nil else { return }
        let migrationKey = "storage.booksLibraryMigration.v2.\(vaultID.uuidString)"
        guard !UserDefaults.standard.bool(forKey: migrationKey) else { return }
        defer { UserDefaults.standard.set(true, forKey: migrationKey) }
        let readingIndices = manifest.entries.indices.filter {
            let entry = manifest.entries[$0]
            return entry.deletedAt == nil && !entry.ephemeralDuplicate && isBookEntry(entry) && !entryIsInHiddenFolder(entry)
        }
        guard !readingIndices.isEmpty else { return }
        var folders = manifest.folders ?? []
        let booksID: UUID
        if let existing = folders.first(where: { $0.parentID == nil && $0.name.caseInsensitiveCompare("Books") == .orderedSame }) {
            booksID = existing.id
        } else {
            let books = VaultFolder(id: UUID(), name: "Books", createdAt: Date(), iconName: "books.vertical.fill")
            folders.insert(books, at: 0)
            booksID = books.id
        }
        var changed = manifest.folders?.contains(where: { $0.id == booksID }) != true
        for index in readingIndices where manifest.entries[index].folderID != booksID {
            manifest.entries[index].folderID = booksID
            changed = true
        }
        guard changed else { return }
        manifest.folders = folders
        manifest.updatedAt = Date()
        persistCurrentManifestInBackground()
    }

    private func routeNewReadingEntriesToBooks(previousIDs: Set<UUID>) {
        let newReading = manifest.entries.filter {
            !previousIDs.contains($0.id) && isBookEntry($0)
        }
        guard !newReading.isEmpty else { return }
        migrateBooksLibraryIfNeeded()
    }

    /// Markdown files imported before they were treated as notes are stored as
    /// documents with a filename title; give them the note kind and a heading title.
    private func migrateMarkdownFilesToNotesIfNeeded() async {
        guard let folderURL, let key else { return }
        let pending = manifest.entries.filter { $0.deletedAt == nil && $0.isMarkdownFile && ($0.kind != .note || $0.linkTitle == nil) }
        guard !pending.isEmpty else { return }
        let summaries = await Task.detached(priority: .utility) { () -> [UUID: (title: String?, preview: String?)] in
            var result: [UUID: (title: String?, preview: String?)] = [:]
            for entry in pending where VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL) {
                guard let url = try? VaultStore.decryptedPreviewURL(for: entry, folderURL: folderURL, key: key) else { continue }
                if let data = try? Data(contentsOf: url) {
                    result[entry.id] = VaultNoteService.markdownSummary(String(decoding: data.prefix(64 * 1024), as: UTF8.self))
                }
                try? FileManager.default.removeItem(at: url)
            }
            return result
        }.value
        guard isUnlocked else { return }
        mutateManifestAndPersist(syncMessage: "Updated Markdown notes") { manifest in
            for index in manifest.entries.indices where manifest.entries[index].isMarkdownFile && manifest.entries[index].deletedAt == nil {
                manifest.entries[index].kind = .note
                if let summary = summaries[manifest.entries[index].id] {
                    if manifest.entries[index].linkTitle == nil { manifest.entries[index].linkTitle = summary.title }
                    if manifest.entries[index].linkSubtitle == nil { manifest.entries[index].linkSubtitle = summary.preview }
                }
            }
        }
    }

    private func migrateSystemLibraryVisibilityIfNeeded() {
        guard let vaultID = config?.vaultId, folderURL != nil, key != nil else { return }
        let defaultsKey = "storage.systemLibraryVisibilityMigration.\(vaultID.uuidString)"
        guard !UserDefaults.standard.bool(forKey: defaultsKey) else { return }
        var folders = manifest.folders ?? []
        let mangaRootID = folders.first(where: {
            $0.parentID == nil && $0.name.caseInsensitiveCompare("Manga") == .orderedSame
        })?.id
        var changed = false
        for index in folders.indices {
            let isBooks = folders[index].parentID == nil
                && folders[index].name.caseInsensitiveCompare("Books") == .orderedSame
            let isMangaSeries = mangaRootID != nil && folders[index].parentID == mangaRootID
            if (isBooks || isMangaSeries), folders[index].privateFolder,
               !folders[index].requiresPIN, !folders[index].hiddenFolder {
                folders[index].isPrivate = nil
                changed = true
            }
        }
        if changed {
            manifest.folders = folders
            manifest.updatedAt = Date()
            persistCurrentManifestInBackground()
        }
        UserDefaults.standard.set(true, forKey: defaultsKey)
    }

    private func isBookEntry(_ entry: VaultEntry) -> Bool {
        guard entry.kind != .comic else { return false }
        if entry.kind == .ebook || entry.contentType.conforms(to: .pdf) { return true }
        let ext = URL(fileURLWithPath: entry.originalName).pathExtension.lowercased()
        return ["epub", "pdf", "mobi", "azw", "azw3", "fb2"].contains(ext)
            || entry.contentTypeIdentifier.lowercased().contains("epub")
    }

    func organizeInputBySource() async {
        await importGate.acquire()
        defer { Task { await importGate.release() } }
        guard let folderURL, let key else { return }
        guard let result = VaultInputOrganizer.organize(manifest) else {
            statusMessage = "Input is not available."
            return
        }
        guard result.movedCount > 0 else {
            statusMessage = result.unclassifiedCount > 0
                ? "Input has no items with recognizable source information yet."
                : "Input is already organized by source."
            return
        }

        let operationID = entryTransferState.log(
            "Organizing Input by source",
            detail: "Creating source folders and moving classified items"
        )
        isBusy = true
        defer { isBusy = false }
        manifestGeneration += 1
        let generation = manifestGeneration
        do {
            guard let saved = try await manifestWriter.save(
                result.manifest,
                generation: generation,
                folderURL: folderURL,
                key: key
            ) else { return }
            manifest = saved
            registerUndo(.move(result.previousDestinations))
            scheduleICloudUploadMonitoring()
            entryTransferState.complete(
                operationID,
                label: "Input organized",
                detail: "Moved \(result.movedCount) item\(result.movedCount == 1 ? "" : "s") into source folders"
            )
            let skipped = result.unclassifiedCount > 0
                ? " • Left \(result.unclassifiedCount) unclassified item\(result.unclassifiedCount == 1 ? "" : "s") in Input"
                : ""
            statusMessage = "Organized \(result.movedCount) Input item\(result.movedCount == 1 ? "" : "s") by source\(skipped)."
        } catch {
            entryTransferState.fail(operationID, error: error)
            errorMessage = "Input could not be organized: \(error.localizedDescription)"
        }
    }

    func changeFolderIcon(_ folder: VaultFolder, to iconName: String) {
        mutateManifestAndPersist(syncMessage: localSaveStatus("Folder updated")) { updated in
            guard var folders = updated.folders,
                  let index = folders.firstIndex(where: { $0.id == folder.id }) else { return }
            folders[index].iconName = iconName
            updated.folders = folders
        }
    }

    func updateFolder(_ folder: VaultFolder, name rawName: String, iconName: String, isPrivate: Bool, requiresPIN: Bool, pin: String?, isHidden: Bool, automaticNaming: Bool) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let replacementPINHash = pin.flatMap { $0.isEmpty ? nil : folderPINHash($0, folderID: folder.id) }
        mutateManifestAndPersist(syncMessage: localSaveStatus("Folder updated")) { updated in
            var folders = updated.folders ?? []
            guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { return }
            folders[index].name = name
            folders[index].iconName = iconName
            folders[index].isPrivate = isPrivate
            folders[index].isHidden = isHidden
            folders[index].automaticNamingEnabled = automaticNaming
            if requiresPIN {
                if let replacementPINHash { folders[index].pinHash = replacementPINHash }
            } else {
                folders[index].pinHash = nil
            }
            updated.folders = folders
        }
    }

    func folderDescendantIDs(of folder: VaultFolder) -> Set<UUID> {
        var result: Set<UUID> = [folder.id]
        var frontier = [folder.id]
        while let parentID = frontier.popLast() {
            for childID in childFolderIDsByParent[parentID, default: []] where result.insert(childID).inserted {
                frontier.append(childID)
            }
        }
        return result
    }

    /// Persists a user-defined pill order.
    ///
    /// `orderedIDs` is the complete desired order for one sibling level. The
    /// caller is responsible for keeping folders the user can't currently see
    /// (hidden folders while Show Hidden Folders is off) pinned at their
    /// existing positions, so a reorder never silently reshuffles them.
    func reorderFolders(orderedIDs: [UUID]) {
        guard !orderedIDs.isEmpty else { return }
        mutateManifestAndPersist(syncMessage: localSaveStatus("Folder order updated")) { updated in
            var folders = updated.folders ?? []
            for (position, id) in orderedIDs.enumerated() {
                guard let index = folders.firstIndex(where: { $0.id == id }) else { continue }
                folders[index].sortIndex = position
            }
            updated.folders = folders
        }
    }

    func canMoveFolder(_ folder: VaultFolder, into destination: VaultFolder) -> Bool {
        !folderDescendantIDs(of: folder).contains(destination.id)
    }

    func moveFolder(_ folder: VaultFolder, to parentID: UUID?) {
        if let parentID,
           folderDescendantIDs(of: folder).contains(parentID) {
            errorMessage = "A folder can’t be moved inside itself or one of its subfolders."
            return
        }
        mutateManifestAndPersist(syncMessage: localSaveStatus("Folder moved")) { updated in
            var folders = updated.folders ?? []
            guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { return }
            folders[index].parentID = parentID
            updated.folders = folders
        }
    }

    /// Descendant IDs computed over the raw manifest rather than the live
    /// display index, which excludes trashed folders. Trash operations need
    /// to walk an already-trashed subtree, so they can't use
    /// `folderDescendantIDs(of:)`.
    private func rawFolderDescendantIDs(of rootIDs: Set<UUID>) -> Set<UUID> {
        var childIDsByParent: [UUID: [UUID]] = [:]
        for folder in manifest.folders ?? [] {
            guard let parentID = folder.parentID else { continue }
            childIDsByParent[parentID, default: []].append(folder.id)
        }
        var result = rootIDs
        var frontier = Array(rootIDs)
        while let parentID = frontier.popLast() {
            for childID in childIDsByParent[parentID, default: []] where result.insert(childID).inserted {
                frontier.append(childID)
            }
        }
        return result
    }

    private func folderPINHash(_ pin: String, folderID: UUID) -> String {
        let digest = SHA256.hash(data: Data("folder:\(folderID.uuidString):\(pin)".utf8))
        return Data(digest).base64EncodedString()
    }

    func move(_ entry: VaultEntry, to folderID: UUID?) {
        moveEntries(ids: [entry.id], to: folderID)
    }

    func hideEntry(_ entry: VaultEntry) {
        hideEntries(ids: [entry.id])
    }

    func unhideEntry(_ entry: VaultEntry) {
        unhideEntries(ids: [entry.id])
    }

    func hideEntries(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        Task { await hideEntries(ids: ids) }
    }

    func unhideEntries(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        Task {
            for id in ids {
                await unhideEntry(id: id)
            }
        }
    }

    private func hideEntries(ids: Set<UUID>) async {
        await importGate.acquire()
        defer { Task { await importGate.release() } }
        guard let folderURL, let key,
              let prepared = VaultHiddenEntryOrganizer.prepareHide(entryIDs: ids, in: manifest) else { return }
        manifestGeneration += 1
        let generation = manifestGeneration
        do {
            guard let saved = try await manifestWriter.perform(generation: generation, {
                try VaultStore.promoteEphemeralDuplicates(
                    ids: prepared.entryIDs,
                    destinationFolderID: prepared.hiddenFolderID,
                    folderURL: folderURL,
                    key: key,
                    currentManifest: prepared.manifest
                )
            }) else { return }
            manifest = saved
            let count = prepared.entryIDs.count
            statusMessage = "Hidden \(count) item\(count == 1 ? "" : "s"). Use Show Hidden Folders to view \(count == 1 ? "it" : "them")."
            syncStatus = localSaveStatus("Hidden \(count) item\(count == 1 ? "" : "s")")
            scheduleICloudUploadMonitoring()
        } catch {
            errorMessage = "Couldn’t hide the selected item\(ids.count == 1 ? "" : "s"): \(error.localizedDescription)"
        }
    }

    private func unhideEntry(id: UUID) async {
        await importGate.acquire()
        defer { Task { await importGate.release() } }
        guard let folderURL, let key,
              let prepared = VaultHiddenEntryOrganizer.prepareUnhide(entryID: id, in: manifest) else { return }
        manifestGeneration += 1
        let generation = manifestGeneration
        do {
            guard let saved = try await manifestWriter.perform(generation: generation, {
                try VaultStore.promoteEphemeralDuplicates(
                    ids: [id],
                    destinationFolderID: prepared.destination,
                    folderURL: folderURL,
                    key: key,
                    currentManifest: prepared.manifest
                )
            }) else { return }
            manifest = saved
            statusMessage = "Item restored from Hidden."
            syncStatus = localSaveStatus("Item unhidden")
            scheduleICloudUploadMonitoring()
        } catch {
            errorMessage = "Couldn’t unhide this item: \(error.localizedDescription)"
        }
    }

    func moveEntries(ids: Set<UUID>, to folderID: UUID?) {
        guard !ids.isEmpty, let folderURL, let key else { return }
        let currentManifest = manifest
        let previousDestinations: [UUID: UUID?] = Dictionary(uniqueKeysWithValues: currentManifest.entries
            .filter { ids.contains($0.id) }
            .map { ($0.id, $0.folderID) })
        if !currentManifest.entries.contains(where: { ids.contains($0.id) && $0.ephemeralDuplicate }) {
            mutateManifestAndPersist(syncMessage: localSaveStatus("Moved \(ids.count) items")) { updated in
                for index in updated.entries.indices where ids.contains(updated.entries[index].id) {
                    updated.entries[index].folderID = folderID
                }
            }
            statusMessage = "Moved \(ids.count) item\(ids.count == 1 ? "" : "s")."
            registerUndo(.move(previousDestinations))
            return
        }
        let sessionID = vaultSessionID
        Task {
            do {
                while vaultSessionID == sessionID {
                    let snapshot = manifest
                    manifestGeneration += 1
                    let generation = manifestGeneration
                    guard let moved = try await manifestWriter.perform(generation: generation, {
                        try VaultStore.promoteEphemeralDuplicates(
                            ids: ids,
                            destinationFolderID: folderID,
                            folderURL: folderURL,
                            key: key,
                            currentManifest: snapshot
                        )
                    }) else { continue }
                    guard vaultSessionID == sessionID else { return }
                    if generation == manifestGeneration {
                        manifest = moved
                    } else {
                        let movedByID = Dictionary(uniqueKeysWithValues: moved.entries.filter { ids.contains($0.id) }.map { ($0.id, $0) })
                        mutateManifestAndPersist { updated in
                            for index in updated.entries.indices {
                                guard let entry = movedByID[updated.entries[index].id] else { continue }
                                if updated.entries[index].folderID == snapshot.entries.first(where: { $0.id == entry.id })?.folderID {
                                    updated.entries[index].folderID = entry.folderID
                                }
                                updated.entries[index].isEphemeralDuplicate = entry.isEphemeralDuplicate
                            }
                        }
                    }
                    syncStatus = localSaveStatus("Moved \(ids.count) item\(ids.count == 1 ? "" : "s")")
                    statusMessage = "Moved \(ids.count) item\(ids.count == 1 ? "" : "s")."
                    registerUndo(.move(previousDestinations))
                    scheduleICloudUploadMonitoring()
                    return
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func restoreMoveDestinations(_ destinations: [UUID: UUID?]) {
        guard let folderURL, let key else { return }
        if !manifest.entries.contains(where: { destinations.keys.contains($0.id) && $0.ephemeralDuplicate }) {
            mutateManifestAndPersist { updated in
                for index in updated.entries.indices {
                    if let destination = destinations[updated.entries[index].id] {
                        updated.entries[index].folderID = destination
                    }
                }
            }
            statusMessage = "Move undone."
            return
        }
        let rootIDs = Set(destinations.compactMap { $0.value == nil ? $0.key : nil })
        let folderGroups = Dictionary(grouping: destinations.compactMap { item -> (UUID, UUID)? in
            item.value.map { (item.key, $0) }
        }, by: { $0.1 })
        let startingManifest = manifest
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                var updated = startingManifest
                let orderedGroups = (rootIDs.isEmpty ? [] : [(nil as UUID?, rootIDs)])
                    + folderGroups.map { (Optional($0.key), Set($0.value.map(\.0))) }
                for (destination, ids) in orderedGroups {
                    let snapshot = updated
                    updated = try await Task.detached(priority: .userInitiated) {
                        try VaultStore.promoteEphemeralDuplicates(
                            ids: ids,
                            destinationFolderID: destination,
                            folderURL: folderURL,
                            key: key,
                            currentManifest: snapshot
                        )
                    }.value
                }
                manifest = updated
                statusMessage = "Move undone."
                scheduleICloudUploadMonitoring()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func importPayloads(_ payloads: [ImportPayload]) throws {
        guard let folderURL else {
            throw VaultError.missingFolder
        }
        guard let key else {
            throw VaultError.missingKey
        }
        manifest = try VaultStore.importPayloads(
            payloads,
            folderURL: folderURL,
            key: key,
            currentManifest: manifest,
            destinationFolderID: selectedFolderID
        )
        statusMessage = "Imported \(payloads.count) item\(payloads.count == 1 ? "" : "s")."
        syncStatus = localSaveStatus()
    }

    private func perform(_ operation: () throws -> Void) {
        do {
            errorMessage = nil
            try operation()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func performPreparedImport(
        baseline: VaultManifest,
        folderURL: URL,
        key: SymmetricKey,
        deferSave: Bool = false,
        operation: @Sendable () throws -> VaultManifest
    ) async throws -> VaultManifest {
        try await prepareAndCommitImport(baseline: baseline, folderURL: folderURL, key: key, deferSave: deferSave, operation: operation).manifest
    }

    private func prepareAndCommitImport(
        baseline: VaultManifest,
        folderURL: URL,
        key: SymmetricKey,
        deferSave: Bool = false,
        operation: @Sendable () throws -> VaultManifest
    ) async throws -> VaultImportCommitResult {
        let sessionID = vaultSessionID
#if DEBUG
        try await testBeforeImportPreparation?()
#endif
        let prepared = try await VaultStore.prepareImport(operation)
        let saved = try await commitPreparedImport(prepared, baseline: baseline, folderURL: folderURL, key: key, sessionID: sessionID, deferSave: deferSave)
        let newIDs = Set(prepared.entries.map(\.id)).subtracting(baseline.entries.map(\.id))
        return VaultImportCommitResult(manifest: saved, entryIDs: newIDs.intersection(saved.entries.map(\.id)))
    }

    private func commitPreparedImport(
        _ prepared: VaultManifest,
        baseline: VaultManifest,
        folderURL: URL,
        key: SymmetricKey,
        sessionID: UUID,
        deferSave: Bool = false
    ) async throws -> VaultManifest {
        await preparedImportCommitGate.acquire()
        defer { Task { await preparedImportCommitGate.release() } }
        var prepared = prepared
        let baselineIDs = Set(baseline.entries.map(\.id))
        let imported = prepared.entries.filter { !baselineIDs.contains($0.id) }
        var persisted = false
        do {
            try Task.checkCancellation()
            guard self.folderURL == folderURL, vaultSessionID == sessionID else { throw CancellationError() }
            let snapshot = manifest
            let preparedSnapshot = prepared
            prepared = try await VaultStore.prepareImport {
                try VaultStore.reconcilePreparedImport(preparedSnapshot, baseline: baseline, current: snapshot, folderURL: folderURL)
            }
            try Task.checkCancellation()
            while self.folderURL == folderURL && vaultSessionID == sessionID {
                let updated = VaultStore.mergingPreparedImport(prepared, baseline: baseline, into: manifest)
                manifestGeneration += 1
                let generation = manifestGeneration
                if deferSave {
                    // Batched intake: fold into the in-memory manifest and let
                    // the debounced writer persist, so a backlog of N shared
                    // items costs one index rewrite instead of N.
                    manifest = updated
                    scheduleDeferredManifestPersistence()
                    return updated
                }
                let saved = try await manifestWriter.save(updated, generation: generation, folderURL: folderURL, key: key)
                persisted = persisted || saved != nil
                guard vaultSessionID == sessionID else { throw CancellationError() }
                if generation == manifestGeneration, let saved {
                    manifest = saved
                    return saved
                }
            }
            throw CancellationError()
        } catch {
            if !persisted {
                VaultStore.discardUncommittedEntries(imported, folderURL: folderURL)
            } else if vaultSessionID == sessionID {
                manifest = VaultStore.mergingPreparedImport(prepared, baseline: baseline, into: manifest)
                scheduleDeferredManifestPersistence()
            }
            throw error
        }
    }

#if DEBUG
    var testBeforeImportPreparation: (@Sendable () async throws -> Void)?

    init(
        testFolderURL: URL,
        key: SymmetricKey,
        manifest: VaultManifest,
        testCloudFolderURL: URL? = nil,
        importResources: (@Sendable () async -> VaultLocalImportResources)? = nil
    ) {
        if let importResources { localImportLimiter = VaultLocalImportLimiter(resources: importResources) }
        self.folderURL = testFolderURL
        self.cloudFolderURL = testCloudFolderURL
        self.key = key
        self.manifest = manifest
        self.hasVault = true
        self.isUnlocked = true
        self.isRestoringVault = false
        self.isWaitingForAutomaticUnlock = false
    }
#endif

    private func mutateManifestAndPersist(
        syncMessage: String? = nil,
        _ mutation: (inout VaultManifest) throws -> Void
    ) {
        guard let folderURL, let key else {
            errorMessage = VaultError.missingKey.localizedDescription
            return
        }
        do {
            deferredManifestSaveTask?.cancel()
            deferredManifestSaveTask = nil
            var updated = manifest
            try mutation(&updated)
            updated.updatedAt = Date()
            manifest = updated
            manifestGeneration += 1
            let generation = manifestGeneration
            let sessionID = vaultSessionID
            if let syncMessage { syncStatus = syncMessage }

            Task { [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.manifestWriter.save(
                        updated,
                        generation: generation,
                        folderURL: folderURL,
                        key: key
                    )
                    // The writer returns the snapshot it was given, which is
                    // already live. Reassigning it republished the manifest and
                    // rebuilt the library index a second time per change.
                    guard self.vaultSessionID == sessionID else { return }
                    self.scheduleICloudUploadMonitoring()
                } catch {
                    self.errorMessage = error.localizedDescription
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func persistCurrentManifestInBackground(syncMessage: String? = nil) {
        guard let folderURL, let key else { return }
        manifestGeneration += 1
        let generation = manifestGeneration
        let sessionID = vaultSessionID
        let snapshot = manifest
        if let syncMessage { syncStatus = syncMessage }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.manifestWriter.save(
                    snapshot,
                    generation: generation,
                    folderURL: folderURL,
                    key: key
                )
                guard self.vaultSessionID == sessionID else { return }
                self.scheduleICloudUploadMonitoring()
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func scheduleDeferredManifestPersistence() {
        deferredManifestSaveTask?.cancel()
        deferredManifestSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            guard let self, !Task.isCancelled else { return }
            self.deferredManifestSaveTask = nil
            self.persistCurrentManifestInBackground()
        }
    }

    private func flushPendingManifestPersistence() {
        guard deferredManifestSaveTask != nil else { return }
        deferredManifestSaveTask?.cancel()
        deferredManifestSaveTask = nil
        persistCurrentManifestInBackground()
    }

    private func persistPendingManifestBeforeDeferredWork() async -> Bool {
        deferredManifestSaveTask?.cancel()
        deferredManifestSaveTask = nil
        guard let folderURL, let key else { return false }
        let sessionID = vaultSessionID
        manifestGeneration += 1
        let generation = manifestGeneration
#if DEBUG
        if testManifestPersistFailureCount > 0 {
            testManifestPersistFailureCount -= 1
            errorMessage = "Simulated manifest save failure"
            return false
        }
#endif
        do {
            guard try await manifestWriter.save(
                manifest,
                generation: generation,
                folderURL: folderURL,
                key: key
            ) != nil else { return false }
            guard sessionID == vaultSessionID else { return false }
            scheduleICloudUploadMonitoring()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func runBusyReturning<T>(_ operation: () throws -> T) async -> T? {
        isBusy = true
        defer {
            isBusy = false
        }

        do {
            errorMessage = nil
            return try operation()
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private func savedStorageKind() -> VaultStorageKind? {
        guard let rawKind = UserDefaults.standard.string(forKey: "vault.storage.kind") else {
            return nil
        }
        return VaultStorageKind(rawValue: rawKind)
    }

    private func localSaveStatus(_ action: String = "Saved") -> String {
        storageKind == .iCloudContainer
            ? "\(action) locally • iCloud sync queued"
            : "\(action) locally"
    }

    /// Privacy visibility is refreshed synchronously because an old/empty index
    /// must never make a hidden folder visible. The heavier entry grouping and
    /// search corpus are coalesced and built away from the UI actor.
    private func refreshVisibilityIndex() {
        let visibility = VaultVisibilityIndex.build(
            folders: manifest.folders ?? [],
            unlockedFolderIDs: unlockedFolderIDs
        )
        if aggregateVisibleFolderIDs != visibility.aggregateVisibleFolderIDs { visibilityRevision &+= 1 }
        hiddenHierarchyFolderIDs = visibility.hiddenFolderIDs
        lockedHierarchyFolderIDs = visibility.lockedFolderIDs
        concealedHierarchyFolderIDs = visibility.concealedFolderIDs
        aggregateVisibleFolderIDs = visibility.aggregateVisibleFolderIDs
    }

    private func clearSearchIndex() {
        searchReuseKeysByID.removeAll(keepingCapacity: false)
        searchIndexedFolders.removeAll(keepingCapacity: false)
        searchDocumentsByID.removeAll(keepingCapacity: false)
        tagCounts.removeAll(keepingCapacity: false)
        isSearchIndexReady = false
    }

    private func scheduleRebuildLibraryIndex() {
        libraryIndexGeneration &+= 1
        let generation = libraryIndexGeneration
        let previousReuseKeys = searchReuseKeysByID
        let previousFolders = searchIndexedFolders
        let previousDocuments = searchDocumentsByID
        let manifestSnapshot = manifest
        let unlockedFolderSnapshot = unlockedFolderIDs
        libraryIndexTask?.cancel()
        libraryIndexTask = Task.detached(priority: .utility) { [weak self] in
            do {
                // Imports can publish several sequential manifests. Give the
                // queue a short window to coalesce without delaying item display.
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                return
            }
            guard let displayIndex = VaultLibraryDisplayIndexSnapshot.build(
                manifest: manifestSnapshot,
                unlockedFolderIDs: unlockedFolderSnapshot
            ), !Task.isCancelled else { return }
            await self?.applyLibraryDisplayIndex(displayIndex, generation: generation)

            // The display revision is published before this heavier work starts,
            // so sequential imports and folder changes become visible without
            // waiting for OCR/transcript strings to be normalized for search.
            await Task.yield()
            guard !Task.isCancelled,
                  let searchIndex = VaultLibrarySearchIndexSnapshot.build(
                    manifest: manifestSnapshot,
                    displayIndex: displayIndex,
                    previousReuseKeys: previousReuseKeys,
                    previousFolders: previousFolders,
                    previousDocuments: previousDocuments
                  ) else { return }
            await self?.applyLibrarySearchIndex(searchIndex, generation: generation)
        }
    }

    private func scheduleRebuildLibrarySearchIndex(
        manifestSnapshot: VaultManifest,
        displayIndex: VaultLibraryDisplayIndexSnapshot,
        generation: Int
    ) {
        libraryIndexTask?.cancel()
        libraryIndexTask = Task.detached(priority: .utility) { [weak self] in
            do {
                // Let the unlocked library render before touching large OCR or
                // transcript fields. Search becomes ready shortly afterward.
                try await Task.sleep(for: .milliseconds(75))
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let searchIndex = VaultLibrarySearchIndexSnapshot.build(
                    manifest: manifestSnapshot,
                    displayIndex: displayIndex
                  ) else { return }
            await self?.applyLibrarySearchIndex(searchIndex, generation: generation)
        }
    }

    private func applyLibraryDisplayIndex(
        _ snapshot: VaultLibraryDisplayIndexSnapshot,
        generation: Int? = nil
    ) {
        if let generation, generation != libraryIndexGeneration { return }
        entriesByID = snapshot.entriesByID
        activeEntriesByFolderID = snapshot.activeEntriesByFolderID
        foldersByID = snapshot.foldersByID
        childFolderIDsByParent = snapshot.childFolderIDsByParent
        hiddenHierarchyFolderIDs = snapshot.visibility.hiddenFolderIDs
        lockedHierarchyFolderIDs = snapshot.visibility.lockedFolderIDs
        concealedHierarchyFolderIDs = snapshot.visibility.concealedFolderIDs
        aggregateVisibleFolderIDs = snapshot.visibility.aggregateVisibleFolderIDs
        folderItemCounts = snapshot.folderItemCounts
        folderPlainByteCounts = snapshot.folderPlainByteCounts
        activeFavoriteEntries = snapshot.activeFavoriteEntries
        activeLinkEntriesByFolderID = snapshot.activeLinkEntriesByFolderID
        duplicateReviewCount = snapshot.duplicateReviewCount
        unreachableLinkCount = snapshot.unreachableLinkCount
        libraryRevision &+= 1
    }

    private func applyLibrarySearchIndex(
        _ snapshot: VaultLibrarySearchIndexSnapshot,
        generation: Int
    ) {
        guard generation == libraryIndexGeneration else { return }
        searchDocumentsByID = snapshot.searchDocumentsByID
        tagCounts = snapshot.visibleTagCounts
        searchReuseKeysByID = snapshot.reuseKeysByID
        searchIndexedFolders = manifest.folders ?? []
        isSearchIndexReady = true
        searchRevision &+= 1
        libraryIndexTask = nil
    }

    private func useDefaultICloudLocation() {
        do {
            if savedStorageKind() == .iCloudContainer {
                configureICloudLocation(cloudURL: try VaultFileAccess.iCloudContainerURL())
            } else if let saved = try VaultFileAccess.restoreSavedLocation() {
                stopCloudSync()
                cloudFolderURL = nil
                folderURL = saved
                storageKind = savedStorageKind()
                hasVault = VaultStore.vaultExists(in: saved)
            } else {
                let cloudURL = try VaultFileAccess.saveICloudContainerLocation()
                configureICloudLocation(cloudURL: cloudURL)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func configureICloudLocation(cloudURL: URL) {
        do {
            stopCloudSync()
            let localURL = try VaultFileAccess.appContainerURL()
            cloudFolderURL = cloudURL
            folderURL = localURL
            storageKind = .iCloudContainer
            isUnlocked = false
            clearSearchIndex()
            manifest = .empty
            config = nil
            key = nil

            let localHasVault = VaultStore.vaultExists(in: localURL)
            let cloudHasVault = VaultStore.vaultExists(in: cloudURL)
            hasVault = localHasVault || cloudHasVault
            guard !localHasVault, cloudHasVault else {
                isRestoringVault = false
                return
            }

            // Older builds used the iCloud directory as the working vault.
            // Restore that vault once, off the main actor, before allowing an
            // automatic unlock attempt to touch the new local mirror.
            isRestoringVault = true
            Task { [weak self] in
                do {
                    try await Task.detached(priority: .utility) {
                        _ = try VaultSyncService.restoreLocalMirrorIfNeeded(
                            localRoot: localURL,
                            cloudRoot: cloudURL
                        )
                    }.value
                    guard let self else { return }
                    self.hasVault = VaultStore.vaultExists(in: localURL)
                    self.isRestoringVault = false
                    self.statusMessage = "Encrypted index opened locally."
                    await self.applicationDidBecomeActive()
                } catch {
                    guard let self else { return }
                    self.isRestoringVault = false
                    self.isWaitingForAutomaticUnlock = false
                    self.errorMessage = "Could not open the iCloud vault locally: \(error.localizedDescription)"
                }
            }
        } catch {
            folderURL = nil
            cloudFolderURL = nil
            storageKind = nil
            hasVault = false
            isRestoringVault = false
            isWaitingForAutomaticUnlock = false
            errorMessage = error.localizedDescription
        }
    }

    private func stopCloudSync() {
        cloudSyncGeneration &+= 1
        cloudSyncTask?.cancel()
        cloudSyncTask = nil
        uploadMonitorTask?.cancel()
        uploadMonitorTask = nil
        entryUploadMonitorTask?.cancel()
        entryUploadMonitorTask = nil
        entryTransferState.syncingEntryIDs.removeAll()
    }

    private func validatePIN(_ pin: String) throws {
        guard pin.count == 6, pin.allSatisfy(\.isNumber) else { throw VaultError.invalidPIN }
    }

    private func clearPreviewCache() {
        XRelatedMediaCache.shared.clear()
        Task { await VaultImageLoader.clearCaches() }
        ocrIndexTask?.cancel()
        ocrIndexTask = nil
        ocrEntryTasks.values.forEach { $0.cancel() }
        ocrEntryTasks.removeAll()
        Task { await thumbnailPipeline.cancelAll() }
        Task { await comicPageWorkGate.cancelAll() }
        thumbnailBackfillTasks.values.forEach { $0.cancel() }
        thumbnailBackfillTasks.removeAll()
        thumbnailPrefetchRequestedIDs.removeAll()
        thumbnailPrefetcher.cancelPending()
        thumbnailBackfillCancellationTasks.values.forEach { $0.cancel() }
        thumbnailBackfillCancellationTasks.removeAll()
        previewRequestTasks.values.forEach { $0.cancel() }
        previewRequestTasks.removeAll()
        previewRequestConsumers.removeAll()
        let urls = previewCache.values + thumbnailCache.values + comicPageCache.values
        previewCache.removeAll()
        thumbnailCache.removeAll()
        bunkrSourceURLs.removeAll()
        nonBunkrLinkIDs.removeAll()
        comicPageCache.removeAll()
        comicPagePathsCache.removeAll()
        comicPagePathsRequestTasks.values.forEach { $0.cancel() }
        comicPagePathsRequestTasks.removeAll()
        comicPageRequestTasks.values.forEach { $0.cancel() }
        comicPageRequestTasks.removeAll()
        Task.detached(priority: .utility) {
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
    }

    private func updateEntries(ids: Set<UUID>, mutation: (inout VaultEntry) -> Void) {
        mutateManifestAndPersist { updated in
            for index in updated.entries.indices where ids.contains(updated.entries[index].id) {
                mutation(&updated.entries[index])
            }
        }
    }

    func updateEntryMetadata(entryID: UUID, tags: [String], notes: String) {
        let normalizedTags = Array(Set(tags.compactMap { value -> String? in
            let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? nil : String(clean.prefix(40))
        })).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let cleanNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        updateEntries(ids: [entryID]) { entry in
            entry.tags = normalizedTags.isEmpty ? nil : normalizedTags
            entry.userNotes = cleanNotes.isEmpty ? nil : String(cleanNotes.prefix(20_000))
        }
        statusMessage = "Encrypted metadata updated."
    }

    private func reconcileTrashStorage() async {
        guard let folderURL, let key else { return }
        let currentManifest = manifest
        do {
            manifest = try await Task.detached(priority: .utility) {
                try VaultStore.reconcileTrashStorage(folderURL: folderURL, key: key, currentManifest: currentManifest)
            }.value
        } catch {
            errorMessage = "Trash cleanup could not finish: \(error.localizedDescription)"
        }
    }

    private func scheduleICloudUploadMonitoring() {
        guard storageKind == .iCloudContainer, cloudFolderURL != nil else {
            if storageKind != .iCloudContainer {
                syncStatus = "Encrypted locally"
            }
            transferProgress = nil
            return
        }

        cloudSyncGeneration &+= 1
        let generation = cloudSyncGeneration
        syncStatus = localSaveStatus()
        guard cloudSyncTask == nil else { return }
        cloudSyncTask = Task { [weak self] in
            guard let self else { return }
            await self.performCloudSync(generation: generation)
            let hasNewerChanges = generation != self.cloudSyncGeneration
            if !hasNewerChanges {
                self.cloudSyncTask = nil
            }
            if hasNewerChanges && !Task.isCancelled {
                self.cloudSyncTask = nil
                self.scheduleICloudUploadMonitoring()
            } else if hasNewerChanges {
                self.cloudSyncTask = nil
            }
        }
    }

    private func performCloudSync(generation: Int) async {
        guard let localRoot = folderURL, let cloudRoot = cloudFolderURL else { return }
        // Pruning the mirror requires knowing what the vault still retains, and
        // that is only readable while unlocked. A locked pass still uploads.
        let retainedEntries = isUnlocked ? manifest.entries : nil
        let operationID = entryTransferState.log(
            "Syncing encrypted vault",
            detail: "Local import is already complete; copying to iCloud in background",
            progress: 0,
            systemImage: "icloud.and.arrow.up.fill",
            cancellation: { [weak self] in self?.cloudSyncTask?.cancel() }
        )
        syncStatus = "Syncing encrypted vault to iCloud…"
        let onProgress = operationProgressHandler(for: operationID)
        do {
            let result = try await Task.detached(priority: .utility) {
                try VaultSyncService.synchronize(
                    localRoot: localRoot,
                    cloudRoot: cloudRoot,
                    retainedBlobNames: retainedEntries.map(VaultSyncService.mirrorBlobNames(for:)),
                    onProgress: onProgress
                )
            }.value
            try Task.checkCancellation()
            guard generation == cloudSyncGeneration else {
                entryTransferState.complete(
                    operationID,
                    label: "Cloud sync pass complete",
                    detail: "Newer local changes are queued for the next pass"
                )
                return
            }
            if result.copiedFileCount > 0 || result.removedFileCount > 0 {
                syncStatus = "Local vault saved • iCloud sync in progress"
            }
            await monitorICloudUpload(in: cloudRoot, generation: generation)
            entryTransferState.complete(
                operationID,
                label: "Cloud sync pass complete",
                detail: Self.cloudSyncDetail(for: result)
            )
        } catch is CancellationError {
            entryTransferState.complete(operationID, label: "Cloud sync deferred", detail: "The local vault remains available")
            return
        } catch {
            guard generation == cloudSyncGeneration else {
                entryTransferState.complete(
                    operationID,
                    label: "Cloud sync pass deferred",
                    detail: "Newer local changes are queued for the next pass"
                )
                return
            }
            syncStatus = "Saved locally • iCloud sync waiting"
            entryTransferState.fail(operationID, error: error)
            errorMessage = "iCloud sync could not start: \(error.localizedDescription)"
        }
    }

    private func scheduleEntryUploadMonitoring(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        entryTransferState.syncingEntryIDs.formUnion(ids)
        scheduleICloudUploadMonitoring()
        guard entryUploadMonitorTask == nil else { return }
        entryUploadMonitorTask = Task { [weak self] in
            guard let self else { return }
            await self.monitorEntriesUploading()
            self.entryUploadMonitorTask = nil
        }
    }

    nonisolated private static func cloudSyncDetail(for result: VaultSyncService.SyncResult) -> String {
        var parts: [String] = []
        if result.copiedFileCount > 0 {
            parts.append("\(result.copiedFileCount) encrypted file\(result.copiedFileCount == 1 ? "" : "s") handed to iCloud")
        }
        if result.removedFileCount > 0 {
            parts.append("\(result.removedFileCount) removed from the mirror")
        }
        return parts.isEmpty ? "The encrypted mirror was already current" : parts.joined(separator: " • ")
    }

    private func monitorICloudUpload(in cloudRoot: URL, generation: Int) async {
        guard storageKind == .iCloudContainer else {
            transferProgress = nil
            syncStatus = "Encrypted locally"
            return
        }

        for _ in 0..<8 {
            let state = await Task.detached(priority: .utility) {
                Self.iCloudUploadState(in: cloudRoot)
            }.value
            guard generation == cloudSyncGeneration else { return }
            if state.pendingCount == 0 {
                transferProgress = nil
                syncStatus = "Synced to iCloud • Encrypted"
                startBackgroundCloudOffload()
                return
            }
            transferProgress = max(0.55, 0.55 + state.averageProgress * 0.45)
            syncStatus = "Uploading \(state.pendingCount) encrypted item\(state.pendingCount == 1 ? "" : "s")"
            try? await Task.sleep(for: .seconds(2))
        }
        transferProgress = nil
        syncStatus = "Saved locally • iCloud finishing in background"
    }

    private func monitorEntriesUploading() async {
        guard storageKind == .iCloudContainer, let cloudFolderURL else {
            entryTransferState.syncingEntryIDs.removeAll()
            return
        }
        for _ in 0..<30 {
            let monitoredIDs = entryTransferState.syncingEntryIDs
            guard !monitoredIDs.isEmpty else { return }
            let entries = monitoredIDs.compactMap { entriesByID[$0] }
            let pending = await Task.detached(priority: .utility) {
                VaultStore.pendingUploadEntryIDs(entries, folderURL: cloudFolderURL)
            }.value
            let validIDs = Set(entriesByID.keys)
            let currentIDs = entryTransferState.syncingEntryIDs.intersection(validIDs)
            let newlyAdded = currentIDs.subtracting(monitoredIDs)
            let next = currentIDs.intersection(pending.union(newlyAdded))
            if next != entryTransferState.syncingEntryIDs { entryTransferState.syncingEntryIDs = next }
            if next.isEmpty { return }
            try? await Task.sleep(for: .seconds(2))
        }
        entryTransferState.syncingEntryIDs.removeAll()
    }

    nonisolated private static func iCloudUploadState(in root: URL) -> (pendingCount: Int, averageProgress: Double) {
        let keys: Set<URLResourceKey> = [.ubiquitousItemIsUploadedKey, .isDirectoryKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys)) else {
            return (0, 1)
        }
        var pending = 0
        var itemCount = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: keys), values.isDirectory != true else { continue }
            itemCount += 1
            if values.ubiquitousItemIsUploaded != true {
                pending += 1
            }
        }
        let completedFraction = itemCount == 0 ? 1 : Double(itemCount - pending) / Double(itemCount)
        return (pending, completedFraction)
    }

    /// Fetches a post's media while holding the source host's single fetch
    /// lane, so parallel import queues cannot fire colliding requests at the
    /// same provider. The gate is acquired by callers, never by
    /// `resolveSharedMedia` itself, so a lane can hold its host across a whole
    /// item without self-deadlocking.
    private func resolveGatedSharedMedia(
        from url: URL,
        requiresInstagramVideo: Bool = false
    ) async -> ImportPayload? {
#if DEBUG
        if let resolver = testSocialArchiveResolver { return await resolver(url) }
#endif
        await VaultNetworkFetchGate.shared.acquire(for: url)
        defer { Task { await VaultNetworkFetchGate.shared.release(for: url) } }
        return await resolveSharedMedia(from: url, requiresInstagramVideo: requiresInstagramVideo)
    }

    private func resolveSharedMedia(
        from url: URL,
        requiresInstagramVideo: Bool = false
    ) async -> ImportPayload? {
        // Bunkr album links are durable sources, not media attachments. Keep the
        // URL in Input so the user can browse and choose individual items later;
        // resolving the album here would eagerly pull media during share import.
        if BunkrMediaService.isBunkrURL(url) { return nil }
        if PixeldrainMediaService.isPixeldrainListURL(url) { return nil }

        if TweetMetadataService.isTweetURL(url) {
            await xRequestLimiter.acquire()
            defer {
                Task {
                    await xRequestPacer.recordCompletion()
                    await xRequestLimiter.release()
                }
            }
            guard !Task.isCancelled else { return nil }
            do {
                try await xRequestPacer.waitForTurn()
            } catch {
                return nil
            }
            var signedTweet: TweetLinkMetadata?
            if await XWebSession.hasLogin() {
                signedTweet = await XWebSession.metadata(for: url)
                if let tweet = signedTweet, !tweet.media.isEmpty,
                   let payload = await SocialPostArchiveService.makeImportPayload(from: tweet, sourceURL: url) {
                    return payload
                }
            }
            let publicTweet = await TweetMetadataService.fetch(for: url)
            guard let tweet = publicTweet ?? signedTweet else { return nil }
            if let payload = await SocialPostArchiveService.makeImportPayload(from: tweet, sourceURL: url) {
                return payload
            }
            guard !Task.isCancelled,
                  let fallback = await TweetMetadataService.fetchFallback(for: url),
                  fallback != tweet else { return nil }
            return await SocialPostArchiveService.makeImportPayload(from: fallback, sourceURL: url)
        }

        // Instagram's page HTML exposes the reel poster before the video. The generic
        // extractor below therefore imports a small JPEG instead of the complete post.
        // Archive the caption, author, and every carousel item together instead.
        if InstagramMediaService.isInstagramURL(url) {
            return await resolveInstagramArchive(from: url, requiresVideo: requiresInstagramVideo)
        }

        if RedditMediaService.isRedditURL(url) {
            guard let media = await RedditMediaService.fetchPost(for: url) else { return nil }
            let canonicalURL = canonicalPostURL(url)
            let handle = media.author.caseInsensitiveCompare("Reddit") == .orderedSame
                ? nil
                : media.author
            let post = SocialPostMetadata(
                platform: "Reddit",
                sourceURL: canonicalURL,
                postID: media.postID,
                authorDisplayName: handle.map { "u/\($0)" } ?? "Reddit",
                authorHandle: handle,
                authorProfileURL: handle.flatMap { URL(string: "https://www.reddit.com/user/\($0)/") },
                authorAvatarURL: nil,
                text: media.text,
                postedAt: media.postedAt,
                media: media.media
            )
            // Redgifs' media host rejects requests carrying a reddit.com referer.
            let hostsOffReddit = media.media.contains { !($0.url.host ?? "").hasSuffix("redd.it") }
            var headers = ["User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148"]
            if !hostsOffReddit { headers["Referer"] = canonicalURL.absoluteString }
            return await SocialPostArchiveService.makeImportPayload(
                from: post,
                requestHeaders: headers
            )
        }

        if TumblrMediaService.isTumblrURL(url) {
            guard let media = await TumblrMediaService.fetchPost(for: url) else { return nil }
            let handle = media.author.caseInsensitiveCompare("Tumblr") == .orderedSame
                ? nil
                : media.author
            let post = SocialPostMetadata(
                platform: "Tumblr",
                sourceURL: media.sourceURL,
                postID: media.postID,
                authorDisplayName: media.author,
                authorHandle: handle,
                authorProfileURL: handle.flatMap { URL(string: "https://www.tumblr.com/\($0)") },
                authorAvatarURL: media.authorAvatarURL,
                text: media.text,
                postedAt: media.postedAt,
                media: media.media
            )
            return await SocialPostArchiveService.makeImportPayload(
                from: post,
                requestHeaders: [
                    "Referer": media.sourceURL.absoluteString,
                    "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148"
                ]
            )
        }

        if ThreadsMediaService.isThreadsURL(url) {
            guard let media = await ThreadsMediaService.fetchPost(for: url) else { return nil }
            let post = SocialPostMetadata(
                platform: "Threads",
                sourceURL: media.sourceURL,
                postID: media.postID,
                authorDisplayName: media.author,
                authorHandle: media.handle,
                authorProfileURL: media.handle.flatMap { URL(string: "https://www.threads.com/@\($0)") },
                authorAvatarURL: media.authorAvatarURL,
                text: media.text,
                postedAt: media.postedAt,
                media: media.media
            )
            return await SocialPostArchiveService.makeImportPayload(
                from: post,
                requestHeaders: [
                    "Referer": "https://www.threads.com/",
                    "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148"
                ]
            )
        }

        if TikTokMediaService.isTikTokURL(url) {
            // The page's play address is watermark-free but short-lived and
            // cookie-bound; tikwm re-resolves the same item when it fails.
            if let media = await TikTokMediaService.fetchPost(for: url),
               let payload = await SocialPostArchiveService.makeImportPayload(
                   from: media.socialPost,
                   requestHeaders: media.requestHeaders
               ) {
                return payload
            }
            guard !Task.isCancelled,
                  let fallback = await TikTokMediaService.fetchFallback(for: url) else { return nil }
            return await SocialPostArchiveService.makeImportPayload(
                from: fallback.socialPost,
                requestHeaders: fallback.requestHeaders
            )
        }

        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }

        if let direct = mediaPayload(data: data, response: response, sourceURL: url) { return direct }
        guard response.mimeType?.contains("html") == true,
              let html = String(data: data, encoding: .utf8) else { return nil }

        for mediaURL in extractMediaURLs(from: html) {
            var mediaRequest = URLRequest(url: mediaURL)
            mediaRequest.setValue(request.value(forHTTPHeaderField: "User-Agent"), forHTTPHeaderField: "User-Agent")
            mediaRequest.setValue(url.absoluteString, forHTTPHeaderField: "Referer")
            guard let (mediaData, mediaResponse) = try? await URLSession.shared.data(for: mediaRequest),
                  let payload = mediaPayload(data: mediaData, response: mediaResponse, sourceURL: mediaURL) else { continue }
            return payload
        }
        return await resolveLinkPresentationMedia(from: url)
    }

    private func resolveLinkPresentationMedia(from url: URL) async -> ImportPayload? {
        guard let metadata = try? await LPMetadataProvider().startFetchingMetadata(for: url) else { return nil }

        if let imageProvider = metadata.imageProvider,
           imageProvider.canLoadObject(ofClass: UIImage.self),
           let image = try? await loadSharedImage(from: imageProvider) {
            let hasAlpha = image.cgImage.map {
                [.first, .last, .premultipliedFirst, .premultipliedLast].contains($0.alphaInfo)
            } ?? false
            let type: UTType = hasAlpha ? .png : .jpeg
            guard let data = hasAlpha ? image.pngData() : image.jpegData(compressionQuality: 0.95) else { return nil }
            let host = url.host?.replacingOccurrences(of: "www.", with: "") ?? "Link"
            return ImportPayload(
                data: data,
                originalName: "\(host)-Image.\(type.preferredFilenameExtension ?? "jpg")",
                contentType: type,
                kind: .photo
            )
        }
        return nil
    }

    func archiveInstagramPost(_ url: URL, destinationFolderID: UUID?) async -> Bool {
        guard InstagramMediaService.isInstagramURL(url),
              let payload = await resolveInstagramArchive(from: url, requiresVideo: InstagramMediaService.isVideoPostURL(url)) else { return false }
        return await importPayloads([payload], destinationFolderID: destinationFolderID)
    }

    private func resolveInstagramArchive(from url: URL, requiresVideo: Bool) async -> ImportPayload? {
        for attempt in 0..<2 {
            guard !Task.isCancelled else { return nil }
            if attempt > 0 {
                do {
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    return nil
                }
            }
            guard let media = await InstagramMediaService.fetchMedia(
                for: url,
                requiresVideo: requiresVideo
            ) else { continue }

            let originalLink = InstagramMediaService.link(from: url)
            let resolvedCanonicalURL = await InstagramMediaService.canonicalURL(for: url)
            let sourceURL = originalLink.storyMediaID == nil
                ? InstagramMediaService.canonicalRequestURL(resolvedCanonicalURL)
                : originalLink.canonicalURL
            let handle = media.author.caseInsensitiveCompare("Instagram") == .orderedSame
                ? nil
                : media.author
            // Instagram stopped publishing post media to logged-out clients, so
            // a reel can arrive as its preview image. Say so in the archive
            // instead of leaving a still that looks like a failed download.
            let text: String
            if !media.hasVideo, media.hasImages, InstagramMediaService.isVideoPostURL(url), !requiresVideo {
                let note = "Instagram no longer serves this video to logged-out apps, so Context saved the preview image and post details."
                text = media.caption.isEmpty ? note : "\(media.caption)\n\n\(note)"
            } else {
                text = media.caption
            }
            let post = SocialPostMetadata(
                platform: "Instagram",
                sourceURL: sourceURL,
                postID: media.postID,
                authorDisplayName: media.author,
                authorHandle: handle,
                authorProfileURL: handle.flatMap { URL(string: "https://www.instagram.com/\($0)/") },
                authorAvatarURL: media.authorAvatarURL,
                text: text,
                postedAt: media.postedAt,
                media: media.media
            )
            if let payload = await SocialPostArchiveService.makeImportPayload(
                from: post,
                requestHeaders: [
                    "Referer": "https://www.instagram.com/",
                    "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
                ]
            ) {
                return payload
            }
        }
        return nil
    }

    private func loadSharedImage(from provider: NSItemProvider) async throws -> UIImage {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadObject(ofClass: UIImage.self) { object, error in
                if let error { continuation.resume(throwing: error) }
                else if let image = object as? UIImage { continuation.resume(returning: image) }
                else { continuation.resume(throwing: CocoaError(.fileReadUnknown)) }
            }
        }
    }

    private func canonicalPostURL(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.query = nil
        components.fragment = nil
        return components.url ?? url
    }

    /// Downloads the resolved video URL for a link entry and converts it to a video entry.
    func downloadResolvedVideo(for entry: VaultEntry) async {
        await mediaDownloadLimiter.acquire(priority: .userInitiated)
        defer { Task { await mediaDownloadLimiter.release() } }
        guard entry.kind == .link,
              let urlString = entry.linkResolvedVideoURL,
              let videoURL = URL(string: urlString),
              let folderURL, let key else { return }

        isBusy = true
        defer { isBusy = false }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.performResolvedVideoDownload(
                entry: entry,
                videoURL: videoURL,
                folderURL: folderURL,
                key: key
            )
        }
        videoDownloadTasks[entry.id] = task
        await task.value
        videoDownloadTasks[entry.id] = nil
    }

    private func performResolvedVideoDownload(
        entry: VaultEntry,
        videoURL: URL,
        folderURL: URL,
        key: SymmetricKey
    ) async {
        let operationID = entryTransferState.log(
            "Downloading video",
            detail: entry.originalName,
            progress: 0,
            currentItemName: entry.originalName,
            previewURL: videoURL,
            systemImage: "arrow.down.circle",
            cancellation: { [weak self] in self?.videoDownloadTasks[entry.id]?.cancel() }
        )
        let onProgress = operationProgressHandler(for: operationID)

        let downloaded: VaultDownloadedFile?
        if isInstagramLink(entry) {
            downloaded = await downloadInstagramMedia(url: videoURL, onProgress: onProgress)
        } else if videoURL.host?.lowercased().contains("gofile") == true {
            downloaded = await VaultMediaDownloadService.download(
                from: videoURL,
                headers: await GofileMediaService.downloadHeaders(),
                maxAttempts: 3,
                onProgress: onProgress
            )
        } else {
            downloaded = await downloadWithRetry(url: videoURL, maxAttempts: 3, onProgress: onProgress)
        }

        guard let downloaded else {
            if Task.isCancelled {
                entryTransferState.finishCancellation(operationID)
                return
            }
            entryTransferState.fail(operationID, error: VaultOperationError.downloadFailed(entry.originalName))
            errorMessage = "Couldn't download video. Try again."
            return
        }
        defer { downloaded.remove() }

        do {
            let currentManifest = manifest
            manifest = try await Task.detached(priority: .utility) {
                try VaultStore.replaceEntryFile(
                    entry,
                    with: downloaded.url,
                    folderURL: folderURL,
                    key: key,
                    currentManifest: currentManifest
                )
            }.value
            thumbnailCache.removeValue(forKey: entry.id)
            previewCache.removeValue(forKey: entry.id)
            entryTransferState.complete(
                operationID,
                label: "Downloaded video",
                detail: ByteCountFormatter.string(fromByteCount: downloaded.byteCount, countStyle: .file)
            )
        } catch {
            entryTransferState.fail(operationID, error: error)
            errorMessage = "Download failed: \(error.localizedDescription)"
        }
    }

    /// Checks if the entry's URL is an Instagram link.
    func isInstagramLink(_ entry: VaultEntry) -> Bool {
        guard entry.kind == .link else { return false }
        // Check from the resolved video URL domain or the stored link metadata
        if let videoURL = entry.linkResolvedVideoURL,
           videoURL.contains("cdninstagram") || videoURL.contains("instagram") {
            return true
        }
        return false
    }

    func downloadWithRetry(
        url: URL,
        maxAttempts: Int = 3,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async -> VaultDownloadedFile? {
        await VaultMediaDownloadService.download(
            from: url,
            maxAttempts: maxAttempts,
            onProgress: onProgress
        )
    }

    /// Resolves album links for a folder's pill row. Cached answers come
    /// straight from memory and URL parsing for new links runs off the main
    /// actor, so a folder with thousands of links no longer stalls on open.
    func bunkrSourceURLs(for entries: [VaultEntry]) async -> [UUID: URL] {
        var resolved: [UUID: URL] = [:]
        var declared: [(UUID, String)] = []
        var undeclared: [VaultEntry] = []
        for entry in entries where entry.kind == .link {
            if let cached = bunkrSourceURLs[entry.id] {
                resolved[entry.id] = cached
            } else if !nonBunkrLinkIDs.contains(entry.id) {
                if let value = entry.sourceURL, !value.isEmpty {
                    declared.append((entry.id, value))
                } else {
                    undeclared.append(entry)
                }
            }
        }
        if !declared.isEmpty {
            let classified = await Task.detached(priority: .utility) {
                declared.map { id, value -> (UUID, URL?) in
                    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let url = URL(string: trimmed),
                          BunkrMediaService.isBunkrURL(url) || PixeldrainMediaService.isPixeldrainListURL(url)
                    else { return (id, nil) }
                    return (id, url)
                }
            }.value
            for (id, url) in classified {
                if let url {
                    bunkrSourceURLs[id] = url
                    resolved[id] = url
                } else {
                    nonBunkrLinkIDs.insert(id)
                }
            }
        }
        for entry in undeclared {
            guard !Task.isCancelled else { break }
            if let url = await bunkrSourceURL(for: entry) { resolved[entry.id] = url }
        }
        return resolved
    }

    /// Reads the saved link URL for a Bunkr link entry without downloading anything.
    func bunkrSourceURL(for entry: VaultEntry) async -> URL? {
        guard entry.kind == .link else { return nil }
        if let cached = bunkrSourceURLs[entry.id] { return cached }
        if nonBunkrLinkIDs.contains(entry.id) { return nil }
        let candidate: URL?
        if let declared = entry.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines), !declared.isEmpty {
            // Links record their target at import; decrypting every link in a
            // large folder on each visit only to re-read it stalled folder opens.
            candidate = URL(string: declared)
        } else {
            guard let fileURL = await previewURL(for: entry) else { return nil }
            candidate = await Task.detached(priority: .utility) {
                (try? String(contentsOf: fileURL, encoding: .utf8))
                    .flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }.value
        }
        guard let url = candidate,
              BunkrMediaService.isBunkrURL(url) || PixeldrainMediaService.isPixeldrainListURL(url) else {
            nonBunkrLinkIDs.insert(entry.id)
            return nil
        }
        bunkrSourceURLs[entry.id] = url
        return url
    }

    /// Downloads a single Bunkr album item into the folder that contains the link.
    /// The link entry itself is never replaced or removed.
    func downloadBunkrAlbumItem(_ item: BunkrAlbumItem, for entry: VaultEntry) async -> Bool {
        await downloadBunkrAlbumItem(item, for: entry, into: entry.folderID)
    }

    /// Downloads a single Bunkr album item into a chosen folder. A `nil`
    /// destination saves it at Storage home. Videos queue the given
    /// compression choice during this same import, mirroring the Photos
    /// pipeline, so an archived album is compressed as it is added.
    func downloadBunkrAlbumItem(
        _ item: BunkrAlbumItem,
        for entry: VaultEntry,
        into destinationFolderID: UUID?,
        compressionChoice: MediaCompressionChoice? = .storageDefault
    ) async -> Bool {
        guard entry.kind == .link,
              let sourceURL = await bunkrSourceURL(for: entry) else { return false }
        let task = Task { [weak self] in
            guard let self else { return false }
            return await self.performBunkrAlbumItemDownload(
                item: item,
                sourceURL: sourceURL,
                destinationFolderID: destinationFolderID,
                compressionChoice: compressionChoice
            )
        }
        bunkrDownloadTasks[item.id] = task
        let success = await task.value
        bunkrDownloadTasks[item.id] = nil
        return success
    }

    func downloadBunkrAlbumItems(
        _ items: [BunkrAlbumItem],
        for entry: VaultEntry,
        into destinationFolderID: UUID?,
        progress: @escaping @MainActor (Int) -> Void
    ) async -> Int {
        guard !items.isEmpty else { return 0 }
        let reporter = VaultProgressReporter()
        var completed = 0
        var succeeded = 0
        await VaultLocalImportScheduler.run(count: items.count) { index in
            guard !Task.isCancelled else { return }
            if await self.downloadBunkrAlbumItem(items[index], for: entry, into: destinationFolderID) {
                succeeded += 1
            }
            completed += 1
            if completed == items.count || reporter.shouldReport() {
                progress(completed)
            }
        }
        return succeeded
    }

    private func performBunkrAlbumItemDownload(
        item: BunkrAlbumItem,
        sourceURL: URL,
        destinationFolderID: UUID?,
        compressionChoice: MediaCompressionChoice?
    ) async -> Bool {
        await mediaDownloadLimiter.acquire(priority: .userInitiated)
        defer { Task { await mediaDownloadLimiter.release() } }
        guard let resolved = await BunkrDownloaderService.resolveDownloadInfo(for: item, sourceURL: sourceURL) else {
            errorMessage = "Couldn’t resolve \(item.name)."
            return false
        }

        var filename = VaultStore.sanitizedFileName(resolved.filename)
        if URL(fileURLWithPath: filename).pathExtension.isEmpty,
           !resolved.url.pathExtension.isEmpty {
            filename += "." + resolved.url.pathExtension
        }
        if manifest.entries.contains(where: {
            $0.deletedAt == nil
                && $0.folderID == destinationFolderID
                && $0.originalName.caseInsensitiveCompare(filename) == .orderedSame
        }) {
            statusMessage = "Already saved \(filename)."
            return true
        }

        let operationID = entryTransferState.log(
            "Downloading \(filename)",
            detail: "Bunkr • " + (resolved.url.host ?? "media"),
            progress: 0,
            systemImage: "arrow.down.circle",
            cancellation: { [weak self] in self?.bunkrDownloadTasks[item.id]?.cancel() }
        )
        let onProgress = operationProgressHandler(for: operationID)
        guard let downloaded = await VaultMediaDownloadService.download(
            from: resolved.url,
            headers: BunkrDownloaderService.downloadHeaders(sourceURL: sourceURL),
            maxAttempts: 3,
            onProgress: onProgress
        ) else {
            if Task.isCancelled {
                entryTransferState.finishCancellation(operationID)
                return false
            }
            let error = VaultOperationError.downloadFailed(filename)
            entryTransferState.fail(operationID, error: error)
            errorMessage = "Couldn’t download \(filename)."
            return false
        }
        defer { downloaded.remove() }

        do {
            guard try await importDownloadedBunkrFile(
                downloadedURL: downloaded.url,
                originalName: filename,
                destinationFolderID: destinationFolderID,
                capturedSourceURL: item.pageURL.absoluteString,
                compressionChoice: compressionChoice
            ) else {
                entryTransferState.complete(operationID, label: "Skipped \(filename)", detail: "Storage changed before the item was saved")
                return false
            }
            entryTransferState.complete(
                operationID,
                label: "Downloaded \(filename)",
                detail: ByteCountFormatter.string(fromByteCount: downloaded.byteCount, countStyle: .file)
            )
            statusMessage = "Saved \(filename)."
            return true
        } catch {
            entryTransferState.fail(operationID, error: error)
            errorMessage = "Couldn’t save \(filename): \(error.localizedDescription)"
            return false
        }
    }

    private func importDownloadedBunkrFile(
        downloadedURL: URL,
        originalName: String,
        destinationFolderID: UUID?,
        capturedSourceURL: String,
        compressionChoice: MediaCompressionChoice?
    ) async throws -> Bool {
        guard let folderURL, let key else { throw VaultError.missingKey }
        await importGate.acquire(priority: .background)
        defer { Task { await importGate.release() } }

        let currentManifest = manifest
        let saved = try await performPreparedImport(baseline: currentManifest, folderURL: folderURL, key: key) {
            try VaultStore.importFile(
                at: downloadedURL,
                folderURL: folderURL,
                key: key,
                currentManifest: currentManifest,
                destinationFolderID: destinationFolderID,
                persistManifest: false,
                originalName: originalName,
                capturedSourceURL: capturedSourceURL,
                compressionChoice: compressionChoice
            )
        }
        manifest = saved
        scheduleICloudUploadMonitoring()
        return true
    }

    /// Downloads Instagram media with Referer header (required for CDN access).
    /// Uses WKWebView's cookie store for URLs that need authentication.
    private func downloadInstagramMedia(
        url: URL,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async -> VaultDownloadedFile? {
        await VaultMediaDownloadService.download(
            from: url,
            headers: [
                "Referer": "https://www.instagram.com/",
                "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
            ],
            onProgress: onProgress
        )
    }

    private func mediaPayload(data: Data, response: URLResponse, sourceURL: URL) -> ImportPayload? {
        let declaredType: UTType
        if let mimeType = response.mimeType, let mimeTypeValue = UTType(mimeType: mimeType) {
            declaredType = mimeTypeValue
        } else {
            declaredType = .data
        }
        let type = SharedContentSniffer.infer(
            data: data,
            declaredType: declaredType,
            suggestedName: response.suggestedFilename ?? sourceURL.lastPathComponent
        )
        guard type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .video) else {
            return nil
        }
        let ext = type.preferredFilenameExtension ?? (sourceURL.pathExtension.isEmpty ? "data" : sourceURL.pathExtension)
        var name = response.suggestedFilename ?? sourceURL.deletingPathExtension().lastPathComponent
        if name.isEmpty || name == "/" { name = "Shared-Media-\(UUID().uuidString.prefix(8))" }
        if URL(fileURLWithPath: name).pathExtension.isEmpty { name += ".\(ext)" }
        return ImportPayload(data: data, originalName: name, contentType: type, kind: VaultStore.kind(for: type))
    }

    private func extractMediaURLs(from html: String) -> [URL] {
        let patterns = [
            #"(?:property|name)=[\"'](?:og:video(?::url)?|twitter:player:stream|og:image|twitter:image(?::src)?)[\"'][^>]*content=[\"']([^\"']+)[\"']"#,
            #"content=[\"']([^\"']+)[\"'][^>]*(?:property|name)=[\"'](?:og:video(?::url)?|twitter:player:stream|og:image|twitter:image(?::src)?)[\"']"#
        ]
        var results: [URL] = []
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(html.startIndex..<html.endIndex, in: html)
            for match in regex.matches(in: html, range: range) {
                guard let capture = Range(match.range(at: 1), in: html) else { continue }
                let decoded = String(html[capture])
                    .replacingOccurrences(of: "&amp;", with: "&")
                    .replacingOccurrences(of: "&#x2F;", with: "/")
                    .replacingOccurrences(of: "&quot;", with: "\"")
                if let mediaURL = URL(string: decoded), !results.contains(mediaURL) { results.append(mediaURL) }
            }
        }
        return results
    }

}
