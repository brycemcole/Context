import AVKit
import SwiftUI
import WebKit
import UIKit

struct XGalleryItem: Identifiable, Hashable, Sendable {
    let post: XWebPost
    let media: XWebPost.Media
    var id: String { media.identity }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    static func items(from posts: [XWebPost], includeRetweets: Bool = true, profileHandle: String? = nil) -> [Self] {
        var seen = Set<String>()
        return posts.filter { post in
            includeRetweets || (post.isRetweet != true
                && profileHandle.map { post.handle.caseInsensitiveCompare($0) == .orderedSame } != false)
        }.flatMap { post in
            post.media.compactMap { media in
                guard seen.insert(media.identity).inserted else { return nil }
                return Self(post: post, media: media)
            }
        }
    }
}

struct XGallerySelection: Identifiable, Hashable {
    let initialID: String
    let items: [XGalleryItem]
    var id: String { initialID }
}

struct XMediaBrowser: View {
    @ObservedObject var model: VaultViewModel
    var initialRoute: XWebRoute = .timeline
    var embedded = false
    @StateObject private var session = makeSession()
    @State private var selection = "Timeline"
    @State private var query = ""
    @State private var showPage = false
    @State private var selectedPost: XGalleryItem?
    @State private var selectedMedia: XGallerySelection?
    @State private var savingIDs = Set<String>()
    @State private var savedIDs = Set<String>()
    @State private var saveError: String?
    @State private var confirmSignOut = false
    @State private var started = false
    @State private var activeProfile: String?
    @State private var editingQuery = false
    @State private var paginationFooterVisible = false
    @AppStorage("storage.gridColumnCount") private var columnCount = 3
    @AppStorage("twitter.openAsPost") private var openAsPost = true
    @AppStorage("twitter.hideRetweets") private var hideRetweets = false
    @AppStorage("twitter.profileVideos") private var profileVideos = false
    @AppStorage(ContextHighlightColor.defaultsKey) private var highlightColor: ContextHighlightColor = .blue

    private var items: [XGalleryItem] {
        XGalleryItem.items(from: session.posts, includeRetweets: !hideRetweets,
                           profileHandle: selection == "Profile" ? session.route.profileHandle : nil)
    }

    private func profileRoute(_ handle: String) -> XWebRoute {
        profileVideos ? .profileVideos(handle) : .profile(handle)
    }
    private var title: String {
        if selection == "Profile", let handle = activeProfile { return "@\(handle)" }
        return "Twitter"
    }

