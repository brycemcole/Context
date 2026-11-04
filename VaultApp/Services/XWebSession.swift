import Foundation
import WebKit

struct XWebPageRequest: Codable, Equatable, Sendable {
    let url: String
    let headers: [String: String]
    let cursor: String

    var nextURL: URL? {
        guard var components = URLComponents(string: url), components.scheme == "https",
              ["x.com", "www.x.com", "api.x.com", "twitter.com", "api.twitter.com"].contains(components.host),
              components.path.contains("/graphql/") else { return nil }
        var items = (components.percentEncodedQueryItems ?? []).map { item in
            URLQueryItem(name: item.name.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? item.name,
                value: item.value.flatMap { $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding })
        }
        guard let index = items.firstIndex(where: { $0.name == "variables" }),
              let data = items[index].value?.data(using: .utf8),
              var variables = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        variables["cursor"] = cursor
        guard let encoded = try? JSONSerialization.data(withJSONObject: variables, options: [.sortedKeys]),
              let value = String(data: encoded, encoding: .utf8) else { return nil }
        items[index].value = value
        components.queryItems = items
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }
}

struct XWebPage: Sendable {
    let posts: [XWebPost]
    let cursor: String?
    let hasTimeline: Bool

    nonisolated static func parse(_ data: Data, relatedOnly: Bool = false, profileHandle: String? = nil) throws -> Self {
        let root = try JSONSerialization.jsonObject(with: data)
        var posts: [XWebPost] = []
        let instructions = timelineInstructions(in: root)
        var cursor: String?
        var terminated = false
        for instruction in instructions ?? [] {
            if instruction["type"] as? String == "TimelineTerminateTimeline", instruction["direction"] as? String == "Bottom" { terminated = true }
            var entries = instruction["entries"] as? [[String: Any]] ?? []
            if let entry = instruction["entry"] as? [String: Any] { entries.append(entry) }
            for entry in entries {
                guard let content = entry["content"] as? [String: Any] else { continue }
                if content["cursorType"] as? String == "Bottom" || (entry["entryId"] as? String)?.hasPrefix("cursor-bottom-") == true {
                    cursor = content["value"] as? String
                }
            }
        }
        var budget = 25_000
        func visit(_ node: Any, depth: Int = 0, retweeted: Bool = false, pinned: Bool = false) {
            guard depth < 45, budget > 0 else { return }
            budget -= 1
            if let list = node as? [Any] { list.forEach { visit($0, depth: depth + 1, retweeted: retweeted, pinned: pinned) }; return }
            guard let object = node as? [String: Any] else { return }
            let legacy = object["legacy"] as? [String: Any]
            let isPinned = pinned || object["type"] as? String == "TimelinePinEntry"
            let isRetweet = retweeted || legacy?["retweeted_status_result"] != nil || object["retweeted_status_result"] != nil
            if let legacy = object["legacy"] as? [String: Any], let id = object["rest_id"] as? String {
                let core = object["core"] as? [String: Any] ?? [:]
                let users = core["user_results"] as? [String: Any] ?? [:]
                let user = users["result"] as? [String: Any] ?? [:]
                let userLegacy = user["legacy"] as? [String: Any] ?? [:]
                let userCore = user["core"] as? [String: Any] ?? [:]
                let capturedHandle = (userLegacy["screen_name"] ?? userCore["screen_name"]) as? String
                let hasMedia = !((legacy["extended_entities"] as? [String: Any])?["media"] as? [Any] ?? []).isEmpty
                    || !((legacy["entities"] as? [String: Any])?["media"] as? [Any] ?? []).isEmpty
                if let handle = capturedHandle ?? profileHandle, capturedHandle != nil || hasMedia {
                    let note = object["note_tweet"] as? [String: Any]
                    let noteResult = (note?["note_tweet_results"] as? [String: Any])?["result"] as? [String: Any]
                    let text = (noteResult?["text"] ?? legacy["full_text"]) as? String ?? ""
                    do {
                        let extended = legacy["extended_entities"] as? [String: Any] ?? [:]
                        let entities = legacy["entities"] as? [String: Any] ?? [:]
                        var seen = Set<String>()
                        let sources = ((extended["media"] as? [[String: Any]] ?? []) + (entities["media"] as? [[String: Any]] ?? [])).filter {
                            guard let key = ($0["id_str"] ?? $0["media_key"] ?? $0["media_url_https"] ?? $0["media_url"]) as? String else { return false }
                            return seen.insert(key).inserted
                        }
                        let media: [XWebPost.Media] = sources.prefix(16).compactMap { item in
                            guard let raw = (item["media_url_https"] ?? item["media_url"]) as? String,
                                  let thumbnail = URL(string: raw.replacingOccurrences(of: "http:", with: "https:")) else { return nil }
                            let video = item["video_info"] as? [String: Any]
                            let kind = item["type"] as? String ?? (video == nil ? "photo" : "video")
                            let variants = (video?["variants"] as? [[String: Any]] ?? []).filter { $0["content_type"] as? String == "video/mp4" }
                                .sorted { ($0["bitrate"] as? Int ?? 0) > ($1["bitrate"] as? Int ?? 0) }
                            let videoURL = (variants.first?["url"] as? String).flatMap(URL.init(string:))
                            guard kind == "photo" || videoURL != nil else { return nil }
                            let dimensions = item["original_info"] as? [String: Any]
                            return .init(kind: kind == "photo" ? "photo" : kind == "animated_gif" ? "animatedGIF" : "video",
                                         url: kind == "photo" ? thumbnail : videoURL!, thumbnail: thumbnail,
                                         width: dimensions?["width"] as? Int, height: dimensions?["height"] as? Int,
                                         id: (item["id_str"] ?? item["media_key"]) as? String)
                        }
                        let avatar = user["avatar"] as? [String: Any]
                        let avatarURL = ((userLegacy["profile_image_url_https"] ?? avatar?["image_url"]) as? String).flatMap(URL.init(string:))
                        let post = XWebPost(id: id, author: (userLegacy["name"] ?? userCore["name"]) as? String ?? handle,
                            handle: handle, text: text, avatar: avatarURL, date: legacy["created_at"] as? String,
                            media: media, incompleteMedia: sources.count != media.count || capturedHandle == nil || (noteResult?["text"] == nil && legacy["full_text"] == nil), isRetweet: isRetweet, isPinned: isPinned)
                        if XWebSession.isValid(post) { posts.append(post) }
                    }
                }
            }
            object.values.forEach { visit($0, depth: depth + 1, retweeted: isRetweet, pinned: isPinned) }
        }
        if relatedOnly {
            let entries = (instructions ?? []).flatMap { instruction -> [[String: Any]] in
                var entries = instruction["entries"] as? [[String: Any]] ?? []
                if let entry = instruction["entry"] as? [String: Any] { entries.append(entry) }
                return entries
            }.filter { ($0["entryId"] as? String)?.lowercased().hasPrefix("tweetdetailrelatedtweets") == true }
            visit(entries)
        } else { visit(root) }
        return Self(posts: posts, cursor: terminated || relatedOnly ? nil : cursor, hasTimeline: instructions != nil)
    }

