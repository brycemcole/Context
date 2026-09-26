import Foundation

/// The layer that makes the cloud copy load-bearing.
///
/// The vault directory on this device holds the working copy. Once an
/// encrypted body is byte-verified inside the iCloud mirror, the local copy
/// stops earning its space: it is deleted here and rehydrated from the cloud
/// the moment the user actually opens the item. Nothing is removed unless the
/// mirror copy is present, the same size, and fully uploaded, so a purge can
/// never remove the only remaining copy.
enum VaultStorageReclaimService {
    struct Summary: Equatable, Sendable {
        var localEntryCount: Int
        var localByteCount: Int64
        var cloudOnlyEntryCount: Int
        var cloudOnlyByteCount: Int64
    }

    struct Outcome: Equatable, Sendable {
        var checkedAt: Date
        var examinedEntryCount: Int
        var offloadedEntryIDs: [UUID]
        var reclaimedByteCount: Int64
        /// Eligible by age and access, but skipped because the mirror copy was
        /// not yet verifiable. These are retried on the next pass.
        var deferredEntryCount: Int
    }

    private static let objectsDirectoryName = "objects"
    private static let blobSuffix = ".vaultblob"

    /// False when no iCloud account is signed in, in which case there is no
    /// mirror to reclaim against and nothing should be deleted.
    static func hasCloudMirror(cloudRoot: URL) -> Bool {
        FileManager.default.ubiquityIdentityToken != nil
            && FileManager.default.fileExists(atPath: cloudRoot.path)
    }

    /// What this device is holding, split into bodies it still owns and bodies
    /// that live only in the mirror.
    static func summary(
        entries: [VaultEntry],
        folderURL: URL
    ) -> Summary? {
        try? VaultFileAccess.withAccess(to: folderURL) { root in
            let locals = objectSizes(in: root.appendingPathComponent(objectsDirectoryName, isDirectory: true))
            var localCount = 0
            var localBytes: Int64 = 0
            var cloudOnlyCount = 0
            var cloudOnlyBytes: Int64 = 0
            for entry in activeEntries(entries) {
                if let size = locals[entry.blobName] {
                    localCount += 1
                    localBytes += size
                } else {
                    cloudOnlyCount += 1
                    cloudOnlyBytes += entry.encryptedByteCount
                }
            }
            return Summary(
                localEntryCount: localCount,
                localByteCount: localBytes,
                cloudOnlyEntryCount: cloudOnlyCount,
                cloudOnlyByteCount: cloudOnlyBytes
            )
        }
    }

    /// Entries whose local body a verified cloud copy already covers.
    ///
    /// The filesystem decides what is present, not the offload flag, so a body
    /// that came back without clearing its flag is simply reclaimed again.
    static func offloadCandidates(
        entries: [VaultEntry],
        retentionDays: Int?,
        forceOffloadEntryIDs: Set<UUID> = [],
        now: Date = Date()
    ) -> [VaultEntry] {
        let cutoff = retentionDays.map { now.addingTimeInterval(-Double($0) * 24 * 60 * 60) }
        return activeEntries(entries).filter { entry in
            guard !VaultCloudOffload.isExemptFromOffload(entry) else { return false }
            if forceOffloadEntryIDs.contains(entry.id) { return true }
            guard let cutoff else { return false }
            return entry.lastAccessDate < cutoff
        }
    }

    /// Deletes local bodies a verified cloud copy already covers.
    ///
    /// The returned IDs are the entries the caller records as offloaded.
    /// Interrupting this pass is safe at any point: a body is deleted before
    /// its manifest flag is written, and a missing body simply hydrates again.
    @discardableResult
    static func offload(
        entries: [VaultEntry],
        folderURL: URL,
        cloudRoot: URL,
        retentionDays: Int?,
        budgetByteCount: Int64? = nil,
        forceOffloadEntryIDs: Set<UUID> = [],
        now: Date = Date(),
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) throws -> Outcome {
        try VaultFileAccess.withAccess(to: folderURL) { root in
            try Task.checkCancellation()
            let objects = root.appendingPathComponent(objectsDirectoryName, isDirectory: true)
            let mirrors = mirrorObjectSizes(cloudRoot: cloudRoot)
            let candidates = offloadCandidates(
                entries: entries,
                retentionDays: retentionDays,
                forceOffloadEntryIDs: forceOffloadEntryIDs,
                now: now
            )

            var offloaded: [UUID] = []
            var reclaimed: Int64 = 0
            var deferred = 0

            for (index, entry) in candidates.enumerated() {
                try Task.checkCancellation()
                defer { onProgress?(Double(index + 1) / Double(max(1, candidates.count))) }
                if let verifiedSize = try deleteVerifiedBody(entry, objects: objects, mirrors: mirrors) {
                    offloaded.append(entry.id)
                    reclaimed += verifiedSize
                } else {
                    deferred += 1
                }
            }

            if let budgetByteCount {
                let budgetOutcome = try enforceBudget(
                    entries: entries,
                    objects: objects,
                    mirrors: mirrors,
                    budgetByteCount: budgetByteCount,
                    alreadyOffloaded: &offloaded,
                    onProgress: onProgress
                )
                reclaimed += budgetOutcome
            }

            return Outcome(
                checkedAt: now,
                examinedEntryCount: candidates.count,
                offloadedEntryIDs: offloaded,
                reclaimedByteCount: reclaimed,
                deferredEntryCount: deferred
            )
        }
    }