    var body: some View {
        ZStack {
            gallery
                .opacity(showPage ? 0 : 1)
                .allowsHitTesting(!showPage)
                .accessibilityHidden(showPage)
            XSessionWebView(webView: session.webView)
                .opacity(showPage ? 1 : 0)
                .allowsHitTesting(showPage)
                .accessibilityHidden(!showPage)
        }
        .modifier(XBrowserChrome(title: title, embedded: embedded))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showPage.toggle() } label: {
                    Image(systemName: showPage ? "square.grid.2x2" : "globe")
                }.accessibilityLabel(showPage ? "Show Gallery" : "Show X Page")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Sign In / Account", systemImage: "person.crop.circle") {
                        showPage = true
                        session.open(session.signedIn ? .timeline : .login)
                    }
                    if selection == "Profile" {
                        Button("Change Profile", systemImage: "person.crop.circle") { editingQuery = true }
                    }
                    Button("Reload", systemImage: "arrow.clockwise") { session.open(session.route) }
                    Toggle("Open Media as Post", isOn: $openAsPost)
                    Toggle("Hide Retweets", isOn: $hideRetweets)
                        .accessibilityIdentifier("twitter.hideRetweets")
                    Picker("Columns", selection: $columnCount) {
                        ForEach(2...4, id: \.self) { Text("\($0)").tag($0) }
                    }
                    Button("Clear X Login", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                        confirmSignOut = true
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("X media options")
            }
        }
        .task {
            guard !started else { return }
            started = true
            switch initialRoute {
            case .profile(let handle), .profileVideos(let handle): selection = "Profile"; query = handle; activeProfile = XWebRoute.handle(handle)
            case .search(let text): selection = "Search"; query = text; editingQuery = true
            case .bookmarks: selection = "Bookmarks"
            default: break
            }
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-ui-testing-content"),
               ProcessInfo.processInfo.environment["UI_TEST_X_GALLERY"] == "1" {
                if let handle = initialRoute.profileHandle, ProcessInfo.processInfo.environment["UI_TEST_X_PROFILE_MIXED"] == "1" {
                    openProfile(handle)
                } else {
                session.merge(ProcessInfo.processInfo.environment["UI_TEST_X_GALLERY_LARGE"] == "1"
                              ? Self.largeFixturePosts(handle: selection == "Profile" ? query : nil) : Self.fixturePosts)
                }
                if ProcessInfo.processInfo.environment["UI_TEST_X_RETWEET_FILTER"] == "1" {
                    session.merge([XWebPost(id: "444", author: "Reposter", handle: "reposter", text: "Reposted fixture", avatar: nil, date: nil,
                        media: [.init(kind: "photo", url: URL(string: "https://pbs.twimg.com/media/repost-only.jpg")!,
                                      thumbnail: nil, width: 800, height: 600)], isRetweet: true)])
                }
                if ProcessInfo.processInfo.environment["UI_TEST_X_REPEATED_PAGE"] == "1" {
                    let body = Self.fixturePaginationResponse(repeated: false)
                    let encoded = try? JSONSerialization.data(withJSONObject: body, options: [.fragmentsAllowed])
                    let literal = encoded.map { String(decoding: $0, as: UTF8.self) } ?? "''"
                    session.webView.loadHTMLString("<script>window.__contextXReadPage=async page=>({status:200,body:" + literal + "});</script>", baseURL: URL(string: "https://x.com/i/bookmarks"))
                    for _ in 0..<60 {
                        if (try? await session.webView.evaluateJavaScript("typeof window.__contextXReadPage === 'function'")) as? Bool == true { break }
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                }
                if ProcessInfo.processInfo.environment["UI_TEST_X_PAGINATION"] == "1" {
                    session.merge([], nextPage: XWebPageRequest(url: "https://x.com/i/api/graphql/fixture/Bookmarks?variables=%7B%7D",
                                                              headers: [:], cursor: "after-archive"))
                }
                return
            }
            #endif
            await session.refreshLogin()
            showPage = initialRoute == .login || !session.signedIn
            let route = initialRoute.profileHandle.map(profileRoute) ?? initialRoute
            session.open(session.signedIn || initialRoute == .login ? route : .login)
        }
        .onChange(of: session.needsLogin) { _, needed in if needed { showPage = true } }
        .onChange(of: session.signedIn) { _, signedIn in
            if signedIn && session.route == .login {
                session.open(initialRoute == .login ? .timeline : initialRoute.profileHandle.map(profileRoute) ?? initialRoute)
                showPage = false
            }
        }
        .confirmationDialog("Clear the X login stored on this device?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Clear X Login", role: .destructive) {
                showPage = true
                Task { await session.clearSession() }
            }
        }
        .alert("Could Not Archive Post", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK") { saveError = nil }
        } message: { Text(saveError ?? "") }
        .navigationDestination(item: $selectedPost) { item in
            XLivePostView(model: model, post: item.post) { await save(item.post) }
        }
        .navigationDestination(item: $selectedMedia) { request in
            XMediaDetail(request: request, model: model) { post in await save(post) }
        }
    }

    private var sourceFolders: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(["Timeline", "Bookmarks", "Profile", "Search"], id: \.self) { source in
                    Button {
                        selection = source
                        editingQuery = source == "Profile" || source == "Search"
                        showPage = false
                        if source == "Timeline" { session.open(.timeline) }
                        if source == "Bookmarks" { session.open(.bookmarks) }
                    } label: {
                        Label(source, systemImage: source == "Search" ? "magnifyingglass" : "folder.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(selection == source ? .white : Color.primary)
                            .padding(.horizontal, 12).padding(.vertical, 9)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(selection == source ? .regular.tint(highlightColor.color).interactive() : .regular.interactive(), in: .capsule)
                    .accessibilityIdentifier("twitter.source.\(source)")
                }
            }.padding(.horizontal, 12).padding(.vertical, 8)
        }
        .scrollClipDisabled()
        .fixedSize(horizontal: false, vertical: true)
    }

    private var gallery: some View {
        ScrollView {
            sourceFolders
            if editingQuery { queryEditor }
            if selection == "Profile", activeProfile != nil, !editingQuery { profileMediaPicker }
            if session.isLoading { ProgressView().padding() }
            if let error = session.error {
                Text(error).font(.footnote).foregroundStyle(.secondary).padding(8)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: min(4, max(2, columnCount))), spacing: 14) {
                ForEach(items) { item in
                    Button {
                        if openAsPost { selectedPost = item }
                        else { selectedMedia = XGallerySelection(initialID: item.id, items: items) }
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            XMediaThumbnail(media: item.media)
                                .aspectRatio(1, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                            if activeProfile?.caseInsensitiveCompare(item.post.handle) != .orderedSame || selection != "Profile" {
                                Text("@\(item.post.handle)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Media by @\(item.post.handle)")
                    .accessibilityIdentifier("twitter.media.\(item.post.id).\(item.id)")
                    .contextMenu {
                        Button("View Post", systemImage: "text.bubble") { selectedPost = item }
                        Button("Open Media", systemImage: "photo") {
                            selectedMedia = XGallerySelection(initialID: item.id, items: items)
                        }
                        Button(savedIDs.contains(item.post.id) ? "Archived" : "Archive Post", systemImage: "archivebox") {
                            Task { _ = await save(item.post) }
                        }.disabled(savedIDs.contains(item.post.id) || savingIDs.contains(item.post.id))
                        ShareLink(item: item.post.sourceURL)
                    }
                }
            }
            .padding(.horizontal, 12).padding(.top, 12)
            if items.isEmpty {
                ContentUnavailableView {
                    Label(session.isLoading || session.isLoadingMore ? "Loading Twitter…" : "No Media Loaded", systemImage: "photo.on.rectangle")
                } description: {
                    Text("Sign in on the X page, then browse a profile, search, bookmarks, or your timeline.")
                } actions: { Button("Open X Page") { showPage = true } }
                .padding(.top, 40)
            }
            VStack(spacing: 12) {
                if session.isLoadingMore || session.isLoading {
                    ProgressView("Loading more media…")
                } else {
                    Button("Load More Media") { session.loadMore(includeRetweets: !hideRetweets) }
                        .buttonStyle(.bordered)
                        .disabled(session.isLoading)
                }
                if let message = session.paginationMessage {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                    Button("Open X Page") { showPage = true }
                }
                if selection == "Profile", activeProfile != nil, session.route.profileHandle != nil {
                    Button("Search Older Media") { session.searchOlderProfileMedia() }
                        .buttonStyle(.bordered)
                        .disabled(session.isLoading || session.isLoadingMore)
                        .accessibilityIdentifier("twitter.searchOlder")
                }
                Text("\(items.count) media items").font(.caption).foregroundStyle(.secondary)
            }
            .padding()
            .onScrollVisibilityChange(threshold: 0.1) { visible in
                paginationFooterVisible = visible
                if visible && !items.isEmpty && session.paginationMessage == nil { session.loadMore(includeRetweets: !hideRetweets) }
            }
        }
        .background(Color(.systemBackground))
        .onChange(of: session.isLoadingMore) { wasLoading, isLoading in
            guard wasLoading, !isLoading, paginationFooterVisible, !items.isEmpty,
                  !session.isLoading, session.paginationMessage == nil else { return }
            session.loadMore(includeRetweets: !hideRetweets)
        }
        .refreshable { session.open(session.route) }
    }

    private var queryEditor: some View {
        HStack {
            TextField(selection == "Profile" ? "@username or profile URL" : "Search Twitter media", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit(submit)
                .accessibilityIdentifier("x.query")
            Button(action: submit) { Image(systemName: "arrow.right.circle.fill") }
                .accessibilityLabel("Browse X media")
                .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func submit() {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        showPage = false
        if selection == "Profile" {
            guard let handle = XWebRoute.handle(value) else { saveError = "Enter a valid X username or profile URL."; return }
            activeProfile = handle
            editingQuery = false
            openProfile(handle)
        } else { session.open(.search(value)) }
    }

    private var profileMediaPicker: some View {
        Picker("Profile Media", selection: $profileVideos) {
            Text("Photos").tag(false)
            Text("Videos").tag(true)
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 16).padding(.vertical, 4)
        .accessibilityIdentifier("twitter.profileMedia")
        .onChange(of: profileVideos) { _, _ in
            if let handle = activeProfile { openProfile(handle) }
        }
    }

    private func openProfile(_ handle: String) {
        let route = profileRoute(handle)
        session.open(route)
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-ui-testing-content"),
           ProcessInfo.processInfo.environment["UI_TEST_X_PROFILE_MIXED"] == "1" {
            session.webView.stopLoading()
            if let page = try? XWebPage.parse(Data(Self.fixtureProfileFeed(url: route.url).utf8)) { session.merge(page.posts) }
        }
        #endif
    }

    private func save(_ post: XWebPost) async -> Bool {
        if savedIDs.contains(post.id) { return true }
        guard savingIDs.insert(post.id).inserted else { return false }
        defer { savingIDs.remove(post.id) }
        let imported = await Self.archive(post, model: model)
        if imported { savedIDs.insert(post.id) }
        return imported
    }

    static func archive(_ post: XWebPost, model: VaultViewModel) async -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-ui-testing-content"),
           ProcessInfo.processInfo.environment["UI_TEST_X_GALLERY"] == "1" {
            if ProcessInfo.processInfo.environment["UI_TEST_X_ARCHIVE_DELAY"] == "1" {
                try? await Task.sleep(for: .seconds(6))
            }
            guard let payload = Self.fixtureArchive(post) else { return false }
            let imported = await model.importPayloads([payload])
            return imported
        }
        #endif
        let metadata: TweetLinkMetadata
        if post.incompleteMedia == true {
            if let resolved = await XWebSession.metadata(for: post.sourceURL), !resolved.media.isEmpty { metadata = resolved }
            else if let resolved = await TweetMetadataService.fetch(for: post.sourceURL), !resolved.media.isEmpty { metadata = resolved }
            else { return false }
        } else { metadata = post.metadata }
        guard let payload = await SocialPostArchiveService.makeImportPayload(from: metadata, sourceURL: post.sourceURL) else { return false }
        let imported = await model.importPayloads([payload])
        return imported
    }

    static var fixtureRelatedPosts: [XWebPost] {
        #if DEBUG
        fixturePosts
        #else
        []
        #endif
    }

    private static func makeSession() -> XWebSession {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-ui-testing-content"),
           ProcessInfo.processInfo.environment["UI_TEST_X_PAGINATION"] == "1" {
            return XWebSession(pageLoader: { request in
                try await Task.sleep(for: .milliseconds(200))
                let body = await Self.fixturePaginationResponse(repeated: ProcessInfo.processInfo.environment["UI_TEST_X_REPEATED_PAGE"] == "1")
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
        }
        #endif
        return XWebSession()
    }

    #if DEBUG
    static func fixtureProfileFeed(url: URL) -> String {
        let photo = #"{"content":{"tweet_results":{"result":{"rest_id":"7001","core":{"user_results":{"result":{"legacy":{"screen_name":"mixed_author","name":"Mixed Author"}}}},"legacy":{"full_text":"Profile photo","entities":{"media":[{"id_str":"photo-7001","type":"photo","media_url_https":"https://pbs.twimg.com/media/profile-photo.jpg"}]}}}}}}"#
        let video = #"{"content":{"tweet_results":{"result":{"rest_id":"7002","core":{"user_results":{"result":{"legacy":{"screen_name":"mixed_author","name":"Mixed Author"}}}},"legacy":{"full_text":"Profile video","extended_entities":{"media":[{"id_str":"video-7002","type":"video","media_url_https":"https://pbs.twimg.com/media/profile-video.jpg","video_info":{"variants":[{"content_type":"video/mp4","bitrate":1000,"url":"https://video.twimg.com/profile-video.mp4"}]}}]}}}}}}"#
        let handle = XWebRoute.handle(url.absoluteString) ?? "mixed_author"
        let entries = (url.query?.contains("filter=photo") == true ? photo : video).replacingOccurrences(of: "mixed_author", with: handle)
        return #"{"data":{"user":{"result":{"timeline":{"timeline":{"instructions":[{"entries":["# + entries + #"]}]}}}}}}"#
    }

    private static func fixturePaginationResponse(repeated: Bool) -> String {
        let id = repeated ? "111" : "900001"
        let handle = repeated ? "first_author" : "next_page"
        let image = repeated ? "fixture-one" : "after-archive"
        let cursor = repeated ? #",{"content":{"cursorType":"Bottom","value":"after-archive"}}"# : ""
        return """
        {"data":{"instructions":[{"entries":[{"content":{"tweet_results":{"result":{
        "rest_id":"\(id)","core":{"user_results":{"result":{"legacy":{"screen_name":"\(handle)","name":"Next Page"}}}},
        "legacy":{"full_text":"Loaded after archive","extended_entities":{"media":[{"type":"photo","media_url_https":"https://pbs.twimg.com/media/\(image).jpg"}]}}
        }}}}\(cursor)]}]}}
        """
    }

    private static func fixtureArchive(_ post: XWebPost) -> ImportPayload? {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let data = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 60)).jpegData(withCompressionQuality: 0.8) { context in
                UIColor.systemBlue.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 60, height: 60))
            }
            let file = root.appendingPathComponent("photo.jpg")
            try data.write(to: file)
            let document = SocialPostArchiveDocument(version: 1, platform: "X", sourceURL: post.sourceURL.absoluteString,
                postID: post.id, author: .init(displayName: post.author, handle: post.handle, profileURL: nil, avatarPath: nil),
                text: post.text, postedAt: nil,
                media: [.init(id: 0, kind: .photo, path: "media/01.jpg", sourceURL: post.media[0].url.absoluteString,
                              contentTypeIdentifier: "public.jpeg", byteCount: Int64(data.count), width: 60, height: 60)])
            let archive = try SocialPostArchiveService.createArchiveDataForTesting(document: document, mediaFiles: [file])
            return ImportPayload(data: archive, originalName: "\(post.handle)-\(post.id).contextpost", contentType: .contextSocialPost,
                                 kind: .document, sourceURL: post.sourceURL.absoluteString, sourceApplication: "X")
        } catch { return nil }
    }

    static var fixturePosts: [XWebPost] {
        let photo = XWebPost.Media(kind: "photo", url: URL(string: "https://pbs.twimg.com/media/fixture-one.jpg")!, thumbnail: nil, width: 800, height: 600)
        let second = XWebPost.Media(kind: "photo", url: URL(string: "https://pbs.twimg.com/media/fixture-two.jpg")!, thumbnail: nil, width: 800, height: 600)
        return [
            XWebPost(id: "111", author: "First Author", handle: "first_author", text: "First fixture post", avatar: nil, date: nil, media: [photo]),
            XWebPost(id: "222", author: "Second Author", handle: "second_author", text: "Second fixture post", avatar: nil, date: nil, media: [second]),
            XWebPost(id: "333", author: "Retweet", handle: "retweet", text: "Repeated media", avatar: nil, date: nil, media: [photo], isRetweet: true)
        ]
    }

    static func largeFixturePosts(handle: String?) -> [XWebPost] {
        let extra = (0..<60).map { index in
            XWebPost(id: String(1000 + index), author: handle ?? "Gallery Author", handle: handle ?? "gallery_author",
                text: "Gallery fixture post \(index)", avatar: nil, date: nil,
                media: [.init(kind: "photo", url: URL(string: "https://pbs.twimg.com/media/fixture-\(index).jpg")!,
                              thumbnail: nil, width: 120, height: 500)])
        }
        return handle == nil ? fixturePosts + extra : extra
    }
    #endif
}

