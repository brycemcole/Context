import AMSMB2
import AVFoundation
import Foundation
import ImageIO
import UIKit

protocol SMBServing: Sendable {
    func list(mount: SMBMount, path: String, password: String) async throws -> [SMBRemoteItem]
    func download(mount: SMBMount, item: SMBRemoteItem, password: String, to destination: URL) async throws
    func read(mount: SMBMount, path: String, range: Range<UInt64>, password: String) async throws -> Data
    func previewData(mount: SMBMount, item: SMBRemoteItem, password: String) async throws -> Data?
    func mediaMetadata(mount: SMBMount, items: [SMBRemoteItem], password: String) async throws -> [String: SMBMediaMetadata]
}

extension SMBServing {
    func read(mount: SMBMount, path: String, range: Range<UInt64>, password: String) async throws -> Data {
        throw SMBMountError.connectionFailed("This SMB provider does not support range reads.")
    }

    func previewData(mount: SMBMount, item: SMBRemoteItem, password: String) async throws -> Data? { nil }

    func mediaMetadata(mount: SMBMount, items: [SMBRemoteItem], password: String) async throws -> [String: SMBMediaMetadata] { [:] }
}

struct SMBNetworkClient: SMBServing {
    private static let metadataProbeSize = 64 * 1_024
    private static let maximumMetadataRead = 4 * 1_024 * 1_024
    private static let maximumImagePreviewRead = 12 * 1_024 * 1_024
    private static let maximumVideoPreviewRange = 16 * 1_024 * 1_024
    private static let sessionPool = SMBSessionPool()

    func list(mount: SMBMount, path: String, password: String) async throws -> [SMBRemoteItem] {
        do {
            let manager = try await Self.sessionPool.manager(for: mount, password: password)
            let attributes = try await manager.contentsOfDirectory(atPath: SMBMount.normalizedPath(path))
            return attributes.compactMap { values in
                guard let name = values[.nameKey] as? String,
                      name != ".", name != ".." else { return nil }
                let resourceType = values[.fileResourceTypeKey] as? URLFileResourceType
                let isDirectory = resourceType == .directory
                let size = (values[.fileSizeKey] as? NSNumber)?.int64Value
                    ?? (values[.fileSizeKey] as? Int64)
                    ?? Int64(values[.fileSizeKey] as? Int ?? 0)
                let modified = values[.contentModificationDateKey] as? Date
                return SMBRemoteItem(
                    path: Self.join(path, name),
                    name: name,
                    isDirectory: isDirectory,
                    byteCount: size,
                    modifiedAt: modified
                )
            }
            .sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        } catch {
            VaultPrivacyLog.failure("smb list failed", error: error, category: "smb")
            await Self.sessionPool.drop(mount: mount, password: password)
            throw Self.friendlyConnectionError(error, mount: mount)
        }
    }

