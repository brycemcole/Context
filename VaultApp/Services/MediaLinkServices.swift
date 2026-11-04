import Foundation
import CryptoKit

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
    var media: [SocialPostMediaReference]
    var thumbnailURL: URL?
    var linkedURL: URL? = nil
    var hlsPlaylistURL: URL? = nil

    var videoURLs: [URL] { media.compactMap { $0.kind == .photo ? nil : $0.url } }
    var imageURLs: [URL] { media.compactMap { $0.kind == .photo ? $0.url : nil } }
}

enum RedditMediaService {
    // Link fetching re-runs this scraping on every page; the patterns are
    // fixed, so compile them once.
    nonisolated(unsafe) private static let fallbackVideoPattern = try! NSRegularExpression(
        pattern: #""fallback_url"\s*:\s*"(https://v\.redd\.it/[^"]+\.mp4[^"]*)""#)
    nonisolated(unsafe) private static let galleryImagePattern = try! NSRegularExpression(
        pattern: #""s"\s*:\s*\{[^}]*"u"\s*:\s*"(https://preview\.redd\.it/[^"]+)""#)
    nonisolated(unsafe) private static let previewJSONPattern = try! NSRegularExpression(
        pattern: #""url"\s*:\s*"(https://preview\.redd\.it/[^"]+)""#)
    nonisolated(unsafe) private static let canonicalUpdaterPattern = try! NSRegularExpression(
        pattern: #"id="canonical-url-updater"\s+value="([^"]+)""#)
    nonisolated(unsafe) private static let canonicalLinkPattern = try! NSRegularExpression(
        pattern: #"<link[^>]+rel="canonical"[^>]+href="([^"]+)""#)
    nonisolated(unsafe) private static let embedPostIDPattern = try! NSRegularExpression(
        pattern: #"id="t3_([A-Za-z0-9]+)-embed-wrapper""#)
    nonisolated(unsafe) private static let embedTitlePattern = try! NSRegularExpression(
        pattern: #"<h1[^>]*>(.*?)</h1>"#)
    nonisolated(unsafe) private static let embedAuthorPattern = try! NSRegularExpression(
        // No trailing quote: embed URLs continue with "/?utm_source=…", and
        // the class already stops at "?", "/", and the closing quote.
        pattern: #"href="https://www\.reddit\.com/user/([^/?\"]+)"#)
    nonisolated(unsafe) private static let embedTimestampPattern = try! NSRegularExpression(
        pattern: #"<faceplate-timeago\s+ts="([^"]+)""#)
    nonisolated(unsafe) private static let embedBodyPattern = try! NSRegularExpression(
        pattern: #"<div[^>]*class="[^"]*snippet[^"]*"[^>]*>(.*?)</div>"#,
        options: [.dotMatchesLineSeparators])
    nonisolated(unsafe) private static let embedGalleryItemPattern = try! NSRegularExpression(
        pattern: #"(<li\s+slot="page-[^"]+".*?</li>)"#,
        options: [.dotMatchesLineSeparators])
    nonisolated(unsafe) private static let embedPreviewURLPattern = try! NSRegularExpression(
        pattern: #"https://preview\.redd\.it/[^\s\"<]+"#)
    nonisolated(unsafe) private static let embedVideoURLPattern = try! NSRegularExpression(
        pattern: #"https://v\.redd\.it/[^\s\"<]+\.mp4[^\s\"<]*"#)
    nonisolated(unsafe) private static let embedLinkedURLPattern = try! NSRegularExpression(
        pattern: #"&quot;post&quot;:\{&quot;id&quot;:&quot;t3_[A-Za-z0-9]+&quot;,&quot;url&quot;:&quot;(https?://[^&"]+)&quot;"#)
    nonisolated(unsafe) private static let embedPlayerTagPattern = try! NSRegularExpression(
        pattern: #"(<shreddit-player[^>]*>)"#)
    nonisolated(unsafe) private static let playerSourcePattern = try! NSRegularExpression(
        pattern: #"\ssrc="(https://v\.redd\.it/[^"]+\.m3u8[^"]*)""#)
    nonisolated(unsafe) private static let playerPosterPattern = try! NSRegularExpression(
        pattern: #"\sposter="([^"]+)""#)
    nonisolated(unsafe) private static let hlsVariantPattern = try! NSRegularExpression(
        pattern: #"RESOLUTION=(\d+)x(\d+)[^\n]*\n([A-Za-z0-9_]+)\.m3u8"#)
    nonisolated(unsafe) private static let lineBreakPattern = try! NSRegularExpression(
        pattern: #"<br\s*/?>|</p>|</li>"#)
    nonisolated(unsafe) private static let htmlTagPattern = try! NSRegularExpression(
        pattern: #"<[^>]+>"#)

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
            let resolved = await resolveFullVideo(parsed)
            if !resolved.media.isEmpty { return resolved }
        }

        // Anonymous JSON and the normal page are frequently blocked. Reddit's
        // public embed surface still contains canonical identity, author, text,
        // timestamp, galleries, images, GIFs, and hosted video references.
        if let embedURL = redditEmbedURL(for: canonicalURL),
           let embedHTML = await fetchHTML(from: embedURL),
           let parsed = parseEmbedHTML(embedHTML, fallbackURL: canonicalURL) {
            return await resolveFullVideo(parsed)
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
        if let match = fallbackVideoPattern.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           let range = Range(match.range(at: 1), in: html) {
            let urlString = String(html[range]).replacingOccurrences(of: "\\u002F", with: "/")
            if let u = URL(string: urlString) { videoURLs.append(u) }
        }

        // Check for Reddit gallery images
        for match in galleryImagePattern.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            if let range = Range(match.range(at: 1), in: html) {
                let urlString = String(html[range]).replacingOccurrences(of: "&amp;", with: "&")
                    .replacingOccurrences(of: "\\u002F", with: "/")
                if let u = URL(string: urlString), !galleryImageURLs.contains(u) {
                    galleryImageURLs.append(u)
                }
            }
        }

        // Also look for preview images
        if galleryImageURLs.isEmpty {
            for match in previewJSONPattern.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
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

    /// Reddit posts that link to Redgifs, and Reddit-hosted video in general, only
    /// expose a tiny hover-preview MP4 in page markup. Swap in the original Redgifs
    /// file when linked, otherwise the highest rendition from the HLS playlist.
    static func resolveFullVideo(_ post: RedditPostMedia) async -> RedditPostMedia {
        var post = post
        let poster = post.media.first(where: { $0.kind == .video })?.thumbnailURL ?? post.thumbnailURL

        if let linked = post.linkedURL, RedgifsMediaService.isRedgifsURL(linked),
           let redgifs = await RedgifsMediaService.fetchMedia(for: linked),
           let video = redgifs.videoURLs.first {
            let thumbnail = redgifs.thumbnailURL ?? poster
            post.media = [SocialPostMediaReference(kind: .video, url: video, thumbnailURL: thumbnail,
                                                   width: nil, height: nil)]
            post.thumbnailURL = thumbnail ?? post.thumbnailURL
            return post
        }

        guard let playlistURL = post.hlsPlaylistURL,
              let playlist = await fetchHTML(from: playlistURL),
              let best = bestHLSVariant(in: playlist) else { return post }
        let pathParts = playlistURL.pathComponents.filter { $0 != "/" }
        guard let videoID = pathParts.first,
              let upgraded = URL(string: "https://v.redd.it/\(videoID)/\(best.name).mp4") else { return post }
        let replacement = SocialPostMediaReference(kind: .video, url: upgraded, thumbnailURL: poster,
                                                   width: best.width, height: best.height)
        let existing = post.media.firstIndex {
            $0.kind == .video && $0.url.host == "v.redd.it" && $0.url.pathComponents.contains(videoID)
        }
        if let existing {
            post.media[existing] = replacement
        } else {
            post.media.insert(replacement, at: 0)
        }
        post.media = post.media.filter {
            $0 == replacement || !($0.url.host == "v.redd.it" && $0.url.pathComponents.contains(videoID))
        }
        return post
    }

    static func bestHLSVariant(in playlist: String) -> (name: String, width: Int, height: Int)? {
        hlsVariantPattern.matches(in: playlist, range: NSRange(playlist.startIndex..., in: playlist))
            .compactMap { match -> (name: String, width: Int, height: Int)? in
                guard let w = Range(match.range(at: 1), in: playlist).flatMap({ Int(playlist[$0]) }),
                      let h = Range(match.range(at: 2), in: playlist).flatMap({ Int(playlist[$0]) }),
                      let name = Range(match.range(at: 3), in: playlist).map({ String(playlist[$0]) }) else { return nil }
                return (name, w, h)
            }
            .max { $0.width * $0.height < $1.width * $1.height }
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
        let linkedURL = ((post["url_overridden_by_dest"] as? String) ?? (post["url"] as? String))
            .map(decodedRedditURL).flatMap(URL.init(string:))
            .flatMap { isRedditURL($0) ? nil : $0 }
        let hlsURL = (redditVideo?["hls_url"] as? String).map(decodedRedditURL).flatMap(URL.init(string:))
        guard !media.isEmpty || linkedURL.map(RedgifsMediaService.isRedgifsURL) == true else { return nil }
        return RedditPostMedia(
            postID: postID,
            author: author,
            title: title,
            text: [title, body].filter { !$0.isEmpty }.joined(separator: "\n\n"),
            postedAt: postedAt,
            media: deduplicate(media),
            thumbnailURL: thumbnailURL,
            linkedURL: linkedURL,
            hlsPlaylistURL: hlsURL
        )
    }

    static func parseEmbedHTML(_ html: String, fallbackURL: URL) -> RedditPostMedia? {
        let canonical = firstCapture(canonicalUpdaterPattern, in: html)
            .map(decodeHTML).flatMap(URL.init(string:)) ?? fallbackURL
        let postID = postID(from: canonical)
            ?? firstCapture(embedPostIDPattern, in: html)
        guard let postID else { return nil }

        let title = firstCapture(embedTitlePattern, in: html)
            .map(plainText) ?? "Reddit Post"
        let author = firstCapture(embedAuthorPattern, in: html)
            .map(decodeHTML) ?? "Reddit"
        let postedAt = firstCapture(embedTimestampPattern, in: html)
            .flatMap(parseISO8601Date)

        let body = firstCapture(embedBodyPattern, in: html)
            .map(plainText) ?? ""

        var media: [SocialPostMediaReference] = []
        let galleryItems = allCaptures(embedGalleryItemPattern, in: html)
        let imageScopes = galleryItems.isEmpty ? [html] : galleryItems
        for scope in imageScopes {
            let candidates = allCaptures(embedPreviewURLPattern, in: scope)
                .map(decodeHTML)
                .compactMap(URL.init(string:))
            // GIF previews are only an MP4 or a PNG8 still of the upload, so
            // save the original animation instead of either rendition.
            if let original = candidates.lazy.compactMap(originalGIFURL(fromPreview:)).first {
                media.append(.init(kind: .animatedGIF, url: original, thumbnailURL: nil, width: nil, height: nil))
                continue
            }
            guard let best = candidates.max(by: { imageWidth($0) < imageWidth($1) }) else { continue }
            media.append(.init(kind: .photo, url: best, thumbnailURL: nil, width: nil, height: nil))
        }

        let playerTag = firstCapture(embedPlayerTagPattern, in: html)
        let hlsURL = playerTag.flatMap { firstCapture(playerSourcePattern, in: $0) }
            .map(decodeHTML).flatMap(URL.init(string:))
        let poster = playerTag.flatMap { firstCapture(playerPosterPattern, in: $0) }
            .map(decodeHTML).flatMap(URL.init(string:))
        let linkedURL = firstCapture(embedLinkedURLPattern, in: html)
            .flatMap(URL.init(string:))
            .flatMap { isRedditURL($0) ? nil : $0 }

        for raw in allCaptures(embedVideoURLPattern, in: html) {
            if let videoURL = URL(string: decodeHTML(raw)) {
                media.append(.init(kind: .video, url: videoURL,
                                   thumbnailURL: poster ?? media.first(where: { $0.kind == .photo })?.url,
                                   width: nil, height: nil))
            }
        }
        media = deduplicateByAsset(media)
        guard !media.isEmpty || !body.isEmpty || hlsURL != nil || linkedURL != nil else { return nil }
        return RedditPostMedia(
            postID: postID,
            author: author,
            title: title,
            text: [title, body].filter { !$0.isEmpty }.joined(separator: "\n\n"),
            postedAt: postedAt,
            media: media,
            thumbnailURL: media.first(where: { $0.kind == .photo })?.url ?? media.first?.thumbnailURL ?? poster,
            linkedURL: linkedURL,
            hlsPlaylistURL: hlsURL
        )
    }

    private static func canonicalPostURL(from html: String, finalURL: URL) -> URL {
        let embedded = firstCapture(canonicalUpdaterPattern, in: html)
            ?? firstCapture(canonicalLinkPattern, in: html)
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

    private static func firstCapture(_ regex: NSRegularExpression, in text: String) -> String? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private static func allCaptures(_ regex: NSRegularExpression, in text: String) -> [String] {
        regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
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
        let withLines = lineBreakPattern.stringByReplacingMatches(
            in: html, range: NSRange(html.startIndex..., in: html), withTemplate: "\n")
        let stripped = htmlTagPattern.stringByReplacingMatches(
            in: withLines, range: NSRange(withLines.startIndex..., in: withLines), withTemplate: "")
        return decodeHTML(stripped).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func imageWidth(_ url: URL) -> Int {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "width" }).flatMap { $0.value }.flatMap(Int.init) ?? 0
    }

    /// `preview.redd.it/<slug>-v0-<id>.gif?format=mp4` → `i.redd.it/<id>.gif`.
    static func originalGIFURL(fromPreview url: URL) -> URL? {
        guard url.host?.lowercased() == "preview.redd.it",
              url.pathExtension.lowercased() == "gif" else { return nil }
        let name = url.lastPathComponent
        let id = name.range(of: "-v0-", options: .backwards).map { String(name[$0.upperBound...]) } ?? name
        return URL(string: "https://i.redd.it/\(id)")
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

enum GofileMediaService {
    private static let websiteTokenSecret = "12af056dacea0b"
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    static func isGofileURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "")
        return host == "gofile.io" || host.hasSuffix(".gofile.io")
    }

    private actor TokenCache {
        private var token: String?

        func value() -> String? { token }
        func store(_ value: String) { token = value }
    }

    private static let tokenCache = TokenCache()

    private static func websiteToken(accountToken: String) -> String {
        let timeSlot = Int(Date().timeIntervalSince1970) / 14400
        let raw = "\(userAgent)::en-US::\(accountToken)::\(timeSlot)::\(websiteTokenSecret)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func getGuestToken() async -> String? {
        if let token = await tokenCache.value() { return token }
        var request = URLRequest(url: URL(string: "https://api.gofile.io/accounts")!)
        request.httpMethod = "POST"
        request.setValue(websiteToken(accountToken: ""), forHTTPHeaderField: "X-Website-Token")
        request.setValue("en-US", forHTTPHeaderField: "X-BL")
        request.setValue("https://gofile.io/", forHTTPHeaderField: "Referer")
        request.setValue("https://gofile.io", forHTTPHeaderField: "Origin")
        guard let (data, _) = try? await mediaSession.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["status"] as? String == "ok",
              let d = json["data"] as? [String: Any],
              let token = d["token"] as? String else { return nil }
        await tokenCache.store(token)
        return token
    }

    static func downloadHeaders() async -> [String: String] {
        guard let token = await getGuestToken() else { return [:] }
        return ["Cookie": "accountToken=\(token)"]
    }

    static func fetchMedia(for url: URL) async -> MediaResult? {
        let pathComponents = url.pathComponents.filter { $0 != "/" }
        guard let contentID = pathComponents.last, !contentID.isEmpty else { return nil }

        guard let token = await getGuestToken() else { return nil }
        let apiURL = URL(string: "https://api.gofile.io/contents/\(contentID)?cache=true&sortField=createTime&sortDirection=1")!
        guard let json = await fetchJSON(
            from: apiURL,
            headers: [
                "Authorization": "Bearer \(token)",
                "X-Website-Token": websiteToken(accountToken: token),
                "X-BL": "en-US",
                "Referer": "https://gofile.io/",
                "Origin": "https://gofile.io"
            ]
        ) as? [String: Any],
              json["status"] as? String == "ok",
              let data = json["data"] as? [String: Any] else { return nil }

        var videoURLs: [URL] = []
        var imageURLs: [URL] = []
        var thumbnailURL: URL?

        collectFiles(from: data, videoURLs: &videoURLs, imageURLs: &imageURLs, thumbnailURL: &thumbnailURL)

        let name = data["name"] as? String ?? "Gofile"
        guard !videoURLs.isEmpty || !imageURLs.isEmpty else { return nil }
        return MediaResult(title: name, videoURLs: videoURLs, imageURLs: imageURLs, thumbnailURL: thumbnailURL)
    }

    private static func collectFiles(
        from data: [String: Any],
        videoURLs: inout [URL],
        imageURLs: inout [URL],
        thumbnailURL: inout URL?
    ) {
        if data["type"] as? String == "folder" {
            guard let children = data["children"] as? [String: [String: Any]] else { return }
            for (_, child) in children {
                collectFiles(from: child, videoURLs: &videoURLs, imageURLs: &imageURLs, thumbnailURL: &thumbnailURL)
            }
            return
        }

        guard let link = data["link"] as? String, let u = URL(string: link) else { return }
        let mimeType = data["mimetype"] as? String ?? ""
        let thumb = data["thumbnail"] as? String
        if mimeType.hasPrefix("video/") {
            videoURLs.append(u)
            if thumbnailURL == nil, let t = thumb, let tu = URL(string: t) { thumbnailURL = tu }
        } else if mimeType.hasPrefix("image/") {
            imageURLs.append(u)
            if thumbnailURL == nil { thumbnailURL = u }
        } else {
            imageURLs.append(u)
        }
    }
}

// MARK: - Bunkr

struct BunkrAlbumItem: Identifiable, Equatable, Hashable, Sendable {
    var id: String { pageURL.absoluteString }
    let pageURL: URL
    let name: String
    let thumbnailURL: URL?
    /// Album pages mark each item's media type; Bunkr's opaque `/f/<slug>` URLs
    /// carry no file extension, so the name alone cannot identify a video.
    var isVideoHint: Bool = false
    var isVideo: Bool {
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        let pageExtension = pageURL.pathExtension.lowercased()
        let videoExtensions = ["mp4", "webm", "mov", "m4v", "mkv", "ts"]
        return isVideoHint || videoExtensions.contains(ext) || videoExtensions.contains(pageExtension)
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
        Set(savedEntries(items: items, entries: entries, linkFolderID: linkFolderID).keys)
    }

    /// Maps each album item onto the vault entry that already holds its saved
    /// copy, so the viewer can play the local file instead of re-fetching it.
    static func savedEntries(
        items: [BunkrAlbumItem],
        entries: [VaultEntry],
        linkFolderID: UUID?
    ) -> [String: VaultEntry] {
        let savedEntries = entries.filter {
            $0.deletedAt == nil && $0.kind != .link
        }
        var bySourceURL: [String: VaultEntry] = [:]
        var byNameInLinkFolder: [String: VaultEntry] = [:]
        for entry in savedEntries {
            if let source = entry.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines), !source.isEmpty {
                bySourceURL[source] = bySourceURL[source] ?? entry
            }
            if entry.folderID == linkFolderID {
                let name = entry.originalName.lowercased()
                byNameInLinkFolder[name] = byNameInLinkFolder[name] ?? entry
            }
        }

        var result: [String: VaultEntry] = [:]
        for item in items {
            if let entry = bySourceURL[item.pageURL.absoluteString] {
                result[item.id] = entry
            } else if let entry = byNameInLinkFolder[item.name.lowercased()] {
                result[item.id] = entry
            }
        }
        return result
    }
}

enum BunkrMediaService {
    // Page and album HTML are fixed per source template; compile the
    // patterns once.
    nonisolated(unsafe) private static let directMediaPattern = try! NSRegularExpression(
        pattern: #"https?://[a-zA-Z0-9\-\.]*bunkr[a-zA-Z0-9\-\.]*/[^\s"\'<>]+\.(mp4|webm|mov|jpg|jpeg|png|gif|webp)"#,
        options: .caseInsensitive)
    nonisolated(unsafe) private static let imageSourcePattern = try! NSRegularExpression(
        pattern: #"src\s*=\s*["\']?(https?://[a-zA-Z0-9\-\.]*bunkr[a-zA-Z0-9\-\.]*/[^\s"\'<>]+\.(jpg|jpeg|png|gif|webp))"#,
        options: .caseInsensitive)
    nonisolated(unsafe) private static let fileAnchorPattern = try! NSRegularExpression(
        pattern: #"href\s*=\s*"([^"]*(?:/f/|/d/)[^"]*)""#,
        options: .caseInsensitive)
    nonisolated(unsafe) private static let thumbnailSourcePattern = try! NSRegularExpression(
        pattern: #"src\s*=\s*"(https?://(?:thumbs?|i\d*)\.[a-zA-Z0-9\-\.]*bunkr[a-zA-Z0-9\-\.]*/[^\s"']+)""#,
        options: .caseInsensitive)
    nonisolated(unsafe) private static let albumFallbackMediaPattern = try! NSRegularExpression(
        pattern: #"https?://[a-zA-Z0-9\-\.]*bunkr[a-zA-Z0-9\-\.]*/[^\s"'<>]+\.(mp4|webm|mov|jpg|jpeg|png|gif|webp)"#,
        options: .caseInsensitive)
    nonisolated(unsafe) private static let sourceTagPattern = try! NSRegularExpression(
        pattern: #"(?:<source|<video)[^>]*src\s*=\s*"(https?://[^"]+)""#,
        options: .caseInsensitive)
    nonisolated(unsafe) private static let cdnMediaPattern = try! NSRegularExpression(
        pattern: #"https?://[a-zA-Z0-9\-\.]*bunkr[a-zA-Z0-9\-\.]*/[^\s"'<>]+\.(mp4|webm|mov|jpg|jpeg|png|gif|webp|zip)"#,
        options: .caseInsensitive)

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
        var seen = Set<String>()
        for match in directMediaPattern.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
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

        // Also check for img tags with bunkr CDN sources
        for match in imageSourcePattern.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            if let range = Range(match.range(at: 1), in: html) {
                let urlString = String(html[range])
                if let u = URL(string: urlString), !imageURLs.contains(u) {
                    imageURLs.append(u)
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
        for match in fileAnchorPattern.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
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

        // Thumbnails: album grid images live on thumbs.* / i.* CDN hosts. Match them
        // to items in document order when counts line up.
        var thumbnails: [URL] = []
        for match in thumbnailSourcePattern.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range(at: 1), in: html),
                  let thumb = URL(string: String(html[range])) else { continue }
            thumbnails.append(thumb)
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
            for match in albumFallbackMediaPattern.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                guard let range = Range(match.range, in: html) else { continue }
                let urlString = String(html[range])
                    .replacingOccurrences(of: "\\\"", with: "")
                    .replacingOccurrences(of: "\\/", with: "/")
                guard seen.insert(urlString).inserted, let mediaURL = URL(string: urlString) else { continue }
                let name = mediaURL.lastPathComponent.removingPercentEncoding ?? mediaURL.lastPathComponent
                items.append(BunkrAlbumItem(pageURL: mediaURL, name: name, thumbnailURL: nil))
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
        if let match = sourceTagPattern.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           let range = Range(match.range(at: 1), in: html),
           let u = URL(string: String(html[range])) { return u }

        // CDN download button or direct bunkr CDN link.
        let matches = cdnMediaPattern.matches(in: html, range: NSRange(html.startIndex..., in: html))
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

nonisolated(unsafe) private let titleTagPattern = try! NSRegularExpression(
    pattern: #"<title[^>]*>([^<]+)</title>"#, options: .caseInsensitive)

private func extractTitleTag(_ html: String) -> String? {
    guard let match = titleTagPattern.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
          let range = Range(match.range(at: 1), in: html) else { return nil }
    return String(html[range]).trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - Turboimagehost

enum TurboImageHostMediaService {
    nonisolated(unsafe) private static let directImagePattern = try! NSRegularExpression(
        pattern: #"https?://[^"\']+turboimagehost[^"\']+\.(jpg|jpeg|png|gif|webp)"#,
        options: .caseInsensitive)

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
        for match in directImagePattern.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            if let range = Range(match.range, in: html) {
                let urlString = String(html[range])
                if let u = URL(string: urlString), !imageURLs.contains(u) {
                    imageURLs.append(u)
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
        return host == "pixeldrain.com" || host.hasPrefix("pixeldrain.") || host.contains(".pixeldrain.")
    }

    static func isPixeldrainListURL(_ url: URL) -> Bool {
        guard isPixeldrainURL(url) else { return false }
        let components = url.pathComponents.filter { $0 != "/" }
        return components.count >= 2 && components[0] == "l"
    }

    private static func listID(for url: URL) -> String? {
        let components = url.pathComponents.filter { $0 != "/" }
        guard isPixeldrainListURL(url), components.count >= 2 else { return nil }
        return components[1]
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
        let mimeType = json["mime_type"] as? String ?? json["mimeType"] as? String ?? ""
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
            let mimeType = file["mime_type"] as? String ?? file["mimeType"] as? String ?? ""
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

    static func fetchAlbum(for url: URL) async -> BunkrAlbum? {
        guard let id = listID(for: url),
              let json = await fetchJSON(from: URL(string: "https://pixeldrain.com/api/list/\(id)")!) as? [String: Any] else {
            return nil
        }
        return parseAlbum(json: json, sourceURL: url)
    }

    static func parseAlbum(json: [String: Any], sourceURL: URL) -> BunkrAlbum? {
        guard json["success"] as? Bool != false,
              let files = json["files"] as? [[String: Any]] else { return nil }

        let items = files.compactMap { file -> BunkrAlbumItem? in
            guard let fileID = file["id"] as? String, !fileID.isEmpty else { return nil }
            let name = file["name"] as? String ?? fileID
            let mimeType = file["mime_type"] as? String ?? file["mimeType"] as? String ?? ""
            let thumbnail = thumbnailURL(
                fileID: fileID,
                href: file["thumbnail_href"] as? String ?? file["thumbnailHref"] as? String
            )
            return BunkrAlbumItem(
                pageURL: URL(string: "https://pixeldrain.com/api/file/\(fileID)")!,
                name: name,
                thumbnailURL: thumbnail,
                isVideoHint: mimeType.hasPrefix("video/") || mimeType.hasPrefix("audio/")
            )
        }
        guard !items.isEmpty else { return nil }
        let title = json["title"] as? String ?? "Pixeldrain"
        return BunkrAlbum(sourceURL: sourceURL, title: title, items: items)
    }

    static func fetchLinkMetadata(for url: URL) async -> BunkrDownloaderService.LinkMetadata? {
        guard let album = await fetchAlbum(for: url) else { return nil }
        return BunkrDownloaderService.LinkMetadata(
            title: album.title,
            thumbnailURL: album.items.first?.thumbnailURL
        )
    }

    private static func thumbnailURL(fileID: String, href: String?) -> URL {
        if let href, let url = URL(string: href), url.scheme != nil {
            return url
        }
        if let href {
            return URL(string: "https://pixeldrain.com" + href)
                ?? URL(string: "https://pixeldrain.com/api/file/\(fileID)/thumbnail")!
        }
        return URL(string: "https://pixeldrain.com/api/file/\(fileID)/thumbnail")!
    }
}

// MARK: - Meta tag helper

/// Meta patterns interpolate the tag name, so their compiled forms cannot
/// be fixed static lets. The tag set in use is tiny, so memoize the
/// compilations instead of rebuilding them on every call.
private enum MediaRegexCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var compiled: [String: NSRegularExpression] = [:]

    static func regex(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        let key = "\(options.rawValue)|\(pattern)"
        lock.lock()
        defer { lock.unlock() }
        if let existing = compiled[key] { return existing }
        guard let built = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        compiled[key] = built
        return built
    }
}

private func extractMeta(_ html: String, property: String) -> String? {
    let whole = NSRange(html.startIndex..., in: html)
    // Try property="..."
    if let regex = MediaRegexCache.regex(#"property="\#(property)"[^>]*content="([^"]+)""#),
       let match = regex.firstMatch(in: html, range: whole),
       let range = Range(match.range(at: 1), in: html) {
        return String(html[range]).replacingOccurrences(of: "&amp;", with: "&")
    }
    // Try name="..."
    if let regex = MediaRegexCache.regex(#"name="\#(property)"[^>]*content="([^"]+)""#),
       let match = regex.firstMatch(in: html, range: whole),
       let range = Range(match.range(at: 1), in: html) {
        return String(html[range]).replacingOccurrences(of: "&amp;", with: "&")
    }
    // Try content="..." property="..."
    if let regex = MediaRegexCache.regex(#"content="([^"]+)"[^>]*property="\#(property)""#),
       let match = regex.firstMatch(in: html, range: whole),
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

    // Album grid parsing walks these per item card; the templates are fixed
    // per source revision, so compile them once.
    nonisolated(unsafe) private static let itemBlockPattern = try! NSRegularExpression(
        pattern: #"class\s*=\s*["'][^"']*\btheItem\b[^"']*["']"#,
        options: .caseInsensitive)
    nonisolated(unsafe) private static let fileLinkPattern = try! NSRegularExpression(
        pattern: #"href\s*=\s*["']([^"']*(?:/f/|/i/|/v/|/d/)[^"']*)["']"#,
        options: .caseInsensitive)
    nonisolated(unsafe) private static let itemTitlePattern = try! NSRegularExpression(
        pattern: #"\btitle\s*=\s*["']([^"']*)["']"#,
        options: .caseInsensitive)
    nonisolated(unsafe) private static let itemNamePattern = try! NSRegularExpression(
        pattern: #"\bclass\s*=\s*["'][^"']*\btheName\b[^"']*["'][^>]*>([^<]*)<"#,
        options: .caseInsensitive)
    nonisolated(unsafe) private static let thumbnailAttributePattern = try! NSRegularExpression(
        pattern: #"(?:src|data-src|data-lazy-src|data-original|data-thumbnail|data-preview|poster)\s*=\s*["']([^"']+)["']"#,
        options: .caseInsensitive)
    nonisolated(unsafe) private static let srcsetPattern = try! NSRegularExpression(
        pattern: #"srcset\s*=\s*["']([^"']+)["']"#,
        options: .caseInsensitive)
    nonisolated(unsafe) private static let pageLinkPattern = try! NSRegularExpression(
        pattern: #"href\s*=\s*["']([^"']*page=\d+[^"']*)["']"#,
        options: .caseInsensitive)
    nonisolated(unsafe) private static let paginationNavPattern = try! NSRegularExpression(
        pattern: #"<nav[^>]*class\s*=\s*["'][^"']*pagination[^"']*["'][^>]*>(.*?)</nav>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators])
    nonisolated(unsafe) private static let pageNumberPattern = try! NSRegularExpression(pattern: #"\b(\d+)\b"#)
    nonisolated(unsafe) private static let anyURLPattern = try! NSRegularExpression(
        pattern: #"https?://[^\s"'<>\\]+"#,
        options: .caseInsensitive)
    nonisolated(unsafe) private static let pageVariablePattern = try! NSRegularExpression(
        pattern: #"(?:var|let|const)\s+(\w+)\s*=\s*("[^"]*"|'[^']*'|[^;]+);"#,
        options: .dotMatchesLineSeparators)
    nonisolated(unsafe) private static let fileIDPatterns: [NSRegularExpression] = [
        #"data-file-id\s*=\s*["']([^"']+)["']"#,
        #"data-file-id\s*:\s*["']([^"']+)["']"#
    ].map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    nonisolated(unsafe) private static let truncatedTitlePattern = try! NSRegularExpression(
        pattern: #"<h1[^>]*class\s*=\s*["'][^"']*truncate[^"']*["'][^>]*>(.*?)</h1>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators])
    nonisolated(unsafe) private static let headingTitlePattern = try! NSRegularExpression(
        pattern: #"<h1[^>]*>(.*?)</h1>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators])
    // NSString regex search never sets dotMatches; keep the span pattern
    // single-line so replacement behavior is unchanged.
    nonisolated(unsafe) private static let cloudflareSpanPattern = try! NSRegularExpression(
        pattern: #"<span[^>]*class\s*=\s*["'][^"']*__cf_email__[^"']*["'][^>]*>.*?</span>"#,
        options: .caseInsensitive)
    nonisolated(unsafe) private static let plainTagPattern = try! NSRegularExpression(pattern: #"<[^>]+>"#)
    nonisolated(unsafe) private static let cloudflareEmailPattern = try! NSRegularExpression(
        pattern: #"data-cfemail\s*=\s*["']([0-9a-fA-F]+)["']"#)

    struct LinkMetadata: Equatable, Sendable {
        let title: String
        let thumbnailURL: URL?
    }

    struct DownloadInfo: Equatable, Sendable {
        let url: URL
        let filename: String
    }

    static func fetchLinkMetadata(for url: URL) async -> LinkMetadata? {
        if PixeldrainMediaService.isPixeldrainURL(url) {
            return await PixeldrainMediaService.fetchLinkMetadata(for: url)
        }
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
        if PixeldrainMediaService.isPixeldrainListURL(url) {
            return await PixeldrainMediaService.fetchAlbum(for: url)
        }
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
        if PixeldrainMediaService.isPixeldrainListURL(sourceURL) || PixeldrainMediaService.isPixeldrainURL(pageURL) {
            return nil
        }
        guard let html = await fetchPage(pageURL), !Task.isCancelled else { return nil }
        let page = makeAlbumPage(from: html, pageURL: pageURL, allowDirectFallback: false)
        guard !page.items.isEmpty else { return nil }
        return page
    }

    /// Resolves exactly one selected item through the page-variable / download
    /// endpoint / signing API fallback chain used by BunkrDownloader.
    static func resolveDownloadInfo(for item: BunkrAlbumItem, sourceURL _: URL) async -> DownloadInfo? {
        if PixeldrainMediaService.isPixeldrainURL(item.pageURL) {
            return DownloadInfo(url: item.pageURL, filename: item.name)
        }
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

    static func downloadHeaders(sourceURL: URL) -> [String: String] {
        if PixeldrainMediaService.isPixeldrainURL(sourceURL) {
            return [
                "Connection": "keep-alive",
                "User-Agent": "Mozilla/5.0 (X11; Ubuntu; Linux x86_64; rv:136.0) Gecko/20100101 Firefox/136.0"
            ]
        }
        return [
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

    static func fetchMediaData(from url: URL, sourceURL: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        for (key, value) in downloadHeaders(sourceURL: sourceURL) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        return data
    }

    static func fetchThumbnailData(for item: BunkrAlbumItem, sourceURL: URL) async -> Data? {
        if PixeldrainMediaService.isPixeldrainURL(item.pageURL) {
            let fallback = item.pageURL.absoluteString + "/thumbnail"
            guard let thumbnailURL = item.thumbnailURL ?? URL(string: fallback) else { return nil }
            return await fetchThumbnailData(for: thumbnailURL, sourceURL: sourceURL)
        }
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
        let blocks = itemBlocks(in: html).compactMap { albumItem(from: $0, baseURL: baseURL) }
        if !blocks.isEmpty {
            // Duplicate identifiers make `ForEach` ambiguous, so a repeated slug
            // must never reach the grid twice.
            var seen = Set<String>()
            return blocks.filter { seen.insert($0.id).inserted }
        }
        return extractAlbumItemsByAnchor(html, baseURL: baseURL)
    }

    /// Each album entry is a `theItem` card carrying the real filename, an
    /// explicit media type, and its own thumbnail, in document order. Reading
    /// the cards keeps those three facts together instead of pairing a list of
    /// slugs against a list of images purely by position.
    private static func itemBlocks(in html: String) -> [String] {
        let matches = itemBlockPattern.matches(in: html, range: NSRange(html.startIndex..., in: html))
        return matches.enumerated().compactMap { index, match in
            let start = match.range.location
            let end = index + 1 < matches.count ? matches[index + 1].range.location : html.utf16.count
            guard let range = Range(NSRange(location: start, length: max(0, end - start)), in: html) else { return nil }
            return String(html[range])
        }
    }

    private static func albumItem(from block: String, baseURL: URL) -> BunkrAlbumItem? {
        guard let anchorMatch = fileLinkPattern.firstMatch(in: block, range: NSRange(block.startIndex..., in: block)),
              let anchorRange = Range(anchorMatch.range(at: 1), in: block) else { return nil }
        let raw = htmlDecode(String(block[anchorRange])).replacingOccurrences(of: "\\/", with: "/")
        guard let pageURL = URL(string: raw, relativeTo: baseURL)?.absoluteURL,
              BunkrMediaService.isBunkrURL(pageURL),
              pageURL.pathComponents.count >= 2,
              validSlug(pageURL.lastPathComponent) else { return nil }

        var name = attribute(itemTitlePattern, in: block) ?? ""
        if name.isEmpty, let text = innerText(itemNamePattern, in: block) { name = text }
        if name.isEmpty { name = pageURL.lastPathComponent.removingPercentEncoding ?? pageURL.lastPathComponent }

        let isVideoHint = block.range(of: "type-Video", options: .caseInsensitive) != nil
            || !extractDirectMediaURLs(from: block).filter { videoExtensions.contains($0.pathExtension.lowercased()) }.isEmpty

        let thumbnailURL = extractThumbnailURL(from: block, baseURL: baseURL)
        return BunkrAlbumItem(
            pageURL: pageURL,
            name: name,
            thumbnailURL: thumbnailURL,
            isVideoHint: isVideoHint
        )
    }

    private static func attribute(_ pattern: NSRegularExpression, in block: String) -> String? {
        guard let match = pattern.firstMatch(in: block, range: NSRange(block.startIndex..., in: block)),
              let range = Range(match.range(at: 1), in: block) else { return nil }
        let value = htmlDecode(String(block[range])).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func innerText(_ pattern: NSRegularExpression, in block: String) -> String? {
        guard let match = pattern.firstMatch(in: block, range: NSRange(block.startIndex..., in: block)),
              let range = Range(match.range(at: 1), in: block) else { return nil }
        let value = htmlDecode(String(block[range])).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func validSlug(_ value: String) -> Bool {
        let decoded = value.removingPercentEncoding ?? value
        return !decoded.isEmpty
            && decoded.rangeOfCharacter(from: CharacterSet(charactersIn: "+/'\\ ")) == nil
    }

    private static func extractAlbumItemsByAnchor(_ html: String, baseURL: URL) -> [BunkrAlbumItem] {
        let matches = fileLinkPattern.matches(in: html, range: NSRange(html.startIndex..., in: html))
        var items: [BunkrAlbumItem] = []
        var seen = Set<String>()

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
        return candidates
            .enumerated()
            .sorted { lhs, rhs in
                let left = thumbnailScore(lhs.element)
                let right = thumbnailScore(rhs.element)
                return left == right ? lhs.offset < rhs.offset : left > right
            }
            .first?
            .element
    }

    private static func extractThumbnailURLs(from html: String, baseURL: URL) -> [URL] {
        var urls = thumbnailAttributePattern.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { match -> URL? in
            guard let range = Range(match.range(at: 1), in: html) else { return nil }
            let raw = htmlDecode(String(html[range])).replacingOccurrences(of: "\\/", with: "/")
            guard let url = URL(string: raw, relativeTo: baseURL)?.absoluteURL else { return nil }
            let host = url.host?.lowercased() ?? ""
            let path = url.path.lowercased()
            guard host.contains("bunkr") || host.hasSuffix(".cr") || path.contains("thumb") else { return nil }
            return url
        }
        for match in srcsetPattern.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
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
        var seen = Set<String>()
        return urls.filter { seen.insert($0.absoluteString).inserted }
    }

    private static func thumbnailScore(_ url: URL) -> Int {
        let value = url.absoluteString.lowercased()
        var score = 0
        if value.contains("thumb") || value.contains("preview") || value.contains("poster") { score += 4 }
        if value.hasSuffix(".jpg") || value.hasSuffix(".jpeg") || value.hasSuffix(".png") || value.hasSuffix(".webp") { score += 2 }
        // Album cards carry the media-type badge as an inline SVG alongside the real
        // thumbnail, so a vector asset is never the item's picture.
        if value.contains("logo") || value.contains("avatar") || value.contains("icon") || value.hasSuffix(".svg") { score -= 5 }
        return score
    }

    private static func extractPaginationURLs(from html: String, baseURL: URL) -> [URL] {
        var urls: [URL] = []
        var seen = Set<String>()
        for match in pageLinkPattern.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range(at: 1), in: html),
                  let pageURL = URL(string: htmlDecode(String(html[range])), relativeTo: baseURL)?.absoluteURL,
                  seen.insert(pageURL.absoluteString).inserted else { continue }
            urls.append(pageURL)
        }
        if !urls.isEmpty { return urls.sorted { pageNumber($0) < pageNumber($1) } }

        guard let navMatch = paginationNavPattern.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let navRange = Range(navMatch.range(at: 1), in: html) else { return [] }
        let nav = String(html[navRange])
        let numbers = pageNumberPattern.matches(in: nav, range: NSRange(nav.startIndex..., in: nav)).compactMap { match -> Int? in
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
        var seen = Set<String>()
        return anyURLPattern.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { match in
            guard let range = Range(match.range, in: html) else { return nil }
            let raw = htmlDecode(String(html[range]))
                .replacingOccurrences(of: "\\\"", with: "")
                .replacingOccurrences(of: "\\/", with: "/")
            guard let url = URL(string: raw), mediaExtensions.contains(url.pathExtension.lowercased()), seen.insert(url.absoluteString).inserted else { return nil }
            return url
        }
    }

    private static func extractPageVariables(from html: String) -> [String: String] {
        var values: [String: String] = [:]
        for match in pageVariablePattern.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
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
        for regex in fileIDPatterns {
            guard let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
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
        for regex in [truncatedTitlePattern, headingTitlePattern] {
            guard let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let range = Range(match.range(at: 1), in: html) else { continue }
            var value = String(html[range])
            if let email = extractCloudflareEmail(from: value) {
                value = cloudflareSpanPattern.stringByReplacingMatches(
                    in: value,
                    range: NSRange(value.startIndex..., in: value),
                    withTemplate: email
                )
            }
            value = plainTagPattern.stringByReplacingMatches(
                in: value,
                range: NSRange(value.startIndex..., in: value),
                withTemplate: ""
            )
            let result = htmlDecode(value).trimmingCharacters(in: .whitespacesAndNewlines)
            if !result.isEmpty { return result }
        }
        return nil
    }

    private static func extractCloudflareEmail(from html: String) -> String? {
        guard let match = cloudflareEmailPattern.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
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
