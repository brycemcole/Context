import Foundation

/// Small mailbox for progress reported from a detached worker back to the
/// main actor without introducing a data race.
actor VaultProgressBox {
    private(set) var value: Double = 0

    func set(_ newValue: Double) {
        value = min(max(newValue, 0), 1)
    }
}

/// Field-aware search for the encrypted library.
///
/// The previous implementation flattened every searchable value into one
/// string and asked whether each term appeared anywhere in it. That could not
/// distinguish a title match from a match buried in OCR body text, could not
/// express "only videos", and could not explain *why* a result matched. All
/// three are addressed here while keeping the work purely in-memory over the
/// already-decrypted manifest.

/// A single searchable field, weighted by how strongly a match in it should
/// rank. Names and titles are what people actually remember; OCR body text is
/// valuable but noisy, so it ranks last.
enum VaultSearchField: String, Sendable, CaseIterable {
    case name
    case title
    case author
    case series
    case tag
    case notes
    case folder
    case source
    case kind
    case text

    var weight: Double {
        switch self {
        case .name: 12
        case .title: 10
        case .tag: 9
        case .author: 7
        case .series: 7
        case .notes: 6
        case .folder: 4
        case .source: 3
        case .kind: 3
        case .text: 2
        }
    }
}

/// One term the user typed, optionally constrained to a field.
struct VaultSearchTerm: Equatable, Sendable {
    var text: String
    /// When set, the term must match this field rather than any field.
    var field: VaultSearchField?
    var isNegated: Bool = false
}

/// A parsed query. Free text and scoped tokens (`kind:video`, `tag:receipts`,
/// `is:favorite`) are separated so filters apply before ranking.
struct VaultSearchQuery: Equatable, Sendable {
    var terms: [VaultSearchTerm] = []
    var kinds: Set<VaultItemKind> = []
    var excludedKinds: Set<VaultItemKind> = []
    var requiresFavorite = false
    var excludesFavorite = false
    var requiresText = false
    var excludesText = false
    var requiresNotes = false
    var excludesNotes = false
    var isEmpty: Bool {
        terms.isEmpty
            && kinds.isEmpty
            && excludedKinds.isEmpty
            && !requiresFavorite
            && !excludesFavorite
            && !requiresText
            && !excludesText
            && !requiresNotes
            && !excludesNotes
    }

    static let empty = VaultSearchQuery()

    /// Field prefixes the user can type. Kept deliberately small and guessable.
    private static let fieldAliases: [String: VaultSearchField] = [
        "name": .name,
        "file": .name,
        "title": .title,
        "author": .author,
        "series": .series,
        "tag": .tag,
        "tags": .tag,
        "note": .notes,
        "notes": .notes,
        "folder": .folder,
        "source": .source,
        "site": .source,
        "text": .text,
        "ocr": .text
    ]

    static func parse(_ raw: String) -> VaultSearchQuery {
        var query = VaultSearchQuery()
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).localizedLowercase
        guard !normalized.isEmpty else { return query }

        for rawToken in tokenize(normalized) {
            var token = rawToken
            var negated = false
            if token.hasPrefix("-"), token.count > 1 {
                negated = true
                token.removeFirst()
            }

            guard let separator = token.firstIndex(of: ":"), separator != token.startIndex else {
                query.terms.append(VaultSearchTerm(text: token, field: nil, isNegated: negated))
                continue
            }
            let prefix = String(token[token.startIndex..<separator])
            let value = String(token[token.index(after: separator)...])
            guard !value.isEmpty else {
                query.terms.append(VaultSearchTerm(text: token, field: nil, isNegated: negated))
                continue
            }

            switch prefix {
            case "kind", "type":
                if let kind = kind(for: value) {
                    if negated {
                        query.excludedKinds.insert(kind)
                    } else {
                        query.kinds.insert(kind)
                    }
                } else {
                    query.terms.append(VaultSearchTerm(text: value, field: .kind, isNegated: negated))
                }
            case "is", "has":
                switch value {
                case "favorite", "favourite", "starred":
                    if negated { query.excludesFavorite = true } else { query.requiresFavorite = true }
                case "text", "ocr":
                    if negated { query.excludesText = true } else { query.requiresText = true }
                case "note", "notes":
                    if negated { query.excludesNotes = true } else { query.requiresNotes = true }
                default: query.terms.append(VaultSearchTerm(text: value, field: nil, isNegated: negated))
                }
            default:
                if let field = fieldAliases[prefix] {
                    query.terms.append(VaultSearchTerm(text: value, field: field, isNegated: negated))
                } else {
                    // Unknown prefix: treat the whole token as literal text so
                    // URLs and timestamps keep working.
                    query.terms.append(
                        VaultSearchTerm(text: token, field: nil, isNegated: negated)
                    )
                }
            }
        }
        return query
    }

    static func kind(for value: String) -> VaultItemKind? {
        switch value {
        case "photo", "photos", "image", "images", "picture": .photo
        case "video", "videos", "movie": .video
        case "link", "links", "url": .link
        case "comic", "comics", "manga": .comic
        case "book", "books", "ebook", "epub": .ebook
        case "doc", "docs", "document", "documents", "pdf": .document
        case "audio", "sound", "music", "voice": .audio
        case "wallet", "wallets", "bitcoin", "btc", "seed": .wallet
        case "note", "notes", "memo", "memos": .note
        case "other": .other
        default: nil
        }
    }

    /// Splits on whitespace while honoring "quoted phrases".
    private static func tokenize(_ value: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        for character in value {
            if character == "\"" {
                inQuotes.toggle()
                continue
            }
            if character.isWhitespace, !inQuotes {
                if !current.isEmpty { tokens.append(current) }
                current = ""
                continue
            }
            current.append(character)
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }
}

