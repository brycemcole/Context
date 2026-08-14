import Foundation

// MARK: - Common result type

struct MediaResult: Equatable {
    let title: String
    let videoURLs: [URL]
    let imageURLs: [URL]
    let thumbnailURL: URL?
    var hasVideo: Bool { !videoURLs.isEmpty }
    var hasMedia: Bool { !videoURLs.isEmpty || !imageURLs.isEmpty }
}

// MARK: - Shared HTTP session

private let mediaSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 20
    config.timeoutIntervalForResource = 30
    config.waitsForConnectivity = false
    config.requestCachePolicy = .returnCacheDataElseLoad
    config.httpAdditionalHeaders = [
        "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
        "Accept-Language": "en-US,en;q=0.9"
    ]
    return URLSession(configuration: config)
}()

private func fetchJSON(from url: URL, headers: [String: String] = [:]) async -> Any? {
    var request = URLRequest(url: url)
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
    guard let (data, response) = try? await mediaSession.data(for: request),
          let http = response as? HTTPURLResponse,
          (200..<300).contains(http.statusCode) else { return nil }
    return try? JSONSerialization.jsonObject(with: data)
}

private func fetchHTML(from url: URL) async -> String? {
    await fetchHTMLResponse(from: url)?.html
}

private func fetchHTMLResponse(from url: URL) async -> (html: String, finalURL: URL)? {
    var request = URLRequest(url: url)
    request.setValue("text/html,application/xhtml+xml,*/*", forHTTPHeaderField: "Accept")
    guard let (data, response) = try? await mediaSession.data(for: request),
          let http = response as? HTTPURLResponse,
          (200..<300).contains(http.statusCode),
          let html = String(data: data, encoding: .utf8) else { return nil }
    return (html, http.url ?? url)
}

// MARK: - Reddit

struct RedditPostMedia: Equatable {
    let postID: String
    let author: String
    let title: String
    let text: String
    let postedAt: Date?
    let media: [SocialPostMediaReference]
    let thumbnailURL: URL?

    var videoURLs: [URL] { media.compactMap { $0.kind == .photo ? nil : $0.url } }
    var imageURLs: [URL] { media.compactMap { $0.kind == .photo ? $0.url : nil } }
}

