import Foundation

enum SocialPostMediaKind: String, Codable, Equatable, Sendable {
    case photo
    case video
    case animatedGIF
}

struct SocialPostMediaReference: Equatable, Sendable {
    let kind: SocialPostMediaKind
    let url: URL
    let thumbnailURL: URL?
    let width: Int?
    let height: Int?
    /// Sibling encodings of the same item. Instagram publishes one URL per
    /// resolution tier and per CDN host, and a single entry routinely answers
    /// 403 while its siblings still serve the identical bytes.
    let alternateURLs: [URL]

    init(
        kind: SocialPostMediaKind,
        url: URL,
        thumbnailURL: URL?,
        width: Int?,
        height: Int?,
        alternateURLs: [URL] = []
    ) {
        self.kind = kind
        self.url = url
        self.thumbnailURL = thumbnailURL
        self.width = width
        self.height = height
        self.alternateURLs = alternateURLs
    }

    var downloadCandidates: [URL] {
        alternateURLs.isEmpty ? [url] : [url] + alternateURLs
    }
}

struct TweetLinkMetadata: Equatable {
    let author: String
    let handle: String?
    let text: String
    let imageURL: URL?
    let avatarURL: URL?
    let sourceURL: URL?
    let postedAt: Date?
    let media: [SocialPostMediaReference]

    var displayTitle: String {
        guard let handle, !handle.isEmpty else { return author }
        return "\(author) (@\(handle))"
    }
    var videoURLs: [URL] {
        media.compactMap { $0.kind == .photo ? nil : $0.url }
    }
    var photoURLs: [URL] {
        media.compactMap { $0.kind == .photo ? $0.url : nil }
    }
    var hasVideo: Bool { !videoURLs.isEmpty }
    var hasPhotos: Bool { !photoURLs.isEmpty }
    var hasMedia: Bool { hasVideo || hasPhotos }
}

enum TweetMetadataService {
    private struct OEmbedResponse: Decodable {
        let authorName: String
        let authorURL: URL?
        let html: String

        enum CodingKeys: String, CodingKey {
            case authorName = "author_name"
            case authorURL = "author_url"
            case html
        }
    }

    static func isTweetURL(_ url: URL) -> Bool {
        statusID(in: url) != nil
    }

    static func statusID(in url: URL) -> String? {
        let host = (url.host ?? "").lowercased()
        let supportedHosts = ["x.com", "www.x.com", "mobile.x.com", "twitter.com", "www.twitter.com", "mobile.twitter.com"]
        guard supportedHosts.contains(host) else { return nil }
        let components = url.pathComponents.filter { $0 != "/" }
        guard let statusIndex = components.firstIndex(where: { $0.lowercased() == "status" }),
              components.indices.contains(statusIndex + 1) else { return nil }
        let id = components[statusIndex + 1]
        guard !id.isEmpty, id.allSatisfy(\.isNumber) else { return nil }
        return id
    }

    static func fetch(for url: URL) async -> TweetLinkMetadata? {
        guard let statusID = statusID(in: url) else { return nil }
        guard !Task.isCancelled else { return nil }

        // Try fxtwitter first — it returns video URLs
        if let fxResult = await fetchViaFXTwitter(for: url) {
            return fxResult
        }
        guard !Task.isCancelled else { return nil }

        if let vxResult = await fetchViaVXTwitter(for: url) {
            return vxResult
        }
        guard !Task.isCancelled else { return nil }

        if let markdownURL = tweetMarkdownURL(for: url),
           let markdown = await fetchText(from: markdownURL, acceptedType: "text/markdown"),
           let parsed = parseMarkdown(markdown, matchingStatusID: statusID) {
            return parsed
        }
        guard !Task.isCancelled else { return nil }

        if let syndicated = await fetchViaSyndication(statusID: statusID) {
            return syndicated
        }
        guard !Task.isCancelled else { return nil }
        return await fetchOEmbed(for: url)
    }

    static func fetchFallback(for url: URL) async -> TweetLinkMetadata? {
        guard let statusID = statusID(in: url), !Task.isCancelled else { return nil }
        if let result = await fetchViaVXTwitter(for: url) { return result }
        guard !Task.isCancelled else { return nil }
        if let result = await fetchViaSyndication(statusID: statusID) { return result }
        guard !Task.isCancelled else { return nil }
        if let markdownURL = tweetMarkdownURL(for: url),
           let markdown = await fetchText(from: markdownURL, acceptedType: "text/markdown") {
            return parseMarkdown(markdown, matchingStatusID: statusID)
        }
        return nil
    }

