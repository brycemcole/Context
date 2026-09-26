import AVKit
import AVFoundation
import SwiftUI
import UIKit

struct SocialPostArchiveRequest: Identifiable {
    let id = UUID()
    let entry: VaultEntry
    var archiveURL: URL? = nil
}

private struct ArchivedPostMediaPreviewRequest: Identifiable {
    let id = UUID()
    let media: [LoadedSocialPostArchive.Media]
    let initialID: Int
    let playbackCache: ArchivedPostPlaybackCache
}

struct SocialPostArchiveView: View {
    @Environment(\.dismiss) private var dismiss
    let model: VaultViewModel
    let request: SocialPostArchiveRequest
    @State private var playbackCache = ArchivedPostPlaybackCache()
    @State private var loaded: LoadedSocialPostArchive?
    @State private var loadError: String?
    @State private var sourceURL: URL?
    @State private var mediaPreview: ArchivedPostMediaPreviewRequest?
    @State private var isSelectingArchiveMedia = false
    @State private var selectedArchiveMediaIDs: Set<Int> = []
    @State private var isSavingArchiveMedia = false
    @State private var isRebuildingArchive = false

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
        request.entry.isSocialPostArchive || request.entry.isArchivableSocialPost
    }

    /// A bundle that cannot be read is usually one that was stored without its
    /// index. The post itself is still reachable from its source URL, so offer
    /// to fetch and store it again instead of leaving the entry unopenable.
    private func rebuildArchive() async {
        guard canRebuildArchive, !isRebuildingArchive else { return }
        isRebuildingArchive = true
        defer { isRebuildingArchive = false }
        await model.retrySocialPostArchive(request.entry)
        guard let refreshed = model.manifest.entries.first(where: { $0.id == request.entry.id }),
              refreshed.isSocialPostArchive,
              refreshed.blobName != request.entry.blobName,
              let archiveURL = await model.previewURL(for: refreshed) else {
            loadError = "The post could not be fetched from its source."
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
        NavigationStack {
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
                            .buttonStyle(.borderedProminent)
                            .disabled(isRebuildingArchive)
                            .padding(.bottom, 32)
                        }
                    }
                } else {
                    ProgressView("Opening encrypted post archive…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Archived Post")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if loaded != nil && !isSavingArchiveMedia {
                    ToolbarItem(placement: .primaryAction) {
                        Button(isSelectingArchiveMedia ? "Done" : "Select") {
                            if isSelectingArchiveMedia {
                                isSelectingArchiveMedia = false
                                selectedArchiveMediaIDs.removeAll()
                            } else {
                                isSelectingArchiveMedia = true
                            }
                        }
                    }
                }
                if let originalURL {
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: originalURL) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("Share original post")
                    }
                }
            }
        }
        .task(id: request.id) {
            var resolvedArchiveURL: URL?
            do {
                guard loaded == nil else { return }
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
                Task { await extraction?.close() }
                loaded = nil
            }
        }
        .fullScreenCover(item: $mediaPreview) { request in
            ArchivedPostMediaFullscreenViewer(request: request)
        }
        .sheet(isPresented: sourceSheetPresented) {
            if let sourceURL {
                InAppSafariView(url: sourceURL)
                    .ignoresSafeArea()
            }
        }
    }

    private var originalURL: URL? {
        loaded.flatMap { URL(string: $0.document.sourceURL) }
    }

    private var sourceSheetPresented: Binding<Bool> {
        Binding(
            get: { sourceURL != nil },
            set: { if !$0 { sourceURL = nil } }
        )
    }

    private func postContent(_ archive: LoadedSocialPostArchive) -> some View {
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
                        if isSelectingArchiveMedia {
                            Button(selectedArchiveMediaIDs.count == archive.media.count ? "Deselect All" : "Select All") {
                                if selectedArchiveMediaIDs.count == archive.media.count {
                                    selectedArchiveMediaIDs.removeAll()
                                } else {
                                    selectedArchiveMediaIDs = Set(archive.media.map(\.id))
                                }
                            }
                            .font(.caption.weight(.semibold))
                        } else {
                            Text("Saved offline")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    ForEach(Array(archive.media.enumerated()), id: \.element.id) { index, item in
                        VStack(alignment: .leading, spacing: 8) {
                            Text("\(index + 1) of \(archive.media.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            ArchivedPostMediaView(item: item, playbackCache: playbackCache)
                                .overlay(alignment: .topTrailing) {
                                    if isSelectingArchiveMedia {
                                        Image(systemName: selectedArchiveMediaIDs.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                            .font(.title2)
                                            .symbolRenderingMode(.palette)
                                            .foregroundStyle(.white, selectedArchiveMediaIDs.contains(item.id) ? Color.accentColor : Color.black.opacity(0.35))
                                            .padding(10)
                                    }
                                }
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if isSelectingArchiveMedia {
                                        if selectedArchiveMediaIDs.contains(item.id) {
                                            selectedArchiveMediaIDs.remove(item.id)
                                        } else {
                                            selectedArchiveMediaIDs.insert(item.id)
                                        }
                                    } else {
                                        mediaPreview = ArchivedPostMediaPreviewRequest(
                                            media: archive.media,
                                            initialID: item.id,
                                            playbackCache: playbackCache
                                        )
                                    }
                                }
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction {
                                    if isSelectingArchiveMedia {
                                        if selectedArchiveMediaIDs.contains(item.id) {
                                            selectedArchiveMediaIDs.remove(item.id)
                                        } else {
                                            selectedArchiveMediaIDs.insert(item.id)
                                        }
                                    } else {
                                        mediaPreview = ArchivedPostMediaPreviewRequest(
                                            media: archive.media,
                                            initialID: item.id,
                                            playbackCache: playbackCache
                                        )
                                    }
                                }
                        }
                    }
                }

                if let originalURL {
                    Button {
                        sourceURL = originalURL
                    } label: {
                        Label("View Original on \(archive.document.platform)", systemImage: "safari")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
                if !archive.media.isEmpty {
                    Button {
                        if isSelectingArchiveMedia {
                            let chosen = archive.media.filter { selectedArchiveMediaIDs.contains($0.id) }
                            guard !chosen.isEmpty, !isSavingArchiveMedia else { return }
                            isSavingArchiveMedia = true
                            Task {
                                await model.saveArchiveMedia(chosen, sourceApplication: archive.document.platform, sourceURL: archive.document.sourceURL)
                                isSavingArchiveMedia = false
                                isSelectingArchiveMedia = false
                                selectedArchiveMediaIDs.removeAll()
                            }
                        } else {
                            guard !isSavingArchiveMedia else { return }
                            isSavingArchiveMedia = true
                            Task {
                                await model.saveArchiveMedia(archive.media, sourceApplication: archive.document.platform, sourceURL: archive.document.sourceURL)
                                isSavingArchiveMedia = false
                            }
                        }
                    } label: {
                        if isSavingArchiveMedia {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                        } else {
                            Label(
                                isSelectingArchiveMedia
                                    ? "Save Selected (\(selectedArchiveMediaIDs.count))"
                                    : "Save All Media (\(archive.media.count))",
                                systemImage: "square.and.arrow.down"
                            )
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(isSavingArchiveMedia || (isSelectingArchiveMedia && selectedArchiveMediaIDs.isEmpty))
                }
                if let originalURL {
                    ArchivedWebsitePreview(url: originalURL)
                }
            }
            .padding(18)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
    }

    private func authorHeader(_ archive: LoadedSocialPostArchive) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Group {
                if let avatarURL = archive.avatarURL {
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
    }
}

private struct ArchivedPostMediaView: View {
    let item: LoadedSocialPostArchive.Media
    let playbackCache: ArchivedPostPlaybackCache
    @State private var preparedURL: URL?
    @State private var loadFailed = false

    var body: some View {
        Group {
            if let preparedURL {
                switch item.metadata.kind {
                case .photo:
                    ArchivedPostImageView(url: preparedURL)
                case .video, .animatedGIF:
                    ArchivedPostVideoPosterView(playback: playbackCache.playback(for: preparedURL))
                }
            } else if loadFailed {
                Label("Media unavailable", systemImage: "exclamationmark.triangle")
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 240)
            }
        }
        .task(id: item.fileURL) {
            do {
                let url = try await item.preparedFileURL()
                guard !Task.isCancelled else { return }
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
    private var statusObservation: NSKeyValueObservation?
    private var didPreroll = false

    init(url: URL) {
        player = AVPlayer(url: url)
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

    func play() {
        didPreroll = true
        player.cancelPendingPrerolls()
        player.playImmediately(atRate: 1)
    }
}

private struct ArchivedPostVideoPosterView: View {
    let playback: ArchivedPostPlayback

    var body: some View {
        ZStack {
            if let image = playback.poster {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                Color.black
                    .frame(maxWidth: .infinity, minHeight: 240)
            }
            Image(systemName: "play.circle.fill")
                .font(.system(size: 58))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .black.opacity(0.38))
                .shadow(radius: 8)
        }
        .task(id: ObjectIdentifier(playback)) {
            await playback.preparePoster()
        }
    }
}

private struct ArchivedPostMediaFullscreenViewer: View {
    @Environment(\.dismiss) private var dismiss
    let request: ArchivedPostMediaPreviewRequest
    @State private var selectedID: Int
    @State private var shareURL: URL?

    init(request: ArchivedPostMediaPreviewRequest) {
        self.request = request
        _selectedID = State(initialValue: request.initialID)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TabView(selection: $selectedID) {
                ForEach(request.media) { item in
                    ArchivedPostFullscreenPage(item: item, isSelected: selectedID == item.id, playbackCache: request.playbackCache)
                        .tag(item.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            VStack {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.headline)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .background(.black.opacity(0.32), in: Circle())
                    Spacer()
                    ShareLink(item: shareURL ?? selectedItem.fileURL) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.headline)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .background(.black.opacity(0.32), in: Circle())
                    .disabled(shareURL == nil)
                }
                Spacer()
                ViewerPageIndicator(index: selectedIndex, count: request.media.count)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.black.opacity(0.42), in: Capsule())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .task(id: selectedID) {
            shareURL = nil
            let url = try? await selectedItem.preparedFileURL()
            guard !Task.isCancelled else { return }
            shareURL = url
        }
        .statusBarHidden(true)
        .modifier(ViewerSwipeToDismiss())
    }

    private var selectedItem: LoadedSocialPostArchive.Media {
        request.media.first(where: { $0.id == selectedID }) ?? request.media[0]
    }

    private var selectedIndex: Int {
        request.media.firstIndex(where: { $0.id == selectedID }) ?? 0
    }
}

private struct ArchivedPostFullscreenPage: View {
    @Environment(\.scenePhase) private var scenePhase
    let item: LoadedSocialPostArchive.Media
    let isSelected: Bool
    @State private var image: UIImage?
    @State private var loadFailed = false
    private let playbackCache: ArchivedPostPlaybackCache
    @State private var playback: ArchivedPostPlayback?
    @State private var isReadyForDisplay = false
    @State private var isVisible = false

    init(item: LoadedSocialPostArchive.Media, isSelected: Bool, playbackCache: ArchivedPostPlaybackCache) {
        self.item = item
        self.isSelected = isSelected
        self.playbackCache = playbackCache
    }

    var body: some View {
        Group {
            if loadFailed {
                Label("Media unavailable", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.white)
            } else {
                switch item.metadata.kind {
                case .photo:
                    if let image {
                        ZoomableImage(image: image)
                            .ignoresSafeArea()
                    } else {
                        ProgressView().tint(.white)
                    }
                case .video, .animatedGIF:
                    if let playback {
                        NativePlayerController(player: playback.player, videoGravity: .resizeAspect) { ready in
                            isReadyForDisplay = ready
                            if ready && isVisible && isSelected && scenePhase == .active {
                                playback.play()
                            } else {
                                playback.player.pause()
                            }
                        }
                        .overlay {
                            if !isReadyForDisplay, let poster = playback.poster {
                                Image(uiImage: poster)
                                    .resizable()
                                    .scaledToFit()
                                    .allowsHitTesting(false)
                            }
                        }
                        .ignoresSafeArea()
                    } else {
                        ProgressView().tint(.white)
                    }
                }
            }
        }
        .task(id: isSelected) {
            isVisible = true
            guard isSelected else {
                image = nil
                playback?.player.pause()
                playback = nil
                isReadyForDisplay = false
                return
            }
            let url: URL
            do {
                url = try await item.preparedFileURL()
                try Task.checkCancellation()
            } catch is CancellationError {
                return
            } catch {
                loadFailed = true
                return
            }
            switch item.metadata.kind {
            case .photo:
                let decoded = await VaultImageLoader.mangaPageImage(at: url, maxPixelSize: 3_584)
                guard !Task.isCancelled else { return }
                image = decoded
                loadFailed = decoded == nil
            case .video, .animatedGIF:
                if playback == nil { playback = playbackCache.playback(for: url) }
                if let playback {
                    MediaPlaybackAudioSession.prepare(playback.player)
                    if isReadyForDisplay && isSelected && scenePhase == .active {
                        playback.play()
                    }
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
}