    func download(mount: SMBMount, item: SMBRemoteItem, password: String, to destination: URL) async throws {
        do {
            let manager = try await Self.sessionPool.manager(for: mount, password: password)
            try await manager.downloadItem(atPath: item.path, to: destination, progress: { _, _ in true })
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: destination.path
            )
        } catch {
            VaultPrivacyLog.failure("smb download failed", error: error, category: "smb")
            await Self.sessionPool.drop(mount: mount, password: password)
            try? FileManager.default.removeItem(at: destination)
            throw Self.friendlyConnectionError(error, mount: mount)
        }
    }

    func read(mount: SMBMount, path: String, range: Range<UInt64>, password: String) async throws -> Data {
        guard !range.isEmpty else { return Data() }
        do {
            let manager = try await Self.sessionPool.manager(for: mount, password: password)
            return try await manager.contents(
                atPath: SMBMount.normalizedPath(path),
                range: range
            )
        } catch {
            VaultPrivacyLog.failure("smb read failed", error: error, category: "smb")
            await Self.sessionPool.drop(mount: mount, password: password)
            throw Self.friendlyConnectionError(error, mount: mount)
        }
    }

    func previewData(mount: SMBMount, item: SMBRemoteItem, password: String) async throws -> Data? {
        guard !item.isDirectory, item.supportsRemotePreview else { return nil }

        if item.isImageFile {
            guard item.byteCount > 0,
                  item.byteCount <= Int64(Self.maximumImagePreviewRead) else { return nil }
            let bytes = try await read(
                mount: mount,
                path: item.path,
                range: 0..<UInt64(item.byteCount),
                password: password
            )
            return Self.thumbnailData(from: bytes)
        }

        guard item.supportsRemoteVideoPreview else { return nil }
        return await SMBRemoteVideoThumbnail.data(
            service: self,
            mount: mount,
            item: item,
            password: password,
            maximumRange: Self.maximumVideoPreviewRange
        )
    }

    func mediaMetadata(mount: SMBMount, items: [SMBRemoteItem], password: String) async throws -> [String: SMBMediaMetadata] {
        let candidates = items.filter { !$0.isDirectory && $0.supportsEmbeddedEpisodeMetadata && $0.byteCount > 0 }
        guard !candidates.isEmpty else { return [:] }
        do {
            let manager = try await Self.sessionPool.manager(for: mount, password: password)
            var result: [String: SMBMediaMetadata] = [:]
            for item in candidates {
                guard !Task.isCancelled else { break }
                do {
                    let byteCount = UInt64(item.byteCount)
                    let probeLength = min(byteCount, UInt64(Self.metadataProbeSize))
                    var bytes = try await manager.contents(atPath: item.path, range: UInt64(0)..<probeLength)
                    if let required = SMBMP4MetadataParser.requiredPrefixLength(from: bytes, maximum: Self.maximumMetadataRead),
                       required > bytes.count, UInt64(required) <= byteCount {
                        bytes = try await manager.contents(atPath: item.path, range: UInt64(0)..<UInt64(required))
                    }
                    var metadata = SMBMP4MetadataParser.parse(bytes)
                    if metadata == nil, byteCount > UInt64(Self.metadataProbeSize) {
                        let tailLength = min(byteCount, UInt64(2 * 1_024 * 1_024))
                        let tail = try await manager.contents(
                            atPath: item.path,
                            range: (byteCount - tailLength)..<byteCount
                        )
                        metadata = SMBMP4MetadataParser.parse(tail)
                    }
                    if let metadata { result[item.path] = metadata }
                } catch {
                    // A malformed or unsupported media file should retain its
                    // clean filename fallback without failing the whole folder.
                    continue
                }
            }
            return result
        } catch {
            VaultPrivacyLog.failure("smb metadata scan failed", error: error, category: "smb")
            await Self.sessionPool.drop(mount: mount, password: password)
            throw Self.friendlyConnectionError(error, mount: mount)
        }
    }

    private static func join(_ directory: String, _ name: String) -> String {
        SMBMount.normalizedPath(SMBMount.normalizedPath(directory) + "/" + name)
    }

    private static func thumbnailData(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 320
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.72)
    }

    private static func friendlyConnectionError(_ error: Error, mount: SMBMount) -> SMBMountError {
        let raw = error.localizedDescription
        let lower = raw.lowercased()
        let guidance: String
        if lower.contains("logon") || lower.contains("credential") || lower.contains("authentication") || lower.contains("password") {
            guidance = "Check the username and password."
        } else if lower.contains("share") || lower.contains("not found") || lower.contains("no such") {
            guidance = "Check that ‘\(mount.share)’ is an exported share, not merely a folder inside one."
        } else if lower.contains("encrypt") {
            guidance = "This server may not support required SMB 3 encryption; try disabling that option under Advanced."
        } else {
            guidance = "Check that the server is reachable and that ‘\(mount.share)’ is still exported."
        }
        return .connectionFailed("Couldn’t open \(mount.address). \(guidance) Server response: \(raw)")
    }
}