    nonisolated private static func timelineInstructions(in root: Any) -> [[String: Any]]? {
        if let object = root as? [String: Any], let data = object["data"] as? [String: Any],
           let bookmarks = data["bookmark_timeline_v2"] as? [String: Any],
           let timeline = bookmarks["timeline"] as? [String: Any], let instructions = timeline["instructions"] as? [[String: Any]] {
            return instructions
        }
        var budget = 5_000
        func find(_ node: Any, depth: Int = 0) -> [[String: Any]]? {
            guard depth < 25, budget > 0 else { return nil }
            budget -= 1
            if let object = node as? [String: Any] {
                if let instructions = object["instructions"] as? [[String: Any]] { return instructions }
                for key in object.keys.sorted() where !["legacy", "core", "tweet_results", "user_results", "quoted_status_result"].contains(key) {
                    if let found = find(object[key]!, depth: depth + 1) { return found }
                }
            } else if let list = node as? [Any] {
                for item in list { if let found = find(item, depth: depth + 1) { return found } }
            }
            return nil
        }
        return find(root)
    }

}

struct XWebPost: Codable, Identifiable, Equatable, Sendable {
    struct Media: Codable, Equatable, Sendable {
        let kind: String
        let url: URL
        let thumbnail: URL?
        let width: Int?
        let height: Int?
        var id: String? = nil

        var identity: String {
            let source = kind == "photo" ? url : (thumbnail ?? url)
            let path = source.host == "pbs.twimg.com" && source.path.hasPrefix("/media/")
                ? source.deletingPathExtension().path : source.path
            return (source.host ?? "") + path
        }
    }

    let id: String
    let author: String
    let handle: String
    let text: String
    let avatar: URL?
    let date: String?
    let media: [Media]
    var incompleteMedia: Bool? = nil
    var isRetweet: Bool? = nil
    var isPinned: Bool? = nil

    var sourceURL: URL { URL(string: "https://x.com/\(handle)/status/\(id)")! }

    var metadata: TweetLinkMetadata {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE MMM dd HH:mm:ss Z yyyy"
        return TweetLinkMetadata(
            author: author, handle: handle, text: text,
            imageURL: media.first?.thumbnail ?? media.first?.url, avatarURL: avatar,
            sourceURL: sourceURL, postedAt: date.flatMap(formatter.date(from:)),
            media: media.map {
                SocialPostMediaReference(kind: SocialPostMediaKind(rawValue: $0.kind) ?? .photo,
                                         url: $0.url, thumbnailURL: $0.thumbnail,
                                         width: $0.width, height: $0.height)
            }
        )
    }

    func previewArchive() -> LoadedSocialPostArchive {
        let resources = SocialPostRemoteResources()
        let references = metadata.media
        let media = references.enumerated().map { index, item in
            let document = SocialPostArchiveDocument.Media(id: index, kind: item.kind, path: "media/\(index)",
                sourceURL: item.url.absoluteString, contentTypeIdentifier: item.kind == .photo ? "public.image" : "public.movie",
                byteCount: 0, width: item.width, height: item.height)
            return LoadedSocialPostArchive.Media(metadata: document, fileURL: item.url, remoteResources: resources)
        }
        let document = SocialPostArchiveDocument(version: 1, platform: "X", sourceURL: sourceURL.absoluteString, postID: id,
            author: .init(displayName: author, handle: handle, profileURL: "https://x.com/\(handle)", avatarPath: nil),
            text: text, postedAt: metadata.postedAt, media: media.map(\.metadata))
        return LoadedSocialPostArchive(document: document, avatarURL: avatar, media: media,
            extractionRoot: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), remoteResources: resources)
    }
}

enum XWebRoute: Equatable {
    case login, timeline, bookmarks, profile(String), profileVideos(String), search(String), post(URL), related(URL)

    var profileHandle: String? {
        switch self {
        case .profile(let handle), .profileVideos(let handle): handle
        default: nil
        }
    }

