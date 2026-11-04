import Foundation
import SwiftUI
import WebKit

@MainActor
final class InstagramWebSession: NSObject, ObservableObject, WKNavigationDelegate {
    static let dataStore = WKWebsiteDataStore(forIdentifier: UUID(uuidString: "F4C69642-9C20-48F1-A645-A5F922EF6E18")!)
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    @Published private(set) var currentURL: URL?
    let webView: WKWebView
    private var urlObservation: NSKeyValueObservation?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Self.dataStore
        configuration.userContentController.addUserScript(WKUserScript(source: Self.captureScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        urlObservation = webView.observe(\.url, options: [.initial, .new]) { [weak self] view, _ in
            Task { @MainActor [weak self] in self?.currentURL = view.url }
        }
    }

    func openLogin() { webView.load(URLRequest(url: URL(string: "https://www.instagram.com/accounts/login/")!)) }

    static func profileHandle(_ input: String) -> String? {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("@") { value.removeFirst() }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._")
        guard (1...30).contains(value.count), value.unicodeScalars.allSatisfy(allowed.contains),
              value != ".", value != ".." else { return nil }
        return value
    }

    func openProfile(_ handle: String) {
        guard let handle = Self.profileHandle(handle),
              let url = URL(string: "https://www.instagram.com/\(handle)/") else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-ui-testing-content"),
           ProcessInfo.processInfo.environment["UI_TEST_INSTAGRAM_PROFILE"] == "1" {
            webView.loadHTMLString("<html><body><a href='/p/FixturePost/'>Fixture Instagram post</a></body></html>", baseURL: url)
            return
        }
        #endif
        webView.load(URLRequest(url: url))
    }

    static func signOut() async {
        await dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    static func hasSession() async -> Bool {
        await dataStore.httpCookieStore.allCookies().contains {
            let domain = $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return $0.name == "sessionid" && (domain == "instagram.com" || domain.hasSuffix(".instagram.com"))
                && ($0.expiresDate.map { $0 > Date() } ?? true)
        }
    }

    static func loadPost(_ url: URL) async -> InstagramPostMedia? {
        guard InstagramMediaService.isInstagramURL(url), await hasSession() else { return nil }
        let session = InstagramWebSession()
        let originalCode = url.pathComponents.contains(where: { $0.lowercased() == "share" })
            ? nil : InstagramMediaService.shortcode(from: url)
        session.webView.load(URLRequest(url: url))
        defer { session.webView.stopLoading() }
        var requestedCode: String?
        var parsedResponseCount = 0
        for _ in 0..<60 {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return nil }
            guard !Task.isCancelled, session.error == nil else { return nil }
            guard let current = session.webView.url, InstagramMediaService.isInstagramURL(current),
                  !current.pathComponents.contains(where: { $0.lowercased() == "share" }),
                  let code = InstagramMediaService.shortcode(from: current),
                  originalCode == nil || originalCode == code,
                  let responses = try? await session.webView.evaluateJavaScript("window.__contextInstagramResponses || []") as? [String] else { continue }
            if requestedCode != code {
                requestedCode = code
                parsedResponseCount = 0
                let encodedCode = (try? JSONEncoder().encode(code)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
                _ = try? await session.webView.evaluateJavaScript("window.__contextInstagramRequestPost?.(\(encodedCode))")
            }
            if responses.count < parsedResponseCount { parsedResponseCount = 0 }
            let newResponses = Array(responses.dropFirst(parsedResponseCount))
            parsedResponseCount = responses.count
            guard !newResponses.isEmpty else { continue }
            let parsing = Task.detached(priority: .utility) {
                for response in newResponses {
                    guard !Task.isCancelled else { return nil as InstagramPostMedia? }
                    guard let data = response.data(using: .utf8) else { continue }
                    if let post = parseCapturedResponse(data, code: code, url: current), post.isComplete {
                        return post
                    }
                }
                return nil
            }
            let post = await withTaskCancellationHandler {
                await parsing.value
            } onCancel: {
                parsing.cancel()
            }
            guard !Task.isCancelled else { return nil }
            if let post { return post }
        }
        return nil
    }

    nonisolated static func parseCapturedResponse(_ data: Data, code: String, url: URL) -> InstagramPostMedia? {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return nil }
        var remaining = 20_000
        func find(_ node: Any, depth: Int) -> InstagramPostMedia? {
            guard remaining > 0, depth < 40 else { return nil }
            remaining -= 1
            if let item = node as? [String: Any] {
                if (item["code"] as? String ?? item["shortcode"] as? String) == code,
                   let itemData = try? JSONSerialization.data(withJSONObject: item) {
                    if let post = SocialResolver.parseMediaResponse(itemData, sourceURL: url) { return post }
                    if let wrapper = try? JSONSerialization.data(withJSONObject: ["data": ["xdt_shortcode_media": item]]),
                       let post = InstagramMediaService.parseGraphQLResponse(wrapper, sourceURL: url) { return post }
                }
                for value in item.values {
                    if let post = find(value, depth: depth + 1) { return post }
                }
            } else if let items = node as? [Any] {
                for value in items {
                    if let post = find(value, depth: depth + 1) { return post }
                }
            }
            return nil
        }
        return find(root, depth: 0)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { isLoading = true; error = nil }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { isLoading = false }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error) }
    private func fail(_ failure: Error) {
        guard (failure as NSError).code != NSURLErrorCancelled else { return }
        isLoading = false
        error = "Instagram couldn’t be loaded. Check your connection and try again."
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, ["https", "about"].contains(url.scheme?.lowercased() ?? "") else { return .cancel }
        if action.targetFrame == nil { webView.load(action.request); return .cancel }
        return .allow
    }

