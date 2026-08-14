import PhotosUI
import Photos
import QuickLook
import QuickLookThumbnailing
import CoreTransferable
import SafariServices
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import AVKit

private enum StorageViewMode: String {
    case grid
    case list
}

private enum StorageSortOrder: String {
    case newest
    case oldest
    case name
    case size
}

private struct FilterSnapshotKey: Equatable {
    let libraryRevision: Int
    let folderID: UUID?
    let favorites: Bool
    let mediaFilter: String
    let searchQuery: String
}

private struct SelectionScopeKey: Equatable {
    let folderID: UUID?
    let favorites: Bool
    let mediaFilter: String
    let searchQuery: String
}

private struct FolderPillBarHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private extension UTType {
    static let vaultEntryBatch = UTType(exportedAs: "com.bryce.vault.entry-batch")
}

private struct VaultEntryDragPayload: Codable, Transferable {
    let entryIDs: [UUID]
    let sourceFolderID: UUID?

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .vaultEntryBatch)
    }
}

private struct SelectedEntryDragModifier: ViewModifier {
    let payload: VaultEntryDragPayload
    let entry: VaultEntry
    let count: Int
    let isEnabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.draggable(payload) {
                HStack(spacing: 10) {
                    Image(systemName: entry.displaySystemImage)
                        .font(.title2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.originalName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text("\(count) selected")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: 240, alignment: .leading)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .overlay(alignment: .topTrailing) {
                    Text("\(count)")
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(Color.accentColor, in: Circle())
                        .offset(x: 7, y: -7)
                }
            }
        } else {
            content
        }
    }
}

private enum RecentDashboardItem: Identifiable {
    case entry(VaultEntry)
    case manga(VaultFolder)

    var id: String {
        switch self {
        case .entry(let entry): "entry-\(entry.id.uuidString)"
        case .manga(let folder): "manga-\(folder.id.uuidString)"
        }
    }
}

private enum AllDashboardItem: Identifiable {
    case entry(VaultEntry)
    case manga(VaultFolder)

    var id: String {
        switch self {
        case .entry(let entry): "entry-\(entry.id.uuidString)"
        case .manga(let folder): "manga-\(folder.id.uuidString)"
        }
    }
}

private enum StorageMediaFilter: String {
    case all, images, videos, links, documents
}

private enum StorageGrouping: String, CaseIterable {
    case none, date, type, name, size
}

private struct StorageScopePreferences: Codable {
    var viewMode: String
    var sortOrder: String
    var grouping: String
}

private struct StorageEntryGroup: Identifiable {
    let id: String
    let title: String
    let entries: [VaultEntry]
}

private struct MoveItemsRequest: Identifiable {
    let id = UUID()
    let entryIDs: Set<UUID>
    let sourceFolderID: UUID?
    let endsSelectionAfterMove: Bool
}

struct VaultEntryContextMenuSnapshot: Equatable {
    let entryID: UUID
    let originalName: String
    let kind: VaultItemKind
    let contentTypeIdentifier: String
    let plainByteCount: Int64
    let importedAt: Date
    let favorite: Bool
    let completedAt: Date?
    let linkResolvedVideoURL: String?
    let folderID: UUID?
    let isHidden: Bool
    let canMove: Bool
    let hasRemoveFromRecent: Bool

    init(entry: VaultEntry, isHidden: Bool, canMove: Bool, hasRemoveFromRecent: Bool = false) {
        entryID = entry.id
        originalName = entry.originalName
        kind = entry.kind
        contentTypeIdentifier = entry.contentTypeIdentifier
        plainByteCount = entry.plainByteCount
        importedAt = entry.importedAt
        favorite = entry.favorite
        completedAt = entry.completedAt
        linkResolvedVideoURL = entry.linkResolvedVideoURL
        folderID = entry.folderID
        self.isHidden = isHidden
        self.canMove = canMove
        self.hasRemoveFromRecent = hasRemoveFromRecent
    }
}

private struct StableVaultEntryContextMenu: View, Equatable {
    let snapshot: VaultEntryContextMenuSnapshot
    let entry: VaultEntry
    let markComicReadThrough: () -> Void
    let toggleComicRead: () -> Void
    let toggleFavorite: () -> Void
    let toggleHidden: () -> Void
    let open: () -> Void
    let share: () -> Void
    let showDetails: () -> Void
    let downloadOriginal: () -> Void
    let downloadResolvedVideo: () -> Void
    let compress: (MediaCompressionChoice) -> Void
    let move: () -> Void
    let moveToTrash: () -> Void
    let removeFromRecent: (() -> Void)?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.snapshot == rhs.snapshot
    }

    var body: some View {
        Section {
            Label(snapshot.originalName, systemImage: snapshot.kind.systemImage)
            Label(typeLabel, systemImage: "doc.badge.ellipsis")
            Label(ByteCountFormatter.string(fromByteCount: snapshot.plainByteCount, countStyle: .file), systemImage: "internaldrive")
            Label(snapshot.importedAt.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
        }
        if snapshot.kind == .comic {
            Section("Reading Status") {
                Button(action: markComicReadThrough) {
                    Label("Mark This Chapter and All Previous Chapters Read", systemImage: "checkmark.circle.fill")
                }
                Button(action: toggleComicRead) {
                    Label(
                        snapshot.completedAt == nil ? "Mark Chapter Read" : "Mark Chapter Unread",
                        systemImage: snapshot.completedAt == nil ? "checkmark.circle" : "circle"
                    )
                }
            }
        }
        Section {
            Button(action: toggleFavorite) {
                Label(snapshot.favorite ? "Remove from Favorites" : "Add to Favorites", systemImage: snapshot.favorite ? "star.slash" : "star")
            }
            Button(action: toggleHidden) {
                Label(snapshot.isHidden ? "Unhide" : "Hide", systemImage: snapshot.isHidden ? "eye" : "eye.slash")
            }
            Button(action: open) {
                Label("Open", systemImage: "arrow.up.forward.app")
            }
            Button(action: share) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            Button(action: showDetails) {
                Label("Details", systemImage: "info.circle")
            }
            Button(action: downloadOriginal) {
                Label("Download Original", systemImage: "icloud.and.arrow.down")
            }
        }
        if snapshot.kind == .link, let urlString = snapshot.linkResolvedVideoURL {
            Section("Link") {
                Button(action: downloadResolvedVideo) {
                    Label("Download Video", systemImage: "arrow.down.circle")
                }
                Button {
                    UIPasteboard.general.string = urlString
                } label: {
                    Label("Copy Video URL", systemImage: "doc.on.doc")
                }
            }
        }
        if entry.supportsVideoCompression {
            VideoCompressionMenu(entry: entry, compress: compress)
        }
        if snapshot.canMove {
            Button(action: move) {
                Label("Move to Folder", systemImage: "folder")
            }
        }
        Button(role: .destructive, action: moveToTrash) {
            Label("Move to Trash", systemImage: "trash")
        }
        if let removeFromRecent {
            Divider()
            Button(action: removeFromRecent) {
                Label("Remove from Recent", systemImage: "clock.badge.xmark")
            }
        }
    }

    private var typeLabel: String {
        let pathExtension = URL(fileURLWithPath: snapshot.originalName).pathExtension
        let type = UTType(snapshot.contentTypeIdentifier)?.localizedDescription ?? snapshot.kind.rawValue.capitalized
        return pathExtension.isEmpty ? type : "\(pathExtension.uppercased()) • \(type)"
    }
}

private struct SafariRequest: Identifiable {
    let id = UUID()
    let url: URL
}

private struct BunkrViewerRequest: Identifiable {
    let id = UUID()
    let entry: VaultEntry
    let sourceURL: URL
}

private struct MoveFolderDestination: Identifiable {
    let folder: VaultFolder
    let path: String
    let isNearby: Bool
    var id: UUID { folder.id }
}

struct VaultHomeView: View {
    @ObservedObject var model: VaultViewModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var isImportingDocuments: Bool
    @Binding var isImportingMangaFolder: Bool
    @StateObject private var smbController = SMBMountController()
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @StateObject private var photoImportCoordinator = PhotoImportCoordinator()
    @State private var showPhotoPicker = false
    @State private var pendingPhotoDeletionIDs: [String] = []
    @State private var confirmPhotoDeletion = false
    @State private var previewURL: URL?
    @State private var imagePreview: ImagePreviewRequest?
    @State private var videoPreview: VideoPreviewRequest?
    @State private var pdfReader: ReaderRequest?
    @State private var comicReader: ReaderRequest?
    @State private var epubReader: ReaderRequest?
    @State private var socialPostArchive: SocialPostArchiveRequest?
    @State private var safariRequest: SafariRequest?
    @State private var bunkrViewerRequest: BunkrViewerRequest?
    @State private var showNewFolderPrompt = false
    @State private var newFolderName = ""
    @State private var newFolderIcon = "folder.fill"
    @State private var newFolderIsPrivate = false
    @State private var newFolderRequiresPIN = false
    @State private var newFolderPIN = ""
    @State private var newFolderIsHidden = false
    @State private var newFolderAutomaticNaming = false
    @State private var showEditFolder = false
    @State private var editTargetFolder: VaultFolder?
    @State private var folderPendingDeletion: VaultFolder?
    @State private var editFolderName = ""
    @State private var editFolderIcon = "folder.fill"
    @State private var editFolderIsPrivate = false
    @State private var editFolderRequiresPIN = false
    @State private var editFolderPIN = ""
    @State private var editFolderIsHidden = false
    @State private var editFolderAutomaticNaming = false
    @State private var isSelecting = false
    @State private var selectedIDs: Set<UUID> = []
    @State private var lastSelectedID: UUID?
    @State private var showTrash = false
    @State private var showSaveLink = false
    @State private var linkText = ""
    @State private var confirmMoveAllToTrash = false
    @State private var showHiddenFolders = false
    @State private var folderToUnlock: VaultFolder?
    @State private var folderAfterUnlock: VaultFolder?
    @State private var folderUnlockPIN = ""
    @State private var contextDetailsEntry: VaultEntry?
    @State private var contextShareItem: ViewerShareItem?
    @State private var editingMangaFolder: VaultFolder?
    @State private var mangaDetailsFolder: VaultFolder?
    @State private var viewingFavorites = false
    @State private var showLargeFileReview = false
    @State private var showMangaReadingManager = false
    @State private var showOperationsLog = false
    @State private var showStatusTooltip = false
    @State private var showSettings = false
    @State private var showDuplicateReview = false
    @State private var showSelectedItems = false
    @State private var moveItemsRequest: MoveItemsRequest?
    @State private var selectionOrder: [UUID] = []
    @State private var scopePreferences: [String: StorageScopePreferences] = [:]
    @State private var filteredEntrySnapshot: [VaultEntry] = []
    @State private var recentEntryIDs: [UUID] = []
    @State private var editingSMBMount: SMBMount?
    @State private var showNewSMBMount = false
    @State private var smbMountPendingRemoval: SMBMount?
    @State private var searchText = ""
    @State private var folderPillBarHeight: CGFloat = 0
    @AppStorage("storage.mediaFilter") private var mediaFilterRaw = StorageMediaFilter.all.rawValue

