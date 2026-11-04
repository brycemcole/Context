import Foundation

struct TikTokPostMedia: Equatable {
    let postID: String
    let author: String
    let handle: String?
    let authorAvatarURL: URL?
    let text: String
    let postedAt: Date?
    let sourceURL: URL
    let media: [SocialPostMediaReference]
    let requestHeaders: [String: String]

    var socialPost: SocialPostMetadata {
        SocialPostMetadata(
            platform: "TikTok",
            sourceURL: sourceURL,
            postID: postID,
            authorDisplayName: author,
            authorHandle: handle,
            authorProfileURL: handle.flatMap { URL(string: "https://www.tiktok.com/@\($0)") },
            authorAvatarURL: authorAvatarURL,
            text: text,
            postedAt: postedAt,
            media: media
        )
    }
}

/// TikTok's web page embeds the full item (caption, author, watermark-free
/// play address, slideshow images) in its rehydration JSON, but the media CDN
/// only serves those addresses alongside the cookie the page sets. tikwm is
/// the fallback when the page is gated or its play address expires.
enum TikTokMediaService {
    static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    static func isTikTokURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host == "tiktok.com" || host.hasSuffix(".tiktok.com")
    }

    static func postID(from url: URL) -> String? {
        guard isTikTokURL(url) else { return nil }
        let components = url.pathComponents.filter { $0 != "/" }
        for (index, component) in components.enumerated() {
            let lower = component.lowercased()
            if ["video", "photo", "v2"].contains(lower), components.indices.contains(index + 1) {
                let id = components[index + 1]
                if !id.isEmpty, id.allSatisfy(\.isNumber) { return id }
            }
            if lower == "v", components.indices.contains(index + 1) {
                let id = components[index + 1].replacingOccurrences(of: ".html", with: "")
                if !id.isEmpty, id.allSatisfy(\.isNumber) { return id }
            }
        }
        return nil
    }

    static func canonicalURL(for url: URL) async -> URL {
        guard isTikTokURL(url), postID(from: url) == nil else { return stripped(url) }
        var request = URLRequest(url: url)
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        if let (_, response) = try? await URLSession.shared.data(for: request),
           let finalURL = response.url, isTikTokURL(finalURL), postID(from: finalURL) != nil {
            return stripped(finalURL)
        }
        return url
    }

    // MARK: Page

    static func fetchPost(for url: URL) async -> TikTokPostMedia? {
        guard isTikTokURL(url), !Task.isCancelled else { return nil }
        let canonical = await canonicalURL(for: url)
        guard postID(from: canonical) != nil else { return nil }
        var request = URLRequest(url: pageURL(for: canonical))
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.timeoutInterval = 30
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else { return nil }

        var headers = [
            "User-Agent": browserUserAgent,
            "Referer": "https://www.tiktok.com/"
        ]
        let setCookies = HTTPCookie.cookies(
            withResponseHeaderFields: http.allHeaderFields as? [String: String] ?? [:],
            for: canonical
        )
        let stored = HTTPCookieStorage.shared.cookies(for: canonical) ?? []
        var cookiesByName: [String: String] = [:]
        for cookie in stored + setCookies { cookiesByName[cookie.name] = cookie.value }
        if !cookiesByName.isEmpty {
            headers["Cookie"] = cookiesByName.sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: "; ")
        }
        return parsePageHTML(html, sourceURL: canonical, requestHeaders: headers)
    }

    static func parsePageHTML(
        _ html: String,
        sourceURL: URL,
        requestHeaders: [String: String] = [:]
    ) -> TikTokPostMedia? {
        let marker = #"id="__UNIVERSAL_DATA_FOR_REHYDRATION__""#
        guard let markerRange = html.range(of: marker),
              let open = html[markerRange.upperBound...].range(of: ">"),
              let close = html[open.upperBound...].range(of: "</script>"),
              let data = String(html[open.upperBound..<close.lowerBound]).data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scope = root["__DEFAULT_SCOPE__"] as? [String: Any],
              let detail = scope["webapp.video-detail"] as? [String: Any],
              let itemInfo = detail["itemInfo"] as? [String: Any],
              let item = itemInfo["itemStruct"] as? [String: Any] else { return nil }

        guard let id = string(item["id"]) ?? postID(from: sourceURL) else { return nil }
        let author = item["author"] as? [String: Any] ?? [:]
        let handle = string(author["uniqueId"])
        let avatar = (string(author["avatarLarger"]) ?? string(author["avatarMedium"]) ?? string(author["avatarThumb"]))
            .flatMap(URL.init(string:))

        var media: [SocialPostMediaReference] = []
        let imagePost = item["imagePost"] as? [String: Any]
        if let images = imagePost?["images"] as? [[String: Any]], !images.isEmpty {
            for image in images {
                let urls = ((image["imageURL"] as? [String: Any])?["urlList"] as? [String] ?? [])
                    .compactMap(URL.init(string:))
                guard let first = urls.first else { continue }
                media.append(SocialPostMediaReference(
                    kind: .photo,
                    url: first,
                    thumbnailURL: nil,
                    width: int(image["imageWidth"]),
                    height: int(image["imageHeight"]),
                    alternateURLs: Array(urls.dropFirst())
                ))
            }
        } else if let video = item["video"] as? [String: Any] {
            var candidates: [URL] = []
            func add(_ raw: String?) {
                guard let raw, let url = URL(string: raw), !candidates.contains(url) else { return }
                candidates.append(url)
            }
            add(string(video["playAddr"]))
            for bitrate in video["bitrateInfo"] as? [[String: Any]] ?? [] {
                for raw in (bitrate["PlayAddr"] as? [String: Any])?["UrlList"] as? [String] ?? [] { add(raw) }
            }
            add(string(video["downloadAddr"]))
            if let first = candidates.first {
                media.append(SocialPostMediaReference(
                    kind: .video,
                    url: first,
                    thumbnailURL: (string(video["originCover"]) ?? string(video["cover"])).flatMap(URL.init(string:)),
                    width: int(video["width"]),
                    height: int(video["height"]),
                    alternateURLs: Array(candidates.dropFirst())
                ))
            }
        }
        guard !media.isEmpty else { return nil }

        return TikTokPostMedia(
            postID: id,
            author: string(author["nickname"]) ?? handle ?? "TikTok",
            handle: handle,
            authorAvatarURL: avatar,
            text: string(item["desc"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            postedAt: double(item["createTime"]).map { Date(timeIntervalSince1970: $0) },
            sourceURL: canonicalPostURL(handle: handle, id: id, isPhoto: imagePost != nil, fallback: sourceURL),
            media: media,
            requestHeaders: requestHeaders
        )
    }

    // MARK: tikwm fallback

    static func fetchFallback(for url: URL) async -> TikTokPostMedia? {
        guard isTikTokURL(url), !Task.isCancelled,
              var components = URLComponents(string: "https://www.tikwm.com/api/") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "url", value: url.absoluteString),
            URLQueryItem(name: "hd", value: "1")
        ]
        guard let apiURL = components.url else { return nil }
        var request = URLRequest(url: apiURL)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        return parseTikwmJSON(data, sourceURL: url)
    }

    static func parseTikwmJSON(_ data: Data, sourceURL: URL) -> TikTokPostMedia? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              int(root["code"]) == 0,
              let item = root["data"] as? [String: Any],
              let id = string(item["id"]) else { return nil }
        let author = item["author"] as? [String: Any] ?? [:]
        let handle = string(author["unique_id"])

        var media: [SocialPostMediaReference] = []
        let images = item["images"] as? [String] ?? []
        if !images.isEmpty {
            media = images.compactMap(tikwmURL).map {
                SocialPostMediaReference(kind: .photo, url: $0, thumbnailURL: nil, width: nil, height: nil)
            }
        } else {
            let candidates = ["play", "hdplay", "wmplay"].compactMap { string(item[$0]) }.compactMap(tikwmURL)
            if let first = candidates.first {
                media.append(SocialPostMediaReference(
                    kind: .video,
                    url: first,
                    thumbnailURL: (string(item["origin_cover"]) ?? string(item["cover"])).flatMap(tikwmURL),
                    width: nil,
                    height: nil,
                    alternateURLs: Array(candidates.dropFirst())
                ))
            }
        }
        guard !media.isEmpty else { return nil }

        return TikTokPostMedia(
            postID: id,
            author: string(author["nickname"]) ?? handle ?? "TikTok",
            handle: handle,
            authorAvatarURL: string(author["avatar"]).flatMap(tikwmURL),
            text: string(item["title"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            postedAt: double(item["create_time"]).map { Date(timeIntervalSince1970: $0) },
            sourceURL: canonicalPostURL(handle: handle, id: id, isPhoto: !images.isEmpty, fallback: sourceURL),
            media: media,
            requestHeaders: ["User-Agent": browserUserAgent]
        )
    }

    // MARK: Helpers

    /// Photo-mode posts render their item data only under the `/video/` path;
    /// the `/photo/` page is an empty client shell.
    static func pageURL(for url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let parts = components.path.split(separator: "/", omittingEmptySubsequences: false)
        components.path = parts.map { $0.lowercased() == "photo" ? "video" : String($0) }.joined(separator: "/")
        return components.url ?? url
    }

    private static func canonicalPostURL(handle: String?, id: String, isPhoto: Bool, fallback: URL) -> URL {
        guard let handle else { return stripped(fallback) }
        return URL(string: "https://www.tiktok.com/@\(handle)/\(isPhoto ? "photo" : "video")/\(id)") ?? stripped(fallback)
    }

    private static func stripped(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.query = nil
        components.fragment = nil
        return components.url ?? url
    }

    private static func tikwmURL(_ raw: String) -> URL? {
        if raw.hasPrefix("/") { return URL(string: "https://www.tikwm.com\(raw)") }
        return URL(string: raw)
    }

    private static func string(_ value: Any?) -> String? {
        if let value = value as? String { return value.isEmpty ? nil : value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }

    private static func int(_ value: Any?) -> Int? {
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    private static func double(_ value: Any?) -> Double? {
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
    }
}