/// The searchable projection of one entry, split by field.
struct VaultSearchDocument: Sendable {
    var fields: [VaultSearchField: String]
    var kind: VaultItemKind
    var isFavorite: Bool
    var hasText: Bool
    var hasNotes: Bool
    var defaultFields: [VaultSearchField] = [.name]

    func value(for field: VaultSearchField) -> String? { fields[field] }

    static func make(
        entry: VaultEntry,
        folderPath: String
    ) -> VaultSearchDocument {
        var fields: [VaultSearchField: String] = [:]
        func put(_ field: VaultSearchField, _ values: [String?]) {
            let joined = values.compactMap { $0 }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            // Matching is case- and diacritic-insensitive, so a lowercased
            // copy here would only double the corpus's memory footprint.
            guard !joined.isEmpty else { return }
            fields[field] = joined
        }

        put(.name, [entry.originalName])
        put(.title, [entry.linkTitle, entry.linkSubtitle, entry.bookTitle, entry.bookSummary])
        put(.author, [entry.bookAuthor])
        put(.series, [entry.bookSeries])
        put(.tag, [entry.tags?.joined(separator: " ")])
        put(.notes, [entry.userNotes])
        put(.folder, [folderPath])
        put(.source, [entry.sourceURL, entry.sourceApplication])
        put(.kind, [entry.kind.rawValue])
        put(.text, [entry.ocrText, entry.transcriptText])

        return VaultSearchDocument(
            fields: fields,
            kind: entry.kind,
            isFavorite: entry.favorite,
            hasText: [entry.ocrText, entry.transcriptText].contains { value in
                guard let value else { return false }
                return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            },
            hasNotes: !(entry.userNotes ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty,
            defaultFields: entry.isSocialPostArchive ? [.name, .title] : [.name]
        )
    }
}

/// Cheap change signal for reusing a built `VaultSearchDocument`. Whole-entry
/// equality byte-compared potentially hundreds of kilobytes of OCR text per
/// entry per rebuild; bulk text only changes when its index stamp does —
/// every writer updates `ocrIndexedAt`/`ocrVersion` (and the transcript
/// pair) alongside the string — so the stamps plus the small metadata fields
/// catch everything a document could reflect.
struct VaultSearchReuseKey: Equatable, Sendable {
    private let originalName: String
    private let linkTitle: String?
    private let linkSubtitle: String?
    private let bookSeries: String?
    private let bookTitle: String?
    private let bookAuthor: String?
    private let bookSummary: String?
    private let tags: [String]?
    private let userNotes: String?
    private let sourceURL: String?
    private let sourceApplication: String?
    private let kindRawValue: String
    private let favorite: Bool
    private let isSocialPostArchive: Bool
    private let folderPath: String
    private let textStamps: String