    private var gridMinimumCardWidth: CGFloat {
        dynamicTypeSize.isAccessibilitySize ? 164 : 104
    }
    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: gridMinimumCardWidth), spacing: StorageGridMetrics.spacing)]
    }

    private var isBrowsingSMB: Bool { smbController.selectedMount != nil }
    private var hasSearchQuery: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var isPreparingSearch: Bool {
        !isBrowsingSMB && hasSearchQuery && !model.isSearchIndexReady
    }
    private var isConfirmingSMBRemoval: Binding<Bool> {
        Binding(
            get: { smbMountPendingRemoval != nil },
            set: { isPresented in
                if !isPresented { smbMountPendingRemoval = nil }
            }
        )
    }
    private var isFolderUnlockPresented: Binding<Bool> {
        Binding(
            get: { folderToUnlock != nil },
            set: { isPresented in
                if !isPresented {
                    folderToUnlock = nil
                    folderAfterUnlock = nil
                    folderUnlockPIN = ""
                }
            }
        )
    }
    private var isFolderDeletionPresented: Binding<Bool> {
        Binding(
            get: { folderPendingDeletion != nil },
            set: { isPresented in
                if !isPresented { folderPendingDeletion = nil }
            }
        )
    }
    private var folderUnlockTitle: String { "Unlock \(folderToUnlock?.name ?? "Folder")" }
    private var folderDeletionTitle: String { "Delete \(folderPendingDeletion?.name ?? "Folder")?" }

    private var filteredEntries: [VaultEntry] {
        guard isSelecting, !selectionOrder.isEmpty else { return filteredEntrySnapshot }
        let entriesByID = Dictionary(uniqueKeysWithValues: filteredEntrySnapshot.map { ($0.id, $0) })
        return selectionOrder.compactMap { entriesByID[$0] }
    }

    private func makeFilteredEntries() -> [VaultEntry] {
        // Use pre-computed activeEntriesByFolderID from ViewModel instead of scanning all entries
        let allEntries: [VaultEntry]
        let normalizedSearch = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedSearch.isEmpty {
            // Search preparation runs after the display index so opening a large
            // vault is never held behind OCR/transcript normalization. Avoid
            // rebuilding those documents entry-by-entry on the UI actor while
            // the background projection is still finishing.
            guard model.isSearchIndexReady else { return [] }
            // Search results are ranked by relevance rather than the scope's
            // sort order: a name hit should outrank a match buried in OCR text.
            let query = VaultSearchQuery.parse(normalizedSearch)
            var scored: [(entry: VaultEntry, score: Double)] = []
            for entry in model.manifest.entries {
                guard entry.deletedAt == nil, model.entryCanAppearInAggregate(entry) else { continue }
                guard let match = model.searchMatch(for: entry, query: query) else { continue }
                scored.append((entry, match.score))
            }
            return scored
                .sorted {
                    $0.score != $1.score
                        ? $0.score > $1.score
                        : $0.entry.importedAt > $1.entry.importedAt
                }
                .map(\.entry)
                .filter { entry in
                    switch mediaFilter {
                    case .all: true
                    case .images: entry.kind == .photo
                    case .videos: entry.kind == .video
                    case .links: entry.kind == .link
                    case .documents: entry.kind == .document || entry.kind == .other || entry.kind == .comic || entry.kind == .ebook
                    }
                }
        } else if viewingFavorites {
            allEntries = model.manifest.entries.filter { $0.deletedAt == nil && $0.favorite && favoriteIsVisible($0) }
        } else if let folderID = model.selectedFolderID {
            allEntries = model.activeEntriesForDisplay(in: folderID)
        } else {
            // Home view — all non-deleted entries not in folders with cover entries, not comics in series folders
            let coverEntryIDs = Set(model.currentFolders.compactMap(\.coverEntryID))
            let foldersByID = model.foldersByIDForView
            allEntries = model.manifest.entries.filter { entry in
                guard entry.deletedAt == nil, !coverEntryIDs.contains(entry.id) else { return false }
                if entry.kind == .comic, mangaSeriesFolder(for: entry) != nil { return false }
                guard let folderID = entry.folderID else { return true }
                // The privacy index is updated synchronously while the heavier
                // folder/search index rebuilds in the background. Unknown folders
                // therefore fail through the privacy policy instead of flashing
                // hidden content during launch or a manifest update.
                guard let folder = foldersByID[folderID] else {
                    return model.entryCanAppearInAggregate(entry)
                }
                return favoriteIsVisible(entry) && folder.name != "Input"
            }
        }
        let entries = allEntries.filter { entry in
            switch mediaFilter {
            case .all: true
            case .images: entry.kind == .photo
            case .videos: entry.kind == .video
            case .links: entry.kind == .link
            case .documents: entry.kind == .document || entry.kind == .other || entry.kind == .comic || entry.kind == .ebook
            }
        }
        let sorted: [VaultEntry]
        if !entries.isEmpty, entries.allSatisfy({ $0.kind == .comic }) {
            sorted = entries.sorted {
                let lhs = $0.bookChapter ?? $0.bookVolume ?? .greatestFiniteMagnitude
                let rhs = $1.bookChapter ?? $1.bookVolume ?? .greatestFiniteMagnitude
                if lhs != rhs { return lhs < rhs }
                return $0.originalName.localizedStandardCompare($1.originalName) == .orderedAscending
            }
        } else {
            sorted = switch sortOrder {
            case .newest: entries.sorted { $0.importedAt > $1.importedAt }
            case .oldest: entries.sorted { $0.importedAt < $1.importedAt }
            case .name: entries.sorted { $0.originalName.localizedStandardCompare($1.originalName) == .orderedAscending }
            case .size: entries.sorted { $0.plainByteCount > $1.plainByteCount }
            }
        }

        return sorted
    }

    private func rebuildFilteredEntrySnapshot() {
        guard !isSelecting else { return }
        let rebuilt = makeFilteredEntries()
        // Background completions (thumbnail backfills especially) advance
        // `libraryRevision` without changing what this scope displays. Only
        // publish a genuinely different collection so the grid is not rebuilt
        // underneath an open context menu or a scroll in progress.
        guard rebuilt != filteredEntrySnapshot else { return }
        filteredEntrySnapshot = rebuilt
    }

    /// Suggestions teach the scoped-token syntax and expose tags, which were
    /// previously writable but not browsable anywhere in the app.
    @ViewBuilder
    private var searchSuggestionContent: some View {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            Section("Filters") {
                ForEach(Self.searchFilterHints, id: \.token) { hint in
                    Label("\(hint.token)  \(hint.detail)", systemImage: hint.symbol)
                        .searchCompletion(hint.token)
                }
            }
            let tags = Array(model.visibleTagCounts.prefix(8))
            if !tags.isEmpty {
                Section("Tags") {
                    ForEach(tags, id: \.tag) { entry in
                        Label("\(entry.tag)  ·  \(entry.count)", systemImage: "tag")
                            .searchCompletion("tag:\(entry.tag)")
                    }
                }
            }
        } else {
            let lowered = trimmed.localizedLowercase
            let matchingTags = model.visibleTagCounts
                .filter { $0.tag.localizedLowercase.contains(lowered) }
                .prefix(6)
            if !matchingTags.isEmpty {
                Section("Tags") {
                    ForEach(Array(matchingTags), id: \.tag) { entry in
                        Label("\(entry.tag)  ·  \(entry.count)", systemImage: "tag")
                            .searchCompletion("tag:\(entry.tag)")
                    }
                }
            }
        }
    }

    private static let searchFilterHints: [(token: String, detail: String, symbol: String)] = [
        ("kind:video", "only videos", "play.rectangle"),
        ("kind:photo", "only images", "photo"),
        ("kind:audio", "only audio", "waveform"),
        ("kind:link", "only saved links", "link"),
        ("is:favorite", "favorites only", "star"),
        ("is:text", "items with recognized text", "text.viewfinder"),
        ("tag:", "match a tag", "tag"),
        ("author:", "match a book author", "person"),
        ("folder:", "match a folder path", "folder"),
        ("text:", "search recognized text only", "doc.text.magnifyingglass")
    ]

    private var viewMode: StorageViewMode {
        StorageViewMode(rawValue: scopePreferences[preferenceScopeKey]?.viewMode ?? "") ?? .grid
    }
    private var sortOrder: StorageSortOrder {
        StorageSortOrder(rawValue: scopePreferences[preferenceScopeKey]?.sortOrder ?? "") ?? .newest
    }
    private var mediaFilter: StorageMediaFilter { StorageMediaFilter(rawValue: mediaFilterRaw) ?? .all }
    private var filterSnapshotKey: FilterSnapshotKey {
        FilterSnapshotKey(
            libraryRevision: model.libraryRevision,
            folderID: model.selectedFolderID,
            favorites: viewingFavorites,
            mediaFilter: mediaFilterRaw,
            searchQuery: searchText
        )
    }
    private var selectionScopeKey: SelectionScopeKey {
        SelectionScopeKey(
            folderID: model.selectedFolderID,
            favorites: viewingFavorites,
            mediaFilter: mediaFilterRaw,
            searchQuery: searchText
        )
    }
    private var libraryLocationID: String {
        if viewingFavorites { return "favorites" }
        if let mountID = smbController.selectedMountID { return "smb:\(mountID.uuidString)" }
        if let folderID = model.selectedFolderID { return "folder:\(folderID.uuidString)" }
        return "all"
    }
    private var grouping: StorageGrouping {
        StorageGrouping(rawValue: scopePreferences[preferenceScopeKey]?.grouping ?? "") ?? .none
    }
    private var favoriteEntries: [VaultEntry] { filteredEntries.filter(\.favorite) }
    private var regularEntries: [VaultEntry] { filteredEntries.filter { !$0.favorite } }
    private var selectedEntries: [VaultEntry] { filteredEntries.filter { selectedIDs.contains($0.id) } }
    private var selectedEntriesAreAllHidden: Bool {
        !selectedEntries.isEmpty && selectedEntries.allSatisfy(model.entryIsInHiddenFolder)
    }
    private var allVisibleEntriesAreSelected: Bool {
        !filteredEntries.isEmpty && selectedIDs == Set(filteredEntries.map(\.id))
    }
    private var recentDashboardItems: [RecentDashboardItem] {
        var seen = Set<String>()
        return recentEntryIDs.compactMap { id -> RecentDashboardItem? in
            guard let entry = model.entry(withID: id), entry.deletedAt == nil,
                  favoriteIsVisible(entry) else { return nil }
            let item: RecentDashboardItem
            if let folder = mangaSeriesFolder(for: entry) {
                item = .manga(folder)
            } else {
                item = .entry(entry)
            }
            guard seen.insert(item.id).inserted else { return nil }
            return item
        }
    }

    private var allMangaFolders: [VaultFolder] {
        guard let mangaRoot = model.currentFolders.first(where: {
            $0.parentID == nil && $0.name.caseInsensitiveCompare("Manga") == .orderedSame
        }) else { return [] }
        return model.currentFolders.filter { folder in
            folder.parentID == mangaRoot.id && folderIsVisibleInDashboard(folder)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var allDashboardItems: [AllDashboardItem] {
        let mangaItems: [AllDashboardItem]
        switch mediaFilter {
        case .all, .documents:
            mangaItems = allMangaFolders.map(AllDashboardItem.manga)
        case .images, .videos, .links:
            mangaItems = []
        }
        let items = filteredEntries.map(AllDashboardItem.entry) + mangaItems
        return items.sorted { lhs, rhs in
            switch sortOrder {
            case .newest:
                return dashboardDate(lhs) > dashboardDate(rhs)
            case .oldest:
                return dashboardDate(lhs) < dashboardDate(rhs)
            case .name:
                return dashboardName(lhs).localizedStandardCompare(dashboardName(rhs)) == .orderedAscending
            case .size:
                let lhsSize: Int64 = switch lhs {
                case .entry(let entry): entry.plainByteCount
                case .manga(let folder): model.plainByteCount(in: folder)
                }
                let rhsSize: Int64 = switch rhs {
                case .entry(let entry): entry.plainByteCount
                case .manga(let folder): model.plainByteCount(in: folder)
                }
                return lhsSize > rhsSize
            }
        }
    }

    private func dashboardDate(_ item: AllDashboardItem) -> Date {
        switch item {
        case .entry(let entry): entry.importedAt
        case .manga(let folder): folder.createdAt
        }
    }

    private func dashboardName(_ item: AllDashboardItem) -> String {
        switch item {
        case .entry(let entry): entry.originalName
        case .manga(let folder): folder.name
        }
    }

    private var entryGroups: [StorageEntryGroup] {
        guard grouping != .none else { return [] }
        var order: [String] = []
        var titles: [String: String] = [:]
        var values: [String: [VaultEntry]] = [:]
        for entry in filteredEntries {
            let group = groupIdentity(for: entry)
            if values[group.id] == nil { order.append(group.id); titles[group.id] = group.title }
            values[group.id, default: []].append(entry)
        }
        return order.map { StorageEntryGroup(id: $0, title: titles[$0] ?? $0, entries: values[$0] ?? []) }
    }

    private func favoriteIsVisible(_ entry: VaultEntry) -> Bool {
        model.entryCanAppearInAggregate(entry)
    }

    private func folderIsVisibleInDashboard(_ folder: VaultFolder) -> Bool {
        model.folderCanAppearInAggregate(folder)
    }

    private func mangaSeriesFolder(for entry: VaultEntry) -> VaultFolder? {
        guard entry.kind == .comic,
              let folderID = entry.folderID,
              let folder = model.folder(withID: folderID),
              let parentID = folder.parentID,
              model.folder(withID: parentID)?.name.caseInsensitiveCompare("Manga") == .orderedSame
        else { return nil }
        return folder
    }
    private var visibleFolders: [VaultFolder] {
        let accessible = model.currentFolders.filter {
            !model.folderIsInHiddenHierarchy($0) || showHiddenFolders || $0.id == model.selectedFolderID
        }
        // The primary pill row is a stable top-level directory row. Nested folders
        // are rendered by FolderPillBar in separate rows and are never promoted here.
        let topLevel = accessible.filter { $0.parentID == nil }.sortedByUserOrder()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return topLevel }
        return accessible.filter { model.folder($0, matchesSearch: query) }.sortedByUserOrder()
    }

    /// The folder navigator is rendered as a sibling above the library scroll
    /// view. Keeping it outside the vertical scroll view's gesture hierarchy
    /// prevents an in-progress or displaced vertical pan from cancelling a pill
    /// button's release action.
    private var folderPillBar: some View {
        FolderPillBar(
            folders: visibleFolders,
            allFolders: model.currentFolders.filter {
                showHiddenFolders || !model.folderIsInHiddenHierarchy($0)
            },
            selectedFolderID: model.selectedFolderID,
            smbMounts: smbController.mounts,
            selectedSMBMountID: smbController.selectedMountID,
            viewingFavorites: viewingFavorites,
            trashCount: model.trashedEntries.count,
            folderCounts: model.folderItemCounts,
            selectHome: { withAnimation(.snappy) { smbController.deselect(); viewingFavorites = false; model.goHome() } },
            selectFavorites: { withAnimation(.snappy) { smbController.deselect(); viewingFavorites = true; model.goHome() } },
            selectFolder: { smbController.deselect(); viewingFavorites = false; requestOpenFolder($0) },
            selectSMBMount: { mount in
                withAnimation(.snappy) {
                    viewingFavorites = false
                    model.goHome()
                    smbController.select(mount)
                }
            },
            refreshSMBMount: { mount in Task { await smbController.refresh(mountID: mount.id, path: mount.rootPath) } },
            editSMBMount: { editingSMBMount = $0 },
            removeSMBMount: { smbMountPendingRemoval = $0 },
            openTrash: { showTrash = true },
            changeIcon: model.changeFolderIcon,
            showingHiddenFolders: showHiddenFolders,
            reorderFolders: applyFolderReorder,
            editFolder: beginEditingFolder,
            moveFolder: model.moveFolder,
            canMoveFolder: model.canMoveFolder,
            organizeInput: { _ in Task { await model.organizeInputBySource() } },
            deleteFolder: { folderPendingDeletion = $0 },
            dropEntries: { entryIDs, destinationFolderID in
                if model.currentFolders.first(where: { $0.id == destinationFolderID })?.hiddenFolder == true {
                    Task {
                        let ok = await VaultBiometrics.authenticateSession()
                        guard ok else { return }
                        await MainActor.run {
                            model.moveEntries(ids: entryIDs, to: destinationFolderID)
                            endSelection()
                        }
                    }
                } else {
                    model.moveEntries(ids: entryIDs, to: destinationFolderID)
                    endSelection()
                }
            }
        )
        .frame(maxWidth: .infinity)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: FolderPillBarHeightKey.self, value: proxy.size.height)
                    .allowsHitTesting(false)
            }
        }
        .allowsHitTesting(true)
        .zIndex(10)
    }

    private var emptyStateDescription: String {
        if mediaFilter == .all {
            return "Add photos, videos, links, or documents. They are saved locally first, then synced to iCloud."
        }
        return "There aren’t any \(mediaFilterTitle.lowercased()) in this location."
    }

    private var hasActivityErrors: Bool {
        model.entryTransferState.operations.contains(where: { $0.isError })
    }

    private var activityToolbarButton: some View {
        Button {
            withAnimation(.snappy) { showStatusTooltip.toggle() }
        } label: {
            HStack(spacing: 4) {
                if model.entryTransferState.activeOperationCount > 0 {
                    ProgressView().controlSize(.mini)
                }
                Image(systemName: hasActivityErrors ? "exclamationmark.triangle.fill" : "clock.arrow.circlepath")
                    .foregroundStyle(hasActivityErrors ? Color.orange : Color.secondary)
            }
        }
        .accessibilityLabel("Activity Log")
    }

    private var selectionOptionsMenu: some View {
        Menu {
            selectionManagementActions
        } label: {
            Image(systemName: "ellipsis")
        }
        .disabled(selectedIDs.isEmpty)
        .accessibilityLabel("Selected item options")
    }

    private var editToolbarButton: some View {
        Button {
            if !shelfFolders.isEmpty {
                showMangaReadingManager = true
            } else {
                beginSelection()
            }
        } label: {
            Image(systemName: "checkmark.circle")
        }
        .accessibilityLabel("Edit")
        .disabled(filteredEntries.isEmpty && shelfFolders.isEmpty)
    }

    @ViewBuilder
    private var scrollBodyContent: some View {
        if isBrowsingSMB {
            SMBRemoteBrowserContent(controller: smbController) { item in
                Task {
                    if let url = await smbController.download(item) { previewURL = url }
                }
            }
        } else if isPreparingSearch {
            VStack(spacing: 12) {
                ProgressView()
                Text("Preparing private search…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 90)
        } else if viewingFavorites {
            favoritesCombinedContent
        } else if model.selectedFolderID == nil {
            allDashboardContent
        } else if !shelfFolders.isEmpty {
            mangaShelfContent
        } else if filteredEntries.isEmpty {
            emptyFilteredState
        } else {
            entryContent
        }
    }

    @ViewBuilder
    private var emptyFilteredState: some View {
        let title = mediaFilter == .all ? "Storage Is Empty" : "No \(mediaFilterTitle)"
        let icon = mediaFilter == .all ? "photo.on.rectangle.angled" : mediaFilterIcon
        ContentUnavailableView {
            Label(title, systemImage: icon)
        } description: {
            Text(emptyStateDescription)
        } actions: {
            if mediaFilter == .all {
                Menu {
                    addActions
                } label: {
                    Label("Add Items", systemImage: "plus")
                }
                .buttonStyle(.glassProminent)
            } else {
                Button("Show All") {
                    withAnimation(.snappy) { mediaFilterRaw = StorageMediaFilter.all.rawValue }
                }
                .buttonStyle(.glass)
            }
        }
        .padding(.top, 80)
    }

    private func commitNewFolder() {
        model.createFolder(
            named: newFolderName,
            iconName: newFolderIcon,
            isPrivate: newFolderIsPrivate,
            pin: newFolderRequiresPIN ? newFolderPIN : nil,
            isHidden: newFolderIsHidden,
            parentID: model.selectedFolderID,
            automaticNaming: newFolderAutomaticNaming
        )
        resetNewFolderForm()
        showNewFolderPrompt = false
    }

    /// Moves the requested entries, requiring biometric auth when the
    /// destination is a hidden folder.
    private func performRequestedMove(_ request: MoveItemsRequest, to destinationFolderID: UUID?) {
        let destinationIsHidden = destinationFolderID
            .flatMap { id in model.currentFolders.first(where: { $0.id == id }) }?
            .hiddenFolder == true

        func commit() {
            model.moveEntries(ids: request.entryIDs, to: destinationFolderID)
            moveItemsRequest = nil
            if request.endsSelectionAfterMove { endSelection() }
        }

        guard destinationIsHidden else {
            commit()
            return
        }
        Task {
            let authenticated = await VaultBiometrics.authenticateSession()
            guard authenticated else { return }
            await MainActor.run { commit() }
        }
    }

    /// Commits a pill reorder.
    ///
    /// The sheet only ever lists folders the user can currently see, which
    /// respects Show Hidden Folders in both directions. Folders that were not
    /// on screen keep the slot they already occupy, so toggling hidden folders
    /// on later reveals them exactly where they were rather than bunched at one
    /// end of the row.
    private func applyFolderReorder(_ visibleOrderedIDs: [UUID]) {
        let topLevel = model.currentFolders.filter { $0.parentID == nil }.sortedByUserOrder()
        let reorderable = Set(visibleOrderedIDs)
        var queue = visibleOrderedIDs
        var merged: [UUID] = []
        for folder in topLevel {
            if reorderable.contains(folder.id) {
                if !queue.isEmpty { merged.append(queue.removeFirst()) }
            } else {
                merged.append(folder.id)
            }
        }
        merged.append(contentsOf: queue)
        withAnimation(.snappy) { model.reorderFolders(orderedIDs: merged) }
    }

    private var shelfFolders: [VaultFolder] {
        if viewingFavorites {
            return model.currentFolders.filter { $0.favorite && folderIsVisibleInDashboard($0) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        guard let selected = model.selectedFolderID,
              model.currentFolders.first(where: { $0.id == selected })?.name.caseInsensitiveCompare("Manga") == .orderedSame else { return [] }
        return model.currentFolders
            .filter { $0.parentID == selected && folderIsVisibleInDashboard($0) }
            .sorted {
                if $0.favorite != $1.favorite { return $0.favorite }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
    }

    private func moveDestinations(sourceFolderID: UUID?) -> [MoveFolderDestination] {
        let allFolders = model.currentFolders
        let foldersByID = Dictionary(uniqueKeysWithValues: allFolders.map { ($0.id, $0) })
        let sourceParentID = sourceFolderID.flatMap { foldersByID[$0]?.parentID }

        func descendantDepth(_ folder: VaultFolder) -> Int? {
            guard let sourceFolderID else { return folder.parentID == nil ? 0 : nil }
            var depth = 0
            var cursor: VaultFolder? = folder
            var visited = Set<UUID>()
            while let current = cursor, visited.insert(current.id).inserted {
                guard let parentID = current.parentID else { return nil }
                depth += 1
                if parentID == sourceFolderID { return depth }
                cursor = foldersByID[parentID]
            }
            return nil
        }

        func path(for folder: VaultFolder) -> String {
            var names = [folder.name]
            var cursor = folder.parentID.flatMap { foldersByID[$0] }
            var visited: Set<UUID> = [folder.id]
            while let current = cursor, visited.insert(current.id).inserted {
                names.append(current.name)
                cursor = current.parentID.flatMap { foldersByID[$0] }
            }
            return names.reversed().joined(separator: " › ")
        }

        func rank(_ folder: VaultFolder) -> (Int, Int, String) {
            if let depth = descendantDepth(folder) { return (0, depth, path(for: folder)) }
            if folder.id == sourceParentID { return (1, 0, path(for: folder)) }
            if folder.parentID == sourceParentID { return (1, 1, path(for: folder)) }
            return (2, 0, path(for: folder))
        }

        return allFolders
            .filter { folder in
                folder.id != sourceFolderID
                    && (showHiddenFolders || !model.folderIsInHiddenHierarchy(folder))
            }
            .sorted { lhs, rhs in
                let left = rank(lhs)
                let right = rank(rhs)
                if left.0 != right.0 { return left.0 < right.0 }
                if left.1 != right.1 { return left.1 < right.1 }
                return left.2.localizedStandardCompare(right.2) == .orderedAscending
            }
            .map { folder in
                let value = rank(folder)
                return MoveFolderDestination(folder: folder, path: path(for: folder), isNearby: value.0 < 2)
            }
    }

    private var librarySurface: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .top) {
                ScrollView {
                    Color.clear
                        .frame(height: 0)
                        .id("library-scroll-top")
                    scrollBodyContent
                }
                .safeAreaPadding(.top, folderPillBarHeight + 8)
                .sensoryFeedback(.selection, trigger: selectedIDs)
                .background(Color(.systemBackground))

                // This must remain a sibling of the vertical ScrollView. An
                // overlay modifier on ScrollView still participates in that
                // scroll view's gesture arena and can receive a press animation
                // while its Button action is cancelled before release.
                folderPillBar
            }
            .onChange(of: libraryLocationID) { _, _ in
                Task { @MainActor in
                    // Wait for the newly selected folder's content snapshot to
                    // enter the scroll view before resetting its position.
                    await Task.yield()
                    proxy.scrollTo("library-scroll-top", anchor: .top)
                }
            }
        }
        .onPreferenceChange(FolderPillBarHeightKey.self) { height in
            guard abs(folderPillBarHeight - height) > 0.5 else { return }
            folderPillBarHeight = height
        }
    }

    var body: some View {
        librarySurface
        .quickLookPreview($previewURL)
        .fullScreenCover(item: $imagePreview) { request in
            ImageViewer(model: model, request: request)
        }
        .fullScreenCover(item: $videoPreview) { request in
            FullScreenVideoViewer(model: model, request: request)
        }
        .fullScreenCover(item: $pdfReader) { PDFReaderView(model: model, request: $0) }
        .fullScreenCover(item: $comicReader) { ComicReaderView(model: model, request: $0) }
        .fullScreenCover(item: $epubReader) { EPUBReaderView(model: model, request: $0) }
        .fullScreenCover(item: $socialPostArchive) { SocialPostArchiveView(request: $0) }
        .navigationTitle(isBrowsingSMB ? smbController.currentTitle : (viewingFavorites ? "Favorites" : (model.currentFolderName ?? "Context")))
        .navigationBarTitleDisplayMode(.large)
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search files, links, books, and folders"
        )
        .searchSuggestions {
            searchSuggestionContent
        }
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .toolbar {
            if (model.selectedFolderID != nil || isBrowsingSMB) && !isSelecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        withAnimation(.snappy) {
                            if isBrowsingSMB { smbController.goUp() }
                            else { model.goUpFolder() }
                        }
                    } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("Back")
                }
            }

            if isSelecting {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button(allVisibleEntriesAreSelected ? "Deselect All" : "Select All") {
                        toggleSelectAll()
                    }
                    .disabled(filteredEntries.isEmpty)

                    selectionOptionsMenu

                    Button("Done") {
                        endSelection()
                    }
                    .fontWeight(.semibold)
                    .accessibilityLabel("Done Editing")
                }
            } else {
                if model.entryTransferState.activeOperationCount > 0 || !model.entryTransferState.operations.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        activityToolbarButton
                    }
                }

                if !isBrowsingSMB {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showNewFolderPrompt = true
                        } label: {
                            Image(systemName: "folder.badge.plus")
                        }
                        .vaultIconActionTarget()
                        .accessibilityLabel("New Folder")
                    }

                    ToolbarItem(placement: .topBarTrailing) {
                        editToolbarButton
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    optionsMenu
                }
            }

        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotos,
            maxSelectionCount: 100,
            selectionBehavior: .ordered,
            matching: .any(of: [.images, .videos]),
            preferredItemEncoding: .current,
            photoLibrary: .shared()
        )
        .onChange(of: selectedPhotos) { _, newItems in
            guard !newItems.isEmpty else { return }
            let destinationFolderID = model.selectedFolderID
            selectedPhotos = []
            photoImportCoordinator.enqueue(newItems, destinationFolderID: destinationFolderID, model: model)
        }
        .onChange(of: photoImportCoordinator.deletionRequest) { _, request in
            guard let request else { return }
            pendingPhotoDeletionIDs = request.assetIdentifiers
            confirmPhotoDeletion = true
        }
        .confirmationDialog(
            "Delete imported originals from Photos?",
            isPresented: $confirmPhotoDeletion,
            titleVisibility: .visible
        ) {
            Button("Delete from Photos", role: .destructive) {
                let identifiers = pendingPhotoDeletionIDs
                pendingPhotoDeletionIDs = []
                photoImportCoordinator.consumeDeletionRequest()
                Task { await requestNativePhotoDeletion(identifiers) }
            }
            Button("Keep Originals", role: .cancel) {
                pendingPhotoDeletionIDs = []
                photoImportCoordinator.consumeDeletionRequest()
            }
        } message: {
            Text("The encrypted copies are safely in Context. Deleted originals move to Recently Deleted.")
        }
        .onAppear {
            scopePreferences = storedScopePreferences()
            recentEntryIDs = storedRecentEntryIDs()
            rebuildFilteredEntrySnapshot()
            smbController.scheduleAutomaticRefresh()
        }
        .onChange(of: model.pendingSearchQuery) { _, query in
            guard let query else { return }
            model.pendingSearchQuery = nil
            model.goHome()
            viewingFavorites = false
            searchText = query
        }
        .onChange(of: selectionScopeKey) { _, _ in
            endSelection()
            rebuildFilteredEntrySnapshot()
        }
        .onChange(of: filterSnapshotKey) { _, _ in
            // Background metadata/download completions advance libraryRevision.
            // Keep the frozen snapshot while selecting so those completions cannot
            // dismiss selection or move cells underneath the user's finger.
            rebuildFilteredEntrySnapshot()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { smbController.scheduleAutomaticRefresh() }
            if phase == .background || phase == .inactive {
                if showHiddenFolders { showHiddenFolders = false }
            }
        }
        .alert("Save Link", isPresented: $showSaveLink) {
            TextField("https://example.com", text: $linkText)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
            Button("Cancel", role: .cancel) { linkText = "" }
            Button("Save") {
                let value = linkText
                linkText = ""
                Task { await model.saveLink(value) }
            }
        } message: {
            Text("The web address will be encrypted and synced with your storage.")
        }
        .alert("Move Selected Items to Trash?", isPresented: $confirmMoveAllToTrash) {
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive) {
                model.moveToTrash(ids: selectedIDs)
                endSelection()
            }
        } message: {
            Text("This moves \(selectedIDs.count) selected item\(selectedIDs.count == 1 ? "" : "s") to Trash. Nothing will be permanently deleted.")
        }
        .alert(folderUnlockTitle, isPresented: isFolderUnlockPresented) {
            SecureField("6-digit folder PIN", text: $folderUnlockPIN)
                .keyboardType(.numberPad)
            Button("Cancel", role: .cancel) { folderToUnlock = nil; folderAfterUnlock = nil; folderUnlockPIN = "" }
            Button("Unlock") {
                if let folder = folderToUnlock, model.folderPINIsValid(folderUnlockPIN, for: folder) {
                    model.markFolderUnlocked(folder)
                    let destination = folderAfterUnlock ?? folder
                    folderToUnlock = nil
                    folderAfterUnlock = nil
                    folderUnlockPIN = ""
                    requestOpenFolder(destination)
                    return
                } else {
                    model.errorMessage = "Incorrect folder PIN."
                }
                folderToUnlock = nil
                folderAfterUnlock = nil
                folderUnlockPIN = ""
            }
        } message: {
            Text("Enter this folder’s PIN to view its contents.")
        }
        .modifier(HomeSheetsModifier(host: self))
    }

    /// The home screen's sheet/dialog stack, split out of `body` so the Swift
    /// type-checker can handle each chain independently.
    @ViewBuilder
    fileprivate func applyHomeSheets<Content: View>(to content: Content) -> some View {
        let folderManagement = content
        .sheet(isPresented: $showNewFolderPrompt) {
            NewFolderView(
                title: "New Folder",
                submitLabel: "Create",
                name: $newFolderName,
                iconName: $newFolderIcon,
                isPrivate: $newFolderIsPrivate,
                requiresPIN: $newFolderRequiresPIN,
                pin: $newFolderPIN,
                isHidden: $newFolderIsHidden,
                automaticNaming: $newFolderAutomaticNaming,
                hasExistingPIN: false,
                create: {
                    commitNewFolder()
                },
                cancel: {
                    resetNewFolderForm()
                    showNewFolderPrompt = false
                }
            )
        }
        .sheet(isPresented: $showEditFolder) {
            NewFolderView(
                title: "Edit Folder",
                submitLabel: "Save",
                name: $editFolderName,
                iconName: $editFolderIcon,
                isPrivate: $editFolderIsPrivate,
                requiresPIN: $editFolderRequiresPIN,
                pin: $editFolderPIN,
                isHidden: $editFolderIsHidden,
                automaticNaming: $editFolderAutomaticNaming,
                hasExistingPIN: currentFolder?.requiresPIN == true,
                create: saveFolderEdits,
                cancel: cancelFolderEdits
            )
        }
        .alert(folderDeletionTitle, isPresented: isFolderDeletionPresented) {
            Button("Cancel", role: .cancel) { folderPendingDeletion = nil }
            Button("Move Contents to Trash", role: .destructive) {
                guard let folder = folderPendingDeletion else { return }
                folderPendingDeletion = nil
                model.deleteFolder(folder)
            }
        } message: {
            Text("The folder and its subfolders will be removed. Their files will move to Trash and can still be restored.")
        }

        let librarySheets = folderManagement
        .sheet(isPresented: $showTrash) {
            TrashView(model: model)
        }
        .sheet(isPresented: $showSettings) {
            ContextSettingsView(model: model)
        }
        .sheet(isPresented: $showDuplicateReview) {
            DuplicateReviewView(model: model)
        }
        .sheet(item: $contextDetailsEntry) { MediaDetailsView(model: model, entry: $0) }
        .sheet(item: $contextShareItem) { ActivityShareSheet(url: $0.url) }
        .sheet(item: $safariRequest) { request in
            InAppSafariView(url: request.url)
                .ignoresSafeArea()
        }

        let mediaSheets = librarySheets
        .sheet(item: $bunkrViewerRequest) { request in
            BunkrAlbumViewer(model: model, request: request)
        }
        .sheet(item: $editingMangaFolder) { folder in
            MangaMetadataEditor(folder: folder) { name, data, type in
                await model.updateMangaMetadata(folder: folder, name: name, coverData: data, contentType: type)
            }
        }
        .sheet(item: $mangaDetailsFolder) { folder in
            MangaFolderDetailsView(model: model, folder: folder)
        }
        .sheet(isPresented: $showLargeFileReview) {
            ExistingLargeMediaReview(model: model)
        }
        .sheet(isPresented: $showMangaReadingManager) {
            MangaLibraryReadingManager(model: model, folders: shelfFolders)
        }
        .sheet(isPresented: $showOperationsLog) {
            OperationsLogSheet(transferState: model.entryTransferState)
        }
        .sheet(isPresented: $showSelectedItems) {
            SelectedItemsReview(entries: selectedEntries, selectedIDs: $selectedIDs)
        }

        let movementSheets = mediaSheets
        .sheet(item: $moveItemsRequest) { request in
            MoveItemsSheet(
                itemCount: request.entryIDs.count,
                sourceFolderID: request.sourceFolderID,
                destinations: moveDestinations(sourceFolderID: request.sourceFolderID),
                move: { destinationFolderID in
                    performRequestedMove(request, to: destinationFolderID)
                },
                cancel: { moveItemsRequest = nil }
            )
        }
        .sheet(isPresented: $showNewSMBMount) {
            SMBMountEditorView(existing: nil, save: smbController.saveMount, testConnection: smbController.testMount)
        }
        .sheet(item: $editingSMBMount) { mount in
            SMBMountEditorView(existing: mount, save: smbController.saveMount, testConnection: smbController.testMount)
        }
        .confirmationDialog(
            "Remove SMB Folder?",
            isPresented: isConfirmingSMBRemoval,
            titleVisibility: .visible
        ) {
            Button("Remove Connection", role: .destructive) {
                if let mount = smbMountPendingRemoval { smbController.removeMount(mount) }
                smbMountPendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { smbMountPendingRemoval = nil }
        } message: {
            Text("This removes the saved connection and Keychain password. It does not delete anything from the SMB server.")
        }
        let barsAndOverlays = movementSheets
        .safeAreaBar(edge: .bottom, spacing: 8) {
            if isSelecting {
                SelectionActionBar(
                    selectedCount: selectedIDs.count,
                    review: { showSelectedItems = true },
                    move: {
                        moveItemsRequest = MoveItemsRequest(
                            entryIDs: selectedIDs,
                            sourceFolderID: model.selectedFolderID,
                            endsSelectionAfterMove: true
                        )
                    },
                    delete: { confirmMoveAllToTrash = true }
                )
            } else {
                HStack {
                    Spacer()
                    Menu {
                        addActions
                    } label: {
                        Image(systemName: "plus")
                            .vaultIconActionLabel()
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .vaultIconActionTarget()
                    .accessibilityLabel("Add")
                }
                .padding(.horizontal, 16)
            }
        }
        return barsAndOverlays
        .overlay(alignment: .top) {
            if showStatusTooltip {
                ContextStatusTooltip(
                    model: model,
                    transferState: model.entryTransferState,
                    showActivity: {
                        showOperationsLog = true
                        withAnimation(.snappy) { showStatusTooltip = false }
                    },
                    onDismiss: {
                        withAnimation(.snappy) { showStatusTooltip = false }
                    }
                )
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
        }
    }

    private var optionsMenu: some View {
        let editAction: (() -> Void)? = model.selectedFolderID == nil || viewingFavorites
            ? nil
            : { beginEditingCurrentFolder() }
        let createFolderAction: (() -> Void)? = isBrowsingSMB
            ? nil
            : { showNewFolderPrompt = true }
        let refreshAction: (() -> Void)? = isBrowsingSMB
            ? { Task { await smbController.refreshSelected() } }
            : nil
        let organizeInputAction: (() -> Void)?
        if let selectedFolderID = model.selectedFolderID,
           let selectedFolder = model.folder(withID: selectedFolderID),
           selectedFolder.parentID == nil,
           selectedFolder.name.caseInsensitiveCompare("Input") == .orderedSame {
            organizeInputAction = { Task { await model.organizeInputBySource() } }
        } else {
            organizeInputAction = nil
        }
        return VaultOptionsMenu(
            isEditing: false,
            transferStatus: model.entryTransferState.status,
            hasTransferProgress: model.entryTransferState.progress != nil,
            viewMode: viewMode,
            sortOrder: sortOrder,
            grouping: grouping,
            mediaFilter: mediaFilter,
            selectAll: toggleSelectAll,
            setViewMode: changeViewMode,
            setSortOrder: changeSortOrder,
            setGrouping: changeGrouping,
            setMediaFilter: changeMediaFilter,
            createFolder: createFolderAction,
            editFolder: editAction,
            hasHiddenFolders: model.currentFolders.contains(where: \.hiddenFolder),
            showingHiddenFolders: showHiddenFolders,
            toggleHiddenFolders: toggleHiddenFolderVisibility,
            downloadFolder: downloadCurrentFolder,
            processInput: processInputQueue,
            organizeInput: organizeInputAction,
            reviewLargeFiles: reviewLargeFiles,
            refreshSMB: refreshAction,
            duplicateCount: model.duplicateReviewEntries.count,
            reviewDuplicates: { showDuplicateReview = true },
            openSettings: { showSettings = true },
            lockStorage: model.lock
        )
    }

    private func changeMediaFilter(_ filter: StorageMediaFilter) {
        mediaFilterRaw = filter.rawValue
    }

    private func downloadCurrentFolder() {
        Task { await model.downloadCurrentFolder() }
    }

    private func processInputQueue() {
        Task { await model.drainSharedInbox() }
    }

    private func reviewLargeFiles() {
        showLargeFileReview = true
    }

    private func toggleHiddenFolderVisibility() {
        if showHiddenFolders {
            withAnimation(.snappy) { showHiddenFolders = false }
            return
        }
        Task {
            let authenticated = await VaultBiometrics.authenticateHiddenFolders()
            if authenticated { withAnimation(.snappy) { showHiddenFolders = true } }
        }
    }


    @ViewBuilder
    private var allDashboardContent: some View {
        // Capture these projections once per body pass. In a large vault the
        // combined dashboard sort should not be repeated for the empty-state
        // check, the section check, and the eventual ForEach.
        let recentItems = recentDashboardItems
        let dashboardItems = allDashboardItems
        if recentItems.isEmpty && dashboardItems.isEmpty {
            ContentUnavailableView {
                Label("Storage Is Empty", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text("Add photos, videos, links, or documents. They are saved locally first, then synced to iCloud.")
            } actions: {
                Menu { addActions } label: { Label("Add Items", systemImage: "plus") }
                    .buttonStyle(.glassProminent)
            }
            .padding(.top, 80)
        } else {
            LazyVStack(alignment: .leading, spacing: 28) {
                if !recentItems.isEmpty {
                    entrySectionHeader("Recent", icon: "clock")
                        .padding(.horizontal, 16)
                        .padding(.bottom, -8)
                    GeometryReader { proxy in
                        let cardWidth = StorageGridMetrics.cardWidth(
                            containerWidth: proxy.size.width,
                            minimumWidth: gridMinimumCardWidth
                        )
                        ScrollView(.horizontal) {
                            LazyHStack(spacing: StorageGridMetrics.spacing) {
                                ForEach(Array(recentItems.prefix(8))) { item in
                                    switch item {
                                    case .entry(let entry):
                                        VaultGridCell(
                                            model: model,
                                            syncState: model.entryTransferState.entrySyncState,
                                            entry: entry,
                                            isSelected: false,
                                            isSelecting: false
                                        ) { openEntry(entry) }
                                        .frame(width: cardWidth)
                                        .accessibilityIdentifier("RecentEntry-\(entry.id.uuidString)")
                                        .contextMenu {
                                            entryContextMenu(entry) { removeFromRecent(item) }
                                        }
                                    case .manga(let folder):
                                        MangaShelfGridCell(model: model, folder: folder) { resumeManga(folder) }
                                            .frame(width: cardWidth)
                                            .accessibilityIdentifier("RecentManga-\(folder.id.uuidString)")
                                            .contextMenu {
                                                mangaFolderContextMenu(folder)
                                                Divider()
                                                Button { removeFromRecent(item) } label: {
                                                    Label("Remove from Recent", systemImage: "clock.badge.xmark")
                                                }
                                            }
                                    }
                                }
                            }
                            .padding(.horizontal, StorageGridMetrics.horizontalInset)
                        }
                        .accessibilityIdentifier("RecentItems")
                        .scrollIndicators(.hidden)
                        .scrollClipDisabled()
                    }
                    .frame(height: StorageGridMetrics.cardHeight)
                }
                if !dashboardItems.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        entrySectionHeader("All Items", icon: "square.grid.2x2")
                            .padding(.horizontal, 16)
                        allDashboardItemsContent(dashboardItems)
                    }
                }
            }
            .padding(.top, 12)
        }
    }

    /// Resume shelf for items with a saved position that are not finished.
    @ViewBuilder
    private var continueReadingSection: some View {
        let items = model.continueReadingEntries()
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                entrySectionHeader("Continue", icon: "book.pages")
                    .padding(.horizontal, 16)
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 12) {
                        ForEach(items) { entry in
                            ContinueReadingCard(
                                entry: entry,
                                progress: model.readingProgress(for: entry)
                            ) { openEntry(entry) }
                            .contextMenu { entryContextMenu(entry) }
                        }
                    }
                    .padding(.horizontal, StorageGridMetrics.horizontalInset)
                    .padding(.top, 12)
                }
                .scrollIndicators(.hidden)
                .scrollClipDisabled()
            }
        }
    }

    @ViewBuilder
    private func allDashboardItemsContent(_ items: [AllDashboardItem]) -> some View {
        if viewMode == .grid {
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(items) { item in
                    switch item {
                    case .entry(let entry):
                        gridEntry(entry)
                    case .manga(let folder):
                        MangaShelfGridCell(model: model, folder: folder) { resumeManga(folder) }
                            .accessibilityIdentifier("AllManga-\(folder.id.uuidString)")
                            .contextMenu { mangaFolderContextMenu(folder) }
                    }
                }
            }
            .accessibilityIdentifier("AllItemsGrid")
            .padding(.horizontal, StorageGridMetrics.horizontalInset)
            .padding(.top, 14)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    switch item {
                    case .entry(let entry):
                        listEntry(entry)
                    case .manga(let folder):
                        MangaShelfRow(model: model, folder: folder) { resumeManga(folder) }
                            .accessibilityIdentifier("AllManga-\(folder.id.uuidString)")
                            .contextMenu { mangaFolderContextMenu(folder) }
                        Divider().padding(.leading, 76)
                    }
                }
            }
            .accessibilityIdentifier("AllItemsList")
            .padding(.horizontal)
            .padding(.top, 14)
        }
    }

    @ViewBuilder
    private var favoritesCombinedContent: some View {
        if shelfFolders.isEmpty && filteredEntries.isEmpty {
            ContentUnavailableView(
                "No Favorites",
                systemImage: "star",
                description: Text("Favorite folders and items appear here.")
            )
            .padding(.top, 80)
        } else {
            LazyVStack(alignment: .leading, spacing: 18) {
                if !shelfFolders.isEmpty {
                    entrySectionHeader("Folders", icon: "folder.fill")
                        .padding(.horizontal, 16)
                    mangaShelfContent
                }
                if !filteredEntries.isEmpty {
                    entrySectionHeader("Items", icon: "star.fill")
                        .padding(.horizontal, 16)
                    entryContent
                }
            }
        }
    }

    @ViewBuilder
    private var mangaShelfContent: some View {
        if viewMode == .grid {
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(shelfFolders) { folder in
                    MangaShelfGridCell(model: model, folder: folder) { resumeManga(folder) }
                        .contextMenu { mangaFolderContextMenu(folder) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(shelfFolders) { folder in
                    MangaShelfRow(model: model, folder: folder) { resumeManga(folder) }
                        .contextMenu { mangaFolderContextMenu(folder) }
                    Divider().padding(.leading, 76)
                }
            }
            .padding(.horizontal)
            .padding(.top, 12)
        }
    }

    @ViewBuilder
    private var entryContent: some View {
        if viewMode == .grid { gridEntryContent } else { listEntryContent }
    }

    private var gridEntryContent: some View {
        LazyVGrid(columns: columns, spacing: 14) {
            if grouping != .none {
                ForEach(entryGroups) { group in
                    Section { ForEach(group.entries) { gridEntry($0) } } header: {
                        entrySectionHeader(group.title, icon: groupingIcon)
                    }
                }
            } else if model.selectedFolderID != nil, !favoriteEntries.isEmpty {
                Section { ForEach(favoriteEntries) { gridEntry($0) } } header: { entrySectionHeader("Favorites", icon: "star.fill") }
                if !regularEntries.isEmpty { Section { ForEach(regularEntries) { gridEntry($0) } } header: { entrySectionHeader("All Items", icon: "square.grid.2x2") } }
            } else { ForEach(filteredEntries) { gridEntry($0) } }
        }
        .scrollTargetLayout()
        .accessibilityIdentifier("StorageGrid")
        .padding(.horizontal, 12).padding(.top, 14)
    }

    private var listEntryContent: some View {
        LazyVStack(spacing: 0) {
            if grouping != .none {
                ForEach(entryGroups) { group in
                    entrySectionHeader(group.title, icon: groupingIcon)
                    ForEach(group.entries) { listEntry($0) }
                }
            } else if model.selectedFolderID != nil, !favoriteEntries.isEmpty {
                entrySectionHeader("Favorites", icon: "star.fill")
                ForEach(favoriteEntries) { listEntry($0) }
                if !regularEntries.isEmpty { entrySectionHeader("All Items", icon: "list.bullet"); ForEach(regularEntries) { listEntry($0) } }
            } else { ForEach(filteredEntries) { listEntry($0) } }
        }
        .scrollTargetLayout()
        .accessibilityIdentifier("StorageList")
        .padding(.horizontal).padding(.top, 14)
    }

    private func entrySectionHeader(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.headline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
    }

    private var groupingIcon: String {
        switch grouping {
        case .none: "rectangle.3.group"
        case .date: "calendar"
        case .type: "doc.on.doc"
        case .name: "textformat"
        case .size: "internaldrive"
        }
    }

    private func groupIdentity(for entry: VaultEntry) -> (id: String, title: String) {
        switch grouping {
        case .none:
            return ("all", "All Items")
        case .date:
            let calendar = Calendar.autoupdatingCurrent
            let day = calendar.startOfDay(for: entry.importedAt)
            let id = day.formatted(.iso8601.year().month().day())
            if calendar.isDateInToday(day) { return (id, "Today") }
            if calendar.isDateInYesterday(day) { return (id, "Yesterday") }
            return (id, day.formatted(date: .abbreviated, time: .omitted))
        case .type:
            switch entry.kind {
            case .photo: return ("images", "Images")
            case .video: return ("videos", "Videos")
            case .link: return ("links", "Links")
            case .comic: return ("manga", "Manga")
            case .ebook: return ("books", "Books")
            case .document: return ("documents", "Documents")
            case .audio: return ("audio", "Audio")
            case .other: return ("other", "Other")
            }
        case .name:
            let first = entry.originalName.trimmingCharacters(in: .whitespacesAndNewlines).first
            let title = first.map { String($0).uppercased() } ?? "#"
            return (title, title)
        case .size:
            switch entry.plainByteCount {
            case ..<(1_000_000): return ("0-small", "Under 1 MB")
            case ..<(10_000_000): return ("1-medium", "1–10 MB")
            case ..<(100_000_000): return ("2-large", "10–100 MB")
            default: return ("3-very-large", "100 MB and Larger")
            }
        }
    }

    private var preferenceScopeKey: String {
        if viewingFavorites { return "favorites" }
        if let id = model.selectedFolderID { return "folder:\(id.uuidString)" }
        return "all"
    }

    private func changeViewMode(_ mode: StorageViewMode) {
        updateScopePreferences { $0.viewMode = mode.rawValue }
    }

    private func changeSortOrder(_ order: StorageSortOrder) {
        updateScopePreferences { $0.sortOrder = order.rawValue }
        rebuildFilteredEntrySnapshot()
    }

    private func changeGrouping(_ value: StorageGrouping) {
        updateScopePreferences { $0.grouping = value.rawValue }
    }

    private func storedScopePreferences() -> [String: StorageScopePreferences] {
        guard let data = UserDefaults.standard.data(forKey: "storage.scopePreferences"),
              let decoded = try? JSONDecoder().decode([String: StorageScopePreferences].self, from: data) else { return [:] }
        return decoded
    }

    private func storedRecentEntryIDs() -> [UUID] {
        guard let values = UserDefaults.standard.array(forKey: "storage.recentEntryIDs") as? [String] else { return [] }
        return values.compactMap(UUID.init(uuidString:))
    }

    private func recordRecent(_ entry: VaultEntry) {
        recentEntryIDs.removeAll { $0 == entry.id }
        recentEntryIDs.insert(entry.id, at: 0)
        if recentEntryIDs.count > 20 { recentEntryIDs.removeLast(recentEntryIDs.count - 20) }
        UserDefaults.standard.set(recentEntryIDs.map(\.uuidString), forKey: "storage.recentEntryIDs")
    }

    private func removeFromRecent(_ item: RecentDashboardItem) {
        switch item {
        case .entry(let entry):
            recentEntryIDs.removeAll { $0 == entry.id }
        case .manga(let folder):
            let chapterIDs = Set(model.manifest.entries.lazy.filter { $0.folderID == folder.id }.map(\.id))
            recentEntryIDs.removeAll { chapterIDs.contains($0) }
        }
        UserDefaults.standard.set(recentEntryIDs.map(\.uuidString), forKey: "storage.recentEntryIDs")
    }

    private func updateScopePreferences(_ mutation: (inout StorageScopePreferences) -> Void) {
        var value = scopePreferences[preferenceScopeKey] ?? StorageScopePreferences(
            viewMode: StorageViewMode.grid.rawValue,
            sortOrder: StorageSortOrder.newest.rawValue,
            grouping: StorageGrouping.none.rawValue
        )
        mutation(&value)
        scopePreferences[preferenceScopeKey] = value
        if let data = try? JSONEncoder().encode(scopePreferences) {
            UserDefaults.standard.set(data, forKey: "storage.scopePreferences")
        }
    }

    private func gridEntry(_ entry: VaultEntry) -> some View {
        VaultGridCell(model: model, syncState: model.entryTransferState.entrySyncState, entry: entry, isSelected: selectedIDs.contains(entry.id), isSelecting: isSelecting) { activate(entry) }
            .modifier(SelectedEntryDragModifier(
                payload: batchDragPayload(anchor: entry),
                entry: entry,
                count: selectedIDs.count,
                isEnabled: isSelecting && selectedIDs.contains(entry.id) && lastSelectedID == entry.id
            ))
            .contextMenu {
                if isSelecting, selectedIDs.contains(entry.id) {
                    selectionManagementActions
                } else if !isSelecting {
                    entryContextMenu(entry)
                }
            }
            .id(entry.id)
    }

    private func listEntry(_ entry: VaultEntry) -> some View {
        VStack(spacing: 0) {
            VaultListRow(model: model, syncState: model.entryTransferState.entrySyncState, entry: entry, isSelected: selectedIDs.contains(entry.id), isSelecting: isSelecting) { activate(entry) }
                .modifier(SelectedEntryDragModifier(
                    payload: batchDragPayload(anchor: entry),
                    entry: entry,
                    count: selectedIDs.count,
                    isEnabled: isSelecting && selectedIDs.contains(entry.id) && lastSelectedID == entry.id
                ))
                .contextMenu {
                    if isSelecting, selectedIDs.contains(entry.id) {
                        selectionManagementActions
                    } else if !isSelecting {
                        entryContextMenu(entry)
                    }
                }
                .id(entry.id)
            Divider().padding(.leading, 76)
        }
    }

    private func resetNewFolderForm() {
        newFolderName = ""
        newFolderIcon = "folder.fill"
        newFolderIsPrivate = false
        newFolderRequiresPIN = false
        newFolderPIN = ""
        newFolderIsHidden = false
        newFolderAutomaticNaming = false
    }

    private var currentFolder: VaultFolder? {
        guard let id = model.selectedFolderID else { return nil }
        return model.folder(withID: id)
    }

    private func beginEditingCurrentFolder() {
        guard let folder = currentFolder else { return }
        beginEditingFolder(folder)
    }

    private func beginEditingFolder(_ folder: VaultFolder) {
        editFolderName = folder.name
        editFolderIcon = folder.displayIconName
        editFolderIsPrivate = folder.privateFolder
        editFolderRequiresPIN = folder.requiresPIN
        editFolderPIN = ""
        editFolderIsHidden = folder.hiddenFolder
        editFolderAutomaticNaming = folder.usesAutomaticNaming
        editTargetFolder = folder
        showEditFolder = true
    }

    private func saveFolderEdits() {
        guard let folder = editTargetFolder ?? currentFolder else {
            cancelFolderEdits()
            return
        }
        let pin = editFolderPIN.isEmpty ? nil : editFolderPIN
        model.updateFolder(
            folder,
            name: editFolderName,
            iconName: editFolderIcon,
            isPrivate: editFolderIsPrivate,
            requiresPIN: editFolderRequiresPIN,
            pin: pin,
            isHidden: editFolderIsHidden,
            automaticNaming: editFolderAutomaticNaming
        )
        cancelFolderEdits()
    }

    private func cancelFolderEdits() {
        editTargetFolder = nil
        showEditFolder = false
    }

    private func requestOpenFolder(_ folder: VaultFolder) {
        if let protectedFolder = model.authenticationRequiredFolder(for: folder) {
            folderUnlockPIN = ""
            folderAfterUnlock = folder
            folderToUnlock = protectedFolder
        } else {
            model.markFolderUnlocked(folder)
            viewingFavorites = false
            withAnimation(.snappy) { model.openFolder(folder) }
        }
    }

    private func resumeManga(_ folder: VaultFolder) {
        model.markFolderUnlocked(folder)
        let chapters = model.entries(inFolderID: folder.id)
            .filter { $0.kind == .comic }
            .sorted {
                let lhs = $0.bookChapter ?? $0.bookVolume ?? .greatestFiniteMagnitude
                let rhs = $1.bookChapter ?? $1.bookVolume ?? .greatestFiniteMagnitude
                return lhs == rhs ? $0.originalName.localizedStandardCompare($1.originalName) == .orderedAscending : lhs < rhs
            }
        guard !chapters.isEmpty else { requestOpenFolder(folder); return }

        let progress = chapters.map {
            MangaReaderLogic.ChapterProgress(
                lastPage: $0.lastPageIndex,
                pageCount: $0.pageCount,
                completed: $0.completedAt != nil,
                lastRead: $0.lastReadAt
            )
        }
        let resumeIndex = MangaReaderLogic.resumeChapterIndex(progress) ?? 0
        let resumeEntry = chapters[resumeIndex]
        openEntry(resumeEntry)
    }

    @ViewBuilder
    private func mangaFolderContextMenu(_ folder: VaultFolder) -> some View {
        let entries = model.entries(inFolderID: folder.id)
        Section {
            Label(folder.name, systemImage: folder.displayIconName)
            Label("\(entries.count) chapter\(entries.count == 1 ? "" : "s")", systemImage: "books.vertical")
            Label(ByteCountFormatter.string(fromByteCount: entries.reduce(0) { $0 + $1.plainByteCount }, countStyle: .file), systemImage: "internaldrive")
            Label(folder.createdAt.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
        }
        Section {
            Button {
                Task { await model.setComicReadState(entryIDs: Set(entries.filter { $0.kind == .comic }.map(\.id)), read: true) }
            } label: {
                Label("Mark All Chapters Read", systemImage: "checkmark.circle.fill")
            }
            Button {
                Task { await model.setComicReadState(entryIDs: Set(entries.filter { $0.kind == .comic }.map(\.id)), read: false) }
            } label: {
                Label("Mark All Chapters Unread", systemImage: "circle.dashed")
            }
            Button { model.setFavorite(!folder.favorite, for: folder) } label: {
                Label(folder.favorite ? "Remove from Favorites" : "Add to Favorites", systemImage: folder.favorite ? "star.slash" : "star")
            }
            Button { requestOpenFolder(folder) } label: { Label("Open Chapters", systemImage: "book") }
            Button { editingMangaFolder = folder } label: { Label("Edit Manga Metadata", systemImage: "pencil.and.list.clipboard") }
            Button { mangaDetailsFolder = folder } label: { Label("Details", systemImage: "info.circle") }
            Button { Task { await model.downloadFolder(folder) } } label: { Label("Download All", systemImage: "icloud.and.arrow.down") }
        }
    }

    private func requestNativePhotoDeletion(_ identifiers: [String]) async {
        let status = await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { continuation.resume(returning: $0) }
        }
        guard status == .authorized || status == .limited else {
            model.statusMessage = "Photos were imported. Originals were kept because Photos access was not granted."
            return
        }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        guard assets.count > 0 else { return }
        await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets)
            } completionHandler: { success, error in
                Task { @MainActor in
                    if success { model.statusMessage = "Imported and moved originals to Recently Deleted." }
                    else if let error { model.statusMessage = "Imported successfully. Originals were kept: \(error.localizedDescription)" }
                    continuation.resume()
                }
            }
        }
    }

    @ViewBuilder
    private var addActions: some View {
        Button { showNewFolderPrompt = true } label: {
            Label("New Folder", systemImage: "folder.badge.plus")
        }
        Button { showPhotoPicker = true } label: {
            Label("Add Photos or Videos", systemImage: "photo.badge.plus")
        }
        Button { isImportingDocuments = true } label: {
            Label("Add Files", systemImage: "doc.badge.plus")
        }
        Button { isImportingMangaFolder = true } label: {
            Label("Add Manga Folder", systemImage: "books.vertical.fill")
        }
        Button { showSaveLink = true } label: {
            Label("Save Link", systemImage: "link.badge.plus")
        }
        Divider()
        Button { showNewSMBMount = true } label: {
            Label("Connect SMB Folder", systemImage: "network")
        }
    }

    private var mediaFilterTitle: String {
        switch mediaFilter {
        case .all: "Items"
        case .images: "Images"
        case .videos: "Videos"
        case .links: "Links"
        case .documents: "Documents"
        }
    }

    private var mediaFilterIcon: String {
        switch mediaFilter {
        case .all: "square.grid.2x2"
        case .images: "photo"
        case .videos: "video"
        case .links: "link"
        case .documents: "doc"
        }
    }

    private func openEntry(_ entry: VaultEntry) {
        recordRecent(entry)
        model.indexEntryOnDeviceIfNeeded(entry)
        if entry.isSocialPostArchive {
            Task {
                guard let url = await model.previewURL(for: entry) else { return }
                socialPostArchive = SocialPostArchiveRequest(entry: entry, archiveURL: url)
            }
            return
        }
        if entry.kind == .video {
            Task {
                guard let url = await model.previewURL(for: entry) else { return }
                videoPreview = VideoPreviewRequest(entry: entry, url: url)
            }
            return
        }
        if entry.kind == .photo {
            let media = filteredEntries.filter { $0.kind == .photo }
            imagePreview = ImagePreviewRequest(initialID: entry.id, entries: media)
            return
        }
        if entry.kind == .link {
            Task {
                guard let fileURL = await model.previewURL(for: entry),
                      let value = try? String(contentsOf: fileURL, encoding: .utf8),
                      let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
                if BunkrMediaService.isBunkrURL(url) {
                    bunkrViewerRequest = BunkrViewerRequest(entry: entry, sourceURL: url)
                } else {
                    safariRequest = SafariRequest(url: url)
                }
            }
            return
        }
        let fileExtension = URL(fileURLWithPath: entry.originalName).pathExtension.lowercased()
        if entry.contentType.conforms(to: .pdf) || entry.kind == .comic || entry.kind == .ebook || fileExtension == "cbz" || fileExtension == "epub" {
            Task {
                guard let url = await model.previewURL(for: entry) else { return }
                let refreshedEntry = entry.kind == .comic ? await model.refreshComicMetadata(for: entry, archiveURL: url) : entry
                let request = ReaderRequest(entry: refreshedEntry, url: url)
                if entry.contentType.conforms(to: .pdf) { pdfReader = request }
                else if entry.kind == .comic || fileExtension == "cbz" { comicReader = request }
                else { epubReader = request }
            }
            return
        }
        Task {
            guard let url = await model.previewURL(for: entry) else { return }
            previewURL = url
        }
    }

    private func beginSelection() {
        selectionOrder = filteredEntries.map(\.id)
        selectedIDs.removeAll()
        lastSelectedID = nil
        isSelecting = true
    }

    private func toggleSelectAll() {
        let allIDs = Set(filteredEntries.map(\.id))
        if selectedIDs == allIDs {
            selectedIDs.removeAll()
            lastSelectedID = nil
        } else {
            selectedIDs = allIDs
            lastSelectedID = filteredEntries.last?.id
        }
    }

    private func endSelection() {
        isSelecting = false
        selectedIDs.removeAll()
        lastSelectedID = nil
        selectionOrder.removeAll()
        showSelectedItems = false
        rebuildFilteredEntrySnapshot()
    }

    private func activate(_ entry: VaultEntry) {
        if isSelecting {
            if selectedIDs.contains(entry.id) {
                selectedIDs.remove(entry.id)
                if lastSelectedID == entry.id {
                    lastSelectedID = selectionOrder.last(where: selectedIDs.contains)
                }
            } else {
                selectedIDs.insert(entry.id)
                lastSelectedID = entry.id
            }
        } else {
            openEntry(entry)
        }
    }

    private func batchDragPayload(anchor: VaultEntry) -> VaultEntryDragPayload {
        let orderedIDs = selectionOrder.filter(selectedIDs.contains)
        return VaultEntryDragPayload(
            entryIDs: orderedIDs.isEmpty ? [anchor.id] : orderedIDs,
            sourceFolderID: model.selectedFolderID
        )
    }

    @ViewBuilder
    private var selectionManagementActions: some View {
        Button { showSelectedItems = true } label: {
            Label("Review Selected (\(selectedIDs.count))", systemImage: "checklist")
        }
        Button {
            moveItemsRequest = MoveItemsRequest(
                entryIDs: selectedIDs,
                sourceFolderID: model.selectedFolderID,
                endsSelectionAfterMove: true
            )
        } label: {
            Label("Move Selected", systemImage: "folder")
        }
        Button {
            let ids = selectedIDs
            if selectedEntriesAreAllHidden {
                model.unhideEntries(ids: ids)
            } else {
                model.hideEntries(ids: ids)
            }
            endSelection()
        } label: {
            Label(
                selectedEntriesAreAllHidden ? "Unhide Selected" : "Hide Selected",
                systemImage: selectedEntriesAreAllHidden ? "eye" : "eye.slash"
            )
        }
        Divider()
        Button(role: .destructive) {
            confirmMoveAllToTrash = true
        } label: {
            Label("Move Selected to Trash", systemImage: "trash")
        }
    }

    @ViewBuilder
    private func entryContextMenu(
        _ entry: VaultEntry,
        removeFromRecent: (() -> Void)? = nil
    ) -> some View {
        let canMove = entry.folderID != nil || !moveDestinations(sourceFolderID: entry.folderID).isEmpty
        let isHidden = model.entryIsInHiddenFolder(entry)
        StableVaultEntryContextMenu(
            snapshot: VaultEntryContextMenuSnapshot(
                entry: entry,
                isHidden: isHidden,
                canMove: canMove,
                hasRemoveFromRecent: removeFromRecent != nil
            ),
            entry: entry,
            markComicReadThrough: { markComicReadThrough(entry) },
            toggleComicRead: {
                Task { await model.setComicReadState(entryIDs: [entry.id], read: entry.completedAt == nil) }
            },
            toggleFavorite: { model.setFavorite(!entry.favorite, for: entry) },
            toggleHidden: {
                if isHidden { model.unhideEntry(entry) }
                else { model.hideEntry(entry) }
            },
            open: { openEntry(entry) },
            share: { prepareContextShare(entry) },
            showDetails: { contextDetailsEntry = entry },
            downloadOriginal: { downloadContextEntry(entry) },
            downloadResolvedVideo: { Task { await model.downloadResolvedVideo(for: entry) } },
            compress: { choice in Task { await model.recompressVideos(ids: [entry.id], choice: choice) } },
            move: {
                moveItemsRequest = MoveItemsRequest(
                    entryIDs: [entry.id],
                    sourceFolderID: entry.folderID,
                    endsSelectionAfterMove: false
                )
            },
            moveToTrash: { model.moveToTrash(ids: [entry.id]) },
            removeFromRecent: removeFromRecent
        )
        .equatable()
    }

    private func markComicReadThrough(_ entry: VaultEntry) {
        let chapters = model.manifest.entries
            .filter { $0.folderID == entry.folderID && $0.deletedAt == nil && $0.kind == .comic }
            .sorted {
                let lhs = $0.bookChapter ?? $0.bookVolume ?? .greatestFiniteMagnitude
                let rhs = $1.bookChapter ?? $1.bookVolume ?? .greatestFiniteMagnitude
                return lhs == rhs ? $0.originalName.localizedStandardCompare($1.originalName) == .orderedAscending : lhs < rhs
            }
        guard let index = chapters.firstIndex(where: { $0.id == entry.id }) else { return }
        Task { await model.setComicReadState(entryIDs: Set(chapters.prefix(index + 1).map(\.id)), read: true) }
    }

    private func prepareContextShare(_ entry: VaultEntry) {
        Task { if let url = await model.previewURL(for: entry) { contextShareItem = ViewerShareItem(url: url) } }
    }

    private func downloadContextEntry(_ entry: VaultEntry) {
        Task { if await model.previewURL(for: entry) != nil { model.statusMessage = "Original available offline." } }
    }

}