enum RedditMediaService {
    static func isRedditURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "")
        return host == "reddit.com" || host == "m.reddit.com" || host == "old.reddit.com"
            || host == "redd.it" || host.hasSuffix(".reddit.com")
    }

    static func fetchMedia(for url: URL) async -> MediaResult? {
        guard let post = await fetchPost(for: url) else { return nil }
        return MediaResult(
            title: post.title,
            videoURLs: post.videoURLs,
            imageURLs: post.imageURLs,
            thumbnailURL: post.thumbnailURL
        )
    }

    static func fetchPost(for url: URL) async -> RedditPostMedia? {
        let firstResponse = await fetchHTMLResponse(from: url)
        let canonicalURL = firstResponse.map { canonicalPostURL(from: $0.html, finalURL: $0.finalURL) } ?? url

        if let jsonURL = redditJSONURL(for: canonicalURL),
           let root = await fetchJSON(from: jsonURL),
           let parsed = parseJSONResponse(root, fallbackURL: canonicalURL) {
            return parsed
        }

        // Anonymous JSON and the normal page are frequently blocked. Reddit's
        // public embed surface still contains canonical identity, author, text,
        // timestamp, galleries, images, GIFs, and hosted video references.
        if let embedURL = redditEmbedURL(for: canonicalURL),
           let embedHTML = await fetchHTML(from: embedURL),
           let parsed = parseEmbedHTML(embedHTML, fallbackURL: canonicalURL) {
            return parsed
        }

        guard let html = firstResponse?.html else { return nil }

        var videoURLs: [URL] = []
        var galleryImageURLs: [URL] = []
        var thumbnailURL: URL?

        // Extract og:image for thumbnail
        if let ogImage = extractMeta(html, property: "og:image"),
           let u = URL(string: ogImage) {
            thumbnailURL = u
        }

        // Extract og:video for video
        if let ogVideo = extractMeta(html, property: "og:video"),
           let u = URL(string: ogVideo) {
            videoURLs.append(u)
        }

        // Check for v.redd.it video in the page source
        // Pattern: "fallback_url":"https://v.redd.it/.../DASH_720.mp4"
        let vredditPattern = #""fallback_url"\s*:\s*"(https://v\.redd\.it/[^"]+\.mp4[^"]*)""#
        if let regex = try? NSRegularExpression(pattern: vredditPattern),
           let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           let range = Range(match.range(at: 1), in: html) {
            let urlString = String(html[range]).replacingOccurrences(of: "\\u002F", with: "/")
            if let u = URL(string: urlString) { videoURLs.append(u) }
        }

        // Check for Reddit gallery images
        let galleryPattern = #""s"\s*:\s*\{[^}]*"u"\s*:\s*"(https://preview\.redd\.it/[^"]+)""#
        if let regex = try? NSRegularExpression(pattern: galleryPattern) {
            let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
            for match in matches {
                if let range = Range(match.range(at: 1), in: html) {
                    let urlString = String(html[range]).replacingOccurrences(of: "&amp;", with: "&")
                        .replacingOccurrences(of: "\\u002F", with: "/")
                    if let u = URL(string: urlString), !galleryImageURLs.contains(u) {
                        galleryImageURLs.append(u)
                    }
                }
            }
        }

        // Also look for preview images
        let previewPattern = #""url"\s*:\s*"(https://preview\.redd\.it/[^"]+)""#
        if galleryImageURLs.isEmpty, let regex = try? NSRegularExpression(pattern: previewPattern) {
            let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
            for match in matches {
                if let range = Range(match.range(at: 1), in: html) {
                    let urlString = String(html[range]).replacingOccurrences(of: "&amp;", with: "&")
                        .replacingOccurrences(of: "\\u002F", with: "/")
                    if let u = URL(string: urlString), !galleryImageURLs.contains(u) {
                        galleryImageURLs.append(u)
                    }
                }
            }
        }

        let imageURLs = galleryImageURLs.isEmpty ? [thumbnailURL].compactMap { $0 } : galleryImageURLs
        let media = videoURLs.uniqued().map {
            SocialPostMediaReference(kind: .video, url: $0, thumbnailURL: thumbnailURL, width: nil, height: nil)
        } + imageURLs.uniqued().map {
            SocialPostMediaReference(kind: .photo, url: $0, thumbnailURL: nil, width: nil, height: nil)
        }
        guard !media.isEmpty else { return nil }
        let title = extractMeta(html, property: "og:title") ?? "Reddit Post"
        let description = extractMeta(html, property: "og:description") ?? ""
        let author = extractMeta(html, property: "author") ?? "Reddit"
        return RedditPostMedia(
            postID: postID(from: url) ?? UUID().uuidString,
            author: author,
            title: title,
            text: [title, description].filter { !$0.isEmpty }.joined(separator: "\n\n"),
            postedAt: nil,
            media: deduplicate(media),
            thumbnailURL: thumbnailURL
        )
    }

    static func parseJSONResponse(_ root: Any, fallbackURL: URL) -> RedditPostMedia? {
        guard let listings = root as? [[String: Any]],
              let listing = listings.first,
              let data = listing["data"] as? [String: Any],
              let children = data["children"] as? [[String: Any]],
              let post = children.first?["data"] as? [String: Any] else { return nil }

        let title = post["title"] as? String ?? "Reddit Post"
        let body = post["selftext"] as? String ?? ""
        let author = post["author"] as? String ?? "Reddit"
        let postID = post["id"] as? String ?? postID(from: fallbackURL) ?? UUID().uuidString
        let postedAt = (post["created_utc"] as? NSNumber).map {
            Date(timeIntervalSince1970: $0.doubleValue)
        }
        var media: [SocialPostMediaReference] = []

        if let gallery = post["gallery_data"] as? [String: Any],
           let items = gallery["items"] as? [[String: Any]],
           let metadata = post["media_metadata"] as? [String: [String: Any]] {
            for item in items {
                guard let mediaID = item["media_id"] as? String,
                      let value = metadata[mediaID],
                      let source = value["s"] as? [String: Any],
                      let rawURL = (source["u"] as? String) ?? (source["gif"] as? String),
                      let mediaURL = URL(string: decodedRedditURL(rawURL)) else { continue }
                let rawKind = (value["e"] as? String)?.lowercased()
                let kind: SocialPostMediaKind = rawKind == "animatedimage" ? .animatedGIF : .photo
                media.append(SocialPostMediaReference(
                    kind: kind,
                    url: mediaURL,
                    thumbnailURL: nil,
                    width: integer(source["x"]),
                    height: integer(source["y"])
                ))
            }
        }

        let secureMedia = post["secure_media"] as? [String: Any]
        let redditVideo = secureMedia?["reddit_video"] as? [String: Any]
        if let rawVideo = redditVideo?["fallback_url"] as? String,
           let videoURL = URL(string: decodedRedditURL(rawVideo)) {
            let preview = ((post["preview"] as? [String: Any])?["images"] as? [[String: Any]])?.first
            let thumbnail = ((preview?["source"] as? [String: Any])?["url"] as? String)
                .map(decodedRedditURL)
                .flatMap(URL.init(string:))
            media.append(SocialPostMediaReference(
                kind: .video,
                url: videoURL,
                thumbnailURL: thumbnail,
                width: integer(redditVideo?["width"]),
                height: integer(redditVideo?["height"])
            ))
        }

        if media.isEmpty,
           let rawURL = (post["url_overridden_by_dest"] as? String) ?? (post["url"] as? String),
           let imageURL = URL(string: decodedRedditURL(rawURL)),
           ["jpg", "jpeg", "png", "webp", "gif"].contains(imageURL.pathExtension.lowercased()) {
            media.append(SocialPostMediaReference(
                kind: imageURL.pathExtension.lowercased() == "gif" ? .animatedGIF : .photo,
                url: imageURL,
                thumbnailURL: nil,
                width: nil,
                height: nil
            ))
        }

        let thumbnailURL = (post["thumbnail"] as? String).flatMap(URL.init(string:))
            ?? media.first?.thumbnailURL
            ?? media.first(where: { $0.kind == .photo })?.url
        guard !media.isEmpty else { return nil }
        return RedditPostMedia(
            postID: postID,
            author: author,
            title: title,
            text: [title, body].filter { !$0.isEmpty }.joined(separator: "\n\n"),
            postedAt: postedAt,
            media: deduplicate(media),
            thumbnailURL: thumbnailURL
        )
    }

    static func parseEmbedHTML(_ html: String, fallbackURL: URL) -> RedditPostMedia? {
        let canonical = firstCapture(#"id="canonical-url-updater"\s+value="([^"]+)""#, in: html)
            .map(decodeHTML).flatMap(URL.init(string:)) ?? fallbackURL
        let postID = postID(from: canonical)
            ?? firstCapture(#"id="t3_([A-Za-z0-9]+)-embed-wrapper""#, in: html)
        guard let postID else { return nil }

        let title = firstCapture(#"<h1[^>]*>(.*?)</h1>"#, in: html)
            .map(plainText) ?? "Reddit Post"
        let author = firstCapture(#"href="https://www\.reddit\.com/user/([^/?\"]+)"#, in: html)
            .map(decodeHTML) ?? "Reddit"
        let postedAt = firstCapture(#"<faceplate-timeago\s+ts="([^"]+)""#, in: html)
            .flatMap(parseISO8601Date)

        let body = firstCapture(#"<div[^>]*class="[^"]*snippet[^"]*"[^>]*>(.*?)</div>"#, in: html,
                                options: [.dotMatchesLineSeparators])
            .map(plainText) ?? ""

        var media: [SocialPostMediaReference] = []
        let galleryItems = allCaptures(#"(<li\s+slot="page-[^"]+".*?</li>)"#, in: html, options: [.dotMatchesLineSeparators])
        let imageScopes = galleryItems.isEmpty ? [html] : galleryItems
        for scope in imageScopes {
            let candidates = allCaptures(#"https://preview\.redd\.it/[^\s\"<]+"#, in: scope)
                .map(decodeHTML)
            guard let best = candidates.compactMap(URL.init(string:)).max(by: { imageWidth($0) < imageWidth($1) }) else { continue }
            media.append(.init(kind: best.pathExtension.lowercased() == "gif" ? .animatedGIF : .photo,
                               url: best, thumbnailURL: nil, width: nil, height: nil))
        }

        for raw in allCaptures(#"https://v\.redd\.it/[^\s\"<]+\.mp4[^\s\"<]*"#, in: html) {
            if let videoURL = URL(string: decodeHTML(raw)) {
                media.append(.init(kind: .video, url: videoURL,
                                   thumbnailURL: media.first(where: { $0.kind == .photo })?.url,
                                   width: nil, height: nil))
            }
        }
        media = deduplicateByAsset(media)
        guard !media.isEmpty || !body.isEmpty else { return nil }
        return RedditPostMedia(
            postID: postID,
            author: author,
            title: title,
            text: [title, body].filter { !$0.isEmpty }.joined(separator: "\n\n"),
            postedAt: postedAt,
            media: media,
            thumbnailURL: media.first(where: { $0.kind == .photo })?.url ?? media.first?.thumbnailURL
        )
    }

    private static func canonicalPostURL(from html: String, finalURL: URL) -> URL {
        let embedded = firstCapture(#"id="canonical-url-updater"\s+value="([^"]+)""#, in: html)
            ?? firstCapture(#"<link[^>]+rel="canonical"[^>]+href="([^"]+)""#, in: html)
        let resolved = embedded.map(decodeHTML).flatMap(URL.init(string:)) ?? finalURL
        guard var components = URLComponents(url: resolved, resolvingAgainstBaseURL: false) else { return resolved }
        components.query = nil
        components.fragment = nil
        return components.url ?? resolved
    }

    private static func redditEmbedURL(for url: URL) -> URL? {
        guard postID(from: url) != nil,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = "https"
        components.host = "embed.reddit.com"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private static func firstCapture(_ pattern: String, in text: String,
                                     options: NSRegularExpression.Options = []) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private static func allCaptures(_ pattern: String, in text: String,
                                    options: NSRegularExpression.Options = []) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            let captureIndex = $0.numberOfRanges > 1 ? 1 : 0
            guard let range = Range($0.range(at: captureIndex), in: text) else { return nil }
            return String(text[range])
        }
    }

    private static func decodeHTML(_ value: String) -> String {
        value.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    /// Reddit's embed renderer currently emits fractional seconds while older
    /// responses did not. Accept both forms so archive dates do not disappear
    /// when the upstream representation changes between them.
    private static func parseISO8601Date(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        return ISO8601DateFormatter().date(from: value)
    }

    private static func plainText(_ html: String) -> String {
        let withLines = html.replacingOccurrences(of: #"<br\s*/?>|</p>|</li>"#, with: "\n", options: .regularExpression)
        let stripped = withLines.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        return decodeHTML(stripped).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func imageWidth(_ url: URL) -> Int {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "width" }).flatMap { $0.value }.flatMap(Int.init) ?? 0
    }

    private static func deduplicateByAsset(_ media: [SocialPostMediaReference]) -> [SocialPostMediaReference] {
        var seen = Set<String>()
        return media.filter {
            let key = "\($0.kind.rawValue):\($0.url.host ?? "")\($0.url.path)"
            return seen.insert(key).inserted
        }
    }

    private static func redditJSONURL(for url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix(".json") { path += ".json" }
        components.path = path
        components.queryItems = [URLQueryItem(name: "raw_json", value: "1")]
        return components.url
    }

    private static func postID(from url: URL) -> String? {
        let components = url.pathComponents.filter { $0 != "/" }
        if let index = components.firstIndex(where: { $0.caseInsensitiveCompare("comments") == .orderedSame }),
           components.indices.contains(index + 1) {
            return components[index + 1]
        }
        return url.host?.lowercased().contains("redd.it") == true ? components.last : nil
    }

    private static func decodedRedditURL(_ value: String) -> String {
        value.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "\\u002F", with: "/")
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    private static func deduplicate(_ media: [SocialPostMediaReference]) -> [SocialPostMediaReference] {
        var seen = Set<String>()
        return media.filter { seen.insert($0.url.absoluteString).inserted }
    }
}

// MARK: - Redgifs

private actor RedgifsTokenCache {
    private var cachedToken: String?
    private var tokenExpiry: Date?

    func validToken() -> String? {
        guard let cachedToken, let tokenExpiry, Date() < tokenExpiry else { return nil }
        return cachedToken
    }

    func store(_ token: String, lifetime: TimeInterval = 300) {
        cachedToken = token
        tokenExpiry = Date().addingTimeInterval(lifetime)
    }
}

enum RedgifsMediaService {
    static func isRedgifsURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "")
        return host == "redgifs.com" || host.hasSuffix(".redgifs.com")
    }

    private static let tokenCache = RedgifsTokenCache()

    private static func getAuthToken() async -> String? {
        if let token = await tokenCache.validToken() { return token }
        guard let json = await fetchJSON(from: URL(string: "https://api.redgifs.com/v2/auth/temporary")!) as? [String: Any],
              let token = json["token"] as? String else { return nil }
        await tokenCache.store(token)
        return token
    }

    static func fetchMedia(for url: URL) async -> MediaResult? {
        // Extract gif ID from URL: /watch/{id} or /ifr/{id}
        let pathComponents = url.pathComponents.filter { $0 != "/" }
        guard let idComponent = pathComponents.last, !idComponent.isEmpty else { return nil }
        let gifID = idComponent.lowercased().replacingOccurrences(of: "-", with: "")

        guard let token = await getAuthToken() else { return nil }
        let apiURL = URL(string: "https://api.redgifs.com/v2/gifs/\(gifID)")!
        guard let json = await fetchJSON(from: apiURL, headers: ["Authorization": "Bearer \(token)"]) as? [String: Any],
              let gif = json["gif"] as? [String: Any] else { return nil }

        var videoURLs: [URL] = []
        var imageURLs: [URL] = []
        var thumbnailURL: URL?

        if let urls = gif["urls"] as? [String: String] {
            if let hd = urls["hd"], let u = URL(string: hd) { videoURLs.append(u) }
            if let sd = urls["sd"], let u = URL(string: sd) { videoURLs.append(u) }
        }

        if let thumb = gif["posterImageUrl"] as? String, let u = URL(string: thumb) {
            thumbnailURL = u
            imageURLs.append(u)
        } else if let thumb = gif["thumbnail"] as? String, let u = URL(string: thumb) {
            thumbnailURL = u
            imageURLs.append(u)
        }

        let userName = gif["userName"] as? String ?? "Redgifs"
        guard !videoURLs.isEmpty else { return nil }
        return MediaResult(title: userName, videoURLs: videoURLs, imageURLs: imageURLs, thumbnailURL: thumbnailURL)
    }
}

// MARK: - Gofile

private actor GofileTokenCache {
    private var token: String?

    func value() -> String? { token }
    func store(_ value: String) { token = value }
}

enum GofileMediaService {
    static func isGofileURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "")
        return host == "gofile.io" || host.hasSuffix(".gofile.io")
    }

    private static let tokenCache = GofileTokenCache()

    private static func getGuestToken() async -> String? {
        if let token = await tokenCache.value() { return token }
        var request = URLRequest(url: URL(string: "https://api.gofile.io/accounts")!)
        request.httpMethod = "POST"
        guard let (data, _) = try? await mediaSession.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = json["data"] as? [String: Any],
              let token = d["token"] as? String else { return nil }
        await tokenCache.store(token)
        return token
    }

    static func fetchMedia(for url: URL) async -> MediaResult? {
        // Extract content ID from URL: /d/{id} or /pages/{id}
        let pathComponents = url.pathComponents.filter { $0 != "/" }
        guard let contentID = pathComponents.last, !contentID.isEmpty else { return nil }

        guard let token = await getGuestToken() else { return nil }
        let apiURL = URL(string: "https://api.gofile.io/contents/\(contentID)?token=\(token)")!
        guard let json = await fetchJSON(from: apiURL) as? [String: Any],
              let data = json["data"] as? [String: Any],
              let files = data["files"] as? [String: [String: Any]] else { return nil }

        var videoURLs: [URL] = []
        var imageURLs: [URL] = []
        var thumbnailURL: URL?

        for (_, file) in files {
            guard let link = file["link"] as? String, let u = URL(string: link) else { continue }
            let mimeType = file["mimetype"] as? String ?? ""
            let thumb = file["thumbnail"] as? String
            if mimeType.hasPrefix("video/") {
                videoURLs.append(u)
                if thumbnailURL == nil, let t = thumb, let tu = URL(string: t) { thumbnailURL = tu }
            } else if mimeType.hasPrefix("image/") {
                imageURLs.append(u)
                if thumbnailURL == nil { thumbnailURL = u }
            } else {
                // Unknown type, still add as file
                imageURLs.append(u)
            }
        }

        let name = data["name"] as? String ?? "Gofile"
        guard !videoURLs.isEmpty || !imageURLs.isEmpty else { return nil }
        return MediaResult(title: name, videoURLs: videoURLs, imageURLs: imageURLs, thumbnailURL: thumbnailURL)
    }
}

// MARK: - Bunkr

struct BunkrAlbumItem: Identifiable, Equatable, Sendable {
    var id: String { pageURL.absoluteString }
    let pageURL: URL
    let name: String
    let thumbnailURL: URL?
    var isVideo: Bool {
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        let pageExtension = pageURL.pathExtension.lowercased()
        let videoExtensions = ["mp4", "webm", "mov", "m4v", "mkv", "ts"]
        return videoExtensions.contains(ext) || videoExtensions.contains(pageExtension)
    }
}

struct BunkrAlbum: Equatable, Sendable {
    let sourceURL: URL
    let title: String
    let items: [BunkrAlbumItem]

    init(
        sourceURL: URL,
        title: String,
        items: [BunkrAlbumItem],
        nextPageURL: URL? = nil
    ) {
        self.sourceURL = sourceURL
        self.title = title
        self.items = items
        self.nextPageURL = nextPageURL
    }

    let nextPageURL: URL?
}

struct BunkrAlbumPage: Equatable, Sendable {
    let items: [BunkrAlbumItem]
    let nextPageURL: URL?
}

enum BunkrAlbumSavedItemMatcher {
    static func savedItemIDs(
        items: [BunkrAlbumItem],
        entries: [VaultEntry],
        linkFolderID: UUID?
    ) -> Set<String> {
        let savedEntries = entries.filter {
            $0.deletedAt == nil && $0.kind != .link
        }
        let savedSourceURLs = Set(
            savedEntries.compactMap { $0.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines) }
        )
        let savedNamesInLinkFolder = Set(
            savedEntries
                .filter { $0.folderID == linkFolderID }
                .map { $0.originalName.lowercased() }
        )

        return Set(items.compactMap { item in
            let hasMatchingSource = savedSourceURLs.contains(item.pageURL.absoluteString)
            let hasLegacyFilenameMatch = savedNamesInLinkFolder.contains(item.name.lowercased())
            return hasMatchingSource || hasLegacyFilenameMatch ? item.id : nil
        })
    }
}

enum BunkrMediaService {
    static func isBunkrURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "")
        return host.hasPrefix("bunkr.") || host.hasSuffix(".bunkr.cr")
            || host == "bunkrr.su" || host.hasSuffix(".bunkrr.su") || host == "bunkr.is"
            || host == "bunkr.si" || host == "bunkr.la" || host == "bunkr.cr"
    }

    static func fetchMedia(for url: URL) async -> MediaResult? {
        guard let html = await fetchHTML(from: url) else { return nil }

        var videoURLs: [URL] = []
        var imageURLs: [URL] = []

        // Bunkr stores media on CDN domains like cdn.bunkr.*, i.bunkr.*, etc.
        // Look for direct media links in the HTML
        let mediaPattern = #"https?://[a-zA-Z0-9\-\.]*bunkr[a-zA-Z0-9\-\.]*/[^\s"\'<>]+\.(mp4|webm|mov|jpg|jpeg|png|gif|webp)"#
        if let regex = try? NSRegularExpression(pattern: mediaPattern, options: .caseInsensitive) {
            let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
            var seen = Set<String>()
            for match in matches {
                if let range = Range(match.range, in: html) {
                    let urlString = String(html[range])
                        .replacingOccurrences(of: "\\\"", with: "")
                        .replacingOccurrences(of: "\\/", with: "/")
                    guard !seen.contains(urlString), let u = URL(string: urlString) else { continue }
                    seen.insert(urlString)
                    let ext = urlString.lowercased()
                    if ext.hasSuffix(".mp4") || ext.hasSuffix(".webm") || ext.hasSuffix(".mov") {
                        videoURLs.append(u)
                    } else {
                        imageURLs.append(u)
                    }
                }
            }
        }

        // Also check for img tags with bunkr CDN sources
        let imgPattern = #"src\s*=\s*["\']?(https?://[a-zA-Z0-9\-\.]*bunkr[a-zA-Z0-9\-\.]*/[^\s"\'<>]+\.(jpg|jpeg|png|gif|webp))"#
        if let regex = try? NSRegularExpression(pattern: imgPattern, options: .caseInsensitive) {
            let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
            for match in matches {
                if let range = Range(match.range(at: 1), in: html) {
                    let urlString = String(html[range])
                    if let u = URL(string: urlString), !imageURLs.contains(u) {
                        imageURLs.append(u)
                    }
                }
            }
        }

        // og:image as thumbnail
        var thumbnailURL: URL?
        if let ogImage = extractMeta(html, property: "og:image"),
           let u = URL(string: ogImage) { thumbnailURL = u }

        let title = extractMeta(html, property: "og:title") ?? "Bunkr"
        guard !videoURLs.isEmpty || !imageURLs.isEmpty else { return nil }
        return MediaResult(title: title, videoURLs: videoURLs, imageURLs: imageURLs, thumbnailURL: thumbnailURL)
    }

    /// Lists an album's items without touching any media bytes. Only the album
    /// page itself is fetched; individual CDN URLs are resolved lazily by
    /// `resolveDownloadURL(for:referer:)` when the user picks a single item.
    static func fetchAlbum(for url: URL) async -> BunkrAlbum? {
        guard let html = await fetchHTML(from: url) else { return nil }

        var items: [BunkrAlbumItem] = []
        var seen = Set<String>()

        // Item links: relative /f/... or absolute bunkr URLs pointing at a file page.
        let anchorPattern = #"href\s*=\s*"([^"]*(?:/f/|/d/)[^"]*)""#
        if let regex = try? NSRegularExpression(pattern: anchorPattern, options: .caseInsensitive) {
            let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
            for match in matches {
                guard let range = Range(match.range(at: 1), in: html) else { continue }
                let raw = String(html[range]).replacingOccurrences(of: "&amp;", with: "&")
                guard let pageURL = URL(string: raw, relativeTo: url)?.absoluteURL else { continue }
                let key = pageURL.absoluteString
                guard seen.insert(key).inserted else { continue }
                // Skip pagination/duplicates that don't carry a file slug.
                guard pageURL.pathComponents.count >= 2 else { continue }
                let name = pageURL.lastPathComponent
                    .removingPercentEncoding ?? pageURL.lastPathComponent
                items.append(BunkrAlbumItem(pageURL: pageURL, name: name, thumbnailURL: nil))
            }
        }

        // Thumbnails: album grid images live on thumbs.* / i.* CDN hosts. Match them
        // to items in document order when counts line up.
        var thumbnails: [URL] = []
        let thumbPattern = #"src\s*=\s*"(https?://(?:thumbs?|i\d*)\.[a-zA-Z0-9\-\.]*bunkr[a-zA-Z0-9\-\.]*/[^\s"']+)""#
        if let regex = try? NSRegularExpression(pattern: thumbPattern, options: .caseInsensitive) {
            let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
            for match in matches {
                guard let range = Range(match.range(at: 1), in: html),
                      let thumb = URL(string: String(html[range])) else { continue }
                thumbnails.append(thumb)
            }
        }
        if thumbnails.count == items.count, !items.isEmpty {
            for index in items.indices {
                items[index] = BunkrAlbumItem(
                    pageURL: items[index].pageURL,
                    name: items[index].name,
                    thumbnailURL: thumbnails[index]
                )
            }
        }

        // Some album pages embed direct CDN media links; use them as a fallback list.
        if items.isEmpty {
            let mediaPattern = #"https?://[a-zA-Z0-9\-\.]*bunkr[a-zA-Z0-9\-\.]*/[^\s"'<>]+\.(mp4|webm|mov|jpg|jpeg|png|gif|webp)"#
            if let regex = try? NSRegularExpression(pattern: mediaPattern, options: .caseInsensitive) {
                let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
                for match in matches {
                    guard let range = Range(match.range, in: html) else { continue }
                    let urlString = String(html[range])
                        .replacingOccurrences(of: "\\\"", with: "")
                        .replacingOccurrences(of: "\\/", with: "/")
                    guard seen.insert(urlString).inserted, let mediaURL = URL(string: urlString) else { continue }
                    let name = mediaURL.lastPathComponent.removingPercentEncoding ?? mediaURL.lastPathComponent
                    items.append(BunkrAlbumItem(pageURL: mediaURL, name: name, thumbnailURL: nil))
                }
            }
        }

        guard !items.isEmpty else { return nil }
        let title = extractMeta(html, property: "og:title")
            ?? extractTitleTag(html)
            ?? "Bunkr Album"
        return BunkrAlbum(sourceURL: url, title: title, items: items)
    }

    /// Resolves the direct CDN download URL for a single album item by fetching
    /// its file page and pulling the first playable media URL out of it.
    static func resolveDownloadURL(for item: BunkrAlbumItem, referer: URL) async -> URL? {
        // Already a direct media URL.
        let mediaExtensions = ["mp4", "webm", "mov", "jpg", "jpeg", "png", "gif", "webp", "zip"]
        if mediaExtensions.contains(item.pageURL.pathExtension.lowercased()) {
            return item.pageURL
        }
        guard let html = await fetchHTML(from: item.pageURL) else { return nil }

        if let og = extractMeta(html, property: "og:video"), let u = URL(string: og) { return u }
        if let og = extractMeta(html, property: "og:video:url"), let u = URL(string: og) { return u }

        // <source src="..."> / <video src="...">
        let sourcePattern = #"(?:<source|<video)[^>]*src\s*=\s*"(https?://[^"]+)""#
        if let regex = try? NSRegularExpression(pattern: sourcePattern, options: .caseInsensitive),
           let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           let range = Range(match.range(at: 1), in: html),
           let u = URL(string: String(html[range])) { return u }

        // CDN download button or direct bunkr CDN link.
        let mediaPattern = #"https?://[a-zA-Z0-9\-\.]*bunkr[a-zA-Z0-9\-\.]*/[^\s"'<>]+\.(mp4|webm|mov|jpg|jpeg|png|gif|webp|zip)"#
        if let regex = try? NSRegularExpression(pattern: mediaPattern, options: .caseInsensitive) {
            let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
            // Prefer non-thumbnail hosts (skip i./thumbs. which are previews).
            var fallback: URL?
            for match in matches {
                guard let range = Range(match.range, in: html) else { continue }
                let urlString = String(html[range])
                    .replacingOccurrences(of: "\\\"", with: "")
                    .replacingOccurrences(of: "\\/", with: "/")
                guard let u = URL(string: urlString) else { continue }
                let host = (u.host ?? "").lowercased()
                if host.hasPrefix("i.") || host.hasPrefix("thumb") {
                    fallback = fallback ?? u
                } else {
                    return u
                }
            }
            if let fallback { return fallback }
        }

        if let og = extractMeta(html, property: "og:image"), let u = URL(string: og) { return u }
        return nil
    }

    /// Headers Bunkr's CDN expects when downloading resolved media.
    static func downloadHeaders(referer: URL) -> [String: String] {
        [
            "Referer": referer.absoluteString,
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        ]
    }
}

private func extractTitleTag(_ html: String) -> String? {
    guard let regex = try? NSRegularExpression(pattern: #"<title[^>]*>([^<]+)</title>"#, options: .caseInsensitive),
          let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
          let range = Range(match.range(at: 1), in: html) else { return nil }
    return String(html[range]).trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - Turboimagehost

enum TurboImageHostMediaService {
    static func isTurboImageHostURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "")
        return host == "turboimagehost.com" || host == "www.turboimagehost.com"
    }

    static func fetchMedia(for url: URL) async -> MediaResult? {
        guard let html = await fetchHTML(from: url) else { return nil }
        var imageURLs: [URL] = []

        // Look for the main image - turboimagehost uses og:image or a specific img tag
        if let ogImage = extractMeta(html, property: "og:image"),
           let u = URL(string: ogImage) {
            imageURLs.append(u)
        }

        // Also look for direct image links
        let imgPattern = #"https?://[^"\']+turboimagehost[^"\']+\.(jpg|jpeg|png|gif|webp)"#
        if let regex = try? NSRegularExpression(pattern: imgPattern, options: .caseInsensitive) {
            let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
            for match in matches {
                if let range = Range(match.range, in: html) {
                    let urlString = String(html[range])
                    if let u = URL(string: urlString), !imageURLs.contains(u) {
                        imageURLs.append(u)
                    }
                }
            }
        }

        let title = extractMeta(html, property: "og:title") ?? "TurboImageHost"
        guard !imageURLs.isEmpty else { return nil }
        return MediaResult(title: title, videoURLs: [], imageURLs: imageURLs, thumbnailURL: imageURLs.first)
    }
}

// MARK: - Pixeldrain

enum PixeldrainMediaService {
    static func isPixeldrainURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "")
        return host == "pixeldrain.com" || host.hasSuffix(".pixeldrain.com")
    }

    static func fetchMedia(for url: URL) async -> MediaResult? {
        let pathComponents = url.pathComponents.filter { $0 != "/" }
        guard let idComponent = pathComponents.last, !idComponent.isEmpty else { return nil }
        let isList = pathComponents.count >= 2 && pathComponents[pathComponents.count - 2] == "l"

        if isList {
            return await fetchList(id: idComponent)
        } else {
            return await fetchFile(id: idComponent)
        }
    }

    private static func fetchFile(id: String) async -> MediaResult? {
        let infoURL = URL(string: "https://pixeldrain.com/api/file/\(id)/info")!
        guard let json = await fetchJSON(from: infoURL) as? [String: Any],
              json["success"] as? Bool != false else { return nil }

        let name = json["name"] as? String ?? "Pixeldrain"
        let mimeType = json["mimeType"] as? String ?? ""
        let downloadURL = URL(string: "https://pixeldrain.com/api/file/\(id)")!
        let thumbURL = URL(string: "https://pixeldrain.com/api/file/\(id)/thumbnail")

        var videoURLs: [URL] = []
        var imageURLs: [URL] = []
        var thumbnailURL: URL?

        if mimeType.hasPrefix("video/") {
            videoURLs.append(downloadURL)
            thumbnailURL = thumbURL
        } else {
            imageURLs.append(downloadURL)
            thumbnailURL = downloadURL
        }

        guard !videoURLs.isEmpty || !imageURLs.isEmpty else { return nil }
        return MediaResult(title: name, videoURLs: videoURLs, imageURLs: imageURLs, thumbnailURL: thumbnailURL)
    }

    private static func fetchList(id: String) async -> MediaResult? {
        let infoURL = URL(string: "https://pixeldrain.com/api/list/\(id)")!
        guard let json = await fetchJSON(from: infoURL) as? [String: Any],
              json["success"] as? Bool != false,
              let files = json["files"] as? [[String: Any]] else { return nil }

        let name = json["title"] as? String ?? "Pixeldrain List"
        var videoURLs: [URL] = []
        var imageURLs: [URL] = []
        var thumbnailURL: URL?

        for file in files {
            guard let fileID = file["id"] as? String else { continue }
            let mimeType = file["mimeType"] as? String ?? ""
            let downloadURL = URL(string: "https://pixeldrain.com/api/file/\(fileID)")!
            if mimeType.hasPrefix("video/") {
                videoURLs.append(downloadURL)
                if thumbnailURL == nil { thumbnailURL = URL(string: "https://pixeldrain.com/api/file/\(fileID)/thumbnail") }
            } else {
                imageURLs.append(downloadURL)
                if thumbnailURL == nil { thumbnailURL = downloadURL }
            }
        }

        guard !videoURLs.isEmpty || !imageURLs.isEmpty else { return nil }
        return MediaResult(title: name, videoURLs: videoURLs, imageURLs: imageURLs, thumbnailURL: thumbnailURL)
    }
}

