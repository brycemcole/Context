import Foundation

struct TumblrPostMedia: Equatable {
    let postID: String
    let author: String
    let authorAvatarURL: URL?
    let title: String
    let text: String
    let postedAt: Date?
    let sourceURL: URL
    let media: [SocialPostMediaReference]

    var videoURLs: [URL] { media.compactMap { $0.kind == .photo ? nil : $0.url } }
    var imageURLs: [URL] { media.compactMap { $0.kind == .photo ? $0.url : nil } }
    var hasVideo: Bool { !videoURLs.isEmpty }
    var hasImages: Bool { !imageURLs.isEmpty }
}

/// Tumblr pages are intentionally parsed locally instead of importing the
/// first Open Graph image. A post page can contain a caption, a title, and a
/// mixed ordered set of images and videos; all of those belong in one archive.
enum TumblrMediaService {
    private static let tumblrHosts: Set<String> = [
        "tumblr.com", "www.tumblr.com", "m.tumblr.com"
    ]

    static func isTumblrURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return tumblrHosts.contains(host) || host.hasSuffix(".tumblr.com")
    }

    static func fetchPost(for url: URL) async -> TumblrPostMedia? {
        guard isTumblrURL(url), !Task.isCancelled else { return nil }
        var request = URLRequest(url: url)
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else { return nil }
        return parseHTML(html, fallbackURL: http.url ?? url)
    }

    static func parseHTML(_ html: String, fallbackURL: URL) -> TumblrPostMedia? {
        let normalized = normalize(html)
        let mediaURLs = extractMediaURLs(from: normalized)

        let title = firstMetadata(in: normalized, keys: [
            "og:title", "twitter:title", "tumblr:title"
        ]) ?? extractTitle(from: normalized) ?? ""
        let description = firstMetadata(in: normalized, keys: [
            "og:description", "twitter:description", "description"
        ]) ?? ""
        let bodyText = extractBodyText(from: normalized)
        let text = joinText([title, description, bodyText])
        let author = firstMetadata(in: normalized, keys: [
            "tumblr:blog_name", "author", "article:author"
        ]) ?? authorFromURL(fallbackURL) ?? "Tumblr"
        let postID = postID(from: fallbackURL) ?? fallbackURL.path
            .split(separator: "/")
            .first(where: { !$0.isEmpty })
            .map(String.init)
            ?? UUID().uuidString
        let postedAt = firstMetadata(in: normalized, keys: [
            "article:published_time", "og:updated_time", "date"
        ]).flatMap(parseDate)

        guard !mediaURLs.isEmpty || !text.isEmpty else { return nil }
        let media = mediaURLs.map { url in
            SocialPostMediaReference(
                kind: isVideoURL(url) ? .video : .photo,
                url: url,
                thumbnailURL: nil,
                width: nil,
                height: nil
            )
        }
        return TumblrPostMedia(
            postID: postID,
            author: author,
            authorAvatarURL: nil,
            title: title,
            text: text,
            postedAt: postedAt,
            sourceURL: fallbackURL,
            media: deduplicate(media)
        )
    }

    // MARK: HTML/media extraction

    private static func extractMediaURLs(from html: String) -> [URL] {
        var urls: [URL] = []

        // Reading media-bearing tags first preserves the visual order of a
        // normal Tumblr post and avoids collecting every srcset resolution.
        appendTagMedia(from: html, tag: "img", to: &urls)
        appendTagMedia(from: html, tag: "video", to: &urls)
        appendTagMedia(from: html, tag: "source", to: &urls)

        // Tumblr frequently serializes posts into escaped JSON rather than
        // DOM tags. Also scan that stream when tags were present: a carousel
        // can expose only its first image in the DOM while keeping the rest in
        // the serialized post payload.
        let pattern = #"https?://[^\s\"'<>\\]+"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                guard let range = Range(match.range, in: html) else { continue }
                let raw = String(html[range]).trimmingCharacters(in: CharacterSet(charactersIn: ",.;)]}"))
                guard let url = URL(string: raw), isMediaURL(url) else { continue }
                append(url, to: &urls)
            }
        }
        return urls
    }

    private static func appendTagMedia(from html: String, tag: String, to urls: inout [URL]) {
        let pattern = #"<\#(tag)\b[^>]*>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return }
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range, in: html) else { continue }
            let tagText = String(html[range])
            let candidates = [
                attribute("src", in: tagText),
                attribute("data-src", in: tagText),
                attribute("data-original", in: tagText),
                bestSrcsetURL(in: tagText)
            ].compactMap { $0 }.compactMap(URL.init(string:))
            for url in candidates where isMediaURL(url) {
                append(url, to: &urls)
                break
            }
        }
    }

    private static func bestSrcsetURL(in tag: String) -> String? {
        guard let value = attribute("srcset", in: tag) else { return nil }
        // srcset is ordered from the smallest to largest candidate on Tumblr;
        // choose the last URL and import one copy of the post media.
        return value.split(separator: ",")
            .compactMap { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).first }
            .last
            .map(String.init)
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        let pattern = #"\b\#(escaped)\s*=\s*[\"']([^\"']+)[\"']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)),
              let range = Range(match.range(at: 1), in: tag) else { return nil }
        return String(tag[range])
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "\\/", with: "/")
    }

    private static func isMediaURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let isTumblrMediaHost = host == "media.tumblr.com"
            || host == "static.tumblr.com"
            || host == "va.media.tumblr.com"
            || host == "vtt.tumblr.com"
            || host.hasSuffix(".media.tumblr.com")
            || host.hasSuffix(".tumblr.com") && host != "www.tumblr.com"
        guard isTumblrMediaHost else { return false }
        let extensionName = url.pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "gif", "webp", "heic", "mp4", "m4v", "mov", "webm"].contains(extensionName)
    }

    private static func isVideoURL(_ url: URL) -> Bool {
        ["mp4", "m4v", "mov", "webm"].contains(url.pathExtension.lowercased())
    }

    private static func append(_ url: URL, to urls: inout [URL]) {
        guard !urls.contains(url) else { return }
        urls.append(url)
    }

    private static func deduplicate(_ media: [SocialPostMediaReference]) -> [SocialPostMediaReference] {
        var seen = Set<String>()
        return media.filter { seen.insert($0.url.absoluteString).inserted }
    }

    // MARK: Text/metadata extraction

    private static func firstMetadata(in html: String, keys: [String]) -> String? {
        for key in keys {
            let escaped = NSRegularExpression.escapedPattern(for: key)
            let patterns = [
                #"<meta[^>]+(?:property|name)=[\"']\#(escaped)[\"'][^>]+content=[\"']([^\"']*)[\"']"#,
                #"<meta[^>]+content=[\"']([^\"']*)[\"'][^>]+(?:property|name)=[\"']\#(escaped)[\"']"#
            ]
            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                      let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)) else { continue }
                let capture = pattern == patterns[0] ? 1 : 1
                if let range = Range(match.range(at: capture), in: html) {
                    let value = decodeEntities(String(html[range]))
                    if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return value }
                }
            }
        }
        return nil
    }

    private static func extractTitle(from html: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: #"<title[^>]*>(.*?)</title>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ), let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html) else { return nil }
        return plainText(String(html[range]))
    }

    private static func extractBodyText(from html: String) -> String {
        let patterns = [
            #"<p\b[^>]*>(.*?)</p>"#,
            #"<blockquote\b[^>]*>(.*?)</blockquote>"#
        ]
        var pieces: [String] = []
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { continue }
            for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                guard let range = Range(match.range(at: 1), in: html) else { continue }
                let value = plainText(String(html[range]))
                if !value.isEmpty && !pieces.contains(value) { pieces.append(value) }
            }
        }
        return pieces.joined(separator: "\n\n")
    }

    private static func plainText(_ value: String) -> String {
        let stripped = value.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        return decodeEntities(stripped)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func joinText(_ values: [String]) -> String {
        var result: [String] = []
        for value in values.map(plainText) where !value.isEmpty && !result.contains(value) {
            result.append(value)
        }
        return result.joined(separator: "\n\n")
    }

    private static func decodeEntities(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    private static func normalize(_ html: String) -> String {
        html
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u002F", with: "/")
            .replacingOccurrences(of: "\\u0026", with: "&")
            .replacingOccurrences(of: "\\u003C", with: "<")
            .replacingOccurrences(of: "\\u003E", with: ">")
            .replacingOccurrences(of: "\\u0022", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    // MARK: URL metadata

    private static func authorFromURL(_ url: URL) -> String? {
        let host = (url.host ?? "").lowercased()
        if host.hasSuffix(".tumblr.com"), !host.hasPrefix("www.") {
            return String(host.dropLast(".tumblr.com".count))
        }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let first = parts.first,
              !["post", "posts", "search", "tagged", "dashboard", "share"].contains(first.lowercased()) else { return nil }
        return first
    }

    private static func postID(from url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        if let index = parts.firstIndex(where: { $0.caseInsensitiveCompare("post") == .orderedSame }),
           parts.indices.contains(index + 1), !parts[index + 1].isEmpty {
            return parts[index + 1]
        }
        if let numeric = parts.first(where: { $0.count >= 4 && $0.allSatisfy(\.isNumber) }) {
            return numeric
        }
        return nil
    }

    private static func parseDate(_ value: String) -> Date? {
        ISO8601DateFormatter().date(from: value)
            ?? DateFormatter.tumblrDate.date(from: value)
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: configuration)
    }()
}

private extension DateFormatter {
    static let tumblrDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
        return formatter
    }()
}