private struct SelectionActionBar: View {
    let selectedCount: Int
    let review: () -> Void
    let move: () -> Void
    let delete: () -> Void

    private var hasSelection: Bool { selectedCount > 0 }

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button(action: move) {
                    Image(systemName: "folder")
                        .font(.body.weight(.semibold))
                        .vaultIconActionLabel()
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.small)
                .vaultIconActionTarget()
                .disabled(!hasSelection)
                .accessibilityLabel("Move Selected")

                Button(action: review) {
                    Text("Show Selected (\(selectedCount))")
                        .font(.body.weight(.semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .vaultWideActionTarget()
                .disabled(!hasSelection)
                .accessibilityIdentifier("SelectedItemsSummary")
                .accessibilityLabel("\(selectedCount) selected. Review selected items")

                Button(role: .destructive, action: delete) {
                    Image(systemName: "trash")
                        .font(.body.weight(.semibold))
                        .vaultIconActionLabel()
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.small)
                .vaultIconActionTarget()
                .tint(.red)
                .disabled(!hasSelection)
                .accessibilityLabel("Move Selected to Trash")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SelectionActionBar")
    }
}

private struct VideoCompressionMenu: View {
    let entry: VaultEntry
    let compress: (MediaCompressionChoice) -> Void

    var body: some View {
        Menu {
            compressionButton(.fullHD, systemImage: "rectangle.ratio.16.to.9")
            compressionButton(.HD, systemImage: "rectangle.compress.vertical")
        } label: {
            Label("Compress", systemImage: "arrow.down.right.and.arrow.up.left")
        }
        .accessibilityLabel("Compress Video")
    }

    private func compressionButton(_ choice: MediaCompressionChoice, systemImage: String) -> some View {
        let estimatedSavings = choice.estimatedSavingsBytes(from: entry.plainByteCount)
        let savings = ByteCountFormatter.string(fromByteCount: estimatedSavings, countStyle: .file)
        return Button {
            compress(choice)
        } label: {
            Label("\(choice.title) — Save about \(savings)", systemImage: systemImage)
        }
        .accessibilityLabel("Compress to \(choice.title). Estimated savings \(savings)")
    }
}

private extension VaultEntry {
    var supportsVideoCompression: Bool {
        kind == .video || contentType.conforms(to: .movie) || contentType.conforms(to: .video)
    }
}

private struct SelectedItemsReview: View {
    @Environment(\.dismiss) private var dismiss
    let entries: [VaultEntry]
    @Binding var selectedIDs: Set<UUID>

    private var visibleEntries: [VaultEntry] {
        entries.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("\(visibleEntries.count) Selected") {
                    ForEach(visibleEntries) { entry in
                        HStack(spacing: 12) {
                            Image(systemName: entry.displaySystemImage)
                                .frame(width: 32, height: 32)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.linkTitle ?? entry.bookTitle ?? entry.originalName)
                                    .lineLimit(1)
                                Text(entry.displaySize)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                selectedIDs.remove(entry.id)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(entry.originalName) from selection")
                        }
                    }
                }
            }
            .overlay {
                if visibleEntries.isEmpty {
                    ContentUnavailableView("Nothing Selected", systemImage: "checklist")
                }
            }
            .navigationTitle("Selected Items")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Clear All", role: .destructive) { selectedIDs.removeAll() }
                        .disabled(selectedIDs.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct MoveItemsSheet: View {
    let itemCount: Int
    let sourceFolderID: UUID?
    let destinations: [MoveFolderDestination]
    let move: (UUID?) -> Void
    let cancel: () -> Void

    private var nearby: [MoveFolderDestination] { destinations.filter(\.isNearby) }
    private var others: [MoveFolderDestination] { destinations.filter { !$0.isNearby } }

    var body: some View {
        NavigationStack {
            List {
                if sourceFolderID != nil {
                    Section {
                        destinationButton(
                            title: "Storage Home",
                            subtitle: "Top level",
                            icon: "house.fill",
                            destinationID: nil
                        )
                    }
                }
                if !nearby.isEmpty {
                    Section("Closest Folders") {
                        ForEach(nearby) { destination in destinationButton(destination) }
                    }
                }
                if !others.isEmpty {
                    Section("Other Folders") {
                        ForEach(others) { destination in destinationButton(destination) }
                    }
                }
            }
            .overlay {
                if destinations.isEmpty && sourceFolderID == nil {
                    ContentUnavailableView("No Folders Available", systemImage: "folder")
                }
            }
            .navigationTitle("Move \(itemCount) Item\(itemCount == 1 ? "" : "s")")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationContentInteraction(.scrolls)
    }

    private func destinationButton(_ destination: MoveFolderDestination) -> some View {
        destinationButton(
            title: destination.folder.name,
            subtitle: destination.path,
            icon: destination.folder.displayIconName,
            destinationID: destination.folder.id
        )
    }

    private func destinationButton(title: String, subtitle: String, icon: String, destinationID: UUID?) -> some View {
        Button { move(destinationID) } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    if subtitle != title {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(minHeight: 44)
        }
        .accessibilityLabel("Move to \(title)")
    }
}

private struct NewFolderView: View {
    let title: String
    let submitLabel: String
    @Binding var name: String
    @Binding var iconName: String
    @Binding var isPrivate: Bool
    @Binding var requiresPIN: Bool
    @Binding var pin: String
    @Binding var isHidden: Bool
    @Binding var automaticNaming: Bool
    let hasExistingPIN: Bool
    let create: () -> Void
    let cancel: () -> Void

    private let columns = [GridItem(.adaptive(minimum: 50), spacing: 12)]

    var body: some View {
        NavigationStack {
            Form {
                Section("Folder") {
                    TextField("Name", text: $name)
                    Toggle(isOn: $isPrivate) {
                        Label("Private Folder", systemImage: "eye.slash.fill")
                    }
                    Toggle(isOn: $requiresPIN) {
                        Label("Require Folder PIN", systemImage: "lock.fill")
                    }
                    if requiresPIN {
                        SecureField(hasExistingPIN ? "New PIN (leave blank to keep)" : "6-digit PIN", text: $pin)
                            .keyboardType(.numberPad)
                    }
                    Toggle(isOn: $isHidden) {
                        Label("Hidden", systemImage: "eye.slash")
                    }
                }

                Section("Organization") {
                    Toggle(isOn: $automaticNaming) {
                        Label("Automatic Smart Names", systemImage: "text.badge.star")
                    }
                    if automaticNaming {
                        Text("Vision analyzes images and document covers on device. When Apple Intelligence is available, the on-device model refines the title. Original file contents remain encrypted in storage.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Icon") {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(VaultFolder.iconChoices, id: \.self) { icon in
                            Button { iconName = icon } label: {
                                Image(systemName: icon)
                                    .font(.title2)
                                    .frame(width: 48, height: 48)
                                    .foregroundStyle(iconName == icon ? Color.white : Color.primary)
                                    .background(iconName == icon ? Color.accentColor : Color(.secondarySystemFill), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(icon.replacingOccurrences(of: ".fill", with: ""))
                        }
                    }
                    .padding(.vertical, 6)
                }

                if isPrivate {
                    Section {
                        Label("Items in this folder stay out of All. They remain protected by the same encrypted storage and app lock.", systemImage: "lock.fill")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(submitLabel, action: create)
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !validPIN)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var validPIN: Bool {
        guard requiresPIN else { return true }
        if hasExistingPIN && pin.isEmpty { return true }
        return pin.count == 6 && pin.allSatisfy(\.isNumber)
    }
}

private struct VaultOptionsMenu: View {
    let isEditing: Bool
    // Do not observe transferState here. Native Menu content is backed by a
    // platform menu controller; rebuilding it while it is open resets its
    // internal scroll position. The status is intentionally a snapshot taken
    // when the menu view is created. The status banner and activity sheet are
    // the live progress surfaces.
    let transferStatus: String
    let hasTransferProgress: Bool
    let viewMode: StorageViewMode
    let sortOrder: StorageSortOrder
    let grouping: StorageGrouping
    let mediaFilter: StorageMediaFilter
    let selectAll: () -> Void
    let setViewMode: (StorageViewMode) -> Void
    let setSortOrder: (StorageSortOrder) -> Void
    let setGrouping: (StorageGrouping) -> Void
    let setMediaFilter: (StorageMediaFilter) -> Void
    let createFolder: (() -> Void)?
    let editFolder: (() -> Void)?
    let hasHiddenFolders: Bool
    let showingHiddenFolders: Bool
    let toggleHiddenFolders: () -> Void
    let downloadFolder: () -> Void
    let processInput: () -> Void
    let organizeInput: (() -> Void)?
    let reviewLargeFiles: () -> Void
    let refreshSMB: (() -> Void)?
    let duplicateCount: Int
    let reviewDuplicates: () -> Void
    let openSettings: () -> Void
    let lockStorage: () -> Void

    var body: some View {
        Menu {
            if let refreshSMB {
                Section("Network Folder") {
                    Label("Saved login • Connects in background", systemImage: "network")
                    Button(action: refreshSMB) {
                        Label("Refresh SMB", systemImage: "arrow.clockwise")
                    }
                }
                Section {
                    Button(action: lockStorage) { Label("Lock Storage", systemImage: "lock") }
                }
            } else {
                Section {
                    Label(transferStatus, systemImage: hasTransferProgress ? "arrow.triangle.2.circlepath.icloud" : "checkmark.icloud.fill")
                }
                if isEditing {
                    Button(action: selectAll) {
                        Label("Select All", systemImage: "checkmark.circle")
                    }
                }
                Section("View") {
                    Button { setViewMode(.grid) } label: {
                        Label("Grid", systemImage: viewMode == .grid ? "checkmark" : "square.grid.2x2")
                    }
                    .accessibilityValue(viewMode == .grid ? "Selected" : "")
                    Button { setViewMode(.list) } label: {
                        Label("List", systemImage: viewMode == .list ? "checkmark" : "list.bullet")
                    }
                    .accessibilityValue(viewMode == .list ? "Selected" : "")
                }
                Section("Show") {
                    filterButton("All Items", filter: .all, icon: "square.grid.2x2", action: setMediaFilter)
                    filterButton("Images", filter: .images, icon: "photo", action: setMediaFilter)
                    filterButton("Videos", filter: .videos, icon: "video", action: setMediaFilter)
                    filterButton("Links", filter: .links, icon: "link", action: setMediaFilter)
                    filterButton("Documents", filter: .documents, icon: "doc", action: setMediaFilter)
                }
                Section {
                    Menu("Sort By", systemImage: "arrow.up.arrow.down") {
                        sortButton("Newest First", order: .newest, icon: "arrow.down", action: setSortOrder)
                        sortButton("Oldest First", order: .oldest, icon: "arrow.up", action: setSortOrder)
                        sortButton("Name", order: .name, icon: "textformat", action: setSortOrder)
                        sortButton("Largest First", order: .size, icon: "arrow.down.right.and.arrow.up.left", action: setSortOrder)
                    }
                    Menu("Group By", systemImage: "rectangle.3.group") {
                        groupingButton("None", value: .none, icon: "rectangle.3.group", action: setGrouping)
                        groupingButton("Date", value: .date, icon: "calendar", action: setGrouping)
                        groupingButton("Type", value: .type, icon: "doc.on.doc", action: setGrouping)
                        groupingButton("Name", value: .name, icon: "textformat", action: setGrouping)
                        groupingButton("Size", value: .size, icon: "internaldrive", action: setGrouping)
                    }
                }
                Section {
                    if let createFolder {
                        Button(action: createFolder) {
                            Label("New Folder", systemImage: "folder.badge.plus")
                        }
                    }
                    if let editFolder {
                        Button(action: editFolder) { Label("Edit Folder", systemImage: "folder.badge.gearshape") }
                    }
                    if hasHiddenFolders {
                        Button(action: toggleHiddenFolders) {
                            Label(showingHiddenFolders ? "Hide Hidden Folders" : "Show Hidden Folders", systemImage: showingHiddenFolders ? "eye.slash" : "eye")
                        }
                    }
                    Button(action: downloadFolder) {
                        Label("Download This Folder", systemImage: "icloud.and.arrow.down")
                    }
                    Button(action: processInput) { Label("Process Input Queue", systemImage: "tray.and.arrow.down") }
                    if let organizeInput {
                        Button(action: organizeInput) {
                            Label("Organize Input by Source", systemImage: "folder.badge.gearshape")
                        }
                    }
                    Button(action: reviewLargeFiles) { Label("Compress Existing Videos", systemImage: "arrow.down.right.and.arrow.up.left") }
                    if duplicateCount > 0 {
                        Button(action: reviewDuplicates) { Label("Review \(duplicateCount) Duplicate\(duplicateCount == 1 ? "" : "s")", systemImage: "rectangle.on.rectangle.badge.exclamationmark") }
                    }
                    Button(action: openSettings) { Label("Settings & Storage Health", systemImage: "gearshape") }
                    Button(action: lockStorage) { Label("Lock Storage", systemImage: "lock") }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("Storage options")
    }

    @ViewBuilder
    private func sortButton(
        _ title: String,
        order: StorageSortOrder,
        icon: String,
        action: @escaping (StorageSortOrder) -> Void
    ) -> some View {
        Button { action(order) } label: {
            Label(title, systemImage: sortOrder == order ? "checkmark" : icon)
        }
    }

    @ViewBuilder
    private func groupingButton(
        _ title: String,
        value: StorageGrouping,
        icon: String,
        action: @escaping (StorageGrouping) -> Void
    ) -> some View {
        Button { action(value) } label: {
            Label(title, systemImage: grouping == value ? "checkmark" : icon)
        }
    }

    @ViewBuilder
    private func filterButton(
        _ title: String,
        filter: StorageMediaFilter,
        icon: String,
        action: @escaping (StorageMediaFilter) -> Void
    ) -> some View {
        Button { action(filter) } label: {
            Label(title, systemImage: mediaFilter == filter ? "checkmark" : icon)
        }
    }
}

/// Applies the home screen's sheet, dialog, and bar stack. Keeping this in a
/// separate `ViewModifier` splits one very long modifier chain into two, which
/// the Swift type-checker can handle in reasonable time.
private struct HomeSheetsModifier: ViewModifier {
    let host: VaultHomeView

    func body(content: Content) -> some View {
        host.applyHomeSheets(to: content)
    }
}

/// Compact resume card: what it is, how far in, and one tap to continue.
private struct ContinueReadingCard: View {
    let entry: VaultEntry
    let progress: Double?
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 8) {
                Label {
                    Text(displayTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                } icon: {
                    Image(systemName: entry.displaySystemImage)
                }
                .foregroundStyle(.primary)

                if let progress {
                    ProgressView(value: progress)
                        .tint(.accentColor)
                    Text("\(Int(progress * 100))% · \(positionLabel)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(positionLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .frame(width: 190, alignment: .leading)
            .frame(minHeight: 96, alignment: .top)
        }
        .buttonStyle(.glass)
        .accessibilityLabel("Continue \(displayTitle)")
        .accessibilityIdentifier("ContinueEntry-\(entry.id.uuidString)")
    }

    private var displayTitle: String {
        entry.bookTitle ?? entry.linkTitle ?? entry.originalName
    }

    private var positionLabel: String {
        if let page = entry.lastPageIndex {
            if let total = entry.pageCount, total > 0 {
                return "Page \(page + 1) of \(total)"
            }
            return "Page \(page + 1)"
        }
        if let chapter = entry.lastChapterIndex {
            return "Chapter \(chapter + 1)"
        }
        return "In progress"
    }
}

private struct FolderPillBar: View {
    let folders: [VaultFolder]
    let allFolders: [VaultFolder]
    let selectedFolderID: UUID?
    let smbMounts: [SMBMount]
    let selectedSMBMountID: UUID?
    let viewingFavorites: Bool
    let trashCount: Int
    let folderCounts: [UUID: Int]
    let selectHome: () -> Void
    let selectFavorites: () -> Void
    let selectFolder: (VaultFolder) -> Void
    let selectSMBMount: (SMBMount) -> Void
    let refreshSMBMount: (SMBMount) -> Void
    let editSMBMount: (SMBMount) -> Void
    let removeSMBMount: (SMBMount) -> Void
    let openTrash: () -> Void
    let changeIcon: (VaultFolder, String) -> Void
    let showingHiddenFolders: Bool
    let reorderFolders: ([UUID]) -> Void
    let editFolder: (VaultFolder) -> Void
    let moveFolder: (VaultFolder, UUID?) -> Void
    let canMoveFolder: (VaultFolder, VaultFolder) -> Bool
    let organizeInput: (VaultFolder) -> Void
    let deleteFolder: (VaultFolder) -> Void
    let dropEntries: (Set<UUID>, UUID?) -> Void
    @State private var expandedFolderPath: [UUID] = []
    @State private var pendingInputExpansionID: UUID?
    @State private var showFolderOrderSheet = false

    private var selectedPillID: String {
        if viewingFavorites { return "favorites" }
        if let selectedSMBMountID { return "smb-\(selectedSMBMountID.uuidString)" }
        if let selectedFolderID,
           let selected = allFolders.first(where: { $0.id == selectedFolderID }) {
            return pillID(for: selected)
        }
        return "all"
    }

    private var expandedRows: [(parentID: UUID, children: [VaultFolder])] {
        expandedFolderPath.compactMap { parentID in
            let children = children(of: parentID)
            return children.isEmpty ? nil : (parentID, children)
        }
    }

    private func clusterRootID(for folderID: UUID) -> UUID? {
        let foldersByID = Dictionary(uniqueKeysWithValues: allFolders.map { ($0.id, $0) })
        guard var cursor = foldersByID[folderID] else { return nil }
        var visited: Set<UUID> = [cursor.id]
        while let parentID = cursor.parentID,
              let parent = foldersByID[parentID],
              visited.insert(parent.id).inserted {
            cursor = parent
        }
        return cursor.id
    }

    private func belongsToExpandedCluster(_ folderID: UUID) -> Bool {
        guard let expandedRootID = expandedFolderPath.first else { return false }
        return clusterRootID(for: folderID) == clusterRootID(for: expandedRootID)
    }

    private func children(of folderID: UUID) -> [VaultFolder] {
        allFolders
            .filter { $0.parentID == folderID }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func pillID(for folder: VaultFolder) -> String {
        folder.parentID == nil
            ? "folder-\(folder.id.uuidString)"
            : "subfolder-\(folder.id.uuidString)"
    }

    private func selectedHierarchyIDs() -> Set<UUID> {
        let byID = Dictionary(uniqueKeysWithValues: allFolders.map { ($0.id, $0) })
        guard var cursor = selectedFolderID.flatMap({ byID[$0] }) else { return [] }
        var result: Set<UUID> = [cursor.id]
        while let parentID = cursor.parentID,
              let parent = byID[parentID],
              result.insert(parent.id).inserted {
            cursor = parent
        }
        return result
    }

    private func trimExpansionToSelectedHierarchy() {
        let hierarchy = selectedHierarchyIDs()
        if let mismatch = expandedFolderPath.firstIndex(where: { !hierarchy.contains($0) }) {
            expandedFolderPath.removeSubrange(mismatch...)
        }
    }

    private func orderedMoveDestinations(for source: VaultFolder) -> [VaultFolder] {
        let byID = Dictionary(uniqueKeysWithValues: allFolders.map { ($0.id, $0) })
        func descendantDepth(_ candidate: VaultFolder) -> Int? {
            var cursor: VaultFolder? = candidate
            var depth = 0
            var visited = Set<UUID>()
            while let current = cursor, visited.insert(current.id).inserted {
                guard let parentID = current.parentID else { return nil }
                depth += 1
                if parentID == source.id { return depth }
                cursor = byID[parentID]
            }
            return nil
        }
        func rank(_ candidate: VaultFolder) -> (Int, Int, String) {
            if let depth = descendantDepth(candidate) { return (0, depth, candidate.name) }
            if candidate.id == source.parentID { return (1, 0, candidate.name) }
            if candidate.parentID == source.parentID { return (1, 1, candidate.name) }
            return (2, 0, candidate.name)
        }
        return allFolders
            .filter { canMoveFolder(source, $0) && $0.id != source.parentID }
            .sorted { lhs, rhs in
                let left = rank(lhs)
                let right = rank(rhs)
                if left.0 != right.0 { return left.0 < right.0 }
                if left.1 != right.1 { return left.1 < right.1 }
                return left.2.localizedStandardCompare(right.2) == .orderedAscending
            }
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        pill("All", icon: "square.grid.2x2.fill", selected: selectedFolderID == nil && selectedSMBMountID == nil && !viewingFavorites) {
                            expandedFolderPath.removeAll()
                            selectHome()
                        }
                        .dropDestination(for: VaultEntryDragPayload.self) { payloads, _ in
                            return handleEntryDrop(payloads, destinationFolderID: nil)
                        }
                        .contextMenu {
                            Button {
                                showFolderOrderSheet = true
                            } label: {
                                Label("Reorder Folders", systemImage: "arrow.up.arrow.down")
                            }
                            .disabled(folders.count < 2)
                        }
                        .accessibilityHint("Press and hold to reorder folders")
                        .id("all")
                        pill("Favorites", icon: "star.fill", selected: viewingFavorites) {
                            expandedFolderPath.removeAll()
                            selectFavorites()
                        }
                        .id("favorites")
                        ForEach(folders) { folder in
                            folderPill(folder)
                                .id(pillID(for: folder))
                        }
                        ForEach(smbMounts) { mount in
                            smbMountPill(mount)
                                .id("smb-\(mount.id.uuidString)")
                        }
                        pill("Trash", icon: "trash.fill", selected: false, action: openTrash)
                            .id("trash")
                    }
                    .padding(.vertical, 6)
                }
                .contentMargins(.horizontal, 16, for: .scrollContent)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .accessibilityIdentifier("FolderPillBar")

                ForEach(Array(expandedRows.enumerated()), id: \.offset) { depth, row in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(row.children) { folder in
                                folderPill(folder)
                                    .id(pillID(for: folder))
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .contentMargins(.horizontal, 16, for: .scrollContent)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .accessibilityIdentifier(depth == 0 ? "FolderSubfolderPillBar" : "FolderSubfolderPillBar-\(depth + 1)")
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .onAppear { scrollSelectedPillToLeading(proxy) }
            .sheet(isPresented: $showFolderOrderSheet) {
                FolderOrderSheet(
                    folders: folders,
                    showingHiddenFolders: showingHiddenFolders,
                    commit: reorderFolders
                )
            }
            .onChange(of: selectedPillID) { _, _ in
                if pendingInputExpansionID != selectedFolderID {
                    pendingInputExpansionID = nil
                }
                let staysInCluster = selectedFolderID.map(belongsToExpandedCluster) ?? false
                if viewingFavorites || !staysInCluster {
                    expandedFolderPath.removeAll()
                } else {
                    trimExpansionToSelectedHierarchy()
                }
                scrollSelectedPillToLeading(proxy)
            }
            .onChange(of: allFolders) { _, _ in
                guard let pendingInputExpansionID,
                      selectedFolderID == pendingInputExpansionID,
                      !children(of: pendingInputExpansionID).isEmpty else { return }
                self.pendingInputExpansionID = nil
                withAnimation(.snappy) {
                    trimExpansionToSelectedHierarchy()
                    if !expandedFolderPath.contains(pendingInputExpansionID) {
                        expandedFolderPath.append(pendingInputExpansionID)
                    }
                }
            }
        }
    }

    private func scrollSelectedPillToLeading(_ proxy: ScrollViewProxy) {
        let id = selectedPillID
        Task { @MainActor in
            await Task.yield()
            withAnimation(.snappy) { proxy.scrollTo(id, anchor: .leading) }
        }
    }

    private func handleFolderTap(_ folder: VaultFolder) {
        if selectedFolderID == folder.id && !viewingFavorites {
            let isInput = folder.parentID == nil
                && folder.name.caseInsensitiveCompare("Input") == .orderedSame
            if isInput {
                pendingInputExpansionID = folder.id
                organizeInput(folder)
            }
            guard !children(of: folder.id).isEmpty else { return }
            pendingInputExpansionID = nil
            withAnimation(.snappy) {
                if let existingIndex = expandedFolderPath.firstIndex(of: folder.id) {
                    expandedFolderPath.removeSubrange(existingIndex...)
                } else {
                    trimExpansionToSelectedHierarchy()
                    expandedFolderPath.append(folder.id)
                }
            }
        } else {
            // Do not collapse optimistically. A protected folder tap can stop
            // at the unlock prompt without changing navigation. The
            // selectedFolderID observer clears the cluster only after a real,
            // successful move to an unrelated folder.
            selectFolder(folder)
        }
    }

    private func folderPill(_ folder: VaultFolder) -> some View {
        let selected = selectedFolderID == folder.id && !viewingFavorites
        let isInput = folder.parentID == nil
            && folder.name.caseInsensitiveCompare("Input") == .orderedSame
        let hint = selected && (isInput || allFolders.contains(where: { $0.parentID == folder.id }))
            ? (isInput ? "Tap again to organize by source and show subfolders" : "Tap again to show subfolders")
            : ""
        return pill(folder.name, icon: folder.displayIconName, selected: selected) {
            handleFolderTap(folder)
        }
        .accessibilityHint(hint)
        .contextMenu { folderManagementMenu(folder) }
        .dropDestination(for: VaultEntryDragPayload.self) { payloads, _ in
            return handleEntryDrop(payloads, destinationFolderID: folder.id)
        }
    }

    private func smbMountPill(_ mount: SMBMount) -> some View {
        pill(mount.displayName, icon: "network", selected: selectedSMBMountID == mount.id) {
            expandedFolderPath.removeAll()
            selectSMBMount(mount)
        }
        .accessibilityHint("Saved SMB network folder")
        .contextMenu {
            Button { refreshSMBMount(mount) } label: {
                Label("Refresh SMB", systemImage: "arrow.clockwise")
            }
            Button { editSMBMount(mount) } label: {
                Label("Edit Connection", systemImage: "network.badge.shield.half.filled")
            }
            Divider()
            Button(role: .destructive) { removeSMBMount(mount) } label: {
                Label("Remove Connection", systemImage: "trash")
            }
        }
    }

    private func handleEntryDrop(_ payloads: [VaultEntryDragPayload], destinationFolderID: UUID?) -> Bool {
        let entryIDs = Set(payloads.flatMap(\.entryIDs))
        guard !entryIDs.isEmpty else { return false }
        dropEntries(entryIDs, destinationFolderID)
        return true
    }

    @ViewBuilder
    private func folderManagementMenu(_ folder: VaultFolder) -> some View {
        if folder.parentID == nil,
           folder.name.caseInsensitiveCompare("Input") == .orderedSame {
            Button { organizeInput(folder) } label: {
                Label("Organize by Source", systemImage: "folder.badge.gearshape")
            }
            Divider()
        }
        Button { editFolder(folder) } label: {
            Label("Edit Folder", systemImage: "folder.badge.gearshape")
        }
        Menu("Change Icon") {
            ForEach(VaultFolder.iconChoices, id: \.self) { icon in
                Button { changeIcon(folder, icon) } label: {
                    Label(iconLabel(icon), systemImage: icon)
                }
            }
        }
        Menu("Move Folder") {
            Button { moveFolder(folder, nil) } label: {
                Label("Storage Home", systemImage: "house")
            }
            if let parentID = folder.parentID,
               let parent = allFolders.first(where: { $0.id == parentID }) {
                Button { moveFolder(folder, parent.parentID) } label: {
                    Label("Move to Parent Directory", systemImage: "arrow.up.to.line")
                }
            }
            Divider()
            ForEach(orderedMoveDestinations(for: folder)) { destination in
                Button { moveFolder(folder, destination.id) } label: {
                    Label(destination.name, systemImage: destination.displayIconName)
                }
            }
        }
        .menuOrder(.fixed)
        Divider()
        Button(role: .destructive) { deleteFolder(folder) } label: {
            Label("Delete Folder", systemImage: "trash")
        }
    }

    @ViewBuilder
    private func pill(_ title: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        if selected {
            Button(action: action) { pillLabel(title, icon: icon) }
                .buttonStyle(.glassProminent)
        } else {
            Button(action: action) { pillLabel(title, icon: icon) }
                .buttonStyle(.glass)
        }
    }

    private func pillLabel(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .vaultCompactPillLabel()
    }

    private func iconLabel(_ icon: String) -> String {
        icon
            .replacingOccurrences(of: ".fill", with: "")
            .replacingOccurrences(of: ".", with: " ")
            .capitalized
    }
}

private struct ImagePreviewRequest: Identifiable {
    let id = UUID()
    let initialID: UUID
    let entries: [VaultEntry]
}

private struct VideoPreviewRequest: Identifiable {
    let id = UUID()
    let entry: VaultEntry
    let url: URL
}

private struct FullScreenVideoViewer: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: VaultViewModel
    let request: VideoPreviewRequest
    @State private var player: AVPlayer

    private var isHidden: Bool { model.entryIsInHiddenFolder(request.entry) }

    init(model: VaultViewModel, request: VideoPreviewRequest) {
        self.model = model
        self.request = request
        let player = AVPlayer(url: request.url)
        player.allowsExternalPlayback = true
        player.audiovisualBackgroundPlaybackPolicy = model.entryIsInHiddenFolder(request.entry) ? .pauses : .continuesIfPossible
        _player = State(initialValue: player)
    }

    var body: some View {
        NativePlayerController(player: player, videoGravity: .resizeAspect)
            .background(Color.black)
            .ignoresSafeArea()
            .contextMenu {
                VideoCompressionMenu(entry: request.entry) { choice in
                    player.pause()
                    dismiss()
                    Task { await model.recompressVideos(ids: [request.entry.id], choice: choice) }
                }
            }
            .statusBarHidden(true)
            .onAppear {
                MediaPlaybackAudioSession.prepare(player)
                player.play()
            }
            .onChange(of: scenePhase) { _, phase in
                if (phase == .inactive || phase == .background) && isHidden { player.pause() }
            }
            .onDisappear { player.pause() }
            .modifier(ViewerSwipeToDismiss())
    }
}

struct ViewerSwipeToDismiss: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    @State private var verticalOffset: CGFloat = 0
    @State private var isDismissing = false

    func body(content: Content) -> some View {
        content
            .offset(y: verticalOffset)
            .simultaneousGesture(
                DragGesture(minimumDistance: 16, coordinateSpace: .local)
                    .onChanged { value in
                        guard !isDismissing,
                              value.translation.height > 0,
                              abs(value.translation.height) > abs(value.translation.width) else { return }
                        verticalOffset = value.translation.height
                    }
                    .onEnded { value in
                        guard !isDismissing else { return }
                        let isDownward = value.translation.height > 0
                            && abs(value.translation.height) > abs(value.translation.width)
                        let shouldDismiss = isDownward
                            && (value.translation.height > 120 || value.predictedEndTranslation.height > 220)

                        if shouldDismiss {
                            isDismissing = true
                            dismiss()
                        } else {
                            withAnimation(.snappy) { verticalOffset = 0 }
                        }
                    }
            )
    }
}

struct NativePlayerController: UIViewControllerRepresentable {
    let player: AVPlayer
    let videoGravity: AVLayerVideoGravity

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = true
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.updatesNowPlayingInfoCenter = true
        controller.videoGravity = videoGravity
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        controller.player = player
        controller.videoGravity = videoGravity
    }
}

private struct ImageViewer: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let request: ImagePreviewRequest
    @State private var selectedID: UUID
    @State private var entries: [VaultEntry]
    @State private var showDetails = false
    @State private var shareItem: ViewerShareItem?

    init(model: VaultViewModel, request: ImagePreviewRequest) {
        self.model = model
        self.request = request
        _selectedID = State(initialValue: request.initialID)
        _entries = State(initialValue: request.entries)
    }

    private var selectedEntry: VaultEntry? {
        entries.first { $0.id == selectedID }
    }

    var body: some View {
        NavigationStack {
            TabView(selection: $selectedID) {
                ForEach(entries) { entry in
                    PagedMedia(model: model, entry: entry)
                        .tag(entry.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(selectedEntry?.originalName ?? "Media")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "chevron.down") }
                        .accessibilityLabel("Close Viewer")
                }
                ToolbarItem(placement: .bottomBar) {
                    Button(role: .destructive) { moveCurrentToTrash() } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("Move to Trash")
                }
                ToolbarItem(placement: .bottomBar) { Spacer() }
                ToolbarItem(placement: .bottomBar) {
                    ViewerPageIndicator(index: currentIndex, count: entries.count)
                }
                ToolbarItem(placement: .bottomBar) { Spacer() }
                ToolbarItem(placement: .bottomBar) {
                    Menu {
                        Button { toggleCurrentFavorite() } label: {
                            Label(selectedEntry?.favorite == true ? "Remove from Favorites" : "Add to Favorites", systemImage: selectedEntry?.favorite == true ? "star.slash" : "star")
                        }
                        Button { prepareShare() } label: { Label("Share", systemImage: "square.and.arrow.up") }
                        Button { showDetails = true } label: { Label("Details", systemImage: "info.circle") }
                        Menu("Move to Folder", systemImage: "folder") {
                            ForEach(model.currentFolders) { folder in
                                Button(folder.name) { moveCurrent(to: folder.id) }
                            }
                            Button("Storage Home") { moveCurrent(to: nil) }
                        }
                        Button { downloadCurrent() } label: { Label("Download Original", systemImage: "icloud.and.arrow.down") }
                    } label: { Image(systemName: "ellipsis") }
                        .accessibilityLabel("Viewer Options")
                }
            }
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .bottomBar)
        }
        .preferredColorScheme(.dark)
        .modifier(ViewerSwipeToDismiss())
        .sheet(isPresented: $showDetails) {
            if let entry = selectedEntry { MediaDetailsView(model: model, entry: entry) }
        }
        .sheet(item: $shareItem) { ActivityShareSheet(url: $0.url) }
    }

    private var currentIndex: Int {
        entries.firstIndex(where: { $0.id == selectedID }) ?? 0
    }

    private func moveCurrentToTrash() {
        guard let entry = selectedEntry, let index = entries.firstIndex(of: entry) else { return }
        model.moveToTrash(ids: [entry.id])
        withAnimation(.snappy) {
            entries.remove(at: index)
            if entries.isEmpty { dismiss() }
            else { selectedID = entries[min(index, entries.count - 1)].id }
        }
    }

    private func prepareShare() {
        guard let entry = selectedEntry else { return }
        Task { if let url = await model.previewURL(for: entry) { shareItem = ViewerShareItem(url: url) } }
    }

    private func toggleCurrentFavorite() {
        guard let entry = selectedEntry, let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        let favorite = !entry.favorite
        model.setFavorite(favorite, for: entry)
        entries[index].isFavorite = favorite
    }

    private func downloadCurrent() {
        guard let entry = selectedEntry else { return }
        Task {
            if await model.previewURL(for: entry) != nil { model.statusMessage = "Original available offline." }
        }
    }

    private func moveCurrent(to folderID: UUID?) {
        guard let entry = selectedEntry else { return }
        model.move(entry, to: folderID)
    }
}

private struct BunkrAlbumViewer: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let request: BunkrViewerRequest
    @State private var album: BunkrAlbum?
    @State private var isLoading = true
    @State private var didFailToLoad = false
    @State private var downloadingIDs: Set<String> = []
    @State private var downloadedIDs: Set<String> = []
    @State private var thumbnails: [String: UIImage] = [:]
    @State private var isLoadingNextPage = false
    @State private var didFailToLoadNextPage = false
    @State private var isDownloadingAll = false
    @State private var allDownloadCompleted = 0
    @State private var allDownloadTotal = 0

    private let columns = [GridItem(.adaptive(minimum: 148), spacing: 12)]

    private var destinationName: String {
        request.entry.folderID.flatMap { model.folder(withID: $0)?.name } ?? "Storage"
    }

    private var savedItemIDs: Set<String> {
        guard let album else { return [] }
        return BunkrAlbumSavedItemMatcher.savedItemIDs(
            items: album.items,
            entries: model.manifest.entries,
            linkFolderID: request.entry.folderID
        )
    }

    private var availableItems: [BunkrAlbumItem] {
        guard let album else { return [] }
        return album.items.filter { !savedItemIDs.contains($0.id) }
    }

    private var alreadySavedItems: [BunkrAlbumItem] {
        guard let album else { return [] }
        return album.items.filter { savedItemIDs.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    VStack(spacing: 14) {
                        ProgressView()
                        Text("Reading Bunkr list…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if album != nil {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if !availableItems.isEmpty {
                                BunkrAlbumSectionHeader(title: "Available media", count: availableItems.count)
                                LazyVGrid(columns: columns, spacing: 14) {
                                    ForEach(availableItems) { item in
                                        itemCard(item, isAlreadySaved: false)
                                    }
                                }
                            }

                            if !alreadySavedItems.isEmpty {
                                BunkrAlbumSectionHeader(title: "Already saved", count: alreadySavedItems.count)
                                LazyVGrid(columns: columns, spacing: 14) {
                                    ForEach(alreadySavedItems) { item in
                                        itemCard(item, isAlreadySaved: true)
                                    }
                                }
                            }

                            if availableItems.isEmpty && alreadySavedItems.isEmpty {
                                Text("No media items found.")
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 40)
                            }

                            if isLoadingNextPage {
                                ProgressView("Loading more media…")
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 18)
                            } else if didFailToLoadNextPage {
                                Button("Try loading more") {
                                    loadNextPage()
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 18)
                            }
                        }
                        .padding(14)
                    }
                } else if didFailToLoad {
                    ContentUnavailableView {
                        Label("Bunkr Unavailable", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text("The album list could not be read. The saved link is still safe in " + destinationName + ".")
                    } actions: {
                        Button("Try Again") {
                            Task { await loadAlbum() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle(album?.title ?? "Bunkr")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.down")
                    }
                    .accessibilityLabel("Close Bunkr Viewer")
                }
                if let album {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            downloadAll()
                        } label: {
                            Image(systemName: isDownloadingAll ? "arrow.down.circle.fill" : "square.and.arrow.down.on.square")
                        }
                        .disabled(isDownloadingAll || isLoadingNextPage)
                        .accessibilityLabel("Download all Bunkr media to \(destinationName)")
                        .accessibilityValue(isDownloadingAll ? "Downloading" : "\(album.items.count) items listed")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Text("\(album.items.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("\(album.items.count) media items")
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 6) {
                    if isDownloadingAll, allDownloadTotal > 0 {
                        ProgressView(
                            "Saving \(allDownloadCompleted) of \(allDownloadTotal) to \(destinationName)",
                            value: Double(allDownloadCompleted),
                            total: Double(allDownloadTotal)
                        )
                        .font(.caption)
                    } else {
                        Text("Tap media to save it into \(destinationName). Already saved items stay below.")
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
        }
        .preferredColorScheme(.dark)
        // Album scrolling must never be interpreted as a sheet dismissal.
        // Keep the explicit Close button as the reliable way out of a large
        // Bunkr album, especially when a fast downward fling has a large
        // predicted end translation.
        .interactiveDismissDisabled()
        .task { await loadAlbum() }
    }

    private func loadAlbum() async {
        guard album == nil, !Task.isCancelled else { return }
        isLoading = true
        didFailToLoad = false
        let loaded = await BunkrDownloaderService.fetchAlbum(for: request.sourceURL)
        guard !Task.isCancelled else { return }
        album = loaded
        isLoading = false
        didFailToLoad = loaded == nil
    }

    private func loadThumbnail(for item: BunkrAlbumItem) async {
        guard thumbnails[item.id] == nil,
              !Task.isCancelled else { return }
        guard let data = await BunkrDownloaderService.fetchThumbnailData(
            for: item,
            sourceURL: request.sourceURL
        ),
        let thumbnailJPEG = await Task.detached(priority: .utility, operation: {
            VaultImageLoader.thumbnailJPEGData(from: data)
        }).value,
        let image = UIImage(data: thumbnailJPEG),
        !Task.isCancelled else { return }
        thumbnails[item.id] = image
    }

    @ViewBuilder
    private func itemCard(_ item: BunkrAlbumItem, isAlreadySaved: Bool) -> some View {
        BunkrAlbumItemCard(
            item: item,
            thumbnail: thumbnails[item.id],
            isDownloading: downloadingIDs.contains(item.id),
            isDownloaded: isAlreadySaved || downloadedIDs.contains(item.id)
        ) {
            download(item)
        }
        .task(id: item.id) {
            await loadThumbnail(for: item)
        }
        .onAppear {
            loadNextPageIfNeeded(after: item)
        }
        .onDisappear {
            // A large album should retain only thumbnails near the viewport.
            // They are cheap to recreate and must not accumulate as the user
            // scrolls through thousands of items.
            thumbnails[item.id] = nil
        }
    }

    private func loadNextPageIfNeeded(after item: BunkrAlbumItem) {
        guard !isDownloadingAll,
              let album,
              item.id == album.items.last?.id,
              album.nextPageURL != nil else { return }
        loadNextPage()
    }

    private func loadNextPage() {
        guard !isDownloadingAll,
              !isLoadingNextPage,
              let album,
              let nextPageURL = album.nextPageURL else { return }
        isLoadingNextPage = true
        didFailToLoadNextPage = false
        Task {
            let page = await BunkrDownloaderService.fetchAlbumPage(
                for: nextPageURL,
                sourceURL: request.sourceURL
            )
            guard !Task.isCancelled else { return }
            guard let page else {
                isLoadingNextPage = false
                didFailToLoadNextPage = true
                return
            }

            var existingIDs = Set(album.items.map(\.id))
            let newItems = page.items.filter { existingIDs.insert($0.id).inserted }
            self.album = BunkrAlbum(
                sourceURL: album.sourceURL,
                title: album.title,
                items: album.items + newItems,
                nextPageURL: page.nextPageURL
            )
            isLoadingNextPage = false
        }
    }

    private func download(_ item: BunkrAlbumItem) {
        guard !isDownloadingAll,
              downloadingIDs.insert(item.id).inserted,
              !downloadedIDs.contains(item.id) else { return }
        Task {
            let success = await model.downloadBunkrAlbumItem(item, for: request.entry)
            if success { downloadedIDs.insert(item.id) }
            downloadingIDs.remove(item.id)
        }
    }

    private func downloadAll() {
        guard !isDownloadingAll, !isLoadingNextPage, album != nil else { return }
        isDownloadingAll = true
        isLoadingNextPage = false
        didFailToLoadNextPage = false
        allDownloadCompleted = 0
        allDownloadTotal = 0

        Task {
            guard let items = await loadAllPagesForDownload() else {
                isDownloadingAll = false
                didFailToLoadNextPage = true
                model.errorMessage = "Couldn’t load the entire Bunkr album."
                return
            }

            let savedIDs = BunkrAlbumSavedItemMatcher.savedItemIDs(
                items: items,
                entries: model.manifest.entries,
                linkFolderID: request.entry.folderID
            )
            let pending = items.filter {
                !savedIDs.contains($0.id) && !downloadedIDs.contains($0.id)
            }
            allDownloadTotal = pending.count

            if pending.isEmpty {
                isDownloadingAll = false
                model.statusMessage = "Everything in this Bunkr album is already saved."
                return
            }

            var failures = 0
            for item in pending {
                guard !Task.isCancelled else { break }
                downloadingIDs.insert(item.id)
                let success = await model.downloadBunkrAlbumItem(item, for: request.entry)
                downloadingIDs.remove(item.id)
                if success {
                    downloadedIDs.insert(item.id)
                } else {
                    failures += 1
                }
                allDownloadCompleted += 1
            }

            isDownloadingAll = false
            if failures == 0 {
                model.statusMessage = "Saved all \(pending.count) Bunkr files to \(destinationName)."
            } else {
                model.errorMessage = "Saved \(pending.count - failures) of \(pending.count) Bunkr files."
            }
        }
    }

    private func loadAllPagesForDownload() async -> [BunkrAlbumItem]? {
        guard var currentAlbum = album else { return nil }

        while let nextPageURL = currentAlbum.nextPageURL {
            guard !Task.isCancelled else { return nil }
            isLoadingNextPage = true
            guard let page = await BunkrDownloaderService.fetchAlbumPage(
                for: nextPageURL,
                sourceURL: request.sourceURL
            ) else {
                isLoadingNextPage = false
                return nil
            }

            var existingIDs = Set(currentAlbum.items.map(\.id))
            let newItems = page.items.filter { existingIDs.insert($0.id).inserted }
            currentAlbum = BunkrAlbum(
                sourceURL: currentAlbum.sourceURL,
                title: currentAlbum.title,
                items: currentAlbum.items + newItems,
                nextPageURL: page.nextPageURL
            )
            album = currentAlbum
        }

        isLoadingNextPage = false
        return currentAlbum.items
    }
}

private struct BunkrAlbumSectionHeader: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.headline)
            Text("\(count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.top, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(count) items")
    }
}

private struct BunkrAlbumItemCard: View {
    let item: BunkrAlbumItem
    let thumbnail: UIImage?
    let isDownloading: Bool
    let isDownloaded: Bool
    let download: () -> Void

    var body: some View {
        Button(action: download) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14)
                        .fill(Color(.secondarySystemFill))
                    if let thumbnail {
                        BunkrThumbnailView(image: thumbnail)
                    } else {
                        Image(systemName: item.isVideo ? "video.fill" : "photo.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(.secondary)
                    }
                    if isDownloading {
                        ProgressView()
                            .tint(.white)
                            .padding(10)
                            .background(.black.opacity(0.6), in: Circle())
                    } else if isDownloaded {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title)
                            .foregroundStyle(.white, .green)
                            .padding(8)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    } else {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white)
                            .padding(8)
                            .background(.black.opacity(0.45), in: Circle())
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                            .padding(7)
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
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .disabled(isDownloading || isDownloaded)
        .accessibilityLabel(item.name)
        .accessibilityHint(isDownloaded ? "Already saved" : "Downloads this media into the link's folder")
    }
}

private struct BunkrThumbnailView: View {
    let image: UIImage

    var body: some View {
        GeometryReader { proxy in
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
        }
        .clipped()
    }
}

private struct ViewerShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct InAppSafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.dismissButtonStyle = .close
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct MediaDetailsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let entry: VaultEntry
    @State private var isEditing = false
    @State private var tagsText: String
    @State private var notes: String

    init(model: VaultViewModel, entry: VaultEntry) {
        self.model = model
        self.entry = entry
        _tagsText = State(initialValue: (entry.tags ?? []).joined(separator: ", "))
        _notes = State(initialValue: entry.userNotes ?? "")
    }

    var body: some View {
        NavigationStack {
            List {
                LabeledContent("Name", value: entry.originalName)
                LabeledContent("Type", value: entry.contentType.localizedDescription ?? entry.kind.rawValue.capitalized)
                LabeledContent("Size", value: entry.displaySize)
                LabeledContent("Added") { Text(entry.importedAt, style: .date) }
                if let capturedAt = entry.capturedAt {
                    LabeledContent("Captured") { Text(capturedAt, style: .date) }
                }
                if let sourceApplication = entry.sourceApplication {
                    LabeledContent("Source App", value: sourceApplication)
                }
                if let source = entry.sourceURL, let url = URL(string: source) {
                    LabeledContent("Source") {
                        Link(url.host ?? source, destination: url)
                            .lineLimit(1)
                    }
                }
                LabeledContent("Text Search", value: entry.ocrVersion == VaultOCRService.currentVersion ? "Indexed on device" : "Not indexed")
                LabeledContent("Protection", value: "Encrypted")
                LabeledContent("Cloud", value: "iCloud Drive")
                Section("Private Metadata") {
                    if isEditing {
                        TextField("Tags separated by commas", text: $tagsText, axis: .vertical)
                        TextEditor(text: $notes)
                            .frame(minHeight: 110)
                            .overlay(alignment: .topLeading) {
                                if notes.isEmpty {
                                    Text("Notes")
                                        .foregroundStyle(.tertiary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 8)
                                        .allowsHitTesting(false)
                                }
                            }
                    } else {
                        LabeledContent("Tags", value: entry.tags?.joined(separator: ", ") ?? "None")
                        if let notes = entry.userNotes, !notes.isEmpty {
                            Text(notes)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if isEditing { Button("Cancel") { isEditing = false } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isEditing {
                        Button("Save") {
                            model.updateEntryMetadata(
                                entryID: entry.id,
                                tags: tagsText.split(separator: ",").map(String.init),
                                notes: notes
                            )
                            dismiss()
                        }
                    } else {
                        Menu {
                            Button("Edit Metadata") { isEditing = true }
                            Button("Done") { dismiss() }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct MangaFolderDetailsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let folder: VaultFolder

    private var chapters: [VaultEntry] { model.entries(inFolderID: folder.id).filter { $0.kind == .comic } }
    private var totalSize: Int64 { chapters.reduce(0) { $0 + $1.plainByteCount } }
    private var pages: Int { chapters.reduce(0) { $0 + ($1.pageCount ?? 0) } }
    private var pagesRead: Int { chapters.reduce(0) { $0 + min($1.pageCount ?? 0, ($1.lastPageIndex.map { $0 + 1 }) ?? 0) } }

    var body: some View {
        NavigationStack {
            List {
                LabeledContent("Name", value: folder.name)
                LabeledContent("Type", value: "Manga Series")
                LabeledContent("Chapters", value: chapters.count.formatted())
                LabeledContent("Pages", value: pages.formatted())
                LabeledContent("Progress", value: pages == 0 ? "Not started" : "\(Int((Double(pagesRead) / Double(pages) * 100).rounded()))% read")
                LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file))
                LabeledContent("Added") { Text(folder.createdAt, style: .date) }
                LabeledContent("Protection", value: "Encrypted")
                LabeledContent("Cloud", value: "iCloud Drive")
                LabeledContent("Smart Names", value: folder.usesAutomaticNaming ? "On-device enabled" : "Off")
                Button { model.setFavorite(!folder.favorite, for: folder) } label: {
                    Label(folder.favorite ? "Remove from Favorites" : "Add to Favorites", systemImage: folder.favorite ? "star.slash" : "star")
                }
            }
            .navigationTitle("Manga Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct ExistingLargeMediaReview: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    @State private var selected = Set<UUID>()
    @State private var quality = MediaCompressionChoice.fullHD

    var body: some View {
        NavigationStack {
            List(selection: $selected) {
                if model.compressibleVideoEntries.isEmpty {
                    ContentUnavailableView("No Videos to Compress", systemImage: "checkmark.circle", description: Text("There are no videos available in this view for a compression pass."))
                } else {
                    Section {
                        Picker("Compression", selection: $quality) {
                            Text("1080p").tag(MediaCompressionChoice.fullHD)
                            Text("720p").tag(MediaCompressionChoice.HD)
                        }
                        .pickerStyle(.segmented)
                        Button(selected.count == model.compressibleVideoEntries.count ? "Deselect All" : "Select All") {
                            selected = selected.count == model.compressibleVideoEntries.count ? [] : Set(model.compressibleVideoEntries.map(\.id))
                        }
                    } footer: {
                        Text("Cloud-only videos download when compression starts. Progress appears in Activity. Original encrypted blobs are removed only after their replacements are safely encrypted and saved.")
                    }
                    Section("Videos") {
                        ForEach(model.compressibleVideoEntries) { entry in
                            HStack {
                                Image(systemName: "video.fill").foregroundStyle(.secondary)
                                VStack(alignment: .leading) {
                                    Text(entry.originalName).lineLimit(2)
                                    Text(entry.displaySize).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .tag(entry.id)
                        }
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Compress Existing Videos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Compress") {
                        let ids = selected
                        dismiss()
                        Task { await model.recompressVideos(ids: ids, choice: quality) }
                    }
                    .disabled(selected.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            if selected.isEmpty { selected = Set(model.compressibleVideoEntries.map(\.id)) }
        }
    }
}

private struct MangaLibraryReadingManager: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let folders: [VaultFolder]
    @State private var selection = Set<UUID>()

    var body: some View {
        NavigationStack {
            List(selection: $selection) {
                Section("Manga") {
                    ForEach(folders) { folder in
                        let chapters = model.manifest.entries.filter { $0.folderID == folder.id && $0.kind == .comic && $0.deletedAt == nil }
                        let total = chapters.reduce(0) { $0 + ($1.pageCount ?? 0) }
                        let read = chapters.reduce(0) { $0 + min($1.pageCount ?? 0, ($1.lastPageIndex.map { $0 + 1 }) ?? 0) }
                        HStack {
                            Image(systemName: folder.displayIconName).frame(width: 28).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(folder.name)
                                Text(total == 0 ? "Not started" : "\(Int((Double(read) / Double(total) * 100).rounded()))% read")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .tag(folder.id)
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Reading Status")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Mark Selected Read", systemImage: "checkmark.circle.fill") { setSelected(read: true) }
                        Button("Mark Selected Unread", systemImage: "circle") { setSelected(read: false) }
                        Divider()
                        Button("Mark All Read", systemImage: "checkmark.circle.fill") { setAll(read: true) }
                        Button("Mark All Unread", systemImage: "circle.dashed") { setAll(read: false) }
                    } label: { Label("Reading Actions", systemImage: "ellipsis.circle") }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func setSelected(read: Bool) {
        let folderIDs = selection
        let entryIDs = Set(model.manifest.entries.filter { $0.folderID.map(folderIDs.contains) == true && $0.kind == .comic }.map(\.id))
        Task { await model.setComicReadState(entryIDs: entryIDs, read: read) }
        selection.removeAll()
    }
    private func setAll(read: Bool) {
        let folderIDs = Set(folders.map(\.id))
        let entryIDs = Set(model.manifest.entries.filter { $0.folderID.map(folderIDs.contains) == true && $0.kind == .comic }.map(\.id))
        Task { await model.setComicReadState(entryIDs: entryIDs, read: read) }
    }
}

struct ViewerPageIndicator: View {
    let index: Int
    let count: Int

    var body: some View {
        if count <= 7 {
            HStack(spacing: 5) {
                ForEach(0..<count, id: \.self) { item in
                    Circle()
                        .fill(item == index ? Color.white : Color.white.opacity(0.35))
                        .frame(width: item == index ? 7 : 5, height: item == index ? 7 : 5)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("ViewerPageIndicator")
            .accessibilityLabel("Item \(index + 1) of \(count)")
        } else {
            Text("\(index + 1) of \(count)")
                .font(.caption.monospacedDigit())
        }
    }
}

private struct PagedMedia: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: VaultViewModel
    let entry: VaultEntry
    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var resumePlaybackWhenActive = false

    var body: some View {
        GeometryReader { proxy in
            Group {
                if entry.kind == .video, let player {
                    VideoPlayer(player: player)
                } else if let image {
                    ZoomableImage(image: image)
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .task(id: entry.id) {
            guard image == nil, player == nil,
                  let url = await model.previewURL(for: entry) else { return }
            if entry.kind == .video {
                let videoPlayer = AVPlayer(url: url)
                MediaPlaybackAudioSession.prepare(videoPlayer)
                player = videoPlayer
            }
            else { image = UIImage(contentsOfFile: url.path) }
        }
        .onDisappear { player?.pause() }
        .onChange(of: scenePhase) { _, phase in
            guard let player else { return }
            switch phase {
            case .inactive, .background:
                if player.timeControlStatus == .playing { resumePlaybackWhenActive = true }
                player.pause()
            case .active:
                if resumePlaybackWhenActive {
                    player.play()
                    resumePlaybackWhenActive = false
                }
            @unknown default:
                break
            }
        }
    }
}

struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 5
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never

        let imageView = context.coordinator.imageView
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor)
        ])

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        context.coordinator.scrollView = scrollView
        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        if context.coordinator.imageView.image !== image {
            context.coordinator.imageView.image = image
            scrollView.setZoomScale(1, animated: false)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        let imageView = UIImageView()
        weak var scrollView: UIScrollView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc func doubleTapped(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView else { return }
            if scrollView.zoomScale > 1 {
                scrollView.setZoomScale(1, animated: true)
            } else {
                let point = recognizer.location(in: imageView)
                let scale: CGFloat = 2.5
                let size = CGSize(width: scrollView.bounds.width / scale, height: scrollView.bounds.height / scale)
                scrollView.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
            }
        }
    }
}

private struct MangaShelfRow: View {
    let model: VaultViewModel
    let folder: VaultFolder
    let open: () -> Void
    @State private var cover: UIImage?

    private var chapters: [VaultEntry] {
        model.entries(inFolderID: folder.id).filter { $0.kind == .comic }
    }
    private var percent: Int {
        let total = chapters.compactMap(\.pageCount).reduce(0, +)
        guard total > 0 else { return 0 }
        let read = chapters.reduce(0) { $0 + min($1.pageCount ?? 0, ($1.lastPageIndex.map { $0 + 1 }) ?? 0) }
        return min(100, Int((Double(read) / Double(total) * 100).rounded()))
    }
    private var totalSize: String {
        ByteCountFormatter.string(fromByteCount: chapters.reduce(0) { $0 + $1.plainByteCount }, countStyle: .file)
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemFill))
                    if let cover { Image(uiImage: cover).resizable().scaledToFill() }
                    else { Image(systemName: "books.vertical.fill").font(.title2).foregroundStyle(.secondary) }
                }
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 5) {
                    Text(folder.name).font(.headline).foregroundStyle(.primary)
                    Text("\(chapters.count) chapter\(chapters.count == 1 ? "" : "s") • \(totalSize) • \(percent)% read")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(1)
                    ProgressView(value: Double(percent), total: 100)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: "\(folder.id.uuidString)-\(chapters.map { $0.thumbnailBlobName ?? "missing" }.joined(separator: "|"))", priority: .userInitiated) {
            if let custom = await model.folderCoverURL(for: folder) {
                cover = UIImage(contentsOfFile: custom.path)
                return
            }
            guard let first = chapters.sorted(by: {
                ($0.bookChapter ?? $0.bookVolume ?? .greatestFiniteMagnitude) < ($1.bookChapter ?? $1.bookVolume ?? .greatestFiniteMagnitude)
            }).first,
            let url = await model.thumbnailURL(for: first) else { return }
            cover = UIImage(contentsOfFile: url.path)
        }
    }
}

private enum StorageGridMetrics {
    static let spacing: CGFloat = 12
    static let horizontalInset: CGFloat = 12
    static let cardHeight: CGFloat = 188
    static let metadataHeight: CGFloat = 54

    static func cardWidth(containerWidth: CGFloat, minimumWidth: CGFloat) -> CGFloat {
        let contentWidth = max(minimumWidth, containerWidth - (horizontalInset * 2))
        let columnCount = max(1, Int((contentWidth + spacing) / (minimumWidth + spacing)))
        return (contentWidth - (CGFloat(columnCount - 1) * spacing)) / CGFloat(columnCount)
    }
}

extension Array where Element == VaultFolder {
    /// Applies the user's drag-to-reorder ordering. Folders without an explicit
    /// `sortIndex` (never reordered, or created afterwards) sort last and keep
    /// the previous alphabetical ordering among themselves.
    func sortedByUserOrder() -> [VaultFolder] {
        sorted { lhs, rhs in
            switch (lhs.sortIndex, rhs.sortIndex) {
            case let (left?, right?):
                if left != right { return left < right }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case (nil, _?):
                return false
            case (_?, nil):
                return true
            case (nil, nil):
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
    }
}

/// Drag-to-reorder list for the folder pill row, presented by pressing and
/// holding the "All" pill.
private struct FolderOrderSheet: View {
    @Environment(\.dismiss) private var dismiss
    /// Only the folders currently visible to the user, already in display order.
    let folders: [VaultFolder]
    let showingHiddenFolders: Bool
    let commit: ([UUID]) -> Void
    @State private var ordered: [VaultFolder] = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(ordered) { folder in
                        Label(folder.name, systemImage: folder.displayIconName)
                            .font(.body)
                    }
                    .onMove { source, destination in
                        ordered.move(fromOffsets: source, toOffset: destination)
                    }
                } footer: {
                    Text(showingHiddenFolders
                         ? "Drag to reorder. Hidden folders are included because Show Hidden Folders is on."
                         : "Drag to reorder. Hidden folders aren’t shown and keep their current position.")
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Reorder Folders")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        commit(ordered.map(\.id))
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear { if ordered.isEmpty { ordered = folders } }
    }
}

private struct MangaShelfGridCell: View {
    let model: VaultViewModel
    let folder: VaultFolder
    let open: () -> Void
    @State private var cover: UIImage?

    private var chapters: [VaultEntry] { model.entries(inFolderID: folder.id).filter { $0.kind == .comic } }
    private var percent: Int {
        let total = chapters.compactMap(\.pageCount).reduce(0, +)
        guard total > 0 else { return 0 }
        let read = chapters.reduce(0) { $0 + min($1.pageCount ?? 0, ($1.lastPageIndex.map { $0 + 1 }) ?? 0) }
        return min(100, Int((Double(read) / Double(total) * 100).rounded()))
    }
    private var totalSize: String {
        ByteCountFormatter.string(fromByteCount: chapters.reduce(0) { $0 + $1.plainByteCount }, countStyle: .file)
    }

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    Rectangle()
                        .fill(Color(.secondarySystemFill))
                        .overlay {
                            if let cover {
                                Image(uiImage: cover)
                                    .resizable()
                                    .scaledToFill()
                                    .clipped()
                            } else {
                                Image(systemName: "books.vertical.fill")
                                    .font(.title2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    Text("\(percent)%")
                        .font(.caption2.bold()).monospacedDigit().foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .glassEffect(.regular, in: .capsule)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(7)
                }
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 2) {
                    Text(folder.name).font(.caption.weight(.semibold)).lineLimit(1).foregroundStyle(.primary)
                    Text("\(chapters.count) ch • \(totalSize)")
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                    .frame(maxWidth: .infinity, minHeight: StorageGridMetrics.metadataHeight, maxHeight: StorageGridMetrics.metadataHeight, alignment: .topLeading)
                    .clipped()
            }
            .padding(8)
            .frame(maxWidth: .infinity, minHeight: StorageGridMetrics.cardHeight, maxHeight: StorageGridMetrics.cardHeight, alignment: .topLeading)
            .background { Color.clear.glassEffect(.regular, in: .rect(cornerRadius: 18)) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: "\(folder.id.uuidString)-\(chapters.map { $0.thumbnailBlobName ?? "missing" }.joined(separator: "|"))", priority: .userInitiated) {
            if let custom = await model.folderCoverURL(for: folder) { cover = UIImage(contentsOfFile: custom.path); return }
            guard let first = chapters.sorted(by: { ($0.bookChapter ?? .greatestFiniteMagnitude) < ($1.bookChapter ?? .greatestFiniteMagnitude) }).first,
                  let url = await model.thumbnailURL(for: first) else { return }
            cover = UIImage(contentsOfFile: url.path)
        }
    }
}

private struct MangaMetadataEditor: View {
    @Environment(\.dismiss) private var dismiss
    let folder: VaultFolder
    let save: (String, Data?, UTType?) async -> Void
    @State private var name: String
    @State private var coverItem: PhotosPickerItem?
    @State private var isSaving = false

    init(folder: VaultFolder, save: @escaping (String, Data?, UTType?) async -> Void) {
        self.folder = folder
        self.save = save
        _name = State(initialValue: folder.name)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Series") { TextField("Title", text: $name) }
                Section("Artwork") {
                    PhotosPicker(selection: $coverItem, matching: .images) {
                        Label("Choose Cover Photo", systemImage: "photo.badge.plus")
                    }
                    if coverItem != nil { Label("Cover selected", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Manga Metadata")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        isSaving = true
                        Task {
                            let data = try? await coverItem?.loadTransferable(type: Data.self)
                            let type = coverItem?.supportedContentTypes.first
                            await save(name, data, type)
                            dismiss()
                        }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving)
                }
            }
        }
    }
}

private struct VaultGridCell: View {
    @Environment(\.displayScale) private var displayScale
    let model: VaultViewModel
    @ObservedObject var syncState: VaultEntrySyncState
    let entry: VaultEntry
    let isSelected: Bool
    let isSelecting: Bool
    let open: () -> Void
    @State private var thumbnail: UIImage?
    @State private var isCloudOnly = false
    private var isReadingItem: Bool { entry.kind == .comic || entry.kind == .ebook || entry.contentType.conforms(to: .pdf) }
    private var readCount: Int { (entry.lastPageIndex.map { $0 + 1 }) ?? 0 }
    private var readPercent: Int? {
        guard isReadingItem, let total = entry.pageCount, total > 0 else { return nil }
        return min(100, Int((Double(readCount) / Double(total) * 100).rounded()))
    }
    private var readingProgressLabel: String {
        if let total = entry.pageCount, total > 0 { return "\(readCount) of \(total) pages" }
        if readCount > 0 { return "Last read page \(readCount)" }
        return "Not started"
    }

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
                                Image(systemName: entry.displaySystemImage)
                                    .font(.system(size: 30))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    if let percent = readPercent, !isSelecting {
                        Text("\(percent)%")
                            .font(.caption2.bold()).monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .glassEffect(.regular, in: .capsule)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                            .padding(7)
                    }
                    if isSelecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title2).symbolRenderingMode(.palette)
                            .foregroundStyle(.white, isSelected ? Color.accentColor : Color.black.opacity(0.35))
                            .frame(width: 44, height: 44)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    }
                    if isCloudOnly && !isSelecting {
                        Image(systemName: "icloud.and.arrow.down").font(.caption.bold()).foregroundStyle(.white)
                            .padding(7).background(.black.opacity(0.5), in: Circle())
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(7)
                    }
                    if syncState.syncingEntryIDs.contains(entry.id) && !isSelecting {
                        ProgressView().tint(.white).padding(8).background(.black.opacity(0.55), in: Circle())
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing).padding(7)
                            .accessibilityLabel("Syncing to iCloud")
                    }
                    if entry.kind == .link, entry.linkResolvedVideoURL != nil, !isSelecting {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title2).foregroundStyle(.white)
                            .padding(7).background(.black.opacity(0.5), in: Circle())
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).padding(7)
                            .accessibilityLabel("Download video")
                    }
                    if entry.unreachableLink, !isSelecting {
                        Image(systemName: "link.badge.plus")
                            .symbolVariant(.slash)
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .padding(7)
                            .background(.orange.opacity(0.85), in: Circle())
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                            .padding(7)
                            .accessibilityLabel("Link appears to be dead")
                    }
                }
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.linkTitle ?? entry.bookTitle ?? entry.originalName)
                        .lineLimit(entry.kind == .link ? 1 : 2)
                    if (entry.kind == .link || entry.isSocialPostArchive), let subtitle = entry.linkSubtitle {
                        Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Text(entry.kind == .link ? entry.originalName : entry.displaySize)
                        .font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.primary)
                .frame(maxWidth: .infinity, minHeight: StorageGridMetrics.metadataHeight, maxHeight: StorageGridMetrics.metadataHeight, alignment: .topLeading)
                .clipped()
            }
            .padding(8)
            .frame(maxWidth: .infinity, minHeight: StorageGridMetrics.cardHeight, maxHeight: StorageGridMetrics.cardHeight, alignment: .topLeading)
            .background { Color.clear.glassEffect(.regular, in: .rect(cornerRadius: 18)) }
        // A completed tap opens/selects the item. Unlike a full-cell Button,
        // this waits for the scroll view's pan recognizer to fail first. The
        // inset also leaves a small neutral gutter around dense grid cells.
        .contentShape(.interaction, RoundedRectangle(cornerRadius: 18).inset(by: 4))
        .onTapGesture(perform: open)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
        // Keyed on identity only. A backfill that fills `thumbnailBlobName`
        // must not re-key this task and load the same image a second time;
        // `loadThumbnail()` already awaits the derivative it scheduled.
        .task(id: entry.id, priority: .userInitiated) {
            await loadThumbnail()
        }
        .onDisappear {
            // A LazyVGrid/VStack cell leaving the viewport should not keep an
            // expensive legacy thumbnail migration running behind a fast scroll.
            // The already-decoded image is retained: a context-menu preview
            // transiently removes the live cell, and clearing it there makes the
            // grid visibly reload when the menu is dismissed.
            model.cancelThumbnailBackfill(for: entry.id)
        }
    }

    private func loadThumbnail() async {
        isCloudOnly = !(await model.isEntryAvailableLocally(entry))
        // Load thumbnail first (fast, from cache or decrypt)
        let current = model.entry(withID: entry.id) ?? entry
        if let url = await model.thumbnailURL(for: current) {
            // Encrypted thumbnail derivatives are JPEGs regardless of the
            // source format. Display them directly; asking Quick Look to
            // thumbnail the derivative again is both slower and can fail.
            if let image = UIImage(contentsOfFile: url.path) {
                thumbnail = image
            } else {
                let request = QLThumbnailGenerator.Request(
                    fileAt: url,
                    size: CGSize(width: 360, height: 360),
                    scale: displayScale,
                    representationTypes: .thumbnail
                )
                if let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) {
                    thumbnail = representation.uiImage
                }
            }
        }
        // Enrich link metadata in background (doesn't block thumbnail display)
        if entry.kind == .link, !Task.isCancelled {
            await model.enrichLinkMetadataIfNeeded(for: entry)
        }
    }
}

private struct VaultListRow: View {
    @Environment(\.displayScale) private var displayScale
    let model: VaultViewModel
    @ObservedObject var syncState: VaultEntrySyncState
    let entry: VaultEntry
    let isSelected: Bool
    let isSelecting: Bool
    let open: () -> Void
    @State private var thumbnail: UIImage?
    @State private var isCloudOnly = false
    private var isReadingItem: Bool { entry.kind == .comic || entry.kind == .ebook || entry.contentType.conforms(to: .pdf) }
    private var readPercent: Int? {
        guard let total = entry.pageCount, total > 0, let page = entry.lastPageIndex else { return nil }
        return min(100, Int((Double(page + 1) / Double(total) * 100).rounded()))
    }

    var body: some View {
        HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemFill))
                    if let thumbnail {
                        Image(uiImage: thumbnail).resizable().scaledToFill()
                    } else {
                        Image(systemName: entry.displaySystemImage).foregroundStyle(.secondary)
                    }
                    if syncState.syncingEntryIDs.contains(entry.id) {
                        ProgressView().tint(.white)
                            .padding(6)
                            .background(.black.opacity(0.5), in: Circle())
                    }
                }
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.linkTitle ?? entry.bookTitle ?? entry.originalName)
                        .lineLimit(entry.kind == .link ? 1 : 2)
                        .foregroundStyle(.primary)
                    if (entry.kind == .link || entry.isSocialPostArchive), let subtitle = entry.linkSubtitle {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    HStack(spacing: 8) {
                        if entry.kind == .link {
                            Text(entry.originalName)
                            Text(entry.importedAt, style: .date)
                        } else if isReadingItem {
                            Text(entry.kind == .comic ? entry.originalName : entry.displaySize)
                            if let readPercent {
                                Text("\(readPercent)% read")
                            }
                        } else {
                            Text(entry.displaySize)
                            Text(entry.importedAt, style: .date)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if isReadingItem, let page = entry.lastPageIndex, let count = entry.pageCount, count > 0 {
                        ProgressView(value: Double(page + 1), total: Double(count))
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 68, maxHeight: 68, alignment: .leading)
                .clipped()
                Spacer()
                ZStack {
                    if isSelecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    } else {
                        Image(systemName: isCloudOnly ? "icloud.and.arrow.down" : "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(width: 44, height: 44)
            }
            .padding(.vertical, 7)
        .contentShape(.interaction, RoundedRectangle(cornerRadius: 12).inset(by: 3))
        .onTapGesture(perform: open)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
        // Identity-keyed for the same reason as the grid cell: a completed
        // backfill must not re-run this task, and a context-menu preview must
        // not discard the decoded image behind the open menu.
        .task(id: entry.id, priority: .userInitiated) {
            await loadThumbnail()
        }
        .onDisappear {
            model.cancelThumbnailBackfill(for: entry.id)
        }
    }

    private func loadThumbnail() async {
        isCloudOnly = !(await model.isEntryAvailableLocally(entry))
        // Load thumbnail first (fast)
        let current = model.entry(withID: entry.id) ?? entry
        if let url = await model.thumbnailURL(for: current) {
            if let image = UIImage(contentsOfFile: url.path) {
                thumbnail = image
            } else {
                let request = QLThumbnailGenerator.Request(
                    fileAt: url,
                    size: CGSize(width: 168, height: 168),
                    scale: displayScale,
                    representationTypes: .thumbnail
                )
                if let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) {
                    thumbnail = representation.uiImage
                }
            }
        }
        // Enrich link metadata in background
        if entry.kind == .link, !Task.isCancelled {
            await model.enrichLinkMetadataIfNeeded(for: entry)
        }
    }
}

private struct OperationsLogSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var transferState: VaultEntryTransferState

    private var activeOperations: [VaultEntryTransferState.Operation] {
        transferState.operations.filter(\.isActive).reversed()
    }

    private var finishedOperations: [VaultEntryTransferState.Operation] {
        transferState.operations.filter { !$0.isActive }.reversed()
    }

    var body: some View {
        NavigationStack {
            List {
                if !activeOperations.isEmpty {
                    Section {
                        ForEach(activeOperations) { operation in
                            HStack(alignment: .center, spacing: 12) {
                                OperationThumbnail(operation: operation)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(operation.label)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(2)
                                    if let currentItemName = operation.currentItemName {
                                        Text(currentItemName)
                                            .font(.caption)
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                    }
                                    if !operation.detail.isEmpty {
                                        Text(operation.detail)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                    if let progress = operation.progress {
                                        ProgressView(value: progress)
                                            .tint(.accentColor)
                                    } else {
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                }
                                if transferState.canCancel(operation.id) {
                                    Button(role: .destructive) { transferState.cancel(operation.id) } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.title3)
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("Cancel \(operation.label)")
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    } header: {
                        HStack {
                            Text("Active")
                            Spacer()
                            if activeOperations.contains(where: { transferState.canCancel($0.id) }) {
                                Button("Cancel All", role: .destructive) { transferState.cancelAll() }
                                    .textCase(nil)
                            }
                        }
                    }
                }
                Section("Activity Log") {
                    if finishedOperations.isEmpty {
                        Text("No activity yet")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(finishedOperations) { op in
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: op.systemImage)
                                    .frame(width: 24, height: 24)
                                    .foregroundStyle(op.isError ? .red : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(op.label)
                                        .font(.subheadline)
                                        .fontWeight(op.isError ? .semibold : .regular)
                                        .foregroundStyle(op.isError ? .red : .primary)
                                    if !op.detail.isEmpty {
                                        Text(op.detail)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(4)
                                    }
                                    Text(op.timestamp, style: .time)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle("Activity")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Clear") { transferState.clearCompleted() }
                        .disabled(finishedOperations.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct OperationThumbnail: View {
    @Environment(\.displayScale) private var displayScale
    let operation: VaultEntryTransferState.Operation
    @State private var localImage: UIImage?

    var body: some View {
        Group {
            if let localImage {
                Image(uiImage: localImage)
                    .resizable()
                    .scaledToFill()
            } else if let previewURL = operation.previewURL, !previewURL.isFileURL {
                AsyncImage(url: previewURL) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        fallback
                    }
                }
            } else {
                fallback
            }
        }
        .frame(width: 54, height: 54)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .task(id: operation.previewURL) {
            localImage = nil
            guard let previewURL = operation.previewURL, previewURL.isFileURL else { return }
            if let image = UIImage(contentsOfFile: previewURL.path) {
                localImage = image
                return
            }
            let request = QLThumbnailGenerator.Request(
                fileAt: previewURL,
                size: CGSize(width: 108, height: 108),
                scale: displayScale,
                representationTypes: .thumbnail
            )
            localImage = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
        }
    }

    private var fallback: some View {
        Image(systemName: operation.systemImage)
            .font(.title2)
            .foregroundStyle(.secondary)
    }
}

private struct TrashView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    @State private var selection: Set<UUID> = []
    @State private var confirmDeleteAll = false

    private var visibleTrashEntries: [VaultEntry] {
        model.trashedEntries.filter { entry in
            model.entryCanAppearInAggregate(entry) || entry.folderID == model.selectedFolderID
        }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(visibleTrashEntries) { entry in
                    VaultListRow(
                        model: model,
                        syncState: model.entryTransferState.entrySyncState,
                        entry: entry,
                        isSelected: selection.contains(entry.id),
                        isSelecting: true
                    ) {
                        if selection.contains(entry.id) { selection.remove(entry.id) }
                        else { selection.insert(entry.id) }
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                }
            }
            .overlay {
                if visibleTrashEntries.isEmpty {
                    ContentUnavailableView("Trash Is Empty", systemImage: "trash")
                }
            }
            .navigationTitle("Trash")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Delete All", role: .destructive) { confirmDeleteAll = true }
                        .disabled(visibleTrashEntries.isEmpty)
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button("Restore") {
                        model.restoreFromTrash(ids: selection)
                        selection.removeAll()
                    }
                    .disabled(selection.isEmpty)
                    Spacer()
                    Button("Delete Permanently", role: .destructive) {
                        let ids = selection
                        selection.removeAll()
                        Task { await model.permanentlyDelete(ids: ids) }
                    }
                    .disabled(selection.isEmpty)
                }
            }
            .alert("Delete Everything in Trash?", isPresented: $confirmDeleteAll) {
                Button("Cancel", role: .cancel) {}
                Button("Delete All", role: .destructive) {
                    let ids = Set(visibleTrashEntries.map(\.id))
                    Task { await model.permanentlyDelete(ids: ids) }
                }
            } message: {
                Text("This permanently deletes every item currently shown in Trash and cannot be undone.")
            }
        }
    }
}

#Preview {
    NavigationStack { VaultHomeView(model: VaultViewModel(), isImportingDocuments: .constant(false), isImportingMangaFolder: .constant(false)) }
}
