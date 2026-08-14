import Foundation
import UIKit

struct VaultImageFingerprint: Codable, Equatable, Hashable, Sendable {
    let differenceHash: String
    let averageRed: UInt8
    let averageGreen: UInt8
    let averageBlue: UInt8
    let pixelWidth: Int
    let pixelHeight: Int
}

enum VaultImageSimilarity {
    /// Conservative default: visually related photos still need roughly 90%
    /// fingerprint similarity before automatic duplicate routing.
    static let duplicateThreshold = 0.90

    static func fingerprint(for data: Data) -> VaultImageFingerprint? {
        guard let image = UIImage(data: data) else { return nil }
        return fingerprint(for: image)
    }

    static func fingerprint(for image: UIImage) -> VaultImageFingerprint? {
        guard let source = image.cgImage else { return nil }

        let width = 9
        let height = 8
        let bytesPerPixel = 4
        var pixels = [UInt8](repeating: 0, count: width * height * bytesPerPixel)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * bytesPerPixel,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.interpolationQuality = .medium
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))

        var differenceHash: UInt64 = 0
        var redTotal = 0
        var greenTotal = 0
        var blueTotal = 0
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * bytesPerPixel
                redTotal += Int(pixels[offset])
                greenTotal += Int(pixels[offset + 1])
                blueTotal += Int(pixels[offset + 2])
                guard x < width - 1 else { continue }
                let nextOffset = offset + bytesPerPixel
                let currentLuma = luma(red: pixels[offset], green: pixels[offset + 1], blue: pixels[offset + 2])
                let nextLuma = luma(red: pixels[nextOffset], green: pixels[nextOffset + 1], blue: pixels[nextOffset + 2])
                differenceHash <<= 1
                if currentLuma > nextLuma { differenceHash |= 1 }
            }
        }

        let pixelCount = width * height
        return VaultImageFingerprint(
            differenceHash: String(format: "%016llx", differenceHash),
            averageRed: UInt8(redTotal / pixelCount),
            averageGreen: UInt8(greenTotal / pixelCount),
            averageBlue: UInt8(blueTotal / pixelCount),
            pixelWidth: source.width,
            pixelHeight: source.height
        )
    }

    static func similarity(_ lhs: VaultImageFingerprint, _ rhs: VaultImageFingerprint) -> Double {
        guard let leftHash = UInt64(lhs.differenceHash, radix: 16),
              let rightHash = UInt64(rhs.differenceHash, radix: 16) else { return 0 }

        let structural = 1 - (Double((leftHash ^ rightHash).nonzeroBitCount) / 64)
        let red = Double(Int(lhs.averageRed) - Int(rhs.averageRed))
        let green = Double(Int(lhs.averageGreen) - Int(rhs.averageGreen))
        let blue = Double(Int(lhs.averageBlue) - Int(rhs.averageBlue))
        let colorDistance = sqrt(red * red + green * green + blue * blue)
        let color = max(0, 1 - colorDistance / sqrt(3 * 255 * 255))

        // Structure carries most of the signal, while average color prevents
        // flat but unrelated images from sharing the same difference hash.
        return structural * 0.85 + color * 0.15
    }

    static func isLikelyDuplicate(_ lhs: VaultImageFingerprint, _ rhs: VaultImageFingerprint) -> Bool {
        similarity(lhs, rhs) >= duplicateThreshold
    }

    private static func luma(red: UInt8, green: UInt8, blue: UInt8) -> Int {
        (299 * Int(red) + 587 * Int(green) + 114 * Int(blue)) / 1_000
    }
}