    nonisolated static func handle(_ input: String) -> String? {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: value), let host = url.host {
            guard ["x.com", "www.x.com", "twitter.com", "www.twitter.com"].contains(host.lowercased()) else { return nil }
            value = url.pathComponents.dropFirst().first ?? ""
        }
        if value.hasPrefix("@") { value.removeFirst() }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_")
        guard (1...15).contains(value.count), value.unicodeScalars.allSatisfy(allowed.contains),
              !["home", "search", "i", "explore", "settings", "intent", "login", "logout", "notifications", "messages"].contains(value.lowercased()) else { return nil }
        return value
    }

    var url: URL {
        switch self {
        case .login: URL(string: "https://x.com/i/flow/login")!
        case .timeline: URL(string: "https://x.com/home")!
        case .bookmarks: URL(string: "https://x.com/i/bookmarks")!
        case .profile(let handle): URL(string: "https://x.com/\(Self.handle(handle) ?? "i")/media?filter=photo")!
        case .profileVideos(let handle): URL(string: "https://x.com/\(Self.handle(handle) ?? "i")/media")!
        case .search(let query):
            Self.searchURL(query)
        case .post(let url), .related(let url): url
        }
    }

    private static func searchURL(_ query: String) -> URL {
        var components = URLComponents(string: "https://x.com/search")!
        components.queryItems = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "f", value: "media")]
        return components.url!
    }
}

@MainActor
final class XRelatedMediaCache {
    struct Snapshot {
        let posts: [XWebPost]
        let route: XWebRoute
        let savedAt: Date
    }

    static let shared = XRelatedMediaCache()
    private var snapshots: [String: Snapshot] = [:]
    private var order: [String] = []
    private(set) var generation = UUID()

    func snapshot(for id: String, now: Date = Date()) -> Snapshot? {
        guard let snapshot = snapshots[id] else { return nil }
        guard now.timeIntervalSince(snapshot.savedAt) < 6 * 60 * 60 else {
            snapshots[id] = nil
            order.removeAll { $0 == id }
            return nil
        }
        order.removeAll { $0 == id }
        order.append(id)
        return snapshot
    }

    func store(_ posts: [XWebPost], route: XWebRoute, for id: String, now: Date = Date()) {
        guard !posts.isEmpty else { return }
        snapshots[id] = Snapshot(posts: Array(posts.prefix(200)), route: route, savedAt: now)
        order.removeAll { $0 == id }
        order.append(id)
        while order.count > 32 { snapshots[order.removeFirst()] = nil }
    }

    func clear() {
        snapshots.removeAll()
        order.removeAll()
        generation = UUID()
    }
}

@MainActor
final class XWebSession: NSObject, ObservableObject, WKNavigationDelegate {
    static let dataStore = WKWebsiteDataStore(forIdentifier: UUID(uuidString: "6455F733-0B93-49CA-9754-D365631BF35E")!)
    private static let paginationSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()
    @Published private(set) var posts: [XWebPost] = []
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    @Published private(set) var signedIn = false
    @Published private(set) var needsLogin = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var paginationMessage: String?
    private var loadMoreTask: Task<Void, Never>?
    private var generation = UUID()
    private(set) var nextPage: XWebPageRequest?
    private var reachedEnd = false
    private var nativePaginationStarted = false
    private var loadedPages = Set<URL>()
    private var lastPageRequest: XWebPageRequest?
    private var lastPageRequestAt: ContinuousClock.Instant?
    private var relatedCacheID: String?
    private var relatedCacheGeneration: UUID?
    private var restoredRelatedMedia = false
    private var resumeRelatedPagination: Bool?
    private static var relatedAccountID: String?
    private let relatedCache: XRelatedMediaCache
    private let pageInterval: Duration
    private let pageLoader: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private(set) var route: XWebRoute = .login
    let webView: WKWebView

    override convenience init() {
        self.init(pageLoader: { request in
            let (data, response) = try await XWebSession.paginationSession.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (data, response)
        })
    }