private struct XBrowserChrome: ViewModifier {
    let title: String
    let embedded: Bool

    func body(content: Content) -> some View {
        if embedded {
            content
        } else {
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.large)
                .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
                .scrollEdgeEffectStyle(.soft, for: .all)
        }
    }
}

struct XRelatedMediaSection: View {
    @ObservedObject var model: VaultViewModel
    let sourceURL: URL
    let excludedMedia: Set<String>
    @StateObject private var session = XWebSession()
    @State private var selectedPost: XGalleryItem?
    @State private var showLogin = false
    @State private var isActive = false
    @State private var showsAuthorMedia = false
    @State private var findingSuggestions = false
    @AppStorage("twitter.hideRetweets") private var hideRetweets = false

    private var authorHandle: String? { XWebRoute.handle(sourceURL.absoluteString) }

    private var items: [XGalleryItem] {
        XGalleryItem.items(from: session.posts, includeRetweets: !hideRetweets).filter {
            $0.post.id != TweetMetadataService.statusID(in: sourceURL) && !excludedMedia.contains($0.id)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(showsAuthorMedia ? "More from @\(authorHandle ?? "")" : "More Like This").font(.title3.weight(.semibold))
                .accessibilityIdentifier("twitter.related.heading")
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 14) {
                ForEach(items) { item in
                    Button { selectedPost = item } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            XMediaThumbnail(media: item.media).aspectRatio(1, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                            Text("@\(item.post.handle)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Related media by @\(item.post.handle)")
                    .accessibilityIdentifier("twitter.related.\(item.post.id)")
                }
            }
            if session.isLoading || session.isLoadingMore || (findingSuggestions && items.isEmpty) {
                ProgressView("Loading related media…").frame(maxWidth: .infinity)
            } else if !session.signedIn && !isFixture {
                Text("Sign in to X to load related media.").font(.footnote).foregroundStyle(.secondary)
                Button("Sign In to X") { showLogin = true }.buttonStyle(.glass)
            } else {
                if items.isEmpty {
                    Text("X hasn’t returned related media for this post.").font(.footnote).foregroundStyle(.secondary)
                }
                if let message = session.paginationMessage ?? session.error {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
                if !isFixture {
                    Button("Load More Related Media") { session.loadMore(includeRetweets: !hideRetweets) }
                        .buttonStyle(.glass).frame(maxWidth: .infinity)
                }
            }
        }
        .background {
            XSessionWebView(webView: session.webView).frame(height: 600)
                .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
        }
        .task {
            isActive = true
            if isFixture {
                if !session.restoreRelated(sourceURL) { session.merge(XMediaBrowser.fixtureRelatedPosts) }
                return
            }
            await session.refreshLogin()
            if !Task.isCancelled && session.signedIn && session.posts.isEmpty {
                session.openRelated(sourceURL)
                if case .search = session.route { showsAuthorMedia = true }
            }
        }
        .onChange(of: session.isLoading) { _, loading in
            guard isActive, !loading, session.signedIn, session.posts.isEmpty, !session.isLoadingMore, session.error == nil else { return }
            if case .related = session.route { Task { await showAuthorMediaIfNoSuggestions() } }
            else if !showsAuthorMedia { session.loadMore(includeRetweets: !hideRetweets) }
        }
        .onDisappear { isActive = false; session.stopLoading() }
        .navigationDestination(item: $selectedPost) { item in
            XLivePostView(model: model, post: item.post) { await XMediaBrowser.archive(item.post, model: model) }
        }
        .navigationDestination(isPresented: $showLogin) { XMediaBrowser(model: model, initialRoute: .login) }
    }

    private var isFixture: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-ui-testing-content") && ProcessInfo.processInfo.environment["UI_TEST_X_GALLERY"] == "1"
        #else
        false
        #endif
    }