    private static let captureScript = #"""
    (() => {
        if (location.hostname !== 'instagram.com' && !location.hostname.endsWith('.instagram.com')) return;
        const responses = window.__contextInstagramResponses = [];
        const record = (url, text) => {
            try {
                const host = new URL(url, location.href).hostname.toLowerCase();
                if ((host === 'instagram.com' || host.endsWith('.instagram.com')) &&
                    text.length < 2000000 && responses.length < 20) responses.push(text);
            } catch (_) {}
        };
        window.__contextInstagramRequestPost = code => {
            const url = '/api/v1/media/' + encodeURIComponent(code) + '/web_info/';
            fetch(url, {credentials: 'same-origin', headers: {'X-IG-App-ID': '936619743392459', 'X-Requested-With': 'XMLHttpRequest'}})
                .then(response => response.text().then(text => record(response.url, text))).catch(() => {});
        };
        const originalFetch = window.fetch;
        window.fetch = function(...args) {
            return originalFetch.apply(this, args).then(response => {
                if (response.headers.get('content-type')?.includes('json'))
                    response.clone().text().then(text => record(response.url, text)).catch(() => {});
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

struct InstagramLoginView: View {
    @StateObject private var session = InstagramWebSession()
    @State private var confirmSignOut = false

    var body: some View {
        VStack(spacing: 0) {
            if session.isLoading { ProgressView().frame(maxWidth: .infinity) }
            if let error = session.error { Text(error).font(.footnote).foregroundStyle(.secondary).padding() }
            InstagramSessionWebView(webView: session.webView)
        }
        .navigationTitle("Instagram")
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
        .confirmationDialog("Sign out of Instagram on this device?", isPresented: $confirmSignOut) {
            Button("Sign Out", role: .destructive) { Task { await InstagramWebSession.signOut(); session.openLogin() } }
        }
        .onAppear { if session.webView.url == nil { session.openLogin() } }
    }
}

private struct InstagramSessionWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct InstagramProfileView: View {
    @ObservedObject var model: VaultViewModel
    let handle: String
    let destinationFolderID: UUID?
    @StateObject private var session = InstagramWebSession()
    @State private var saving = false
    @State private var savedURLs = Set<String>()
    @State private var showFailure = false

    private var postURL: URL? {
        guard let url = session.currentURL, InstagramMediaService.isInstagramURL(url),
              InstagramMediaService.shortcode(from: url) != nil else { return nil }
        return InstagramMediaService.canonicalRequestURL(url)
    }

    var body: some View {
        VStack(spacing: 0) {
            if session.isLoading { ProgressView().frame(maxWidth: .infinity) }
            if let error = session.error { Text(error).font(.footnote).foregroundStyle(.secondary).padding() }
            InstagramSessionWebView(webView: session.webView)
        }
        .navigationTitle("@\(handle)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if let postURL {
                    Button {
                        saving = true
                        Task {
                            let saved = await model.archiveInstagramPost(postURL, destinationFolderID: destinationFolderID)
                            saving = false
                            if saved { savedURLs.insert(postURL.absoluteString) } else { showFailure = true }
                        }
                    } label: {
                        if saving { ProgressView() }
                        else { Label(savedURLs.contains(postURL.absoluteString) ? "Archived" : "Archive Post", systemImage: savedURLs.contains(postURL.absoluteString) ? "checkmark" : "archivebox") }
                    }
                    .disabled(saving || savedURLs.contains(postURL.absoluteString))
                    .accessibilityIdentifier("instagram.archivePost")
                }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button { session.webView.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!session.webView.canGoBack)
                    .accessibilityLabel("Back")
                Spacer()
                Text(postURL == nil ? "Open a post to archive it" : "Archive this post")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button { session.webView.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Reload")
            }
        }
        .alert("Could Not Archive Post", isPresented: $showFailure) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Context couldn’t save this post. Check that your Instagram session can open it and try again.")
        }
        .onAppear { if session.webView.url == nil { session.openProfile(handle) } }
    }
}

struct InstagramPostMedia: Equatable, Sendable {
    let postID: String
    let author: String
    let authorAvatarURL: URL?
    let caption: String
    let postedAt: Date?
    let media: [SocialPostMediaReference]
    /// False when Instagram published part of the payload without the rest —
    /// typically one gated slide of a carousel or a story whose video is
    /// withheld. Partial results stay usable, but they never outrank a
    /// complete answer from a different route.
    let isComplete: Bool

    init(
        postID: String,
        author: String,
        authorAvatarURL: URL?,
        caption: String,
        postedAt: Date?,
        media: [SocialPostMediaReference],
        isComplete: Bool = true
    ) {
        self.postID = postID
        self.author = author
        self.authorAvatarURL = authorAvatarURL
        self.caption = caption
        self.postedAt = postedAt
        self.media = media
        self.isComplete = isComplete
    }

    var videoURLs: [URL] { media.compactMap { $0.kind == .photo ? nil : $0.url } }
    var imageURLs: [URL] { media.compactMap { $0.kind == .photo ? $0.url : nil } }
    var hasVideo: Bool { !videoURLs.isEmpty }
    var hasImages: Bool { !imageURLs.isEmpty }
    var hasMedia: Bool { hasVideo || hasImages }
}

/// What an Instagram link points at. Instagram spreads one post across several
/// URL shapes — `/p/<code>/`, `/reel/<code>/`, `/share/<token>/`,
/// `/s/<base64>` — and each shape needs a different resolver.
enum InstagramLinkKind: Equatable {
    case post(shortcode: String)
    case story(username: String, mediaID: String)
    case highlight(reelID: String)
    case shareToken(String)
    case profile(username: String)
    case unsupported
}

struct InstagramLink: Equatable {
    let kind: InstagramLinkKind
    let url: URL
    /// The same link with tracking parameters (`igsh`, `stkn`, `img_index`)
    /// removed. They never change which post is addressed.
    let canonicalURL: URL
    /// One story inside a highlight. Instagram's share sheet points at the
    /// highlight and names the exact story separately, so a shared story link
    /// archives that story instead of every story the highlight groups.
    let storyMediaID: String?

    init(kind: InstagramLinkKind, url: URL, canonicalURL: URL, storyMediaID: String? = nil) {
        self.kind = kind
        self.url = url
        self.canonicalURL = canonicalURL
        self.storyMediaID = storyMediaID
    }
}

/// Identifier encoded inside `/s/<token>` and opaque share tokens. Instagram
/// reuses one base64 container for highlights, stories, and plain media ids.
enum InstagramSharePayload: Equatable {
    case highlight(reelID: String)
    case story(userID: String?, mediaID: String)
    case media(mediaID: String)
    case shortcode(String)
}

/// Why Instagram refuses a post, classified so callers can act on it rather
/// than only reporting it.
enum InstagramUnavailability: Equatable {
    /// Region- or age-gated: Instagram names `geoblock_required` and an
    /// `unappealable` gating type for accounts limited to adults.
    case regionOrAge
    case missing
    case throttled
    /// The post still resolves, but Instagram stopped publishing its media to
    /// logged-out clients, leaving only the preview image.
    case mediaWithheld

    var message: String {
        switch self {
        case .regionOrAge:
            return "is restricting this post by region or age, so it can’t be downloaded while logged out."
        case .missing:
            return "no longer has this post; it was deleted or made private."
        case .throttled:
            return "is rate limiting Context right now. Try again in a few minutes."
        case .mediaWithheld:
            return "stopped publishing this post’s media to logged-out apps; only the preview image is still reachable."
        }
    }

    /// An authenticated session — what the resolver holds — can reach both a
    /// gated post and media Instagram withholds from logged-out clients.
    var isArchiveableWithResolver: Bool {
        switch self {
        case .regionOrAge, .mediaWithheld: return true
        case .missing, .throttled: return false
        }
    }
}

enum InstagramMediaService {
    /// A highlight can hold dozens of expiring stories. Archiving one is a
    /// deliberate action, but a share link should still produce a bounded
    /// download, so only the newest stories are kept when a reel is larger.
    static let highlightArchiveBudget = 24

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
        if let media = await InstagramWebSession.loadPost(url),
           media.isComplete, satisfiesMediaRequirement(media, for: url, requiresVideo: requiresVideo) {
            return media
        }
        let page = await fetchPage(from: url)
        let resolvedURL = page?.finalURL ?? url
        let candidates = resolvedURL == url ? [url] : [resolvedURL, url]
        let candidateLinks = resolvedURL == url ? [link(from: resolvedURL)] : [link(from: resolvedURL), link(from: url)]
        // Whether a video is mandatory belongs to the caller: an initial import
        // keeps the poster when Instagram withholds the video, while an explicit
        // Retry Archive on a reel must never downgrade to a still.
        let effectiveRequiresVideo = requiresVideo
        var partial: InstagramPostMedia?

        func accept(_ media: InstagramPostMedia?, for candidate: URL) -> InstagramPostMedia? {
            guard let media,
                  satisfiesMediaRequirement(media, for: candidate, requiresVideo: effectiveRequiresVideo) else { return nil }
            guard media.isComplete else {
                // Hold a gated or filtered result until every complete route
                // has been tried, so partial media never masks a full copy.
                if partial == nil { partial = media }
                return nil
            }
            return media
        }

        // Highlights, and the story reels a shared `/s/` token points into,
        // only answer on the mobile endpoint.
        for (candidate, candidateLink) in zip(candidates, candidateLinks) {
            switch candidateLink.kind {
            case .highlight(let reelID):
                if let media = accept(
                    await fetchFromReelsMedia(reelID, matchID: candidateLink.storyMediaID, sourceURL: candidate),
                    for: candidate
                ) {
                    return media
                }
            case .story(let username, let mediaID) where !username.isEmpty && username.allSatisfy(\.isNumber):
                if let media = accept(
                    await fetchFromReelsMedia("user:\(username)", matchID: mediaID, sourceURL: candidate),
                    for: candidate
                ) {
                    return media
                }
            default:
                break
            }
        }
        // Highlight and story links address content the web page does not
        // render. Loose page scraping there returns the first story of the
        // highlight or the profile artwork, so only the post-shaped links are
        // allowed to fall back on it.
        let allowsLooseFallbacks = candidateLinks.contains { link in
            switch link.kind {
            case .post, .shareToken:
                return true
            default:
                return false
            }
        }
        for candidate in candidates {
            if let media = accept(await fetchFromGraphQL(candidate, pageHTML: page?.html), for: candidate) { return media }
        }
        for candidate in candidates {
            if let media = accept(await fetchFromPolarisPostQuery(candidate, pageHTML: page?.html), for: candidate) { return media }
        }
        // Posts gated by age or region — and anything else Instagram withholds
        // from logged-out clients — only answer to an authenticated session. The
        // self-hosted resolver holds one, so it is tried here, ahead of the loose
        // embed fallbacks, which can only return a poster for these posts.
        for (candidate, candidateLink) in zip(candidates, candidateLinks) {
            let resolverURL = resolverRequestURL(for: candidateLink)
            if let accepted = accept(
                await SocialResolver.fetchInstagramMedia(for: resolverURL, matchID: candidateLink.storyMediaID),
                for: candidate
            ) {
                return accepted
            }
        }
        if allowsLooseFallbacks {
            for candidate in candidates {
                if let media = await fetchFromEmbed(candidate) {
                    if satisfiesMediaRequirement(media, for: candidate, requiresVideo: effectiveRequiresVideo),
                       media.media.count > 1 || media.hasVideo || media.author != "Instagram" || !media.caption.isEmpty {
                        if media.isComplete { return media }
                        if partial == nil { partial = media }
                    }
                    if let oembed = await fetchFromOEmbed(candidate), let accepted = accept(oembed, for: candidate) { return accepted }
                    if let accepted = accept(media, for: candidate) { return accepted }
                }
            }
            if let html = page?.html,
               let accepted = accept(parseHTML(html, sourceURL: resolvedURL), for: resolvedURL) {
                return accepted
            }
            for candidate in candidates {
                if let accepted = accept(await fetchFromOEmbed(candidate), for: candidate) { return accepted }
            }
            if !effectiveRequiresVideo {
                for candidate in candidates {
                    if let accepted = accept(await fetchFromMetadataProvider(candidate), for: candidate) { return accepted }
                }
            }
        }
        return partial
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

    /// The media PK behind `/stories/<user>/<id>/`. Highlight pages carry a
    /// highlight id in the same position, which only the reels endpoint knows.
    static func storyMediaID(from url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let index = parts.firstIndex(where: { $0.caseInsensitiveCompare("stories") == .orderedSame }),
              index + 2 < parts.count,
              parts[index + 1].caseInsensitiveCompare("highlights") != .orderedSame else { return nil }
        let value = parts[index + 2]
        return value.isEmpty ? nil : value
    }

    // MARK: - Link classification

    /// Top-level paths that are not usernames, so `/reels/audio/<id>/` and a
    /// profile called something else stay distinguishable.
    private static let reservedInstagramPaths: Set<String> = [
        "p", "reel", "reels", "tv", "stories", "share", "s", "explore", "accounts",
        "direct", "about", "developer", "legal", "api", "graphql", "oauth", "web",
        "challenge", "emails", "consent", "ads", "business", "create", "nametag",
        "qr", "invites", "session", "settings", "your_activity", "friendships",
        "music", "audio", "ar", "igtv", "live", "topics", "locations", "tags", "popular"
    ]

    static func link(from url: URL) -> InstagramLink {
        let parts = url.pathComponents.filter { $0 != "/" }
        let canonicalURL = canonicalRequestURL(url)
        let storyMediaID = storyMediaIDParameter(in: url)
        var kind: InstagramLinkKind = .unsupported

        for (index, part) in parts.enumerated() {
            switch part.lowercased() {
            case "stories":
                if parts.indices.contains(index + 1),
                   parts[index + 1].caseInsensitiveCompare("highlights") == .orderedSame,
                   parts.indices.contains(index + 2),
                   !parts[index + 2].isEmpty {
                    kind = .highlight(reelID: "highlight:\(parts[index + 2])")
                } else if parts.indices.contains(index + 1), !parts[index + 1].isEmpty,
                          parts.indices.contains(index + 2), !parts[index + 2].isEmpty {
                    kind = .story(username: parts[index + 1], mediaID: parts[index + 2])
                }
                return InstagramLink(kind: kind, url: url, canonicalURL: canonicalURL, storyMediaID: storyMediaID)
            case "p", "reel", "tv":
                if parts.indices.contains(index + 1), !parts[index + 1].isEmpty {
                    kind = .post(shortcode: parts[index + 1])
                }
                return InstagramLink(kind: kind, url: url, canonicalURL: canonicalURL, storyMediaID: storyMediaID)
            case "reels":
                guard parts.indices.contains(index + 1), !parts[index + 1].isEmpty else {
                    return InstagramLink(kind: kind, url: url, canonicalURL: canonicalURL, storyMediaID: storyMediaID)
                }
                // `/reels/audio/<id>/` and the other reels sub-routes are
                // browsing surfaces, not archivable posts.
                let sub = parts[index + 1].lowercased()
                if !["audio", "trending", "explore", "search"].contains(sub) {
                    kind = .post(shortcode: parts[index + 1])
                }
                return InstagramLink(kind: kind, url: url, canonicalURL: canonicalURL, storyMediaID: storyMediaID)
            case "share":
                var token = parts.indices.contains(index + 1) ? parts[index + 1] : nil
                if let type = token?.lowercased(),
                   ["p", "reel", "reels", "tv", "post", "story", "stories"].contains(type) {
                    token = parts.indices.contains(index + 2) ? parts[index + 2] : token
                }
                if let token, !token.isEmpty {
                    kind = linkKind(fromToken: token)
                }
                return InstagramLink(kind: kind, url: url, canonicalURL: canonicalURL, storyMediaID: storyMediaID)
            case "s":
                if parts.indices.contains(index + 1), !parts[index + 1].isEmpty {
                    kind = linkKind(fromToken: parts[index + 1])
                }
                return InstagramLink(kind: kind, url: url, canonicalURL: canonicalURL, storyMediaID: storyMediaID)
            default:
                continue
            }
        }

        if let username = parts.first, !reservedInstagramPaths.contains(username.lowercased()) {
            kind = .profile(username: username)
        }
        return InstagramLink(kind: kind, url: url, canonicalURL: canonicalURL, storyMediaID: storyMediaID)
    }

    /// The share sheet appends the story it points at as `story_media_id`
    /// (occasionally `story_id`).
    private static func storyMediaIDParameter(in url: URL) -> String? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        for name in ["story_media_id", "story_id"] {
            // The share sheet writes either the bare media pk or `<pk>_<user pk>`.
            if let value = items.first(where: { $0.name.lowercased() == name })?.value {
                let pk = value.split(separator: "_").first.map(String.init) ?? ""
                if !pk.isEmpty, pk.allSatisfy(\.isNumber) { return pk }
            }
        }
        return nil
    }

    private static func linkKind(fromToken token: String) -> InstagramLinkKind {
        guard let payload = sharePayload(fromToken: token) else { return .shareToken(token) }
        switch payload {
        case .highlight(let reelID):
            return .highlight(reelID: reelID)
        case .story(let userID, let mediaID):
            return .story(username: userID ?? "", mediaID: mediaID)
        case .media(let mediaID):
            return .post(shortcode: shortcode(fromMediaID: mediaID) ?? mediaID)
        case .shortcode(let shortcode):
            return .post(shortcode: shortcode)
        }
    }

    /// Instagram's short share links carry a base64 payload such as
    /// `highlight:17980925219387285`, `story:<user-pk>:<media-pk>`, a bare
    /// media id, or a whole URL.
    static func sharePayload(fromToken token: String) -> InstagramSharePayload? {
        guard let decoded = decodeShareToken(token), !decoded.isEmpty else { return nil }

        if decoded.lowercased().contains("instagram.com"),
           let nested = URL(string: decoded.trimmingCharacters(in: .whitespacesAndNewlines)) {
            switch link(from: nested).kind {
            case .highlight(let reelID):
                return .highlight(reelID: reelID)
            case .story(_, let mediaID):
                return .story(userID: nil, mediaID: mediaID)
            case .post(let shortcode):
                return .shortcode(shortcode)
            default:
                return nil
            }
        }

        let lowered = decoded.lowercased()
        let numbers = numericRuns(in: decoded)
        if lowered.hasPrefix("highlight") {
            guard let id = numbers.first else { return nil }
            return .highlight(reelID: "highlight:\(id)")
        }
        if lowered.hasPrefix("story") {
            switch numbers.count {
            case 0:
                return nil
            case 1:
                return .story(userID: nil, mediaID: numbers[0])
            default:
                return .story(userID: numbers[0], mediaID: numbers[1])
            }
        }
        if numbers.count == 1, numbers[0].count >= 6, numbers[0].count == decoded.count {
            return .media(mediaID: numbers[0])
        }
        // Opaque tokens base64-decode into arbitrary bytes; only a payload that
        // actually looks like a shortcode is treated as one.
        if !decoded.contains(":"), looksLikeShortcode(decoded) {
            return .shortcode(decoded)
        }
        return nil
    }

    private static func looksLikeShortcode(_ value: String) -> Bool {
        guard (5...24).contains(value.count) else { return false }
        let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        return value.allSatisfy { alphabet.contains($0) }
    }

    private static func numericRuns(in value: String) -> [String] {
        var runs: [String] = []
        var current = ""
        for character in value {
            if character.isNumber {
                current.append(character)
            } else if !current.isEmpty {
                runs.append(current)
                current = ""
            }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    /// Instagram shortcodes are base64url encodings of the numeric media id, so
    /// a bare PK from a story or share token converts back into a `p/` code.
    static func shortcode(fromMediaID mediaID: String) -> String? {
        guard !mediaID.isEmpty, mediaID.allSatisfy(\.isNumber) else { return nil }
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        var remaining = mediaID
        var output = ""
        while !remaining.isEmpty {
            // Long division keeps the arbitrary-width ids Instagram uses exact.
            var remainder = 0
            var quotient = ""
            for character in remaining {
                guard let digit = character.wholeNumberValue else { return nil }
                let current = remainder * 10 + digit
                let step = current / 64
                if !quotient.isEmpty || step != 0 { quotient.append(String(step)) }
                remainder = current % 64
            }
            output = String(alphabet[remainder]) + output
            remaining = quotient
        }
        return output.isEmpty ? nil : output
    }

    /// The media id Instagram's Polaris queries accept. Posts resolve through
    /// their shortcode; stories carry the media PK in the path themselves.
    static func queryMediaID(from url: URL) -> String? {
        if let code = shortcode(from: url) { return mediaID(from: code) }
        switch link(from: url).kind {
        case .story(_, let mediaID):
            return mediaID
        case .post(let token):
            return mediaID(from: token)
        default:
            return nil
        }
    }

    /// Strips tracking parameters without disturbing the path.
    static func canonicalRequestURL(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let tracking: Set<String> = ["igsh", "igshid", "stkn", "img_index", "utm_source", "utm_medium", "utm_campaign", "utm_content", "hl", "slof"]
        let kept = components.queryItems?.filter { item in
            !tracking.contains(item.name.lowercased())
        }
        components.query = nil
        components.queryItems = (kept?.isEmpty ?? true) ? nil : kept
        return components.url ?? url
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
        // Share tokens are percent-encoded inside the URL path, so `=` padding
        // and `+` often arrive as `%3D` and `%2B`.
        var candidates = [token]
        if let percentDecoded = token.removingPercentEncoding, percentDecoded != token {
            candidates.insert(percentDecoded, at: 0)
        }
        for candidate in candidates {
            var normalized = candidate
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            guard normalized.count % 4 != 1 else { continue }
            while normalized.count % 4 != 0 { normalized += "=" }
            guard let data = Data(base64Encoded: normalized),
                  let decoded = String(data: data, encoding: .utf8),
                  !decoded.isEmpty else { continue }
            return decoded
        }
        return nil
    }

    /// The resolver only understands `/stories/highlights/<id>/` and
    /// `/stories/<user>/<id>/`, so opaque `/s/<token>` share links are rewritten
    /// into the form they decode to before they are sent.
    static func resolverRequestURL(for link: InstagramLink) -> URL {
        switch link.kind {
        case .highlight(let reelID):
            let id = reelID.hasPrefix("highlight:") ? String(reelID.dropFirst("highlight:".count)) : reelID
            return URL(string: "https://www.instagram.com/stories/highlights/\(id)/") ?? link.url
        case .story(let username, let mediaID):
            let handle = username.isEmpty ? "story" : username
            return URL(string: "https://www.instagram.com/stories/\(handle)/\(mediaID)/") ?? link.url
        default:
            return link.url
        }
    }

    /// Highlight reels stay available logged out through the mobile
    /// reels_media endpoint; the desktop page redirects to login.
    private static func fetchFromReelsMedia(
        _ reelID: String,
        matchID: String? = nil,
        sourceURL: URL
    ) async -> InstagramPostMedia? {
        var components = URLComponents(string: "https://i.instagram.com/api/v1/feed/reels_media/")!
        components.queryItems = [URLQueryItem(name: "reel_ids", value: reelID)]
        guard let requestURL = components.url else { return nil }
        var request = URLRequest(url: requestURL)
        request.setValue(storiesUserAgent, forHTTPHeaderField: "User-Agent")
        // The app id keeps the endpoint answering for non-Instagram clients
        // without dragging the request into login-gated territory.
        request.setValue("936619743392459", forHTTPHeaderField: "X-IG-App-ID")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 20
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        return parseReelsMediaResponse(data, reelID: reelID, matchID: matchID, sourceURL: sourceURL)
    }

    static func parseReelsMediaResponse(
        _ data: Data,
        reelID: String? = nil,
        matchID: String? = nil,
        sourceURL: URL
    ) -> InstagramPostMedia? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let reel = reelsPayload(in: root, reelID: reelID) else { return nil }
        let allItems = reel["items"] as? [[String: Any]] ?? []
        // A story link names one media inside the reel; a highlight link wants
        // every story the highlight groups.
        var candidates = allItems
        var truncationNote: String?
        if let matchID {
            let matches = allItems.filter { itemMatches($0, identifier: matchID) }
            if matches.isEmpty {
                // A highlight outlives the story a share link named, so the id
                // can be gone while the highlight itself still downloads. Fall
                // back to the highlight instead of failing the retry outright.
                // A plain story link has no such container and still fails.
                guard reelID?.hasPrefix("highlight:") == true else { return nil }
                truncationNote = "That story is no longer in this highlight, so the highlight was archived instead."
            } else {
                candidates = matches
            }
        }
        let items: [[String: Any]]
        if candidates.count > highlightArchiveBudget {
            // Reels arrive oldest first, so the newest stories are the tail.
            let kept = Array(candidates.suffix(highlightArchiveBudget))
            items = kept
            truncationNote = [
                truncationNote,
                "Archived the newest \(kept.count) of \(candidates.count) stories."
            ].compactMap { $0 }.joined(separator: " ")
        } else {
            items = candidates
        }
        guard !items.isEmpty else { return nil }
        let coverURL = highlightCoverURL(from: reel)
        var media: [SocialPostMediaReference] = []
        var isComplete = true
        for item in items {
            if !collectProductMedia(from: item, into: &media, fallbackPoster: coverURL) {
                isComplete = false
            }
        }
        guard !media.isEmpty else { return nil }
        let user = reel["user"] as? [String: Any]
        let author = (user?["username"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? ((allItems.first?["user"] as? [String: Any])?["username"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? "Instagram"
        let identifier = reelID ?? (reel["id"] as? String) ?? ""
        let postID = matchID
            ?? (identifier.hasPrefix("highlight:") ? String(identifier.dropFirst("highlight:".count)) : identifier)
        let title = (reel["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? ""
        let caption = [title, truncationNote].compactMap { $0 }.joined(separator: "\n\n")
        let postedAt = (reel["latest_reel_media"] as? NSNumber).map {
            Date(timeIntervalSince1970: $0.doubleValue)
        }
        return InstagramPostMedia(
            postID: postID,
            author: author,
            authorAvatarURL: (user?["profile_pic_url"] as? String).flatMap(URL.init(string:)),
            caption: caption,
            postedAt: postedAt,
            media: deduplicate(media),
            isComplete: isComplete
        )
    }

    /// Both response shapes the endpoint has shipped: a dictionary keyed by
    /// reel id and the older flat array.
    private static func reelsPayload(in root: [String: Any], reelID: String?) -> [String: Any]? {
        if let reels = root["reels"] as? [String: Any] {
            if let reelID, let match = reels[reelID] as? [String: Any] { return match }
            let candidates = reels.values.compactMap { $0 as? [String: Any] }
            return candidates.first(where: { !(($0["items"] as? [[String: Any]]) ?? []).isEmpty })
                ?? candidates.first
        }
        if let list = root["reels_media"] as? [[String: Any]] {
            if let reelID, let match = list.first(where: { ($0["id"] as? String) == reelID }) { return match }
            return list.first(where: { !(($0["items"] as? [[String: Any]]) ?? []).isEmpty }) ?? list.first
        }
        return nil
    }

    private static func itemMatches(_ item: [String: Any], identifier: String) -> Bool {
        if let pk = item["pk"] as? String, pk == identifier { return true }
        if let id = item["id"] as? String {
            if id == identifier { return true }
            if id.split(separator: "_").first.map(String.init) == identifier { return true }
        }
        if let code = item["code"] as? String, code == identifier { return true }
        return false
    }

    /// Highlights publish the profile-grid cover separately from the stories
    /// they group. It is the only artwork left once an item's own poster has
    /// been purged, so it stands in as that item's video poster.
    static func highlightCoverURL(from reel: [String: Any]) -> URL? {
        if let cover = reel["cover_media"] as? [String: Any] {
            for key in ["cropped_image_version", "full_image_version"] {
                if let raw = (cover[key] as? [String: Any])?["url"] as? String,
                   let url = URL(string: raw) {
                    return url
                }
            }
            if let raw = cover["url"] as? String, let url = URL(string: raw) { return url }
        }
        if let thumbnail = reel["cover_media_cropped_thumbnail"] as? [String: Any],
           let raw = thumbnail["url"] as? String,
           let url = URL(string: raw) {
            return url
        }
        return nil
    }

    private static func fetchFromGraphQL(_ url: URL, pageHTML: String?) async -> InstagramPostMedia? {
        // Posts arrive as a shortcode, stories as the media PK in the path, and
        // shared tokens as one or the other. Polaris accepts all of them.
        guard let mediaID = queryMediaID(from: url) else { return nil }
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
        // Story media only have a PK in the URL, and every media PK converts
        // back into the shortcode this query expects.
        let code = shortcode(from: url)
            ?? queryMediaID(from: url).flatMap(shortcode(fromMediaID:))
        guard let code else { return nil }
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
              let postID = postIdentifier(from: sourceURL) ?? (item["code"] as? String) else { return nil }
        return parseProductMedia(item, postID: postID)
    }

    static func parseGraphQLResponse(_ data: Data, sourceURL: URL) -> InstagramPostMedia? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataRoot = root["data"] as? [String: Any],
              let media = (dataRoot["xdt_shortcode_media"] as? [String: Any])
                ?? (dataRoot["xig_polaris_media"] as? [String: Any]) else { return nil }
        let postID = postIdentifier(from: sourceURL)
            ?? (media["code"] as? String)
            ?? (media["pk"] as? String)
        guard let postID else { return nil }

        // Age-restricted, "sensitive", and otherwise gated posts keep their
        // media in this unlocked branch.
        if let product = media["if_not_gated_logged_out"] as? [String: Any] {
            return parseProductMedia(product, postID: postID)
        }

        var orderedMedia: [SocialPostMediaReference] = []
        let isComplete = collectMedia(from: media, into: &orderedMedia)
        if orderedMedia.isEmpty, let nested = firstMediaPayload(in: media) {
            return parseProductMedia(nested, postID: postID)
        }
        guard !orderedMedia.isEmpty else { return nil }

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
            media: deduplicate(orderedMedia),
            isComplete: isComplete
        )
    }

    /// The id an archive files a post under: the shortcode when the link has
    /// one, otherwise the story media PK.
    static func postIdentifier(from url: URL) -> String? {
        shortcode(from: url) ?? storyMediaID(from: url)
    }

    private static func parseProductMedia(_ product: [String: Any], postID: String) -> InstagramPostMedia? {
        var orderedMedia: [SocialPostMediaReference] = []
        let isComplete = collectProductMedia(from: product, into: &orderedMedia)
        guard !orderedMedia.isEmpty else { return nil }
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
            media: deduplicate(orderedMedia),
            isComplete: isComplete
        )
    }

    /// Bounded search for the media object inside a gating or preview wrapper
    /// whose shape is not known ahead of time. Only containers that carry media
    /// themselves are followed, so the user's other posts (which ride along in
    /// the same payload) are never mistaken for this post.
    private static func firstMediaPayload(in value: Any, depth: Int = 0) -> [String: Any]? {
        guard depth <= 4 else { return nil }
        if let dictionary = value as? [String: Any] {
            if hasMediaKeys(dictionary) { return dictionary }
            for key in ["if_not_gated_logged_out", "media", "preview_media", "media_item", "primary_media", "video_media", "image_media", "carousel_media"] {
                if let nested = dictionary[key], let found = firstMediaPayload(in: nested, depth: depth + 1) {
                    return found
                }
            }
            return nil
        }
        if let array = value as? [Any] {
            for element in array {
                if let found = firstMediaPayload(in: element, depth: depth + 1) { return found }
            }
        }
        return nil
    }

    private static func hasMediaKeys(_ node: [String: Any]) -> Bool {
        ["image_versions2", "video_versions", "carousel_media", "display_url", "display_resources", "video_url", "edge_sidecar_to_children"]
            .contains { node[$0] != nil }
    }

    private static func collectProductMedia(
        from node: [String: Any],
        into result: inout [SocialPostMediaReference],
        fallbackPoster: URL? = nil
    ) -> Bool {
        if let children = node["carousel_media"] as? [[String: Any]] {
            var isComplete = true
            for child in children where !collectProductMedia(from: child, into: &result, fallbackPoster: fallbackPoster) {
                isComplete = false
            }
            // Instagram advertises the real slide count beside a filtered child
            // list whenever part of a carousel is withheld.
            if let expected = integer(node["carousel_media_count"]), expected > children.count {
                isComplete = false
            }
            return isComplete
        }

        let images = (node["image_versions2"] as? [String: Any])?["candidates"] as? [[String: Any]] ?? []
        let orderedImages = ranked(images, widthKey: "width")
        let bestImage = orderedImages.first
        let thumbnail = (bestImage?["url"] as? String).flatMap(URL.init(string:))
        let width = integer(bestImage?["width"]) ?? integer(node["original_width"])
        let height = integer(bestImage?["height"]) ?? integer(node["original_height"])
        let isVideo = integer(node["media_type"]) == 2 || node["video_versions"] != nil

        if isVideo {
            let versions = ranked(node["video_versions"] as? [[String: Any]] ?? [], widthKey: "width")
            guard let best = versions.first,
                  let raw = best["url"] as? String,
                  let url = URL(string: raw) else { return false }
            result.append(SocialPostMediaReference(
                kind: .video,
                url: url,
                thumbnailURL: thumbnail ?? fallbackPoster,
                width: integer(best["width"]) ?? width,
                height: integer(best["height"]) ?? height,
                alternateURLs: alternateURLs(from: versions.dropFirst(), limit: 3)
            ))
            return true
        }

        guard let thumbnail else { return false }
        result.append(SocialPostMediaReference(
            kind: .photo,
            url: thumbnail,
            thumbnailURL: nil,
            width: width,
            height: height,
            alternateURLs: alternateURLs(from: orderedImages.dropFirst(), limit: 3)
        ))
        return true
    }

    /// Widest first, keeping Instagram's own order for entries that do not
    /// publish dimensions (the mobile payload often omits them).
    private static func ranked(_ entries: [[String: Any]], widthKey: String) -> [[String: Any]] {
        entries.enumerated()
            .sorted { lhs, rhs in
                let left = integer(lhs.element[widthKey]) ?? 0
                let right = integer(rhs.element[widthKey]) ?? 0
                if left != right { return left > right }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private static func alternateURLs(from entries: ArraySlice<[String: Any]>, limit: Int) -> [URL] {
        var urls: [URL] = []
        for entry in entries {
            guard urls.count < limit else { break }
            guard let raw = entry["url"] as? String, let url = URL(string: raw) else { continue }
            guard !urls.contains(url) else { continue }
            urls.append(url)
        }
        return urls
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

        let width = integer(node["dimensions"], key: "width")
            ?? integer(node["width"])
            ?? integer(node["original_width"])
        let height = integer(node["dimensions"], key: "height")
            ?? integer(node["height"])
            ?? integer(node["original_height"])
        let images = imageCandidates(from: node)
        let isVideo = node["is_video"] as? Bool ?? false
        if isVideo {
            let videos = videoCandidates(from: node)
            guard let videoURL = videos.first else { return false }
            result.append(SocialPostMediaReference(
                kind: .video,
                url: videoURL,
                thumbnailURL: images.first,
                width: width,
                height: height,
                alternateURLs: Array(videos.dropFirst().prefix(3))
            ))
            return true
        }

        if let imageURL = images.first {
            result.append(SocialPostMediaReference(
                kind: .photo,
                url: imageURL,
                thumbnailURL: nil,
                width: width,
                height: height,
                alternateURLs: Array(images.dropFirst().prefix(3))
            ))
            return true
        }
        return false
    }

    /// Every image URL the node publishes, widest first. The extra entries are
    /// retried when the preferred CDN host refuses a download.
    private static func imageCandidates(from node: [String: Any]) -> [URL] {
        var urls: [URL] = []
        func add(_ raw: String?) {
            guard let raw, let url = URL(string: raw), !urls.contains(url) else { return }
            urls.append(url)
        }
        add(node["display_url"] as? String)
        if let resources = node["display_resources"] as? [[String: Any]] {
            for entry in ranked(resources, widthKey: "config_width") {
                add(entry["src"] as? String)
            }
        }
        if let candidates = (node["image_versions2"] as? [String: Any])?["candidates"] as? [[String: Any]] {
            for entry in ranked(candidates, widthKey: "width") {
                add(entry["url"] as? String)
            }
        }
        return urls
    }

    private static func videoCandidates(from node: [String: Any]) -> [URL] {
        var urls: [URL] = []
        if let raw = node["video_url"] as? String, let url = URL(string: raw) {
            urls.append(url)
        }
        if let versions = node["video_versions"] as? [[String: Any]] {
            for entry in ranked(versions, widthKey: "width") {
                guard let raw = entry["url"] as? String, let url = URL(string: raw), !urls.contains(url) else { continue }
                urls.append(url)
            }
        }
        return urls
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
              let postID = postIdentifier(from: sourceURL)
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
            postID: postIdentifier(from: url)
                ?? url.pathComponents.last(where: { $0 != "/" })
                ?? UUID().uuidString,
            author: "Instagram",
            authorAvatarURL: nil,
            caption: "",
            postedAt: nil,
            media: deduplicate(orderedMedia)
        )
    }

    // MARK: - oEmbed fallback (poster + author + title)

    /// Why Instagram is not handing over a post. The oEmbed endpoint keeps
    /// answering for posts the media routes refuse to serve, and its error
    /// payload names the actual reason, so a failed retry can say what is
    /// wrong instead of guessing between "private", "deleted", and "rate
    /// limited". Returns nil when Instagram gives no definite answer.
    static func unavailabilityReason(for url: URL) async -> String? {
        await unavailability(for: url)?.message
    }

    /// The classified reason, so callers can also act on it — an age or region
    /// gate is exactly what the authenticated resolver can archive, while a
    /// deleted post and a rate limit are not.
    static func unavailability(for url: URL) async -> InstagramUnavailability? {
        guard let code = shortcode(from: url)
            ?? postIdentifier(from: url)
            ?? queryMediaID(from: url).flatMap(shortcode(fromMediaID:)) else { return nil }
        var components = URLComponents(string: "https://www.instagram.com/api/v1/oembed/")!
        components.queryItems = [URLQueryItem(name: "url", value: "https://www.instagram.com/p/\(code)/")]
        guard let requestURL = components.url else { return nil }

        var request = URLRequest(url: requestURL)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(storiesUserAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        return unavailability(fromOEmbed: data, statusCode: http.statusCode)
    }

    static func unavailabilityReason(fromOEmbed data: Data, statusCode: Int) -> String? {
        unavailability(fromOEmbed: data, statusCode: statusCode)?.message
    }

    static func unavailability(fromOEmbed data: Data, statusCode: Int) -> InstagramUnavailability? {
        let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let message = (payload?["message"] as? String)?.lowercased()
        let gatingType = (payload?["gating_type"] as? String)?.lowercased()

        if message == "geoblock_required" || gatingType == "unappealable" {
            return .regionOrAge
        }
        if message == "no media match" || statusCode == 404 {
            return .missing
        }
        if statusCode == 429 || message?.contains("rate limit") == true {
            return .throttled
        }
        if statusCode == 200, payload?["version"] != nil {
            // Instagram still serves the post's metadata and preview image,
            // but it stopped publishing downloadable media to logged-out
            // clients, which is why the archive comes back empty.
            return .mediaWithheld
        }
        return nil
    }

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
              let postID = postIdentifier(from: sourceURL)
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
              let postID = postIdentifier(from: sourceURL)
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
        // Instagram answers some logged-out requests with a page shell that
        // carries no post data. Its generic artwork would otherwise be
        // archived as if it were the post.
        guard !isUnavailablePage(html) else { return nil }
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
        let postID = postIdentifier(from: sourceURL)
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

    /// Login walls, removed posts, and rate-limited shells. None of them carry
    /// post media, and each one names itself plainly.
    static func isUnavailablePage(_ html: String) -> Bool {
        let lowered = html.lowercased()
        if lowered.contains("<title>login • instagram</title>") { return true }
        let markers = [
            "sorry, this page isn't available",
            "the link you followed may be broken",
            "this content isn't available",
            "this post is no longer available",
            "this account is private",
            "help us keep instagram safe"
        ]
        return markers.contains { lowered.contains($0) }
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
