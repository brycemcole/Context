import AVKit
import Foundation
import SwiftUI
import UIKit

struct BunkrBrowserRequest: Identifiable, Hashable {
    let id = UUID()
    let entry: VaultEntry
    let sourceURL: URL
}

extension BunkrBrowserRequest {
    var albumTitle: String {
        let title = entry.linkTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? entry.originalName : title
    }
}

struct BunkrSaveDestination: Identifiable, Hashable {
    let id: UUID?
    let name: String
}

private struct BunkrSafariRequest: Identifiable {
    let id = UUID()
    let url: URL
}

private struct BunkrViewerPresentation: Identifiable {
    let id: String
}

/// Album favorites live on the device because an unsaved album item has no
/// vault entry to carry a flag. Once an item is saved, the same toggle also
/// updates the entry so it appears under Storage Favorites.
private enum BunkrFavorites {
    private static let key = "bunkr.favoriteItems"

    static func load() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    static func store(_ ids: Set<String>) {
        UserDefaults.standard.set(Array(ids).sorted(), forKey: key)
    }
}

struct BunkrBrowserView: View {
    @ObservedObject var model: VaultViewModel
    let request: BunkrBrowserRequest

    @AppStorage("storage.gridColumnCount") private var gridColumnCount = 3

    @State private var items: [BunkrAlbumItem] = []
    @State private var albumTitle = "Bunkr"
    @State private var nextPageURL: URL?
    @State private var isInitialLoading = true
    @State private var didFailInitialLoad = false
    @State private var isLoadingNextPage = false
    @State private var didFailNextPage = false
    @State private var savedEntries: [String: VaultEntry] = [:]
    @State private var savingItemIDs: Set<String> = []
    @State private var failedItemIDs: Set<String> = []
    @State private var favoriteItemIDs: Set<String> = []
    @State private var showFavoritesOnly = false
    @State private var viewer: BunkrViewerPresentation?
    @State private var safariRequest: BunkrSafariRequest?
    @State private var isSavingAll = false
    @State private var saveAllCompleted = 0
    @State private var saveAllTotal = 0
    @State private var isScrolling = false

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(minimum: 0), spacing: 12), count: min(4, max(2, gridColumnCount)))
    }

    private var destinationName: String {
        request.entry.folderID.flatMap { model.folder(withID: $0)?.name } ?? "Storage"
    }

    private var saveDestinations: [BunkrSaveDestination] {
        var values: [BunkrSaveDestination] = []
        if let folderID = request.entry.folderID, let folder = model.folder(withID: folderID) {
            values.append(BunkrSaveDestination(id: folderID, name: folder.name))
        }
        values.append(BunkrSaveDestination(id: nil, name: "Storage Home"))
        for folder in model.currentFolders
        where folder.id != request.entry.folderID && !model.folderIsInHiddenHierarchy(folder) {
            values.append(BunkrSaveDestination(id: folder.id, name: folder.name))
        }
        return values
    }

    private var visibleItems: [BunkrAlbumItem] {
        showFavoritesOnly ? items.filter(isFavorite) : items
    }

    var body: some View {
        Group {
            if isInitialLoading {
                loadingView
            } else if didFailInitialLoad {
                unavailableView
            } else {
                gridView
            }
        }
        .background(Color(.systemBackground))
        .navigationTitle(albumTitle)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) { footerView }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { optionsMenu }
            ToolbarItem(placement: .topBarTrailing) {
                Button { downloadAll() } label: {
                    Image(systemName: isSavingAll ? "arrow.down.circle.fill" : "square.and.arrow.down.on.square")
                }
                .disabled(isSavingAll || isLoadingNextPage || items.isEmpty)
                .accessibilityLabel("Save every item in this album")
            }
        }
        .task {
            favoriteItemIDs = BunkrFavorites.load()
            await loadFirstPage()
        }
        .fullScreenCover(item: $viewer) { presentation in
            BunkrMediaPager(
                model: model,
                items: items,
                sourceURL: request.sourceURL,
                savedEntries: savedEntries,
                favoriteItemIDs: favoriteItemIDs,
                destinations: saveDestinations,
                initialItemID: presentation.id,
                isFavorite: isFavorite,
                toggleFavorite: toggleFavorite,
                save: { item, folderID in save(item, into: folderID) }
            )
        }
        .sheet(item: $safariRequest) { request in
            InAppSafariView(url: request.url).ignoresSafeArea()
        }
    }

    private var optionsMenu: some View {
        Menu {
            Button {
                showFavoritesOnly.toggle()
            } label: {
                Label(
                    showFavoritesOnly ? "Show All Items" : "Show Favorites Only",
                    systemImage: showFavoritesOnly ? "rectangle.grid.2x2" : "star"
                )
            }
            .disabled(!showFavoritesOnly && !items.contains(where: isFavorite))
            Button { openInBrowser(request.sourceURL) } label: {
                Label("Open Album in Browser", systemImage: "safari")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("Album options")
    }

    private var loadingView: some View {
        VStack(spacing: 14) {
            ProgressView()
            Text("Reading album…").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var unavailableView: some View {
        ContentUnavailableView {
            Label("Album Unavailable", systemImage: "wifi.exclamationmark")
        } description: {
            Text("The album list could not be read. The saved link is still safe in " + destinationName + ".")
        } actions: {
            Button("Try Again") { Task { await loadFirstPage() } }
                .buttonStyle(.borderedProminent)
        }
    }

    private var gridView: some View {
        let items = visibleItems
        let destinations = saveDestinations
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if items.isEmpty {
                    Text(showFavoritesOnly ? "No favorites yet." : "No media items found.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 60)
                } else {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(items) { item in
                            cell(item, destinations: destinations)
                        }
                    }
                }
                if isLoadingNextPage {
                    ProgressView("Loading more…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                } else if didFailNextPage {
                    Button("Try Loading More") { loadNextPage() }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 28)
        }
        .onScrollPhaseChange { _, phase in
            // A tap that lands while the grid is still moving would otherwise
            // open whichever card slid under the finger, not the one tapped.
            isScrolling = phase != .idle
        }
        .accessibilityIdentifier("BunkrGrid")
    }

    private func cell(_ item: BunkrAlbumItem, destinations: [BunkrSaveDestination]) -> some View {
        return BunkrMediaCell(
            item: item,
            sourceURL: request.sourceURL,
            isSaved: savedEntries[item.id] != nil,
            isSaving: savingItemIDs.contains(item.id),
            didFail: failedItemIDs.contains(item.id),
            isFavorite: isFavorite(item),
            primaryDestination: destinations.first ?? BunkrSaveDestination(id: nil, name: "Storage Home"),
            destinations: destinations,
            open: { openViewer(at: item) },
            save: { save(item, into: $0) },
            toggleFavorite: { toggleFavorite(item) },
            copyLink: { UIPasteboard.general.string = item.pageURL.absoluteString },
            openInBrowser: { openInBrowser(item.pageURL) }
        )
        .onAppear { loadNextPageIfNeeded(after: item) }
        .id(item.id)
    }

    private var footerView: some View {
        VStack(spacing: 6) {
            if isSavingAll, saveAllTotal > 0 {
                ProgressView(
                    "Saving \(saveAllCompleted) of \(saveAllTotal) to \(destinationName)",
                    value: Double(saveAllCompleted),
                    total: Double(saveAllTotal)
                )
                .font(.caption)
            } else {
                Text("Tap to view and swipe through the album. Touch and hold for save, folders, and favorites.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
    }

    private func openInBrowser(_ url: URL) {
        safariRequest = BunkrSafariRequest(url: url)
    }

    private func openViewer(at item: BunkrAlbumItem) {
        guard !isScrolling else { return }
        viewer = BunkrViewerPresentation(id: item.id)
    }

    private func isFavorite(_ item: BunkrAlbumItem) -> Bool {
        favoriteItemIDs.contains(item.id) || savedEntries[item.id]?.favorite == true
    }

    private func toggleFavorite(_ item: BunkrAlbumItem) {
        let nowFavorite = !isFavorite(item)
        if nowFavorite {
            favoriteItemIDs.insert(item.id)
        } else {
            favoriteItemIDs.remove(item.id)
        }
        BunkrFavorites.store(favoriteItemIDs)
        if let entry = savedEntries[item.id], entry.favorite != nowFavorite {
            model.setFavorite(nowFavorite, for: entry)
        }
    }

    private func loadFirstPage() async {
        guard items.isEmpty, !isLoadingNextPage else { return }
        isInitialLoading = true
        didFailInitialLoad = false
        let album = await BunkrDownloaderService.fetchAlbum(for: request.sourceURL)
        guard !Task.isCancelled else { return }
        if let album {
            albumTitle = album.title
            items = album.items
            nextPageURL = album.nextPageURL
            refreshSavedEntries()
        } else {
            didFailInitialLoad = true
        }
        isInitialLoading = false
    }

    private func refreshSavedEntries() {
        savedEntries = BunkrAlbumSavedItemMatcher.savedEntries(
            items: items,
            entries: model.manifest.entries,
            linkFolderID: request.entry.folderID
        )
    }

    private func loadNextPageIfNeeded(after item: BunkrAlbumItem) {
        guard !isSavingAll, item.id == items.last?.id, nextPageURL != nil else { return }
        loadNextPage()
    }

    private func loadNextPage() {
        guard !isSavingAll, !isLoadingNextPage, let pageURL = nextPageURL else { return }
        isLoadingNextPage = true
        didFailNextPage = false
        Task {
            let page = await BunkrDownloaderService.fetchAlbumPage(for: pageURL, sourceURL: request.sourceURL)
            guard !Task.isCancelled else { return }
            guard let page else {
                isLoadingNextPage = false
                didFailNextPage = true
                return
            }
            append(page.items, nextPage: page.nextPageURL)
            isLoadingNextPage = false
        }
    }

    private func append(_ newItems: [BunkrAlbumItem], nextPage: URL?) {
        var known = Set(items.map(\.id))
        items.append(contentsOf: newItems.filter { known.insert($0.id).inserted })
        nextPageURL = nextPage
        refreshSavedEntries()
    }

    private func save(_ item: BunkrAlbumItem, into folderID: UUID?) {
        guard !savingItemIDs.contains(item.id), savedEntries[item.id] == nil else { return }
        failedItemIDs.remove(item.id)
        savingItemIDs.insert(item.id)
        Task {
            // Batch the save so the compression queued during the import
            // starts draining the moment the item lands in the vault.
            model.beginMediaImportBatch()
            defer { model.endMediaImportBatch() }
            let success = await model.downloadBunkrAlbumItem(item, for: request.entry, into: folderID)
            savingItemIDs.remove(item.id)
            if success {
                refreshSavedEntries()
            } else {
                failedItemIDs.insert(item.id)
            }
        }
    }

    private func downloadAll() {
        guard !isSavingAll, !isLoadingNextPage, !items.isEmpty else { return }
        isSavingAll = true
        isLoadingNextPage = false
        didFailNextPage = false
        saveAllCompleted = 0
        saveAllTotal = 0
        let destination = request.entry.folderID
        Task {
            guard await loadRemainingPages() else {
                isSavingAll = false
                didFailNextPage = true
                model.errorMessage = "Couldn’t load the entire album."
                return
            }
            let pending = items.filter { savedEntries[$0.id] == nil }
            saveAllTotal = pending.count
            guard !pending.isEmpty else {
                isSavingAll = false
                model.statusMessage = "Everything in this album is already saved."
                return
            }
            // One batch for the whole album: every video is queued for
            // compression as it is imported, and the queue drains as soon as
            // the last file lands, so archiving and compressing are one step.
            model.beginMediaImportBatch()
            savingItemIDs = Set(pending.map(\.id))
            let completed = await model.downloadBunkrAlbumItems(pending, for: request.entry, into: destination) { count in
                saveAllCompleted = count
            }
            model.endMediaImportBatch()
            savingItemIDs.removeAll()
            isSavingAll = false
            refreshSavedEntries()
            let failures = pending.count - completed
            if failures == 0 {
                model.statusMessage = "Archived all \(pending.count) files to \(destinationName). Videos are compressing in the background."
            } else {
                model.errorMessage = "Saved \(pending.count - failures) of \(pending.count) files."
            }
        }
    }

    private func loadRemainingPages() async -> Bool {
        while let pageURL = nextPageURL {
            guard !Task.isCancelled else { return false }
            isLoadingNextPage = true
            guard let page = await BunkrDownloaderService.fetchAlbumPage(for: pageURL, sourceURL: request.sourceURL) else {
                isLoadingNextPage = false
                return false
            }
            append(page.items, nextPage: page.nextPageURL)
        }
        isLoadingNextPage = false
        return true
    }
}

private struct BunkrMediaCell: View {
    let item: BunkrAlbumItem
    let sourceURL: URL
    let isSaved: Bool
    let isSaving: Bool
    let didFail: Bool
    let isFavorite: Bool
    let primaryDestination: BunkrSaveDestination
    let destinations: [BunkrSaveDestination]
    let open: () -> Void
    let save: (UUID?) -> Void
    let toggleFavorite: () -> Void
    let copyLink: () -> Void
    let openInBrowser: () -> Void

    @State private var thumbnail: UIImage?
    @State private var thumbnailItemID: String?
    @State private var isOnScreen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                Rectangle()
                    .fill(Color(.secondarySystemFill))
                    .overlay {
                        if let thumbnail {
                            Image(uiImage: thumbnail)
                                .resizable()
                                .scaledToFill()
                                .clipped()
                        } else {
                            Image(systemName: item.isVideo ? "video" : "photo")
                                .font(.system(size: 26))
                                .foregroundStyle(.secondary)
                        }
                    }
                if isSaving {
                    ProgressView()
                        .tint(.white)
                        .padding(10)
                        .background(.black.opacity(0.6), in: Circle())
                } else if isSaved {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .green)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(6)
                }
                if item.isVideo, !isSaving {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.45))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        .padding(8)
                }
                if isFavorite {
                    Image(systemName: "star.fill")
                        .font(.caption.bold())
                        .foregroundStyle(.white, .yellow)
                        .symbolRenderingMode(.palette)
                        .padding(7)
                        .background(.black.opacity(0.45), in: Circle())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .padding(6)
                }
                if didFail {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(7)
                        .background(.orange.opacity(0.85), in: Circle())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(6)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 14))

            Text(item.name)
                .font(.caption.weight(.semibold))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .topLeading)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.05), radius: 3, y: 1)
        .contentShape(.interaction, RoundedRectangle(cornerRadius: 18).inset(by: 4))
        .onTapGesture(perform: open)
        .contextMenu {
            Button { open() } label: { Label("View", systemImage: "eye") }
            if !isSaved {
                Button { save(primaryDestination.id) } label: {
                    Label("Save to \(primaryDestination.name)", systemImage: "square.and.arrow.down")
                }
            }
            Menu {
                ForEach(destinations) { destination in
                    Button(destination.name) { save(destination.id) }
                }
            } label: {
                Label("Save to Folder", systemImage: "folder")
            }
            Button(action: toggleFavorite) {
                Label(
                    isFavorite ? "Remove from Favorites" : "Add to Favorites",
                    systemImage: isFavorite ? "star.slash" : "star"
                )
            }
            Button { copyLink() } label: { Label("Copy Link", systemImage: "doc.on.doc") }
            Button { openInBrowser() } label: { Label("Open in Browser", systemImage: "safari") }
        }
        .bunkrTrackOnScreen($isOnScreen)
        .task(id: "\(item.id)-\(isOnScreen)", priority: .userInitiated) {
            guard isOnScreen else { return }
            await loadThumbnail()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
    }

    private func loadThumbnail() async {
        // Match on identity, not on "is an image already here": a cell reused
        // for a different item must never keep showing the previous picture.
        guard thumbnailItemID != item.id else { return }
        let image = await BunkrThumbnailPipeline.shared.image(for: item, sourceURL: sourceURL)
        guard !Task.isCancelled else { return }
        thumbnail = image
        thumbnailItemID = item.id
    }
}

