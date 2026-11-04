import AVKit
import AVFoundation
import SwiftUI
import UIKit

struct SocialPostArchiveRequest: Identifiable, Hashable {
    let id = UUID()
    let entry: VaultEntry
    var archiveURL: URL? = nil
    var onMove: (() -> Void)? = nil
    var onDetails: (() -> Void)? = nil
    var remotePost: XWebPost? = nil
    var archivePreview: (() async -> Bool)? = nil
    var initialMediaURL: URL? = nil

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

private struct ArchivedPostMediaPreviewRequest: Identifiable {
    let id = UUID()
    let media: [LoadedSocialPostArchive.Media]
    let initialID: Int
    let playbackCache: ArchivedPostPlaybackCache
    let model: VaultViewModel
    let entry: VaultEntry
    let platform: String
    let sourceURL: String
    var revealRelated: (() -> Void)? = nil
}

struct SocialPostArchiveView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: VaultViewModel
    let request: SocialPostArchiveRequest
    @State private var playbackCache = ArchivedPostPlaybackCache()
    @Namespace private var zoomNamespace
    @State private var loaded: LoadedSocialPostArchive?
    @State private var loadError: String?
    @State private var sourceURL: URL?
    @State private var mediaPreview: ArchivedPostMediaPreviewRequest?
    @State private var isSavingArchiveMedia = false
    @State private var isRebuildingArchive = false
    @State private var xProfile: String?
    @State private var instagramProfile: String?
    @State private var tumblrProfile: String?
    @State private var revealRelatedAfterDismiss = false
    @State private var relatedScrollRevision = 0

    /// Size plus the first bytes separate a payload that lost its index from
    /// one that was never a bundle at all.
    private static func describeBundle(at url: URL) -> String {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64
        var header = "?"
        if let handle = try? FileHandle(forReadingFrom: url) {
            if let bytes = try? handle.read(upToCount: 8) {
                header = bytes.map { String(format: "%02x", $0) }.joined()
            }
            try? handle.close()
        }
        return "token=\(VaultPrivacyLog.fileToken(url.lastPathComponent)) bytes=\(size.map(String.init) ?? "?") header=\(header)"
    }

    private var canRebuildArchive: Bool {
        request.remotePost == nil && (request.entry.isSocialPostArchive || request.entry.isArchivableSocialPost)
    }

    /// A bundle that cannot be read is usually one that was stored without its
    /// index. The post itself is still reachable from its source URL, so offer
    /// to fetch and store it again instead of leaving the entry unopenable.
    private func rebuildArchive() async {
        guard canRebuildArchive, !isRebuildingArchive else { return }
        isRebuildingArchive = true
        defer { isRebuildingArchive = false }
        var outcome = await model.retrySocialPostArchiveReportingOutcome(request.entry)
        var waitedForRunningPass = false
        if outcome == .alreadyRunning {
            await model.waitForLinkWork(request.entry.id)
            waitedForRunningPass = true
            outcome = .archived
        }
        guard let refreshed = model.manifest.entries.first(where: { $0.id == request.entry.id }),
              refreshed.isSocialPostArchive,
              waitedForRunningPass || refreshed.blobName != request.entry.blobName,
              let archiveURL = await model.previewURL(for: refreshed) else {
            switch outcome {
            case .failed(let message):
                loadError = message
            case .alreadyRunning:
                loadError = "A retry for this post is already in progress."
            case .cancelled:
                loadError = "The archive retry did not complete."
            case .archived:
                loadError = "The post archive could not be opened."
            }
            return
        }
        do {
            let archive = try await Task.detached(priority: .userInitiated) {
                try SocialPostArchiveService.loadArchive(at: archiveURL, extractMedia: false)
            }.value
            loadError = nil
            loaded = archive
        } catch {
            VaultPrivacyLog.failure("failed to open rebuilt social archive", error: error, category: "social-archive")
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            loadError = "This post bundle could not be opened. " + detail
        }
    }