// MARK: - Meta tag helper

private func extractMeta(_ html: String, property: String) -> String? {
    // Try property="..."
    let pattern1 = #"property="\#(property)"[^>]*content="([^"]+)""#
    if let regex = try? NSRegularExpression(pattern: pattern1),
       let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
       let range = Range(match.range(at: 1), in: html) {
        return String(html[range]).replacingOccurrences(of: "&amp;", with: "&")
    }
    // Try name="..."
    let pattern2 = #"name="\#(property)"[^>]*content="([^"]+)""#
    if let regex = try? NSRegularExpression(pattern: pattern2),
       let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
       let range = Range(match.range(at: 1), in: html) {
        return String(html[range]).replacingOccurrences(of: "&amp;", with: "&")
    }
    // Try content="..." property="..."
    let pattern3 = #"content="([^"]+)"[^>]*property="\#(property)""#
    if let regex = try? NSRegularExpression(pattern: pattern3),
       let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
       let range = Range(match.range(at: 1), in: html) {
        return String(html[range]).replacingOccurrences(of: "&amp;", with: "&")
    }
    return nil
}

// MARK: - Array unique helper

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

// MARK: - BunkrDownloader-compatible lazy resolver

/// The saved-link UI uses this resolver instead of resolving every file in an
/// album up front. It mirrors BunkrDownloader's small control-plane requests:
/// album pages are parsed for item pages, a selected item exposes either
/// `jsCDN` or a file id, and only then is the CDN URL signed.
enum BunkrDownloaderService {
    private static let signatureEndpoint = URL(string: "https://glb-apisign.cdn.cr/sign")!
    private static let downloadEndpoint = URL(string: "https://dl.bunkr.cr/api/_001_v2")!
    private static let downloadReferer = "https://get.bunkrr.su/"
    private static let videoExtensions: Set<String> = ["mp4", "webm", "mov", "m4v", "mkv", "ts"]
    private static let mediaExtensions: Set<String> = videoExtensions.union(["jpg", "jpeg", "png", "gif", "webp", "zip"])

