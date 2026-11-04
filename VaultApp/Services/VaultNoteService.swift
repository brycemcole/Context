import Foundation
import UniformTypeIdentifiers

extension UTType {
    static let contextNote = UTType(
        exportedAs: "com.bryce.context.note",
        conformingTo: .text
    )
}

struct NoteDocument: Codable, Equatable, Sendable {
    var version: Int
    var title: String
    var body: String
    var createdAt: Date
    var updatedAt: Date
}

/// Notes written inside the app. A note is a small JSON document encrypted
/// into the vault like every other blob; the note body is additionally copied
/// into the entry's searchable text so encrypted full-text search finds it
/// without running OCR on a digital document.
enum VaultNoteService {
    static let fileExtension = "contextnote"
    static let documentVersion = 1
    /// Matches `VaultOCRService.maximumStoredCharacters` so a note's searchable
    /// text never exceeds what the rest of the index tolerates.
    static let maximumBodyCharacters = 500_000
    static let maximumTitleCharacters = 200

    static func emptyDocument() -> NoteDocument {
        NoteDocument(
            version: documentVersion,
            title: "",
            body: "",
            createdAt: Date(),
            updatedAt: Date()
        )
    }

    static func makeDocument(title: String, body: String, createdAt: Date = Date()) -> NoteDocument {
        NoteDocument(
            version: documentVersion,
            title: normalizedTitle(title),
            body: normalizedBody(body),
            createdAt: normalizedDate(createdAt),
            updatedAt: normalizedDate(Date())
        )
    }

    /// Notes never benefit from sub-second timestamps, and numeric JSON round
    /// trips through reference-date arithmetic perturb them by microseconds —
    /// enough to make a freshly written document compare unequal to itself
    /// after a load. Whole seconds round trip exactly.
    private static func normalizedDate(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }

    static func makeImportPayload(from document: NoteDocument) throws -> ImportPayload {
        ImportPayload(
            data: try encode(document),
            originalName: "\(fileNameBase(for: document)).\(fileExtension)",
            contentType: .contextNote,
            kind: .note,
            displayTitle: document.title.isEmpty ? "New Note" : document.title,
            displaySubtitle: cardPreview(from: removingEmbeddedImageData(from: document.body))
        )
    }

    static func encode(_ document: NoteDocument) throws -> Data {
        let encoder = JSONEncoder()
        // Numeric timestamps keep the round trip lossless; ISO 8601 drops
        // sub-second precision and would make every saved note compare
        // unequal to the document just written.
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(document)
    }

    static func loadDocument(at url: URL) throws -> NoteDocument {
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(NoteDocument.self, from: data)
    }

    /// Body text copied into `VaultEntry.ocrText` for encrypted search.
    static func searchableText(for document: NoteDocument) -> String? {
        let body = removingEmbeddedImageData(from: document.body).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        return String(body.prefix(maximumBodyCharacters))
    }

    /// A short single-line summary shown under the note title in list views.
    static func displayPreview(for document: NoteDocument) -> String? {
        let firstLine = removingEmbeddedImageData(from: document.body)
            .components(separatedBy: .newlines)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let firstLine, !firstLine.isEmpty else { return nil }
        return String(firstLine.prefix(120))
    }

    static func cardPreview(from text: String) -> String? {
        let source = String(text.prefix(2_048))
            .replacingOccurrences(of: #"!\[([^\]]*)\]\([^)]*(?:\)|$)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^\s*(?:```|~~~)[^\n]*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^\s{0,3}(?:#{1,6}\s+|>\s?|[-*+]\s+(?:\[[ xX]\]\s*)?)"#, with: "", options: .regularExpression)
        let parsed = try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        let plain = parsed.map { String($0.characters) } ?? source
        let preview = plain.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return preview.isEmpty ? nil : String(preview.prefix(320))
    }

    /// Replaces inline `![alt](data:...)` images with their alt text so base64
    /// payloads never reach the search index or list previews.
    static func removingEmbeddedImageData(from text: String) -> String {
        guard text.contains("](data:") else { return text }
        var output = ""
        var cursor = text.startIndex
        while let marker = text.range(of: "](data:", range: cursor..<text.endIndex) {
            guard let closing = text[marker.upperBound...].firstIndex(of: ")"),
                  let opening = text[cursor..<marker.lowerBound].range(of: "![", options: .backwards)
            else {
                output += text[cursor..<marker.upperBound]
                cursor = marker.upperBound
                continue
            }
            output += text[cursor..<opening.lowerBound]
            output += text[opening.upperBound..<marker.lowerBound]
            cursor = text.index(after: closing)
        }
        output += text[cursor...]
        return output
    }

    static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd"]

    /// List title and preview for a raw Markdown file, so it reads like a note.
    static func markdownSummary(forFileNamed name: String, data: Data) -> (title: String?, preview: String?)? {
        guard markdownExtensions.contains(URL(fileURLWithPath: name).pathExtension.lowercased()) else { return nil }
        return markdownSummary(String(decoding: data.prefix(64 * 1024), as: UTF8.self))
    }

    static func markdownSummary(_ text: String) -> (title: String?, preview: String?) {
        var title: String?
        var preview: String?
        for raw in removingEmbeddedImageData(from: text).split(separator: "\n", omittingEmptySubsequences: true).prefix(60) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if title == nil, line.hasPrefix("#") {
                let heading = line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                if !heading.isEmpty { title = String(heading.prefix(maximumTitleCharacters)); continue }
            }
            if preview == nil, !line.hasPrefix("#"), !line.hasPrefix("---"), !line.hasPrefix("```") {
                preview = String(line.replacingOccurrences(of: "**", with: "").prefix(120))
            }
            if title != nil, preview != nil { break }
        }
        return (title, preview)
    }

    static func normalizedTitle(_ title: String) -> String {
        String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maximumTitleCharacters))
    }

    static func normalizedBody(_ body: String) -> String {
        String(body.prefix(maximumBodyCharacters))
    }

    private static func fileNameBase(for document: NoteDocument) -> String {
        let base = document.title.isEmpty ? "Note" : document.title
        return sanitizedFileNameBase(base)
    }

    private static func sanitizedFileNameBase(_ value: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\").union(.newlines)
        let cleaned = value.components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "Note" : String(cleaned.prefix(maximumTitleCharacters))
    }
}
