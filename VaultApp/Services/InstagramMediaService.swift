import Foundation

struct InstagramPostMedia: Equatable {
    let postID: String
    let author: String
    let authorAvatarURL: URL?
    let caption: String
    let postedAt: Date?
    let media: [SocialPostMediaReference]

    var videoURLs: [URL] { media.compactMap { $0.kind == .photo ? nil : $0.url } }
    var imageURLs: [URL] { media.compactMap { $0.kind == .photo ? $0.url : nil } }
    var hasVideo: Bool { !videoURLs.isEmpty }
    var hasImages: Bool { !imageURLs.isEmpty }
    var hasMedia: Bool { hasVideo || hasImages }
}

enum InstagramMediaService {
    static func isInstagramURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
            .replacingOccurrences(of: "www.", with: "")
        return host == "instagram.com" || host == "m.instagram.com" || host == "instagr.am"
    }

    /// Creates a URLRequest with the Instagram Referer header (required for CDN access).
    static func mediaRequest(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("https://www.instagram.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        return request
    }

    static func fetchMedia(for url: URL) async -> InstagramPostMedia? {
        let page = await fetchPage(from: url)
        let resolvedURL = page?.finalURL ?? url
        let candidates = resolvedURL == url ? [url] : [resolvedURL, url]

        for candidate in candidates {
            if let media = await fetchFromGraphQL(candidate) { return media }
        }
        if let html = page?.html,
           let media = parseHTML(html, sourceURL: resolvedURL) {
            return media
        }
        for candidate in candidates {
            if let media = await fetchFromEmbed(candidate) { return media }
        }
        return nil
    }

    /// Returns the post URL after Instagram has followed a share/story
    /// redirect. Keeping this separate lets the archive point back to the
    /// canonical page while the parser still uses the original share URL.
    static func canonicalURL(for url: URL) async -> URL {
        await fetchPage(from: url)?.finalURL ?? url
    }

    // MARK: - GraphQL extraction (primary)

    /// Extracts the shortcode from /reel/, /reels/, /p/, and /tv/ URLs.
    static func shortcode(from url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        for (index, part) in parts.enumerated() {
            if ["reel", "reels", "p", "tv"].contains(part.lowercased()),
               index + 1 < parts.count {
                let code = parts[index + 1]
                return code.isEmpty ? nil : code
            }
            if part.caseInsensitiveCompare("share") == .orderedSame,
               index + 2 < parts.count,
               ["reel", "reels", "p", "tv"].contains(parts[index + 1].lowercased()) {
                let code = parts[index + 2]
                return code.isEmpty ? nil : code
            }
        }
        return nil
    }

    static func storyID(from url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let index = parts.firstIndex(where: { $0.caseInsensitiveCompare("stories") == .orderedSame }),
              index + 2 < parts.count else { return nil }
        let value = parts[index + 2]
        return value.isEmpty ? nil : value
    }

    private static func fetchFromGraphQL(_ url: URL) async -> InstagramPostMedia? {
        guard let code = shortcode(from: url) else { return nil }

        var components = URLComponents(string: "https://www.instagram.com/graphql/query/")!
        components.queryItems = [
            URLQueryItem(name: "variables", value: "{\"shortcode\":\"\(code)\"}"),
            URLQueryItem(name: "doc_id", value: "10015901848480474")
        ]
        guard let requestURL = components.url else { return nil }

        var request = URLRequest(url: requestURL)
        request.setValue("936619743392459", forHTTPHeaderField: "X-IG-App-ID")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        return parseGraphQLResponse(data, sourceURL: url)
    }

    static func parseGraphQLResponse(_ data: Data, sourceURL: URL) -> InstagramPostMedia? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let media = (root["data"] as? [String: Any])?["xdt_shortcode_media"] as? [String: Any],
              let postID = shortcode(from: sourceURL) else { return nil }

        var orderedMedia: [SocialPostMediaReference] = []
        collectMedia(from: media, into: &orderedMedia)

        let owner = media["owner"] as? [String: Any]
        let author = owner?["username"] as? String ?? "Instagram"
        let authorAvatarURL = (owner?["profile_pic_url"] as? String).flatMap(URL.init(string:))
        let captionEdges = (media["edge_media_to_caption"] as? [String: Any])?["edges"] as? [[String: Any]] ?? []
        let caption = (captionEdges.first?["node"] as? [String: Any])?["text"] as? String ?? ""
        let postedAt = (media["taken_at_timestamp"] as? NSNumber).map {
            Date(timeIntervalSince1970: $0.doubleValue)
        }

        guard !orderedMedia.isEmpty else { return nil }
        return InstagramPostMedia(
            postID: postID,
            author: author,
            authorAvatarURL: authorAvatarURL,
            caption: caption,
            postedAt: postedAt,
            media: deduplicate(orderedMedia)
        )
    }

    /// Recursively preserves the original carousel order, including mixed photos and videos.
    private static func collectMedia(from node: [String: Any], into result: inout [SocialPostMediaReference]) {
        if let children = (node["edge_sidecar_to_children"] as? [String: Any])?["edges"] as? [[String: Any]] {
            for edge in children {
                if let child = edge["node"] as? [String: Any] {
                    collectMedia(from: child, into: &result)
                }
            }
            return
        }

        let width = integer(node["dimensions"], key: "width") ?? integer(node["width"])
        let height = integer(node["dimensions"], key: "height") ?? integer(node["height"])
        let thumbnail = bestImageURL(from: node)
        let isVideo = node["is_video"] as? Bool ?? false
        if isVideo, let raw = node["video_url"] as? String, let videoURL = URL(string: raw) {
            result.append(SocialPostMediaReference(
                kind: .video,
                url: videoURL,
                thumbnailURL: thumbnail,
                width: width,
                height: height
            ))
            return
        }

        if let imageURL = bestImageURL(from: node) {
            result.append(SocialPostMediaReference(
                kind: .photo,
                url: imageURL,
                thumbnailURL: nil,
                width: width,
                height: height
            ))
        }
    }

    private static func bestImageURL(from node: [String: Any]) -> URL? {
        if let raw = node["display_url"] as? String, let url = URL(string: raw) {
            return url
        }
        if let resources = node["display_resources"] as? [[String: Any]] {
            let best = resources.max { ($0["config_width"] as? Int ?? 0) < ($1["config_width"] as? Int ?? 0) }
            if let raw = best?["src"] as? String, let url = URL(string: raw) { return url }
        }
        if let candidates = (node["image_versions2"] as? [String: Any])?["candidates"] as? [[String: Any]] {
            let best = candidates.max { ($0["width"] as? Int ?? 0) < ($1["width"] as? Int ?? 0) }
            if let raw = best?["url"] as? String, let url = URL(string: raw) { return url }
        }
        return nil
    }

    // MARK: - Embed page extraction

    private static func fetchFromEmbed(_ url: URL) async -> InstagramPostMedia? {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if !components.path.hasSuffix("/") { components.path += "/" }
        components.path += "embed/"
        guard let embedURL = components.url else { return nil }

        guard let (data, response) = try? await session.data(from: embedURL),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8),
              html.count > 1000 else { return nil }

        if let parsed = parseHTML(html, sourceURL: url) {
            return parsed
        }

        var videoURLs: [URL] = []
        var imageURLs: [URL] = []

        var searchStart = html.startIndex
        while let range = html.range(of: "video_url", range: searchStart..<html.endIndex) {
            let afterKey = html[range.upperBound...]
            if let httpsRange = afterKey.range(of: "https:"),
               let mp4Range = afterKey.range(of: ".mp4", range: httpsRange.upperBound..<afterKey.endIndex) {
                let raw = String(afterKey[httpsRange.lowerBound...mp4Range.upperBound])
                let cleaned = raw.replacingOccurrences(of: "\\", with: "")
                if let u = URL(string: cleaned) { videoURLs.append(u) }
            }
            searchStart = range.upperBound
        }

        searchStart = html.startIndex
        while let range = html.range(of: "display_url", range: searchStart..<html.endIndex) {
            let afterKey = html[range.upperBound...]
            if let httpsRange = afterKey.range(of: "https:"),
               let endQuote = afterKey.range(of: "\"", range: httpsRange.upperBound..<afterKey.endIndex) {
                let raw = String(afterKey[httpsRange.lowerBound..<endQuote.lowerBound])
                let cleaned = raw.replacingOccurrences(of: "\\", with: "")
                if let u = URL(string: cleaned), isCDNURL(u) { imageURLs.append(u) }
            }
            searchStart = range.upperBound
        }

        if imageURLs.isEmpty {
            if let ogRange = html.range(of: "og:image"),
               let contentRange = html.range(of: "content=\"", range: ogRange.upperBound..<html.endIndex),
               let endQuote = html.range(of: "\"", range: contentRange.upperBound..<html.endIndex) {
                let raw = String(html[contentRange.upperBound..<endQuote.lowerBound])
                    .replacingOccurrences(of: "&amp;", with: "&")
                if let u = URL(string: raw) { imageURLs.append(u) }
            }
        }

        videoURLs = deduplicate(videoURLs)
        imageURLs = deduplicate(imageURLs)

        guard !videoURLs.isEmpty || !imageURLs.isEmpty else { return nil }

        let orderedMedia = videoURLs.map {
            SocialPostMediaReference(kind: .video, url: $0, thumbnailURL: imageURLs.first, width: nil, height: nil)
        } + imageURLs.map {
            SocialPostMediaReference(kind: .photo, url: $0, thumbnailURL: nil, width: nil, height: nil)
        }
        return InstagramPostMedia(
            postID: shortcode(from: url) ?? UUID().uuidString,
            author: "Instagram",
            authorAvatarURL: nil,
            caption: "",
            postedAt: nil,
            media: deduplicate(orderedMedia)
        )
    }

    // MARK: - Helpers

    static func parseHTML(_ html: String, sourceURL: URL) -> InstagramPostMedia? {
        let normalized = html
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u0026", with: "&")
            .replacingOccurrences(of: "&amp;", with: "&")
        let mediaURLs = extractPageMediaURLs(from: normalized)
        guard !mediaURLs.isEmpty else { return nil }

        let title = metaContent(in: normalized, keys: ["og:title", "twitter:title"]) ?? ""
        let description = metaContent(in: normalized, keys: ["og:description", "twitter:description", "description"]) ?? ""
        let author = metaContent(in: normalized, keys: ["author", "profile:username"])
            ?? storyAuthor(from: sourceURL)
            ?? "Instagram"
        let postedAt = metaContent(in: normalized, keys: ["article:published_time"])
            .flatMap(parseDate)
        let postID = shortcode(from: sourceURL) ?? storyID(from: sourceURL)
            ?? sourceURL.pathComponents.last(where: { $0 != "/" })
            ?? UUID().uuidString
        let caption = [title, description]
            .map { plainText($0) }
            .filter { !$0.isEmpty && !$0.localizedCaseInsensitiveContains("instagram") }
            .joined(separator: "\n\n")

        let media = mediaURLs.map {
            SocialPostMediaReference(
                kind: $0.pathExtension.lowercased() == "mp4" || $0.pathExtension.lowercased() == "mov" ? .video : .photo,
                url: $0,
                thumbnailURL: nil,
                width: nil,
                height: nil
            )
        }
        return InstagramPostMedia(
            postID: postID,
            author: author,
            authorAvatarURL: nil,
            caption: caption,
            postedAt: postedAt,
            media: deduplicate(media)
        )
    }

    private static func fetchPage(from url: URL) async -> (html: String, finalURL: URL)? {
        guard let (data, response) = try? await session.data(for: mediaRequest(for: url)),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else { return nil }
        return (html, http.url ?? url)
    }

    private static func extractPageMediaURLs(from html: String) -> [URL] {
        let pattern = #"https?://[^\s\"'<>\\]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var urls: [URL] = []
        let range = NSRange(html.startIndex..., in: html)
        for match in regex.matches(in: html, range: range) {
            guard let matchRange = Range(match.range, in: html) else { continue }
            let raw = String(html[matchRange]).trimmingCharacters(in: CharacterSet(charactersIn: ",.;)"))
            guard let url = URL(string: raw), isMediaURL(url) else { continue }
            let ext = url.pathExtension.lowercased()
            guard ["jpg", "jpeg", "png", "webp", "gif", "mp4", "mov", "m4v"].contains(ext) else { continue }
            if !urls.contains(url) { urls.append(url) }
        }
        return urls
    }

    private static func isMediaURL(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return host.contains("fbcdn") || host.contains("cdninstagram") || host.contains("scontent")
    }

    private static func metaContent(in html: String, keys: [String]) -> String? {
        for key in keys {
            let escaped = NSRegularExpression.escapedPattern(for: key)
            let patterns = [
                #"<meta[^>]+(?:property|name)=[\"']\#(escaped)[\"'][^>]+content=[\"']([^\"']*)[\"']"#,
                #"<meta[^>]+content=[\"']([^\"']*)[\"'][^>]+(?:property|name)=[\"']\#(escaped)[\"']"#
            ]
            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                      let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)) else { continue }
                if let range = Range(match.range(at: 1), in: html) {
                    return String(html[range])
                }
            }
        }
        return nil
    }

    private static func storyAuthor(from url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let index = parts.firstIndex(where: { $0.caseInsensitiveCompare("stories") == .orderedSame }),
              index + 1 < parts.count,
              parts[index + 1].caseInsensitiveCompare("highlights") != .orderedSame else { return nil }
        return parts[index + 1]
    }

    private static func parseDate(_ value: String) -> Date? {
        ISO8601DateFormatter().date(from: value)
    }

    private static func plainText(_ value: String) -> String {
        value.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let session: URLSession = {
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

    private static func isCDNURL(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return host.contains("cdninstagram") || host.contains("fbcdn")
    }

    private static func deduplicate(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.absoluteString).inserted }
    }

    private static func deduplicate(_ media: [SocialPostMediaReference]) -> [SocialPostMediaReference] {
        var seen = Set<String>()
        return media.filter { seen.insert($0.url.absoluteString).inserted }
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    private static func integer(_ object: Any?, key: String) -> Int? {
        integer((object as? [String: Any])?[key])
    }
}