    init(pageInterval: Duration = .seconds(1), relatedCache: XRelatedMediaCache = .shared, pageLoader: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.relatedCache = relatedCache
        self.pageInterval = pageInterval
        self.pageLoader = pageLoader
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Self.dataStore
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.userContentController.addUserScript(WKUserScript(source: Self.captureScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        configuration.userContentController.add(XWebMessageHandler(owner: self), name: "contextX")
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = WebPageMediaCaptureService.userAgent
        #if DEBUG
        webView.isInspectable = true
        #endif
    }

    static func hasLogin() async -> Bool {
        await dataStore.httpCookieStore.allCookies().contains {
            $0.name == "auth_token" && ["x.com", ".x.com", "twitter.com", ".twitter.com"].contains($0.domain)
                && ($0.expiresDate.map { $0 > Date() } ?? true)
        }
    }

    func refreshLogin() async {
        signedIn = await Self.hasLogin()
        let account = await Self.dataStore.httpCookieStore.allCookies().first {
            $0.name == "ds_user_id" && ["x.com", ".x.com", "twitter.com", ".twitter.com"].contains($0.domain)
        }?.value
        if !signedIn || Self.relatedAccountID != account {
            relatedCache.clear()
            Self.relatedAccountID = account
        }
    }

    @discardableResult
    func openRelated(_ url: URL) -> Bool {
        if restoreRelated(url) { return true }
        navigate(.related(url), url: XWebRoute.related(url).url, preservingPosts: false, profileSearch: false)
        return false
    }

    func restoreRelated(_ url: URL) -> Bool {
        relatedCacheID = TweetMetadataService.statusID(in: url)
        relatedCacheGeneration = relatedCache.generation
        if let id = relatedCacheID, let cached = relatedCache.snapshot(for: id) {
            route = cached.route
            posts = cached.posts
            restoredRelatedMedia = true
            return true
        }
        route = .related(url)
        return false
    }

    func openRelatedAuthorMedia(_ handle: String) {
        let route = XWebRoute.search("from:\(handle)")
        navigate(route, url: route.url, preservingPosts: false, profileSearch: false)
    }

    private static func scriptString(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }

    func open(_ route: XWebRoute) {
        relatedCacheID = nil
        relatedCacheGeneration = nil
        navigate(route, url: route.url, preservingPosts: false, profileSearch: false)
    }

    func searchOlderProfileMedia() {
        guard let handle = route.profileHandle, !isLoading, !isLoadingMore,
              let url = Self.olderProfileSearchURL(handle: handle, posts: posts, videos: route == .profileVideos(handle)) else { return }
        navigate(route, url: url, preservingPosts: true, profileSearch: true)
    }

    static func olderProfileSearchURL(handle: String, posts: [XWebPost], videos: Bool = false) -> URL? {
        guard let handle = XWebRoute.handle(handle) else { return nil }
        let oldest = posts.filter {
            $0.handle.caseInsensitiveCompare(handle) == .orderedSame && $0.isPinned != true && $0.isRetweet != true
        }.compactMap { UInt64($0.id) }.min()
        var query = "from:\(handle) \(videos ? "filter:videos" : "filter:images")"
        if let oldest, oldest > 0 { query += " max_id:\(oldest - 1)" }
        var components = URLComponents(string: "https://x.com/search")!
        components.queryItems = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "f", value: "live")]
        return components.url
    }

    private func navigate(_ route: XWebRoute, url: URL, preservingPosts: Bool, profileSearch: Bool) {
        restoredRelatedMedia = false
        resumeRelatedPagination = nil
        loadMoreTask?.cancel()
        generation = UUID()
        webView.configuration.userContentController.removeAllUserScripts()
        let relatedMode: Bool
        if case .related = route { relatedMode = true } else { relatedMode = false }
        let profileHandle: String
        if let handle = route.profileHandle { profileHandle = Self.scriptString(handle) } else { profileHandle = "null" }
        let script = "window.__contextXProfileSearch = \(profileSearch ? "true" : "false"); window.__contextXProfileHandle = \(profileHandle); window.__contextXRelatedMode = \(relatedMode ? "true" : "false"); window.__contextXGeneration = '\(generation.uuidString)'; window.__contextXBookmarkMode = \(route == .bookmarks ? "true" : "false");\n" + Self.captureScript
        webView.configuration.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        isLoadingMore = false
        nextPage = nil
        reachedEnd = false
        nativePaginationStarted = false
        loadedPages = []
        lastPageRequest = nil
        lastPageRequestAt = nil
        paginationMessage = nil
        self.route = route
        if !preservingPosts { posts = [] }
        error = nil
        needsLogin = false
        isLoading = true
        webView.load(URLRequest(url: url))
    }

    func loadMore(includeRetweets: Bool = true) {
        if restoredRelatedMedia {
            navigate(route, url: route.url, preservingPosts: true, profileSearch: false)
            resumeRelatedPagination = includeRetweets
            return
        }
        let profileHandle = route.profileHandle
        guard !isLoadingMore, !isLoading else { return }
        guard !reachedEnd else { paginationMessage = "No more media was returned by X."; return }
        error = nil
        paginationMessage = nil
        isLoadingMore = true
        let token = generation
        let previous = Set(XGalleryItem.items(from: posts, includeRetweets: includeRetweets, profileHandle: profileHandle).map(\.id))
        loadMoreTask = Task { [weak self] in
            guard let self else { return }
            defer { if generation == token { isLoadingMore = false } }
            var webAttempts = 0
            var browserRetries = Set<URL>()
            while !Task.isCancelled, token == generation {
                do {
                    if let page = nextPage, let url = page.nextURL {
                        nativePaginationStarted = true
                        let useBrowser = loadedPages.contains(url)
                        let requestPage = useBrowser ? (lastPageRequest ?? page) : page
                        guard let requestURL = requestPage.nextURL else { throw URLError(.badURL) }
                        if useBrowser, !browserRetries.insert(requestURL).inserted {
                            paginationMessage = "X is not returning older posts right now. Your loaded media is kept. Try Load More Media again later."
                            return
                        }
                        if let lastPageRequestAt {
                            try await ContinuousClock().sleep(until: lastPageRequestAt.advanced(by: pageInterval))
                        }
                        guard token == generation, !Task.isCancelled else { return }
                        lastPageRequestAt = .now
                        let (data, response) = try await fetchPage(requestPage, usingBrowser: useBrowser)
                        guard token == generation, !Task.isCancelled else { return }
                        if response.statusCode == 429 {
                            paginationMessage = "X is limiting requests. Wait a few minutes, then try Load More Media again."
                            return
                        }
                        guard (200..<300).contains(response.statusCode) else { throw URLError(.badServerResponse) }
                        let relatedOnly: Bool
                        if case .related = route { relatedOnly = true } else { relatedOnly = false }
                        let result = try await Task.detached { try XWebPage.parse(data, relatedOnly: relatedOnly, profileHandle: profileHandle) }.value
                        guard token == generation, !Task.isCancelled else { return }
                        guard result.hasTimeline else { throw URLError(.cannotParseResponse) }
                        loadedPages.insert(requestURL)
                        lastPageRequest = requestPage
                        merge(result.posts)
                        nextPage = result.cursor.map { XWebPageRequest(url: requestPage.url, headers: requestPage.headers, cursor: $0) }
                        reachedEnd = nextPage == nil
                        if !Set(XGalleryItem.items(from: posts, includeRetweets: includeRetweets, profileHandle: profileHandle).map(\.id)).subtracting(previous).isEmpty { return }
                        if nextPage == nil {
                            paginationMessage = "No more media was returned by X."
                            return
                        }
                        continue
                    }
                    guard webAttempts < 4 else {
                        paginationMessage = "No additional media arrived from X. Open the X page to check the feed."
                        return
                    }
                    webAttempts += 1
                    let advanced = try await webView.callAsyncJavaScript("return await " + Self.loadMoreScript,
                        arguments: [:], in: nil, contentWorld: .page) as? Bool ?? false
                    if !advanced {
                        paginationMessage = "Open the X page to sign in or continue loading bookmarks and posts."
                        return
                    }
                    for _ in 0..<12 {
                        try await Task.sleep(for: .milliseconds(250))
                        guard token == generation else { return }
                        if !Set(XGalleryItem.items(from: posts, includeRetweets: includeRetweets, profileHandle: profileHandle).map(\.id)).subtracting(previous).isEmpty { return }
                    }
                } catch {
                    if !Task.isCancelled { paginationMessage = "X could not load more media. Open the X page to continue." }
                    return
                }
            }
        }
    }

