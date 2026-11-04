import Accelerate
import CryptoKit
import Foundation
import ImageIO
import Metal
import UIKit

/// On-device vector search over the vault with EmbeddingGemma 2. The model is
/// downloaded from Google's Hugging Face repository the first time the user
/// searches; vectors are stored encrypted with the vault key.
@MainActor
final class VaultSemanticSearch: ObservableObject {
    static let shared = VaultSemanticSearch()

    enum Phase: Equatable {
        case off
        case downloading(part: EmbeddingGemma2Part, fraction: Double)
        case preparing
        case indexing(done: Int, total: Int)
        case ready
        case failed(String)
        case unsupported
    }

    /// EmbeddingGemma 2 scores unrelated pairs around 0.5-0.6, so a meaning-only
    /// result must either be strongly similar or stand well above the library's
    /// typical similarity for this query.
    nonisolated static let strongSimilarity: Float = 0.72
    nonisolated static let minimumSimilarity: Float = 0.6
    nonisolated static let outlierDeviations: Float = 2.5

    @Published private(set) var phase: Phase = .off
    /// Advances when newly indexed vectors could change results.
    @Published private(set) var revision = 0

    let store = EmbeddingGemma2Store(directory: EmbeddingGemma2Store.defaultDirectory)
    private let worker = VaultSemanticWorker()
    private var job: Task<Void, Never>?
    private var pendingRerun = false
    private var isForeground = UIApplication.shared.applicationState != .background
    private var foregroundWaiters: [CheckedContinuation<Void, Never>] = []

