import Foundation
import ImageIO
import AppKit
import PDFKit

enum MacThumbnails {
    /// Small-ish decoded JPEG thumbnail for a local image, using ImageIO so we
    /// never decode the full source resolution just to make a grid thumbnail.
    static func thumbnailJPEGData(at url: URL, maxPixelSize: Int = 512) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return image.jpegData(compressionQuality: 0.8)
    }

    static func pdfThumbnailData(url: URL, maxPixelSize: Int = 512) -> Data? {
        guard let doc = PDFDocument(url: url), let page = doc.page(at: 0) else { return nil }
        let image = page.thumbnail(of: NSSize(width: maxPixelSize, height: maxPixelSize), for: .mediaBox)
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else {
            return nil
        }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }
}

// Small helper bridging the CoreGraphics image to an NSImage/NSBitmapImageRep
// based byte stream, and to the store's image thumbnail helpers.
extension CGImage {
    func jpegData(compressionQuality: CGFloat) -> Data? {
        let rep = NSBitmapImageRep(cgImage: self)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: compressionQuality])
    }
}

extension MacVaultStore {
    static func macThumbnailJPEGData(at url: URL) -> Data? {
        MacThumbnails.thumbnailJPEGData(at: url)
    }

    static func macPdfThumbnailData(url: URL) -> Data? {
        MacThumbnails.pdfThumbnailData(url: url)
    }
}