    init(entry: VaultEntry, folderPath: String) {
        originalName = entry.originalName
        linkTitle = entry.linkTitle
        linkSubtitle = entry.linkSubtitle
        bookSeries = entry.bookSeries
        bookTitle = entry.bookTitle
        bookAuthor = entry.bookAuthor
        bookSummary = entry.bookSummary
        tags = entry.tags
        userNotes = entry.userNotes
        sourceURL = entry.sourceURL
        sourceApplication = entry.sourceApplication
        kindRawValue = entry.kind.rawValue
        favorite = entry.favorite
        isSocialPostArchive = entry.isSocialPostArchive
        self.folderPath = folderPath
        textStamps = Self.textStamp(entry.ocrText, version: entry.ocrVersion, indexedAt: entry.ocrIndexedAt)
            + "|" + Self.textStamp(entry.transcriptText, version: entry.transcriptVersion, indexedAt: entry.transcriptIndexedAt)
    }

    private static func textStamp(_ text: String?, version: Int?, indexedAt: Date?) -> String {
        guard text?.isEmpty == false else { return "none" }
        return "\(version ?? 0)/\(indexedAt?.timeIntervalSince1970 ?? 0)"
    }
}

/// The outcome of matching one document, including why it matched.
struct VaultSearchMatch: Sendable {
    var score: Double
    /// Fields that produced a match, strongest first.
    var matchedFields: [VaultSearchField]
    /// A short excerpt when the match came from body text, so an OCR hit can
    /// explain itself instead of looking like an unrelated result.
    var snippet: String?
}

enum VaultSearchEngine {
    static let snippetRadius = 44

    static func match(document: VaultSearchDocument, query: VaultSearchQuery) -> VaultSearchMatch? {
        guard !query.isEmpty else {
            return VaultSearchMatch(score: 0, matchedFields: [], snippet: nil)
        }
        if !query.kinds.isEmpty, !query.kinds.contains(document.kind) { return nil }
        if query.excludedKinds.contains(document.kind) { return nil }
        if query.requiresFavorite, !document.isFavorite { return nil }
        if query.excludesFavorite, document.isFavorite { return nil }
        if query.requiresText, !document.hasText { return nil }
        if query.excludesText, document.hasText { return nil }
        if query.requiresNotes, !document.hasNotes { return nil }
        if query.excludesNotes, document.hasNotes { return nil }
        guard !query.terms.isEmpty else {
            return VaultSearchMatch(score: 1, matchedFields: [], snippet: nil)
        }

        var total: Double = 0
        var matchedFields: Set<VaultSearchField> = []
        var snippet: String?

        for term in query.terms {
            let candidateFields = term.field.map { [$0] } ?? document.defaultFields
            var best: Double = 0
            var bestField: VaultSearchField?
            var bestRange: Range<String.Index>?
            var bestValue: String?

            for field in candidateFields {
                guard let value = document.value(for: field),
                      let range = value.range(of: term.text, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
                var score = field.weight
                // A match at a word boundary is much more likely to be what the
                // user meant than one inside a longer word.
                if range.lowerBound == value.startIndex
                    || value[value.index(before: range.lowerBound)].isWhitespace {
                    score *= 1.6
                }
                if value == term.text { score *= 2 }
                if score > best {
                    best = score
                    bestField = field
                    bestRange = range
                    bestValue = value
                }
            }

            if term.isNegated {
                // A negated term must not appear anywhere it was scoped to.
                if best > 0 { return nil }
                continue
            }

            // Every non-negated term must match something.
            guard best > 0, let bestField else { return nil }
            total += best
            matchedFields.insert(bestField)
            if snippet == nil, bestField == .text,
               let bestValue, let bestRange {
                snippet = excerpt(from: bestValue, around: bestRange)
            }
        }

        let ordered = matchedFields.sorted { $0.weight > $1.weight }
        return VaultSearchMatch(score: total, matchedFields: ordered, snippet: snippet)
    }

    /// Builds a readable excerpt centered on the match.
    static func excerpt(from value: String, around range: Range<String.Index>) -> String {
        let lowerOffset = value.distance(from: value.startIndex, to: range.lowerBound)
        let upperOffset = value.distance(from: value.startIndex, to: range.upperBound)
        let start = max(0, lowerOffset - snippetRadius)
        let end = min(value.count, upperOffset + snippetRadius)
        let startIndex = value.index(value.startIndex, offsetBy: start)
        let endIndex = value.index(value.startIndex, offsetBy: end)
        var excerpt = String(value[startIndex..<endIndex])
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while excerpt.contains("  ") {
            excerpt = excerpt.replacingOccurrences(of: "  ", with: " ")
        }
        if start > 0 { excerpt = "…" + excerpt }
        if end < value.count { excerpt += "…" }
        return excerpt
    }
}