    var body: some View {
        Group {
                if let loaded {
                    postContent(loaded)
                } else if let loadError {
                    ContentUnavailableView(
                        "Archive Unavailable",
                        systemImage: "exclamationmark.triangle",
                        description: Text(loadError)
                    )
                    .overlay(alignment: .bottom) {
                        if canRebuildArchive {
                            Button {
                                Task { await rebuildArchive() }
                            } label: {
                                if isRebuildingArchive {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text("Rebuild From Source")
                                }
                            }
                            .buttonStyle(.glassProminent)
                            .disabled(isRebuildingArchive)
                            .padding(.bottom, 32)
                        }
                    }
                } else {
                    CloudEntryLoadingView(model: model, entry: request.entry, title: "Opening encrypted post archive…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Color(.systemGroupedBackground))
            .scrollEdgeEffectStyle(.soft, for: .all)
            .navigationTitle(request.remotePost == nil ? "Archived Post" : "Post")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    if let archive = request.archivePreview { XArchiveButton(save: archive) }
                    else { manageMenu }
                }
            }
        .task(id: request.id) {
            var resolvedArchiveURL: URL?
            do {
                guard loaded == nil else { return }
                if let post = request.remotePost {
                    let archive = post.previewArchive()
                    loaded = archive
                    if let initialURL = request.initialMediaURL,
                       let item = archive.media.first(where: { $0.fileURL == initialURL }) {
                        mediaPreview = previewRequest(archive, initialID: item.id)
                    }
                    return
                }
                let archiveURL: URL
                if let url = request.archiveURL {
                    archiveURL = url
                } else if request.entry.isSocialPostArchive, let url = await model.previewURL(for: request.entry) {
                    archiveURL = url
                } else {
                    await rebuildArchive()
                    if loaded == nil && loadError == nil {
                        loadError = "This post bundle could not be opened."
                    }
                    return
                }
                resolvedArchiveURL = archiveURL
                try Task.checkCancellation()
                let archive = try await Task.detached(priority: .userInitiated) {
                    try SocialPostArchiveService.loadArchive(at: archiveURL, extractMedia: false)
                }.value
                guard !Task.isCancelled else {
                    await archive.extraction?.close()
                    return
                }
                loaded = archive
            } catch is CancellationError {
            } catch {
                VaultPrivacyLog.failure("failed to open social archive", error: error, category: "social-archive")
                if let resolvedArchiveURL {
                    VaultPrivacyLog.warning(
                        "unreadable bundle " + Self.describeBundle(at: resolvedArchiveURL),
                        category: "social-archive"
                    )
                }
                let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                loadError = "This post bundle could not be opened. " + detail
                if canRebuildArchive {
                    await rebuildArchive()
                }
            }
        }
        .onDisappear {
            if mediaPreview == nil {
                playbackCache.removeAll()
                let extraction = loaded?.extraction
                let remoteResources = loaded?.remoteResources
                Task { await extraction?.close(); await remoteResources?.close() }
                loaded = nil
            }
        }
        .fullScreenCover(item: $mediaPreview, onDismiss: {
            if revealRelatedAfterDismiss {
                revealRelatedAfterDismiss = false
                relatedScrollRevision += 1
            }
        }) { request in
            ArchivedPostMediaFullscreenViewer(request: request)
                .navigationTransition(.zoom(sourceID: request.initialID, in: zoomNamespace))
        }
        .navigationDestination(isPresented: Binding(get: { xProfile != nil }, set: { if !$0 { xProfile = nil } })) {
            if let xProfile {
                XMediaBrowser(model: model, initialRoute: .profile(xProfile))
            }
        }
        .navigationDestination(isPresented: Binding(get: { tumblrProfile != nil }, set: { if !$0 { tumblrProfile = nil } })) {
            if let tumblrProfile { TumblrGalleryView(model: model, blog: tumblrProfile) }
        }
        .navigationDestination(isPresented: Binding(get: { instagramProfile != nil }, set: { if !$0 { instagramProfile = nil } })) {
            if let instagramProfile {
                InstagramProfileView(model: model, handle: instagramProfile, destinationFolderID: liveEntry.folderID)
            }
        }
        .sheet(isPresented: sourceSheetPresented) {
            if let sourceURL {
                InAppSafariView(url: sourceURL)
                    .ignoresSafeArea()
            }
        }
    }

    private func openOriginal(_ url: URL) {
        UIApplication.shared.open(url, options: [.universalLinksOnly: true]) { opened in
            if !opened { sourceURL = url }
        }
    }

    private var liveEntry: VaultEntry {
        model.entry(withID: request.entry.id) ?? request.entry
    }

    private var manageMenu: some View {
        let entry = liveEntry
        return Menu {
            Button {
                model.setFavorite(!entry.favorite, for: entry)
            } label: {
                Label(entry.favorite ? "Unfavorite" : "Favorite", systemImage: entry.favorite ? "star.slash" : "star")
            }
            if let loaded, !loaded.media.isEmpty {
                Button {
                    guard !isSavingArchiveMedia else { return }
                    isSavingArchiveMedia = true
                    Task {
                        let ok = await model.replaceArchive(entry, with: loaded.media, sourceApplication: loaded.document.platform, sourceURL: loaded.document.sourceURL)
                        isSavingArchiveMedia = false
                        if ok { dismiss() }
                    }
                } label: {
                    Label("Save Media to Folder & Replace Post", systemImage: "square.and.arrow.down.on.square")
                }
                .disabled(isSavingArchiveMedia)
            }
            if let onDetails = request.onDetails {
                Button { dismiss(); onDetails() } label: { Label("Details", systemImage: "info.circle") }
            }
            if let onMove = request.onMove {
                Button { dismiss(); onMove() } label: { Label("Move", systemImage: "folder") }
            }
            if canRebuildArchive {
                Button {
                    Task { await rebuildArchive() }
                } label: {
                    Label("Rebuild From Source", systemImage: "arrow.clockwise")
                }
                .disabled(isRebuildingArchive)
            }
            Button(role: .destructive) {
                model.moveToTrash(entryIDs: [entry.id])
                dismiss()
            } label: {
                Label("Move to Trash", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("More options")
    }

    private func previewRequest(_ archive: LoadedSocialPostArchive, initialID: Int) -> ArchivedPostMediaPreviewRequest {
        ArchivedPostMediaPreviewRequest(
            media: archive.media,
            initialID: initialID,
            playbackCache: playbackCache,
            model: model,
            entry: liveEntry,
            platform: archive.document.platform,
            sourceURL: archive.document.sourceURL,
            revealRelated: relatedSourceURL == nil ? nil : { revealRelatedAfterDismiss = true }
        )
    }

    private var originalURL: URL? {
        loaded.flatMap { URL(string: $0.document.sourceURL) }
    }

    private var relatedSourceURL: URL? {
        guard loaded?.document.platform == "X", let url = originalURL,
              ["x.com", "www.x.com", "twitter.com", "www.twitter.com"].contains(url.host),
              TweetMetadataService.statusID(in: url) != nil else { return nil }
        return url
    }

    private var sourceSheetPresented: Binding<Bool> {
        Binding(
            get: { sourceURL != nil },
            set: { if !$0 { sourceURL = nil } }
        )
    }

    private func postContent(_ archive: LoadedSocialPostArchive) -> some View {
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                authorHeader(archive)

                if !archive.document.text.isEmpty {
                    Text(archive.document.text)
                        .font(.body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityLabel("Post text")
                }

                if !archive.media.isEmpty {
                    HStack {
                        Label(
                            "\(archive.media.count) media item\(archive.media.count == 1 ? "" : "s")",
                            systemImage: "photo.on.rectangle.angled"
                        )
                        .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(request.remotePost == nil ? "Saved offline" : "Online preview")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    ForEach(Array(archive.media.enumerated()), id: \.element.id) { index, item in
                        VStack(alignment: .leading, spacing: 8) {
                            // A single-item post has nothing to page through, so
                            // it carries no position readout.
                            if archive.media.count > 1 {
                                Text("\(index + 1) of \(archive.media.count)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            ArchivedPostMediaView(item: item, playbackCache: playbackCache, isSuspended: mediaPreview != nil)
                                .matchedTransitionSource(id: item.id, in: zoomNamespace)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    mediaPreview = previewRequest(archive, initialID: item.id)
                                }
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction {
                                    mediaPreview = previewRequest(archive, initialID: item.id)
                                }
                        }
                    }
                }

                if let relatedSourceURL {
                    Divider()
                    XRelatedMediaSection(model: model, sourceURL: relatedSourceURL,
                        excludedMedia: Set(archive.media.compactMap { item in
                            guard let url = URL(string: item.metadata.sourceURL) else { return nil }
                            return XWebPost.Media(kind: item.metadata.kind.rawValue, url: url, thumbnail: nil, width: nil, height: nil).identity
                        }))
                        .id("twitter.related")
                }

                if let originalURL {
                    Button {
                        openOriginal(originalURL)
                    } label: {
                        Label("View Original on \(archive.document.platform)", systemImage: "safari")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                }
                if !archive.media.isEmpty {
                    Button {
                        guard !isSavingArchiveMedia else { return }
                        isSavingArchiveMedia = true
                        Task {
                            await model.saveArchiveMedia(archive.media, sourceApplication: archive.document.platform, sourceURL: archive.document.sourceURL, destinationFolderID: liveEntry.folderID)
                            isSavingArchiveMedia = false
                        }
                    } label: {
                        if isSavingArchiveMedia {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                        } else {
                            Label("Save All Media (\(archive.media.count))", systemImage: "square.and.arrow.down")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .disabled(isSavingArchiveMedia)
                }
                if let originalURL {
                    ArchivedWebsitePreview(url: originalURL)
                }
            }
            .padding(18)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: relatedScrollRevision) { _, _ in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { proxy.scrollTo("twitter.related", anchor: .top) }
        }
        }
    }

    private func authorHeader(_ archive: LoadedSocialPostArchive) -> some View {
        let handle = archive.document.platform == "X" ? archive.document.author.handle.flatMap(XWebRoute.handle) : nil
        let tumblr = archive.document.platform.caseInsensitiveCompare("Tumblr") == .orderedSame
            ? (archive.document.author.handle ?? URL(string: archive.document.sourceURL).flatMap { TumblrMediaService.apiPostAddress($0)?.blog }) : nil
        let instagram = archive.document.platform.caseInsensitiveCompare("Instagram") == .orderedSame
            ? archive.document.author.handle.flatMap(InstagramWebSession.profileHandle) : nil
        return Button {
            if let handle { xProfile = handle }
            else if let instagram { instagramProfile = instagram }
            else { tumblrProfile = tumblr }
        } label: {
        HStack(alignment: .center, spacing: 12) {
            Group {
                if request.remotePost != nil, let avatarURL = archive.avatarURL {
                    AsyncImage(url: avatarURL) { image in image.resizable().scaledToFill() }
                        placeholder: { Image(systemName: "person.crop.circle.fill").resizable() }
                } else if let avatarURL = archive.avatarURL {
                    ArchivedPostImageView(url: avatarURL, maxPixelSize: 160, contentMode: .fill)
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable()
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 2) {
                Text(archive.document.author.displayName)
                    .font(.headline)
                if let handle = archive.document.author.handle, !handle.isEmpty {
                    Text("@\(handle)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if let postedAt = archive.document.postedAt {
                    Text(postedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Text(archive.document.platform)
                .font(.caption.bold())
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.secondary.opacity(0.12), in: Capsule())
        }
        .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(handle == nil && tumblr == nil && instagram == nil)
        .accessibilityIdentifier(instagram != nil ? "social.instagramAuthor" : tumblr != nil ? "social.tumblrAuthor" : handle == nil ? "social.author" : "social.xAuthor")
        .accessibilityHint(instagram != nil ? "Opens this author’s Instagram profile" : tumblr != nil ? "Opens this author’s Tumblr media gallery" : handle == nil ? "" : "Opens this author’s X media gallery")
    }
}

private struct ArchivedPostMediaView: View {
    let item: LoadedSocialPostArchive.Media
    let playbackCache: ArchivedPostPlaybackCache
    var isSuspended = false
    @State private var preparedURL: URL?
    @State private var isGIFFile = false
    @State private var loadFailed = false

    var body: some View {
        Group {
            if let preparedURL {
                switch item.metadata.kind {
                case .photo where isGIFFile, .animatedGIF where isGIFFile:
                    ArchivedPostGIFView(url: preparedURL, isSuspended: isSuspended)
                case .photo:
                    ArchivedPostImageView(url: preparedURL)
                case .video, .animatedGIF:
                    ArchivedPostInlineVideoView(playback: playbackCache.playback(for: preparedURL), isSuspended: isSuspended)
                }
            } else if loadFailed {
                Label("Media unavailable", systemImage: "exclamationmark.triangle")
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 240)
            }
        }
        .task(id: item.fileURL) {
            do {
                let url = try await item.preparedPlaybackURL()
                guard !Task.isCancelled else { return }
                if item.metadata.kind != .video {
                    isGIFFile = await ArchivedPostGIFView.isGIF(at: url)
                    guard !Task.isCancelled else { return }
                }
                preparedURL = url
            } catch is CancellationError {
            } catch {
                loadFailed = true
            }
        }
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .accessibilityLabel("Archived \(item.metadata.kind == .photo ? "image" : "video")")
    }
}

/// Reddit saves the original GIF file, which AVPlayer cannot play; X's
/// "GIFs" are MP4s and keep the looping video path.
private struct ArchivedPostGIFView: View {
    @Environment(\.scenePhase) private var scenePhase
    let url: URL
    let isSuspended: Bool
    @State private var poster: UIImage?
    @State private var isOnScreen = false

    static func isGIF(at url: URL) async -> Bool {
        await Task.detached(priority: .userInitiated) { VaultImageLoader.isAnimatedImage(at: url) }.value
    }

    var body: some View {
        Group {
            if let poster {
                ArchivedPostAnimatedImage(
                    poster: poster,
                    url: url,
                    isPlaying: isOnScreen && !isSuspended && scenePhase == .active
                )
                .aspectRatio(poster.size, contentMode: .fit)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 240)
            }
        }
        .onScrollVisibilityChange(threshold: 0.4) { isOnScreen = $0 }
        .task(id: url) {
            poster = await VaultImageLoader.mangaPageImage(at: url, maxPixelSize: 2_048)
        }
    }
}

private struct ArchivedPostAnimatedImage: UIViewRepresentable {
    let poster: UIImage
    let url: URL
    let isPlaying: Bool

    final class Coordinator {
        let playback = VaultGIFPlayback()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIImageView {
        let imageView = UIImageView(image: poster)
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return imageView
    }

    func updateUIView(_ imageView: UIImageView, context: Context) {
        context.coordinator.playback.update(url: url, isPlaying: isPlaying, imageView: imageView)
    }

    static func dismantleUIView(_ imageView: UIImageView, coordinator: Coordinator) {
        coordinator.playback.stop()
    }
}

private struct ArchivedPostImageView: View {
    let url: URL
    var maxPixelSize: Int = 2_048
    var contentMode: ContentMode = .fit
    @State private var image: UIImage?
    @State private var loadFailed = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else if loadFailed {
                Image(systemName: "photo.badge.exclamationmark")
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 240)
            }
        }
        .task(id: url) {
            let decoded = await VaultImageLoader.mangaPageImage(at: url, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled else { return }
            image = decoded
            loadFailed = decoded == nil
        }
    }
}

@MainActor
final class ArchivedPostPlaybackCache {
    private var entries: [URL: ArchivedPostPlayback] = [:]
    private var order: [URL] = []

    func removeAll() {
        for playback in entries.values {
            playback.player.cancelPendingPrerolls()
            playback.player.pause()
        }
        entries.removeAll()
        order.removeAll()
    }

    func playback(for url: URL) -> ArchivedPostPlayback {
        order.removeAll { $0 == url }
        order.append(url)
        if let existing = entries[url] { return existing }
        let playback = ArchivedPostPlayback(url: url)
        entries[url] = playback
        while order.count > 3 {
            entries.removeValue(forKey: order.removeFirst())
        }
        return playback
    }
}

@MainActor
@Observable
final class ArchivedPostPlayback {
    let player: AVPlayer
    private(set) var poster: UIImage?
    private(set) var aspectRatio: CGFloat = 16.0 / 9.0
    var loops = true
    private var statusObservation: NSKeyValueObservation?
    private var didPreroll = false

    init(url: URL) {
        player = AVPlayer(url: url)
        player.actionAtItemEnd = .none
        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.loops else { return }
                self.player.seek(to: .zero)
                self.player.play()
            }
        }
        player.automaticallyWaitsToMinimizeStalling = false
        player.allowsExternalPlayback = true
        if let item = player.currentItem {
            statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in
                    guard let self, self.player.currentItem?.status == .readyToPlay,
                          !self.didPreroll else { return }
                    self.didPreroll = true
                    if self.player.rate == 0 {
                        self.player.preroll(atRate: 1)
                    }
                }
            }
        }
    }

    func preparePoster() async {
        guard poster == nil, let asset = player.currentItem?.asset else { return }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1_280, height: 1_280)
        if let result = try? await generator.image(at: .zero), !Task.isCancelled {
            poster = UIImage(cgImage: result.image)
        }
    }

    func loadAspectRatio() async {
        guard let asset = player.currentItem?.asset,
              let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) else { return }
        let rect = CGRect(origin: .zero, size: size).applying(transform)
        guard rect.width != 0, rect.height != 0 else { return }
        aspectRatio = abs(rect.width / rect.height)
    }

    func play() {
        didPreroll = true
        player.cancelPendingPrerolls()
        player.playImmediately(atRate: 1)
    }
}

/// Compact glass status that drops in from the top of a screen. A `nil`
/// fraction shows the title alone; otherwise the bar reflects real progress.
struct CloudStatusPill: View {
    let title: String
    let fraction: Double?

    var body: some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.footnote.weight(.medium).monospacedDigit())
                .lineLimit(1)
            if let fraction {
                ProgressView(value: min(1, max(0, fraction)), total: 1)
                    .progressViewStyle(.linear)
                    .frame(width: 150)
                    .animation(.easeOut(duration: 0.35), value: fraction)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// Watches the iCloud download of the file an entry is about to open and
/// shows iCloud's own percentage. Renders nothing when the file is already on
/// this iPhone, unless `localTitle` asks for a plain status.
struct CloudDownloadPill: View {
    @ObservedObject var model: VaultViewModel
    let entry: VaultEntry
    var finishedTitle = "Opening video…"
    var localTitle: String?
    @State private var phase = Phase.checking
    @State private var fraction = 0.0

    private enum Phase { case checking, local, downloading }

    var body: some View {
        ZStack(alignment: .top) {
            switch phase {
            case .downloading:
                CloudStatusPill(title: downloadTitle, fraction: fraction)
            case .local:
                if let localTitle { CloudStatusPill(title: localTitle, fraction: nil) }
            case .checking:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity)
        .animation(.easeOut(duration: 0.25), value: phase)
        .allowsHitTesting(false)
        .task(id: entry.id) {
            guard let url = await model.pendingCloudDownloadURL(for: entry) else {
                phase = .local
                return
            }
            phase = .downloading
            let monitor = VaultCloudDownloadProgress(url: url)
            defer { monitor.stop() }
            for await value in monitor.updates {
                if let value { fraction = max(fraction, value) }
            }
        }
    }

    private var downloadTitle: String {
        if fraction >= 1 { return finishedTitle }
        if fraction > 0 { return "Downloading from iCloud · \(Int(fraction * 100))%" }
        return "Waiting for iCloud…"
    }
}

/// Loading state for screens that open an entry's whole file first.
struct CloudEntryLoadingView: View {
    @ObservedObject var model: VaultViewModel
    let entry: VaultEntry
    let title: String

    var body: some View {
        Color.clear
            .overlay(alignment: .top) {
                CloudDownloadPill(model: model, entry: entry, finishedTitle: title, localTitle: title)
                    .padding(.top, 12)
            }
    }
}

struct VideoLayerView: UIViewRepresentable {
    let player: AVPlayer
    var gravity: AVLayerVideoGravity = .resizeAspect
    var onReadyForDisplay: (@MainActor @Sendable (Bool) -> Void)? = nil

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var readyObservation: NSKeyValueObservation?
    }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = gravity
        view.isUserInteractionEnabled = false
        observeReadiness(view)
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
            observeReadiness(view)
        }
    }

    private func observeReadiness(_ view: PlayerView) {
        guard let onReadyForDisplay else { return }
        view.readyObservation = view.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
            let ready = layer.isReadyForDisplay
            Task { @MainActor in onReadyForDisplay(ready) }
        }
    }
}

private struct ArchivedPostInlineVideoView: View {
    @Environment(\.scenePhase) private var scenePhase
    let playback: ArchivedPostPlayback
    let isSuspended: Bool
    @State private var isOnScreen = false

