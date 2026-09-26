import Foundation

/// MangaDex source configuration and shared decoding types.
enum MangaDexSource {
    static let id = "multi.mangadex"
    static let name = "MangaDex"
    static let baseURL = URL(string: "https://api.mangadex.org")!
    static let uploadsURL = URL(string: "https://uploads.mangadex.org")!

    static let listings: [MangaSourceListing] = [
        MangaSourceListing(id: "popular", name: "Popular", order: "followedCount"),
        MangaSourceListing(id: "recent", name: "Recently Added", order: "createdAt"),
    ]

    static let contentRatings = ["safe", "suggestive", "erotica", "pornographic"]

    /// The source descriptor surfaced in the source browser.
    static var source: MangaSource {
        MangaSource(
            id: id,
            name: name,
            url: URL(string: "https://mangadex.org")!,
            listings: listings,
            supportsSearch: true,
            kind: .mangadex
        )
    }
}

/// Adapter that surfaces MangaDex to the source browser through the shared
/// MangaSourceAdapter protocol.
struct MangaDexSourceAdapter: MangaSourceAdapter {
    var source: MangaSource { MangaDexSource.source }

    func listingResults(listing: MangaSourceListing, page: Int) async throws -> (items: [MangaSourceItem], hasMore: Bool) {
        try await MangaDexSourceClient.listingResults(order: listing.order ?? "followedCount", page: page)
    }

    func search(query: String, page: Int) async throws -> (items: [MangaSourceItem], hasMore: Bool) {
        try await MangaDexSourceClient.search(query: query, page: page)
    }

    func chapters(for item: MangaSourceItem) async throws -> [MangaSourceChapter] {
        try await MangaDexSourceClient.chapters(for: item.id)
    }
}

struct MangaDexMangaListResponse: Decodable {
    let data: [MangaDexManga]
}

struct MangaDexManga: Decodable {
    let id: String
    let attributes: MangaDexMangaAttributes
    let relationships: [MangaDexRelationship]

    var titleFallback: String {
        attributes.title["en"]
            ?? attributes.title["ja-ro"]
            ?? attributes.title["ko-ro"]
            ?? attributes.title.values.first
            ?? "Untitled"
    }

    var authorName: String? {
        relationships.first(where: { $0.type == "author" })?.attributes?.name
    }

    var coverFileName: String? {
        relationships.first(where: { $0.type == "cover_art" })?.attributes?.fileName
    }

    func toSourceItem() -> MangaSourceItem {
        let coverURL = coverFileName.flatMap { fileName in
            MangaDexSource.uploadsURL
                .appendingPathComponent("covers")
                .appendingPathComponent(id)
                .appendingPathComponent(fileName)
        }
        let tagNames = attributes.tags.compactMap { $0.attributes?.name["en"] }
        return MangaSourceItem(
            id: id,
            title: titleFallback,
            subtitle: authorName,
            coverURL: coverURL,
            status: attributes.status,
            tags: tagNames,
            source: MangaDexSource.id
        )
    }
}

struct MangaDexMangaAttributes: Decodable {
    let title: [String: String]
    let status: String?
    let tags: [MangaDexTag]
}

struct MangaDexTag: Decodable {
    let attributes: MangaDexTagAttributes?
}

struct MangaDexTagAttributes: Decodable {
    let name: [String: String]
}

struct MangaDexRelationship: Decodable {
    let id: String
    let type: String
    let attributes: MangaDexRelationshipAttributes?
}

struct MangaDexRelationshipAttributes: Decodable {
    let name: String?
    let fileName: String?
}

struct MangaDexChapterListResponse: Decodable {
    let data: [MangaDexChapter]
}

struct MangaDexChapter: Decodable {
    let id: String
    let attributes: MangaDexChapterAttributes
}

struct MangaDexChapterAttributes: Decodable {
    let chapter: String?
    let title: String?
    let translatedLanguage: String?
    let publishAt: Date?
    let pages: Int?

    var language: String? { translatedLanguage }
}

struct MangaDexAtHomeResponse: Decodable {
    let baseURL: URL
    let chapter: MangaDexAtHomeChapter

    enum CodingKeys: String, CodingKey {
        case baseURL = "baseUrl"
        case chapter
    }
}

struct MangaDexAtHomeChapter: Decodable {
    let hash: String
    let data: [String]
}