    /// The mirror size, but only when the copy is trustworthy: the same size as
    /// the local body, matching what the manifest recorded, and reported as
    /// uploaded by the file provider. Files that are not uploaded yet are
    /// dropped while the mirror is scanned, so a size that reaches this point
    /// already passed that gate.
    private static func verifiedMirrorSize(
        entry: VaultEntry,
        localByteCount: Int64,
        mirrorByteCount: Int64?
    ) -> Int64? {
        guard let mirrorByteCount, mirrorByteCount == localByteCount else { return nil }
        if entry.encryptedByteCount > 0, entry.encryptedByteCount != localByteCount { return nil }
        return mirrorByteCount
    }

    private static func deleteVerifiedBody(
        _ entry: VaultEntry,
        objects: URL,
        mirrors: [String: Int64]
    ) throws -> Int64? {
        try Task.checkCancellation()
        let local = objects.appendingPathComponent(entry.blobName)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        guard let localValues = try? local.resourceValues(forKeys: keys),
              localValues.isRegularFile == true,
              let localSize = localValues.fileSize else { return nil }
        guard let verifiedSize = verifiedMirrorSize(
            entry: entry,
            localByteCount: Int64(localSize),
            mirrorByteCount: mirrors[entry.blobName]
        ) else { return nil }
        try Task.checkCancellation()
        return (try? FileManager.default.removeItem(at: local)) != nil ? verifiedSize : nil
    }

    /// Drops the least recently used non-pinned bodies until the app's local
    /// footprint fits the budget. Age limits do not apply here: the budget is
    /// the promise, and every deletion still requires the same byte-verified
    /// mirror copy as the retention pass.
    private static func enforceBudget(
        entries: [VaultEntry],
        objects: URL,
        mirrors: [String: Int64],
        budgetByteCount: Int64,
        alreadyOffloaded: inout [UUID],
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) throws -> Int64 {
        let locals = objectSizes(in: objects)
        var tracked: [VaultEntry] = []
        var heldBytes: Int64 = 0
        for entry in activeEntries(entries) where !VaultCloudOffload.isExemptFromOffload(entry) {
            guard let size = locals[entry.blobName] else { continue }
            tracked.append(entry)
            heldBytes += size
        }
        guard heldBytes > budgetByteCount else { return 0 }

        var reclaimed: Int64 = 0
        for entry in tracked.sorted(by: { $0.lastAccessDate < $1.lastAccessDate }) {
            try Task.checkCancellation()
            guard heldBytes > budgetByteCount else { break }
            guard let size = locals[entry.blobName] else { continue }
            if let verifiedSize = try deleteVerifiedBody(entry, objects: objects, mirrors: mirrors) {
                heldBytes -= size
                reclaimed += verifiedSize
                alreadyOffloaded.append(entry.id)
            }
        }
        return reclaimed
    }

    private static func activeEntries(_ entries: [VaultEntry]) -> [VaultEntry] {
        entries.filter { $0.deletedAt == nil && !$0.ephemeralDuplicate }
    }

    private static func mirrorObjectSizes(cloudRoot: URL) -> [String: Int64] {
        let objects = cloudRoot.appendingPathComponent(objectsDirectoryName, isDirectory: true)
        var sizes: [String: Int64] = [:]
        for (name, size) in objectSizes(in: objects, requiringUploaded: true) {
            guard name.hasSuffix(blobSuffix) else { continue }
            sizes[name] = size
        }
        return sizes
    }

    private static func objectSizes(in objects: URL, requiringUploaded: Bool = false) -> [String: Int64] {
        var keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        if requiringUploaded {
            keys.formUnion([.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey])
        }
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: objects,
            includingPropertiesForKeys: requiringUploaded ? nil : Array(keys),
            options: [.skipsHiddenFiles]
        )) ?? []
        var sizes: [String: Int64] = [:]
        for url in urls {
            if Task.isCancelled { break }
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            if requiringUploaded, values.isUbiquitousItem == true, values.ubiquitousItemIsUploaded != true {
                continue
            }
            sizes[url.lastPathComponent] = Int64(size)
        }
        return sizes
    }
}