    struct LinkMetadata: Equatable, Sendable {
        let title: String
        let thumbnailURL: URL?
    }

    struct DownloadInfo: Equatable, Sendable {
        let url: URL
        let filename: String
    }

    static func fetchLinkMetadata(for url: URL) async -> LinkMetadata? {
        guard let html = await fetchPage(url) else { return nil }
        return LinkMetadata(
            title: extractMeta(html, property: "og:title") ?? extractTitleTag(html) ?? "Bunkr",
            thumbnailURL: extractMeta(html, property: "og:image").flatMap(URL.init(string:))
        )
    }

    /// Loads only the first album page. Large albums continue through
    /// `fetchAlbumPage(for:sourceURL:)` as the user reaches the end of the
    /// visible grid; opening a link must not fetch every page up front.
    static func fetchAlbum(for url: URL) async -> BunkrAlbum? {
        guard let firstHTML = await fetchPage(url) else { return nil }
        let title = extractMeta(firstHTML, property: "og:title")
            ?? extractTitleTag(firstHTML)
            ?? "Bunkr Album"
        let page = makeAlbumPage(from: firstHTML, pageURL: url, allowDirectFallback: true)
        guard !page.items.isEmpty else { return nil }
        return BunkrAlbum(
            sourceURL: url,
            title: title,
            items: page.items,
            nextPageURL: page.nextPageURL
        )
    }