    private var shouldPlay: Bool { isOnScreen && scenePhase == .active }

    var body: some View {
        Color.black
            .aspectRatio(playback.aspectRatio, contentMode: .fit)
            .overlay { VideoLayerView(player: playback.player) }
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "speaker.slash.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .glassEffect(.regular, in: .circle)
                    .padding(10)
            }
            .task(id: ObjectIdentifier(playback)) { await playback.loadAspectRatio() }
            .onScrollVisibilityChange(threshold: 0.4) { isOnScreen = $0 }
            .onChange(of: shouldPlay, initial: true) { _, play in
                if !isSuspended { apply(play) }
            }
            .onChange(of: isSuspended) { _, suspended in
                if !suspended { apply(shouldPlay) }
            }
            .onAppear { if !isSuspended { apply(shouldPlay) } }
            .onDisappear { if !isSuspended { playback.player.pause() } }
    }

    private func apply(_ play: Bool) {
        playback.player.isMuted = true
        playback.loops = true
        if play { playback.player.play() } else { playback.player.pause() }
    }
}

struct VideoPlaybackControls: View {
    let player: AVPlayer
    var play: (() -> Void)? = nil
    @Binding var isScrubbing: Bool
    var showsMute = true
    @State private var isPlaying = true
    @State private var isMuted = false
    @State private var time = 0.0
    @State private var duration = 0.0
    @State private var bufferedEnd = 0.0
    @State private var observer: Any?
    @State private var seeker = ScrubSeeker()
    @State private var resumesAfterScrub = false
    @State private var isSettlingSeek = false

