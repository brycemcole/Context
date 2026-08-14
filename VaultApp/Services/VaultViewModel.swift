import CryptoKit
import AVFoundation
import Foundation
import LinkPresentation
import QuickLookThumbnailing
import UIKit
import UniformTypeIdentifiers
import ZIPFoundation

private struct BoundedCache<Key: Hashable, Value> {
    private(set) var storage: [Key: Value] = [:]
    private var recency: [Key] = []
    let limit: Int

    mutating func value(for key: Key) -> Value? {
        guard let value = storage[key] else { return nil }
        recency.removeAll { $0 == key }
        recency.append(key)
        return value
    }

    @discardableResult
    mutating func insert(_ value: Value, for key: Key) -> Value? {
        recency.removeAll { $0 == key }
        recency.append(key)
        let replaced = storage.updateValue(value, forKey: key)
        guard storage.count > limit, let oldest = recency.first else { return replaced }
        recency.removeFirst()
        return storage.removeValue(forKey: oldest)
    }

    @discardableResult
    mutating func removeValue(forKey key: Key) -> Value? {
        recency.removeAll { $0 == key }
        return storage.removeValue(forKey: key)
    }

    var values: [Value] { Array(storage.values) }

    mutating func removeAll() {
        storage.removeAll(keepingCapacity: false)
        recency.removeAll(keepingCapacity: false)
    }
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