    private init() {
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { VaultSemanticSearch.shared.isForeground = false }
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { VaultSemanticSearch.shared.resumeForeground() }
        }
    }

    static var isSupported: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        MTLCreateSystemDefaultDevice() != nil
        #endif
    }

    var isModelInstalled: Bool { store.isInstalled(.text) }

    /// Called whenever the user searches. Downloads, loads, and indexes as needed.
    func searchStarted(model: VaultViewModel) {
        guard Self.isSupported else { phase = .unsupported; return }
        guard model.isUnlocked else { return }
        if job != nil { pendingRerun = true; return }
        job = Task { [weak model] in
            repeat {
                pendingRerun = false
                guard let model else { break }
                await run(model: model)
            } while pendingRerun && !Task.isCancelled
            job = nil
        }
    }

    func lock() {
        job?.cancel()
        job = nil
        pendingRerun = false
        Task { await worker.close() }
        if case .unsupported = phase { return }
        phase = .off
    }

    func removeModel() async {
        lock()
        await worker.unloadEngine()
        try? store.remove()
        revision &+= 1
    }

    nonisolated func scores(for search: String) async -> [UUID: Float] {
        let parsed = VaultSearchQuery.parse(search)
        let text = parsed.terms.filter { !$0.isNegated && $0.field == nil }.map(\.text).joined(separator: " ")
        guard text.count >= 3 else { return [:] }
        return await worker.scores(for: text)
    }

    private func resumeForeground() {
        isForeground = true
        let waiters = foregroundWaiters
        foregroundWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// GPU work is not allowed in the background, so indexing waits here.
    private func waitForForeground() async {
        guard !isForeground else { return }
        await withCheckedContinuation { foregroundWaiters.append($0) }
    }

    private func run(model: VaultViewModel) async {
        do {
            if !store.isInstalled(.text) {
                phase = .downloading(part: .text, fraction: 0)
                try await store.install(.text) { fraction in
                    Task { @MainActor in VaultSemanticSearch.shared.reportDownload(.text, fraction) }
                }
            }
            try Task.checkCancellation()
            guard let access = model.semanticIndexAccess else { return }
            if await !worker.hasEngine { phase = .preparing }
            await waitForForeground()
            try await worker.prepare(store: store, indexURL: Self.indexURL(for: access.vaultID), key: access.key)
            revision &+= 1

            let snapshot = model.libraryQuerySnapshot
            let candidates = await Task.detached(priority: .utility) {
                VaultSemanticCandidate.make(from: snapshot)
            }.value
            let textWork = await worker.pendingText(candidates)
            var imageWork = await worker.pendingImages(candidates)
            if !imageWork.isEmpty, !store.isInstalled(.vision) {
                phase = .downloading(part: .vision, fraction: 0)
                do {
                    try await store.install(.vision) { fraction in
                        Task { @MainActor in VaultSemanticSearch.shared.reportDownload(.vision, fraction) }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    imageWork = []
                }
            }
            let total = textWork.count + imageWork.count
            var done = 0
            var lastPublish = Date()
            func advance() async throws {
                done += 1
                phase = .indexing(done: done, total: total)
                if Date().timeIntervalSince(lastPublish) > 2 {
                    lastPublish = Date()
                    revision &+= 1
                    try await worker.save()
                }
                try Task.checkCancellation()
                await waitForForeground()
            }
            if total > 0 { phase = .indexing(done: 0, total: total) }
            for candidate in textWork {
                await worker.indexText(candidate)
                try await advance()
            }
            for candidate in imageWork {
                let image = await Task.detached(priority: .utility) {
                    Self.thumbnail(for: candidate.entry, folderURL: access.folderURL, key: access.key)
                }.value
                await worker.indexImage(candidate, image: image)
                try await advance()
            }
            await worker.unloadVision()
            try await worker.save()
            revision &+= 1
            phase = .ready
        } catch is CancellationError {
            await worker.unloadVision()
            try? await worker.save()
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func reportDownload(_ part: EmbeddingGemma2Part, _ fraction: Double) {
        if case .downloading(let current, _) = phase, current == part {
            phase = .downloading(part: part, fraction: fraction)
        }
    }

    /// Keyed by the vault's permanent ID; the vault folder path changes when
    /// iOS moves the app's data container on reinstall.
    nonisolated private static func indexURL(for vaultID: UUID) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SemanticIndex/vault-\(vaultID.uuidString).bin")
    }

    nonisolated private static func thumbnail(for entry: VaultEntry, folderURL: URL, key: SymmetricKey) -> CGImage? {
        guard let url = try? VaultStore.decryptedThumbnailURL(for: entry, folderURL: folderURL, key: key, allowsCloudDownload: false),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

struct VaultSemanticCandidate: Sendable {
    var entry: VaultEntry
    var title: String?
    var body: String?
    var textStamp: String?
    var imageStamp: String?

    static let maxBodyCharacters = 2_400

    static func make(from snapshot: VaultLibraryQuerySnapshot) -> [VaultSemanticCandidate] {
        snapshot.manifest.entries.compactMap { entry in
            guard entry.deletedAt == nil, !entry.ephemeralDuplicate, entry.kind != .wallet,
                  entry.folderID.map(snapshot.visibleFolderIDs.contains) ?? true else { return nil }
            let document = snapshot.searchDocuments[entry.id] ?? VaultSearchDocument.make(entry: entry, folderPath: "")
            let title = document.value(for: .title) ?? document.value(for: .name)
            let body = [VaultSearchField.name, .title, .author, .series, .tag, .notes, .text]
                .compactMap { document.value(for: $0) }
                .joined(separator: "\n")
            let trimmed = String(body.prefix(maxBodyCharacters))
            var candidate = VaultSemanticCandidate(entry: entry, title: title.map { String($0.prefix(200)) })
            if !trimmed.isEmpty {
                candidate.body = trimmed
                candidate.textStamp = SHA256.hash(data: Data(((candidate.title ?? "") + "\u{1}" + trimmed).utf8))
                    .prefix(10).map { String(format: "%02x", $0) }.joined()
            }
            if let thumbnail = entry.thumbnailBlobName, entry.kind != .comic, entry.kind != .ebook {
                candidate.imageStamp = thumbnail
            }
            return candidate.textStamp == nil && candidate.imageStamp == nil ? nil : candidate
        }
    }
}

actor VaultSemanticWorker {
    private struct StoredVectors: Codable {
        var textStamp: String?
        var text: Data?
        var imageStamp: String?
        var image: Data?
    }

    private var engine: EmbeddingGemma2Engine?
    private var stored: [UUID: StoredVectors] = [:]
    private var textVectors: [UUID: [Float]] = [:]
    private var imageVectors: [UUID: [Float]] = [:]
    private var indexURL: URL?
    private var key: SymmetricKey?
    private var dirty = false
    private var cachedQuery: (text: String, vector: [Float])?

    var hasEngine: Bool { engine != nil }

    func prepare(store: EmbeddingGemma2Store, indexURL: URL, key: SymmetricKey) async throws {
        if engine == nil { engine = try await EmbeddingGemma2Engine(store: store) }
        guard self.indexURL != indexURL || self.key == nil else { return }
        self.indexURL = indexURL
        self.key = key
        stored = [:]
        textVectors = [:]
        imageVectors = [:]
        cachedQuery = nil
        if let decoded = Self.read(indexURL, key: key) {
            stored = decoded
        } else {
            adoptLegacyIndexes(beside: indexURL, key: key)
        }
        for (id, item) in stored {
            if let data = item.text { textVectors[id] = Self.floats(data) }
            if let data = item.image { imageVectors[id] = Self.floats(data) }
        }
    }

    /// Earlier builds named the index after the vault path. Merge any of those
    /// this key can open, then remove them.
    private func adoptLegacyIndexes(beside indexURL: URL, key: SymmetricKey) {
        let directory = indexURL.deletingLastPathComponent()
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix("vault-") && $0.pathExtension == "bin" }
            .sorted {
                let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return left < right
            }
        var adopted: [URL] = []
        for file in files {
            guard let decoded = Self.read(file, key: key) else { continue }
            stored.merge(decoded) { _, newer in newer }
            adopted.append(file)
        }
        guard !adopted.isEmpty else { return }
        dirty = true
        if (try? save()) != nil {
            adopted.forEach { try? FileManager.default.removeItem(at: $0) }
        }
    }

    private static func read(_ url: URL, key: SymmetricKey) -> [UUID: StoredVectors]? {
        guard let sealed = try? Data(contentsOf: url),
              let plain = try? VaultCrypto.decrypt(sealed, key: key, purpose: purpose) else { return nil }
        return try? PropertyListDecoder().decode([UUID: StoredVectors].self, from: plain)
    }

    func close() {
        stored = [:]
        textVectors = [:]
        imageVectors = [:]
        key = nil
        indexURL = nil
        cachedQuery = nil
        dirty = false
    }

    func unloadEngine() {
        engine = nil
        cachedQuery = nil
    }

    func unloadVision() {
        engine?.unloadVision()
    }

    func pendingText(_ candidates: [VaultSemanticCandidate]) -> [VaultSemanticCandidate] {
        prune(keeping: Set(candidates.map(\.entry.id)))
        return candidates.filter { $0.textStamp != nil && stored[$0.entry.id]?.textStamp != $0.textStamp }
    }

    func pendingImages(_ candidates: [VaultSemanticCandidate]) -> [VaultSemanticCandidate] {
        candidates.filter { $0.imageStamp != nil && stored[$0.entry.id]?.imageStamp != $0.imageStamp }
    }

    func indexText(_ candidate: VaultSemanticCandidate) {
        guard let engine, key != nil, let body = candidate.body else { return }
        let vector = engine.embedDocument(title: candidate.title, text: body)
        var item = stored[candidate.entry.id] ?? StoredVectors()
        item.textStamp = candidate.textStamp
        item.text = Self.data(vector)
        stored[candidate.entry.id] = item
        textVectors[candidate.entry.id] = vector
        dirty = true
    }

    func indexImage(_ candidate: VaultSemanticCandidate, image: CGImage?) {
        guard let engine, key != nil else { return }
        var item = stored[candidate.entry.id] ?? StoredVectors()
        item.imageStamp = candidate.imageStamp
        if let image, let vector = try? engine.embedImage(image) {
            item.image = Self.data(vector)
            imageVectors[candidate.entry.id] = vector
        } else {
            item.image = nil
            imageVectors[candidate.entry.id] = nil
        }
        stored[candidate.entry.id] = item
        dirty = true
    }

    func save() throws {
        guard dirty, let indexURL, let key else { return }
        let plain = try PropertyListEncoder().encode(stored)
        let sealed = try VaultCrypto.encrypt(plain, key: key, purpose: Self.purpose)
        try FileManager.default.createDirectory(at: indexURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try sealed.write(to: indexURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = indexURL
        try? url.setResourceValues(values)
        dirty = false
    }

    func scores(for query: String) -> [UUID: Float] {
        guard let engine, key != nil, !(textVectors.isEmpty && imageVectors.isEmpty) else { return [:] }
        let vector: [Float]
        if let cachedQuery, cachedQuery.text == query {
            vector = cachedQuery.vector
        } else {
            vector = engine.embedQuery(query)
            cachedQuery = (query, vector)
        }
        var result: [UUID: Float] = [:]
        result.reserveCapacity(max(textVectors.count, imageVectors.count))
        for (id, candidate) in textVectors {
            result[id] = vDSP.dot(vector, candidate)
        }
        for (id, candidate) in imageVectors {
            let score = vDSP.dot(vector, candidate)
            if score > result[id, default: -1] { result[id] = score }
        }
        return Self.relevant(result)
    }

    /// Keeps only scores that clear the gate described on `VaultSemanticSearch`.
    static func relevant(_ scores: [UUID: Float]) -> [UUID: Float] {
        let values = Array(scores.values)
        var cutoff = VaultSemanticSearch.strongSimilarity
        if values.count >= 20 {
            let mean = vDSP.mean(values)
            let deviation = sqrt(vDSP.meanSquare(values) - mean * mean)
            let outlier = mean + VaultSemanticSearch.outlierDeviations * deviation
            cutoff = min(cutoff, max(outlier, VaultSemanticSearch.minimumSimilarity))
        }
        return scores.filter { $0.value >= cutoff }
    }

    private func prune(keeping ids: Set<UUID>) {
        for id in stored.keys where !ids.contains(id) {
            stored[id] = nil
            textVectors[id] = nil
            imageVectors[id] = nil
            dirty = true
        }
    }

    private static let purpose = "semantic-index-v1"

    private static func data(_ vector: [Float]) -> Data {
        vector.map { Float16($0) }.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private static func floats(_ data: Data) -> [Float] {
        data.withUnsafeBytes { raw in raw.bindMemory(to: Float16.self).map(Float.init) }
    }
}