    static func fetchImageData(from url: URL) async -> Data? {
        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
        request.setValue("image/avif,image/webp,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count <= 12 * 1_024 * 1_024 else { return nil }
        return data
    }

    static func parseMarkdown(_ markdown: String, matchingStatusID statusID: String) -> TweetLinkMetadata? {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        let sections = normalized.components(separatedBy: "\n# ").map { section in
            section.hasPrefix("# ") ? String(section.dropFirst(2)) : section
        }
        guard let section = sections.first(where: { $0.contains("Post ID: \(statusID)") })
                ?? (sections.count == 1 ? sections.first : nil) else { return nil }

        let heading = section.components(separatedBy: "\n").first ?? ""
        let authorPattern = #"Post by (.+?) \(@([^\)]+)\)"#
        let headingCaptures = captures(for: authorPattern, in: heading)
        let author = headingCaptures.first?.trimmingCharacters(in: .whitespacesAndNewlines)
        let handle = headingCaptures.dropFirst().first?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let author, !author.isEmpty else { return nil }

        guard let textStart = section.range(of: "\nText:\n") else { return nil }
        var textBlock = String(section[textStart.upperBound...])
        for marker in ["\n\nMedia:", "\n\n# ", "\n\nThread Metadata:"] {
            if let end = textBlock.range(of: marker) { textBlock = String(textBlock[..<end.lowerBound]) }
        }
        let text = cleanMarkdownQuote(textBlock)
        guard !text.isEmpty else { return nil }

        let photoPattern = #"(?m)^- (?:photo|image): (https?://\S+)\s*$"#
        let markdownImagePattern = #"!\[[^\]]*\]\((https?://[^\)]+)\)"#
        let avatarPattern = #"(?m)^- Avatar: (https?://\S+)\s*$"#
        var photoStrings = allCaptures(for: photoPattern, in: section)
        if photoStrings.isEmpty {
            photoStrings = allCaptures(for: markdownImagePattern, in: section)
        }
        let avatarString = captures(for: avatarPattern, in: section).first
        let media = uniqueURLs(photoStrings).map {
            SocialPostMediaReference(kind: .photo, url: $0, thumbnailURL: nil, width: nil, height: nil)
        }

        return TweetLinkMetadata(
            author: author,
            handle: handle,
            text: text,
            imageURL: media.first?.url ?? avatarString.flatMap(URL.init(string:)),
            avatarURL: avatarString.flatMap(URL.init(string:)),
            sourceURL: nil,
            postedAt: nil,
            media: media
        )
    }

    // MARK: - fxtwitter video resolution

    private static func fetchViaFXTwitter(for url: URL) async -> TweetLinkMetadata? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = "https"
        components.host = "api.fxtwitter.com"
        guard let fxURL = components.url else { return nil }

        // Retry only transient server failures, with a conservative delay. A 429
        // immediately falls through to the other providers instead of hammering
        // the same endpoint several times.
        for attempt in 0..<3 {
            guard !Task.isCancelled else { return nil }
            if attempt > 0 {
                do {
                    try await Task.sleep(for: .seconds(3 * (1 << (attempt - 1))))
                } catch {
                    return nil
                }
            }
            do {
                let (data, response) = try await session.data(from: fxURL)
                guard let http = response as? HTTPURLResponse else { return nil }
                if http.statusCode == 429 { return nil }
                guard http.statusCode == 200 else {
                    if (500..<600).contains(http.statusCode) { continue }
                    return nil
                }
                if let result = parseFXTwitterResponse(data) { return result }
                return nil
            } catch is CancellationError {
                return nil
            } catch {
                continue
            }
        }
        return nil
    }

    static func parseFXTwitterResponse(_ data: Data) -> TweetLinkMetadata? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tweet = json["tweet"] as? [String: Any] else { return nil }

        let authorObject = tweet["author"] as? [String: Any]
        let author = authorObject?["name"] as? String ?? "Unknown"
        let handle = authorObject?["screen_name"] as? String
        let text = tweet["text"] as? String ?? ""
        let avatarURL = (authorObject?["avatar_url"] as? String).flatMap(URL.init(string:))
        let sourceURL = (tweet["url"] as? String).flatMap(URL.init(string:))
        let postedAt = (tweet["created_timestamp"] as? NSNumber).map {
            Date(timeIntervalSince1970: $0.doubleValue)
        }

