import AVFoundation
import CryptoKit
import Foundation

/// Feeds AVFoundation video playback directly from an encrypted blob,
/// decrypting only the byte ranges AVFoundation actually requests instead of
/// the whole file up front. This is what lets a video start playing almost
/// immediately instead of waiting on a full decrypt-to-disk pass, which for
/// a multi-hundred-MB file was the dominant cause of the "slow to open" lag.
/// The blob does not need to be fully downloaded either: pointed at an
/// iCloud Drive placeholder, the underlying reader waits out on-demand
/// materialization per read (see `VaultCrypto.StreamingBlobReader`), so
/// playback streams the encrypted blob straight from the cloud.
// All mutable state (the reader's file handle) is only ever touched from
// `queue`, which every entry point below is either bound to (the delegate
// callback) or dispatches through — safe to hand across the actor boundary.
final class VaultVideoResourceLoaderDelegate: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let urlScheme = "vaultstream"

    private let reader: VaultCrypto.StreamingBlobReader
    private let contentTypeIdentifier: String
    private let queue = DispatchQueue(label: "com.bryce.vault.video-stream-loader")
    // The vault's storage folder may be a security-scoped external
    // location (Files/iCloud Drive). Reads can happen at any point during
    // playback (seeking, buffering), so scoped access is held open for this
    // object's whole lifetime rather than around a single call.
    private let folderURL: URL
    private let didAccessFolder: Bool

    private init(reader: VaultCrypto.StreamingBlobReader, contentTypeIdentifier: String, folderURL: URL, didAccessFolder: Bool) {
        self.reader = reader
        self.contentTypeIdentifier = contentTypeIdentifier
        self.folderURL = folderURL
        self.didAccessFolder = didAccessFolder
    }

    deinit {
        if didAccessFolder { folderURL.stopAccessingSecurityScopedResource() }
    }

    /// Builds a playable asset backed by this loader. Throws if the source
    /// blob isn't in the streamable (VLT5) format; callers should fall back
    /// to a full decrypt in that case. The returned delegate must be kept
    /// alive for as long as the asset/player is in use — AVFoundation only
    /// holds a weak reference to it.
    static func makeAsset(
        entry: VaultEntry,
        folderURL: URL,
        key: SymmetricKey,
        contentTypeIdentifier: String
    ) throws -> (asset: AVURLAsset, delegate: VaultVideoResourceLoaderDelegate) {
        try makeAsset(
            blobURL: VaultStore.blobFileURL(for: entry, folderURL: folderURL),
            accessFolderURL: folderURL,
            key: key,
            purpose: "blob:\(entry.id.uuidString)",
            contentTypeIdentifier: contentTypeIdentifier
        )
    }

    /// Same, for an explicitly resolved blob URL — used to stream an entry's
    /// iCloud mirror copy in place instead of requiring a local blob. The
    /// mirror holds byte-identical encrypted blobs, so the same purpose
    /// string derives the same chunk keys.
    static func makeAsset(
        blobURL: URL,
        accessFolderURL: URL,
        key: SymmetricKey,
        purpose: String,
        contentTypeIdentifier: String
    ) throws -> (asset: AVURLAsset, delegate: VaultVideoResourceLoaderDelegate) {
        let didAccess = accessFolderURL.startAccessingSecurityScopedResource()
        do {
            let reader = try VaultCrypto.StreamingBlobReader(sourceURL: blobURL, key: key, purpose: purpose)
            let delegate = VaultVideoResourceLoaderDelegate(
                reader: reader,
                contentTypeIdentifier: contentTypeIdentifier,
                folderURL: accessFolderURL,
                didAccessFolder: didAccess
            )
            var components = URLComponents()
            components.scheme = urlScheme
            components.host = "local"
            components.path = "/\(UUID().uuidString)"
            guard let streamURL = components.url else { throw VaultError.cryptoFailed }
            let asset = AVURLAsset(url: streamURL)
            asset.resourceLoader.setDelegate(delegate, queue: delegate.queue)
            return (asset, delegate)
        } catch {
            if didAccess { accessFolderURL.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        if let infoRequest = loadingRequest.contentInformationRequest {
            infoRequest.contentType = contentTypeIdentifier
            infoRequest.contentLength = Int64(reader.totalPlaintextSize)
            infoRequest.isByteRangeAccessSupported = true
        }
        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }
        // This method runs on `queue` (set via resourceLoader.setDelegate),
        // so doing the decrypt-and-respond work inline here keeps requests
        // serialized against the reader without any extra dispatching.
        fulfill(dataRequest, of: loadingRequest)
        return true
    }

    private func fulfill(_ dataRequest: AVAssetResourceLoadingDataRequest, of loadingRequest: AVAssetResourceLoadingRequest) {
        let totalSize = reader.totalPlaintextSize
        var offset = UInt64(dataRequest.currentOffset)
        let end: UInt64 = dataRequest.requestsAllDataToEndOfResource
            ? totalSize
            : min(totalSize, offset + UInt64(dataRequest.requestedLength))
        do {
            // Served in bounded slices so a single large request (e.g. "all
            // remaining data") doesn't decrypt megabytes before the player
            // sees any bytes, and so cancellation is checked periodically.
            while offset < end, !loadingRequest.isCancelled, !loadingRequest.isFinished {
                let sliceEnd = min(end, offset + 1_048_576)
                let data = try reader.read(range: offset..<sliceEnd)
                guard !data.isEmpty else { break }
                dataRequest.respond(with: data)
                offset += UInt64(data.count)
            }
            if !loadingRequest.isCancelled {
                loadingRequest.finishLoading()
            }
        } catch {
            if !loadingRequest.isCancelled {
                loadingRequest.finishLoading(with: error)
            }
        }
    }
}