    init(player: AVPlayer, play: (() -> Void)? = nil, isScrubbing: Binding<Bool>, showsMute: Bool = true) {
        self.player = player
        self.play = play
        _isScrubbing = isScrubbing
        self.showsMute = showsMute
    }

    var body: some View {
        HStack(spacing: 10) {
            controlButton(isPlaying ? "pause.fill" : "play.fill", label: isPlaying ? "Pause" : "Play") {
                if isPlaying { player.pause() } else if let play { play() } else { player.playImmediately(atRate: 1) }
            }
            scrubber
            if showsMute {
                controlButton(isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", label: isMuted ? "Unmute" : "Mute") {
                    isMuted.toggle()
                    player.isMuted = isMuted
                }
            }
        }
        .onAppear {
            isMuted = player.isMuted
            let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
            observer = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { t in
                MainActor.assumeIsolated {
                    isPlaying = player.rate != 0
                    let dragging = isScrubbing && player.rate == 0
                    if let item = player.currentItem {
                        let d = item.duration.seconds
                        if d.isFinite { duration = d }
                        bufferedEnd = Self.bufferedEnd(of: item, around: dragging ? time : t.seconds)
                    }
                    if !dragging, !isSettlingSeek, t.seconds.isFinite { time = t.seconds }
                }
            }
        }
        .onDisappear {
            if let observer { player.removeTimeObserver(observer) }
            observer = nil
        }
    }