        var mediaItems: [SocialPostMediaReference] = []
        var thumbnailURL: URL?

        if let media = tweet["media"] as? [String: Any] {
            var hasOrderedMedia = false
            if let all = media["all"] as? [[String: Any]] {
                for item in all {
                    guard let kind = mediaKind(from: item["type"] as? String),
                          let urlString = item["url"] as? String,
                          let url = URL(string: urlString) else { continue }
                    let itemThumbnail = (item["thumbnail_url"] as? String).flatMap(URL.init(string:))
                    if thumbnailURL == nil { thumbnailURL = kind == .photo ? url : itemThumbnail }
                    mediaItems.append(SocialPostMediaReference(
                        kind: kind,
                        url: url,
                        thumbnailURL: itemThumbnail,
                        width: integer(item["width"]),
                        height: integer(item["height"])
                    ))
                }
                hasOrderedMedia = !mediaItems.isEmpty
            }

            // Older FXTwitter responses do not expose the ordered `all` array.
            // Retain full media coverage even when provider order is unavailable.
            if !hasOrderedMedia, let photos = media["photos"] as? [[String: Any]] {
                for photo in photos {
                    guard let urlString = photo["url"] as? String, let url = URL(string: urlString) else { continue }
                    if thumbnailURL == nil { thumbnailURL = url }
                    mediaItems.append(SocialPostMediaReference(
                        kind: .photo,
                        url: url,
                        thumbnailURL: nil,
                        width: integer(photo["width"]),
                        height: integer(photo["height"])
                    ))
                }
            }
            if !hasOrderedMedia, let videos = media["videos"] as? [[String: Any]] {
                for video in videos {
                    guard let urlString = video["url"] as? String, let url = URL(string: urlString) else { continue }
                    let itemThumbnail = (video["thumbnail_url"] as? String).flatMap(URL.init(string:))
                    if thumbnailURL == nil { thumbnailURL = itemThumbnail }
                    mediaItems.append(SocialPostMediaReference(
                        kind: mediaKind(from: video["type"] as? String) ?? .video,
                        url: url,
                        thumbnailURL: itemThumbnail,
                        width: integer(video["width"]),
                        height: integer(video["height"])
                    ))
                }
            }
        }

        // Also check for a tweet-level thumbnail
        if thumbnailURL == nil {
            if let thumb = tweet["thumbnail"] as? String, let u = URL(string: thumb) {
                thumbnailURL = u
            }
        }

