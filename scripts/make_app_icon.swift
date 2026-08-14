#!/usr/bin/env swift

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

private enum IconError: Error, CustomStringConvertible {
    case usage
    case unreadableImage(URL)
    case unsupportedImage
    case contextCreation
    case destinationCreation(URL)
    case writeFailed(URL)

    var description: String {
        switch self {
        case .usage:
            return "Usage: swift Scripts/make_app_icon.swift INPUT_PNG OUTPUT_DIRECTORY"
        case .unreadableImage(let url):
            return "Could not read \(url.path)"
        case .unsupportedImage:
            return "The source must be a square RGB/RGBA PNG"
        case .contextCreation:
            return "Could not create an RGBA bitmap context"
        case .destinationCreation(let url):
            return "Could not create \(url.path)"
        case .writeFailed(let url):
            return "Could not write \(url.path)"
        }
    }
}

private struct Pixel {
    var red: UInt8
    var green: UInt8
    var blue: UInt8
    var alpha: UInt8
}

private func loadPixels(from url: URL) throws -> (pixels: [Pixel], width: Int, height: Int) {
    guard
        let source = CGImageSourceCreateWithURL(url as CFURL, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else {
        throw IconError.unreadableImage(url)
    }

    let width = image.width
    let height = image.height
    guard width == height, width > 0 else { throw IconError.unsupportedImage }

    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    guard let context = CGContext(
        data: &bytes,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue
    ) else {
        throw IconError.contextCreation
    }

    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

    var pixels = [Pixel]()
    pixels.reserveCapacity(width * height)
    for offset in stride(from: 0, to: bytes.count, by: 4) {
        pixels.append(Pixel(
            red: bytes[offset],
            green: bytes[offset + 1],
            blue: bytes[offset + 2],
            alpha: bytes[offset + 3]
        ))
    }
    return (pixels, width, height)
}

private func isPaperWhite(_ pixel: Pixel) -> Bool {
    let minimum = min(pixel.red, pixel.green, pixel.blue)
    let maximum = max(pixel.red, pixel.green, pixel.blue)
    return minimum >= 238 && Int(maximum) - Int(minimum) <= 14
}

private func floodFillPaper(
    pixels: [Pixel],
    width: Int,
    height: Int,
    seeds: [(Int, Int)]
) -> [Bool] {
    var removed = [Bool](repeating: false, count: width * height)
    var queue = [Int]()
    queue.reserveCapacity(width * height / 2)

    for (x, y) in seeds where x >= 0 && y >= 0 && x < width && y < height {
        let index = y * width + x
        guard !removed[index], isPaperWhite(pixels[index]) else { continue }
        removed[index] = true
        queue.append(index)
    }

    var cursor = 0
    while cursor < queue.count {
        let index = queue[cursor]
        cursor += 1
        let x = index % width
        let y = index / width

        let neighbors = [
            x > 0 ? index - 1 : -1,
            x + 1 < width ? index + 1 : -1,
            y > 0 ? index - width : -1,
            y + 1 < height ? index + width : -1,
        ]
        for neighbor in neighbors where neighbor >= 0 {
            if !removed[neighbor], isPaperWhite(pixels[neighbor]) {
                removed[neighbor] = true
                queue.append(neighbor)
            }
        }
    }
    return removed
}

private func writePNG(pixels: [Pixel], width: Int, height: Int, to url: URL) throws {
    var bytes = [UInt8]()
    bytes.reserveCapacity(pixels.count * 4)
    for pixel in pixels {
        bytes.append(pixel.red)
        bytes.append(pixel.green)
        bytes.append(pixel.blue)
        bytes.append(pixel.alpha)
    }

    guard let provider = CGDataProvider(data: Data(bytes) as CFData) else {
        throw IconError.contextCreation
    }
    guard let image = CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            .union(.byteOrder32Big),
        provider: provider,
        decode: nil,
        shouldInterpolate: true,
        intent: .defaultIntent
    ) else {
        throw IconError.contextCreation
    }

    guard let destination = CGImageDestinationCreateWithURL(
        url as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        throw IconError.destinationCreation(url)
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw IconError.writeFailed(url) }
}

private func run() throws {
    guard CommandLine.arguments.count == 3 else { throw IconError.usage }

    let inputURL = URL(fileURLWithPath: CommandLine.arguments[1])
    let outputDirectory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
    try FileManager.default.createDirectory(
        at: outputDirectory,
        withIntermediateDirectories: true
    )

    let source = try loadPixels(from: inputURL)
    let width = source.width
    let height = source.height

    var edgeSeeds = [(Int, Int)]()
    edgeSeeds.reserveCapacity((width + height) * 2)
    for x in 0..<width {
        edgeSeeds.append((x, 0))
        edgeSeeds.append((x, height - 1))
    }
    for y in 0..<height {
        edgeSeeds.append((0, y))
        edgeSeeds.append((width - 1, y))
    }

    // The central hole is intentionally transparent too. Because its white region is
    // enclosed by the gold hub, it needs a separate flood-fill seed.
    edgeSeeds.append((width / 2, height / 2))
    let removed = floodFillPaper(
        pixels: source.pixels,
        width: width,
        height: height,
        seeds: edgeSeeds
    )

    var gold = source.pixels
    for index in gold.indices {
        if removed[index] {
            gold[index] = Pixel(red: 0, green: 0, blue: 0, alpha: 0)
        }
    }

    let goldURL = outputDirectory.appendingPathComponent("GoldDisc.png")
    try writePNG(pixels: gold, width: width, height: height, to: goldURL)
    print("Wrote \(goldURL.path)")
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
