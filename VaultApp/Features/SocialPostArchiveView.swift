import AVKit
import AVFoundation
import SwiftUI
import UIKit

struct SocialPostArchiveRequest: Identifiable {
    let id = UUID()
    let entry: VaultEntry
    let archiveURL: URL
}

private struct ArchivedPostMediaPreviewRequest: Identifiable {
    let id = UUID()
    let media: [LoadedSocialPostArchive.Media]
    let initialID: Int
}

struct SocialPostArchiveView: View {
    @Environment(\.dismiss) private var dismiss
    let request: SocialPostArchiveRequest
    @State private var loaded: LoadedSocialPostArchive?
    @State private var loadError: String?
    @State private var sourceURL: URL?
    @State private var mediaPreview: ArchivedPostMediaPreviewRequest?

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
            do {
                loaded = try await Task.detached(priority: .userInitiated) {
                    try SocialPostArchiveService.loadArchive(at: request.archiveURL)
                }.value
            } catch {
                loadError = "This post bundle could not be opened."
            }
        }
        .onDisappear {
            if mediaPreview == nil {
                loaded?.removeExtractedFiles()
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
                        Text("Saved offline")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    ForEach(Array(archive.media.enumerated()), id: \.element.id) { index, item in
                        VStack(alignment: .leading, spacing: 8) {
                            Text("\(index + 1) of \(archive.media.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            ArchivedPostMediaView(item: item)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    mediaPreview = ArchivedPostMediaPreviewRequest(
                                        media: archive.media,
                                        initialID: item.id
                                    )
                                }
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction {
                                    mediaPreview = ArchivedPostMediaPreviewRequest(
                                        media: archive.media,
                                        initialID: item.id
                                    )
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
            }
            .padding(18)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
    }

    private func authorHeader(_ archive: LoadedSocialPostArchive) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Group {
                if let avatarURL = archive.avatarURL,
                   let image = UIImage(contentsOfFile: avatarURL.path) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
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

    var body: some View {
        Group {
            switch item.metadata.kind {
            case .photo:
                ArchivedPostImageView(url: item.fileURL)
            case .video, .animatedGIF:
                ArchivedPostVideoPosterView(url: item.fileURL)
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
    @State private var data: Data?

    var body: some View {
        Group {
            if let data, let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 240)
            }
        }
        .task(id: url) {
            data = try? await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: url, options: .mappedIfSafe)
            }.value
        }
    }
}

private struct ArchivedPostVideoPosterView: View {
    let url: URL
    @State private var thumbnailData: Data?

    var body: some View {
        ZStack {
            if let thumbnailData, let image = UIImage(data: thumbnailData) {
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
        .task(id: url) {
            thumbnailData = await Self.makeThumbnail(for: url)
        }
    }

    private static func makeThumbnail(for url: URL) async -> Data? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1_280, height: 1_280)
        return await withCheckedContinuation { continuation in
            generator.generateCGImageAsynchronously(for: .zero) { image, _, _ in
                continuation.resume(
                    returning: image.flatMap { UIImage(cgImage: $0).jpegData(compressionQuality: 0.82) }
                )
            }
        }
    }
}

private struct ArchivedPostMediaFullscreenViewer: View {
    @Environment(\.dismiss) private var dismiss
    let request: ArchivedPostMediaPreviewRequest
    @State private var selectedID: Int

    init(request: ArchivedPostMediaPreviewRequest) {
        self.request = request
        _selectedID = State(initialValue: request.initialID)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TabView(selection: $selectedID) {
                ForEach(request.media) { item in
                    ArchivedPostFullscreenPage(item: item, isSelected: selectedID == item.id)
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
                    ShareLink(item: selectedItem.fileURL) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.headline)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white)
                    .background(.black.opacity(0.32), in: Circle())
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
    @State private var imageData: Data?
    @State private var player: AVPlayer?

    var body: some View {
        Group {
            switch item.metadata.kind {
            case .photo:
                if let imageData, let image = UIImage(data: imageData) {
                    ZoomableImage(image: image)
                        .ignoresSafeArea()
                } else {
                    ProgressView().tint(.white)
                }
            case .video, .animatedGIF:
                if let player {
                    NativePlayerController(player: player, videoGravity: .resizeAspect)
                        .ignoresSafeArea()
                } else {
                    ProgressView().tint(.white)
                }
            }
        }
        .task(id: item.id) {
            switch item.metadata.kind {
            case .photo:
                imageData = try? await Task.detached(priority: .userInitiated) {
                    try Data(contentsOf: item.fileURL, options: .mappedIfSafe)
                }.value
            case .video, .animatedGIF:
                let value = AVPlayer(url: item.fileURL)
                value.allowsExternalPlayback = true
                MediaPlaybackAudioSession.prepare(value)
                player = value
                if isSelected { value.play() }
            }
        }
        .onChange(of: isSelected) { _, selected in
            guard let player else { return }
            selected ? player.play() : player.pause()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .inactive || phase == .background { player?.pause() }
            if phase == .active && isSelected { player?.play() }
        }
        .onDisappear { player?.pause() }
    }
}
