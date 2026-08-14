import ImageIO
import UIKit

private actor VaultDecodedImageCache {
    private let images = NSCache<NSString, UIImage>()
    private var requests: [String: Task<UIImage?, Never>] = [:]

    init() {
        // Keep a full reader burst decoded so scrolling normally performs no
        // image work. The byte cap remains authoritative for unusually large
        // pages, and NSCache can shed pages immediately under memory pressure.
        images.countLimit = 20
        images.totalCostLimit = 256 * 1_024 * 1_024
    }

    func image(at url: URL, maxPixelSize: Int, priority: TaskPriority) async -> UIImage? {
        let key = "\(url.path)#\(maxPixelSize)"
        if let cached = images.object(forKey: key as NSString) { return cached }
        if let request = requests[key] { return await request.value }

        let request = Task.detached(priority: priority) {
            VaultImageLoader.downsampledImage(at: url, maxPixelSize: maxPixelSize)
        }
        requests[key] = request
        let image = await request.value
        requests[key] = nil
        if let image {
            let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            images.setObject(image, forKey: key as NSString, cost: cost)
        }
        return image
    }
}

enum VaultImageLoader {
    private static let decodedImages = VaultDecodedImageCache()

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
}
