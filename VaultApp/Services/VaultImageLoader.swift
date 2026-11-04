import ImageIO
import UIKit

private actor VaultImageDecodeGate {
    private let limit: Int
    private var active = 0
    private var waiters: [(UUID, CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func acquire() async -> Bool {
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
                waiters.append((id, continuation))
            }
        }, onCancel: {
            Task { await self.cancel(id: id) }
        })
    }

    func release() {
        if waiters.isEmpty {
            active = max(0, active - 1)
        } else {
            let (_, continuation) = waiters.removeFirst()
            continuation.resume(returning: true)
        }
    }

    private func cancel(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.0 == id }) else { return }
        let (_, continuation) = waiters.remove(at: index)
        continuation.resume(returning: false)
    }
}

private actor VaultDecodedImageCache {
    private nonisolated(unsafe) let images = NSCache<NSString, UIImage>()
    private let decodeGate = VaultImageDecodeGate(limit: 2)
    private var requests: [String: Task<UIImage?, Never>] = [:]
    private var waiterCounts: [String: Int] = [:]
    private var generation = 0

    init(countLimit: Int = 20, costLimit: Int = 256 * 1_024 * 1_024) {
        // Keep a full reader burst decoded so scrolling normally performs no
        // image work. The byte cap remains authoritative for unusually large
        // pages, and NSCache can shed pages immediately under memory pressure.
        images.countLimit = countLimit
        images.totalCostLimit = costLimit
    }

    private nonisolated static func cacheKey(for url: URL, maxPixelSize: Int) -> String {
        let metadata = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modified = (metadata?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
        let size = (metadata?[.size] as? NSNumber)?.int64Value ?? 0
        let inode = (metadata?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return "\(url.path)#\(maxPixelSize)#\(modified)#\(size)#\(inode)"
    }

    nonisolated func cachedImage(at url: URL, maxPixelSize: Int) -> UIImage? {
        images.object(forKey: Self.cacheKey(for: url, maxPixelSize: maxPixelSize) as NSString)
    }

    func image(at url: URL, maxPixelSize: Int, priority: TaskPriority) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let key = Self.cacheKey(for: url, maxPixelSize: maxPixelSize)
        if let cached = images.object(forKey: key as NSString) { return cached }

        let requestGeneration = generation
        let request: Task<UIImage?, Never>
        if let existing = requests[key] {
            request = existing
        } else {
            let decodeGate = self.decodeGate
            request = Task.detached(priority: priority) {
                guard !Task.isCancelled else { return nil as UIImage? }
                guard await decodeGate.acquire() else { return nil }
                let image = VaultImageLoader.downsampledImage(at: url, maxPixelSize: maxPixelSize)
                await decodeGate.release()
                return image
            }
            requests[key] = request
        }
        waiterCounts[key, default: 0] += 1
        let image = await withTaskCancellationHandler {
            await request.value
        } onCancel: {
            Task { await self.abandon(key: key, request: request) }
        }
        guard requestGeneration == generation else { return nil }
        if requests[key] == request {
            requests[key] = nil
            waiterCounts[key] = nil
        }
        if let image {
            let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            images.setObject(image, forKey: key as NSString, cost: cost)
        }
        return image
    }
    private func abandon(key: String, request: Task<UIImage?, Never>) {
        guard requests[key] == request else { return }
        let remaining = (waiterCounts[key] ?? 1) - 1
        guard remaining <= 0 else {
            waiterCounts[key] = remaining
            return
        }
        requests[key] = nil
        waiterCounts[key] = nil
        request.cancel()
    }

    func clear() {
        generation &+= 1
        requests.values.forEach { $0.cancel() }
        requests.removeAll()
        waiterCounts.removeAll()
        images.removeAllObjects()
    }
}

enum VaultImageLoader {
    static let mangaDecodedCostLimit: Int = {
        let megabytes = Int(min(ProcessInfo.processInfo.physicalMemory / 16, UInt64(Int.max)) >> 20)
        return min(512, max(192, megabytes)) << 20
    }()
    private static let decodedImages = VaultDecodedImageCache(countLimit: 40, costLimit: mangaDecodedCostLimit)
    private static let thumbnails = VaultDecodedImageCache(countLimit: 320, costLimit: 200 * 1_024 * 1_024)

    static func isAnimatedGIF(at url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(source) as String? == "com.compuserve.gif" else { return false }
        return CGImageSourceGetCount(source) > 1
    }

    /// GIF or WebP with more than one frame; both play through ImageIO at the
    /// file's own frame timing, so 60 fps WebP keeps its 16 ms cadence.
    static func isAnimatedImage(at url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(source) as String?,
              type == "com.compuserve.gif" || type == "org.webmproject.webp" else { return false }
        return CGImageSourceGetCount(source) > 1
    }

    /// Decoded cell images keyed by entry and derivative rather than by the
    /// decrypted scratch file, so a cell that LazyVGrid recreated during a
    /// scroll can paint synchronously before any async work starts.
    private nonisolated(unsafe) static let displayedThumbnails: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 600
        cache.totalCostLimit = 96 * 1_024 * 1_024
        return cache
    }()

    private static func displayKey(entryID: UUID, thumbnailBlobName: String?, maxPixelSize: Int) -> NSString {
        "\(entryID.uuidString)#\(thumbnailBlobName ?? "-")#\(maxPixelSize)" as NSString
    }

    static func displayedThumbnail(entryID: UUID, thumbnailBlobName: String?, maxPixelSize: Int) -> UIImage? {
        displayedThumbnails.object(forKey: displayKey(entryID: entryID, thumbnailBlobName: thumbnailBlobName, maxPixelSize: maxPixelSize))
    }

    static func storeDisplayedThumbnail(_ image: UIImage, entryID: UUID, thumbnailBlobName: String?, maxPixelSize: Int) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        displayedThumbnails.setObject(
            image,
            forKey: displayKey(entryID: entryID, thumbnailBlobName: thumbnailBlobName, maxPixelSize: maxPixelSize),
            cost: cost
        )
    }

    static func clearCaches() async {
        displayedThumbnails.removeAllObjects()
        await thumbnails.clear()
        await decodedImages.clear()
    }

    static func thumbnailImage(
        at url: URL,
        maxPixelSize: Int = VaultThumbnailFormat.maxPixelSize,
        priority: TaskPriority = .utility
    ) async -> UIImage? {
        await thumbnails.image(at: url, maxPixelSize: maxPixelSize, priority: priority)
    }

    /// Decodes directly to a bounded bitmap so a large camera/comic image never
    /// allocates its full source resolution merely to fit an iPhone display.
    static func downsampledImage(at url: URL, maxPixelSize: Int = 4096) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return downsampledImage(from: source, maxPixelSize: maxPixelSize)
    }

    /// Reads only a bounded decoded bitmap from image data. This avoids
    /// decoding a multi-megapixel camera image merely to make a grid thumb.
    static func downsampledImage(from data: Data, maxPixelSize: Int = 4096) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return downsampledImage(from: source, maxPixelSize: maxPixelSize)
    }

    static func thumbnailJPEGData(at url: URL) -> Data? {
        downsampledImage(at: url, maxPixelSize: VaultThumbnailFormat.maxPixelSize)?
            .jpegData(compressionQuality: VaultThumbnailFormat.jpegQuality)
    }

    static func thumbnailJPEGData(from data: Data) -> Data? {
        downsampledImage(from: data, maxPixelSize: VaultThumbnailFormat.maxPixelSize)?
            .jpegData(compressionQuality: VaultThumbnailFormat.jpegQuality)
    }

    private static func downsampledImage(from source: CGImageSource, maxPixelSize: Int) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: image)
    }

    /// A full manga page only needs enough pixels to cover the physical display.
    /// The small overscan keeps zoom-free rendering sharp while avoiding the
    /// 50-70 MB allocations produced by decoding every page at 4K.
    @MainActor
    static func recommendedMangaPagePixelSize(for screen: UIScreen?, vertical: Bool = false) -> Int {
        guard let screen else { return 3_072 }
        let targetEdge: CGFloat
        if vertical {
            // Continuous pages are width-bound. A typical portrait page is
            // about 0.66 as wide as it is tall, so this still covers the full
            // visible width while using roughly half the pixels of the paged
            // zoom path on an iPhone.
            targetEdge = (screen.bounds.width * screen.scale) / 0.66
        } else {
            targetEdge = max(screen.bounds.width, screen.bounds.height) * screen.scale
        }
        let withOverscan = Int((targetEdge * 1.12).rounded(.up))
        let aligned = ((withOverscan + 255) / 256) * 256
        return min(vertical ? 3_072 : 3_584, max(vertical ? 1_792 : 2_048, aligned))
    }

    static func mangaPageImage(
        at url: URL,
        maxPixelSize: Int,
        priority: TaskPriority = .userInitiated
    ) async -> UIImage? {
        await decodedImages.image(at: url, maxPixelSize: maxPixelSize, priority: priority)
    }

    static func cachedMangaPageImage(at url: URL, maxPixelSize: Int) -> UIImage? {
        decodedImages.cachedImage(at: url, maxPixelSize: maxPixelSize)
    }
}

@MainActor
final class VaultGIFPlayback {
    private var generation = UUID()
    private var url: URL?

    func update(url: URL?, isPlaying: Bool, imageView: UIImageView) {
        let requestedURL = isPlaying ? url : nil
        guard requestedURL != self.url else { return }
        stop()
        guard let requestedURL else { return }
        self.url = requestedURL
        let requestGeneration = generation
        let status = CGAnimateImageAtURLWithBlock(requestedURL as CFURL, nil) { [weak self, weak imageView] _, frame, stop in
            MainActor.assumeIsolated {
                guard let self, self.generation == requestGeneration, let imageView else {
                    stop.pointee = true
                    return
                }
                imageView.image = UIImage(cgImage: frame)
            }
        }
        if status != 0 { stop() }
    }

    func stop() {
        generation = UUID()
        url = nil
    }
}