    private func fetchPage(_ page: XWebPageRequest, usingBrowser: Bool) async throws -> (Data, HTTPURLResponse) {
        guard let url = page.nextURL else { throw URLError(.badURL) }
        if usingBrowser {
            let result = try await webView.callAsyncJavaScript("return await window.__contextXReadPage(page);",
                arguments: ["page": ["url": page.url, "headers": page.headers, "cursor": page.cursor]], in: nil, contentWorld: .page)
            guard let object = result as? [String: Any], let status = object["status"] as? Int,
                  let body = object["body"] as? String, let data = body.data(using: .utf8),
                  let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else { throw URLError(.cannotParseResponse) }
            return (data, response)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        for (name, value) in page.headers where !["cookie", "host", "content-length", "connection"].contains(name.lowercased()) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let cookies = await Self.dataStore.httpCookieStore.allCookies().filter { cookie in
            let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
            return url.host == domain || (cookie.domain.hasPrefix(".") && url.host?.hasSuffix("." + domain) == true)
        }
        for (name, value) in HTTPCookie.requestHeaderFields(with: cookies) { request.setValue(value, forHTTPHeaderField: name) }
        if let csrf = cookies.first(where: { $0.name == "ct0" }) { request.setValue(csrf.value, forHTTPHeaderField: "x-csrf-token") }
        request.setValue(WebPageMediaCaptureService.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://x.com/", forHTTPHeaderField: "Referer")
        return try await pageLoader(request)
    }

    func stopLoading() {
        resumeRelatedPagination = nil
        loadMoreTask?.cancel()
        webView.stopLoading()
        isLoadingMore = false
        isLoading = false
    }

    static let loadMoreScript = #"""
    (async () => {
      const replayed = typeof window.__contextXLoadMore === 'function' && await window.__contextXLoadMore();
      const root = document.scrollingElement || document.documentElement;
      const candidates = [root, ...document.querySelectorAll('main, [role="main"], main div, [role="main"] div')];
      const scrollable = [...new Set(candidates)].filter(e => {
        const style = getComputedStyle(e);
        return e.clientHeight > 80 && e.scrollHeight > e.clientHeight + 5 &&
          (e === root || /auto|scroll/.test(style.overflowY));
      });
      for (const element of scrollable) {
        element.scrollTop = Math.max(0, element.scrollHeight - element.clientHeight - 80);
        element.dispatchEvent(new Event('scroll', {bubbles:true}));
        requestAnimationFrame(() => {
          element.scrollTop = element.scrollHeight;
          element.dispatchEvent(new Event('scroll', {bubbles:true}));
          window.dispatchEvent(new Event('scroll'));
        });
      }
      return replayed || scrollable.length > 0;
    })();
    """#

    func clearSession() async {
        relatedCache.clear()
        Self.relatedAccountID = nil
        loadMoreTask?.cancel()
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
        posts = []
        nextPage = nil
        await Self.dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        signedIn = false
        open(.login)
    }

    func receive(_ message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              let host = message.frameInfo.request.url?.host, ["x.com", "www.x.com"].contains(host),
              let raw = message.body as? String, raw.utf8.count <= 2_000_000,
              let data = raw.data(using: .utf8),
              let batch = try? JSONDecoder().decode(CapturedBatch.self, from: data),
              batch.generation == generation.uuidString else { return }
        merge(batch.posts, nextPage: batch.nextPage)
    }

    private struct CapturedBatch: Decodable {
        let generation: String
        let posts: [XWebPost]
        let nextPage: XWebPageRequest?
    }

    func merge(_ incoming: [XWebPost], nextPage page: XWebPageRequest? = nil) {
        // The web page can keep emitting its old cursor after native requests have advanced.
        if !nativePaginationStarted, let page, page.nextURL != nil { nextPage = page; reachedEnd = false }
        if incoming.contains(where: Self.isValid) { isLoading = false }
        var merged = posts
        var indices = Dictionary(uniqueKeysWithValues: merged.enumerated().map { ($0.element.id, $0.offset) })
        for post in incoming where Self.isValid(post) {
            if let index = indices[post.id] {
                if post.incompleteMedia != true { merged[index] = post }
                else if merged[index].incompleteMedia == true || merged[index].media.isEmpty {
                    let existing = merged[index]
                    var seen = Set<String>()
                    let media = (existing.media + post.media).filter { seen.insert($0.identity).inserted }
                    merged[index] = XWebPost(id: post.id, author: existing.author, handle: existing.handle,
                                           text: existing.text.isEmpty ? post.text : existing.text,
                                           avatar: existing.avatar ?? post.avatar, date: existing.date ?? post.date,
                                           media: media, incompleteMedia: true, isRetweet: existing.isRetweet ?? post.isRetweet, isPinned: existing.isPinned == true || post.isPinned == true)
                }
            } else {
                indices[post.id] = merged.count
                merged.append(post)
            }
        }
        if posts != merged { posts = merged }
        if let id = relatedCacheID, relatedCacheGeneration == relatedCache.generation,
           posts.contains(where: { $0.id != id && !$0.media.isEmpty }) {
            relatedCache.store(posts, route: route, for: id)
        }
        loadProfileMediaIfEmpty()
    }

    // X can answer a profile media tab with a page of cursors only; follow it instead of showing an empty gallery.
    private func loadProfileMediaIfEmpty() {
        guard route.profileHandle != nil, !nativePaginationStarted, !isLoading, !isLoadingMore, nextPage != nil,
              XGalleryItem.items(from: posts).isEmpty else { return }
        loadMore()
    }

    nonisolated static func isValid(_ post: XWebPost) -> Bool {
        guard !post.id.isEmpty, post.id.allSatisfy(\.isNumber), XWebRoute.handle(post.handle) != nil,
              post.media.count <= 16 else { return false }
        for item in post.media {
            guard ["photo", "video", "animatedGIF"].contains(item.kind), validMediaURL(item.url) else { return false }
            if let thumbnail = item.thumbnail, !validMediaURL(thumbnail) { return false }
        }
        return true
    }

    nonisolated private static func validMediaURL(_ url: URL) -> Bool {
        url.scheme == "https" && (url.host == "pbs.twimg.com" || url.host == "video.twimg.com")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        needsLogin = webView.url?.path.contains("/flow/login") == true || webView.url?.path == "/login"
        loadProfileMediaIfEmpty()
        if let includeRetweets = resumeRelatedPagination {
            resumeRelatedPagination = nil
            if !needsLogin { loadMore(includeRetweets: includeRetweets) }
        }
        Task { await refreshLogin() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isLoading = false
        error = "X stopped loading. Reload the page to continue."
    }

    private func failed(_ failure: Error) {
        guard (failure as NSError).code != NSURLErrorCancelled else { return }
        isLoading = false
        error = "X could not be loaded. Check your connection and reload the page."
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .cancel }
        guard ["https", "about"].contains(url.scheme) else { return .cancel }
        if navigationAction.targetFrame == nil {
            webView.load(URLRequest(url: url))
            return .cancel
        }
        return .allow
    }

    static func metadata(for url: URL) async -> TweetLinkMetadata? {
        guard await hasLogin(), let statusID = TweetMetadataService.statusID(in: url), !Task.isCancelled else { return nil }
        let session = XWebSession()
        session.open(.post(URL(string: "https://x.com/i/status/\(statusID)")!))
        defer { session.webView.stopLoading() }
        for attempt in 0..<80 {
            if Task.isCancelled || session.error != nil || session.needsLogin { return nil }
            if let post = session.posts.first(where: { $0.id == statusID }), post.incompleteMedia != true,
               !post.media.isEmpty || (attempt >= 8 && !session.isLoading) { return post.metadata }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return nil }
        }
        return nil
    }

    // Observe the page's own responses so its current queries, permissions, and pagination stay with X.
    static let captureScript = #"""
    (() => {
      if (location.hostname !== 'x.com' && location.hostname !== 'www.x.com') return;
      let nextPage = null;
      let replaying = false;
      const usedCursors = new Set();
      const latestRequests = new Map();
      const timelineInstructions = root => {
        const bookmarks = root?.data?.bookmark_timeline_v2?.timeline?.instructions;
        if (Array.isArray(bookmarks)) return bookmarks;
        let budget = 5000;
        const find = (node, depth=0) => {
          if (!node || typeof node !== 'object' || depth >= 25 || --budget < 0) return null;
          if (Array.isArray(node.instructions)) return node.instructions;
          for (const key of Object.keys(node).sort()) {
            if (['legacy','core','tweet_results','user_results','quoted_status_result'].includes(key)) continue;
            const found = find(node[key],depth+1);
            if (found) return found;
          }
          return null;
        };
        return find(root);
      };
      const isTimeline = value => /\/(?:[^/?]*(?:Bookmark|History)[^/?]*|UserMedia|User(?:Photo|Video)Timeline|UserTweets[^/?]*|HomeTimeline|HomeLatestTimeline|SearchTimeline)(?:\?|$)/i.test(value || '');
      const emit = (root, request) => {
        if (window.__contextXProfileHandle && request && !/\/(?:UserMedia|User(?:Photo|Video)Timeline|UserTweets[^/?]*)(?:\?|$)/.test(request.url || '') &&
            !(window.__contextXProfileSearch && /\/SearchTimeline(?:\?|$)/.test(request.url || ''))) return;
        if (window.__contextXRelatedMode && request && !/\/TweetDetail(?:\?|$)/.test(request.url || '')) return;
        if (window.__contextXBookmarkMode && !/^\/i\/(bookmarks|history)(\/|$)/.test(location.pathname)) return;
        const posts = new Map();
        let bottomCursor = null;
        let terminated = false;
        for (const instruction of timelineInstructions(root) || []) {
          if (instruction.type === 'TimelineTerminateTimeline' && instruction.direction === 'Bottom') terminated = true;
          for (const entry of [...(instruction.entries || []), ...(instruction.entry ? [instruction.entry] : [])]) {
            if (entry.content?.cursorType === 'Bottom' || entry.entryId?.startsWith('cursor-bottom-')) bottomCursor = entry.content?.value || null;
          }
        }
        if (terminated) bottomCursor = null;
        let budget = 25000;
        function visit(node, depth = 0, retweeted = false, pinned = false) {
          if (!node || typeof node !== 'object' || depth > 45 || --budget < 0) return;
          const t = node.legacy;
          const isPinned = pinned || node.type === 'TimelinePinEntry';
          const isRetweet = retweeted || !!t?.retweeted_status_result || !!node.retweeted_status_result;
          const user = node.core?.user_results?.result;
          const u = user?.legacy;
          const capturedHandle = u?.screen_name || user?.core?.screen_name;
          const handle = capturedHandle || window.__contextXProfileHandle;
          const hasMedia = !!(t?.extended_entities?.media?.length || t?.entities?.media?.length);
          const name = u?.name || user?.core?.name;
          const text = node.note_tweet?.note_tweet_results?.result?.text || t?.full_text;
          if (t && /^\d+$/.test(node.rest_id || '') && handle && (capturedHandle || hasMedia)) {
            const seenMedia = new Set();
            const sources = [...(t.extended_entities?.media || []), ...(t.entities?.media || [])].filter(m => {
              const key = m.id_str || m.media_key || m.media_url_https || m.media_url;
              if (!key || seenMedia.has(key)) return false;
              seenMedia.add(key); return true;
            });
            const media = sources.slice(0,16).flatMap(m => {
              const thumb = m.media_url_https || m.media_url?.replace(/^http:/,'https:');
              if (!thumb) return [];
              const type = m.type || (m.video_info ? 'video' : 'photo');
              const variants = (m.video_info?.variants || []).filter(v => v.content_type === 'video/mp4' && v.url)
                .sort((a,b) => (b.bitrate || 0) - (a.bitrate || 0));
              if (type !== 'photo' && !variants.length) return [];
              return [{kind: type === 'photo' ? 'photo' : type === 'animated_gif' ? 'animatedGIF' : 'video',
                url: type === 'photo' ? thumb : variants[0].url, thumbnail: thumb,
                width: m.original_info?.width || null, height: m.original_info?.height || null, id:m.id_str || m.media_key || null}];
            });
            posts.set(node.rest_id, {id:node.rest_id, author:name || handle, handle,
              text:typeof text === 'string' ? text : '',
              avatar:u?.profile_image_url_https || user?.avatar?.image_url || null,
              date:t.created_at || null, media,
              incompleteMedia: sources.length !== media.length || !capturedHandle || typeof text !== 'string', isRetweet,isPinned});
          }
          for (const value of Object.values(node)) visit(value, depth+1, isRetweet, isPinned);
        }
        if (window.__contextXRelatedMode) {
          const entries = (timelineInstructions(root) || []).flatMap(i => [...(i.entries || []), ...(i.entry ? [i.entry] : [])]);
          visit(entries.filter(e => e.entryId?.toLowerCase().startsWith('tweetdetailrelatedtweets')));
        } else visit(root);
        const isPage = !window.__contextXRelatedMode && request && isTimeline(request.url) && request.method === 'GET';
        if (isPage) latestRequests.set(new URL(request.url,location.href).pathname,request);
        if (isPage) nextPage = bottomCursor ? {request,cursor:bottomCursor} : null;
        const page = isPage && nextPage ? {url:new URL(nextPage.request.url,location.href).href,
          headers:Object.fromEntries(new Headers(nextPage.request.headers).entries()),cursor:nextPage.cursor} : null;
        if (posts.size || page) window.webkit.messageHandlers.contextX.postMessage(JSON.stringify({generation:window.__contextXGeneration,posts:[...posts.values()].slice(0,200),nextPage:page}));
      };
      const isData = value => {
        try { const u = new URL(value, location.href); return ['x.com','www.x.com','api.x.com','twitter.com','api.twitter.com'].includes(u.hostname) && /\/(graphql|api)\//.test(u.pathname); }
        catch { return false; }
      };
      const originalFetch = window.fetch;
      window.__contextXReadPage = async page => {
        const url = new URL(page.url, location.href);
        if (!isData(url.href) || !isTimeline(url.href)) throw new Error('Invalid timeline request');
        const latest = latestRequests.get(url.pathname);
        const headers = new Headers(latest?.headers || page.headers);
        const csrf = document.cookie?.split(';').map(c => c.trim()).find(c => c.startsWith('ct0='));
        if (csrf) headers.set('x-csrf-token', decodeURIComponent(csrf.slice(4)));
        const variables = JSON.parse(url.searchParams.get('variables') || '{}');
        variables.cursor = page.cursor;
        url.searchParams.set('variables', JSON.stringify(variables));
        const controller = new AbortController();
        const timeout = setTimeout(() => controller.abort(), 20000);
        try {
          const response = await originalFetch.call(window,url.href,{method:'GET',headers,credentials:'include',cache:'no-store',signal:controller.signal});
          return {status:response.status,body:await response.text()};
        } finally { clearTimeout(timeout); }
      };
      window.__contextXLoadMore = async () => {
        if (replaying || !nextPage) return false;
        const page = nextPage;
        const key = page.request.url.split('?')[0] + ':' + page.cursor;
        if (usedCursors.has(key)) return false;
        replaying = true;
        const controller = new AbortController();
        const timeout = setTimeout(() => controller.abort(), 12000);
        try {
          const url = new URL(page.request.url, location.href);
          const variables = JSON.parse(url.searchParams.get('variables') || '{}');
          variables.cursor = page.cursor;
          url.searchParams.set('variables', JSON.stringify(variables));
          const response = await originalFetch.call(window, url.href, {method:'GET',headers:page.request.headers,credentials:'include',signal:controller.signal});
          if (!response.ok) throw new Error('X could not load the next page. Open Web to check the account.');
          usedCursors.add(key);
          nextPage = null;
          emit(await response.json(), {...page.request,url:url.href});
          return true;
        } finally { clearTimeout(timeout); replaying = false; }
      };
      window.fetch = async function(...args) {
        const response = await originalFetch.apply(this, args);
        if (isData(response.url)) {
          const input = args[0], options = args[1] || {};
          const request = {url:response.url,method:(options.method || input?.method || 'GET').toUpperCase(),headers:options.headers || input?.headers || {}};
          response.clone().json().then(data => emit(data,request)).catch(() => {});
        }
        return response;
      };
      const originalOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url, ...rest) {
        this.__contextXRequest = {url,method:method.toUpperCase(),headers:{}};
        if (isData(url)) this.addEventListener('load', () => {
          try { emit(this.responseType === 'json' ? this.response : JSON.parse(this.responseText), this.__contextXRequest); } catch {}
        }, {once:true});
        return originalOpen.call(this, method, url, ...rest);
      };
      const originalHeader = XMLHttpRequest.prototype.setRequestHeader;
      if (originalHeader) XMLHttpRequest.prototype.setRequestHeader = function(name,value) {
        if (this.__contextXRequest) this.__contextXRequest.headers[name] = value;
        return originalHeader.call(this,name,value);
      };
      const scanPhotos = () => {
        if (window.__contextXRelatedMode) return;
        const posts = new Map();
        for (const image of document.querySelectorAll('img[src*="pbs.twimg.com/media/"]')) {
          const article = image.closest('article') || image.closest('[data-testid="cellInnerDiv"]');
          const link = image.closest('a[href*="/status/"]') || article?.querySelector('a[href*="/status/"]');
          const href = link?.getAttribute('href') || '';
          const direct = href.match(/\/i\/(?:web\/)?status\/(\d+)/);
          const match = href.match(/\/([A-Za-z0-9_]+)\/status\/(\d+)/);
          const profile = window.__contextXProfileHandle || location.pathname?.match(/^\/([A-Za-z0-9_]{1,15})\/media(?:\/|$)/)?.[1];
          const handle = direct ? profile : match?.[1];
          const id = direct?.[1] || match?.[2];
          if (!handle || !id) continue;
          const text = article?.querySelector('[data-testid="tweetText"]')?.textContent || '';
          let post = posts.get(id);
          const isRetweet = /\b(reposted|retweeted)\b/i.test(article?.querySelector('[data-testid="socialContext"]')?.textContent || '');
          if (!post) { post = {id, author:handle, handle, text, avatar:null, date:null, media:[], incompleteMedia:true,isRetweet,isPinned:/\bpinned\b/i.test(article?.querySelector('[data-testid="socialContext"]')?.textContent || '')}; posts.set(id, post); }
          const url = new URL(image.currentSrc || image.src);
          url.searchParams.set('name','large');
          if (!post.media.some(m => m.url === url.href)) post.media.push({kind:'photo',url:url.href,thumbnail:image.currentSrc || image.src,
            width:image.naturalWidth || null,height:image.naturalHeight || null});
        }
        if (posts.size) window.webkit.messageHandlers.contextX.postMessage(JSON.stringify({generation:window.__contextXGeneration,posts:[...posts.values()]}));
      };
      let scanPending = false;
      const schedulePhotos = () => {
        if (scanPending) return;
        scanPending = true;
        setTimeout(() => { scanPending = false; scanPhotos(); }, 200);
      };
      document.addEventListener('DOMContentLoaded', () => {
        new MutationObserver(schedulePhotos).observe(document.documentElement, {childList:true,subtree:true,attributes:true,attributeFilter:['src','srcset','href']});
        schedulePhotos();
        if (window.__contextXBookmarkMode) {
          let attempts = 0;
          const openBookmarks = () => {
            if (++attempts > 30) return;
            const all = document.querySelector('a[href="/i/bookmarks/all"]');
            const tab = [...document.querySelectorAll('[role="tab"]')].find(e => /^bookmarks$/i.test(e.textContent.trim()));
            const history = document.querySelector('a[href="/i/history"]');
            if (tab && tab.getAttribute('aria-selected') !== 'true') tab.click();
            else if (all && !location.pathname.endsWith('/all')) all.click();
            else if (document.querySelector('article')) return;
            else if (history && !location.pathname.startsWith('/i/history') && attempts > 8) history.click();
            setTimeout(openBookmarks, 300);
          };
          openBookmarks();
        }
      }, {once:true});
    })();
    """#
}

@MainActor
private final class XWebMessageHandler: NSObject, WKScriptMessageHandler {
    weak var owner: XWebSession?
    init(owner: XWebSession) { self.owner = owner }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.receive(message)
    }
}