    private var scrubber: some View {
        GeometryReader { proxy in
            let inset: CGFloat = 16
            let trackWidth = max(proxy.size.width - inset * 2, 1)
            let progress = duration > 0 ? min(max(time / duration, 0), 1) : 0
            let buffered = duration > 0 ? min(max(bufferedEnd / duration, progress), 1) : 0
            let knob: CGFloat = isScrubbing ? 18 : 12
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.22)).frame(height: 4)
                Capsule().fill(.white.opacity(0.45)).frame(width: trackWidth * buffered, height: 4)
                Capsule().fill(.white).frame(width: trackWidth * progress, height: 4)
                Circle()
                    .fill(.white)
                    .frame(width: knob, height: knob)
                    .offset(x: trackWidth * progress - knob / 2)
            }
            .padding(.horizontal, inset)
            .frame(width: proxy.size.width, height: proxy.size.height)
            .contentShape(Rectangle())
            .gesture(
                // Zero distance claims the touch immediately, before paging or swipe-to-dismiss can start.
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isScrubbing {
                            resumesAfterScrub = player.rate != 0
                            player.pause()
                            withAnimation(.snappy(duration: 0.15)) { isScrubbing = true }
                        }
                        let fraction = min(max((value.location.x - inset) / trackWidth, 0), 1)
                        time = fraction * duration
                        seeker.seek(player, to: time)
                    }
                    .onEnded { _ in
                        isSettlingSeek = true
                        let resume = resumesAfterScrub
                        resumesAfterScrub = false
                        seeker.seek(player, to: time) {
                            isSettlingSeek = false
                            guard resume else { return }
                            if let play { play() } else { player.playImmediately(atRate: 1) }
                        }
                        withAnimation(.snappy(duration: 0.15)) { isScrubbing = false }
                    }
            )
        }
        .frame(height: 44)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement()
        .accessibilityLabel("Scrub Video")
        .accessibilityValue(Duration.seconds(time).formatted(.time(pattern: .minuteSecond)))
        .accessibilityAdjustableAction { direction in
            let step: Double = direction == .increment ? 5 : -5
            time = min(max(time + step, 0), duration)
            player.seek(to: CMTime(seconds: time, preferredTimescale: 600))
        }
    }

    private static func bufferedEnd(of item: AVPlayerItem, around seconds: Double) -> Double {
        let ranges = item.loadedTimeRanges.map(\.timeRangeValue)
        let containing = ranges.first { range in
            let start = range.start.seconds, end = range.end.seconds
            return start.isFinite && end.isFinite && seconds >= start - 0.5 && seconds <= end + 0.5
        }
        let end = (containing ?? ranges.max { $0.end.seconds < $1.end.seconds })?.end.seconds ?? 0
        return end.isFinite ? end : 0
    }

    private func controlButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.headline)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Issues one exact seek at a time and always chases the newest target, so frames