/// Caches connected SMB sessions across operations. Every call previously
/// paid TCP connect + SMB negotiate + session setup + tree connect, which the
/// video range loader paid several times per thumbnail (moov probing, seeks,
/// frame extraction). A bounded number of sessions stay warm; idle ones are
/// evicted on the next acquire, and any operation error drops its session so
/// the next attempt reconnects fresh.
private actor SMBSessionPool {
    struct Key: Hashable {
        var serverURL: URL
        var domain: String
        var username: String
        var share: String
        var encrypted: Bool
        var passwordFingerprint: Int
    }

    private struct Entry {
        let manager: SMB2Manager
        var lastUsed: ContinuousClock.Instant
    }

    static let shared = SMBSessionPool()

    private static let idleEviction: Duration = .seconds(60)
    private static let capacity = 4

    private var entries: [Key: Entry] = [:]
    private var connecting: [Key: Task<Void, Error>] = [:]

    func manager(for mount: SMBMount, password: String) async throws -> SMB2Manager {
        let key = Self.key(for: mount, password: password)
        evictIdle()
        if let entry = entries[key] {
            entries[key]?.lastUsed = .now
            return entry.manager
        }
        let inFlight: Task<Void, Error>
        if let existing = connecting[key] {
            inFlight = existing
        } else {
            inFlight = Task { [weak self] () throws in
                guard let self else { throw SMBMountError.invalidServer }
                try await self.connect(key: key, mount: mount, password: password)
            }
            connecting[key] = inFlight
        }
        do {
            try await inFlight.value
        } catch {
            connecting[key] = nil
            throw error
        }
        connecting[key] = nil
        guard let entry = entries[key] else {
            throw SMBMountError.connectionFailed("SMB session could not be established.")
        }
        entries[key]?.lastUsed = .now
        return entry.manager
    }

    /// Builds and connects one session, storing it for reuse. Runs inside the
    /// actor so concurrent leasers share a single in-flight connect instead of
    /// stacking duplicate sessions.
    private func connect(key: Key, mount: SMBMount, password: String) async throws {
        guard let url = mount.serverURL else { throw SMBMountError.invalidServer }
        let credential = URLCredential(
            user: mount.username.isEmpty ? "guest" : mount.username,
            password: password,
            persistence: .none
        )
        guard let manager = SMB2Manager(url: url, domain: mount.domain, credential: credential) else {
            throw SMBMountError.invalidServer
        }
        manager.timeout = 8
        try await manager.connectShare(name: mount.share, encrypted: mount.requiresEncryption)
        entries[key] = Entry(manager: manager, lastUsed: .now)
        trimCapacity()
    }

    func drop(mount: SMBMount, password: String) {
        let key = Self.key(for: mount, password: password)
        guard let entry = entries.removeValue(forKey: key) else { return }
        disconnectLater(entry.manager, gracefully: false)
    }

    private func evictIdle() {
        let cutoff = ContinuousClock.now - Self.idleEviction
        for (key, entry) in entries where entry.lastUsed < cutoff {
            entries[key] = nil
            disconnectLater(entry.manager, gracefully: true)
        }
    }

    private func trimCapacity() {
        while entries.count > Self.capacity,
              let oldestKey = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key,
              let entry = entries.removeValue(forKey: oldestKey) {
            disconnectLater(entry.manager, gracefully: true)
        }
    }

    private nonisolated func disconnectLater(_ manager: SMB2Manager, gracefully: Bool) {
        Task.detached(priority: .utility) {
            try? await manager.disconnectShare(gracefully: gracefully)
        }
    }

    private static func key(for mount: SMBMount, password: String) -> Key {
        Key(
            serverURL: mount.serverURL ?? URL(string: "smb://invalid")!,
            domain: mount.domain,
            username: mount.username.isEmpty ? "guest" : mount.username,
            share: mount.share,
            encrypted: mount.requiresEncryption,
            // A cheap rolling hash keeps the password out of the key while
            // still distinguishing credentials; the manager holds the real
            // credential either way.
            passwordFingerprint: password.unicodeScalars.reduce(5381) { ($0 &* 33) &+ Int($1.value) }
        )
    }
}

