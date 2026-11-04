import CryptoKit
import Foundation

@MainActor
final class SMBMountController: ObservableObject {
    @Published private(set) var mounts: [SMBMount]
    @Published private(set) var selectedMountID: UUID?
    @Published private(set) var currentPath = "/"
    @Published private(set) var snapshots: [String: [SMBRemoteItem]] = [:]
    @Published private(set) var refreshingLocations: Set<String> = []
    @Published private(set) var errors: [String: String] = [:]
    @Published private(set) var downloadingPaths: Set<String> = []
    @Published private(set) var mediaMetadata: [String: SMBMediaMetadata] = [:]
    @Published private(set) var previewData: [String: Data] = [:]

    private let service: any SMBServing
    private let passwordProvider: (UUID) throws -> String
    private var automaticRefreshTask: Task<Void, Never>?
    private var lastAutomaticRefresh: Date?
    private var metadataTasks: [String: Task<Void, Never>] = [:]
    private var metadataCache: [String: SMBMountStore.MediaMetadataRecord]
    private var childPrefetchTasks: [String: Task<Void, Never>] = [:]
    private var previewTasks: [String: Task<Void, Never>] = [:]
    private var previewOrder: [String] = []

    private static let maximumChildPrefetchConcurrency = 3
    private static let maximumPreviewCacheEntries = 160