private struct BunkrMediaPager: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let items: [BunkrAlbumItem]
    let sourceURL: URL
    let savedEntries: [String: VaultEntry]
    let favoriteItemIDs: Set<String>
    let destinations: [BunkrSaveDestination]
    let isFavorite: (BunkrAlbumItem) -> Bool
    let toggleFavorite: (BunkrAlbumItem) -> Void
    let save: (BunkrAlbumItem, UUID?) -> Void

    @State private var currentID: String
    @State private var safariRequest: BunkrSafariRequest?
    @State private var isVideoFullscreen = false

    init(
        model: VaultViewModel,
        items: [BunkrAlbumItem],
        sourceURL: URL,
        savedEntries: [String: VaultEntry],
        favoriteItemIDs: Set<String>,
        destinations: [BunkrSaveDestination],
        initialItemID: String,
        isFavorite: @escaping (BunkrAlbumItem) -> Bool,
        toggleFavorite: @escaping (BunkrAlbumItem) -> Void,
        save: @escaping (BunkrAlbumItem, UUID?) -> Void
    ) {
        self.model = model
        self.items = items
        self.sourceURL = sourceURL
        self.savedEntries = savedEntries
        self.favoriteItemIDs = favoriteItemIDs
        self.destinations = destinations
        self.isFavorite = isFavorite
        self.toggleFavorite = toggleFavorite
        self.save = save
        _currentID = State(initialValue: initialItemID)
    }

    private var currentIndex: Int { items.firstIndex { $0.id == currentID } ?? 0 }
    private var currentItem: BunkrAlbumItem? { items.first { $0.id == currentID } }

    var body: some View {
        NavigationStack {
            TabView(selection: $currentID) {
                ForEach(items) { item in
                    BunkrMediaPage(
                        model: model,
                        item: item,
                        sourceURL: sourceURL,
                        savedEntry: savedEntries[item.id],
                        onFullScreenChange: { isVideoFullscreen = $0 }
                    )
                    .tag(item.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .disabled(isVideoFullscreen)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(currentItem?.name ?? "Bunkr")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .bottomBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "chevron.down") }
                        .accessibilityLabel("Close Viewer")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { safariRequest = BunkrSafariRequest(url: currentItem?.pageURL ?? sourceURL) } label: {
                        Image(systemName: "safari")
                    }
                    .accessibilityLabel("Open in Browser")
                }
                ToolbarItem(placement: .bottomBar) {
                    Button { if let currentItem { save(currentItem, restDestinationID) } } label: {
                        Image(systemName: isCurrentSaved ? "checkmark.circle.fill" : "square.and.arrow.down")
                    }
                    .disabled(isCurrentSaved)
                    .accessibilityLabel(isCurrentSaved ? "Saved" : "Save to \(restDestinationName)")
                }
                ToolbarItem(placement: .bottomBar) { Spacer() }
                ToolbarItem(placement: .bottomBar) {
                    ViewerPageIndicator(index: currentIndex, count: items.count)
                }
                ToolbarItem(placement: .bottomBar) { Spacer() }
                ToolbarItem(placement: .bottomBar) {
                    Menu {
                        if let currentItem {
                            Button { toggleFavorite(currentItem) } label: {
                                Label(
                                    isFavorite(currentItem) ? "Remove from Favorites" : "Add to Favorites",
                                    systemImage: isFavorite(currentItem) ? "star.slash" : "star"
                                )
                            }
                            Menu {
                                ForEach(destinations) { destination in
                                    Button(destination.name) { save(currentItem, destination.id) }
                                }
                            } label: {
                                Label("Save to Folder", systemImage: "folder")
                            }
                            Button { UIPasteboard.general.string = currentItem.pageURL.absoluteString } label: {
                                Label("Copy Link", systemImage: "doc.on.doc")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("Media options")
                }
            }
        }
        .preferredColorScheme(.dark)
        .modifier(ViewerSwipeToDismiss(isEnabled: !isVideoFullscreen))
        .sheet(item: $safariRequest) { request in
            InAppSafariView(url: request.url).ignoresSafeArea()
        }
    }

    private var restDestinationID: UUID? { destinations.first?.id }
    private var restDestinationName: String { destinations.first?.name ?? "Storage" }
    private var isCurrentSaved: Bool { currentID.isEmpty || savedEntries[currentID] != nil }
}

private struct BunkrMediaPage: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: VaultViewModel
    let item: BunkrAlbumItem
    let sourceURL: URL
    let savedEntry: VaultEntry?
    let onFullScreenChange: (Bool) -> Void

    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var retained: AnyObject?
    @State private var didFail = false
    @State private var resumeWhenActive = false

    private static let videoExtensions: Set<String> = ["mp4", "webm", "mov", "m4v", "mkv", "ts"]

    var body: some View {
        GeometryReader { proxy in
            Group {
                if let player {
                    NativePlayerController(player: player, videoGravity: .resizeAspect, onFullScreenChange: onFullScreenChange)
                } else if let image {
                    ZoomableImage(image: image)
                } else if didFail {
                    ContentUnavailableView {
                        Label("Couldn’t Load Media", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text("This item could not be opened right now. Swipe back and try again.")
                    }
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .task(id: item.id) { await load() }
        .onDisappear {
            player?.pause()
            player = nil
            retained = nil
        }
        .onChange(of: scenePhase) { _, phase in
            guard let player else { return }
            switch phase {
            case .inactive, .background:
                if player.timeControlStatus == .playing { resumeWhenActive = true }
                player.pause()
            case .active:
                if resumeWhenActive {
                    player.play()
                    resumeWhenActive = false
                }
            @unknown default:
                break
            }
        }
    }

    private func load() async {
        guard image == nil, player == nil else { return }
        didFail = false

        // A saved copy plays from the vault, so the album keeps working even when
        // the CDN or the link itself is unreachable.
        if let savedEntry {
            if savedEntry.kind == .video {
                if let playback = await model.videoPlaybackAsset(for: savedEntry) {
                    guard !Task.isCancelled else { return }
                    startPlayback(asset: playback.asset, retained: playback.retained)
                    return
                }
            } else if let url = await model.previewURL(for: savedEntry) {
                let decoded = await Task.detached(priority: .userInitiated) {
                    VaultImageLoader.downsampledImage(at: url, maxPixelSize: 4096)
                }.value
                guard !Task.isCancelled else { return }
                if let decoded {
                    image = decoded
                    return
                }
            }
        }

        guard let resolved = await BunkrDownloaderService.resolveDownloadInfo(for: item, sourceURL: sourceURL) else {
            didFail = true
            return
        }
        guard !Task.isCancelled else { return }

        if item.isVideo || Self.videoExtensions.contains(resolved.url.pathExtension.lowercased()) {
            let asset = AVURLAsset(url: resolved.url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": BunkrDownloaderService.downloadHeaders(sourceURL: sourceURL)
            ])
            startPlayback(asset: asset, retained: nil)
            return
        }

        guard let data = await BunkrDownloaderService.fetchMediaData(from: resolved.url, sourceURL: sourceURL) else {
            didFail = true
            return
        }
        guard !Task.isCancelled else { return }
        let decoded = await Task.detached(priority: .userInitiated) {
            VaultImageLoader.downsampledImage(from: data, maxPixelSize: 4096)
        }.value
        guard !Task.isCancelled else { return }
        guard let decoded else {
            didFail = true
            return
        }
        image = decoded
    }

    private func startPlayback(asset: AVAsset, retained: AnyObject?) {
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player.allowsExternalPlayback = true
        MediaPlaybackAudioSession.prepare(player)
        self.retained = retained
        self.player = player
        player.play()
    }
}

actor BunkrThumbnailPipeline {
    static let shared = BunkrThumbnailPipeline()

    private let images = NSCache<NSString, UIImage>()
    private let workGate = BunkrThumbnailWorkGate(limit: 3)
    private var tasks: [String: Task<UIImage?, Never>] = [:]

    init() {
        images.countLimit = 240
        images.totalCostLimit = 40 * 1_024 * 1_024
    }

    func image(for item: BunkrAlbumItem, sourceURL: URL) async -> UIImage? {
        let key = item.id
        if let cached = images.object(forKey: key as NSString) { return cached }
        if let existing = tasks[key] { return await existing.value }
        let task = Task<UIImage?, Never> {
            guard await workGate.acquire() else { return nil }
            defer { Task { await workGate.release() } }
            guard let data = await BunkrDownloaderService.fetchThumbnailData(for: item, sourceURL: sourceURL) else {
                return nil
            }
            guard !Task.isCancelled else { return nil }
            let jpeg = await Task.detached(priority: .utility, operation: {
                VaultImageLoader.thumbnailJPEGData(from: data)
            }).value
            guard let jpeg else { return nil }
            return UIImage(data: jpeg)
        }
        tasks[key] = task
        let image = await task.value
        tasks[key] = nil
        if let image {
            let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            images.setObject(image, forKey: key as NSString, cost: cost)
        }
        return image
    }
}

private actor BunkrThumbnailWorkGate {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let limit: Int
    private var active = 0
    private var waiters: [Waiter] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func acquire() async -> Bool {
        if active < limit {
            active += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                waiters.append(Waiter(id: id, continuation: continuation))
            }
        }, onCancel: {
            Task { await self.cancel(id: id) }
        })
    }

    func release() {
        if let waiter = waiters.first {
            waiters.removeFirst()
            waiter.continuation.resume(returning: true)
        } else {
            active = max(0, active - 1)
        }
    }

    private func cancel(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}

private struct BunkrCellVisibility: ViewModifier {
    @Binding var isVisible: Bool

    func body(content: Content) -> some View {
        content.onGeometryChange(for: Bool.self, of: { proxy in
            let frame = proxy.frame(in: .scrollView)
            guard let viewport = proxy.bounds(of: .scrollView) else { return true }
            return frame.intersects(viewport.insetBy(dx: 0, dy: -200))
        }) { next in
            if isVisible != next { isVisible = next }
        }
    }
}

private extension View {
    func bunkrTrackOnScreen(_ isVisible: Binding<Bool>) -> some View {
        modifier(BunkrCellVisibility(isVisible: isVisible))
    }
}