private final class SMBRemoteAssetResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let service: any SMBServing
    let mount: SMBMount
    let item: SMBRemoteItem
    let password: String
    let delegateQueue = DispatchQueue(label: "com.bryce.vault.smb-preview-loader")

    private let lock = NSLock()
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]
    private let maximumRange: Int

    init(
        service: any SMBServing,
        mount: SMBMount,
        item: SMBRemoteItem,
        password: String,
        maximumRange: Int
    ) {
        self.service = service
        self.mount = mount
        self.item = item
        self.password = password
        self.maximumRange = maximumRange
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        let identifier = ObjectIdentifier(loadingRequest)
        let task = Task { [weak self, loadingRequest] in
            guard let self else { return }
            defer { remove(identifier) }
            do {
                try await fulfill(loadingRequest)
            } catch {
                loadingRequest.finishLoading(with: error)
            }
        }
        lock.lock()
        requests[identifier] = task
        lock.unlock()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let identifier = ObjectIdentifier(loadingRequest)
        lock.lock()
        let task = requests.removeValue(forKey: identifier)
        lock.unlock()
        task?.cancel()
    }

    private func remove(_ identifier: ObjectIdentifier) {
        lock.lock()
        requests.removeValue(forKey: identifier)
        lock.unlock()
    }

    private func fulfill(_ loadingRequest: AVAssetResourceLoadingRequest) async throws {
        if let information = loadingRequest.contentInformationRequest {
            information.contentType = item.contentType.identifier
            information.contentLength = item.byteCount
            information.isByteRangeAccessSupported = true
            information.isEntireLengthAvailableOnDemand = false
        }

        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return
        }

        let start = max(0, dataRequest.currentOffset)
        let remaining = max(0, item.byteCount - start)
        guard remaining > 0 else {
            loadingRequest.finishLoading()
            return
        }

        let requestedLength: Int64
        if dataRequest.requestsAllDataToEndOfResource {
            requestedLength = min(remaining, Int64(maximumRange))
        } else {
            requestedLength = min(
                remaining,
                min(Int64(maximumRange), Int64(max(0, dataRequest.requestedLength)))
            )
        }
        guard requestedLength > 0 else {
            loadingRequest.finishLoading()
            return
        }

        let bytes = try await service.read(
            mount: mount,
            path: item.path,
            range: UInt64(start)..<UInt64(start + requestedLength),
            password: password
        )
        try Task.checkCancellation()
        guard !bytes.isEmpty else {
            loadingRequest.finishLoading()
            return
        }
        dataRequest.respond(with: bytes)
        loadingRequest.finishLoading()
    }
}

private enum SMBRemoteVideoThumbnail {
    static func data(
        service: any SMBServing,
        mount: SMBMount,
        item: SMBRemoteItem,
        password: String,
        maximumRange: Int
    ) async -> Data? {
        let loader = SMBRemoteAssetResourceLoader(
            service: service,
            mount: mount,
            item: item,
            password: password,
            maximumRange: maximumRange
        )
        let url = URL(string: "smb-preview://(UUID().uuidString)/(item.id.hashValue)")!
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(loader, queue: loader.delegateQueue)
        defer { asset.resourceLoader.setDelegate(nil, queue: nil) }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        let duration = try? await asset.load(.duration)
        let firstTime = duration?.isNumeric == true && duration!.seconds > 0.5
            ? CMTime(seconds: 0.5, preferredTimescale: 600)
            : .zero

        if let thumbnail = await generateData(generator: generator, at: firstTime) {
            return thumbnail
        }
        if firstTime != .zero {
            return await generateData(generator: generator, at: .zero)
        }
        return nil
    }

    private static func generateData(generator: AVAssetImageGenerator, at time: CMTime) async -> Data? {
        await withCheckedContinuation { continuation in
            generator.generateCGImageAsynchronously(for: time) { image, _, _ in
                let data = image.flatMap { UIImage(cgImage: $0).jpegData(compressionQuality: 0.72) }
                continuation.resume(returning: data)
            }
        }
    }
}