    // X only injects "Discover more" into some post pages; fall back to the author's media instead of an empty section.
    private func showAuthorMediaIfNoSuggestions() async {
        findingSuggestions = true
        defer { findingSuggestions = false }
        try? await Task.sleep(for: .seconds(4))
        guard isActive, items.isEmpty, case .related = session.route, let handle = authorHandle else { return }
        showsAuthorMedia = true
        session.openRelatedAuthorMedia(handle)
        for _ in 0..<40 where isActive && items.isEmpty && session.error == nil {
            try? await Task.sleep(for: .milliseconds(250))
        }
    }
}

private struct XSessionWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

private struct XMediaThumbnail: View {
    let media: XWebPost.Media
    var body: some View {
        GeometryReader { geometry in
            Group {
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-ui-testing-content"),
                   ProcessInfo.processInfo.environment["UI_TEST_X_GALLERY"] == "1" {
                    Image(uiImage: Self.fixtureImage).resizable().scaledToFill()
                } else {
                    remoteImage
                }
                #else
                remoteImage
                #endif
            }
                .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                .contentShape(Rectangle())
                .overlay(alignment: .bottomLeading) {
                    if media.kind != "photo" {
                        Image(systemName: "play.fill").foregroundStyle(.white).shadow(radius: 2).padding(8)
                    }
                }
        }
        .contentShape(Rectangle())
    }