    static func fetchAlbumPage(for pageURL: URL, sourceURL: URL) async -> BunkrAlbumPage? {
        guard let html = await fetchPage(pageURL), !Task.isCancelled else { return nil }
        let page = makeAlbumPage(from: html, pageURL: pageURL, allowDirectFallback: false)
        guard !page.items.isEmpty else { return nil }
        return page
    }

    /// Resolves exactly one selected item through the page-variable / download
    /// endpoint / signing API fallback chain used by BunkrDownloader.
    static func resolveDownloadInfo(for item: BunkrAlbumItem, sourceURL _: URL) async -> DownloadInfo? {
        if mediaExtensions.contains(item.pageURL.pathExtension.lowercased()) {
            return DownloadInfo(url: item.pageURL, filename: item.name)
        }
        guard let html = await fetchPage(item.pageURL) else { return nil }

        let filename = extractItemFilename(from: html) ?? item.name
        let variables = extractPageVariables(from: html)
        let cdnURL = variables["jsCDN"].flatMap(URL.init(string:))
        let unsignedURL: URL?
        if cdnURL == nil, let fileID = extractFileID(from: html) {
            unsignedURL = await requestUnsignedDownload(fileID: fileID)
        } else {
            unsignedURL = nil
        }

        guard let baseURL = cdnURL ?? unsignedURL else {
            if let direct = extractDirectMediaURLs(from: html).first {
                return DownloadInfo(url: direct, filename: filename)
            }
            if let image = extractMeta(html, property: "og:image").flatMap(URL.init(string:)) {
                return DownloadInfo(url: image, filename: filename)
            }
            return nil
        }

        let mediaPath: String
        if cdnURL != nil {
            mediaPath = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? baseURL.path
        } else {
            let slug = baseURL.lastPathComponent.isEmpty ? item.pageURL.lastPathComponent : baseURL.lastPathComponent
            mediaPath = "/storage/media/\(slug)"
        }
        let signedURL = await sign(baseURL: baseURL, mediaPath: mediaPath) ?? baseURL
        return DownloadInfo(url: signedURL, filename: filename)
    }