    func acquire(priority: VaultThumbnailLoadPriority) async -> Bool {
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
                    sequence: nextSequence,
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

private actor VaultThumbnailPipeline {
    private let workGate = VaultThumbnailWorkGate(limit: 3)
    private var activeWork: [UUID: Task<URL?, Error>] = [:]

    func createPreview(
        for entry: VaultEntry,
        folderURL: URL,
        key: SymmetricKey,
        priority: VaultThumbnailLoadPriority
    ) async throws -> URL? {
        guard await workGate.acquire(priority: priority) else { throw CancellationError() }

        let requestID = UUID()
        let work = Task.detached(priority: priority.taskPriority) {
            try Task.checkCancellation()
            return try Self.createPreviewSynchronously(for: entry, folderURL: folderURL, key: key)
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
        key: SymmetricKey
    ) throws -> URL? {
        guard entry.thumbnailBlobName != nil else { return nil }
        return try VaultStore.decryptedThumbnailURL(for: entry, folderURL: folderURL, key: key)
    }
}

private actor VaultImportGate {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            locked = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

private actor VaultConcurrencyLimiter {
    private let limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = max(1, limit) }

    func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            active = max(0, active - 1)
        } else {
            waiters.removeFirst().resume()
        }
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

    static func build(
        folders: [VaultFolder],
        unlockedFolderIDs: Set<UUID>
    ) -> VaultVisibilityIndex {
        let foldersByID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
        var hidden: Set<UUID> = []
        var concealed: Set<UUID> = []
        var aggregateVisible: Set<UUID> = []

        for folder in folders {
            var current: VaultFolder? = folder
            var visited = Set<UUID>()
            var isHidden = false
            var isConcealed = false
            var isAggregateVisible = true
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
                current = value.parentID.flatMap { foldersByID[$0] }
            }
            if isHidden { hidden.insert(folder.id) }
            if isConcealed { concealed.insert(folder.id) }
            if isAggregateVisible { aggregateVisible.insert(folder.id) }
        }

        return VaultVisibilityIndex(
            hiddenFolderIDs: hidden,
            concealedFolderIDs: concealed,
            aggregateVisibleFolderIDs: aggregateVisible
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

    static func build(
        manifest: VaultManifest,
        unlockedFolderIDs: Set<UUID>
    ) -> VaultLibraryDisplayIndexSnapshot? {
        let folders = manifest.folders ?? []
        let foldersByID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
        let entriesByID = Dictionary(uniqueKeysWithValues: manifest.entries.map { ($0.id, $0) })
        let childFolderIDsByParent = Dictionary(grouping: folders.compactMap { folder in
            folder.parentID.map { ($0, folder.id) }
        }, by: { $0.0 }).mapValues { $0.map(\.1) }

        guard !Task.isCancelled else { return nil }
        var counts: [UUID: Int] = [:]
        var byteCounts: [UUID: Int64] = [:]
        var groupedEntries: [UUID: [VaultEntry]] = [:]
        for (offset, entry) in manifest.entries.enumerated() where entry.deletedAt == nil {
            if offset.isMultiple(of: 64), Task.isCancelled { return nil }
            if let folderID = entry.folderID {
                counts[folderID, default: 0] += 1
                byteCounts[folderID, default: 0] += entry.plainByteCount
                groupedEntries[folderID, default: []].append(entry)
            }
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
            folderPlainByteCounts: byteCounts
        )
    }
}

struct VaultLibrarySearchIndexSnapshot: Sendable {
    /// Field-split searchable projection. This is intentionally separate from
    /// the display index: OCR and transcript normalization can be substantially
    /// more expensive than grouping the entries needed for the first frame.
    let searchDocumentsByID: [UUID: VaultSearchDocument]
    /// Tags from entries that may appear in aggregate views. Keeping this
    /// privacy-filtered prevents suggestions from revealing concealed folders.
    let visibleTagCounts: [String: Int]

    static func build(
        manifest: VaultManifest,
        displayIndex: VaultLibraryDisplayIndexSnapshot
    ) -> VaultLibrarySearchIndexSnapshot? {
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
        var visibleTagCounts: [String: Int] = [:]
        searchDocuments.reserveCapacity(manifest.entries.count)
        for (offset, entry) in manifest.entries.enumerated() {
            if offset.isMultiple(of: 64), Task.isCancelled { return nil }
            guard entry.deletedAt == nil, !entry.ephemeralDuplicate else { continue }
            let mayAppearInAggregate = entry.folderID.map(
                displayIndex.visibility.aggregateVisibleFolderIDs.contains
            ) ?? true
            guard mayAppearInAggregate else { continue }

            searchDocuments[entry.id] = VaultSearchDocument.make(
                entry: entry,
                folderPath: folderPath(for: entry.folderID)
            )
            for tag in entry.tags ?? [] {
                let normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !normalized.isEmpty else { continue }
                visibleTagCounts[normalized, default: 0] += 1
            }
        }

        guard !Task.isCancelled else { return nil }
        return VaultLibrarySearchIndexSnapshot(
            searchDocumentsByID: searchDocuments,
            visibleTagCounts: visibleTagCounts
        )
    }
}

struct VaultLibraryIndexSnapshot: Sendable {
    let displayIndex: VaultLibraryDisplayIndexSnapshot
    let searchIndex: VaultLibrarySearchIndexSnapshot

    var entriesByID: [UUID: VaultEntry] { displayIndex.entriesByID }
    var searchDocumentsByID: [UUID: VaultSearchDocument] { searchIndex.searchDocumentsByID }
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
    static func entries(
        for folder: VaultFolder,
        activeEntriesByFolderID: [UUID: [VaultEntry]],
        childFolderIDsByParent: [UUID: [UUID]],
        aggregateVisibleFolderIDs: Set<UUID>
    ) -> [VaultEntry] {
        let directEntries = activeEntriesByFolderID[folder.id, default: []]
        guard folder.parentID == nil,
              folder.name.caseInsensitiveCompare("Input") == .orderedSame else {
            return directEntries
        }

        var result = directEntries
        var pending = childFolderIDsByParent[folder.id, default: []]
        var visited: Set<UUID> = [folder.id]
        while let folderID = pending.popLast() {
            guard visited.insert(folderID).inserted,
                  aggregateVisibleFolderIDs.contains(folderID) else { continue }
            result.append(contentsOf: activeEntriesByFolderID[folderID, default: []])
            pending.append(contentsOf: childFolderIDsByParent[folderID, default: []])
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

        let id: UUID
        let timestamp = Date()
        var label: String
        var detail: String
        var state: State
        var progress: Double? = nil
        var currentItemName: String? = nil
        var previewURL: URL? = nil
        var systemImage = "arrow.triangle.2.circlepath"

        var isError: Bool { state == .failed }
        var isActive: Bool { state == .running }
    }
    @Published var operations: [Operation] = []
    @Published var activeOperationCount: Int = 0
    private var cancellationHandlers: [UUID: () -> Void] = [:]
    private var cancelledOperationIDs: Set<UUID> = []

    @discardableResult
    func log(
        _ label: String,
        detail: String = "",
        isError: Bool = false,
        progress: Double? = nil,
        currentItemName: String? = nil,
        previewURL: URL? = nil,
        systemImage: String = "arrow.triangle.2.circlepath",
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
            systemImage: systemImage
        )
        operations.append(op)
        if operations.count > 50 { operations.removeFirst(operations.count - 50) }
        if !isError {
            activeOperationCount += 1
            cancellationHandlers[id] = cancellation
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

    func complete(_ label: String, detail: String = "") {
        operations.append(Operation(id: UUID(), label: "✓ \(label)", detail: detail, state: .completed, systemImage: "checkmark.circle.fill"))
        if operations.count > 50 { operations.removeFirst(operations.count - 50) }
        activeOperationCount = max(0, activeOperationCount - 1)
    }

    func complete(_ id: UUID, label: String? = nil, detail: String = "") {
        guard let index = operations.firstIndex(where: { $0.id == id && $0.isActive }) else { return }
        operations[index].state = .completed
        operations[index].label = "✓ \(label ?? operations[index].label)"
        operations[index].progress = 1
        if !detail.isEmpty { operations[index].detail = detail }
        cancellationHandlers[id] = nil
        activeOperationCount = max(0, activeOperationCount - 1)
    }

    func fail(_ label: String, error: Error) {
        let msg = error.localizedDescription
        operations.append(Operation(id: UUID(), label: "✗ \(label)", detail: msg, state: .failed, systemImage: "exclamationmark.triangle.fill"))
        if operations.count > 50 { operations.removeFirst(operations.count - 50) }
        activeOperationCount = max(0, activeOperationCount - 1)
    }

    func fail(_ id: UUID, error: Error) {
        guard let index = operations.firstIndex(where: { $0.id == id && $0.isActive }) else { return }
        operations[index].state = .failed
        operations[index].label = "✗ \(operations[index].label)"
        operations[index].detail = error.localizedDescription
        cancellationHandlers[id] = nil
        activeOperationCount = max(0, activeOperationCount - 1)
    }

    func canCancel(_ id: UUID) -> Bool { cancellationHandlers[id] != nil }

    func isCancellationRequested(_ id: UUID) -> Bool { cancelledOperationIDs.contains(id) }

    func cancel(_ id: UUID) {
        guard let cancellation = cancellationHandlers.removeValue(forKey: id),
              let index = operations.firstIndex(where: { $0.id == id && $0.isActive }) else { return }
        cancelledOperationIDs.insert(id)
        cancellation()
        operations[index].state = .cancelled
        operations[index].label = "Cancelled: \(operations[index].label)"
        activeOperationCount = max(0, activeOperationCount - 1)
    }

    func cancelAll() {
        for id in Array(cancellationHandlers.keys) { cancel(id) }
    }

    func clearCompleted() {
        let removedIDs = Set(operations.filter { !$0.isActive }.map(\.id))
        operations.removeAll { !$0.isActive }
        cancelledOperationIDs.subtract(removedIDs)
    }
}

@MainActor
final class VaultViewModel: ObservableObject {
    private enum PendingUndo {
        case trash(Set<UUID>)
        case move([UUID: UUID?])
        case favoriteEntry(UUID, Bool)
        case favoriteFolder(UUID, Bool)
    }

    @Published private(set) var folderURL: URL?
    @Published private(set) var storageKind: VaultStorageKind?
    @Published private(set) var hasVault = false
    @Published private(set) var isUnlocked = false
    @Published private(set) var manifest: VaultManifest = .empty {
        didSet {
            refreshVisibilityIndex()
            // Tag suggestions are privacy-sensitive. Drop the prior projection
            // immediately whenever folder or entry metadata changes, then refill
            // it from the new visibility-aware search stage.
            tagCounts.removeAll(keepingCapacity: true)
            if !isApplyingPreparedLibraryIndex { scheduleRebuildLibraryIndex() }
        }
    }
    @Published private(set) var libraryRevision = 0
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
    @Published private(set) var selectedFolderID: UUID?
    @Published private(set) var unlockedFolderIDs: Set<UUID> = [] {
        didSet {
            refreshVisibilityIndex()
            tagCounts.removeAll(keepingCapacity: true)
            scheduleRebuildLibraryIndex()
        }
    }
    @Published var errorMessage: String?
    @Published var statusMessage: String?
    @Published private(set) var requiresSessionAuthentication = false
    @Published private(set) var recoveryCode: String?
    @Published private(set) var healthReport: VaultHealthReport?
    @Published private(set) var integrityReport: VaultIntegrityReport?
    @Published private(set) var isVerifyingIntegrity = false
    @Published private(set) var integrityProgress: Double?
    @Published private(set) var storageBreakdown: VaultStorageBreakdown?
    @Published private(set) var isExportingBackup = false
    @Published private(set) var backupProgress: Double?
    @Published private(set) var undoLabel: String?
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

    private var config: VaultConfig?
    private var key: SymmetricKey?
    /// The active vault directory is always local app storage. In iCloud
    /// mode this is the background mirror target, never the import path.
    private var cloudFolderURL: URL?
    private var previewCache = BoundedCache<UUID, URL>(limit: 12)
    private var previewRequestTasks: [UUID: Task<URL, Error>] = [:]
    private var thumbnailCache = BoundedCache<UUID, URL>(limit: 160)
    private var comicPageCache = BoundedCache<String, URL>(limit: 48)
    private var comicPagePathsCache = BoundedCache<UUID, [String]>(limit: 12)
    private var comicPagePathsRequestTasks: [UUID: Task<[String], Error>] = [:]
    private var comicPageRequestTasks: [String: Task<URL?, Never>] = [:]
    private let comicPageWorkGate = VaultThumbnailWorkGate(limit: 1)
    private var thumbnailBackfillTasks: [UUID: Task<Void, Never>] = [:]
    private var thumbnailBackfillCancellationTasks: [UUID: Task<Void, Never>] = [:]
    private var linkMetadataFetches: Set<UUID> = []
    private var linkMetadataRetryAfter: [UUID: Date] = [:]
    private var entriesByID: [UUID: VaultEntry] = [:]
    private var searchDocumentsByID: [UUID: VaultSearchDocument] = [:]
    private(set) var tagCounts: [String: Int] = [:]
    private var activeEntriesByFolderID: [UUID: [VaultEntry]] = [:]
    private var foldersByID: [UUID: VaultFolder] = [:]
    private var childFolderIDsByParent: [UUID: [UUID]] = [:]
    private var hiddenHierarchyFolderIDs: Set<UUID> = []
    private var concealedHierarchyFolderIDs: Set<UUID> = []
    private var aggregateVisibleFolderIDs: Set<UUID> = []
    private(set) var folderItemCounts: [UUID: Int] = [:]
    private var folderPlainByteCounts: [UUID: Int64] = [:]
    private var libraryIndexTask: Task<Void, Never>?
    private var libraryIndexGeneration = 0
    private var isApplyingPreparedLibraryIndex = false
    private var uploadMonitorTask: Task<Void, Never>?
    private var entryUploadMonitorTask: Task<Void, Never>?
    private var cloudSyncTask: Task<Void, Never>?
    private var cloudSyncGeneration = 0
    private let thumbnailPipeline = VaultThumbnailPipeline()
    private let thumbnailBackfillLimiter = VaultConcurrencyLimiter(limit: 1)
    private let importGate = VaultImportGate()
    private let backgroundLinkCommitGate = VaultImportGate()
    private let linkMetadataLimiter = VaultConcurrencyLimiter(limit: 4)
    private let mediaDownloadLimiter = VaultConcurrencyLimiter(limit: 2)
    private let cloudHydrationLimiter = VaultConcurrencyLimiter(limit: 2)
    private let ocrWorkLimiter = VaultConcurrencyLimiter(limit: 1)
    private let xRequestLimiter = VaultConcurrencyLimiter(limit: 1)
    private let xRequestPacer = VaultRequestPacer(minimumInterval: .seconds(3))
    private let manifestWriter = VaultManifestWriter()
    private var manifestGeneration = 0
    private var deferredManifestSaveTask: Task<Void, Never>?
    private var foregroundInboxRetryTask: Task<Void, Never>?
    private var activationInFlight = false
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
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-ui-testing") || arguments.contains("-ui-testing-content") {
            configureUITestFixture(includeContent: arguments.contains("-ui-testing-content"))
            isRestoringVault = false
            return
        }
        useDefaultICloudLocation()
    }

    func dismissStatusMessage(ifMatching expected: String? = nil) {
        guard expected == nil || statusMessage == expected else { return }
        statusMessage = nil
        pendingUndo = nil
        undoLabel = nil
    }

    func undoLastAction() {
        guard let action = pendingUndo else { return }
        pendingUndo = nil
        undoLabel = nil
        switch action {
        case .trash(let ids):
            restoreFromTrash(ids: ids)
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
    }

    var duplicateReviewEntries: [VaultEntry] {
        manifest.entries.filter { $0.deletedAt == nil && $0.ephemeralDuplicate }
    }

    func changePIN(current: String, new: String, confirmation: String) async -> Bool {
        guard new == confirmation else {
            errorMessage = VaultError.passphrasesDoNotMatch.localizedDescription
            return false
        }
        guard let folderURL else { return false }
        isBusy = true
        defer { isBusy = false }
        do {
            let changed = try await Task.detached(priority: .userInitiated) {
                try VaultStore.changePassphrase(in: folderURL, currentPassphrase: current, newPassphrase: new)
            }.value
            config = changed.0
            key = changed.1
            try? VaultAutomaticUnlock.save(changed.1)
            statusMessage = "PIN changed securely."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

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
            return result.1
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func clearDisplayedRecoveryCode() { recoveryCode = nil }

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

        var results: [VaultLinkHealthService.Result] = []
        for entry in candidates {
            guard !Task.isCancelled else { break }
            if let result = await VaultLinkHealthService.check(entry) {
                results.append(result)
            }
        }
        guard !results.isEmpty else { return }

        var updated = manifest
        let now = Date()
        var changed = false
        for result in results {
            guard let index = updated.entries.firstIndex(where: { $0.id == result.entryID }) else { continue }
            updated.entries[index].linkLastCheckedAt = now
            updated.entries[index].linkLastStatusCode = result.statusCode
            updated.entries[index].linkIsUnreachable = result.isUnreachable ? true : nil
            changed = true
        }
        guard changed else { return }
        updated.updatedAt = now
        manifest = updated
        persistCurrentManifestInBackground()
    }

    var unreachableLinkCount: Int {
        manifest.entries.filter { $0.deletedAt == nil && $0.unreachableLink }.count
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
        await permanentlyDelete(ids: expired)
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
            errorMessage = error.localizedDescription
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
            _ = try VaultStore.createVault(in: root, passphrase: "123456")
            let unlocked = try VaultStore.unlockVault(in: root, passphrase: "123456")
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
                    iconName: "lock.folder.fill",
                    isPrivate: true,
                    pinHash: Data(lockedDigest).base64EncodedString()
                )
                manifest.folders = [parent, first, second, manga, comicSeries, hidden, locked]
                let requestedGridCount = ProcessInfo.processInfo.environment["UI_TEST_SCROLL_GRID_COUNT"].flatMap(Int.init) ?? 2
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
                    for entryIndex in manifest.entries.indices where manifest.entries[entryIndex].folderID == parent.id {
                        manifest.entries[entryIndex].isFavorite = true
                    }
                }
            }
            hasVault = true
            isUnlocked = true
            if ProcessInfo.processInfo.environment["UI_TEST_LIBRARY_REVISION_PULSE"] == "1" {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    guard let self else { return }
                    var refreshed = self.manifest
                    refreshed.updatedAt = Date()
                    self.manifest = refreshed
                }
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

    var currentFolders: [VaultFolder] { manifest.folders ?? [] }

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

    /// Pre-computed entries for a specific folder (avoids scanning all entries).
    func activeEntries(in folderID: UUID) -> [VaultEntry] {
        activeEntriesByFolderID[folderID] ?? []
    }

    /// Input is an inbox rollup: its source subfolders refine the same collection,
    /// so the parent shows every visible descendant without rescanning the manifest.
    func activeEntriesForDisplay(in folderID: UUID) -> [VaultEntry] {
        guard let folder = foldersByID[folderID] else { return [] }
        return VaultFolderDisplayEntries.entries(
            for: folder,
            activeEntriesByFolderID: activeEntriesByFolderID,
            childFolderIDsByParent: childFolderIDsByParent,
            aggregateVisibleFolderIDs: aggregateVisibleFolderIDs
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

    var trashedEntries: [VaultEntry] {
        manifest.entries.filter { $0.deletedAt != nil }.sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
    }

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

    func forgetFolder() {
        clearLocalVaultAccess()
    }

    private func clearLocalVaultAccess() {
        clearPreviewCache()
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

    func createVault(passphrase: String, confirmation: String) {
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                try validatePIN(passphrase)
                guard passphrase == confirmation else { throw VaultError.passphrasesDoNotMatch }
                guard let folderURL else { throw VaultError.missingFolder }
                let unlocked = try await Task.detached(priority: .userInitiated) {
                    _ = try VaultStore.createVault(in: folderURL, passphrase: passphrase)
                    return try VaultStore.unlockVault(in: folderURL, passphrase: passphrase)
                }.value
                await finishUnlock(unlocked, message: "Storage created.")
                await reconcileTrashStorage()
                await repairOpaqueMediaEntries()
                await drainSharedInbox()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func unlock(passphrase: String) {
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                try validatePIN(passphrase)
                if VaultDuressPIN.matches(passphrase) {
                    clearLocalVaultAccess()
                    statusMessage = "Choose a storage location to get started."
                    return
                }
                guard let folderURL else { throw VaultError.missingFolder }
                let unlocked = try await Task.detached(priority: .userInitiated) {
                    try VaultStore.unlockVault(in: folderURL, passphrase: passphrase)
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
        message: String? = nil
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
        hasVault = true
        isRestoringVault = false
        isWaitingForAutomaticUnlock = false
        try? VaultAutomaticUnlock.save(unlocked.1)
        statusMessage = message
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
        // Defer expensive migrations to after first frame renders
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 100_000_000) // 100ms — let UI draw first
            migrateMangaLibraryIfNeeded()
            migrateBooksLibraryIfNeeded()
            migrateSystemLibraryVisibilityIfNeeded()
            await migrateExistingSocialLinksIfNeeded()
        }
    }

    func unlockWithFaceID() async {
        guard !isUnlocked, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            errorMessage = nil
            guard let folderURL else { throw VaultError.missingFolder }
            let biometricKey = try await VaultBiometrics.load()
            let unlocked = try await Task.detached(priority: .userInitiated) {
                try VaultStore.unlockVault(in: folderURL, key: biometricKey)
            }.value
            await finishUnlock(unlocked, message: "Unlocked with Face ID.")
            await reconcileTrashStorage()
            await repairOpaqueMediaEntries()
            await drainSharedInbox()
        } catch {
            isRestoringVault = false
            isWaitingForAutomaticUnlock = false
            statusMessage = "Enter your PIN to unlock."
        }
    }

    private func unlockAutomatically() async -> Bool {
        guard !isUnlocked, !isBusy, let folderURL else { return false }
        do {
            let automaticKey = try VaultAutomaticUnlock.load()
            let unlocked = try await Task.detached(priority: .userInitiated) {
                try VaultStore.unlockVault(in: folderURL, key: automaticKey)
            }.value
            // Automatic unlock is the normal launch path. Keep it quiet so the
            // transient status banner does not appear every time the app opens.
            await finishUnlock(unlocked)
            await reconcileTrashStorage()
            await repairOpaqueMediaEntries()
            await drainSharedInbox()
            return true
        } catch {
            return false
        }
    }

    func applicationDidBecomeActive() async {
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
        } else if hasVault {
            // Existing installations may have only the old Face ID-protected
            // key. Use it once to migrate; every later launch is automatic.
            if !(await unlockAutomatically()) {
                await unlockWithFaceID()
            }
        } else {
            isRestoringVault = false
            isWaitingForAutomaticUnlock = false
        }
    }

    func applicationDidEnterBackground() {
        hiddenFolderBackgroundedAt = isHiddenFolderSelected ? Date() : nil
        sessionBackgroundedAt = isUnlocked ? Date() : nil
        idleLockTask?.cancel()
        idleLockTask = nil
        flushPendingManifestPersistence()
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

    func configureDuressPIN(currentPIN: String, duressPIN: String, confirmation: String) async -> Bool {
        do {
            try validatePIN(currentPIN)
            try validatePIN(duressPIN)
            guard duressPIN == confirmation else { throw VaultError.passphrasesDoNotMatch }
            guard duressPIN != currentPIN else {
                errorMessage = "The duress PIN must be different from your storage PIN."
                return false
            }
            guard let folderURL else { throw VaultError.missingFolder }
            _ = try await Task.detached(priority: .userInitiated) {
                try VaultStore.unlockVault(in: folderURL, passphrase: currentPIN)
            }.value
            try VaultDuressPIN.save(duressPIN)
            statusMessage = "Duress PIN enabled."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func removeDuressPIN() {
        VaultDuressPIN.remove()
        statusMessage = "Duress PIN removed."
    }

    func validateSessionPIN(_ pin: String) async -> Bool {
        guard isUnlocked, let folderURL else { return false }
        do {
            try validatePIN(pin)
            _ = try await Task.detached(priority: .userInitiated) {
                try VaultStore.unlockVault(in: folderURL, passphrase: pin)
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
        clearPreviewCache()
        clearSearchIndex()
        key = nil
        isUnlocked = false
        isWaitingForAutomaticUnlock = false
        idleLockTask?.cancel()
        idleLockTask = nil
        sessionBackgroundedAt = nil
        lastInteractionAt = nil
        manifest = .empty
        selectedFolderID = nil
        unlockedFolderIDs.removeAll()
        statusMessage = "Storage locked."
    }

    @discardableResult
    func importDocumentURLs(_ urls: [URL], destinationFolderID: UUID? = nil) async -> Bool {
        guard !urls.isEmpty else { return false }
        await importGate.acquire()
        defer { Task { await importGate.release() } }
        guard let folderURL, let key else { return false }

        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        let importOperationID = entryTransferState.log(
            "Importing \(urls.count) item(s)",
            detail: "Preparing the first item",
            progress: 0,
            currentItemName: urls.first?.lastPathComponent,
            previewURL: urls.first,
            systemImage: "doc.fill",
            cancellation: {}
        )
        let existingIDs = Set(manifest.entries.map(\.id))
        let resolvedDestinationFolderID = destinationFolderID ?? selectedFolderID
        let total = urls.count
        var imported = 0
        var failedNames: [String] = []

        for (index, url) in urls.enumerated() {
            guard !Task.isCancelled, !entryTransferState.isCancellationRequested(importOperationID) else { break }
            let itemNumber = index + 1
            entryTransferState.update(
                importOperationID,
                detail: "Encrypting item \(itemNumber) of \(total)",
                progress: Double(index) / Double(total),
                currentItemName: url.lastPathComponent,
                previewURL: url
            )
            let previousIDs = Set(manifest.entries.map(\.id))
            transferProgress = Double(index) / Double(total)
            syncStatus = "Encrypting item \(itemNumber) of \(total)"

            var savedManifest: VaultManifest?
            var failed = false
            for _ in 0..<3 where savedManifest == nil && !failed {
                let currentManifest = manifest
                manifestGeneration += 1
                let generation = manifestGeneration
                do {
                    savedManifest = try await manifestWriter.perform(generation: generation) {
                        try VaultStore.importFile(
                            at: url,
                            folderURL: folderURL,
                            key: key,
                            currentManifest: currentManifest,
                            destinationFolderID: resolvedDestinationFolderID,
                            sourceApplication: "Files"
                        )
                    }
                } catch {
                    failed = true
                    failedNames.append(url.lastPathComponent)
                }
            }

            guard let savedManifest else {
                if !failed {
                    failedNames.append(url.lastPathComponent)
                }
                continue
            }

            manifest = savedManifest
            let newIDs = Set(savedManifest.entries.map(\.id)).subtracting(previousIDs)
            if !newIDs.isEmpty {
                imported += 1
            }
            transferProgress = Double(itemNumber) / Double(total)
            statusMessage = "Imported \(imported) of \(total) item\(total == 1 ? "" : "s")"
        }

        // Each file has already been committed and published above. Keep the
        // post-import routing/naming pass after the queue so it cannot race the
        // next file's manifest snapshot.
        routeNewReadingEntriesToBooks(previousIDs: existingIDs)
        let duplicateCount = manifest.entries.filter { !existingIDs.contains($0.id) && $0.ephemeralDuplicate }.count
        let newCount = max(0, imported - duplicateCount)

        statusMessage = duplicateCount == 0
            ? "Imported \(newCount) of \(urls.count) item\(urls.count == 1 ? "" : "s") sequentially."
            : "Imported \(newCount) new item\(newCount == 1 ? "" : "s"); \(duplicateCount) duplicate\(duplicateCount == 1 ? "" : "s") staged temporarily."
        if entryTransferState.isCancellationRequested(importOperationID) {
            statusMessage = "Import stopped after \(imported) of \(urls.count) items."
        } else if imported > 0 {
            entryTransferState.complete(importOperationID, label: "Import done", detail: "\(newCount) of \(urls.count) imported sequentially")
        } else {
            entryTransferState.fail(importOperationID, error: URLError(.cannotWriteToFile))
        }
        if !failedNames.isEmpty {
            let sample = failedNames.prefix(3).joined(separator: ", ")
            entryTransferState.fail("Import failures", error: URLError(.cannotWriteToFile))
            errorMessage = "\(failedNames.count) item\(failedNames.count == 1 ? "" : "s") could not be imported: \(sample)\(failedNames.count > 3 ? "…" : "")"
        }
        transferProgress = nil
        syncStatus = localSaveStatus()
        let newIDs = Set(manifest.entries.filter { !$0.ephemeralDuplicate }.map(\.id)).subtracting(existingIDs)
        scheduleEntryUploadMonitoring(newIDs)
        Task { await applyAutomaticNames(to: newIDs, destinationFolderID: resolvedDestinationFolderID) }
        return imported > 0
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
            errorMessage = "No CBZ files were found in that folder."
            return
        }

        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        let startingManifest = manifest
        transferProgress = 0.05
        syncStatus = "Importing \(archives.count) manga files in background"
        let sourceFolderName = directory.lastPathComponent
        let result = await Task.detached(priority: .userInitiated) {
            MangaImportPipeline.importArchives(
                archives,
                sourceFolderName: sourceFolderName,
                folderURL: folderURL,
                key: key,
                startingManifest: startingManifest
            )
        }.value
        manifest = result.manifest
        let imported = result.imported
        let duplicates = result.duplicates
        let failures = result.failures
        transferProgress = nil
        statusMessage = duplicates == 0
            ? "Imported \(imported) manga chapter\(imported == 1 ? "" : "s") into series folders."
            : "Imported \(imported) missing chapter\(imported == 1 ? "" : "s"); \(duplicates) duplicate\(duplicates == 1 ? "" : "s") staged temporarily."
        if !failures.isEmpty { errorMessage = "Could not import: \(failures.prefix(3).joined(separator: ", "))" }
        syncStatus = localSaveStatus("Manga saved")
    }

    @discardableResult
    func importPayloads(_ payloads: [ImportPayload]) async -> Bool {
        await importPayloads(payloads, destinationFolderID: selectedFolderID)
    }

    @discardableResult
    func importPayloads(
        _ payloads: [ImportPayload],
        destinationFolderID: UUID?,
        restorationFolders: [VaultFolder] = []
    ) async -> Bool {
        guard !payloads.isEmpty else { return false }
        await importGate.acquire()
        defer { Task { await importGate.release() } }
        guard let folderURL, let key else { return false }
        transferProgress = 0.05
        isBusy = true
        defer {
            isBusy = false
            transferProgress = nil
        }
        errorMessage = nil
        let existingIDs = Set(manifest.entries.map(\.id))
        var importedCount = 0
        var failedNames: [String] = []

        for (index, payload) in payloads.enumerated() {
            guard !Task.isCancelled else { break }
            var savedManifest: VaultManifest?
            var failed = false
            for _ in 0..<3 where savedManifest == nil && !failed {
                let currentManifest = manifest
                manifestGeneration += 1
                let generation = manifestGeneration
                do {
                    savedManifest = try await manifestWriter.perform(generation: generation) {
                        try VaultStore.importPayloads(
                            [payload],
                            folderURL: folderURL,
                            key: key,
                            currentManifest: currentManifest,
                            destinationFolderID: destinationFolderID,
                            restorationFolders: restorationFolders
                        )
                    }
                } catch {
                    failed = true
                }
            }

            guard let savedManifest else {
                failedNames.append(payload.originalName)
                continue
            }

            manifest = savedManifest
            importedCount += 1
            transferProgress = Double(index + 1) / Double(payloads.count)
            statusMessage = "Imported \(importedCount) of \(payloads.count) item\(payloads.count == 1 ? "" : "s")"
        }

        let duplicateCount = manifest.entries.filter { !existingIDs.contains($0.id) && $0.ephemeralDuplicate }.count
        let newCount = max(0, importedCount - duplicateCount)
        statusMessage = duplicateCount == 0
            ? "Imported \(newCount) item\(newCount == 1 ? "" : "s") sequentially."
            : "Imported \(newCount) new item\(newCount == 1 ? "" : "s"); \(duplicateCount) duplicate\(duplicateCount == 1 ? "" : "s") staged temporarily."
        syncStatus = localSaveStatus()
        if !failedNames.isEmpty {
            let sample = failedNames.prefix(3).joined(separator: ", ")
            errorMessage = "\(failedNames.count) item\(failedNames.count == 1 ? "" : "s") could not be imported: \(sample)\(failedNames.count > 3 ? "…" : "")"
        }
        let newIDs = Set(manifest.entries.filter { !$0.ephemeralDuplicate }.map(\.id)).subtracting(existingIDs)
        scheduleEntryUploadMonitoring(newIDs)
        await applyAutomaticNames(to: newIDs, destinationFolderID: destinationFolderID)
        return importedCount > 0
    }

    func previewURL(for entry: VaultEntry) async -> URL? {
        if let cached = previewCache.value(for: entry.id), FileManager.default.fileExists(atPath: cached.path) { return cached }
        if let request = previewRequestTasks[entry.id] {
            return try? await request.value
        }
        guard let folderURL, let key else { return nil }
        if !VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL) {
            guard await downloadEntry(entry) else { return nil }
        }
        // Several lazy reader cells can appear in the same render pass. Without
        // coalescing, each one decrypted the entire comic archive independently
        // (and to the same destination), which is catastrophic for multi-GB manga.
        if let request = previewRequestTasks[entry.id] {
            return try? await request.value
        }
        let request = Task.detached(priority: .userInitiated) {
            try VaultStore.decryptedPreviewURL(for: entry, folderURL: folderURL, key: key)
        }
        previewRequestTasks[entry.id] = request
        do {
            let url = try await request.value
            previewRequestTasks[entry.id] = nil
            if let evicted = previewCache.insert(url, for: entry.id), evicted != url { try? FileManager.default.removeItem(at: evicted) }
            return url
        } catch {
            previewRequestTasks[entry.id] = nil
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func thumbnailURL(
        for entry: VaultEntry,
        priority: VaultThumbnailLoadPriority = .visible
    ) async -> URL? {
        thumbnailBackfillCancellationTasks.removeValue(forKey: entry.id)?.cancel()
        if let cached = thumbnailCache.value(for: entry.id), FileManager.default.fileExists(atPath: cached.path) { return cached }
        guard let folderURL, let key else { return nil }
        if entry.thumbnailBlobName == nil {
            let isAvailable = await Task.detached(priority: .utility) {
                VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL)
            }.value
            guard isAvailable else { return nil }
            // Missing derivatives are created only after a lazy, visible cell
            // asks for them. Never decrypt an entire library merely to fill
            // thumbnails the reader cannot currently see.
            guard let backfill = scheduleThumbnailBackfill(for: entry, priority: priority) else {
                return nil
            }
            guard priority == .visible else { return nil }
            await backfill.value
            guard !Task.isCancelled,
                  let refreshed = manifest.entries.first(where: { $0.id == entry.id }),
                  refreshed.thumbnailBlobName != nil else { return nil }
            return await thumbnailURL(for: refreshed, priority: priority)
        }
        await hydrateThumbnailFromCloudIfNeeded(entry, localRoot: folderURL)
        for attempt in 0..<12 {
            if Task.isCancelled { return nil }
            if let url = try? await thumbnailPipeline.createPreview(
                for: entry,
                folderURL: folderURL,
                key: key,
                priority: priority
            ) {
                if let evicted = thumbnailCache.insert(url, for: entry.id), evicted != url {
                    try? FileManager.default.removeItem(at: evicted)
                }
                return url
            }
            if attempt < 11 { try? await Task.sleep(for: .milliseconds(200)) }
        }
        return nil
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

    @discardableResult
    private func scheduleThumbnailBackfill(
        for entry: VaultEntry,
        priority: VaultThumbnailLoadPriority
    ) -> Task<Void, Never>? {
        if let existing = thumbnailBackfillTasks[entry.id] { return existing }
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

            await self.thumbnailBackfillLimiter.acquire()
            defer { Task { await self.thumbnailBackfillLimiter.release() } }

            do {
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
                // The native generators above handle images, video, comics and
                // PDFs. Quick Look fills the same encrypted-thumbnail cache for
                // EPUB and any other format iOS can render a representative for.
                if thumbnailData == nil, let preview = await self.previewURL(for: entry) {
                    let request = QLThumbnailGenerator.Request(
                        fileAt: preview,
                        size: CGSize(width: 512, height: 512),
                        scale: UITraitCollection.current.displayScale,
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
                await self.importGate.acquire()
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
                    self.manifest = saved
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

    func enrichLinkMetadataIfNeeded(for entry: VaultEntry) async {
        let shouldFetchPreviews = UserDefaults.standard.object(forKey: "privacy.fetchLinkPreviews") as? Bool ?? true
        guard shouldFetchPreviews else { return }
        guard entry.kind == .link, let folderURL, let key else { return }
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
        if let retryAfter = linkMetadataRetryAfter[entry.id], retryAfter > Date() { return }

        // New social shares are stored as complete .contextpost archives.
        // Migrate older URL-only entries through that same path before the
        // generic link-preview code can request a page thumbnail.
        if await migrateLegacySocialLinkIfNeeded(for: entry, sourceURL: url) {
            return
        }

        guard linkMetadataFetches.insert(entry.id).inserted else { return }
        defer { linkMetadataFetches.remove(entry.id) }

        let isMediaLink = isTweet || isInstagram || isTumblr || isReddit || isRedgifs || isGofile || isBunkr || isTurbo || isPixeldrain
        let requiredMetadataVersion = isMediaLink ? (isBunkr ? 7 : 6) : 1
        if let fetched = entry.linkMetadataFetchedAt,
           Date().timeIntervalSince(fetched) < 60 * 60,
           (entry.linkMetadataVersion ?? 0) >= requiredMetadataVersion { return }
        await linkMetadataLimiter.acquire()
        defer { Task { await linkMetadataLimiter.release() } }
        guard !Task.isCancelled else { return }

        let resolveOperationID: UUID?
        if isMediaLink {
            let host = url.host ?? "unknown"
            resolveOperationID = entryTransferState.log(
                "Resolving: \(entry.originalName)",
                detail: host,
                currentItemName: entry.originalName,
                previewURL: url,
                systemImage: "network",
                cancellation: {}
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

        if let resolveOperationID, entryTransferState.isCancellationRequested(resolveOperationID) {
            return
        }
        guard mediaLinkResolved else {
            linkMetadataRetryAfter[entry.id] = Date().addingTimeInterval(isTweet ? 15 * 60 : 5 * 60)
            if let resolveOperationID {
                entryTransferState.fail(resolveOperationID, error: URLError(.cannotLoadFromNetwork))
            }
            return
        }
        linkMetadataRetryAfter.removeValue(forKey: entry.id)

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
                clearResolvedVideoURL: isBunkr
            )
            guard committed else {
                if let resolveOperationID {
                    entryTransferState.complete(
                        resolveOperationID,
                        label: "Skipped: \(entry.originalName)",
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
                            label: "Resolved: \(entry.originalName)",
                            detail: "Video URL saved — downloading"
                        )
                    }
                } else {
                    let detail = isBunkr
                        ? "Album ready — open to choose media"
                        : "No video found — using thumbnail"
                    if let resolveOperationID {
                        entryTransferState.complete(resolveOperationID, label: "Resolved: \(entry.originalName)", detail: detail)
                    }
                }
            }
            // Auto-download video in background if URL was resolved
            if let resolvedVideoURL, let videoURL = URL(string: resolvedVideoURL) {
                let entryID = entry.id
                let isIG = isInstagram
                Task(priority: .utility) { [weak self] in
                    await self?.autoDownloadVideo(
                        entryID: entryID,
                        videoURL: videoURL,
                        isInstagram: isIG,
                        isTweet: isTweet
                    )
                }
            }
        } catch {
            if let resolveOperationID {
                entryTransferState.fail(resolveOperationID, error: error)
            }
            // Keep the saved link usable when a site blocks metadata requests.
        }
    }

    /// Returns true for every archive-capable social post URL so legacy links
    /// never fall through to generic LinkPresentation/thumbnail enrichment.
    /// A network failure leaves the original link intact and schedules a later
    /// retry.
    private func migrateLegacySocialLinkIfNeeded(for entry: VaultEntry, sourceURL: URL) async -> Bool {
        guard entry.kind == .link, let provider = socialArchiveProvider(for: sourceURL) else { return false }
        guard linkMetadataFetches.insert(entry.id).inserted else { return true }
        defer { linkMetadataFetches.remove(entry.id) }
        guard let folderURL, let key else { return true }
        if let retryAfter = linkMetadataRetryAfter[entry.id], retryAfter > Date() { return true }

        let operationID = entryTransferState.log(
            "Archiving: \(entry.originalName)",
            detail: provider,
            currentItemName: entry.linkTitle ?? entry.originalName,
            previewURL: sourceURL,
            systemImage: "archivebox.fill",
            cancellation: {}
        )
        guard var fetchedPayload = await resolveSharedMedia(from: sourceURL) else {
            linkMetadataRetryAfter[entry.id] = Date().addingTimeInterval(provider == "X" ? 15 * 60 : 10 * 60)
            entryTransferState.fail(operationID, error: URLError(.cannotLoadFromNetwork))
            return true
        }
        guard !entryTransferState.isCancellationRequested(operationID) else { return true }
        fetchedPayload.capturedAt = fetchedPayload.capturedAt ?? entry.capturedAt
        fetchedPayload.sourceApplication = fetchedPayload.sourceApplication ?? entry.sourceApplication
        let payload = fetchedPayload

        await importGate.acquire()
        defer { Task { await importGate.release() } }
        guard !Task.isCancelled else {
            entryTransferState.complete(operationID, label: "Archive deferred", detail: "The link remains saved")
            return true
        }
        guard manifest.entries.contains(where: { $0.id == entry.id && $0.kind == .link }) else {
            entryTransferState.complete(operationID, label: "Archive skipped", detail: "The saved link changed")
            return true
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
                return true
            }
            manifest = migrated
            linkMetadataRetryAfter.removeValue(forKey: entry.id)
            thumbnailCache.removeValue(forKey: entry.id)
            entryTransferState.complete(
                operationID,
                label: "Archived: \(entry.originalName)",
                detail: "Saved as a \(provider) post"
            )
            syncStatus = localSaveStatus("Archived \(provider) post")
            scheduleICloudUploadMonitoring()
        } catch {
            linkMetadataRetryAfter[entry.id] = Date().addingTimeInterval(provider == "X" ? 15 * 60 : 10 * 60)
            entryTransferState.fail(operationID, error: error)
        }
        return true
    }

    /// Converts every existing eligible social link after unlock. The work is
    /// deliberately sequential: each archive can download multiple media
    /// objects, and a single serialized pass avoids a launch-time download
    /// burst while still processing the whole existing library.
    private func migrateExistingSocialLinksIfNeeded() async {
        let candidates = manifest.entries.filter { $0.deletedAt == nil && $0.kind == .link }
        guard !candidates.isEmpty else { return }

        let operationID = entryTransferState.log(
            "Checking saved links",
            detail: "Looking for social posts among \(candidates.count) link\(candidates.count == 1 ? "" : "s")",
            progress: 0,
            currentItemName: candidates.first?.originalName,
            systemImage: "link",
            cancellation: {}
        )
        var eligibleCount = 0
        var migratedCount = 0

        for (index, entry) in candidates.enumerated() {
            guard !Task.isCancelled, !entryTransferState.isCancellationRequested(operationID) else { return }
            entryTransferState.update(
                operationID,
                detail: "Checking link \(index + 1) of \(candidates.count)",
                progress: Double(index) / Double(candidates.count),
                currentItemName: entry.originalName
            )
            guard manifest.entries.contains(where: { $0.id == entry.id && $0.kind == .link }) else { continue }
            guard let sourceURL = await storedLinkURL(for: entry),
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

    private func storedLinkURL(for entry: VaultEntry) async -> URL? {
        var candidates: [URL] = []
        if let sourceURL = entry.sourceURL,
           let url = URL(string: sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)),
           ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            candidates.append(url)
        }
        if let preview = await previewURL(for: entry),
           let raw = try? String(contentsOf: preview, encoding: .utf8),
           let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            candidates.append(url)
        }
        return candidates.first(where: { socialArchiveProvider(for: $0) != nil }) ?? candidates.first
    }

    private func socialArchiveProvider(for url: URL) -> String? {
        guard ShareAttachmentPolicy.isArchivablePostURL(url) else { return nil }
        if TweetMetadataService.isTweetURL(url) { return "X" }
        if InstagramMediaService.isInstagramURL(url) { return "Instagram" }
        if RedditMediaService.isRedditURL(url) { return "Reddit" }
        if TumblrMediaService.isTumblrURL(url) { return "Tumblr" }
        return nil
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
        manifest = try await Task.detached(priority: .utility) {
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
        return true
    }

    /// Downloads a resolved video URL and converts the link entry to a video entry.
    private func autoDownloadVideo(entryID: UUID, videoURL: URL, isInstagram: Bool, isTweet: Bool) async {
        await mediaDownloadLimiter.acquire()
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
        entryTransferState.log("Downloading: \(name)", detail: videoURL.host ?? videoURL.absoluteString)

        let downloaded: VaultDownloadedFile?
        if isInstagram {
            downloaded = await downloadInstagramMedia(url: videoURL)
        } else {
            // Use Referer for v.redd.it and bunkr CDN (they check it)
            let host = videoURL.host?.lowercased() ?? ""
            if host.contains("redd.it") || host.contains("bunkr") {
                downloaded = await downloadWithReferer(url: videoURL, referer: "https://\(host)/")
            } else {
                downloaded = await downloadWithRetry(url: videoURL, maxAttempts: 3)
            }
        }
        guard let downloaded else {
            entryTransferState.fail("Download \(name)", error: URLError(.cannotDecodeContentData))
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
                entryTransferState.complete("Skipped \(name)", detail: "Entry changed before download finished")
                return
            }
            thumbnailCache.removeValue(forKey: entryID)
            previewCache.removeValue(forKey: entryID)
            entryTransferState.complete("Downloaded \(name)", detail: ByteCountFormatter.string(fromByteCount: downloaded.byteCount, countStyle: .file))
        } catch {
            entryTransferState.fail("Save \(name)", error: error)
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

    private func downloadWithReferer(url: URL, referer: String) async -> VaultDownloadedFile? {
        await VaultMediaDownloadService.download(from: url, headers: [
            "Referer": referer,
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        ])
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
                updated = try VaultStore.deleteEntry(oldCover, folderURL: folderURL, key: key, currentManifest: updated)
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

    func downloadCurrentFolder() async {
        guard let folderURL else { return }
        let entries = selectedFolderID.map { activeEntriesForDisplay(in: $0) }
            ?? manifest.entries.filter { $0.deletedAt == nil && $0.folderID == nil }
        guard !entries.isEmpty else { return }
        isBusy = true
        transferProgress = 0.02
        syncStatus = "Downloading \(entries.count) encrypted item\(entries.count == 1 ? "" : "s")"
        do {
            if cloudFolderURL != nil {
                try await hydrateEntriesFromCloud(entries, localRoot: folderURL, priority: .utility)
            } else {
                try await Task.detached(priority: .utility) {
                    try VaultStore.requestICloudDownload(for: entries, folderURL: folderURL)
                }.value
            }
            for _ in 0..<120 {
                let available = await Task.detached(priority: .utility) {
                    entries.filter { VaultStore.isEntryAvailableLocally($0, folderURL: folderURL) }.count
                }.value
                transferProgress = Double(available) / Double(entries.count)
                syncStatus = "Downloaded \(available) of \(entries.count)"
                if available == entries.count { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            syncStatus = "Folder available offline • Encrypted"
        } catch {
            errorMessage = error.localizedDescription
        }
        isBusy = false
        transferProgress = nil
    }

    @discardableResult
    func downloadEntry(_ entry: VaultEntry) async -> Bool {
        guard let folderURL else { return false }
        if VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL) { return true }

        let operation = "Download \(entry.originalName)"
        entryTransferState.log(operation, detail: "Requesting encrypted original from iCloud")
        do {
            if cloudFolderURL != nil {
                try await hydrateEntriesFromCloud([entry], localRoot: folderURL, priority: .userInitiated)
            } else {
                try await Task.detached(priority: .userInitiated) {
                    try VaultStore.requestICloudDownload(for: [entry], folderURL: folderURL)
                }.value
            }
            for _ in 0..<240 {
                let available = await Task.detached(priority: .utility) {
                    VaultStore.isEntryAvailableLocally(entry, folderURL: folderURL)
                }.value
                if available {
                    entryTransferState.complete(operation, detail: "Available on this iPhone")
                    return true
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            throw CocoaError(.fileReadUnknown, userInfo: [
                NSLocalizedDescriptionKey: "iCloud did not finish downloading the file. Try again when the connection is stable."
            ])
        } catch is CancellationError {
            return false
        } catch {
            entryTransferState.fail(operation, error: error)
            errorMessage = "Couldn’t download \(entry.originalName): \(error.localizedDescription)"
            return false
        }
    }

    private func hydrateEntriesFromCloud(
        _ entries: [VaultEntry],
        localRoot: URL,
        priority: TaskPriority
    ) async throws {
        guard let cloudRoot = cloudFolderURL else { return }
        let allEntries = manifest.entries
        await cloudHydrationLimiter.acquire()
        defer { Task { await cloudHydrationLimiter.release() } }
        _ = try await Task.detached(priority: priority) {
            try VaultSyncService.hydrate(
                entries: entries,
                allEntries: allEntries,
                localRoot: localRoot,
                cloudRoot: cloudRoot
            )
        }.value
    }

    private func hydrateThumbnailFromCloudIfNeeded(_ entry: VaultEntry, localRoot: URL) async {
        guard let cloudRoot = cloudFolderURL else { return }
        let allEntries = manifest.entries
        await cloudHydrationLimiter.acquire()
        defer { Task { await cloudHydrationLimiter.release() } }
        _ = try? await Task.detached(priority: .utility) {
            try VaultSyncService.hydrateThumbnail(
                for: entry,
                allEntries: allEntries,
                localRoot: localRoot,
                cloudRoot: cloudRoot
            )
        }.value
    }

    func reportImportPreparation(completed: Int, total: Int) {
        guard total > 0 else { return }
        transferProgress = Double(completed) / Double(total) * 0.45
        syncStatus = "Encrypting item \(completed) of \(total)"
    }

    func repairOpaqueMediaEntries() async {
        guard isUnlocked, let folderURL, let key else { return }
        let candidates = manifest.entries.filter {
            $0.kind == .other || $0.contentType == .data || $0.originalName.lowercased().hasSuffix(".data")
        }
        guard !candidates.isEmpty else { return }
        do {
            var working = manifest
            var repaired = 0
            for entry in candidates {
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
                let media: (data: Data, type: UTType)?
                if let url = prepared.2, let resolved = await resolveSharedMedia(from: url) {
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

    func drainSharedInbox() async {
        guard isUnlocked else { return }
        await importGate.acquire()
        defer { Task { await importGate.release() } }
        guard let folderURL, let key else { return }
        guard let items = try? VaultShareInbox.pendingItems(), !items.isEmpty else { return }
        let importOperationID = entryTransferState.log(
            "Importing \(items.count) shared item\(items.count == 1 ? "" : "s")",
            detail: "Preparing the first shared item",
            progress: 0,
            currentItemName: items.first?.metadata.originalName,
            previewURL: items.first?.dataURL,
            systemImage: "square.and.arrow.down.fill",
            cancellation: {}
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
        var failedNames: [String] = []
        for (index, item) in items.enumerated() {
            guard !Task.isCancelled, !entryTransferState.isCancellationRequested(importOperationID) else { break }
            entryTransferState.update(
                importOperationID,
                detail: "Importing shared item \(index + 1) of \(items.count)",
                progress: Double(index) / Double(items.count),
                currentItemName: item.metadata.originalName,
                previewURL: item.dataURL
            )
            do {
                let prepared = try await Task.detached(priority: .utility) {
                    let data = try Data(contentsOf: item.dataURL)
                    let declaredType = UTType(item.metadata.contentTypeIdentifier) ?? .data
                    var effectiveData = data
                    var type = SharedContentSniffer.infer(
                        data: data,
                        declaredType: declaredType,
                        suggestedName: item.metadata.originalName
                    )
                    if let unwrapped = SharedContentSniffer.unwrapArchivedMedia(data) {
                        effectiveData = unwrapped.data
                        type = unwrapped.type
                    }
                    return (effectiveData, type)
                }.value
                let effectiveData = prepared.0
                let type = prepared.1
                let payload: ImportPayload
                if type.conforms(to: .url),
                   let string = String(data: effectiveData, encoding: .utf8),
                   let url = URL(string: string),
                   var resolved = await resolveSharedMedia(from: url) {
                    resolved.capturedAt = item.metadata.createdAt
                    resolved.sourceURL = item.metadata.sourceURL ?? url.absoluteString
                    resolved.sourceApplication = item.metadata.sourceApplication
                    payload = resolved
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
                let sourceDestination = VaultInputSourceClassifier.destination(
                    sourceApplication: payload.sourceApplication,
                    sourceURL: payload.sourceURL,
                    originalName: payload.originalName,
                    kind: payload.kind
                )
                let destinationFolderID: UUID
                if let sourceDestination {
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
                var savedManifest: VaultManifest?
                var failed = false
                for _ in 0..<3 where savedManifest == nil && !failed {
                    let current = workingManifest
                    manifestGeneration += 1
                    let generation = manifestGeneration
                    do {
                        savedManifest = try await manifestWriter.perform(generation: generation) {
                            try VaultStore.importPayloads(
                                [payload],
                                folderURL: folderURL,
                                key: key,
                                currentManifest: current,
                                destinationFolderID: destinationFolderID
                            )
                        }
                    } catch {
                        failed = true
                    }
                }
                guard let savedManifest else {
                    failedNames.append(item.metadata.originalName)
                    continue
                }

                workingManifest = savedManifest
                manifest = savedManifest
                VaultShareInbox.remove(item)
                importedCount += 1
                transferProgress = Double(index + 1) / Double(items.count)
                syncStatus = "Imported shared item \(index + 1) of \(items.count)"
                statusMessage = "Imported \(importedCount) of \(items.count) shared item\(items.count == 1 ? "" : "s")"
            } catch {
                failedNames.append(item.metadata.originalName)
            }
        }

        transferProgress = entryTransferState.isCancellationRequested(importOperationID)
            ? Double(importedCount) / Double(items.count)
            : 1
        syncStatus = localSaveStatus("Received \(importedCount) shared item\(importedCount == 1 ? "" : "s")")
        if entryTransferState.isCancellationRequested(importOperationID) {
            syncStatus = localSaveStatus("Shared import stopped")
        } else if importedCount > 0 {
            entryTransferState.complete(
                importOperationID,
                label: "Imported \(importedCount) shared item\(importedCount == 1 ? "" : "s")",
                detail: "Items are available in Input as they finish"
            )
        } else {
            entryTransferState.fail(importOperationID, error: URLError(.cannotWriteToFile))
        }
        statusMessage = entryTransferState.isCancellationRequested(importOperationID)
            ? "Shared import stopped after \(importedCount) of \(items.count) items."
            : "Imported \(importedCount) item\(importedCount == 1 ? "" : "s") into Input sequentially."
        if !failedNames.isEmpty {
            let sample = failedNames.prefix(3).joined(separator: ", ")
            entryTransferState.fail("Input import failures", error: URLError(.cannotWriteToFile))
            errorMessage = "\(failedNames.count) shared item\(failedNames.count == 1 ? "" : "s") could not be imported: \(sample)\(failedNames.count > 3 ? "…" : "")"
        }
        scheduleICloudUploadMonitoring()
    }

    func saveLink(_ rawValue: String) async {
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        if URL(string: value)?.scheme == nil { value = "https://" + value }
        guard let url = URL(string: value), let scheme = url.scheme, ["http", "https"].contains(scheme.lowercased()) else {
            errorMessage = "Enter a valid web address."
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
        await importPayloads([payload])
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
        if let extracted, let evicted = comicPageCache.insert(extracted, for: cacheKey), evicted != extracted {
            try? FileManager.default.removeItem(at: evicted)
        }
        return extracted
    }

    @discardableResult
    func prefetchComicPages(for entry: VaultEntry, around page: Int, maxPixelSize: Int = 3_072) async -> Int {
        let total = entry.pageCount ?? 0
        var readyCount = 0
        // Warm one bounded burst, then leave the CPU and storage idle until the
        // reader crosses its refill threshold. Extraction remains sequential so
        // background ZIP inflation never competes with the visible page.
        let indexes = MangaReaderLogic.prefetchPageIndexes(around: page, pageCount: total)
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

    func delete(_ entry: VaultEntry) async {
        guard let folderURL, let key else { return }
        let currentManifest = manifest
        manifestGeneration += 1
        let generation = manifestGeneration
        isBusy = true
        defer { isBusy = false }
        do {
            guard let deleted = try await manifestWriter.perform(generation: generation, {
                try VaultStore.deleteEntries(
                    ids: [entry.id],
                    folderURL: folderURL,
                    key: key,
                    currentManifest: currentManifest
                )
            }) else { return }
            manifest = deleted
            syncStatus = localSaveStatus("Deleted item")
            statusMessage = "Deleted \(entry.originalName)."
            scheduleICloudUploadMonitoring()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func moveToTrash(ids: Set<UUID>) {
        guard !ids.isEmpty, let folderURL, let key else { return }
        let currentManifest = manifest
        manifestGeneration += 1
        let generation = manifestGeneration
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                guard let moved = try await manifestWriter.perform(generation: generation, {
                    try VaultStore.moveToLocalTrash(ids: ids, folderURL: folderURL, key: key, currentManifest: currentManifest)
                }) else { return }
                manifest = moved
                syncStatus = localSaveStatus("Moved to local Trash")
                statusMessage = "Moved \(ids.count) item\(ids.count == 1 ? "" : "s") to Trash."
                registerUndo(.trash(ids))
                scheduleICloudUploadMonitoring()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func restoreFromTrash(ids: Set<UUID>) {
        guard !ids.isEmpty, let folderURL, let key else { return }
        let currentManifest = manifest
        manifestGeneration += 1
        let generation = manifestGeneration
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                guard let restored = try await manifestWriter.perform(generation: generation, {
                    try VaultStore.restoreFromLocalTrash(ids: ids, folderURL: folderURL, key: key, currentManifest: currentManifest)
                }) else { return }
                manifest = restored
                syncStatus = localSaveStatus("Restored encrypted items")
                scheduleICloudUploadMonitoring()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func permanentlyDelete(ids: Set<UUID>) async {
        guard !ids.isEmpty, let folderURL, let key else { return }
        let currentManifest = manifest
        manifestGeneration += 1
        let generation = manifestGeneration
        isBusy = true
        defer { isBusy = false }
        do {
            guard let deleted = try await manifestWriter.perform(generation: generation, {
                try VaultStore.deleteEntries(
                    ids: ids,
                    folderURL: folderURL,
                    key: key,
                    currentManifest: currentManifest
                )
            }) else { return }
            manifest = deleted
            statusMessage = "Permanently deleted \(ids.count) item\(ids.count == 1 ? "" : "s")."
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

    func createFolder(named rawName: String, iconName: String = "folder.fill", isPrivate: Bool = false, pin: String? = nil, isHidden: Bool = false, parentID: UUID? = nil, automaticNaming: Bool = false) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let id = UUID()
        let pinHash = pin.map { folderPINHash($0, folderID: id) }
        mutateManifestAndPersist(syncMessage: localSaveStatus("Folder saved")) { updated in
            var folders = updated.folders ?? []
            folders.append(VaultFolder(id: id, name: name, createdAt: Date(), iconName: iconName, isPrivate: isPrivate, pinHash: pinHash, isHidden: isHidden, parentID: parentID, automaticNamingEnabled: automaticNaming))
            updated.folders = folders
        }
    }

    func openFolder(_ folder: VaultFolder) { selectedFolderID = folder.id }
    func goHome() { selectedFolderID = nil }
    func markFolderUnlocked(_ folder: VaultFolder) { unlockedFolderIDs.insert(folder.id) }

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
    func closeFolder() {
        selectedFolderID = selectedFolderID.flatMap { selected in
            currentFolders.first(where: { $0.id == selected })?.parentID
        }
    }

    func setFavorite(_ favorite: Bool, for entry: VaultEntry, registersUndo: Bool = true) {
        let previous = entry.favorite
        Task { [weak self] in
            guard let self else { return }
            await self.persistFavoriteChange(
                favorite,
                entryID: entry.id,
                previous: previous,
                registersUndo: registersUndo
            )
        }
    }

    func setFavorite(_ favorite: Bool, for folder: VaultFolder, registersUndo: Bool = true) {
        let previous = folder.favorite
        Task { [weak self] in
            guard let self else { return }
            await self.persistFavoriteChange(
                favorite,
                folderID: folder.id,
                previous: previous,
                registersUndo: registersUndo
            )
        }
    }

    private func persistFavoriteChange(
        _ favorite: Bool,
        entryID: UUID,
        previous: Bool,
        registersUndo: Bool
    ) async {
        guard let folderURL, let key,
              let index = manifest.entries.firstIndex(where: { $0.id == entryID }) else { return }
        deferredManifestSaveTask?.cancel()
        deferredManifestSaveTask = nil
        var updated = manifest
        updated.entries[index].isFavorite = favorite
        updated.updatedAt = Date()
        manifestGeneration += 1
        let generation = manifestGeneration
        do {
            guard let saved = try await manifestWriter.save(
                updated,
                generation: generation,
                folderURL: folderURL,
                key: key
            ), generation == manifestGeneration else { return }
            manifest = saved
            statusMessage = favorite ? "Added to Favorites." : "Removed from Favorites."
            if registersUndo { registerUndo(.favoriteEntry(entryID, previous)) }
            scheduleICloudUploadMonitoring()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func persistFavoriteChange(
        _ favorite: Bool,
        folderID: UUID,
        previous: Bool,
        registersUndo: Bool
    ) async {
        guard let folderURL, let key,
              var folders = manifest.folders,
              let index = folders.firstIndex(where: { $0.id == folderID }) else { return }
        deferredManifestSaveTask?.cancel()
        deferredManifestSaveTask = nil
        folders[index].isFavorite = favorite
        var updated = manifest
        updated.folders = folders
        updated.updatedAt = Date()
        manifestGeneration += 1
        let generation = manifestGeneration
        do {
            guard let saved = try await manifestWriter.save(
                updated,
                generation: generation,
                folderURL: folderURL,
                key: key
            ), generation == manifestGeneration else { return }
            manifest = saved
            statusMessage = favorite ? "Added manga to Favorites." : "Removed manga from Favorites."
            if registersUndo { registerUndo(.favoriteFolder(folderID, previous)) }
            scheduleICloudUploadMonitoring()
        } catch {
            errorMessage = error.localizedDescription
        }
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

    func recompressVideos(ids: Set<UUID>, choice: MediaCompressionChoice) async {
        guard choice != .original, !ids.isEmpty, let folderURL, let key else { return }
        isBusy = true
        defer { isBusy = false }
        let targets = manifest.entries.filter { ids.contains($0.id) }
        var workingManifest = manifest
        var compressedIDs = Set<UUID>()
        var bytesSaved: Int64 = 0
        var alreadyEfficient = 0
        for (offset, entry) in targets.enumerated() {
            transferProgress = Double(offset) / Double(max(1, targets.count))
            syncStatus = "Compressing \(offset + 1) of \(targets.count)"
            guard let source = await previewURL(for: entry),
                  let candidate = LargeMediaCompressionService.compressionCandidate(for: source) else {
                entryTransferState.log("Skip \(offset + 1)/\(targets.count): \(entry.originalName)", detail: "Not a compressible video")
                continue
            }
            entryTransferState.log("Compressing \(offset + 1)/\(targets.count): \(entry.originalName)", detail: "\(choice.title) — \(ByteCountFormatter.string(fromByteCount: candidate.byteCount, countStyle: .file))")
            do {
                let result = try await LargeMediaCompressionService.compressedURL(for: candidate, choice: choice)
                guard result.usesCompressedFile else {
                    alreadyEfficient += 1
                    entryTransferState.complete("Kept \(entry.originalName)", detail: "Already efficient")
                    continue
                }
                let manifestForReplacement = workingManifest
                workingManifest = try await Task.detached(priority: .userInitiated) {
                    try VaultStore.replaceEntryFile(
                        entry,
                        with: result.url,
                        folderURL: folderURL,
                        key: key,
                        currentManifest: manifestForReplacement
                    )
                }.value
                try? FileManager.default.removeItem(at: result.url.deletingLastPathComponent())
                if let cached = previewCache.removeValue(forKey: entry.id) { try? FileManager.default.removeItem(at: cached) }
                if let cached = thumbnailCache.removeValue(forKey: entry.id) { try? FileManager.default.removeItem(at: cached) }
                compressedIDs.insert(entry.id)
                bytesSaved += result.bytesSaved
                entryTransferState.complete("Compressed \(entry.originalName)", detail: "Saved \(ByteCountFormatter.string(fromByteCount: result.bytesSaved, countStyle: .file))")
            } catch {
                entryTransferState.fail("Compress \(entry.originalName)", error: error)
                errorMessage = "Couldn’t compress \(entry.originalName): \(error.localizedDescription)"
            }
        }
        manifest = workingManifest
        transferProgress = nil
        if !compressedIDs.isEmpty {
            entryTransferState.syncingEntryIDs.formUnion(compressedIDs)
            scheduleEntryUploadMonitoring(compressedIDs)
            syncStatus = localSaveStatus("Compressed replacements saved")
            statusMessage = "Compressed \(compressedIDs.count) video\(compressedIDs.count == 1 ? "" : "s") • Saved \(ByteCountFormatter.string(fromByteCount: bytesSaved, countStyle: .file))."
        } else if alreadyEfficient > 0 {
            syncStatus = localSaveStatus()
            statusMessage = "These videos are already as small as the selected setting can make them."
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

    func entryIsConcealedFromAll(_ entry: VaultEntry) -> Bool {
        entry.folderID.map(concealedHierarchyFolderIDs.contains) == true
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

    func deleteFolder(_ folder: VaultFolder) {
        guard let folderURL, let key else { return }
        let folderIDs = folderDescendantIDs(of: folder)
        let entryIDs = Set(manifest.entries.lazy.filter {
            $0.deletedAt == nil && $0.folderID.map(folderIDs.contains) == true
        }.map(\.id))
        let currentManifest = manifest
        manifestGeneration += 1
        let generation = manifestGeneration
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                guard var updated = try await manifestWriter.perform(generation: generation, {
                    var value = currentManifest
                    if !entryIDs.isEmpty {
                        value = try VaultStore.moveToLocalTrash(
                            ids: entryIDs,
                            folderURL: folderURL,
                            key: key,
                            currentManifest: value
                        )
                    }
                    for index in value.entries.indices where entryIDs.contains(value.entries[index].id) {
                        value.entries[index].folderID = nil
                    }
                    value.folders?.removeAll { folderIDs.contains($0.id) }
                    value.deletedFolderIDs = Array(Set(value.deletedFolderIDs ?? []).union(folderIDs))
                    value.updatedAt = Date()
                    return try VaultStore.saveManifest(value, folderURL: folderURL, key: key)
                }) else { return }
                updated.updatedAt = Date()
                manifest = updated
                unlockedFolderIDs.subtract(folderIDs)
                if selectedFolderID.map(folderIDs.contains) == true { selectedFolderID = nil }
                statusMessage = entryIDs.isEmpty
                    ? "Deleted \(folder.name)."
                    : "Moved \(entryIDs.count) item\(entryIDs.count == 1 ? "" : "s") to Trash and deleted \(folder.name)."
                syncStatus = localSaveStatus("Folder removed")
                scheduleICloudUploadMonitoring()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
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
        manifestGeneration += 1
        let generation = manifestGeneration
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                guard let moved = try await manifestWriter.perform(generation: generation, {
                    try VaultStore.promoteEphemeralDuplicates(
                        ids: ids,
                        destinationFolderID: folderID,
                        folderURL: folderURL,
                        key: key,
                        currentManifest: currentManifest
                    )
                }) else { return }
                manifest = moved
                syncStatus = localSaveStatus("Moved \(ids.count) item\(ids.count == 1 ? "" : "s")")
                statusMessage = "Moved \(ids.count) item\(ids.count == 1 ? "" : "s")."
                registerUndo(.move(previousDestinations))
                scheduleICloudUploadMonitoring()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func restoreMoveDestinations(_ destinations: [UUID: UUID?]) {
        guard let folderURL, let key else { return }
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
            if let syncMessage { syncStatus = syncMessage }

            Task { [weak self] in
                guard let self else { return }
                do {
                    let saved = try await self.manifestWriter.save(
                        updated,
                        generation: generation,
                        folderURL: folderURL,
                        key: key
                    )
                    if generation == self.manifestGeneration, let saved { self.manifest = saved }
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
        let snapshot = manifest
        if let syncMessage { syncStatus = syncMessage }
        Task { [weak self] in
            guard let self else { return }
            do {
                let saved = try await self.manifestWriter.save(
                    snapshot,
                    generation: generation,
                    folderURL: folderURL,
                    key: key
                )
                if generation == self.manifestGeneration, let saved { self.manifest = saved }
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

    private func runBusy(_ operation: () throws -> Void) async {
        isBusy = true
        defer {
            isBusy = false
        }

        do {
            errorMessage = nil
            try operation()
        } catch {
            errorMessage = error.localizedDescription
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
        hiddenHierarchyFolderIDs = visibility.hiddenFolderIDs
        concealedHierarchyFolderIDs = visibility.concealedFolderIDs
        aggregateVisibleFolderIDs = visibility.aggregateVisibleFolderIDs
    }

    private func clearSearchIndex() {
        searchDocumentsByID.removeAll(keepingCapacity: false)
        tagCounts.removeAll(keepingCapacity: false)
        isSearchIndexReady = false
    }

    private func scheduleRebuildLibraryIndex() {
        libraryIndexGeneration &+= 1
        let generation = libraryIndexGeneration
        isSearchIndexReady = false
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
                    displayIndex: displayIndex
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
        concealedHierarchyFolderIDs = snapshot.visibility.concealedFolderIDs
        aggregateVisibleFolderIDs = snapshot.visibility.aggregateVisibleFolderIDs
        folderItemCounts = snapshot.folderItemCounts
        folderPlainByteCounts = snapshot.folderPlainByteCounts
        libraryRevision &+= 1
    }

    private func applyLibrarySearchIndex(
        _ snapshot: VaultLibrarySearchIndexSnapshot,
        generation: Int
    ) {
        guard generation == libraryIndexGeneration else { return }
        searchDocumentsByID = snapshot.searchDocumentsByID
        tagCounts = snapshot.visibleTagCounts
        isSearchIndexReady = true
        libraryRevision &+= 1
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
        ocrIndexTask?.cancel()
        ocrIndexTask = nil
        ocrEntryTasks.values.forEach { $0.cancel() }
        ocrEntryTasks.removeAll()
        Task { await thumbnailPipeline.cancelAll() }
        Task { await comicPageWorkGate.cancelAll() }
        thumbnailBackfillTasks.values.forEach { $0.cancel() }
        thumbnailBackfillTasks.removeAll()
        thumbnailBackfillCancellationTasks.values.forEach { $0.cancel() }
        thumbnailBackfillCancellationTasks.removeAll()
        previewRequestTasks.values.forEach { $0.cancel() }
        previewRequestTasks.removeAll()
        let urls = previewCache.values + thumbnailCache.values + comicPageCache.values
        previewCache.removeAll()
        thumbnailCache.removeAll()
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
        let operationID = entryTransferState.log(
            "Syncing encrypted vault",
            detail: "Local import is already complete; copying to iCloud in background",
            systemImage: "icloud.and.arrow.up.fill",
            cancellation: { [weak self] in self?.cloudSyncTask?.cancel() }
        )
        syncStatus = "Syncing encrypted vault to iCloud…"
        do {
            let result = try await Task.detached(priority: .utility) {
                try VaultSyncService.synchronize(localRoot: localRoot, cloudRoot: cloudRoot)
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
            if result.copiedFileCount > 0 {
                syncStatus = "Local vault saved • iCloud sync in progress"
            }
            await monitorICloudUpload(in: cloudRoot, generation: generation)
            entryTransferState.complete(
                operationID,
                label: "Cloud sync pass complete",
                detail: result.copiedFileCount == 0
                    ? "The encrypted mirror was already current"
                    : "\(result.copiedFileCount) encrypted file\(result.copiedFileCount == 1 ? "" : "s") handed to iCloud"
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

    private func resolveSharedMedia(from url: URL) async -> ImportPayload? {
        // Bunkr album links are durable sources, not media attachments. Keep the
        // URL in Input so the user can browse and choose individual items later;
        // resolving the album here would eagerly pull media during share import.
        if BunkrMediaService.isBunkrURL(url) { return nil }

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
            guard let tweet = await TweetMetadataService.fetch(for: url) else { return nil }
            return await SocialPostArchiveService.makeImportPayload(from: tweet, sourceURL: url)
        }

        // Instagram's page HTML exposes the reel poster before the video. The generic
        // extractor below therefore imports a small JPEG instead of the complete post.
        // Archive the caption, author, and every carousel item together instead.
        if InstagramMediaService.isInstagramURL(url) {
            guard let media = await InstagramMediaService.fetchMedia(for: url) else { return nil }
            let canonicalURL = await InstagramMediaService.canonicalURL(for: url)
            let handle = media.author.caseInsensitiveCompare("Instagram") == .orderedSame
                ? nil
                : media.author
            let post = SocialPostMetadata(
                platform: "Instagram",
                sourceURL: canonicalURL,
                postID: media.postID,
                authorDisplayName: media.author,
                authorHandle: handle,
                authorProfileURL: handle.flatMap { URL(string: "https://www.instagram.com/\($0)/") },
                authorAvatarURL: media.authorAvatarURL,
                text: media.caption,
                postedAt: media.postedAt,
                media: media.media
            )
            return await SocialPostArchiveService.makeImportPayload(
                from: post,
                requestHeaders: [
                    "Referer": "https://www.instagram.com/",
                    "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
                ]
            )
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
            return await SocialPostArchiveService.makeImportPayload(
                from: post,
                requestHeaders: [
                    "Referer": canonicalURL.absoluteString,
                    "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148"
                ]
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
        await mediaDownloadLimiter.acquire()
        defer { Task { await mediaDownloadLimiter.release() } }
        guard entry.kind == .link,
              let urlString = entry.linkResolvedVideoURL,
              let videoURL = URL(string: urlString),
              let folderURL, let key else { return }

        isBusy = true
        defer { isBusy = false }

        let downloaded: VaultDownloadedFile?
        if isInstagramLink(entry) {
            downloaded = await downloadInstagramMedia(url: videoURL)
        } else {
            downloaded = await downloadWithRetry(url: videoURL, maxAttempts: 3)
        }

        guard let downloaded else {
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
        } catch {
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

    func downloadWithRetry(url: URL, maxAttempts: Int = 3) async -> VaultDownloadedFile? {
        await VaultMediaDownloadService.download(from: url, maxAttempts: maxAttempts)
    }

    /// Reads the saved link URL for a Bunkr link entry without downloading anything.
    func bunkrSourceURL(for entry: VaultEntry) async -> URL? {
        guard entry.kind == .link,
              let fileURL = await previewURL(for: entry),
              let value = try? String(contentsOf: fileURL, encoding: .utf8),
              let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              BunkrMediaService.isBunkrURL(url) else { return nil }
        return url
    }

    /// Downloads a single Bunkr album item into the folder that contains the link.
    /// The link entry itself is never replaced or removed.
    func downloadBunkrAlbumItem(_ item: BunkrAlbumItem, for entry: VaultEntry) async -> Bool {
        guard entry.kind == .link,
              let sourceURL = await bunkrSourceURL(for: entry) else { return false }
        await mediaDownloadLimiter.acquire()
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
                && $0.folderID == entry.folderID
                && $0.originalName.caseInsensitiveCompare(filename) == .orderedSame
        }) {
            statusMessage = "Already saved \(filename)."
            return true
        }

        let operationID = entryTransferState.log(
            "Downloading \(filename)",
            detail: "Bunkr • " + (resolved.url.host ?? "media")
        )
        guard let downloaded = await VaultMediaDownloadService.download(
            from: resolved.url,
            headers: BunkrDownloaderService.downloadHeaders(sourceURL: sourceURL),
            maxAttempts: 3
        ) else {
            let error = URLError(.cannotDecodeContentData)
            entryTransferState.fail(operationID, error: error)
            errorMessage = "Couldn’t download \(filename)."
            return false
        }
        defer { downloaded.remove() }

        do {
            guard try await importDownloadedBunkrFile(
                downloadedURL: downloaded.url,
                originalName: filename,
                destinationFolderID: entry.folderID,
                capturedSourceURL: item.pageURL.absoluteString
            ) else {
                entryTransferState.complete(operationID, label: "Skipped \(filename)", detail: "Storage changed before the item was saved")
                return false
            }
            entryTransferState.complete(
                operationID,
                label: "Downloaded \(filename)",
                detail: ByteCountFormatter.string(fromByteCount: downloaded.byteCount, countStyle: .file)
            )
            statusMessage = "Saved \(filename) next to the Bunkr link."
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
        capturedSourceURL: String
    ) async throws -> Bool {
        guard let folderURL, let key else { throw VaultError.missingKey }
        await importGate.acquire()
        defer { Task { await importGate.release() } }

        let currentManifest = manifest
        manifestGeneration += 1
        let generation = manifestGeneration
        let saved = try await manifestWriter.perform(generation: generation) {
            try VaultStore.importFile(
                at: downloadedURL,
                folderURL: folderURL,
                key: key,
                currentManifest: currentManifest,
                destinationFolderID: destinationFolderID,
                persistManifest: true,
                originalName: originalName,
                capturedSourceURL: capturedSourceURL
            )
        }
        guard generation == manifestGeneration, let saved else { return false }
        manifest = saved
        scheduleICloudUploadMonitoring()
        return true
    }

    /// Downloads Instagram media with Referer header (required for CDN access).
    /// Uses WKWebView's cookie store for URLs that need authentication.
    private func downloadInstagramMedia(url: URL) async -> VaultDownloadedFile? {
        await VaultMediaDownloadService.download(from: url, headers: [
            "Referer": "https://www.instagram.com/",
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        ])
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
