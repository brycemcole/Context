import Foundation
import Security

/// Context reaches its own resolver for the posts a platform refuses to hand a
/// logged-out client. Instagram age- and region-gated posts
/// (`geoblock_required`, `gating_type: unappealable`, `MIN_AGE_ACCOUNT`) answer
/// only to an authenticated session, and Tumblr flags sensitive blogs behind a
/// login wall. Instead of keeping those sessions on the phone, Context forwards
/// the request to a self-hosted resolver that owns them and is fronted by a
/// shared access key.
///
/// Nothing here touches the network until both a resolver URL and an access key
/// are set, so anonymous archiving keeps working exactly as before.
enum SocialResolver {
    /// Resolver base URL. Empty by default so no request is attempted until the
    /// user configures their own instance.
    static let baseURLDefaultsKey = "context.instagram.resolver.baseURL"

    /// Prefilled so enabling the resolver only takes pasting its access key.
    static let defaultBaseURL = "https://raspberrypi.tailb962ca.ts.net"

    private static let keychainService = "com.bryce.vault.instagram-resolver"
    private static let keychainAccount = "access-key"

    /// The resolver does several upstream calls and can occasionally wait on a
    /// platform's own rate limiter, so it gets a longer budget than the
    /// anonymous probes.
    private static let requestTimeout: TimeInterval = 45

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = requestTimeout + 15
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpAdditionalHeaders = [
            "Accept": "application/json",
            "Accept-Language": "en-US,en;q=0.9"
        ]
        return URLSession(configuration: config)
    }()

    // MARK: - Configuration

    static var baseURL: URL? {
        // An absent key means "use the default"; an explicitly empty value
        // means the resolver is switched off.
        let stored = UserDefaults.standard.string(forKey: baseURLDefaultsKey) ?? defaultBaseURL
        let raw = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty,
              let url = URL(string: raw),
              url.scheme != nil,
              url.host != nil else { return nil }
        return url
    }

    static var accessKey: String? {
        guard let stored = try? accessKeyFromKeychain() else { return nil }
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// True only when both halves of the configuration are present, so a stale
    /// key or an empty URL never triggers traffic on its own.
    static var isConfigured: Bool { baseURL != nil && accessKey != nil }

    static func saveAccessKey(_ value: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            removeAccessKey()
            return
        }
        let data = Data(trimmed.utf8)
        SecItemDelete(keychainQuery() as CFDictionary)
        let status = SecItemAdd([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
            kSecAttrAccount: keychainAccount,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData: data
        ] as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    static func removeAccessKey() {
        SecItemDelete(keychainQuery() as CFDictionary)
    }

    #if DEBUG
    /// Automation hook: lets a developer seed the resolver configuration when
    /// launching from Xcode or `devicectl device process launch
    /// --environment-variables`, instead of typing the key on the device.
    /// Compiled out of release builds.
    static func applyLaunchOverrides() {
        let environment = ProcessInfo.processInfo.environment
        var seeded = false
        if let key = environment["CONTEXT_IG_RESOLVER_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            try? saveAccessKey(key)
            seeded = true
        }
        if let url = environment["CONTEXT_IG_RESOLVER_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
            UserDefaults.standard.set(url, forKey: baseURLDefaultsKey)
        }
        // With CONTEXT_IG_RESOLVER_PROBE=1 the seeded key is exercised once so
        // the resolver's access log confirms the device is accepted.
        if seeded, environment["CONTEXT_IG_RESOLVER_PROBE"] == "1",
           let probe = URL(string: "https://www.instagram.com/p/CnkVYZ-PiJ2/") {
            Task.detached { _ = await fetchInstagramMedia(for: probe) }
        }
    }
    #else
    static func applyLaunchOverrides() {}
    #endif

    private static func accessKeyFromKeychain() throws -> String? {
        var request = keychainQuery()
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else { return nil }
        return value
    }

    private static func keychainQuery() -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
            kSecAttrAccount: keychainAccount
        ]
    }

    // MARK: - Fetching

    /// Asks the resolver for a post by URL and translates its aiograpi `Media`
    /// payload into Context's media model. Returns nil when the resolver is not
    /// configured or does not answer, so callers keep their anonymous result.
    static func fetchInstagramMedia(for url: URL, matchID: String? = nil) async -> InstagramPostMedia? {
        guard isConfigured,
              let baseURL,
              let accessKey,
              var components = URLComponents(
                url: baseURL.appendingPathComponent("media"),
                resolvingAgainstBaseURL: false
              ) else { return nil }
        components.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
        guard let requestURL = components.url else { return nil }

        var request = URLRequest(url: requestURL)
        // One field covers both deployments: the access-guard in front of the
        // resolver reads `X-Context-Key` and injects the real Instagram session,
        // while a bare resolver treats the same value as `X-Session-ID`.
        request.setValue(accessKey, forHTTPHeaderField: "X-Context-Key")
        request.setValue(accessKey, forHTTPHeaderField: "X-Session-ID")
        request.timeoutInterval = requestTimeout

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        if let reel = InstagramMediaService.parseReelsMediaResponse(
            data,
            reelID: nil,
            matchID: matchID ?? InstagramMediaService.storyMediaID(from: url),
            sourceURL: url
        ) {
            return reel
        }
        return parseMediaResponse(data, sourceURL: url)
    }

    /// Fetches a page through the resolver, which carries the account session
    /// the phone does not hold. Used for platforms whose posts stay public HTML
    /// but are withheld from logged-out visitors, such as a sensitive Tumblr
    /// blog. Returns nil when the resolver is unconfigured or unreachable, so
    /// the caller keeps whatever its own request produced.
    static func fetchPage(for url: URL) async -> String? {
        guard isConfigured,
              let baseURL,
              let accessKey,
              var components = URLComponents(
                url: baseURL.appendingPathComponent("fetch"),
                resolvingAgainstBaseURL: false
              ) else { return nil }
        components.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
        guard let requestURL = components.url else { return nil }

        var request = URLRequest(url: requestURL)
        request.setValue(accessKey, forHTTPHeaderField: "X-Context-Key")
        request.timeoutInterval = requestTimeout

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Parsing

    /// Parses the resolver's payload. It answers with Instagram's private
    /// `{"items": [...]}` envelope, and older aiograpi setups answer with the
    /// media object directly; both are accepted. `media_type` follows
    /// Instagram's convention: 1 photo, 2 video, 8 carousel. Carousels arrive
    /// as `carousel_media` (or `resources`, one entry per slide) and single
    /// posts carry `video_versions`/`video_url` plus `image_versions2` posters.
    static func parseMediaResponse(_ data: Data, sourceURL: URL) -> InstagramPostMedia? {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let root: [String: Any]
        if let items = payload["items"] as? [[String: Any]] {
            guard let first = items.first else { return nil }
            root = first
        } else {
            root = payload
        }
        guard root["pk"] != nil || root["code"] != nil else { return nil }

        let mediaType = integer(root["media_type"]) ?? 1
        let poster = (root["thumbnail_url"] as? String).flatMap(URL.init(string:))
        let resources = (root["carousel_media"] as? [[String: Any]])
            ?? (root["resources"] as? [[String: Any]])
            ?? []

        var references: [SocialPostMediaReference] = []
        var isComplete = true

        if mediaType == 8 || !resources.isEmpty {
            for resource in resources {
                if let reference = mediaReference(from: resource, fallbackPoster: poster) {
                    references.append(reference)
                } else {
                    isComplete = false
                }
            }
            if let expected = integer(root["carousel_media_count"]), expected != references.count {
                isComplete = false
            }
            if references.isEmpty { isComplete = false }
        } else if let reference = mediaReference(from: root, fallbackPoster: nil) {
            references = [reference]
        }

        guard !references.isEmpty else { return nil }

        let user = root["user"] as? [String: Any]
        let author = (user?["username"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Instagram"
        let caption = (root["caption_text"] as? String)
            ?? ((root["caption"] as? [String: Any])?["text"] as? String)
            ?? ""
        let postID = (root["code"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? root["pk"].map { String(describing: $0) }
            ?? sourceURL.pathComponents.last(where: { $0 != "/" })
            ?? "instagram"

        return InstagramPostMedia(
            postID: postID,
            author: author,
            authorAvatarURL: (user?["profile_pic_url"] as? String).flatMap(URL.init(string:)),
            caption: caption,
            postedAt: postedAt(from: root["taken_at"]),
            media: deduplicate(references),
            isComplete: isComplete
        )
    }

    private static func mediaReference(
        from node: [String: Any],
        fallbackPoster: URL?
    ) -> SocialPostMediaReference? {
        let type = integer(node["media_type"]) ?? 1
        let video = videoCandidate(in: node)
        let candidates = imageCandidates(in: node)
        let poster = candidates.first?.url
            ?? (node["thumbnail_url"] as? String).flatMap(URL.init(string:))
            ?? fallbackPoster

        if type == 2 || (type != 1 && video != nil) {
            guard let url = video?.url ?? poster else { return nil }
            return SocialPostMediaReference(
                kind: .video,
                url: url,
                thumbnailURL: poster,
                width: video?.width,
                height: video?.height
            )
        }

        guard let best = candidates.first ?? poster.map({ (url: $0, width: nil, height: nil) }) else {
            return nil
        }
        return SocialPostMediaReference(
            kind: .photo,
            url: best.url,
            thumbnailURL: nil,
            width: best.width,
            height: best.height,
            alternateURLs: Array(candidates.dropFirst().prefix(3).map(\.url))
        )
    }

    /// The widest published video rendition. Instagram's private endpoint lists
    /// them under `video_versions`; some responses carry a single `video_url`.
    private static func videoCandidate(in node: [String: Any]) -> (url: URL, width: Int?, height: Int?)? {
        if let versions = node["video_versions"] as? [[String: Any]] {
            let ranked = versions.compactMap { item -> (url: URL, width: Int?, height: Int?)? in
                guard let raw = item["url"] as? String, let url = URL(string: raw) else { return nil }
                return (url, integer(item["width"]), integer(item["height"]))
            }
            if let best = ranked.max(by: { ($0.width ?? 0) < ($1.width ?? 0) }) { return best }
        }
        if let raw = node["video_url"] as? String, let url = URL(string: raw) {
            return (url, nil, nil)
        }
        return nil
    }

    /// Every image URL the node publishes, widest first. Instagram ships one URL
    /// per resolution tier, and a single tier routinely 403s while its siblings
    /// still serve the same bytes.
    private static func imageCandidates(in node: [String: Any]) -> [(url: URL, width: Int?, height: Int?)] {
        var candidates: [(url: URL, width: Int?, height: Int?)] = []
        if let versions = node["image_versions2"] as? [String: Any],
           let list = versions["candidates"] as? [[String: Any]] {
            for item in list {
                guard let raw = item["url"] as? String, let url = URL(string: raw) else { continue }
                candidates.append((url, integer(item["width"]), integer(item["height"])))
            }
        }
        if candidates.isEmpty,
           let raw = node["display_url"] as? String,
           let url = URL(string: raw) {
            candidates.append((url, integer(node["original_width"]), integer(node["original_height"])))
        }
        return candidates.sorted { ($0.width ?? 0) > ($1.width ?? 0) }
    }

    private static func postedAt(from value: Any?) -> Date? {
        if let number = value as? NSNumber {
            return Date(timeIntervalSince1970: number.doubleValue)
        }
        guard let raw = value as? String, !raw.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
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
}
