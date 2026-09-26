import Foundation

/// MangaDex API client.
///
/// Provides live browse listings, free-text search, and the chapter feed that
/// the source browser surfaces, plus helpers to turn a chapter's page images
/// into a CBZ archive the vault can import and read.
enum MangaDexSourceClient {
    enum ClientError: LocalizedError, Sendable {
        case transport
        case rateLimited
        case badStatus(Int)

        var errorDescription: String? {
            switch self {
            case .transport:
                "MangaDex could not be reached. Check your connection."
            case .rateLimited:
                "MangaDex is rate-limiting requests. Try again shortly."
            case .badStatus(let code):
                "MangaDex returned an error (HTTP \(code))."
            }
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 40
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    static let base = URL(string: "https://api.mangadex.org")!
    static let uploads = URL(string: "https://uploads.mangadex.org")!

    private static let cache = MangaResponseCache()

    private static let userAgent = "Context/1.0 (iOS)"

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    // MARK: - Browse

    static func listingResults(
        order: String,
        page: Int,
        limit: Int = 20
    ) async throws -> (items: [MangaSourceItem], hasMore: Bool) {
        var components = URLComponents(url: base.appendingPathComponent("manga"), resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String((page - 1) * limit)),
            URLQueryItem(name: "includes[]", value: "cover_art"),
            URLQueryItem(name: "includes[]", value: "author"),
        ]
        for rating in MangaDexSource.contentRatings {
            items.append(URLQueryItem(name: "contentRating[]", value: rating))
        }
        items.append(URLQueryItem(name: "order[\(order)]", value: "desc"))
        components.queryItems = items
        let data = try await data(for: components.url!)
        let response = try decoder.decode(MangaDexMangaListResponse.self, from: data)
        let results = response.data.map { $0.toSourceItem() }
        return (results, response.data.count >= limit)
    }

    static func search(query: String, page: Int, limit: Int = 20) async throws -> (items: [MangaSourceItem], hasMore: Bool) {
        var components = URLComponents(url: base.appendingPathComponent("manga"), resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String((page - 1) * limit)),
            URLQueryItem(name: "title", value: query),
            URLQueryItem(name: "includes[]", value: "cover_art"),
            URLQueryItem(name: "includes[]", value: "author"),
        ]
        for rating in MangaDexSource.contentRatings {
            items.append(URLQueryItem(name: "contentRating[]", value: rating))
        }
        components.queryItems = items
        let data = try await data(for: components.url!)
        let response = try decoder.decode(MangaDexMangaListResponse.self, from: data)
        let results = response.data.map { $0.toSourceItem() }
        return (results, response.data.count >= limit)
    }

    // MARK: - Chapters

    static func chapters(for mangaID: String) async throws -> [MangaSourceChapter] {
        var components = URLComponents(
            url: base.appendingPathComponent("manga/\(mangaID)/feed"),
            resolvingAgainstBaseURL: false
        )!
        var items: [URLQueryItem] = [
            URLQueryItem(name: "limit", value: "100"),
            URLQueryItem(name: "order[createdAt]", value: "desc"),
            URLQueryItem(name: "translatedLanguage[]", value: "en"),
            URLQueryItem(name: "includeExternalUrl", value: "0"),
        ]
        for rating in MangaDexSource.contentRatings {
            items.append(URLQueryItem(name: "contentRating[]", value: rating))
        }
        components.queryItems = items
        let data = try await data(for: components.url!)
        let response = try decoder.decode(MangaDexChapterListResponse.self, from: data)
        var chapters: [MangaSourceChapter] = []
        for chapter in response.data {
            guard (chapter.attributes.pages ?? 0) > 0 else { continue }
            chapters.append(MangaSourceChapter(
                id: chapter.id,
                chapter: chapter.attributes.chapter.flatMap(Double.init),
                title: chapter.attributes.title,
                language: chapter.attributes.translatedLanguage,
                publishedAt: chapter.attributes.publishAt,
                pageCount: chapter.attributes.pages ?? 0,
                pages: []
            ))
        }
        // The feed returns chapters newest-first (order[createdAt]=desc), which
        // reads like 0, 1, 17.5, 19, 18. Present them in reading order by
        // numeric chapter value so the list is stable and sequential.
        return chapters.sorted { lhs, rhs in
            let l = lhs.chapter ?? .greatestFiniteMagnitude
            let r = rhs.chapter ?? .greatestFiniteMagnitude
            return l == r
                ? lhs.publishedAt ?? .distantPast < rhs.publishedAt ?? .distantPast
                : l < r
        }
    }

    static func pageURLs(for chapterID: String) async throws -> [URL] {
        let url = base.appendingPathComponent("at-home/server/\(chapterID)")
        let data = try await data(for: url)
        let response = try decoder.decode(MangaDexAtHomeResponse.self, from: data)
        let hash = response.chapter.hash
        let pages = response.chapter.data
        guard !hash.isEmpty, !pages.isEmpty else { return [] }
        return pages.map { response.baseURL.appendingPathComponent("data").appendingPathComponent(hash).appendingPathComponent($0) }
    }

    // MARK: - Helpers

    private static func data(for url: URL) async throws -> Data {
        try Task.checkCancellation()
        if let cached = await cache.data(for: url) { return cached }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for attempt in 0..<3 {
            guard await MangaRateLimiter.api.wait() else { throw CancellationError() }
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw ClientError.transport }
            let delay = MangaRateLimiter.retryDelay(for: http)
            if http.statusCode == 429 || http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" {
                await MangaRateLimiter.api.backoff(retryAfter: delay ?? pow(2, Double(attempt)) * 5)
            }
            switch http.statusCode {
            case 200..<300:
                await cache.store(data, for: url)
                return data
            case 429:
                if attempt == 2 { throw ClientError.rateLimited }
            default:
                throw ClientError.badStatus(http.statusCode)
            }
        }
        throw ClientError.rateLimited
    }
}

private actor MangaResponseCache {
    private var entries: [URL: (data: Data, expires: Date)] = [:]

    func data(for url: URL) -> Data? {
        guard let entry = entries[url], entry.expires > Date() else { return nil }
        return entry.data
    }

    func store(_ data: Data, for url: URL) {
        entries = entries.filter { $0.value.expires > Date() }
        if entries.count >= 100, let oldest = entries.min(by: { $0.value.expires < $1.value.expires })?.key {
            entries.removeValue(forKey: oldest)
        }
        entries[url] = (data, Date().addingTimeInterval(60))
    }
}