/// render while scrubbing instead of every drag update cancelling the previous seek.
@MainActor
final class ScrubSeeker {
    private var pendingTarget: Double?
    private var isSeeking = false
    private var completions: [() -> Void] = []

    func seek(_ player: AVPlayer, to seconds: Double, completion: (() -> Void)? = nil) {
        pendingTarget = seconds
        if let completion { completions.append(completion) }
        guard !isSeeking else { return }
        chase(player)
    }

    private func chase(_ player: AVPlayer) {
        guard let target = pendingTarget else {
            let finished = completions
            completions.removeAll()
            finished.forEach { $0() }
            return
        }
        pendingTarget = nil
        isSeeking = true
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero
        ) { [weak self, weak player] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isSeeking = false
                if let player { self.chase(player) }
            }
        }
    }
}

private struct ArchivedPostMediaFullscreenViewer: View {
    @Environment(\.dismiss) private var dismiss
    let request: ArchivedPostMediaPreviewRequest
    @State private var selectedID: Int
    @State private var shareURL: URL?
    @State private var isScrubbing = false
    @State private var isZoomed = false
    @State private var isSaving = false
    @State private var savedNotice: String?
    @State private var saveFeedback = 0

    init(request: ArchivedPostMediaPreviewRequest) {
        self.request = request
        _selectedID = State(initialValue: request.initialID)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TabView(selection: $selectedID) {
                let selected = selectedIndex
                ForEach(Array(request.media.enumerated()), id: \.element.id) { index, item in
                    ArchivedPostFullscreenPage(
                        item: item,
                        isSelected: index == selected,
                        isNearby: abs(index - selected) <= 1,
                        isScrubbing: $isScrubbing,
                        isZoomed: $isZoomed,
                        playbackCache: request.playbackCache
                    )
                        .tag(item.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .scrollDisabled(isScrubbing)

            VStack {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                            .glassEffect(.regular.interactive(), in: .circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close Viewer")
                    Spacer()
                    // The position readout lives at the top so the bottom of the
                    // video belongs to the playback controls. A single-item post
                    // has nothing to page through, so it shows no counter.
                    if request.media.count > 1 {
                        ArchivedPostPageCounter(index: selectedIndex, count: request.media.count)
                        Spacer()
                    }
                    ArchivedPostViewerActionsMenu(
                        model: request.model,
                        entry: request.entry,
                        selectedItem: selectedItem,
                                        shareURL: shareURL,
                        isSaving: isSaving,
                        save: save,
                        allMedia: request.media
                    )
                }
                Spacer()
                if request.revealRelated != nil {
                    Button(action: showRelated) {
                        Label("More Like This", systemImage: "chevron.up")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 16).frame(height: 44)
                            .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("twitter.related.reveal")
                    .padding(.bottom, 64)
                }
                if let savedNotice {
                    Label(savedNotice, systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                        .glassEffect(.regular, in: .capsule)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .padding(.bottom, 96)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .task(id: selectedID) {
            shareURL = nil
            if request.entry.blobName == "remote-preview" { return }
            let url = try? await selectedItem.preparedFileURL()
            guard !Task.isCancelled else { return }
            shareURL = url
        }
        .onChange(of: selectedID) { _, _ in isZoomed = false }
        .statusBarHidden(true)
        .sensoryFeedback(.success, trigger: saveFeedback)
        .modifier(ViewerSwipeToDismiss(isEnabled: !isScrubbing && !isZoomed, onSwipeUp: relatedSwipeAction))
    }

    private var relatedSwipeAction: (() -> Void)? {
        guard request.revealRelated != nil else { return nil }
        return { showRelated() }
    }

    private func showRelated() {
        request.revealRelated?()
        dismiss()
    }

    /// Saves into the folder that holds the post, read live in case the post
    /// was moved, so the viewer never falls back to the library root.
    private func save(_ media: [LoadedSocialPostArchive.Media]) {
        guard !isSaving else { return }
        isSaving = true
        let model = request.model
        let folderID = (model.entry(withID: request.entry.id) ?? request.entry).folderID
        let folderName = folderID.flatMap { model.folder(withID: $0)?.name } ?? "Storage"
        Task {
            let ok = await model.saveArchiveMedia(media, sourceApplication: request.platform, sourceURL: request.sourceURL, destinationFolderID: folderID)
            isSaving = false
            guard ok else { return }
            saveFeedback += 1
            withAnimation(.easeOut(duration: 0.2)) { savedNotice = "Saved to \(folderName)" }
            try? await Task.sleep(for: .seconds(1.8))
            withAnimation(.easeOut(duration: 0.2)) { savedNotice = nil }
        }
    }

    private var selectedItem: LoadedSocialPostArchive.Media {
        request.media.first(where: { $0.id == selectedID }) ?? request.media[0]
    }

    private var selectedIndex: Int {
        request.media.firstIndex(where: { $0.id == selectedID }) ?? 0
    }
}

private struct ArchivedPostViewerActionsMenu: View {
    @ObservedObject var model: VaultViewModel
    let entry: VaultEntry
    let selectedItem: LoadedSocialPostArchive.Media
    let shareURL: URL?
    let isSaving: Bool
    let save: ([LoadedSocialPostArchive.Media]) -> Void
    let allMedia: [LoadedSocialPostArchive.Media]

    private var liveEntry: VaultEntry {
        model.entry(withID: entry.id) ?? entry
    }

    private var folderName: String {
        liveEntry.folderID.flatMap { model.folder(withID: $0)?.name } ?? "Storage"
    }

    var body: some View {
        let entry = liveEntry
        let isVideo = selectedItem.metadata.kind != .photo
        Menu {
            Button {
                save([selectedItem])
            } label: {
                Label("Save \(isVideo ? "Video" : "Photo") to \(folderName)", systemImage: "square.and.arrow.down")
            }
            .disabled(isSaving)
            if allMedia.count > 1 {
                Button {
                    save(allMedia)
                } label: {
                    Label("Save All \(allMedia.count) to \(folderName)", systemImage: "square.and.arrow.down.on.square")
                }
                .disabled(isSaving)
            }
            if model.entry(withID: entry.id) != nil {
                Button {
                    model.setFavorite(!entry.favorite, for: entry)
                } label: {
                    Label(entry.favorite ? "Unfavorite Post" : "Favorite Post", systemImage: entry.favorite ? "star.slash" : "star")
                }
            }
            if let shareURL {
                ShareLink(item: shareURL) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            }
        } label: {
            Group {
                if isSaving {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: "ellipsis")
                        .font(.headline)
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Circle())
            .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("More options")
    }
}

/// Position readout for the fullscreen media viewer. A word, not dots, and it
/// matches the 44-point glass buttons it sits between.
private struct ArchivedPostPageCounter: View {
    let index: Int
    let count: Int

    var body: some View {
        Text("\(index + 1) of \(count)")
            .font(.subheadline.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white)
            .frame(height: 44)
            .padding(.horizontal, 16)
            .glassEffect(.regular, in: .capsule)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Item \(index + 1) of \(count)")
    }
}

private struct ArchivedPostFullscreenPage: View {
    @Environment(\.scenePhase) private var scenePhase
    let item: LoadedSocialPostArchive.Media
    let isSelected: Bool
    let isNearby: Bool
    @Binding var isScrubbing: Bool
    @Binding var isZoomed: Bool
    @State private var image: UIImage?
    @State private var gifURL: URL?
    @State private var loadFailed = false
    private let playbackCache: ArchivedPostPlaybackCache
    @State private var playback: ArchivedPostPlayback?
    @State private var isReadyForDisplay = false
    @State private var isVisible = false

    init(item: LoadedSocialPostArchive.Media, isSelected: Bool, isNearby: Bool, isScrubbing: Binding<Bool>, isZoomed: Binding<Bool>, playbackCache: ArchivedPostPlaybackCache) {
        self.item = item
        _isScrubbing = isScrubbing
        _isZoomed = isZoomed
        self.isSelected = isSelected
        self.isNearby = isNearby
        self.playbackCache = playbackCache
    }

    var body: some View {
        Group {
            if loadFailed {
                Label("Media unavailable", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.white)
            } else {
                switch item.metadata.kind {
                case .photo where gifURL != nil:
                    if let gifURL, let image {
                        ZoomableImage(
                            image: image,
                            animatedURL: gifURL,
                            isPlaying: isVisible && isSelected && scenePhase == .active,
                            onZoomChanged: trackZoom
                        )
                        .ignoresSafeArea()
                    }
                case .photo:
                    if let image {
                        ZoomableImage(image: image, onZoomChanged: trackZoom)
                            .ignoresSafeArea()
                    } else {
                        ProgressView().tint(.white)
                    }
                case .animatedGIF where gifURL != nil:
                    if let gifURL, let image {
                        ZoomableImage(
                            image: image,
                            animatedURL: gifURL,
                            isPlaying: isVisible && isSelected && scenePhase == .active,
                            onZoomChanged: trackZoom
                        )
                        .ignoresSafeArea()
                    }
                case .video, .animatedGIF:
                    if let playback {
                        ContextVideoPlayerView(
                            player: playback.player,
                            poster: isReadyForDisplay ? nil : playback.poster,
                            play: playback.play,
                            isScrubbing: $isScrubbing,
                            showsMute: item.metadata.kind == .video
                        )
                        .task(id: ObjectIdentifier(playback)) {
                            for await ready in playback.player.publisher(for: \.timeControlStatus).values where ready == .playing {
                                isReadyForDisplay = true
                                break
                            }
                        }
                    } else {
                        ProgressView().tint(.white)
                    }
                }
            }
        }
        .task(id: isNearby) {
            isVisible = true
            guard isNearby else {
                image = nil
                gifURL = nil
                playback?.player.pause()
                playback = nil
                isReadyForDisplay = false
                return
            }
            let url: URL
            do {
                url = try await item.preparedPlaybackURL()
                try Task.checkCancellation()
            } catch is CancellationError {
                return
            } catch {
                loadFailed = true
                return
            }
            switch item.metadata.kind {
            case .photo:
                guard image == nil else { return }
                let decoded = await VaultImageLoader.mangaPageImage(
                    at: url, maxPixelSize: 3_584, priority: isSelected ? .userInitiated : .utility
                )
                guard !Task.isCancelled else { return }
                image = decoded
                loadFailed = decoded == nil
                if decoded != nil, await ArchivedPostGIFView.isGIF(at: url) { gifURL = url }
            case .video:
                if playback == nil { playback = playbackCache.playback(for: url) }
                if let playback {
                    MediaPlaybackAudioSession.prepare(playback.player)
                    playback.loops = true
                    if isSelected && scenePhase == .active { playback.play() }
                    await playback.preparePoster()
                }
            case .animatedGIF:
                if gifURL == nil, await ArchivedPostGIFView.isGIF(at: url) {
                    let poster = await VaultImageLoader.mangaPageImage(at: url, maxPixelSize: 3_584)
                    guard !Task.isCancelled else { return }
                    image = poster
                    gifURL = poster == nil ? nil : url
                    loadFailed = poster == nil
                }
                if gifURL != nil { return }
                if playback == nil { playback = playbackCache.playback(for: url) }
                if let playback {
                    MediaPlaybackAudioSession.prepare(playback.player)
                    playback.loops = true
                    if isSelected && scenePhase == .active { playback.play() }
                    await playback.preparePoster()
                }
            }
        }
        .onChange(of: isSelected) { _, selected in
            guard let playback else { return }
            if selected && isVisible && isReadyForDisplay && scenePhase == .active {
                playback.play()
            } else {
                playback.player.pause()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .inactive || phase == .background { playback?.player.pause() }
            if phase == .active && isVisible && isSelected && isReadyForDisplay { playback?.play() }
        }
        .onDisappear {
            isVisible = false
            image = nil
            playback?.player.pause()
            playback = nil
            isReadyForDisplay = false
        }
    }
    private func trackZoom(_ zoomed: Bool) {
        if isSelected { isZoomed = zoomed }
    }

}

/// The full-screen video surface shared by archived posts and library videos:
/// tap to pause, double-tap a side to skip, hold for 2x, and a bottom scrubber.
struct ContextVideoPlayerView: View {
    let player: AVPlayer
    var poster: UIImage? = nil
    let play: () -> Void
    @Binding var isScrubbing: Bool
    var showsMute = true
    @State private var skipFeedback: SkipFeedback?
    @State private var pendingSkipTarget: Double?
    @State private var isFastForwarding = false
    @State private var wasPlayingBeforeHold = false
    @State private var layerReady = false

    private struct SkipFeedback: Equatable {
        let forward: Bool
        let seconds: Int
        let id: Int
    }

    var body: some View {
        ZStack {
            VideoLayerView(player: player, onReadyForDisplay: { layerReady = $0 })
                .overlay {
                    if let poster, !layerReady {
                        Image(uiImage: poster)
                            .resizable()
                            .scaledToFit()
                    }
                }
                .ignoresSafeArea()
                .overlay {
                    VideoGestureSurface(
                        onTap: {
                            if player.rate == 0 { play() } else { player.pause() }
                        },
                        onDoubleTap: { forward in skip(forward: forward) },
                        onHold: { began in setFastForward(began) }
                    )
                    .ignoresSafeArea()
                }
                .overlay { gestureFeedback }
            // The player sits at the real bottom edge; the stack
            // still honours the safe area so the row clears the
            // home indicator instead of floating above it.
            VStack {
                Spacer()
                VideoPlaybackControls(
                    player: player,
                    play: play,
                    isScrubbing: $isScrubbing,
                    showsMute: showsMute
                )
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }
        }
    }

    @ViewBuilder
    private var gestureFeedback: some View {
        ZStack {
            if let skipFeedback {
                Label("\(skipFeedback.seconds) seconds", systemImage: skipFeedback.forward ? "forward.fill" : "backward.fill")
                    .labelStyle(SkipFeedbackLabelStyle(forward: skipFeedback.forward))
                    .frame(maxWidth: .infinity, alignment: skipFeedback.forward ? .trailing : .leading)
                    .padding(.horizontal, 40)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    .id(skipFeedback.forward)
            }
            if isFastForwarding {
                Label("2×", systemImage: "forward.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 70)
                    .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.2), value: skipFeedback)
        .animation(.easeOut(duration: 0.2), value: isFastForwarding)
        .task(id: skipFeedback?.id) {
            guard skipFeedback != nil else { return }
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            skipFeedback = nil
        }
    }

    private func skip(forward: Bool) {
        let current = pendingSkipTarget ?? player.currentTime().seconds
        guard current.isFinite else { return }
        var clampedTarget = max(current + (forward ? 5 : -5), 0)
        if let duration = player.currentItem?.duration.seconds, duration.isFinite {
            clampedTarget = min(clampedTarget, max(duration - 0.1, 0))
        }
        let target = clampedTarget
        pendingSkipTarget = target
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero
        ) { finished in
            guard finished else { return }
            Task { @MainActor in
                if pendingSkipTarget == target { pendingSkipTarget = nil }
            }
        }
        let seconds = skipFeedback?.forward == forward ? skipFeedback!.seconds + 5 : 5
        skipFeedback = SkipFeedback(forward: forward, seconds: seconds, id: (skipFeedback?.id ?? 0) + 1)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func setFastForward(_ began: Bool) {
        if began {
            wasPlayingBeforeHold = player.rate != 0
            isScrubbing = true
            isFastForwarding = true
            player.playImmediately(atRate: 2)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        } else {
            guard isFastForwarding else { return }
            isFastForwarding = false
            isScrubbing = false
            if wasPlayingBeforeHold { player.playImmediately(atRate: 1) } else { player.pause() }
        }
    }
}

private struct SkipFeedbackLabelStyle: LabelStyle {
    let forward: Bool

    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 4) {
            configuration.icon.font(.title3)
            configuration.title.font(.caption.weight(.semibold))
        }
        .foregroundStyle(.white)
        .frame(width: 84, height: 84)
        .glassEffect(.regular, in: .circle)
    }
}

/// UIKit recognizers give a single tap that waits on the double tap, and a hold that ends on lift.
private struct VideoGestureSurface: UIViewRepresentable {
    var onTap: () -> Void
    var onDoubleTap: (_ forward: Bool) -> Void
    var onHold: (_ began: Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let coordinator = context.coordinator
        let double = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleTap(_:)))
        single.require(toFail: double)
        let hold = UILongPressGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleHold(_:)))
        hold.minimumPressDuration = 0.35
        [double, single, hold].forEach(view.addGestureRecognizer)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: VideoGestureSurface

        init(parent: VideoGestureSurface) { self.parent = parent }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            parent.onTap()
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let view = recognizer.view else { return }
            parent.onDoubleTap(recognizer.location(in: view).x >= view.bounds.midX)
        }

        @objc func handleHold(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began: parent.onHold(true)
            case .ended, .cancelled, .failed: parent.onHold(false)
            default: break
            }
        }
    }
}
