import Foundation
import FoundationModels
import PDFKit
import UIKit
import UniformTypeIdentifiers
import Vision

enum SmartFileNamingService {
    static func suggestedName(for url: URL, contentType: UTType, originalName: String) async -> String? {
        guard let imageData = previewImageData(for: url, contentType: contentType) else { return nil }

        async let textResult = recognizedText(in: imageData)
        async let labelsResult = imageLabels(in: imageData)
        let (text, labels) = await (textResult, labelsResult)
        guard !text.isEmpty || !labels.isEmpty else { return nil }

        let stem: String
        if SystemLanguageModel.default.isAvailable,
           let refined = await refinedName(text: text, labels: labels) {
            stem = refined
        } else if let usefulLine = text.first(where: { $0.count >= 3 }) {
            stem = usefulLine
        } else {
            stem = labels.prefix(3).joined(separator: " ")
        }

        let clean = sanitizedStem(stem)
        guard !clean.isEmpty else { return nil }
        let ext = URL(fileURLWithPath: originalName).pathExtension
        return ext.isEmpty ? clean : "\(clean).\(ext.lowercased())"
    }

    private static func previewImageData(for url: URL, contentType: UTType) -> Data? {
        if contentType.conforms(to: .image) { return try? Data(contentsOf: url) }
        if contentType.conforms(to: .pdf),
           let page = PDFDocument(url: url)?.page(at: 0) {
            let bounds = page.bounds(for: .mediaBox)
            let scale = min(2, 1600 / max(bounds.width, bounds.height))
            let size = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
            let renderer = UIGraphicsImageRenderer(size: size)
            let image = renderer.image { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                context.cgContext.translateBy(x: 0, y: size.height)
                context.cgContext.scaleBy(x: scale, y: -scale)
                page.draw(with: .mediaBox, to: context.cgContext)
            }
            return image.jpegData(compressionQuality: 0.82)
        }
        return nil
    }

    private static func recognizedText(in data: Data) async -> [String] {
        do {
            var request = RecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.automaticallyDetectsLanguage = true
            request.usesLanguageCorrection = true
            return try await request.perform(on: data)
                .map(\.transcript)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .prefix(12)
                .map { String($0) }
        } catch { return [] }
    }

    private static func imageLabels(in data: Data) async -> [String] {
        do {
            return try await ClassifyImageRequest().perform(on: data)
                .filter { $0.confidence >= 0.12 }
                .prefix(5)
                .map(\.identifier)
        } catch { return [] }
    }

    private static func refinedName(text: [String], labels: [String]) async -> String? {
        let session = LanguageModelSession(instructions: """
            Create concise, descriptive file names. Return only a human-readable title of two to seven words, without an extension, quotes, punctuation, or commentary. Never invent proper nouns that are not in the supplied evidence.
            """)
        do {
            let response = try await session.respond(to: "OCR text: \(text.prefix(12).joined(separator: " | "))\nImage labels: \(labels.joined(separator: ", "))")
            return response.content
        } catch { return nil }
    }

    static func sanitizedStem(_ value: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let pieces = value
            .components(separatedBy: forbidden)
            .joined(separator: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        return pieces.prefix(7).joined(separator: " ").prefix(80).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
    }
}