    init(
        service: any SMBServing = SMBNetworkClient(),
        mounts: [SMBMount]? = nil,
        passwordProvider: @escaping (UUID) throws -> String = SMBMountStore.password(for:)
    ) {
        self.service = service
        self.passwordProvider = passwordProvider
        self.mounts = mounts ?? SMBMountStore.load()
        self.metadataCache = SMBMountStore.loadMediaMetadata()
        self.mediaMetadata = metadataCache.mapValues(\.metadata)
        if mounts == nil,
           ProcessInfo.processInfo.environment["UI_TEST_SMB_MOUNT"] == "1",
           ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("-ui-testing") }) {
            let fixture = SMBMount(
                displayName: "Network Anime",
                server: "nas.local",
                share: "Media",
                username: "viewer"
            )
            self.mounts = [fixture]
            self.snapshots[fixture.id.uuidString + "|/"] = [
                SMBRemoteItem(path: "/Season 1", name: "Season 1", isDirectory: true, byteCount: 0),
                SMBRemoteItem(path: "/Episode 1.mkv", name: "Episode 1.mkv", isDirectory: false, byteCount: 500_000_000)
            ]
            self.mediaMetadata[fixture.id.uuidString + "|media|/Episode 1.mkv"] = SMBMediaMetadata(
                title: "The Hidden Archive",
                show: "Network Stories",
                seasonNumber: 1,
                episodeNumber: 1
            )
        }
    }

    var selectedMount: SMBMount? {
        selectedMountID.flatMap { id in mounts.first { $0.id == id } }
    }
    var currentItems: [SMBRemoteItem]? {
        guard let selectedMount else { return nil }
        return snapshots[locationKey(mountID: selectedMount.id, path: currentPath)]
    }
    var currentError: String? {
        guard let selectedMount else { return nil }
        return errors[locationKey(mountID: selectedMount.id, path: currentPath)]
    }
    var isRefreshingCurrent: Bool {
        guard let selectedMount else { return false }
        return refreshingLocations.contains(locationKey(mountID: selectedMount.id, path: currentPath))
    }
    var isAtMountRoot: Bool { selectedMount.map { currentPath == $0.rootPath } ?? true }
    var currentTitle: String {
        guard let mount = selectedMount else { return "Context" }
        guard currentPath != mount.rootPath else { return mount.displayName }
        return currentPath.split(separator: "/").last.map(String.init) ?? mount.displayName
    }

    func saveMount(_ mount: SMBMount, password: String?) throws {
        guard !mount.displayName.isEmpty, !mount.server.isEmpty, !mount.share.isEmpty else {
            throw SMBMountError.missingRequiredField
        }
        guard mount.serverURL?.host != nil else { throw SMBMountError.invalidServer }
        let isExisting = mounts.contains(where: { $0.id == mount.id })
        if let password { try SMBMountStore.savePassword(password, for: mount.id) }
        else if !isExisting { throw SMBMountError.missingCredentials }
        var updated = mounts
        if let index = updated.firstIndex(where: { $0.id == mount.id }) { updated[index] = mount }
        else { updated.append(mount) }
        try SMBMountStore.save(updated)
        mounts = updated
        select(mount)
        Task { await refresh(mountID: mount.id, path: mount.rootPath) }
    }

    func testMount(_ mount: SMBMount, password: String?) async throws {
        guard !mount.server.isEmpty, !mount.share.isEmpty,
              mount.serverURL?.host != nil else { throw SMBMountError.invalidServer }
        let resolvedPassword = try password ?? passwordProvider(mount.id)
        _ = try await service.list(mount: mount, path: mount.rootPath, password: resolvedPassword)
    }

    func removeMount(_ mount: SMBMount) {
        mounts.removeAll { $0.id == mount.id }
        try? SMBMountStore.save(mounts)
        SMBMountStore.removePassword(for: mount.id)
        snapshots = snapshots.filter { !$0.key.hasPrefix(mount.id.uuidString + "|") }
        errors = errors.filter { !$0.key.hasPrefix(mount.id.uuidString + "|") }
        mediaMetadata = mediaMetadata.filter { !$0.key.hasPrefix(mount.id.uuidString + "|") }
        previewData = previewData.filter { !$0.key.hasPrefix(mount.id.uuidString + "|") }
        previewOrder.removeAll { $0.hasPrefix(mount.id.uuidString + "|") }
        childPrefetchTasks = childPrefetchTasks.filter { key, task in
            if key.hasPrefix(mount.id.uuidString + "|") { task.cancel(); return false }
            return true
        }
        previewTasks = previewTasks.filter { key, task in
            if key.hasPrefix(mount.id.uuidString + "|") { task.cancel(); return false }
            return true
        }
        metadataTasks = metadataTasks.filter { key, task in
            if key.hasPrefix(mount.id.uuidString + "|") { task.cancel(); return false }
            return true
        }
        metadataCache = metadataCache.filter { !$0.key.hasPrefix(mount.id.uuidString + "|") }
        SMBMountStore.saveMediaMetadata(metadataCache)
        if selectedMountID == mount.id { deselect() }
        try? FileManager.default.removeItem(at: cacheRoot().appendingPathComponent(mount.id.uuidString, isDirectory: true))
    }

    func select(_ mount: SMBMount) {
        selectedMountID = mount.id
        currentPath = mount.rootPath
        let key = locationKey(mountID: mount.id, path: currentPath)
        if let items = snapshots[key] {
            scheduleChildDirectoryPrefetch(mount: mount, items: items, parentKey: key)
        } else {
            Task { await refresh(mountID: mount.id, path: currentPath) }
        }
    }

    func deselect() {
        selectedMountID = nil
        currentPath = "/"
    }

    func openDirectory(_ item: SMBRemoteItem) {
        guard item.isDirectory, let mount = selectedMount else { return }
        currentPath = item.path
        if snapshots[locationKey(mountID: mount.id, path: item.path)] == nil {
            Task { await refresh(mountID: mount.id, path: item.path) }
        }
    }

    func goUp() {
        guard let mount = selectedMount else { return }
        if currentPath == mount.rootPath {
            deselect()
            return
        }
        let parent = (currentPath as NSString).deletingLastPathComponent
        currentPath = SMBMount.normalizedPath(parent)
    }

    func refreshSelected() async {
        guard let mount = selectedMount else { return }
        await refresh(mountID: mount.id, path: currentPath)
    }

    func scheduleAutomaticRefresh() {
        guard ProcessInfo.processInfo.environment["UI_TEST_SMB_MOUNT"] != "1" else { return }
        guard !mounts.isEmpty else { return }
        if let lastAutomaticRefresh, Date().timeIntervalSince(lastAutomaticRefresh) < 30 { return }
        lastAutomaticRefresh = Date()
        automaticRefreshTask?.cancel()
        automaticRefreshTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, !Task.isCancelled else { return }
            let mounts = self.mounts
            await withTaskGroup(of: Void.self) { group in
                for mount in mounts {
                    group.addTask { [weak self] in
                        guard !Task.isCancelled else { return }
                        await self?.refresh(mountID: mount.id, path: mount.rootPath)
                    }
                }
            }
        }
    }

    func refresh(mountID: UUID, path: String, prefetchChildren: Bool = true) async {
        guard let mount = mounts.first(where: { $0.id == mountID }) else { return }
        let normalizedPath = SMBMount.normalizedPath(path)
        let key = locationKey(mountID: mountID, path: normalizedPath)
        guard refreshingLocations.insert(key).inserted else { return }
        errors[key] = nil
        defer { refreshingLocations.remove(key) }
        do {
            let password = try passwordProvider(mountID)
            let completeSnapshot = try await service.list(mount: mount, path: normalizedPath, password: password)
            guard mounts.contains(where: { $0.id == mountID }) else { return }
            // Publish exactly once, only after the complete directory response arrives.
            snapshots[key] = completeSnapshot
            scheduleMetadataLoad(mount: mount, items: completeSnapshot, password: password, locationKey: key)
            if prefetchChildren {
                scheduleChildDirectoryPrefetch(mount: mount, items: completeSnapshot, parentKey: key)
            }
        } catch {
            errors[key] = error.localizedDescription
        }
    }

    func download(_ item: SMBRemoteItem) async -> URL? {
        guard !item.isDirectory, let mount = selectedMount else { return nil }
        guard downloadingPaths.insert(item.path).inserted else { return nil }
        defer { downloadingPaths.remove(item.path) }
        do {
            let password = try passwordProvider(mount.id)
            let directory = cacheRoot().appendingPathComponent(mount.id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let digest = SHA256.hash(data: Data(item.path.utf8)).map { String(format: "%02x", $0) }.joined()
            let destination = directory.appendingPathComponent("\(digest.prefix(16))-\(item.name)")
            if FileManager.default.fileExists(atPath: destination.path) { return destination }
            try await service.download(mount: mount, item: item, password: password, to: destination)
            return destination
        } catch {
            let key = locationKey(mountID: mount.id, path: currentPath)
            errors[key] = error.localizedDescription
            return nil
        }
    }

    func isDownloading(_ item: SMBRemoteItem) -> Bool { downloadingPaths.contains(item.path) }

    func previewData(for item: SMBRemoteItem) -> Data? {
        guard let selectedMount else { return nil }
        return previewData[previewKey(mountID: selectedMount.id, itemPath: item.path)]
    }

    func isLoadingPreview(_ item: SMBRemoteItem) -> Bool {
        guard let selectedMount else { return false }
        return previewTasks[previewKey(mountID: selectedMount.id, itemPath: item.path)] != nil
    }

    func loadPreviewIfNeeded(_ item: SMBRemoteItem) async {
        guard item.supportsRemotePreview, let mount = selectedMount else { return }
        let key = previewKey(mountID: mount.id, itemPath: item.path)
        guard previewData[key] == nil, previewTasks[key] == nil else { return }

        let service = self.service
        let passwordProvider = self.passwordProvider
        previewTasks[key] = Task(priority: .utility) { [weak self] in
            defer { self?.previewTasks[key] = nil }
            guard let password = try? passwordProvider(mount.id), !Task.isCancelled else { return }
            let data = try? await service.previewData(mount: mount, item: item, password: password)
            guard let data, !Task.isCancelled else { return }
            self?.storePreview(data, forKey: key)
        }
        await previewTasks[key]?.value
    }

    func metadata(for item: SMBRemoteItem) -> SMBMediaMetadata? {
        guard let mount = selectedMount else { return nil }
        return mediaMetadata[metadataKey(mountID: mount.id, itemPath: item.path)]
    }

    private func scheduleMetadataLoad(mount: SMBMount, items: [SMBRemoteItem], password: String, locationKey: String) {
        var restored = mediaMetadata
        let candidates = items.filter { item in
            guard item.supportsEmbeddedEpisodeMetadata else { return false }
            let key = metadataKey(mountID: mount.id, itemPath: item.path)
            if let cached = metadataCache[key],
               cached.byteCount == item.byteCount,
               cached.modifiedAt == item.modifiedAt {
                restored[key] = cached.metadata
                return false
            }
            return true
        }
        if restored != mediaMetadata { mediaMetadata = restored }
        guard !candidates.isEmpty, metadataTasks[locationKey] == nil else { return }
        metadataTasks[locationKey] = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { self.metadataTasks[locationKey] = nil }
            guard let fetched = try? await self.service.mediaMetadata(mount: mount, items: candidates, password: password),
                  !Task.isCancelled else { return }
            var updated = self.mediaMetadata
            for (path, metadata) in fetched {
                let key = self.metadataKey(mountID: mount.id, itemPath: path)
                updated[key] = metadata
                if let item = candidates.first(where: { $0.path == path }) {
                    self.metadataCache[key] = SMBMountStore.MediaMetadataRecord(
                        metadata: metadata,
                        byteCount: item.byteCount,
                        modifiedAt: item.modifiedAt
                    )
                }
            }
            self.mediaMetadata = updated
            SMBMountStore.saveMediaMetadata(self.metadataCache)
        }
    }

    private func scheduleChildDirectoryPrefetch(mount: SMBMount, items: [SMBRemoteItem], parentKey: String) {
        let children = items.filter(\.isDirectory)
        guard !children.isEmpty, childPrefetchTasks[parentKey] == nil else { return }

        childPrefetchTasks[parentKey] = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.prefetchDirectories(children, mountID: mount.id)
            self.childPrefetchTasks[parentKey] = nil
        }
    }

    private func prefetchDirectories(_ directories: [SMBRemoteItem], mountID: UUID) async {
        var nextIndex = 0
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<min(Self.maximumChildPrefetchConcurrency, directories.count) {
                let directory = directories[nextIndex]
                nextIndex += 1
                group.addTask { [weak self] in
                    await self?.refresh(
                        mountID: mountID,
                        path: directory.path,
                        prefetchChildren: false
                    )
                }
            }

            while await group.next() != nil {
                guard nextIndex < directories.count else { continue }
                let directory = directories[nextIndex]
                nextIndex += 1
                group.addTask { [weak self] in
                    await self?.refresh(
                        mountID: mountID,
                        path: directory.path,
                        prefetchChildren: false
                    )
                }
            }
        }
    }

    private func storePreview(_ data: Data, forKey key: String) {
        previewData[key] = data
        previewOrder.removeAll { $0 == key }
        previewOrder.append(key)
        while previewOrder.count > Self.maximumPreviewCacheEntries {
            let evicted = previewOrder.removeFirst()
            previewData.removeValue(forKey: evicted)
        }
    }

    private func locationKey(mountID: UUID, path: String) -> String {
        mountID.uuidString + "|" + SMBMount.normalizedPath(path)
    }

    private func metadataKey(mountID: UUID, itemPath: String) -> String {
        mountID.uuidString + "|media|" + SMBMount.normalizedPath(itemPath)
    }

    private func previewKey(mountID: UUID, itemPath: String) -> String {
        mountID.uuidString + "|preview|" + SMBMount.normalizedPath(itemPath)
    }

    private func cacheRoot() -> URL {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SMBDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
