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

    static func fetchMedia(for url: URL, requiresVideo: Bool = false) async -> InstagramPostMedia? {
        let page = await fetchPage(from: url)
        let resolvedURL = page?.finalURL ?? url
        let candidates = resolvedURL == url ? [url] : [resolvedURL, url]
        let effectiveRequiresVideo = requiresVideo

        if let highlightID = highlightID(from: resolvedURL) ?? highlightID(from: url),
           let highlightMedia = await fetchFromReelsMedia(highlightID, sourceURL: resolvedURL),
           satisfiesMediaRequirement(highlightMedia, for: resolvedURL, requiresVideo: effectiveRequiresVideo) {
            return highlightMedia
        }
        for candidate in candidates {
            if let media = await fetchFromGraphQL(candidate, pageHTML: page?.html),
               satisfiesMediaRequirement(media, for: candidate, requiresVideo: effectiveRequiresVideo) {
                return media
            }
        }
        for candidate in candidates {
            if let media = await fetchFromPolarisPostQuery(candidate, pageHTML: page?.html),
               satisfiesMediaRequirement(media, for: candidate, requiresVideo: effectiveRequiresVideo) {
                return media
            }
        }
        for candidate in candidates {
            if let media = await fetchFromEmbed(candidate) {
                if satisfiesMediaRequirement(media, for: candidate, requiresVideo: effectiveRequiresVideo),
                   media.media.count > 1 || media.hasVideo || media.author != "Instagram" || !media.caption.isEmpty {
                    return media
                }
                if let oembed = await fetchFromOEmbed(candidate),
                   satisfiesMediaRequirement(oembed, for: candidate, requiresVideo: effectiveRequiresVideo) {
                    return oembed
                }
                if satisfiesMediaRequirement(media, for: candidate, requiresVideo: effectiveRequiresVideo) { return media }
            }
        }
        if let html = page?.html,
           let media = parseHTML(html, sourceURL: resolvedURL),
           satisfiesMediaRequirement(media, for: resolvedURL, requiresVideo: effectiveRequiresVideo) {
            return media
        }
        for candidate in candidates {
            if let media = await fetchFromOEmbed(candidate),
               satisfiesMediaRequirement(media, for: candidate, requiresVideo: effectiveRequiresVideo) {
                return media
            }
        }
        if !effectiveRequiresVideo {
            for candidate in candidates {
                if let media = await fetchFromMetadataProvider(candidate) {
                    return media
                }
            }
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

    /// Decodes highlight IDs from /stories/highlights/<id>/ pages and the
    /// base64-encoded /s/<token> share links (token decodes to
    /// "highlight:<id>"). Returns the full "highlight:<id>" reel identifier.
    static func highlightID(from url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        for (index, part) in parts.enumerated() {
            if part.caseInsensitiveCompare("stories") == .orderedSame,
               index + 2 < parts.count,
               parts[index + 1].caseInsensitiveCompare("highlights") == .orderedSame {
                let id = parts[index + 2]
                return id.isEmpty ? nil : "highlight:\(id)"
            }
            if part == "s", index + 1 < parts.count {
                guard let decoded = decodeShareToken(parts[index + 1]) else { continue }
                return decoded.hasPrefix("highlight:") ? decoded : nil
            }
        }
        return nil
    }

    private static func decodeShareToken(_ token: String) -> String? {
        guard !token.isEmpty else { return nil }
        var normalized = token
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while normalized.count % 4 != 0 { normalized += "=" }
        guard let data = Data(base64Encoded: normalized) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Highlight reels stay available logged out through the mobile
    /// reels_media endpoint; the desktop page redirects to login.
    private static func fetchFromReelsMedia(_ reelID: String, sourceURL: URL) async -> InstagramPostMedia? {
        var components = URLComponents(string: "https://i.instagram.com/api/v1/feed/reels_media/")!
        components.queryItems = [URLQueryItem(name: "reel_ids", value: reelID)]
        guard let requestURL = components.url else { return nil }
        var request = URLRequest(url: requestURL)
        request.setValue(storiesUserAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        return parseReelsMediaResponse(data, reelID: reelID, sourceURL: sourceURL)
    }

    static func parseReelsMediaResponse(_ data: Data, reelID: String? = nil, sourceURL: URL) -> InstagramPostMedia? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let reels = root["reels"] as? [String: Any],
              let reel = (reelID.flatMap { reels[$0] } as? [String: Any])
                ?? reels.values.compactMap({ $0 as? [String: Any] }).first else { return nil }
        let items = reel["items"] as? [[String: Any]] ?? []
        var media: [SocialPostMediaReference] = []
        for item in items {
            _ = collectProductMedia(from: item, into: &media)
        }
        guard !media.isEmpty else { return nil }
        let user = reel["user"] as? [String: Any]
        let author = (user?["username"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? ((items.first?["user"] as? [String: Any])?["username"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? "Instagram"
        let identifier = reelID ?? (reel["id"] as? String) ?? ""
        let postID = identifier.hasPrefix("highlight:")
            ? String(identifier.dropFirst("highlight:".count))
            : identifier
        let title = (reel["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? ""
        let postedAt = (reel["latest_reel_media"] as? NSNumber).map {
            Date(timeIntervalSince1970: $0.doubleValue)
        }
        return InstagramPostMedia(
            postID: postID,
            author: author,
            authorAvatarURL: (user?["profile_pic_url"] as? String).flatMap(URL.init(string:)),
            caption: title,
            postedAt: postedAt,
            media: deduplicate(media)
        )
    }

    private static func fetchFromGraphQL(_ url: URL, pageHTML: String?) async -> InstagramPostMedia? {
        guard let code = shortcode(from: url) else { return nil }
        guard let mediaID = mediaID(from: code) else { return nil }
        let request = graphQLRequest(
            docID: "27130156389949648",
            friendlyName: "PolarisLoggedOutDesktopWWWPostRootContentQuery",
            variables: "{\"media_id\":\"\(mediaID)\"}",
            referer: url,
            pageHTML: pageHTML
        )

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        return parseGraphQLResponse(data, sourceURL: url)
    }

    private static func graphQLRequest(
        docID: String,
        friendlyName: String,
        variables: String,
        referer: URL,
        pageHTML: String?
    ) -> URLRequest {
        let lsd = pageHTML.flatMap(lsdToken)
        var request = URLRequest(url: URL(string: "https://www.instagram.com/api/graphql")!)
        request.httpMethod = "POST"
        request.setValue("936619743392459", forHTTPHeaderField: "X-IG-App-ID")
        request.setValue("359341", forHTTPHeaderField: "X-ASBD-ID")
        request.setValue("0", forHTTPHeaderField: "X-IG-WWW-Claim")
        request.setValue(friendlyName, forHTTPHeaderField: "X-FB-Friendly-Name")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        request.setValue("https://www.instagram.com", forHTTPHeaderField: "Origin")
        request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        if let lsd { request.setValue(lsd, forHTTPHeaderField: "X-FB-LSD") }
        if let csrf = session.configuration.httpCookieStorage?.cookies(for: referer)?.first(where: { $0.name == "csrftoken" })?.value {
            request.setValue(csrf, forHTTPHeaderField: "X-CSRFToken")
        }
        var body = URLComponents()
        body.queryItems = [
            URLQueryItem(name: "lsd", value: lsd),
            URLQueryItem(name: "fb_api_caller_class", value: "RelayModern"),
            URLQueryItem(name: "fb_api_req_friendly_name", value: friendlyName),
            URLQueryItem(name: "server_timestamps", value: "true"),
            URLQueryItem(name: "variables", value: variables),
            URLQueryItem(name: "doc_id", value: docID)
        ]
        request.httpBody = body.percentEncodedQuery?.data(using: .utf8)
        // Instagram answers the web GraphQL host with the plain page HTML for
        // Chrome desktop clients and with JSON for Safari ones.
        request.setValue(webGraphQLUserAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        return request
    }

    /// Instagram rotates the doc_id behind its versioned web queries, so the
    /// primary post query can start returning empty payloads while
    /// PolarisPostRootQuery keeps working. Its items arrive in the mobile v1
    /// shape, which `parseProductMedia` already understands.
    private static func fetchFromPolarisPostQuery(_ url: URL, pageHTML: String?) async -> InstagramPostMedia? {
        guard let code = shortcode(from: url) else { return nil }
        let variables = "{\"shortcode\":\"\(code)\",\"__relay_internal__pv__PolarisAIGMMediaWebLabelEnabledrelayprovider\":false}"
        let request = graphQLRequest(
            docID: "27128499623469141",
            friendlyName: "PolarisPostRootQuery",
            variables: variables,
            referer: url,
            pageHTML: pageHTML
        )

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        return parsePolarisPostResponse(data, sourceURL: url)
    }

    static func parsePolarisPostResponse(_ data: Data, sourceURL: URL) -> InstagramPostMedia? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataRoot = root["data"] as? [String: Any],
              let webInfo = dataRoot["xdt_api__v1__media__shortcode__web_info"] as? [String: Any],
              let item = (webInfo["items"] as? [[String: Any]])?.first,
              let postID = shortcode(from: sourceURL) ?? (item["code"] as? String) else { return nil }
        return parseProductMedia(item, postID: postID)
    }

    static func parseGraphQLResponse(_ data: Data, sourceURL: URL) -> InstagramPostMedia? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataRoot = root["data"] as? [String: Any],
              let media = (dataRoot["xdt_shortcode_media"] as? [String: Any])
                ?? (dataRoot["xig_polaris_media"] as? [String: Any]),
              let postID = shortcode(from: sourceURL) else { return nil }

        if let product = media["if_not_gated_logged_out"] as? [String: Any] {
            return parseProductMedia(product, postID: postID)
        }

        var orderedMedia: [SocialPostMediaReference] = []
        guard collectMedia(from: media, into: &orderedMedia) else { return nil }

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

    private static func parseProductMedia(_ product: [String: Any], postID: String) -> InstagramPostMedia? {
        var orderedMedia: [SocialPostMediaReference] = []
        guard collectProductMedia(from: product, into: &orderedMedia), !orderedMedia.isEmpty else { return nil }
        let user = product["user"] as? [String: Any]
        let author = (user?["username"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Instagram"
        let caption = ((product["caption"] as? [String: Any])?["text"] as? String).map(plainText) ?? ""
        let postedAt = (product["taken_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        return InstagramPostMedia(
            postID: postID,
            author: author,
            authorAvatarURL: (user?["profile_pic_url"] as? String).flatMap(URL.init(string:)),
            caption: caption,
            postedAt: postedAt,
            media: deduplicate(orderedMedia)
        )
    }

    private static func collectProductMedia(from node: [String: Any], into result: inout [SocialPostMediaReference]) -> Bool {
        if let children = node["carousel_media"] as? [[String: Any]] {
            var isComplete = true
            for child in children where !collectProductMedia(from: child, into: &result) {
                isComplete = false
            }
            return isComplete
        }

        let images = (node["image_versions2"] as? [String: Any])?["candidates"] as? [[String: Any]] ?? []
        let bestImage = images.max { (integer($0["width"]) ?? 0) < (integer($1["width"]) ?? 0) }
        let thumbnail = (bestImage?["url"] as? String).flatMap(URL.init(string:))
        let width = integer(bestImage?["width"]) ?? integer(node["original_width"])
        let height = integer(bestImage?["height"]) ?? integer(node["original_height"])
        let isVideo = integer(node["media_type"]) == 2 || node["video_versions"] != nil

        if isVideo {
            let versions = node["video_versions"] as? [[String: Any]] ?? []
            guard let best = versions.max(by: { (integer($0["width"]) ?? 0) < (integer($1["width"]) ?? 0) }),
                  let raw = best["url"] as? String,
                  let url = URL(string: raw) else { return false }
            result.append(SocialPostMediaReference(
                kind: .video,
                url: url,
                thumbnailURL: thumbnail,
                width: integer(best["width"]) ?? width,
                height: integer(best["height"]) ?? height
            ))
            return true
        }

        guard let thumbnail else { return false }
        result.append(SocialPostMediaReference(
            kind: .photo,
            url: thumbnail,
            thumbnailURL: nil,
            width: width,
            height: height
        ))
        return true
    }

    /// Recursively preserves the original carousel order, including mixed photos and videos.
    private static func collectMedia(from node: [String: Any], into result: inout [SocialPostMediaReference]) -> Bool {
        if let children = (node["edge_sidecar_to_children"] as? [String: Any])?["edges"] as? [[String: Any]] {
            var isComplete = true
            for edge in children {
                if let child = edge["node"] as? [String: Any] {
                    if !collectMedia(from: child, into: &result) { isComplete = false }
                } else {
                    isComplete = false
                }
            }
            return isComplete
        }

        let width = integer(node["dimensions"], key: "width") ?? integer(node["width"])
        let height = integer(node["dimensions"], key: "height") ?? integer(node["height"])
        let thumbnail = bestImageURL(from: node)
        let isVideo = node["is_video"] as? Bool ?? false
        if isVideo {
            guard let raw = node["video_url"] as? String, let videoURL = URL(string: raw) else { return false }
            result.append(SocialPostMediaReference(
                kind: .video,
                url: videoURL,
                thumbnailURL: thumbnail,
                width: width,
                height: height
            ))
            return true
        }

        if let imageURL = bestImageURL(from: node) {
            result.append(SocialPostMediaReference(
                kind: .photo,
                url: imageURL,
                thumbnailURL: nil,
                width: width,
                height: height
            ))
            return true
        }
        return false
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

    /// Embed context: requests `/p/<id>/embed/captioned/` (stable path for
    /// reels, posts, and TV) and reads the Relay init payload's
    /// `contextJSON`, which names the author/caption outright. Video URLs are
    /// only honored inside that payload. Ported from cobalt's instagram
    /// service (AGPL-3.0, imputnet/cobalt); see Attribution in Settings.
    static func parseEmbedContext(_ html: String, sourceURL: URL) -> InstagramPostMedia? {
        guard let marker = html.range(of: #""init",[],"#),
              let array = jsonArray(in: html, after: marker.upperBound),
              let data = array.data(using: .utf8),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let rawContext = entries.first?["contextJSON"] as? String,
              let contextData = rawContext.data(using: .utf8),
              let context = try? JSONSerialization.jsonObject(with: contextData) as? [String: Any],
              let gql = context["gql_data"] as? [String: Any],
              let node = gql["shortcode_media"] as? [String: Any],
              let postID = shortcode(from: sourceURL) ?? storyID(from: sourceURL)
                ?? (node["shortcode"] as? String)
                ?? sourceURL.pathComponents.last(where: { $0 != "/" }) else { return nil }
        let owner = node["owner"] as? [String: Any]
        let author = (owner?["username"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Instagram"
        var caption = ""
        if let edges = (node["edge_media_to_caption"] as? [String: Any])?["edges"] as? [[String: Any]],
           let text = edges.first?["node"] as? [String: Any],
           let value = text["text"] as? String {
            caption = plainText(value)
        }
        var media: [SocialPostMediaReference] = []
        guard collectMedia(from: node, into: &media) else { return nil }
        guard !media.isEmpty else { return nil }
        return InstagramPostMedia(
            postID: postID,
            author: author,
            authorAvatarURL: (owner?["profile_pic_url"] as? String).flatMap(URL.init(string:)),
            caption: caption,
            postedAt: (node["taken_at_timestamp"] as? NSNumber).map {
                Date(timeIntervalSince1970: $0.doubleValue)
            },
            media: deduplicate(media)
        )
    }

    private static func captionedEmbedURL(for url: URL) -> URL? {
        guard let code = shortcode(from: url) else { return nil }
        return URL(string: "https://www.instagram.com/p/\(code)/embed/captioned/")
    }

    private static func fetchFromEmbedContext(_ url: URL) async -> InstagramPostMedia? {
        guard let embedURL = captionedEmbedURL(for: url) else { return nil }
        guard let (data, response) = try? await session.data(for: embedRequest(for: embedURL)),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8),
              html.count > 1000 else { return nil }
        return parseEmbedContext(html, sourceURL: url)
    }

    private static func fetchFromEmbed(_ url: URL) async -> InstagramPostMedia? {
        if let media = await fetchFromEmbedContext(url) { return media }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if !components.path.hasSuffix("/") { components.path += "/" }
        components.path += "embed/"
        guard let embedURL = components.url else { return nil }

        guard let (data, response) = try? await session.data(for: embedRequest(for: embedURL)),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8),
              html.count > 1000 else { return nil }

        if let parsed = parseEmbedContext(html, sourceURL: url) {
            return parsed
        }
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

    // MARK: - oEmbed fallback (poster + author + title)

    private static func fetchFromOEmbed(_ url: URL) async -> InstagramPostMedia? {
        var stripped = URLComponents(url: url, resolvingAgainstBaseURL: false)
        stripped?.query = nil
        stripped?.fragment = nil
        guard let canonical = stripped?.url?.absoluteString else { return nil }
        var components = URLComponents(string: "https://www.instagram.com/api/v1/oembed/")!
        components.queryItems = [URLQueryItem(name: "url", value: canonical)]
        guard let requestURL = components.url else { return nil }

        var request = URLRequest(url: requestURL)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        return parseOEmbedResponse(data, sourceURL: url)
    }

    static func parseOEmbedResponse(_ data: Data, sourceURL: URL) -> InstagramPostMedia? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawThumbnail = root["thumbnail_url"] as? String,
              let thumbnailURL = URL(string: rawThumbnail.replacingOccurrences(of: "&amp;", with: "&")),
              let postID = shortcode(from: sourceURL) ?? storyID(from: sourceURL)
                ?? sourceURL.pathComponents.last(where: { $0 != "/" }) else { return nil }
        let author = (root["author_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Instagram"
        return InstagramPostMedia(
            postID: postID,
            author: author,
            authorAvatarURL: nil,
            caption: (root["title"] as? String) ?? "",
            postedAt: nil,
            media: [SocialPostMediaReference(
                kind: .photo,
                url: thumbnailURL,
                thumbnailURL: nil,
                width: integer(root["thumbnail_width"]),
                height: integer(root["thumbnail_height"])
            )]
        )
    }

    // MARK: - Third-party metadata fallback

    /// Instagram walls off logged-out requests long before it stops serving
    /// preview metadata, so a third-party reader sits behind every direct
    /// route. It yields the author, caption, and CDN poster frame — for photo
    /// posts that poster is the media itself — when Instagram returns nothing.
    private static func fetchFromMetadataProvider(_ url: URL) async -> InstagramPostMedia? {
        var components = URLComponents(string: "https://api.microlink.io/")!
        components.queryItems = [
            URLQueryItem(name: "url", value: url.absoluteString),
            URLQueryItem(name: "meta", value: "true")
        ]
        guard let endpoint = components.url else { return nil }
        var request = URLRequest(url: endpoint, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count <= 2 * 1_024 * 1_024 else { return nil }
        return parseMetadataProviderResponse(data, sourceURL: url)
    }

    static func parseMetadataProviderResponse(_ data: Data, sourceURL: URL) -> InstagramPostMedia? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let postID = shortcode(from: sourceURL) ?? storyID(from: sourceURL)
                ?? sourceURL.pathComponents.last(where: { $0 != "/" }) else { return nil }

        // Only Instagram's own CDN counts as post media; anything else is a
        // fallback preview (a login wall or the profile avatar).
        let posterURL = ((payload["image"] as? [String: Any])?["url"] as? String)
            .flatMap(URL.init(string:))
            .flatMap { isCDNURL($0) ? $0 : nil }
        let videoURL = ((payload["video"] as? [String: Any])?["url"] as? String)
            .flatMap(URL.init(string:))
            .flatMap { isCDNURL($0) ? $0 : nil }

        var references: [SocialPostMediaReference] = []
        if let videoURL {
            references.append(SocialPostMediaReference(
                kind: .video,
                url: videoURL,
                thumbnailURL: posterURL,
                width: nil,
                height: nil
            ))
        } else if let posterURL {
            references.append(SocialPostMediaReference(
                kind: .photo,
                url: posterURL,
                thumbnailURL: nil,
                width: nil,
                height: nil
            ))
        }
        guard !references.isEmpty else { return nil }

        let title = (payload["title"] as? String) ?? ""
        let handle = firstCapture(#"\(@([A-Za-z0-9._]+)\)"#, in: title)
        let author = handle
            ?? (payload["author"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? "Instagram"
        return InstagramPostMedia(
            postID: postID,
            author: author,
            authorAvatarURL: nil,
            caption: plainText((payload["description"] as? String) ?? ""),
            postedAt: metadataDate(from: payload["date"] as? String),
            media: deduplicate(references)
        )
    }

    private static func metadataDate(from raw: String?) -> Date? {
        guard let raw else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        return parseDate(raw)
    }

    private static func firstCapture(_ pattern: String, in value: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: value) else { return nil }
        return String(value[range])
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

    private static func embedRequest(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("en-GB,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("max-age=0", forHTTPHeaderField: "Cache-Control")
        request.setValue("none", forHTTPHeaderField: "Sec-Fetch-Site")
        request.setValue("navigate", forHTTPHeaderField: "Sec-Fetch-Mode")
        request.setValue("1", forHTTPHeaderField: "Upgrade-Insecure-Requests")
        request.setValue(genericUserAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        return request
    }

    private static func extractPageMediaURLs(from html: String) -> [URL] {
        let pattern = #"https?://[^\s\"'<>\\]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var urls: [URL] = []
        var seenPaths = Set<String>()
        let range = NSRange(html.startIndex..., in: html)
        for match in regex.matches(in: html, range: range) {
            guard let matchRange = Range(match.range, in: html) else { continue }
            let raw = String(html[matchRange]).trimmingCharacters(in: CharacterSet(charactersIn: ",.;)"))
            guard let url = URL(string: raw), isMediaURL(url) else { continue }
            let ext = url.pathExtension.lowercased()
            guard ["jpg", "jpeg", "png", "webp", "gif", "mp4", "mov", "m4v"].contains(ext) else { continue }
            guard seenPaths.insert((url.host?.lowercased() ?? "") + url.path).inserted else { continue }
            urls.append(url)
        }
        return urls
    }

    private static func isMediaURL(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        guard !host.hasPrefix("static.") else { return false }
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
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func satisfiesMediaRequirement(
        _ media: InstagramPostMedia,
        for url: URL,
        requiresVideo: Bool = false
    ) -> Bool {
        !requiresVideo || media.hasVideo
    }

    static func isVideoPostURL(_ url: URL) -> Bool {
        let parts = url.pathComponents.map { $0.lowercased() }
        return parts.contains("reel") || parts.contains("reels") || parts.contains("tv")
    }

    private static func mediaID(from shortcode: String) -> String? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        var value: UInt64 = 0
        for character in shortcode.prefix(while: { $0 != "?" }) {
            guard let index = alphabet.firstIndex(of: character) else { return nil }
            let digit = UInt64(alphabet.distance(from: alphabet.startIndex, to: index))
            let multiplied = value.multipliedReportingOverflow(by: 64)
            guard !multiplied.overflow else { return nil }
            let added = multiplied.partialValue.addingReportingOverflow(digit)
            guard !added.overflow else { return nil }
            value = added.partialValue
        }
        return String(value)
    }

    private static func lsdToken(in html: String) -> String? {
        let patterns = [#"\["LSD",\[\],\{"token":"([^"]+)""#, #""LSD"\s*:\s*\{"token":"([^"]+)""#]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let range = Range(match.range(at: 1), in: html) else { continue }
            return String(html[range])
        }
        return nil
    }

    private static func jsonArray(in value: String, after start: String.Index) -> String? {
        guard let opening = value[start...].firstIndex(of: "[") else { return nil }
        var depth = 0
        var isInsideString = false
        var isEscaped = false

        for index in value[opening...].indices {
            let character = value[index]
            if isInsideString {
                if isEscaped {
                    isEscaped = false
                } else if character == "\\" {
                    isEscaped = true
                } else if character == "\"" {
                    isInsideString = false
                }
                continue
            }
            if character == "\"" {
                isInsideString = true
            } else if character == "[" {
                depth += 1
            } else if character == "]" {
                depth -= 1
                if depth == 0 {
                    return String(value[opening...index])
                }
            }
        }
        return nil
    }

    static let genericUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

    private static let webGraphQLUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    private static let storiesUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 Instagram 275.0.0.27.98 iPhone"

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
        guard !host.hasPrefix("static.") else { return false }
        return host.contains("cdninstagram") || host.contains("fbcdn")
    }

    private static func deduplicate(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert(($0.host?.lowercased() ?? "") + $0.path).inserted }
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
