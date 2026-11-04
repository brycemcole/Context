import Foundation
import SwiftUI
import AVKit
import WebKit
import AuthenticationServices
import Security

struct TumblrPostSection: Equatable {
    let author: String?
    let postURL: URL?
    let text: String
    let media: [SocialPostMediaReference]
}

struct TumblrPostMedia: Equatable {
    let postID: String
    let author: String
    let authorAvatarURL: URL?
    let title: String
    let text: String
    let postedAt: Date?
    let sourceURL: URL
    let media: [SocialPostMediaReference]
    var sections: [TumblrPostSection] = []
    var originalAuthor: String? = nil
    var originalPostURL: URL? = nil
    var isReblog: Bool? = nil
    var tags: [String] = []
    var noteCount: Int? = nil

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
        if let post = await TumblrAPIConnection.loadPost(url) { return post }
        if await TumblrWebSession.hasCookies(),
           let post = await TumblrWebSession.loadPost(url) {
            return post
        }
        if let (html, resolvedURL) = await fetchPage(for: url),
           !isLoginWall(html: html, url: resolvedURL),
           let post = parseHTML(html, fallbackURL: url) {
            return post
        }
        guard let authenticated = await SocialResolver.fetchPage(for: url),
              !isLoginWall(html: authenticated, url: url),
              let post = parseHTML(authenticated, fallbackURL: url) else { return nil }
        return post
    }

    /// Why Tumblr is not handing over a post. A login wall is the one definite
    /// answer; a private or deleted blog simply returns nothing.
    static func unavailabilityReason(for url: URL) async -> String? {
        guard isTumblrURL(url), !Task.isCancelled else { return nil }
        guard let (html, resolvedURL) = await fetchPage(for: url),
              isLoginWall(html: html, url: resolvedURL) else { return nil }
        return "requires a Tumblr login. Sign in under Settings → Tumblr, then try again."
    }

    /// Tumblr sends logged-out visitors of a sensitive blog to its login page.
    /// Archiving that page would store the login screen's own text as if it were
    /// the post, so it is treated as a miss and retried through the resolver.
    static func isLoginWall(html: String, url: URL) -> Bool {
        // Only the first path component counts. Tumblr's wall is always
        // `/login`, `/register`, or `/login_required/<blog>`, while a post's own
        // slug is free to contain the word "login".
        let host = (url.host ?? "").lowercased()
        let firstComponent = url.path.split(separator: "/").first.map { $0.lowercased() }
        if host.hasSuffix("tumblr.com"),
           let firstComponent,
           ["login", "register", "login_required"].contains(firstComponent) {
            return true
        }
        let lowered = html.lowercased()
        return lowered.contains("you’ll need to be on tumblr to see this particular blog")
            || lowered.contains("you'll need to be on tumblr to see this particular blog")
            || lowered.contains("you&#39;ll need to be on tumblr to see this particular blog")
            || lowered.contains("login_required")
            || lowered.contains("id=\"login_form\"")
            || lowered.contains("name=\"login_form\"")
    }

    private static func fetchPage(for url: URL) async -> (html: String, url: URL)? {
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
        return (html, http.url ?? url)
    }

    static func parseHTML(_ html: String, fallbackURL: URL) -> TumblrPostMedia? {
        let normalized = normalize(html)
        let mediaURLs = extractMediaURLs(from: html, postID: postID(from: fallbackURL))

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

    static func parseAPIResponse(_ data: Data, sourceURL: URL) -> TumblrPostMedia? {
        guard let id = postID(from: sourceURL),
              let json = try? JSONSerialization.jsonObject(with: data),
              let post = findPost(in: json, id: id) else { return nil }
        return parseStructuredPost(post, sourceURL: sourceURL, fallbackBlog: authorFromURL(sourceURL) ?? "Tumblr")
    }

    private static func parseStructuredPost(_ post: [String: Any], sourceURL: URL, fallbackBlog: String) -> TumblrPostMedia? {
        guard let id = post["id_string"] as? String ?? (post["id"] as? NSNumber)?.stringValue,
              !id.isEmpty, id.allSatisfy(\.isNumber) else { return nil }
        let author = post["blog_name"] as? String ?? (post["blog"] as? [String: Any])?["name"] as? String ?? fallbackBlog
        let trail = post["trail"] as? [[String: Any]] ?? []
        let reblog = !trail.isEmpty || post["reblogged_from_name"] != nil || post["reblogged_root_name"] != nil || post["parent_post_url"] != nil
        var sections: [TumblrPostSection] = []
        for item in trail {
            let name = (item["blog"] as? [String: Any])?["name"] as? String ?? item["broken_blog_name"] as? String
            let originalID = ((item["post"] as? [String: Any])?["id"] as? NSNumber)?.stringValue
                ?? (item["post"] as? [String: Any])?["id"] as? String
            let url = name.flatMap { blog in originalID.flatMap { URL(string: "https://www.tumblr.com/\(blog)/\($0)") } }
            sections.append(parseSection(item["content"], author: name, postURL: url))
        }
        sections.append(parseSection(post["content"], author: author, postURL: sourceURL))
        let media = deduplicate(sections.flatMap(\.media))
        guard !media.isEmpty else { return nil }
        let text = sections.filter { !$0.text.isEmpty }.map { section in
            section.author.map { "@\($0)\n\(section.text)" } ?? section.text
        }.joined(separator: "\n\n")
        var result = TumblrPostMedia(postID: id, author: author, authorAvatarURL: nil, title: "", text: text,
            postedAt: (post["timestamp"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) },
            sourceURL: sourceURL, media: media)
        result.sections = sections
        result.originalAuthor = trail.first.flatMap { ($0["blog"] as? [String: Any])?["name"] as? String ?? $0["broken_blog_name"] as? String }
            ?? post["reblogged_root_name"] as? String ?? (!reblog ? author : nil)
        result.originalPostURL = sections.first?.postURL
        result.isReblog = reblog
        result.tags = post["tags"] as? [String] ?? []
        result.noteCount = (post["note_count"] as? NSNumber)?.intValue
        return result
    }

    private static func parseSection(_ blocks: Any?, author: String?, postURL: URL?) -> TumblrPostSection {
        let blocks = blocks as? [[String: Any]] ?? []
        let text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n\n")
        var media: [SocialPostMediaReference] = []
        for block in blocks {
            var urls: [URL] = []
            appendStructuredMedia(from: block, to: &urls)
            let poster = (block["poster"] as? [[String: Any]])?.compactMap { ($0["url"] as? String).flatMap(URL.init(string:)) }.first
            media.append(contentsOf: urls.map { SocialPostMediaReference(kind: isVideoURL($0) ? .video : .photo,
                url: $0, thumbnailURL: isVideoURL($0) ? poster : nil, width: nil, height: nil) })
        }
        return TumblrPostSection(author: author, postURL: postURL, text: text, media: media)
    }

    static func parseGalleryPage(_ data: Data, blog: String) -> (posts: [TumblrPostMedia], count: Int, oldestTimestamp: Int?)? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let response = root["response"] as? [String: Any],
              let rawPosts = response["posts"] as? [[String: Any]] else { return nil }
        let posts = rawPosts.compactMap { post -> TumblrPostMedia? in
            guard let id = post["id_string"] as? String ?? (post["id"] as? NSNumber)?.stringValue,
                  id.allSatisfy(\.isNumber),
                  let sourceURL = URL(string: "https://www.tumblr.com/\(blog)/\(id)") else { return nil }
            return parseStructuredPost(post, sourceURL: sourceURL, fallbackBlog: blog)
        }
        let oldestTimestamp = rawPosts.compactMap { ($0["timestamp"] as? NSNumber)?.intValue }.min()
        return (posts, rawPosts.count, oldestTimestamp)
    }

    static func apiPostAddress(_ url: URL) -> (blog: String, id: String)? {
        guard isTumblrURL(url), let id = postID(from: url), let host = url.host?.lowercased() else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        let blog: String?
        if ["tumblr.com", "www.tumblr.com", "m.tumblr.com"].contains(host) {
            if parts.count > 2, parts[0] == "blog", parts[1] == "view" { blog = parts[2] }
            else { blog = parts.first }
        } else {
            blog = host.hasSuffix(".tumblr.com") ? String(host.dropLast(".tumblr.com".count)) : nil
        }
        guard let blog, !blog.isEmpty, !["post", "blog", "share"].contains(blog.lowercased()) else { return nil }
        return (blog, id)
    }

    // MARK: HTML/media extraction

    private static func extractMediaURLs(from html: String, postID: String?) -> [URL] {
        if let postID, let urls = structuredPostMedia(in: html, postID: postID) {
            return urls
        }

        let html = normalize(html)
        let pattern = #"<article\b[^>]*>.*?</article\s*>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let articles = regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { match -> String? in
            guard let range = Range(match.range, in: html) else { return nil }
            return String(html[range])
        }
        let matching = postID.flatMap { id in
            articles.first { article in
                guard let end = article.firstIndex(of: ">") else { return false }
                let opening = String(article[...end])
                return ["data-post-id", "data-id", "id"].contains { attribute($0, in: opening) == id }
            }
        }
        let singleArticle = articles.count == 1 ? articles.first : nil
        if matching == nil, let singleArticle, let postID,
           let end = singleArticle.firstIndex(of: ">") {
            let opening = String(singleArticle[...end])
            if let articleID = attribute("data-post-id", in: opening), articleID != postID { return [] }
        }
        guard let article = matching ?? singleArticle else { return [] }
        let tagPattern = #"<(?:img|video|source)\b[^>]*>"#
        guard let tags = try? NSRegularExpression(pattern: tagPattern, options: [.caseInsensitive]) else { return [] }
        var urls: [URL] = []
        for match in tags.matches(in: article, range: NSRange(article.startIndex..., in: article)) {
            guard let range = Range(match.range, in: article) else { continue }
            let tag = String(article[range])
            let candidates = [bestSrcsetURL(in: tag), attribute("data-original", in: tag), attribute("data-src", in: tag), attribute("src", in: tag)]
            if let url = candidates.compactMap({ $0 }).compactMap(URL.init(string:)).first(where: isMediaURL) {
                append(url, to: &urls)
            }
        }
        return urls
    }

    private static func structuredPostMedia(in html: String, postID: String) -> [URL]? {
        let pattern = #"<script\b[^>]*>(.*?)</script\s*>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return nil }
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range(at: 1), in: html) else { continue }
            var script = String(html[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !script.hasPrefix("{"), let equals = script.firstIndex(of: "=") {
                script = String(script[script.index(after: equals)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if script.hasSuffix(";") { script.removeLast() }
            }
            guard let data = script.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data),
                  let post = findPost(in: json, id: postID) else { continue }
            var urls: [URL] = []
            for key in ["trail", "content"] {
                if let blocks = post[key] { appendStructuredMedia(from: blocks, to: &urls) }
            }
            if !urls.isEmpty { return urls }
        }
        return nil
    }

    private static func findPost(in value: Any, id: String) -> [String: Any]? {
        if let object = value as? [String: Any] {
            let identifier = object["id_string"] as? String ?? (object["id"] as? NSNumber)?.stringValue ?? object["id"] as? String
            if identifier == id, object["content"] is [Any] || object["trail"] is [Any] { return object }
            for child in object.values {
                if let post = findPost(in: child, id: id) { return post }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let post = findPost(in: child, id: id) { return post }
            }
        }
        return nil
    }

    private static func appendStructuredMedia(from value: Any, to urls: inout [URL]) {
        if let array = value as? [Any] {
            for item in array { appendStructuredMedia(from: item, to: &urls) }
        } else if let object = value as? [String: Any] {
            if let type = object["type"] as? String, ["image", "video"].contains(type) {
                if type == "video", let raw = object["url"] as? String, let url = URL(string: raw), isMediaURL(url), isVideoURL(url) {
                    append(url, to: &urls)
                } else if type == "video", let media = object["media"] as? [String: Any],
                          let raw = media["url"] as? String, let url = URL(string: raw), isMediaURL(url), isVideoURL(url) {
                    append(url, to: &urls)
                } else if type == "image", let variants = object["media"] as? [[String: Any]] {
                    let ranked = variants.sorted { (($0["width"] as? Int) ?? 0) > (($1["width"] as? Int) ?? 0) }
                    if let url = ranked.compactMap({ ($0["url"] as? String).flatMap(URL.init(string:)) }).first(where: isMediaURL) {
                        append(url, to: &urls)
                    }
                }
            } else if let content = object["content"] {
                appendStructuredMedia(from: content, to: &urls)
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
        let pattern = #"(?<![\w-])\#(escaped)\s*=\s*[\"']([^\"']+)[\"']"#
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


@MainActor
final class TumblrWebSession: NSObject, ObservableObject, WKNavigationDelegate {
    static let dataStore = WKWebsiteDataStore(forIdentifier: UUID(uuidString: "85F9DAD6-4A27-416A-A195-17F1CE6A1530")!)
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    let webView: WKWebView

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Self.dataStore
        configuration.userContentController.addUserScript(WKUserScript(source: Self.captureScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    func openLogin() {
        webView.load(URLRequest(url: URL(string: "https://www.tumblr.com/login")!))
    }

    static func hasCookies() async -> Bool {
        await dataStore.httpCookieStore.allCookies().contains {
            let domain = $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return (domain == "tumblr.com" || domain.hasSuffix(".tumblr.com"))
                && ($0.expiresDate.map { $0 > Date() } ?? true)
        }
    }

    static func signOut() async {
        await dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    static func loadPost(_ url: URL) async -> TumblrPostMedia? {
        let session = TumblrWebSession()
        session.webView.load(URLRequest(url: url))
        defer { session.webView.stopLoading() }
        for _ in 0..<40 {
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return nil }
            guard !Task.isCancelled, session.error == nil else { return nil }
            guard let currentURL = session.webView.url,
                  TumblrMediaService.isTumblrURL(currentURL),
                  let html = try? await session.webView.evaluateJavaScript("document.documentElement.outerHTML + (window.__contextTumblrResponses || []).map(x => '<script type=\"application/json\">' + x + '</script>').join('')") as? String,
                  !TumblrMediaService.isLoginWall(html: html, url: currentURL),
                  let post = TumblrMediaService.parseHTML(html, fallbackURL: url) else { continue }
            if !post.media.isEmpty { return post }
        }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        error = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { isLoading = false }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error) }

    private func fail(_ failure: Error) {
        guard (failure as NSError).code != NSURLErrorCancelled else { return }
        isLoading = false
        error = "Tumblr couldn’t be loaded. Check your connection and try again."
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, ["https", "about"].contains(url.scheme?.lowercased() ?? "") else { return .cancel }
        if action.targetFrame == nil {
            webView.load(action.request)
            return .cancel
        }
        return .allow
    }

    private static let captureScript = #"""
    (() => {
        const host = location.hostname.toLowerCase();
        if (host !== 'tumblr.com' && !host.endsWith('.tumblr.com')) return;
        const id = location.pathname.split('/').find(x => /^\d{4,}$/.test(x));
        if (!id) return;
        const responses = window.__contextTumblrResponses = [];
        const record = (url, text) => {
            try {
                const host = new URL(url, location.href).hostname.toLowerCase();
                if ((host === 'tumblr.com' || host.endsWith('.tumblr.com')) &&
                    text.length < 2000000 && text.includes(id) && responses.length < 10) responses.push(text);
            } catch (_) {}
        };
        const originalFetch = window.fetch;
        window.fetch = function(...args) {
            return originalFetch.apply(this, args).then(response => {
                const url = response.url;
                if (response.headers.get('content-type')?.includes('json'))
                    response.clone().text().then(text => record(url, text)).catch(() => {});
                return response;
            });
        };
        const open = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function(...args) {
            this.addEventListener('load', () => {
                if ((!this.responseType || this.responseType === 'text') &&
                    this.getResponseHeader('content-type')?.includes('json')) record(this.responseURL, this.responseText);
            });
            return open.apply(this, args);
        };
    })();
    """#
}

struct TumblrLoginView: View {
    @StateObject private var session = TumblrWebSession()
    @State private var confirmSignOut = false

    var body: some View {
        VStack(spacing: 0) {
            if session.isLoading { ProgressView().frame(maxWidth: .infinity) }
            if let error = session.error {
                Text(error).font(.footnote).foregroundStyle(.secondary).padding()
            }
            TumblrSessionWebView(webView: session.webView)
        }
        .navigationTitle("Tumblr")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button { session.webView.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!session.webView.canGoBack)
                Spacer()
                Button { session.webView.reload() } label: { Image(systemName: "arrow.clockwise") }
                Spacer()
                Button("Sign Out", role: .destructive) { confirmSignOut = true }
            }
        }
        .confirmationDialog("Sign out of Tumblr on this device?", isPresented: $confirmSignOut) {
            Button("Sign Out", role: .destructive) {
                session.webView.stopLoading()
                Task { await TumblrWebSession.signOut(); session.openLogin() }
            }
        }
        .onAppear { if session.webView.url == nil { session.openLogin() } }
    }
}

private struct TumblrSessionWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

private struct TumblrAPICredentials: Codable {
    var clientID: String
    var clientSecret: String
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
}

@MainActor
final class TumblrAPIConnection: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    private static let callbackURL = "https://context-tumblr-auth.bryce-e19.workers.dev/callback"
    private static let keychainService = "com.bryce.vault.tumblr-api"
    private static let keychainAccount = "oauth"
    private var authenticationSession: ASWebAuthenticationSession?
    private static var refreshTask: Task<TumblrAPICredentials?, Never>?
    @Published private(set) var isConnecting = false
    @Published private(set) var message: String?
    @Published private(set) var connected = TumblrAPIConnection.readCredentials() != nil

    func connect(clientID: String, clientSecret: String) {
        let clientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty, !clientSecret.isEmpty else {
            message = "Enter the Tumblr consumer key and secret."
            return
        }
        let state = UUID().uuidString + UUID().uuidString
        var components = URLComponents(string: "https://www.tumblr.com/oauth2/authorize")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "basic offline_access"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "redirect_uri", value: Self.callbackURL)
        ]
        guard let url = components.url else { return }
        isConnecting = true
        message = nil
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "contextvault") { [weak self] callback, error in
            Task { @MainActor in
                guard let self else { return }
                defer { self.isConnecting = false; self.authenticationSession = nil }
                guard let callback, error == nil,
                      callback.scheme == "contextvault", callback.host == "tumblr-auth",
                      let values = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems,
                      values.first(where: { $0.name == "state" })?.value == state,
                      let code = values.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
                    self.message = "Tumblr sign-in was cancelled or could not be verified."
                    return
                }
                do {
                    let token = try await Self.exchange([
                        "grant_type": "authorization_code", "code": code,
                        "client_id": clientID, "client_secret": clientSecret, "redirect_uri": Self.callbackURL
                    ])
                    let credentials = TumblrAPICredentials(clientID: clientID, clientSecret: clientSecret,
                        accessToken: token.accessToken, refreshToken: token.refreshToken,
                        expiresAt: Date().addingTimeInterval(token.expiresIn))
                    try Self.saveCredentials(credentials)
                    self.connected = true
                    self.message = "Connected to Tumblr."
                } catch {
                    self.message = "Tumblr couldn’t complete authorization. Check the app credentials and callback URL."
                }
            }
        }
        session.presentationContextProvider = self
        authenticationSession = session
        if !session.start() {
            isConnecting = false
            authenticationSession = nil
            message = "Couldn’t open the sign-in browser."
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }

    func disconnect() {
        SecItemDelete(Self.keychainQuery as CFDictionary)
        connected = false
        message = "Tumblr connection removed from this device."
    }

    private struct TokenResponse: Decodable {
        let accessToken: String
        let refreshToken: String
        let expiresIn: TimeInterval
        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token", refreshToken = "refresh_token", expiresIn = "expires_in"
        }
    }

    private static func exchange(_ parameters: [String: String]) async throws -> TokenResponse {
        var form = URLComponents()
        form.queryItems = parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: URL(string: "https://api.tumblr.com/v2/oauth2/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else { throw URLError(.userAuthenticationRequired) }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    static func loadPost(_ url: URL) async -> TumblrPostMedia? {
        guard let address = TumblrMediaService.apiPostAddress(url), let credentials = await validCredentials() else { return nil }
        do {
            var components = URLComponents()
            components.scheme = "https"
            components.host = "api.tumblr.com"
            components.path = "/v2/blog/\(address.blog)/posts"
            components.queryItems = [URLQueryItem(name: "id", value: address.id), URLQueryItem(name: "npf", value: "true"), URLQueryItem(name: "api_key", value: credentials.clientID)]
            guard let apiURL = components.url else { return nil }
            var request = URLRequest(url: apiURL)
            request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else { return nil }
            return TumblrMediaService.parseAPIResponse(data, sourceURL: url)
        } catch { return nil }
    }

    static func loadGallery(blog: String, before: Int?) async throws -> (posts: [TumblrPostMedia], count: Int, oldestTimestamp: Int?) {
        guard let credentials = await validCredentials() else { throw TumblrGalleryError.notConnected }
        let trimmed = blog.trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
        guard !trimmed.isEmpty, trimmed.count <= 64,
              trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { throw TumblrGalleryError.invalidBlog }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.tumblr.com"
        components.path = "/v2/blog/\(trimmed)/posts"
        components.queryItems = galleryQueryItems(clientID: credentials.clientID, before: before)
        guard let url = components.url else { throw TumblrGalleryError.invalidBlog }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let page = TumblrMediaService.parseGalleryPage(data, blog: trimmed) else { throw TumblrGalleryError.unavailable }
        return page
    }

    static func galleryQueryItems(clientID: String, before: Int?) -> [URLQueryItem] {
        var items = [URLQueryItem(name: "limit", value: "20"), URLQueryItem(name: "reblog_info", value: "true"),
                     URLQueryItem(name: "npf", value: "true"), URLQueryItem(name: "api_key", value: clientID)]
        if let before { items.append(URLQueryItem(name: "before", value: String(before))) }
        return items
    }

    private static func validCredentials() async -> TumblrAPICredentials? {
        guard let credentials = readCredentials() else { return nil }
        if credentials.expiresAt > Date().addingTimeInterval(60) { return credentials }
        if let refreshTask { return await refreshTask.value }
        let task = Task { @MainActor in
            do {
                let token = try await exchange(["grant_type": "refresh_token", "refresh_token": credentials.refreshToken,
                                                "client_id": credentials.clientID, "client_secret": credentials.clientSecret])
                guard readCredentials()?.refreshToken == credentials.refreshToken else { return nil as TumblrAPICredentials? }
                var updated = credentials
                updated.accessToken = token.accessToken
                updated.refreshToken = token.refreshToken
                updated.expiresAt = Date().addingTimeInterval(token.expiresIn)
                try saveCredentials(updated)
                return updated
            } catch { return nil }
        }
        refreshTask = task
        let result = await task.value
        refreshTask = nil
        return result
    }

    private static var keychainQuery: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: keychainService, kSecAttrAccount: keychainAccount]
    }
    private static func readCredentials() -> TumblrAPICredentials? {
        var query = keychainQuery
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(TumblrAPICredentials.self, from: data)
    }
    private static func saveCredentials(_ credentials: TumblrAPICredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        let status = SecItemUpdate(keychainQuery as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = keychainQuery
            item[kSecValueData] = data
            item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(added)) }
        } else if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}

struct TumblrAPIConnectView: View {
    @StateObject private var connection = TumblrAPIConnection()
    @State private var clientID = ""
    @State private var clientSecret = ""

    var body: some View {
        Form {
            Section {
                Link("Register a Tumblr App", destination: URL(string: "https://www.tumblr.com/oauth/apps")!)
                LabeledContent("OAuth2 Redirect URL", value: "https://context-tumblr-auth.bryce-e19.workers.dev/callback")
                    .textSelection(.enabled)
            } footer: {
                Text("Register an app on Tumblr, then add this redirect URL in its OAuth2 settings. Enter its consumer key and secret below.")
            }
            Section {
                TextField("Consumer key", text: $clientID)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Consumer secret", text: $clientSecret)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Connect with Safari") { connection.connect(clientID: clientID, clientSecret: clientSecret) }
                    .disabled(connection.isConnecting || clientID.isEmpty || clientSecret.isEmpty)
                if connection.isConnecting { ProgressView() }
                if connection.connected { Button("Disconnect", role: .destructive) { connection.disconnect() } }
                if let message = connection.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
            } footer: {
                Text("Safari handles sign-in, including Google. Tumblr app credentials and your access token are stored in this device’s Keychain.")
            }
        }
        .navigationTitle("Connect Tumblr")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: connection.connected) { _, connected in
            if connected { clientID = ""; clientSecret = "" }
        }
    }
}


enum TumblrGalleryError: LocalizedError {
    case notConnected, invalidBlog, unavailable
    var errorDescription: String? {
        switch self {
        case .notConnected: "Connect Tumblr in Settings to load this gallery."
        case .invalidBlog: "This Tumblr username is invalid."
        case .unavailable: "Tumblr couldn’t load this blog. It may be restricted or unavailable."
        }
    }
}

private struct TumblrGalleryItem: Identifiable, Hashable {
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    let post: TumblrPostMedia
    let media: SocialPostMediaReference
    var id: String { post.postID + ":" + media.url.absoluteString }
}

struct TumblrGalleryView: View {
    @ObservedObject var model: VaultViewModel
    let blog: String
    @State private var posts: [TumblrPostMedia] = []
    @State private var beforeTimestamp: Int?
    @State private var dateFilter: Date?
    @State private var dateChoice = Date()
    @State private var showDatePicker = false
    @State private var generation = UUID()
    @State private var hasMore = true
    @State private var loading = false
    @State private var error: String?
    @State private var filter = "All"
    @State private var oldestFirst = false
    @AppStorage("tumblr.originalPostsOnly") private var originalsOnly = false
    @State private var selected: TumblrGalleryItem?
    @AppStorage("storage.gridColumnCount") private var columnCount = 3

    private var items: [TumblrGalleryItem] {
        let ordered = oldestFirst ? Array(posts.reversed()) : posts
        var result: [TumblrGalleryItem] = []
        for post in ordered {
            if originalsOnly && post.isReblog != false { continue }
            for media in post.media {
                if filter == "Photos" && media.kind != .photo { continue }
                if filter == "Videos" && media.kind == .photo { continue }
                result.append(TumblrGalleryItem(post: post, media: media))
            }
        }
        return result
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                Picker("Media", selection: $filter) {
                    Text("All").tag("All"); Text("Photos").tag("Photos"); Text("Videos").tag("Videos")
                }.pickerStyle(.segmented).padding(.horizontal)
                if let error {
                    ContentUnavailableView("Gallery Unavailable", systemImage: "exclamationmark.triangle", description: Text(error))
                    Button("Try Again") { Task { await loadMore() } }
                } else if posts.isEmpty && !loading && !hasMore {
                    ContentUnavailableView("No Media", systemImage: "photo.on.rectangle", description: Text("No photos or videos were found in this blog’s accessible posts."))
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: max(2, min(columnCount, 4))), spacing: 3) {
                    ForEach(items) { item in
                        Button { selected = item } label: {
                            GeometryReader { geometry in
                                ZStack(alignment: .bottomTrailing) {
                                    if let imageURL = item.media.kind == .photo ? item.media.url : item.media.thumbnailURL {
                                        AsyncImage(url: imageURL) { image in image.resizable().scaledToFill() }
                                            placeholder: { Color.secondary.opacity(0.12) }
                                    } else {
                                        Color.secondary.opacity(0.12)
                                        Image(systemName: "play.rectangle.fill").font(.title).foregroundStyle(.secondary)
                                    }
                                    if item.media.kind != .photo { Image(systemName: "play.fill").foregroundStyle(.white).shadow(radius: 3).padding(8) }
                                }.frame(width: geometry.size.width, height: geometry.size.width).clipped()
                            }.aspectRatio(1, contentMode: .fit).contentShape(Rectangle()).clipped()
                        }.buttonStyle(.plain)
                            .accessibilityLabel(item.media.kind == .photo ? "Photo" : "Video")
                            .accessibilityIdentifier("tumblr.media.\(item.post.postID).\(item.media.url.lastPathComponent)")
                    }
                }
                if let dateFilter {
                    HStack {
                        Text("Posts on or before \(dateFilter.formatted(date: .abbreviated, time: .omitted))").font(.footnote).foregroundStyle(.secondary)
                        Button("Clear") { resetDate(nil) }
                    }.padding(.horizontal)
                }
                if loading { ProgressView().padding() }
                else if hasMore && error == nil {
                    Button("Load More") { Task { await loadMore() } }.padding()
                        .onAppear { Task { await loadMore() } }
                }
            }.padding(.vertical, 8)
        }
        .navigationTitle("@\(blog)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Menu {
                Picker("Order", selection: $oldestFirst) { Text("Newest First").tag(false); Text("Oldest Loaded First").tag(true) }
                Button("Jump to Date", systemImage: "calendar") { showDatePicker = true }
                Toggle("Original Posts Only", isOn: $originalsOnly)
                Picker("Columns", selection: $columnCount) { ForEach(2...4, id: \.self) { Text("\($0)").tag($0) } }
            } label: { Image(systemName: "line.3.horizontal.decrease.circle") }
            .accessibilityLabel("Gallery options")
        }
        .sheet(isPresented: $showDatePicker) {
            NavigationStack {
                DatePicker("Show posts on or before", selection: $dateChoice, in: ...Date(), displayedComponents: .date)
                    .datePickerStyle(.graphical).padding()
                    .navigationTitle("Jump to Date")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showDatePicker = false } }
                        ToolbarItem(placement: .confirmationAction) { Button("Show") { resetDate(dateChoice); showDatePicker = false } }
                    }
            }.presentationDetents([.medium, .large])
        }
        .task { if posts.isEmpty { await loadMore() } }
        .navigationDestination(item: $selected) { item in TumblrGalleryPostView(model: model, item: item) }
    }

    private func resetDate(_ date: Date?) {
        generation = UUID()
        posts = []
        dateFilter = date
        beforeTimestamp = date.flatMap { Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: $0)) }.map { Int($0.timeIntervalSince1970) }
        hasMore = true
        loading = false
        error = nil
        Task { await loadMore() }
    }

    private func loadMore() async {
        guard !loading, hasMore else { return }
        let currentGeneration = generation
        loading = true
        defer { if generation == currentGeneration { loading = false } }
        do {
#if DEBUG
            if ProcessInfo.processInfo.environment["UI_TEST_TUMBLR_GALLERY"] == "1" {
                let fixture = #"{"response":{"posts":[{"id_string":"100001","timestamp":1000,"blog_name":"socialfixture","trail":[{"blog":{"name":"originalartist"},"post":{"id":"100000"},"content":[{"type":"text","text":"Original artist caption"},{"type":"image","media":[{"url":"https://64.media.tumblr.com/fixture.jpg","width":600}]}]}],"content":[{"type":"text","text":"Reblog comment"},{"type":"video","url":"https://va.media.tumblr.com/fixture.mp4"}]},{"id_string":"100002","timestamp":900,"trail":[],"content":[{"type":"text","text":"Second unique post"},{"type":"image","media":[{"url":"https://64.media.tumblr.com/second.jpg","width":600}]}]}]}}"#
                if let page = TumblrMediaService.parseGalleryPage(Data(fixture.utf8), blog: blog) {
                    posts = page.posts
                    hasMore = false
                    error = nil
                    return
                }
            }
#endif
            let page = try await TumblrAPIConnection.loadGallery(blog: blog, before: beforeTimestamp)
            guard !Task.isCancelled, generation == currentGeneration else { return }
            let existing = Set(posts.map(\.postID))
            posts.append(contentsOf: page.posts.filter { !existing.contains($0.postID) })
            if page.count == 20, let oldest = page.oldestTimestamp,
               beforeTimestamp.map({ oldest < $0 }) ?? true {
                beforeTimestamp = oldest
                hasMore = true
            } else {
                hasMore = false
                if page.count == 20 { error = "Tumblr didn’t provide a usable date for the next page." }
            }
            if hasMore || page.count < 20 { error = nil }
        } catch { if generation == currentGeneration { self.error = error.localizedDescription } }
    }
}

private struct TumblrGalleryPostView: View {
    @ObservedObject var model: VaultViewModel
    let item: TumblrGalleryItem
    @State private var saving = false
    @State private var saved = false
    @State private var failed = false
    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("@\(item.post.author)").font(.headline)
                    Spacer()
                    if let date = item.post.postedAt { Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary) }
                }
                if item.post.isReblog == true {
                    if let original = item.post.originalAuthor {
                        NavigationLink("Originally posted by @\(original)") { TumblrGalleryView(model: model, blog: original) }
                            .font(.subheadline)
                    } else { Text("Reblog · original author unavailable").font(.subheadline).foregroundStyle(.secondary) }
                }
                ForEach(Array(item.post.sections.enumerated()), id: \.offset) { _, section in
                    VStack(alignment: .leading, spacing: 10) {
                        if item.post.sections.count > 1, let author = section.author {
                            Text("@\(author)").font(.subheadline.weight(.semibold))
                        }
                        if !section.text.isEmpty { Text(section.text).textSelection(.enabled) }
                        ForEach(Array(section.media.enumerated()), id: \.offset) { _, media in
                            Group {
                            if media.kind == .photo {
                                AsyncImage(url: media.url) { image in image.resizable().scaledToFit() }
                                    placeholder: { ProgressView().frame(maxWidth: .infinity, minHeight: 200) }
                            } else {
                                VideoPlayer(player: AVPlayer(url: media.url)).frame(height: 300)
                            }
                            }.id(media.url)
                        }
                    }
                }
                if !item.post.tags.isEmpty {
                    Text(item.post.tags.map { "#" + $0 }.joined(separator: "  ")).font(.footnote).foregroundStyle(.secondary)
                }
                if let count = item.post.noteCount { Text("\(count) notes").font(.footnote).foregroundStyle(.secondary) }
                Link("View Original on Tumblr", destination: item.post.originalPostURL ?? item.post.sourceURL)
                    .font(.subheadline)
                Button(saved ? "Archived" : saving ? "Saving…" : "Archive Post") {
                    saving = true
                    Task {
                        let post = item.post
                        let metadata = SocialPostMetadata(platform: "Tumblr", sourceURL: post.sourceURL, postID: post.postID,
                            authorDisplayName: post.author, authorHandle: post.author,
                            authorProfileURL: URL(string: "https://www.tumblr.com/\(post.author)"), authorAvatarURL: nil,
                            text: post.text, postedAt: post.postedAt, media: post.media)
                        if let payload = await SocialPostArchiveService.makeImportPayload(from: metadata,
                            requestHeaders: ["Referer": post.sourceURL.absoluteString]) {
                            saved = await model.importPayloads([payload])
                        }
                        saving = false
                        failed = !saved
                    }
                }.buttonStyle(.glassProminent).disabled(saving || saved)
            }.padding()
        }
        .onAppear { if item.post.media.first?.url != item.media.url { proxy.scrollTo(item.media.url, anchor: .top) } }
        }
        .navigationTitle("Post")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Could Not Archive Post", isPresented: $failed) { Button("OK", role: .cancel) {} }
    }
}