    private var remoteImage: some View {
        AsyncImage(url: media.thumbnail ?? media.url) { image in image.resizable().scaledToFill() }
            placeholder: { Rectangle().fill(.quaternary).overlay { Image(systemName: "photo") } }
    }

    #if DEBUG
    private static let fixtureImage = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 500)).image { context in
        UIColor.systemBlue.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 120, height: 500))
        UIColor.systemTeal.setFill()
        context.fill(CGRect(x: 0, y: 180, width: 120, height: 140))
    }
    #endif
}

private struct XLivePostView: View {
    @ObservedObject var model: VaultViewModel
    @State private var request: SocialPostArchiveRequest

    init(model: VaultViewModel, post: XWebPost, initialMediaURL: URL? = nil, save: @escaping () async -> Bool) {
        self.model = model
        let entry = VaultEntry(id: UUID(), originalName: "\(post.handle)-\(post.id).contextpost",
            contentTypeIdentifier: "com.bryce.context.social-post", importedAt: Date(), plainByteCount: 0,
            encryptedByteCount: 0, blobName: "remote-preview", kind: .document,
            sourceURL: post.sourceURL.absoluteString)
        _request = State(initialValue: SocialPostArchiveRequest(entry: entry, remotePost: post,
            archivePreview: save, initialMediaURL: initialMediaURL))
    }

    var body: some View {
        SocialPostArchiveView(model: model, request: request)
    }
}

struct XArchiveButton: View {
    let save: () async -> Bool
    @State private var saving = false
    @State private var saved = false
    @State private var failed = false
    var body: some View {
        Button(saved ? "Archived" : saving ? "Saving…" : "Archive") {
            saving = true
            Task {
                saved = await save()
                saving = false
                failed = !saved
            }
        }
        .disabled(saving || saved)
        .accessibilityIdentifier("twitter.archive")
        .alert("Could Not Archive Post", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: { Text("The complete post could not be downloaded or saved. Try again from its X page.") }
    }
}

private struct XMediaDetail: View {
    let request: XGallerySelection
    @ObservedObject var model: VaultViewModel
    let save: (XWebPost) async -> Bool

    var body: some View {
        if let item = request.items.first(where: { $0.id == request.initialID }) {
            XLivePostView(model: model, post: item.post, initialMediaURL: item.media.url) { await save(item.post) }
        }
    }
}
