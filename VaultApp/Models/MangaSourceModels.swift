import Foundation

/// Known source adapters Context can browse. Each maps a source to its live
/// client. New sources are added here and recognized by domain in the registry.
enum MangaSourceKind: String, Codable, Equatable, Sendable, CaseIterable {
    case mangadex
    case mangaPlus
    case weebCentral
    case mangaFire
    case unknown

    var title: String {
        switch self {
        case .mangadex: "MangaDex"
        case .mangaPlus: "MANGA Plus"
        case .weebCentral: "Weeb Central"
        case .mangaFire: "MangaFire"
        case .unknown: "Custom Source"
        }
    }

    /// Hostnames that map to a known bundled adapter.
    static func from(host: String?) -> MangaSourceKind {
        guard let host = host?.lowercased() else { return .unknown }
        let domains: [(String, MangaSourceKind)] = [
            ("mangadex.org", .mangadex),
            ("mangaplus.shueisha.co.jp", .mangaPlus),
            ("weebcentral.com", .weebCentral),
            ("mangafire.to", .mangaFire)
        ]
        for (domain, kind) in domains where host == domain || host.hasSuffix("." + domain) {
            return kind
        }
        return .unknown
    }
}

/// A browse listing exposed by a source, such as "Popular" or "Recently Added".
struct MangaSourceListing: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let order: String?
}

/// A source Context can browse and pull manga from.
struct MangaSource: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let url: URL
    let listings: [MangaSourceListing]
    let supportsSearch: Bool
    let kind: MangaSourceKind

    var iconSystemName: String {
        switch kind {
        case .mangadex, .mangaPlus, .weebCentral, .mangaFire, .unknown:
            "books.vertical.fill"
        }
    }
}

/// A manga title returned by a source listing or search.
struct MangaSourceItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let subtitle: String?
    let coverURL: URL?
    let status: String?
    let tags: [String]
    let source: String
}

/// A single downloadable chapter within a manga.
struct MangaSourceChapter: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let chapter: Double?
    let title: String?
    let language: String?
    let publishedAt: Date?
    let pageCount: Int
    let pages: [URL]
}

/// The top-level categories Aidoku surfaces on a source listing screen.
enum MangaSourcePill: String, Identifiable, CaseIterable {
    case home, popular, recentlyAdded
    var id: String { rawValue }
    var title: String {
        switch self {
        case .home: "Home"
        case .popular: "Popular"
        case .recentlyAdded: "Recently Added"
        }
    }
}
