import Foundation
import PDFKit
import UIKit
import UniformTypeIdentifiers
import Vision

/// Private content extraction for encrypted search. This service has no network
/// dependency: it uses only PDFKit and Apple's on-device Vision recognizer.
enum VaultOCRService {
    static let currentVersion = 1
    static let maximumStoredCharacters = 500_000

    static func supports(_ type: UTType) -> Bool {
        guard type.identifier != UTType.contextBitcoinWallet.identifier else { return false }
        // Note bodies are already digital text copied into the entry's
        // searchable text at save time; running OCR on them is pointless.
        guard type.identifier != UTType.contextNote.identifier else { return false }
        // Page archives carry their article text into the searchable index at
        // capture time; the ZIP itself holds nothing OCR could read.
        guard type.identifier != UTType.contextPage.identifier,
              type.identifier != UTType.contextStore.identifier else { return false }
        return type.conforms(to: .image)
            || type.conforms(to: .pdf)
            || type.conforms(to: .plainText)
            || type.conforms(to: .text)
    }

    static func extractText(from url: URL, contentType: UTType) async -> String? {
        if contentType.conforms(to: .pdf) {
            return await extractPDFText(from: url)
        }
        if contentType.conforms(to: .image) {
            guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return nil }
            return normalized(await recognizeText(in: data))
        }
        if contentType.conforms(to: .plainText) || contentType.conforms(to: .text) {
            guard let data = try? boundedData(from: url) else { return nil }
            return normalized(String(decoding: data, as: UTF8.self))
        }
        return nil
    }

    static func normalized(_ value: String) -> String? {
        let lines = value
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        var result = lines.joined(separator: "\n")
        if result.count > maximumStoredCharacters {
            result = String(result.prefix(maximumStoredCharacters))
        }
        return result
    }

    private static func extractPDFText(from url: URL) async -> String? {
        guard let document = PDFDocument(url: url) else { return nil }
        var extracted: [String] = []
        var characterCount = 0
        for pageIndex in 0..<document.pageCount {
            guard !Task.isCancelled, characterCount < maximumStoredCharacters,
                  let page = document.page(at: pageIndex) else { break }
            let embedded = page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let pageText: String
            if !embedded.isEmpty {
                pageText = embedded
            } else {
                // Each page render's bitmaps must be drained before the next
                // page starts; only the CGImage survives the pool. Vision
                // consumes it directly, so no JPEG round-trip is needed.
                let cgImage: CGImage? = autoreleasepool {
                    page.thumbnail(of: CGSize(width: 1800, height: 1800), for: .mediaBox).cgImage
                }
                guard let cgImage else { continue }
                pageText = await recognizeText(in: cgImage)
            }
            guard let clean = normalized(pageText) else { continue }
            extracted.append(clean)
            characterCount += clean.count
        }
        return normalized(extracted.joined(separator: "\n\n"))
    }

    private static func recognizeText(in data: Data) async -> String {
        do {
            return try await makeTextRequest().perform(on: data)
                .map(\.transcript)
                .joined(separator: "\n")
        } catch {
            return ""
        }
    }

    private static func recognizeText(in image: CGImage) async -> String {
        do {
            return try await makeTextRequest().perform(on: image)
                .map(\.transcript)
                .joined(separator: "\n")
        } catch {
            return ""
        }
    }

    private static func makeTextRequest() -> RecognizeTextRequest {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = true
        return request
    }

    private static func boundedData(from url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: 4 * 1024 * 1024) ?? Data()
    }
}