    static func downloadHeaders(sourceURL _: URL) -> [String: String] {
        [
            "Connection": "keep-alive",
            "Referer": downloadReferer,
            "Origin": "https://get.bunkrr.su",
            "User-Agent": "Mozilla/5.0 (X11; Ubuntu; Linux x86_64; rv:136.0) Gecko/20100101 Firefox/136.0"
        ]
    }

    static func fetchThumbnailData(for url: URL, sourceURL: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        for (key, value) in downloadHeaders(sourceURL: sourceURL) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        guard let (temporaryURL, response) = try? await URLSession.shared.download(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        guard let size = try? temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0,
              size <= 4 * 1024 * 1024 else { return nil }
        return try? Data(contentsOf: temporaryURL)
    }

    static func fetchThumbnailData(for item: BunkrAlbumItem, sourceURL: URL) async -> Data? {
        let thumbnailURL: URL?
        if let itemThumbnail = item.thumbnailURL {
            thumbnailURL = itemThumbnail
        } else if !item.isVideo,
                  ["jpg", "jpeg", "png", "gif", "webp"].contains(item.pageURL.pathExtension.lowercased()) {
            thumbnailURL = item.pageURL
        } else if let html = await fetchPage(item.pageURL) {
            thumbnailURL = extractMeta(html, property: "og:image").flatMap { URL(string: $0) }
                ?? extractThumbnailURL(from: html, baseURL: item.pageURL)
        } else {
            thumbnailURL = nil
        }
        guard let thumbnailURL else { return nil }
        return await fetchThumbnailData(for: thumbnailURL, sourceURL: sourceURL)
    }

    private static func makeAlbumPage(
        from html: String,
        pageURL: URL,
        allowDirectFallback: Bool
    ) -> BunkrAlbumPage {
        var items = extractAlbumItems(from: html, baseURL: pageURL)
        var seen = Set(items.map(\.id))

        // A direct /f, /i, /v, or /d URL has no album grid, but should still
        // open the same viewer with one selectable item.
        if allowDirectFallback, items.isEmpty, isFilePage(pageURL) {
            let name = extractItemFilename(from: html)
                ?? pageURL.lastPathComponent.removingPercentEncoding
                ?? "Bunkr file"
            let thumbnailURL = extractMeta(html, property: "og:image").flatMap { URL(string: $0) }
            items = [BunkrAlbumItem(pageURL: pageURL, name: name, thumbnailURL: thumbnailURL)]
            seen.insert(pageURL.absoluteString)
        }

        // A few Bunkr pages expose direct CDN links without file-page anchors.
        if allowDirectFallback, items.isEmpty {
            for mediaURL in extractDirectMediaURLs(from: html) where seen.insert(mediaURL.absoluteString).inserted {
                let name = mediaURL.lastPathComponent.removingPercentEncoding ?? mediaURL.lastPathComponent
                items.append(BunkrAlbumItem(pageURL: mediaURL, name: name, thumbnailURL: nil))
            }
        }

        let currentPage = max(1, pageNumber(pageURL))
        let nextPageURL = extractPaginationURLs(from: html, baseURL: pageURL)
            .first { pageNumber($0) > currentPage }
        return BunkrAlbumPage(items: items, nextPageURL: nextPageURL)
    }

    private static func fetchPage(_ url: URL) async -> String? {
        var candidates = [url]
        if let fallback = fallbackURL(for: url), fallback != url { candidates.append(fallback) }

        for candidate in candidates {
            guard !Task.isCancelled else { return nil }
            var request = URLRequest(url: candidate)
            request.timeoutInterval = 30
            request.setValue("text/html,application/xhtml+xml,*/*", forHTTPHeaderField: "Accept")
            request.setValue("Mozilla/5.0 (X11; Ubuntu; Linux x86_64; rv:136.0) Gecko/20100101 Firefox/136.0", forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await mediaSession.data(for: request),
                  let http = response as? HTTPURLResponse else { continue }
            if (200..<300).contains(http.statusCode) {
                return String(data: data, encoding: .utf8)
            }
            if http.statusCode != 403 { break }
        }
        return nil
    }

    private static func fallbackURL(for url: URL) -> URL? {
        guard let host = url.host?.lowercased(), host != "bunkr.cr", host != "www.bunkr.cr" else { return nil }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.host = "bunkr.cr"
        return components?.url
    }

    private static func extractAlbumItems(from html: String, baseURL: URL) -> [BunkrAlbumItem] {
        let pattern = #"href\s*=\s*["']([^"']*(?:/f/|/i/|/v/|/d/)[^"']*)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        var items: [BunkrAlbumItem] = []
        var seen = Set<String>()
        let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))

        for (index, match) in matches.enumerated() {
            guard let range = Range(match.range(at: 1), in: html) else { continue }
            let raw = htmlDecode(String(html[range])).replacingOccurrences(of: "\\/", with: "/")
            guard let pageURL = URL(string: raw, relativeTo: baseURL)?.absoluteURL,
                  BunkrMediaService.isBunkrURL(pageURL),
                  pageURL.pathComponents.count >= 2,
                  seen.insert(pageURL.absoluteString).inserted else { continue }
            let name = pageURL.lastPathComponent.removingPercentEncoding ?? pageURL.lastPathComponent
            let nextStart = index + 1 < matches.count
                ? matches[index + 1].range.location
                : html.utf16.count
            let fragment = Range(
                NSRange(
                    location: match.range.location,
                    length: max(0, nextStart - match.range.location)
                ),
                in: html
            ).map { String(html[$0]) } ?? ""
            let thumbnailURL = extractThumbnailURL(from: fragment, baseURL: baseURL)
            items.append(BunkrAlbumItem(
                pageURL: pageURL,
                name: name.isEmpty ? "Bunkr file" : name,
                thumbnailURL: thumbnailURL
            ))
        }

        // Some album templates put the image before the file link. Preserve the
        // positional fallback for those pages, but only when the page contains
        // exactly one candidate thumbnail per item so logos and avatars cannot
        // shift every thumbnail onto the wrong file.
        let thumbnails = extractThumbnailURLs(from: html, baseURL: baseURL)
        guard thumbnails.count == items.count, !items.isEmpty else { return items }
        return items.indices.map { index in
            BunkrAlbumItem(
                pageURL: items[index].pageURL,
                name: items[index].name,
                thumbnailURL: items[index].thumbnailURL ?? thumbnails[index]
            )
        }
    }