        return TweetLinkMetadata(
            author: author,
            handle: handle,
            text: text,
            imageURL: thumbnailURL ?? mediaItems.first(where: { $0.kind == .photo })?.url,
            avatarURL: avatarURL,
            sourceURL: sourceURL,
            postedAt: postedAt,
            media: deduplicated(mediaItems)
        )
    }

    // MARK: - vxtwitter fallback

    private static func fetchViaVXTwitter(for url: URL) async -> TweetLinkMetadata? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = "https"
        components.host = "api.vxtwitter.com"
        components.query = nil
        guard let endpoint = components.url else { return nil }

        var request = URLRequest(url: endpoint, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count <= 2 * 1_024 * 1_024 else { return nil }
        return parseVXTwitterResponse(data)
    }

    static func parseVXTwitterResponse(_ data: Data) -> TweetLinkMetadata? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tweetID = (json["tweetID"] as? String), !tweetID.isEmpty else { return nil }

        let author = (json["user_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown"
        let handle = (json["user_screen_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let text = (json["text"] as? String) ?? ""

        var references: [SocialPostMediaReference] = []
        if let items = json["media_extended"] as? [[String: Any]] {
            for item in items {
                guard let raw = item["url"] as? String, let mediaURL = URL(string: raw) else { continue }
                let size = item["size"] as? [String: Any]
                references.append(SocialPostMediaReference(
                    kind: mediaKind(from: item["type"] as? String) ?? .photo,
                    url: mediaURL,
                    thumbnailURL: (item["thumbnail_url"] as? String).flatMap(URL.init(string:)),
                    width: integer(size?["width"]),
                    height: integer(size?["height"])
                ))
            }
        }
        if references.isEmpty, let rawURLs = json["mediaURLs"] as? [String] {
            references = rawURLs.compactMap(URL.init(string:)).map { mediaURL in
                SocialPostMediaReference(
                    kind: mediaURL.pathExtension.lowercased() == "mp4" ? .video : .photo,
                    url: mediaURL,
                    thumbnailURL: nil,
                    width: nil,
                    height: nil
                )
            }
        }
        guard !text.isEmpty || !references.isEmpty else { return nil }

        let media = deduplicated(references)
        return TweetLinkMetadata(
            author: author,
            handle: handle,
            text: text,
            imageURL: media.first(where: { $0.kind == .photo })?.url ?? media.first?.thumbnailURL,
            avatarURL: (json["user_profile_image_url"] as? String).flatMap(URL.init(string:)),
            sourceURL: (json["tweetURL"] as? String).flatMap(URL.init(string:)),
            postedAt: (json["date_epoch"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) },
            media: media
        )
    }

    // MARK: - syndication fallback

    private static func fetchViaSyndication(statusID: String) async -> TweetLinkMetadata? {
        var components = URLComponents(string: "https://cdn.syndication.twimg.com/tweet-result")
        components?.queryItems = [
            URLQueryItem(name: "id", value: statusID),
            // The endpoint rejects an empty token but never checks its value,
            // so the id itself is enough to keep the request well formed.
            URLQueryItem(name: "token", value: statusID),
            URLQueryItem(name: "lang", value: "en")
        ]
        guard let endpoint = components?.url else { return nil }

        var request = URLRequest(url: endpoint, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count <= 2 * 1_024 * 1_024 else { return nil }
        return parseSyndicationResponse(data)
    }

    static func parseSyndicationResponse(_ data: Data) -> TweetLinkMetadata? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["__typename"] as? String) != "TweetTombstone",
              let tweetID = (json["id_str"] as? String), !tweetID.isEmpty else { return nil }

        let user = json["user"] as? [String: Any]
        let author = (user?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown"
        let handle = (user?["screen_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let text = (json["text"] as? String) ?? ""

        var references: [SocialPostMediaReference] = []
        if let details = json["mediaDetails"] as? [[String: Any]] {
            for item in details {
                guard let kind = mediaKind(from: item["type"] as? String) else { continue }
                let original = item["original_info"] as? [String: Any]
                let width = integer(original?["width"])
                let height = integer(original?["height"])
                let poster = (item["media_url_https"] as? String).flatMap(URL.init(string:))

                if kind == .photo, let poster {
                    references.append(SocialPostMediaReference(
                        kind: .photo,
                        url: poster,
                        thumbnailURL: nil,
                        width: width,
                        height: height
                    ))
                    continue
                }

                let variants = ((item["video_info"] as? [String: Any])?["variants"] as? [[String: Any]]) ?? []
                let bestMP4 = variants
                    .filter { ($0["content_type"] as? String) == "video/mp4" }
                    .max { (integer($0["bitrate"]) ?? 0) < (integer($1["bitrate"]) ?? 0) }
                guard let raw = bestMP4?["url"] as? String, let videoURL = URL(string: raw) else {
                    if let poster {
                        references.append(SocialPostMediaReference(
                            kind: .photo,
                            url: poster,
                            thumbnailURL: nil,
                            width: width,
                            height: height
                        ))
                    }
                    continue
                }
                references.append(SocialPostMediaReference(
                    kind: kind,
                    url: videoURL,
                    thumbnailURL: poster,
                    width: width,
                    height: height
                ))
            }
        }
        if references.isEmpty, let photos = json["photos"] as? [[String: Any]] {
            for photo in photos {
                guard let raw = photo["url"] as? String, let photoURL = URL(string: raw) else { continue }
                references.append(SocialPostMediaReference(
                    kind: .photo,
                    url: photoURL,
                    thumbnailURL: nil,
                    width: integer(photo["width"]),
                    height: integer(photo["height"])
                ))
            }
        }
        guard !text.isEmpty || !references.isEmpty else { return nil }

        let media = deduplicated(references)
        return TweetLinkMetadata(
            author: author,
            handle: handle,
            text: text,
            imageURL: media.first(where: { $0.kind == .photo })?.url ?? media.first?.thumbnailURL,
            avatarURL: (user?["profile_image_url_https"] as? String).flatMap(URL.init(string:)),
            sourceURL: URL(string: "https://x.com/\(handle ?? "i")/status/\(tweetID)"),
            postedAt: syndicationDate(from: json["created_at"] as? String),
            media: media
        )
    }

    private static func syndicationDate(from raw: String?) -> Date? {
        guard let raw else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        return ISO8601DateFormatter().date(from: raw)
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: configuration)
    }()

    private static func tweetMarkdownURL(for url: URL) -> URL? {
        guard let statusID = statusID(in: url) else { return nil }
        let components = url.pathComponents.filter { $0 != "/" }
        guard let statusIndex = components.firstIndex(where: { $0.lowercased() == "status" }), statusIndex > 0 else { return nil }
        var result = URLComponents()
        result.scheme = "https"
        result.host = "tweet.md"
        result.path = "/\(components[statusIndex - 1])/status/\(statusID)"
        return result.url
    }

    private static func fetchText(from url: URL, acceptedType: String) async -> String? {
        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
        request.setValue(acceptedType, forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count <= 2 * 1_024 * 1_024 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func fetchOEmbed(for url: URL) async -> TweetLinkMetadata? {
        var components = URLComponents(string: "https://publish.x.com/oembed")
        components?.queryItems = [
            URLQueryItem(name: "url", value: url.absoluteString),
            URLQueryItem(name: "omit_script", value: "true"),
            URLQueryItem(name: "dnt", value: "true")
        ]
        guard let endpoint = components?.url else { return nil }
        var request = URLRequest(url: endpoint, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let result = try? JSONDecoder().decode(OEmbedResponse.self, from: data) else { return nil }

        let handle = result.authorURL?.lastPathComponent
        let text = cleanOEmbedHTML(result.html)
        guard !text.isEmpty else { return nil }
        return TweetLinkMetadata(
            author: result.authorName,
            handle: handle,
            text: text,
            imageURL: nil,
            avatarURL: nil,
            sourceURL: url,
            postedAt: nil,
            media: []
        )
    }

    private static func cleanMarkdownQuote(_ value: String) -> String {
        var lines = value.components(separatedBy: "\n").map { line -> String in
            var result = line.trimmingCharacters(in: .whitespaces)
            if result.hasPrefix(">") {
                result.removeFirst()
                result = result.trimmingCharacters(in: .whitespaces)
            }
            return result
        }
        while lines.first?.isEmpty == true { lines.removeFirst() }
        while lines.last?.isEmpty == true { lines.removeLast() }
        var result = lines.joined(separator: "\n")
        result = result.replacingOccurrences(
            of: #"\[(?:video|photo|image)\]\(https?://[^\)]+\)"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        result = result.replacingOccurrences(of: #"\[([^\]]+)\]\((https?://[^\)]+)\)"#, with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: #"[ \t]+\n"#, with: "\n", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanOEmbedHTML(_ html: String) -> String {
        guard let paragraphStart = html.range(of: "<p", options: .caseInsensitive),
              let openEnd = html.range(of: ">", range: paragraphStart.lowerBound..<html.endIndex),
              let paragraphEnd = html.range(of: "</p>", options: .caseInsensitive, range: openEnd.upperBound..<html.endIndex) else {
            return ""
        }
        var result = String(html[openEnd.upperBound..<paragraphEnd.lowerBound])
        result = result.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
        result = result.replacingOccurrences(of: #"<a\b[^>]*>(.*?)</a>"#, with: "$1", options: [.regularExpression, .caseInsensitive])
        result = result.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        let entities = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&mdash;": "—"]
        for (entity, replacement) in entities { result = result.replacingOccurrences(of: entity, with: replacement) }
        result = result.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func captures(for pattern: String, in value: String) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) else { return [] }
        return (1..<match.numberOfRanges).compactMap { index in
            guard let range = Range(match.range(at: index), in: value) else { return nil }
            return String(value[range])
        }
    }

    private static func allCaptures(for pattern: String, in value: String) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        return expression.matches(in: value, range: NSRange(value.startIndex..., in: value)).compactMap { match in
            guard match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: value) else { return nil }
            return String(value[range])
        }
    }

    private static func uniqueURLs(_ values: [String]) -> [URL] {
        var seen = Set<String>()
        return values.compactMap(URL.init(string:)).filter { seen.insert($0.absoluteString).inserted }
    }

    private static func deduplicated(_ media: [SocialPostMediaReference]) -> [SocialPostMediaReference] {
        var seen = Set<String>()
        return media.filter { seen.insert($0.url.absoluteString).inserted }
    }

    private static func mediaKind(from rawValue: String?) -> SocialPostMediaKind? {
        switch rawValue?.lowercased() {
        case "photo", "image": .photo
        case "video": .video
        case "gif", "animated_gif", "animatedgif": .animatedGIF
        default: nil
        }
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }
}