    private static func extractThumbnailURL(from fragment: String, baseURL: URL) -> URL? {
        let candidates = extractThumbnailURLs(from: fragment, baseURL: baseURL)
        return candidates.sorted { thumbnailScore($0) > thumbnailScore($1) }.first
    }

    private static func extractThumbnailURLs(from html: String, baseURL: URL) -> [URL] {
        let pattern = #"(?:src|data-src|data-lazy-src|data-original|data-thumbnail|data-preview|poster)\s*=\s*["']([^"']+)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        var urls = regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { match -> URL? in
            guard let range = Range(match.range(at: 1), in: html) else { return nil }
            let raw = htmlDecode(String(html[range])).replacingOccurrences(of: "\\/", with: "/")
            guard let url = URL(string: raw, relativeTo: baseURL)?.absoluteURL else { return nil }
            let host = url.host?.lowercased() ?? ""
            let path = url.path.lowercased()
            guard host.contains("bunkr") || host.hasSuffix(".cr") || path.contains("thumb") else { return nil }
            return url
        }
        let srcsetPattern = #"srcset\s*=\s*["']([^"']+)["']"#
        if let srcsetRegex = try? NSRegularExpression(pattern: srcsetPattern, options: .caseInsensitive) {
            let matches = srcsetRegex.matches(in: html, range: NSRange(html.startIndex..., in: html))
            for match in matches {
                guard let range = Range(match.range(at: 1), in: html) else { continue }
                let value = String(html[range])
                let firstCandidate = value.split(separator: ",").first.map(String.init) ?? ""
                let raw = firstCandidate.split(separator: " ").first.map(String.init) ?? ""
                guard let url = URL(string: htmlDecode(raw), relativeTo: baseURL)?.absoluteURL else { continue }
                let host = url.host?.lowercased() ?? ""
                let path = url.path.lowercased()
                guard host.contains("bunkr") || host.hasSuffix(".cr") || path.contains("thumb") else { continue }
                urls.append(url)
            }
        }
        var seen = Set<String>()
        return urls.filter { seen.insert($0.absoluteString).inserted }
    }

    private static func thumbnailScore(_ url: URL) -> Int {
        let value = url.absoluteString.lowercased()
        var score = 0
        if value.contains("thumb") || value.contains("preview") || value.contains("poster") { score += 4 }
        if value.hasSuffix(".jpg") || value.hasSuffix(".jpeg") || value.hasSuffix(".png") || value.hasSuffix(".webp") { score += 2 }
        if value.contains("logo") || value.contains("avatar") || value.contains("icon") { score -= 5 }
        return score
    }

    private static func extractPaginationURLs(from html: String, baseURL: URL) -> [URL] {
        let pattern = #"href\s*=\s*["']([^"']*page=\d+[^"']*)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        var urls: [URL] = []
        var seen = Set<String>()
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range(at: 1), in: html),
                  let pageURL = URL(string: htmlDecode(String(html[range])), relativeTo: baseURL)?.absoluteURL,
                  seen.insert(pageURL.absoluteString).inserted else { continue }
            urls.append(pageURL)
        }
        if !urls.isEmpty { return urls.sorted { pageNumber($0) < pageNumber($1) } }

        let navPattern = #"<nav[^>]*class\s*=\s*["'][^"']*pagination[^"']*["'][^>]*>(.*?)</nav>"#
        guard let navRegex = try? NSRegularExpression(pattern: navPattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let navMatch = navRegex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let navRange = Range(navMatch.range(at: 1), in: html) else { return [] }
        let nav = String(html[navRange])
        guard let numberRegex = try? NSRegularExpression(pattern: #"\b(\d+)\b"#) else { return [] }
        let numbers = numberRegex.matches(in: nav, range: NSRange(nav.startIndex..., in: nav)).compactMap { match -> Int? in
            guard let range = Range(match.range(at: 1), in: nav) else { return nil }
            return Int(String(nav[range]))
        }
        guard let maxPage = numbers.max(), maxPage > 1 else { return [] }
        return (2...maxPage).compactMap { pageURL(baseURL, page: $0) }
    }

    private static func pageURL(_ url: URL, page: Int) -> URL? {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var query = components?.queryItems ?? []
        query.removeAll { $0.name == "page" }
        query.append(URLQueryItem(name: "page", value: String(page)))
        components?.queryItems = query
        return components?.url
    }

    private static func pageNumber(_ url: URL) -> Int {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "page" })?.value.flatMap(Int.init) ?? 0
    }

    private static func isFilePage(_ url: URL) -> Bool {
        let components = url.pathComponents.map { $0.lowercased() }
        return components.contains("f") || components.contains("i") || components.contains("v") || components.contains("d")
    }

    private static func extractDirectMediaURLs(from html: String) -> [URL] {
        let pattern = #"https?://[^\s"'<>\\]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        var seen = Set<String>()
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { match in
            guard let range = Range(match.range, in: html) else { return nil }
            let raw = htmlDecode(String(html[range]))
                .replacingOccurrences(of: "\\\"", with: "")
                .replacingOccurrences(of: "\\/", with: "/")
            guard let url = URL(string: raw), mediaExtensions.contains(url.pathExtension.lowercased()), seen.insert(url.absoluteString).inserted else { return nil }
            return url
        }
    }

    private static func extractPageVariables(from html: String) -> [String: String] {
        let pattern = #"(?:var|let|const)\s+(\w+)\s*=\s*("[^"]*"|'[^']*'|[^;]+);"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .dotMatchesLineSeparators) else { return [:] }
        var values: [String: String] = [:]
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let keyRange = Range(match.range(at: 1), in: html),
                  let valueRange = Range(match.range(at: 2), in: html) else { continue }
            values[String(html[keyRange])] = String(html[valueRange])
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                .replacingOccurrences(of: "\\/", with: "/")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        return values
    }

    private static func extractFileID(from html: String) -> String? {
        let patterns = [
            #"data-file-id\s*=\s*["']([^"']+)["']"#,
            #"data-file-id\s*:\s*["']([^"']+)["']"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let range = Range(match.range(at: 1), in: html) else { continue }
            return String(html[range])
        }
        return nil
    }

    private static func requestUnsignedDownload(fileID: String) async -> URL? {
        for attempt in 0..<5 {
            guard !Task.isCancelled else { return nil }
            var request = URLRequest(url: downloadEndpoint)
            request.httpMethod = "POST"
            request.timeoutInterval = 30
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(downloadReferer, forHTTPHeaderField: "Referer")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["id": fileID])
            if let (data, response) = try? await mediaSession.data(for: request),
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let base = json["mediafiles"] as? String,
               let path = json["path"] as? String,
               var components = URLComponents(string: base) {
                components.percentEncodedPath = path
                return components.url
            }
            if attempt < 4 { try? await Task.sleep(for: .seconds(Double(1 << attempt))) }
        }
        return nil
    }

    private static func sign(baseURL: URL, mediaPath: String) async -> URL? {
        var components = URLComponents(url: signatureEndpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "path", value: mediaPath)]
        guard let signURL = components?.url else { return nil }
        for attempt in 0..<5 {
            guard !Task.isCancelled else { return nil }
            var request = URLRequest(url: signURL)
            request.timeoutInterval = 30
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(downloadReferer, forHTTPHeaderField: "Referer")
            if let (data, response) = try? await mediaSession.data(for: request),
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let token = json["token"] as? String,
               let expiry = json["ex"] {
                var baseComponents = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
                var query = baseComponents?.queryItems ?? []
                query.append(URLQueryItem(name: "token", value: token))
                query.append(URLQueryItem(name: "ex", value: String(describing: expiry)))
                baseComponents?.queryItems = query
                return baseComponents?.url
            }
            if attempt < 4 { try? await Task.sleep(for: .seconds(Double(1 << attempt))) }
        }
        return nil
    }

    private static func extractItemFilename(from html: String) -> String? {
        let patterns = [
            #"<h1[^>]*class\s*=\s*["'][^"']*truncate[^"']*["'][^>]*>(.*?)</h1>"#,
            #"<h1[^>]*>(.*?)</h1>"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let range = Range(match.range(at: 1), in: html) else { continue }
            var value = String(html[range])
            if let email = extractCloudflareEmail(from: value) {
                value = value.replacingOccurrences(
                    of: #"<span[^>]*class\s*=\s*["'][^"']*__cf_email__[^"']*["'][^>]*>.*?</span>"#,
                    with: email,
                    options: [.caseInsensitive, .regularExpression]
                )
            }
            value = value.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            let result = htmlDecode(value).trimmingCharacters(in: .whitespacesAndNewlines)
            if !result.isEmpty { return result }
        }
        return nil
    }

    private static func extractCloudflareEmail(from html: String) -> String? {
        let pattern = #"data-cfemail\s*=\s*["']([0-9a-fA-F]+)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html) else { return nil }
        let hex = String(html[range])
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        guard let first = bytes.first else { return nil }
        return String(decoding: bytes.dropFirst().map { $0 ^ first }, as: UTF8.self)
    }

    private static func htmlDecode(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }
}
